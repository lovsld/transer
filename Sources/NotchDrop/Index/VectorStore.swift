import Foundation
import Darwin

/// Vector search behind a protocol (DESIGN_RAG.md §5.2): v1 = resident
/// int8-quantized matrix with SIMD dot products; swap in sqlite-vec/HNSW
/// later without touching callers. Vectors of different embedding models
/// never mix — `model` is part of every load.
protocol VectorStore: AnyObject {
    var model: String { get }
    var dim: Int { get }
    /// Add or update one chunk's vector (resident matrix updates incrementally).
    /// Returns false when the vector's dim disagrees with the matrix (the
    /// first vector defines dim; mismatches are rejected, never truncated).
    @discardableResult
    func set(chunkId: Int, vector: [Float]) -> Bool
    func remove(chunkId: Int)
    /// Top-k by cosine similarity. Returns (chunkId, similarity −1...1).
    func topK(query: [Float], k: Int) -> [(chunkId: Int, score: Float)]
    /// (loaded, dim) — for the "rebuild will embed N" estimate.
    func stats() -> (loaded: Int, dim: Int)
}

/// Resident quantized matrix.
///
/// Quantization scheme: **L2-normalize first, then fixed scale ×32767** —
/// each stored row is `round(v/|v| × 32767)` in **int16**, so a dot product
/// against a normalized query divided by 32767 IS the cosine (no per-row
/// scale needed; scale invariance exact by construction). Zero vectors
/// store as all-zeros and score 0 (never NaN).
///
/// int16, not int8: with 768 dims the int8 rounding noise (±0.004/component)
/// shuffled near-ties — recall@10 measured 0.906 against an f32 brute force;
/// int16 brings the noise to ±1.5e-5 (recall ≥0.99) for 154MB at 100k×768,
/// still resident-scan territory.
///
/// Memory: ONE flat `[Int16]` (rows × dim), never `[[Int16]]`; queries scan
/// with SIMD4 dot products and bounded (size-k) insertion instead of a full
/// sort. `remove` swaps with the last row — O(1).
final class ResidentVectorStore: VectorStore {
    /// S1 review#4: mutable so applySettings can switch the matrix to a
    /// new embedding model (reset + reload); readers only ever read it.
    private(set) var model: String
    private(set) var dim: Int

    private var ids: [Int] = []          // parallel to rows
    private var rows: [Int16] = []       // flat, stride = dim
    private var indexById: [Int: Int] = [:]

    /// Reader-writer lock (step 2d.5 B): `topK`/`scores`/`stats` hold the
    /// READ lock for their whole scan; `set`/`remove`/`loadAll` take the
    /// WRITE lock. A scan can therefore never observe the half-applied
    /// swap-pop of `remove` or a row mid-update, and writers never run
    /// concurrently with a scan. pthread_rwlock (not os_unfair_lock) so
    /// concurrent searches don't serialize against each other. Never nested
    /// with the DB lock (callers take them sequentially), so no deadlock.
    private var rwlock = pthread_rwlock_t()

    init(model: String, dim: Int) {
        self.model = model
        self.dim = dim
        pthread_rwlock_init(&rwlock, nil)
    }

    /// S1 review#4: an empty matrix (nothing loaded yet — the empty-library
    /// start of task 4, extended to the model axis) adopts the first model
    /// written to it. Callers hold the DB lock when they call this, so the
    /// lock order stays database → matrix.
    func adoptModelIfEmpty(_ model: String) {
        write { if self.model.isEmpty { self.model = model } }
    }

    /// S1 review#3-3b: the matrix's current model, read UNDER the lock. The
    /// old code let applySettings / the indexer read `model` directly while
    /// reset() wrote it under the lock — a data race. Callers that must
    /// compare-then-act use this plus the expectedModel-guarded set/topK.
    var currentModel: String { read { self.model } }

    /// S1 review#4: switch to a different embedding model — every row and
    /// the dim go (the old model's vectors must not survive in the matrix);
    /// the caller reloads the new model's vectors via loadAll.
    func reset(model: String) {
        write {
            self.model = model
            self.dim = 0
            self.ids = []
            self.rows.removeAll(keepingCapacity: true)
            self.indexById = [:]
        }
    }

