import Foundation

/// Step 2d (spec §3.5): the storage panel. Everything here is read-only
/// reporting except `cleanEmbeddingCache` — and that one comes with a
/// re-cost warning (the UI shows `Strings.cacheCleanWarning(chunks)` BEFORE
/// calling it; the returned `reembed` count is what the warning quoted).
struct StorageStats {
    var docCount = 0
    /// Documents per zone, keyed inbox/library/topics/archive/trash (by path).
    var byZone: [String: Int] = [:]
    /// Bytes of document files under library/ (+ topics/, same role).
    var libraryBytes: Int = 0
    /// Bytes of the index itself (.index files that are NOT caches).
    var indexBytes: Int = 0
    /// Bytes of the embedding cache (.index files whose name contains "cache").
    var cacheBytes: Int = 0
    /// Document count by source_type.
    var bySource: [String: Int] = [:]
    /// Document count by category (non-empty categories only).
    var byCategory: [String: Int] = [:]
    /// Documents created per month, "YYYY-MM" → count.
    var monthlyGrowth: [String: Int] = [:]
    /// Entries in the embedding cache for the current model.
    var embCacheEntries = 0
    /// Chunks that would need (paid) re-embedding after a cache clean.
    var chunksToReembed = 0
}

final class StorageService {
    private let store: LibraryStore
    private let index: IndexStore
    private let embCache: EmbeddingCache

    init(store: LibraryStore, index: IndexStore, embCache: EmbeddingCache) {
        self.store = store
        self.index = index
        self.embCache = embCache
    }

    func stats() -> StorageStats {
        var s = StorageStats()
        _ = try? index.db.stmt("SELECT COUNT(*) FROM documents").each { s.docCount = $0.int(0) }
        // Zone counts derive from the index path (files ARE the truth, but
        // the index path is synced by every move in the service layer).
        // Prefix match relative to the library root (step 2e fix 6; both
        // the written and symlink-resolved root forms).
        let bases = IndexStore.rootBases(store.root)
        for zone in ["inbox", "library", "topics", "archive", "trash"] {
            var n = 0
            for base in bases {
                _ = try? index.db.stmt("SELECT COUNT(*) FROM documents WHERE path LIKE ?")
                    .bind(1, IndexStore.escapeLike(base) + "/\(zone)/%").each { n += $0.int(0) }
            }
            if n > 0 { s.byZone[zone] = n }
        }
        s.libraryBytes = Self.diskBytes(under: [store.library, store.topics])
        s.indexBytes = Self.diskBytes(under: [store.indexDir], nameContains: "cache", negate: true)
        s.cacheBytes = Self.diskBytes(under: [store.indexDir], nameContains: "cache")
        _ = try? index.db.stmt("""
        SELECT COALESCE(NULLIF(source_type,''),'(none)'), COUNT(*) FROM documents
        GROUP BY 1 ORDER BY 2 DESC
        """).each { s.bySource[$0.string(0) ?? "?"] = $0.int(1) }
        _ = try? index.db.stmt("""
        SELECT category, COUNT(*) FROM documents
        WHERE category IS NOT NULL AND category != ''
        GROUP BY category ORDER BY 2 DESC
        """).each { s.byCategory[$0.string(0) ?? "?"] = $0.int(1) }
        // created is an epoch INT column.
        _ = try? index.db.stmt("""
        SELECT strftime('%Y-%m', created, 'unixepoch') AS ym, COUNT(*) FROM documents
        WHERE created > 0 GROUP BY ym ORDER BY ym
        """).each { s.monthlyGrowth[$0.string(0) ?? "?"] = $0.int(1) }
        s.embCacheEntries = embCache.count(model: index.embeddingModel)
        _ = try? index.db.stmt("SELECT COUNT(*) FROM chunks").each { s.chunksToReembed = $0.int(0) }
        return s
    }

    /// Clean the embedding cache for one model. Returns (entries removed,
    /// chunks that must be re-embedded). The UI shows the re-cost warning
    /// (from `stats().chunksToReembed`) BEFORE calling this.
    func cleanEmbeddingCache(model: String) -> (cleared: Int, reembed: Int) {
        let reembed = stats().chunksToReembed
        let cleared = embCache.removeAll(model: model)
        return (cleared, reembed)
    }

    /// Total size of regular files under `dirs` (missing dirs = 0).
    /// `nameContains` filters file names; `negate` inverts the filter —
    /// together they split .index into "index proper" vs "caches".
    static func diskBytes(under dirs: [URL], nameContains: String = "", negate: Bool = false) -> Int {
        var total = 0
        let fm = FileManager.default
        for dir in dirs {
            guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
            else { continue }
            for case let url as URL in en {
                let name = url.lastPathComponent
                if !nameContains.isEmpty {
                    let hit = name.contains(nameContains)
                    if hit != !negate { continue }
                }
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if vals?.isRegularFile == true { total += vals?.fileSize ?? 0 }
            }
        }
        return total
    }
}