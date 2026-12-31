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

    /// Default 30 (spec §3.5); 0 disables auto-clean. S1 review#4: live-
    /// updated by applySettings while background passes read it — locked.
    private let settingsLock = NSLock()
    private var _retentionDays: Int
    var retentionDays: Int {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _retentionDays }
        set { settingsLock.lock(); _retentionDays = newValue; settingsLock.unlock() }
    }
    /// Injectable clock (spec §5.1 cleanuptest: retention without waiting).
    /// Set once before any thread starts (tests); not live-updated.
    var now: () -> Date = { Date() }

    init(store: LibraryStore, index: IndexStore, vectors: ResidentVectorStore? = nil,
         retentionDays: Int = AppSettings().trash_retention_days) {
        self.store = store
        self.index = index
        self.vectors = vectors
        self._retentionDays = retentionDays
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

    /// Delete = cancel the document's process jobs → frontmatter
    /// trashed_from/trashed_at → move to trash/ → drop from index
    /// (documents/chunks/FTS/vectors/tags/links) + resident matrix.
    ///
    /// Step 2d.6 A: the WHOLE sequence runs inside ONE `index.db.critical`
    /// section, atomic against IndexerService.process's write phases (which
    /// check cancellation inside their own critical sections). Jobs are
    /// canceled FIRST, so an indexer mid-enrich aborts at its next write
    /// check instead of resurrecting a ghost row after the file is gone.
    /// Documents that were never indexed (dropped and deleted before first
    /// processing) are handled too: no index row → skip deleteDocument, but
    /// still cancel the pending job and move the file.
    @discardableResult
    func delete(docId: String) -> Bool {
        // Locate the file: the indexed path, else an inbox file carrying this
        // frontmatter id (first-run documents have no index row yet).
        var found = dbPath(docId)
        if found == nil || !FileManager.default.fileExists(atPath: found ?? "") {
            found = findUnindexedFile(docId)
        }
        guard let first = found, FileManager.default.fileExists(atPath: first) else { return false }
        do {
            try index.db.critical {
                // 1. Cancel pending/running jobs FIRST (the indexer's write
                //    phases abort cleanly on a canceled job).
                index.cancelJobs(docId: docId, stage: "process")
                // 2. Re-resolve the path inside the critical section — an
                //    indexer write phase that finished just before this one
                //    may have moved the file inbox → library.
                var path = first
                if let indexed = dbPath(docId),
                   FileManager.default.fileExists(atPath: indexed) {
                    path = indexed
                }
                let current = URL(fileURLWithPath: path)
                // 3. trashed_from/trashed_at frontmatter (body-hash guard
                //    refuses a concurrent user edit — delete then retries).
                guard let data = try? Data(contentsOf: current),
                      let fm = Frontmatter.parse(data) else {
                    throw NSError(domain: "TrashService", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "unreadable file"])
                }
                try store.updateFrontmatter(at: current,
                                            fields: [("trashed_from", path),
                                                     ("trashed_at", Self.iso.string(from: now()))],
                                            expectedBodyHash: LibraryStore.contentHash(fm.body))
                // 4. Drop from the index — chunk ids first (the resident
                //    matrix removal needs them; deleteDocument wipes chunks).
                if dbPath(docId) != nil {
                    var chunkIds: [Int] = []
                    _ = try? index.db.stmt("SELECT id FROM chunks WHERE doc_id=?")
                        .bind(1, docId).each { chunkIds.append($0.int(0)) }
                    try index.deleteDocument(id: docId)
                    for cid in chunkIds { vectors?.remove(chunkId: cid) }
                }
                // 5. Move the file — last, so a failed index drop never
                //    leaves the file in trash while still indexed.
                _ = try store.moveToTrash(current)
            }
            return true
        } catch { return false }
    }

    /// Find a not-yet-indexed document's file in inbox/ by its frontmatter id.
    private func findUnindexedFile(_ docId: String) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: store.inbox, includingPropertiesForKeys: nil) else { return nil }
        for url in entries where url.pathExtension == "md" {
            guard let data = try? Data(contentsOf: url),
                  let fm = Frontmatter.parse(data),
                  fm.string("id") == docId else { continue }
            return url.path
        }
        return nil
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
        // S1 review#3 应改 3: a jobs-table write failure must not leave the
        // document outside BOTH the trash and the index. The old comment
        // claimed "the next sweepAll re-enqueues it" — that never happens:
        // nothing calls sweepAll, and sweepAll only picks up files whose
        // body hash changed. So move the file back to its trash location
        // (the frontmatter carries trashed_from/trashed_at with it) and let
        // the user retry from the trash list.
        do { try index.enqueueJob(docId: docId, stage: "process", payload: dest.path) }
        catch {
            debugLog("TrashService: restore enqueue failed for \(docId): \(error)")
            if dest != url { try? FileManager.default.moveItem(at: dest, to: url) }
            return false
        }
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