    deinit { pthread_rwlock_destroy(&rwlock) }

    private func read<T>(_ body: () -> T) -> T {
        pthread_rwlock_rdlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }
        return body()
    }

    private func write<T>(_ body: () -> T) -> T {
        pthread_rwlock_wrlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }
        return body()
    }

    /// Bulk load (rebuild path). `vectors` order is preserved. S1: the
    /// first vector defines dim (empty-library start); mismatched rows are
    /// skipped with an error — never truncated or zero-padded.
    func loadAll(vectors: [(id: Int, vec: [Float])]) {
        write {
            self.ids = []
            self.rows.removeAll(keepingCapacity: true)
            self.indexById = [:]
            for v in vectors {
                if self.dim == 0 { self.dim = v.vec.count }
                guard v.vec.count == self.dim else {
                    debugLog("VectorStore: loadAll skipped chunk \(v.id) "
                        + "(dim \(v.vec.count) != \(self.dim))")
                    continue
                }
                self.indexById[v.id] = self.ids.count
                self.ids.append(v.id)
                self.rows.append(contentsOf: Self.quantizeNormalized(v.vec, dim: self.dim))
            }
            self.rows.reserveCapacity(self.ids.count * self.dim)
        }
    }

    @discardableResult
    func set(chunkId: Int, vector: [Float]) -> Bool {
        write { self.setLocked(chunkId: chunkId, vector: vector, expectedModel: nil) }
    }

    /// S1 review#3-3b: "check model + write" as ONE atomic operation inside
    /// the matrix write lock. When the embedding model switched mid-run, the
    /// indexer passes the model it captured at flow start; a write whose
    /// expectedModel no longer matches the matrix is rejected (returns false)
    /// instead of landing the old model's vector in the new matrix.
    @discardableResult
    func set(chunkId: Int, vector: [Float], expectedModel: String) -> Bool {
        write { self.setLocked(chunkId: chunkId, vector: vector, expectedModel: expectedModel) }
    }

    private func setLocked(chunkId: Int, vector: [Float], expectedModel: String?) -> Bool {
        if let expectedModel, self.model != expectedModel {
            debugLog("VectorStore: set chunk \(chunkId) rejected — matrix model "
                + "\(self.model) != expected \(expectedModel)")
            return false
        }
        // S1: the first vector defines dim; a later mismatch is an error
        // (rejected + logged) — a silently resized row would corrupt
        // every subsequent dot product.
        guard vector.count == self.dim || (self.dim == 0 && !vector.isEmpty) else {
            debugLog("VectorStore: dim \(vector.count) != \(self.dim) "
                + "— chunk \(chunkId) rejected")
            return false
        }
        if self.dim == 0 { self.dim = vector.count }
        let q = Self.quantizeNormalized(vector, dim: self.dim)
        if let i = self.indexById[chunkId] {
            let base = i * self.dim
            for c in 0..<self.dim { self.rows[base + c] = q[c] }
        } else {
            self.indexById[chunkId] = self.ids.count
            self.ids.append(chunkId)
            self.rows.append(contentsOf: q)
        }
        return true
    }

    /// O(1): swap the row with the last one, then pop.
    func remove(chunkId: Int) {
        write {
            guard let i = self.indexById.removeValue(forKey: chunkId) else { return }
            let last = self.ids.count - 1
            if i != last {
                self.ids[i] = self.ids[last]
                self.indexById[self.ids[i]] = i
                self.rows.replaceSubrange(i * self.dim ..< (i + 1) * self.dim,
                                          with: self.rows[last * self.dim ..< (last + 1) * self.dim])
            }
            self.ids.removeLast()
            self.rows.removeSubrange(last * self.dim ..< self.rows.count)
        }
    }

    func topK(query: [Float], k: Int) -> [(chunkId: Int, score: Float)] {
        topK(query: query, k: k, excluding: [], expectedModel: nil)
    }

    /// S1 review#3-3d: "check model + query" as ONE atomic operation inside
    /// the matrix read lock. SearchService passes the embedding model it
    /// captured for this query; when the matrix switched to a different model
    /// mid-search, the topK returns [] instead of comparing the old model's
    /// query vector against the new matrix (same dim → silently wrong hits).
    func topK(query: [Float], k: Int, expectedModel: String?) -> [(chunkId: Int, score: Float)] {
        topK(query: query, k: k, excluding: [], expectedModel: expectedModel)
    }

    /// Step 2d.6 calibration fix: same scan, but chunk ids in `excluding`
    /// never enter the candidate set — the calibrator's fallback path
    /// measures "nearest OTHER document" similarity instead of the sample's
    /// own source chunk (self-match would pin the cosine at ≈1 and inflate
    /// every recommended threshold).
    func topK(query: [Float], k: Int, excluding: Set<Int>) -> [(chunkId: Int, score: Float)] {
        topK(query: query, k: k, excluding: excluding, expectedModel: nil)
    }

    private func topK(query: [Float], k: Int, excluding: Set<Int>,
                      expectedModel: String?) -> [(chunkId: Int, score: Float)] {
        let qn = Self.normalize(query)
        return read {
            // S1 review#3-3b: dim is read INSIDE the lock (the old code read
            // it outside, racing reset()'s write).
            if let expectedModel, self.model != expectedModel {
                debugLog("VectorStore: topK ignored — matrix model \(self.model) "
                    + "!= expected \(expectedModel)")
                return []
            }
            guard query.count == self.dim else {
                // Never silently truncate or read out of bounds.
                debugLog("VectorStore: query dim \(query.count) != \(self.dim) — ignored")
                return []
            }
            guard !self.rows.isEmpty, k > 0 else { return [] }
            var best: [(chunkId: Int, score: Float)] = [] // sorted desc, size ≤ k
            best.reserveCapacity(min(k, self.ids.count))
            // Step 2d.5 C: unchecked pointer scan. Per-element bounds checks
            // on qn/rows/ids dominated the loop (measured: ~2s for a 100k×768
            // matrix in a debug build); baseAddress arithmetic keeps the
            // inner loop to loads + FMA. All three buffers are stable for the
            // whole read lock, and the offsets are in-bounds by construction
            // (rows.count == ids.count × dim, set/remove maintain it).
            self.ids.withUnsafeBufferPointer { ib in
                self.rows.withUnsafeBufferPointer { buf in
                    qn.withUnsafeBufferPointer { qb in
                        let dim = self.dim
                        for r in 0..<ib.count {
                            if excluding.contains(ib[r]) { continue }
                            let rowOff = r * dim
                            var acc = SIMD4<Float>(repeating: 0)
                            var c = 0
                            while c + 4 <= dim {
                                let qv = SIMD4<Float>(qb[c], qb[c + 1], qb[c + 2], qb[c + 3])
                                let rv = SIMD4<Float>(Float(buf[rowOff + c]), Float(buf[rowOff + c + 1]),
                                                      Float(buf[rowOff + c + 2]), Float(buf[rowOff + c + 3]))
                                acc += qv * rv
                                c += 4
                            }
                            var dot = acc.sum()
                            while c < dim { dot += qb[c] * Float(buf[rowOff + c]); c += 1 }
                            Self.insertBounded(&best, (ib[r], dot / 32767), k)
                        }
                    }
                }
            }
            return best
        }
    }

    /// Masked scan (spec §3.1 filter-correctness fallback): score EXACTLY
    /// the given chunk ids — one bounded-top-k pass over the requested rows
    /// via `indexById`, O(allowed × dim), no full-matrix scan. Used when a
    /// strict filter starves `topK`: its top-k may be dominated by chunks
    /// the filters exclude, so the caller asks for the allowed set instead.
    func scores(chunkIds: [Int], query: [Float], k: Int) -> [(chunkId: Int, score: Float)] {
        scores(chunkIds: chunkIds, query: query, k: k, expectedModel: nil)
    }

    /// S1 review#3-3d: the masked-scan fallback is model-guarded too — when
    /// the embedding model switched mid-search it returns [] instead of
    /// scoring the old model's query vector against the new matrix.
    func scores(chunkIds: [Int], query: [Float], k: Int,
                expectedModel: String?) -> [(chunkId: Int, score: Float)] {
        guard k > 0 else { return [] }
        let qn = Self.normalize(query)
        return read {
            if let expectedModel, self.model != expectedModel {
                debugLog("VectorStore: scores ignored — matrix model \(self.model) "
                    + "!= expected \(expectedModel)")
                return []
            }
            // S1 review#3-3b: dim read INSIDE the lock (was outside, racing reset()).
            guard query.count == self.dim else {
                debugLog("VectorStore: query dim \(query.count) != \(self.dim) — ignored")
                return []
            }
            var best: [(chunkId: Int, score: Float)] = []
            best.reserveCapacity(min(k, chunkIds.count))
            // Step 2d.5 C: unchecked pointer scan (same rationale as topK).
            chunkIds.withUnsafeBufferPointer { cb in
                self.rows.withUnsafeBufferPointer { buf in
                    qn.withUnsafeBufferPointer { qb in
                        let dim = self.dim
                        for i in 0..<cb.count {
                            guard let r = self.indexById[cb[i]] else { continue }
                            let base = r * dim
                            var acc = SIMD4<Float>(repeating: 0)
                            var c = 0
                            while c + 4 <= dim {
                                acc += SIMD4<Float>(qb[c], qb[c + 1], qb[c + 2], qb[c + 3])
                                     * SIMD4<Float>(Float(buf[base + c]), Float(buf[base + c + 1]),
                                                    Float(buf[base + c + 2]), Float(buf[base + c + 3]))
                                c += 4
                            }
                            var dot = acc.sum()
                            while c < dim { dot += qb[c] * Float(buf[base + c]); c += 1 }
                            Self.insertBounded(&best, (cb[i], dot / 32767), k)
                        }
                    }
                }
            }
            return best
        }
    }

    func stats() -> (loaded: Int, dim: Int) { read { (self.ids.count, self.dim) } }

    /// Step 2d.6 A: membership probe — concurrencytest checks that a
    /// deleted document left NO residue in the resident matrix.
    func contains(chunkId: Int) -> Bool { read { self.indexById[chunkId] != nil } }

    /// Single-vector score against a query (test/convenience helper).
    func scoreOf(_ vector: [Float], query: [Float]) -> Float {
        let tmp = ResidentVectorStore(model: model, dim: dim)
        tmp.set(chunkId: 0, vector: vector)
        return tmp.topK(query: query, k: 1).first?.score ?? .nan
    }

    // MARK: internals

    /// L2-normalize, then fixed scale ×32767 → int16. Zero vector → zeros.
    /// S1: callers guarantee `v.count == dim` (set/loadAll reject mismatched
    /// dims) — no silent truncation or zero-padding here.
    static func quantizeNormalized(_ v: [Float], dim: Int) -> [Int16] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        guard n > 0 else { return [Int16](repeating: 0, count: dim) }
        var out = [Int16](repeating: 0, count: dim)
        for c in 0..<dim {
            out[c] = Int16(max(-32767, min(32767, Int((v[c] / n * 32767).rounded()))))
        }
        return out
    }

    static func normalize(_ v: [Float]) -> [Float] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        guard n > 0 else { return v.map { _ in 0 } }
        return v.map { $0 / n }
    }

    /// Insert into a descending list capped at k (partial selection, no sort).
    static func insertBounded(_ best: inout [(chunkId: Int, score: Float)],
                              _ item: (chunkId: Int, score: Float), _ k: Int) {
        if best.count == k, item.score <= best[k - 1].score { return }
        var i = best.count
        while i > 0, best[i - 1].score < item.score { i -= 1 }
        best.insert(item, at: i)
        if best.count > k { best.removeLast() }
    }
}