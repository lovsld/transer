import CryptoKit
import Foundation

/// Embedding cache in its OWN file (`.index/embcache.sqlite`), separate from
/// the rebuildable index (DESIGN_RAG.md §3.2): deleting index.sqlite must
/// not force a paid re-embedding. Keyed by (chunk-text hash, model id) —
/// iCloud multi-device usage pays once per device cache, never twice.
final class EmbeddingCache {
    private let db: DB

    init(path: String) throws {
        db = try DB(path: path)
        try db.exec("""
        CREATE TABLE IF NOT EXISTS emb(
            hash TEXT, model TEXT, dim INT, vec BLOB,
            PRIMARY KEY(hash, model)) WITHOUT ROWID;
        """)
    }

    static func textHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            .prefix(32).description
    }

    /// Look up a cached vector; nil on miss (caller embeds and stores).
    func get(textHash: String, model: String) -> [Float]? {
        var out: [Float]?
        _ = try? db.stmt("SELECT vec,dim FROM emb WHERE hash=? AND model=?")
            .bind(1, textHash).bind(2, model).each { row in
                out = Self.decode(row.data(0) ?? Data(), dim: row.int(1))
            }
        return out
    }

    func put(textHash: String, model: String, vector: [Float]) {
        let data = Self.encode(vector)
        _ = try? db.stmt("INSERT OR REPLACE INTO emb(hash,model,dim,vec) VALUES(?,?,?,?)")
            .bind(1, textHash).bind(2, model).bind(3, vector.count).bind(4, data).run()
    }

    func count(model: String) -> Int {
        var n = 0
        _ = try? db.stmt("SELECT COUNT(*) FROM emb WHERE model=?").bind(1, model)
            .each { n = $0.int(0) }
        return n
    }

    /// Drop every cached vector for one model (spec §3.5 storage panel:
    /// "clean embedding cache" — the caller shows the re-cost warning
    /// BEFORE calling this). Returns the number of entries removed.
    @discardableResult
    func removeAll(model: String) -> Int {
        (try? db.stmt("DELETE FROM emb WHERE model=?").bind(1, model).run()) ?? 0
    }

    // f32 little-endian blob
    static func encode(_ v: [Float]) -> Data {
        var data = Data(count: v.count * 4)
        data.withUnsafeMutableBytes { raw in
            for (i, f) in v.enumerated() {
                raw.baseAddress!.assumingMemoryBound(to: Float.self)[i] = f
            }
        }
        return data
    }

    static func decode(_ data: Data, dim: Int) -> [Float] {
        var out = [Float](repeating: 0, count: dim)
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Float.self).baseAddress else { return }
            for i in 0..<min(dim, data.count / 4) { out[i] = base[i] }
        }
        return out
    }
}