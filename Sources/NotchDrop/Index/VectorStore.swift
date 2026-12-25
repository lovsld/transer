import Foundation

/// Vector search behind a protocol (DESIGN_RAG.md §5.2): v1 = resident
/// int8-quantized matrix with SIMD dot products; swap in sqlite-vec/HNSW
/// later without touching callers. Vectors of different embedding models
/// never mix — `model` is part of every load.
protocol VectorStore: AnyObject {
    var model: String { get }
    var dim: Int { get }
    /// Add or update one chunk's vector (resident matrix updates incrementally).
    func set(chunkId: Int, vector: [Float])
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
    let model: String
    private(set) var dim: Int

    private var ids: [Int] = []          // parallel to rows
    private var rows: [Int16] = []       // flat, stride = dim
    private var indexById: [Int: Int] = [:]

    init(model: String, dim: Int) {
        self.model = model
        self.dim = dim
    }

    /// Bulk load (rebuild path). `vectors` order is preserved.
    func loadAll(vectors: [(id: Int, vec: [Float])]) {
        ids = vectors.map(\.id)
        rows.reserveCapacity(ids.count * dim)
        rows.removeAll(keepingCapacity: true)
        for v in vectors { rows.append(contentsOf: Self.quantizeNormalized(v.vec, dim: dim)) }
        indexById = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }

    func set(chunkId: Int, vector: [Float]) {
        let q = Self.quantizeNormalized(vector, dim: dim)
        if let i = indexById[chunkId] {
            let base = i * dim
            for c in 0..<dim { rows[base + c] = q[c] }
            return
        }
        indexById[chunkId] = ids.count
        ids.append(chunkId)
        rows.append(contentsOf: q)
    }

    /// O(1): swap the row with the last one, then pop.
    func remove(chunkId: Int) {
        guard let i = indexById.removeValue(forKey: chunkId) else { return }
        let last = ids.count - 1
        if i != last {
            ids[i] = ids[last]
            indexById[ids[i]] = i
            rows.replaceSubrange(i * dim ..< (i + 1) * dim,
                                 with: rows[last * dim ..< (last + 1) * dim])
        }
        ids.removeLast()
        rows.removeSubrange(last * dim ..< rows.count)
    }

    func topK(query: [Float], k: Int) -> [(chunkId: Int, score: Float)] {
        guard query.count == dim else {
            // Never silently truncate or read out of bounds.
            debugLog("VectorStore: query dim \(query.count) != \(dim) — ignored")
            return []
        }
        guard !rows.isEmpty, k > 0 else { return [] }
        let qn = Self.normalize(query)
        var best: [(chunkId: Int, score: Float)] = [] // sorted desc, size ≤ k
        best.reserveCapacity(min(k, ids.count))
        rows.withUnsafeBufferPointer { buf in
            for r in ids.indices {
                let base = r * dim
                var acc = SIMD4<Float>(repeating: 0)
                var c = 0
                while c + 4 <= dim {
                    let qv = SIMD4<Float>(qn[c], qn[c + 1], qn[c + 2], qn[c + 3])
                    let rv = SIMD4<Float>(Float(buf[base + c]), Float(buf[base + c + 1]),
                                          Float(buf[base + c + 2]), Float(buf[base + c + 3]))
                    acc += qv * rv
                    c += 4
                }
                var dot = acc.sum()
                while c < dim { dot += qn[c] * Float(buf[base + c]); c += 1 }
                Self.insertBounded(&best, (ids[r], dot / 32767), k)
            }
        }
        return best
    }

    /// Masked scan (spec §3.1 filter-correctness fallback): score EXACTLY
    /// the given chunk ids — one bounded-top-k pass over the requested rows
    /// via `indexById`, O(allowed × dim), no full-matrix scan. Used when a
    /// strict filter starves `topK`: its top-k may be dominated by chunks
    /// the filters exclude, so the caller asks for the allowed set instead.
    func scores(chunkIds: [Int], query: [Float], k: Int) -> [(chunkId: Int, score: Float)] {
        guard query.count == dim, k > 0 else {
            if query.count != dim { debugLog("VectorStore: query dim \(query.count) != \(dim) — ignored") }
            return []
        }
        let qn = Self.normalize(query)
        var best: [(chunkId: Int, score: Float)] = []
        best.reserveCapacity(min(k, chunkIds.count))
        for cid in chunkIds {
            guard let r = indexById[cid] else { continue }
            let base = r * dim
            var acc = SIMD4<Float>(repeating: 0)
            var c = 0
            while c + 4 <= dim {
                acc += SIMD4<Float>(qn[c], qn[c + 1], qn[c + 2], qn[c + 3])
                     * SIMD4<Float>(Float(rows[base + c]), Float(rows[base + c + 1]),
                                    Float(rows[base + c + 2]), Float(rows[base + c + 3]))
                c += 4
            }
            var dot = acc.sum()
            while c < dim { dot += qn[c] * Float(rows[base + c]); c += 1 }
            Self.insertBounded(&best, (cid, dot / 32767), k)
        }
        return best
    }

    func stats() -> (loaded: Int, dim: Int) { (ids.count, dim) }

    /// Single-vector score against a query (test/convenience helper).
    func scoreOf(_ vector: [Float], query: [Float]) -> Float {
        let tmp = ResidentVectorStore(model: model, dim: dim)
        tmp.set(chunkId: 0, vector: vector)
        return tmp.topK(query: query, k: 1).first?.score ?? .nan
    }

    // MARK: internals

    /// L2-normalize, then fixed scale ×32767 → int16. Zero vector → zeros.
    static func quantizeNormalized(_ v: [Float], dim: Int) -> [Int16] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        guard n > 0 else { return [Int16](repeating: 0, count: dim) }
        var out = [Int16](repeating: 0, count: dim)
        for c in 0..<min(dim, v.count) {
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