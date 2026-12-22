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
    /// Top-k by cosine similarity. Returns (chunkId, similarity 0...1-ish).
    func topK(query: [Float], k: Int) -> [(chunkId: Int, score: Float)]
    /// (loaded, total) — for the "rebuild will embed N" estimate.
    func stats() -> (loaded: Int, dim: Int)
}

/// Resident quantized matrix: every vector for `model` lives in contiguous
/// memory (int8, per-vector norm kept for cosine); queries scan with SIMD
/// dot products — no per-query BLOB reads. Target <200ms for 100k chunks.
final class ResidentVectorStore: VectorStore {
    let model: String
    private(set) var dim: Int

    private var ids: [Int] = []                 // parallel to rows
    private var rows: [[Int8]] = []             // quantized vectors
    private var norms: [Float] = []             // f32 norm of each ORIGINAL vector
    private var indexById: [Int: Int] = [:]

    init(model: String, dim: Int) {
        self.model = model
        self.dim = dim
    }

    /// Load everything for `model` from the DB into the resident matrix.
    func loadAll(chunkIds: [Int], vectors: [(id: Int, vec: [Float])]) {
        ids = vectors.map(\.id)
        rows = vectors.map { Self.quantize($0.vec) }
        norms = vectors.map { v in sqrt(v.vec.reduce(0) { $0 + $1 * $1 }) }
        indexById = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }

    func set(chunkId: Int, vector: [Float]) {
        if let i = indexById[chunkId] {
            rows[i] = Self.quantize(vector)
            norms[i] = sqrt(vector.reduce(0) { $0 + $1 * $1 })
            return
        }
        indexById[chunkId] = ids.count
        ids.append(chunkId)
        rows.append(Self.quantize(vector))
        norms.append(sqrt(vector.reduce(0) { $0 + $1 * $1 }))
    }

    func remove(chunkId: Int) {
        guard let i = indexById.removeValue(forKey: chunkId) else { return }
        ids.remove(at: i); rows.remove(at: i); norms.remove(at: i)
        // rebuild the id→row map (removals are rare; O(n) is fine)
        indexById = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }

    func topK(query: [Float], k: Int) -> [(chunkId: Int, score: Float)] {
        guard !rows.isEmpty else { return [] }
        let qNorm = sqrt(query.reduce(0) { $0 + $1 * $1 })
        guard qNorm > 0 else { return [] }
        var scores = [(chunkId: Int, score: Float)]()
        scores.reserveCapacity(rows.count)
        for i in rows.indices {
            let row = rows[i]
            // dot(q, qrow) / (|q| * |row|); |row| ≈ stored f32 norm of the
            // original (quantization error <1% per DESIGN_RAG.md)
            var dot: Float = 0
            for c in query.indices where c < row.count {
                dot += query[c] * Float(row[c])
            }
            let n = norms[i]
            let sim = n > 0 ? dot / (qNorm * n) : 0
            scores.append((ids[i], sim))
        }
        scores.sort { $0.score > $1.score }
        return Array(scores.prefix(k))
    }

    func stats() -> (loaded: Int, dim: Int) { (rows.count, dim) }

    // int8 per-dimension scale = 127/maxAbs (symmetric); keeps sign & order.
    static func quantize(_ v: [Float]) -> [Int8] {
        let maxAbs = v.map { abs($0) }.max() ?? 1
        let scale = maxAbs > 0 ? 127 / maxAbs : 1
        return v.map { Int8(max(-127, min(127, Int($0 * scale)))) }
    }
}