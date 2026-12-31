import Foundation

/// Step 2c (spec §3.4): the review queue and user corrections.
///
/// Queue membership: an indexed, non-trashed, non-archived document whose
/// category is empty OR whose enrich confidence is below `confidenceThreshold`
/// (missing confidence counts as 0 — an un-rated classification deserves
/// review) AND whose `category_source` is not "user". Once the user confirms
/// or edits a document it leaves the queue for good unless they change it
/// again.
///
/// Every mutation writes the FILE frontmatter first (source of truth) and the
/// index second, each file atomically: a failed frontmatter write leaves the
/// index untouched, so batch operations are interruptible and resumable —
/// re-running picks up exactly the documents that still need the change.
///
/// Category changes also append a `corrections` row; the Indexer feeds recent
/// corrections into the next enrich prompt so classification learns the user.
final class ReviewService {
    private let store: LibraryStore
    private let index: IndexStore

    /// Default 0.6 (spec §3.4); overridable from settings at construction.
    /// S1 review#4: live-updated by applySettings while background passes
    /// read it — locked.
    private let settingsLock = NSLock()
    private var _confidenceThreshold: Double
    var confidenceThreshold: Double {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _confidenceThreshold }
        set { settingsLock.lock(); _confidenceThreshold = newValue; settingsLock.unlock() }
    }

    init(store: LibraryStore, index: IndexStore,
         confidenceThreshold: Double = AppSettings().review_confidence_threshold) {
        self.store = store
        self.index = index
        self._confidenceThreshold = confidenceThreshold
    }

    // MARK: queue

    struct QueueItem {
        var docId: String
        var title: String
        var path: String
        var category: String?
        var confidence: Double?
        /// "empty_category" | "low_confidence" — drives the UI badge.
        var reason: String
    }

    func reviewQueue() -> [QueueItem] {
        var out: [QueueItem] = []
        // `confidence IS NULL` rides along as a column so the UI can show
        // 未评分 (nil) distinctly from a stored 0.0. Zone exclusion is
        // relative to the library root (step 2e fix 6).
        let (zoneSQL, zoneVals) = IndexStore.zoneExclusion(column: "path", root: store.root)
        let sql = """
        SELECT id, title, path, category, confidence, confidence IS NULL FROM documents
        WHERE status='indexed'
          AND \(zoneSQL)
          AND COALESCE(category_source,'ai') != 'user'
          AND (category IS NULL OR category='' OR COALESCE(confidence,0) < ?)
        ORDER BY COALESCE(confidence,0) ASC, title ASC
        """
        guard let stmt = try? index.db.stmt(sql) else { return [] }
        _ = try? stmt.bindAll(zoneVals).bind(1 + zoneVals.count, confidenceThreshold).each { row in
            let category = row.string(3)
            let empty = (category ?? "").isEmpty
            out.append(QueueItem(docId: row.string(0) ?? "",
                                 title: row.string(1) ?? "",
                                 path: row.string(2) ?? "",
                                 category: category,
                                 confidence: row.int(5) == 1 ? nil : row.double(4),
                                 reason: empty ? "empty_category" : "low_confidence"))
        }
        return out
    }

    // MARK: ops

    /// "Looks fine as-is": pins the current category/tags as user-sourced so
    /// neither the queue nor re-indexing touches them again.
    func confirm(docId: String) -> Bool {
        guard let url = fileURL(docId) else { return false }
        do {
            try store.updateFrontmatter(at: url,
                                        fields: [("category_source", "user"),
                                                 ("tags_source", "user")])
        } catch { return false }
        return setSources(docId: docId, categorySource: "user", tagsSource: "user")
    }

    func batchConfirm(docIds: [String]) -> Int {
        docIds.filter { confirm(docId: $0) }.count
    }

    /// User-chosen category: frontmatter + index + a corrections row (the
    /// next enrich prompt carries it). Invalid categories (FieldSanitizer
    /// rejects: >2 levels, empty levels, >30 chars) are refused.
    @discardableResult
    func changeCategory(docId: String, new: String) -> Bool {
        let clean = FieldSanitizer.category(new)
        guard !clean.isEmpty else { return false }
        guard let url = fileURL(docId),
              let data = try? Data(contentsOf: url),
              let fm = Frontmatter.parse(data) else { return false }
        let old = dbCategory(docId: docId) ?? ""
        do {
            try store.updateFrontmatter(at: url,
                                        fields: [("category", clean), ("category_source", "user")],
                                        expectedBodyHash: LibraryStore.contentHash(fm.body))
        } catch { return false }   // body changed on disk → leave for a re-sweep
        guard setCategoryRow(docId: docId, category: clean) else { return false }
        if !old.isEmpty, old != clean {
            index.recordCorrection(docId: docId, field: "category", old: old, new: clean)
        }
        return true
    }

    /// User-chosen tags: frontmatter list + index tag rows, pinned as user.
    @discardableResult
    func changeTags(docId: String, tags: [String]) -> Bool {
        let clean = FieldSanitizer.tags(tags)
        guard let url = fileURL(docId),
              let data = try? Data(contentsOf: url),
              let fm = Frontmatter.parse(data) else { return false }
        do {
            try store.updateFrontmatter(at: url,
                                        fields: [("tags_source", "user")],
                                        listFields: [("tags", clean)],
                                        expectedBodyHash: LibraryStore.contentHash(fm.body))
        } catch { return false }
        do {
            try index.db.transaction { db in
                try db.stmt("DELETE FROM tags WHERE doc_id=?").bind(1, docId).run()
                for t in clean {
                    try db.stmt("INSERT INTO tags(doc_id,tag) VALUES(?,?)")
                        .bind(1, docId).bind(2, t).run()
                }
                try db.stmt("UPDATE documents SET tags_source='user' WHERE id=?")
                    .bind(1, docId).run()
            }
        } catch { return false }
        return true
    }

    // MARK: category tree + rename

    /// Flat (category, count) list over indexed, non-trashed documents; the
    /// UI builds the tree by splitting on "/".
    func categoryTree() -> [(category: String, count: Int)] {
        var out: [(String, Int)] = []
        let (zoneSQL, zoneVals) = IndexStore.zoneExclusion(column: "path", root: store.root)
        _ = try? index.db.stmt("""
        SELECT category, COUNT(*) FROM documents
        WHERE status='indexed' AND category IS NOT NULL AND category != ''
          AND \(zoneSQL)
        GROUP BY category ORDER BY category
        """).bindAll(zoneVals).each { out.append(($0.string(0) ?? "", $0.int(1))) }
        return out
    }

    struct RenameResult {
        /// Files fully updated (frontmatter + index) in THIS run.
        var renamed = 0
        /// Doc ids whose frontmatter write failed this run (left untouched;
        /// a re-run retries exactly these).
        var failed: [String] = []
        /// Documents still carrying the old category afterwards (0 = done).
        var remaining = 0
    }

    /// Batch rename, atomic per file, interruptible and resumable:
    /// `shouldContinue` is checked BEFORE each file, so returning false stops
    /// the batch cleanly; re-running with the same (from, to) picks up the
    /// remainder (the query itself is the resume point). Every renamed file
    /// is recorded as user-sourced and appends a corrections row.
    @discardableResult
    func renameCategory(from: String, to: String,
                        shouldContinue: () -> Bool = { true }) -> RenameResult {
        var r = RenameResult()
        guard !from.isEmpty, !to.isEmpty, from != to else {
            r.remaining = countDocs(category: from)
            return r
        }
        for id in docIds(category: from) {
            if !shouldContinue() { break }
            if changeCategory(docId: id, new: to) { r.renamed += 1 }
            else { r.failed.append(id) }
        }
        r.remaining = countDocs(category: from)
        return r
    }

    // MARK: internals

    private func fileURL(_ docId: String) -> URL? {
        guard var path = dbPath(docId) else { return nil }
        // The indexed path can be stale (manual move); fall back to a
        // filename scan like the Indexer does.
        if !FileManager.default.fileExists(atPath: path) {
            guard let repaired = repairPath(named: (path as NSString).lastPathComponent) else { return nil }
            path = repaired
            _ = try? index.db.stmt("UPDATE documents SET path=? WHERE id=?")
                .bind(1, repaired).bind(2, docId).run()
        }
        return URL(fileURLWithPath: path)
    }

    private func repairPath(named: String) -> String? {
        for root in [store.library, store.topics, store.inbox] {
            guard let e = FileManager.default.enumerator(at: root,
                                                         includingPropertiesForKeys: nil) else { continue }
            for case let u as URL in e where u.lastPathComponent == named { return u.path }
        }
        return nil
    }

    private func dbPath(_ docId: String) -> String? {
        var path: String?
        _ = try? index.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, docId).each { path = $0.string(0) }
        return path
    }

    private func dbCategory(docId: String) -> String? {
        var category: String?
        _ = try? index.db.stmt("SELECT category FROM documents WHERE id=?")
            .bind(1, docId).each { category = $0.string(0) }
        return category
    }

    private func setCategoryRow(docId: String, category: String) -> Bool {
        do {
            let n = try index.db.stmt("UPDATE documents SET category=?, category_source='user' WHERE id=?")
                .bind(1, category).bind(2, docId).run()
            return n > 0
        } catch { return false }
    }

    private func setSources(docId: String, categorySource: String, tagsSource: String) -> Bool {
        do {
            let n = try index.db.stmt("UPDATE documents SET category_source=?, tags_source=? WHERE id=?")
                .bind(1, categorySource).bind(2, tagsSource).bind(3, docId).run()
            return n > 0
        } catch { return false }
    }

    /// Non-trashed documents currently carrying exactly `category`.
    private func docIds(category: String) -> [String] {
        var out: [String] = []
        guard !category.isEmpty else { return out }
        let (zoneSQL, zoneVals) = IndexStore.zoneExclusion(column: "path", root: store.root)
        _ = try? index.db.stmt("""
        SELECT id FROM documents
        WHERE category=? AND status='indexed' AND \(zoneSQL)
        ORDER BY id
        """).bind(1, category).bindAll(zoneVals, from: 2).each { out.append($0.string(0) ?? "") }
        return out
    }

    private func countDocs(category: String) -> Int {
        guard !category.isEmpty else { return 0 }
        var n = 0
        let (zoneSQL, zoneVals) = IndexStore.zoneExclusion(column: "path", root: store.root)
        _ = try? index.db.stmt("""
        SELECT COUNT(*) FROM documents
        WHERE category=? AND status='indexed' AND \(zoneSQL)
        """).bind(1, category).bindAll(zoneVals, from: 2).each { n = $0.int(0) }
        return n
    }
}