import Foundation

/// Enrich results cached in their OWN file (`.index/enrichcache.sqlite`,
/// like embcache — deleting the index never loses them; fix 4). Keyed by
/// (body hash, chat model, prompt version) — user corrections are NOT part
/// of the key (they evolve per call; including them would never hit).
final class EnrichCache {
    private let db: DB

    init(path: String) throws {
        db = try DB(path: path)
        try db.exec("""
        CREATE TABLE IF NOT EXISTS enrich(
            hash TEXT, model TEXT, pver TEXT, json TEXT,
            PRIMARY KEY(hash, model, pver)) WITHOUT ROWID;
        """)
    }

    func get(hash: String, model: String, version: String) -> [String: Any]? {
        var out: [String: Any]?
        _ = try? db.stmt("SELECT json FROM enrich WHERE hash=? AND model=? AND pver=?")
            .bind(1, hash).bind(2, model).bind(3, version).each { row in
                if let data = row.data(0) {
                    out = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                }
            }
        return out
    }

    func put(hash: String, model: String, version: String, json: [String: Any]) {
        let data = try? JSONSerialization.data(withJSONObject: json)
        _ = try? db.stmt("INSERT OR REPLACE INTO enrich(hash,model,pver,json) VALUES(?,?,?,?)")
            .bind(1, hash).bind(2, model).bind(3, version).bind(4, data).run()
    }

    /// "Force reclassify" entry point: drop everything for one model.
    func removeAll(model: String? = nil) {
        if let model {
            _ = try? db.stmt("DELETE FROM enrich WHERE model=?").bind(1, model).run()
        } else {
            _ = try? db.stmt("DELETE FROM enrich").run()
        }
    }
}