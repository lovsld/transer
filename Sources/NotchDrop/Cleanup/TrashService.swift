import Foundation

/// Step 2d (spec §3.5): the trash. Delete NEVER removes a file outright —
/// it moves it to `trash/` with `trashed_from`/`trashed_at` frontmatter and
/// drops the document from the index (search + vectors), so it stops being
/// findable immediately. Restore moves the file back to its original
/// location and re-enqueues it for indexing. Retention auto-clean purges
/// entries older than `retentionDays` (injectable clock for tests); emptying
/// the trash requires an explicit confirmation (the UI asks twice — the
/// service refuses to empty unless `confirmed` is true).
final class TrashService {
    private let store: LibraryStore
    private let index: IndexStore
    /// Resident vector matrix — deleted docs' chunk vectors are dropped from
    /// it too, so vector search stops seeing them without a reload.
    private let vectors: ResidentVectorStore?

    /// Default 30 (spec §3.5); 0 disables auto-clean.
    var retentionDays: Int
    /// Injectable clock (spec §5.1 cleanuptest: retention without waiting).
    var now: () -> Date = { Date() }

    init(store: LibraryStore, index: IndexStore, vectors: ResidentVectorStore? = nil,
         retentionDays: Int = AppSettings().trash_retention_days) {
        self.store = store
        self.index = index
        self.vectors = vectors
        self.retentionDays = retentionDays
    }

    struct TrashedItem {
        var docId: String
        var title: String
        /// Path INSIDE trash/ (the moved file).
        var trashPath: String
        var trashedFrom: String
        var trashedAt: Date?
    }

    // MARK: ops

    /// Delete = frontmatter trashed_from/trashed_at → move to trash/ → drop
    /// from index (documents/chunks/FTS/vectors/tags/links) + resident matrix.
    @discardableResult
    func delete(docId: String) -> Bool {
        guard let path = dbPath(docId), FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let fm = Frontmatter.parse(data) else { return false }
        let url = URL(fileURLWithPath: path)
        do {
            try store.updateFrontmatter(at: url,
                                        fields: [("trashed_from", path),
                                                 ("trashed_at", Self.iso.string(from: now()))],
                                        expectedBodyHash: LibraryStore.contentHash(fm.body))
        } catch { return false }   // body changed on disk → leave it alone
        // Chunk ids BEFORE the index drop — the resident matrix removal needs
        // them and deleteDocument wipes the chunks table.
        var chunkIds: [Int] = []
        _ = try? index.db.stmt("SELECT id FROM chunks WHERE doc_id=?")
            .bind(1, docId).each { chunkIds.append($0.int(0)) }
        do {
            _ = try store.moveToTrash(url)
            try index.deleteDocument(id: docId)
        } catch { return false }
        for cid in chunkIds { vectors?.remove(chunkId: cid) }
        return true
    }

    /// Restore: move the file back to its `trashed_from` directory (library
    /// fallback when the original location is gone) and re-enqueue it for
    /// indexing — the document becomes searchable again once the indexer runs.
    @discardableResult
    func restore(docId: String) -> Bool {
        guard let (url, fm) = findTrashed(docId) else { return false }
        let from = fm.string("trashed_from") ?? ""
        var destDir = store.library
        var name = url.lastPathComponent
        if !from.isEmpty {
            let dir = (from as NSString).deletingLastPathComponent
            if FileManager.default.fileExists(atPath: dir) { destDir = URL(fileURLWithPath: dir) }
            let original = (from as NSString).lastPathComponent
            if !original.isEmpty { name = original }
        }
        let dest = destDir.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: dest)
        } catch { return false }
        index.enqueueJob(docId: docId, stage: "process", payload: dest.path)
        return true
    }

    /// Everything currently in trash/, oldest first.
    func trashList() -> [TrashedItem] {
        var out: [TrashedItem] = []
        for (url, fm) in trashFiles() {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let mtime = attrs?[.modificationDate] as? Date
            out.append(TrashedItem(docId: fm.string("id") ?? url.deletingPathExtension().lastPathComponent,
                                   title: fm.string("title") ?? url.lastPathComponent,
                                   trashPath: url.path,
                                   trashedFrom: fm.string("trashed_from") ?? "",
                                   trashedAt: Self.iso.date(from: fm.string("trashed_at") ?? "") ?? mtime))
        }
        return out.sorted { ($0.trashedAt ?? .distantPast) < ($1.trashedAt ?? .distantPast) }
    }

    /// Retention auto-clean (spec §3.5): permanently delete entries trashed
    /// more than `retentionDays` ago. Returns how many were purged. 0 days
    /// (or a negative cutoff) disables it.
    @discardableResult
    func purgeExpired() -> Int {
        guard retentionDays > 0 else { return 0 }
        let cutoff = now().addingTimeInterval(-Double(retentionDays) * 86400)
        var n = 0
        for item in trashList() {
            guard let at = item.trashedAt, at < cutoff else { continue }
            if (try? FileManager.default.removeItem(atPath: item.trashPath)) != nil { n += 1 }
        }
        return n
    }

    enum EmptyResult {
        /// Not confirmed yet — the UI shows `trashConfirmEmpty(count)` and
        /// asks again before calling with `confirmed: true` (double confirm).
        case needsConfirmation(count: Int)
        case emptied(count: Int)
    }

    /// Empty the trash. Never deletes without an explicit confirmation.
    func emptyTrash(confirmed: Bool) -> EmptyResult {
        let files = trashFiles().map(\.0)
        guard confirmed else { return .needsConfirmation(count: files.count) }
        var n = 0
        for url in files {
            if (try? FileManager.default.removeItem(at: url)) != nil { n += 1 }
        }
        return .emptied(count: n)
    }

    // MARK: internals

    private func trashFiles() -> [(URL, Frontmatter)] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: store.trash, includingPropertiesForKeys: nil) else { return [] }
        var out: [(URL, Frontmatter)] = []
        for url in entries where url.pathExtension == "md" {
            guard let data = try? Data(contentsOf: url),
                  let fm = Frontmatter.parse(data) else { continue }
            out.append((url, fm))
        }
        return out
    }

    /// Find a trashed file by its document id (the index row is gone after
    /// delete, so the frontmatter id inside trash/ is the lookup key).
    private func findTrashed(_ docId: String) -> (URL, Frontmatter)? {
        trashFiles().first {
            ($0.1.string("id") ?? "") == docId
        }
    }

    private func dbPath(_ docId: String) -> String? {
        var path: String?
        _ = try? index.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, docId).each { path = $0.string(0) }
        return path
    }

    static let iso = ISO8601DateFormatter()
}