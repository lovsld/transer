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
    ///
    /// S3 item 7: locked like `retentionDays`, because the daily auto-clean
    /// pass now runs on a background queue and reads it there.
    private let clockLock = NSLock()
    private var _now: () -> Date = { Date() }
    var now: () -> Date {
        get { clockLock.lock(); defer { clockLock.unlock() }; return _now }
        set { clockLock.lock(); _now = newValue; clockLock.unlock() }
    }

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
                // 3. Body-hash guard (fix 4): a user edit landing between the
                //    read and the write fails the move so delete retries.
                guard let data = try? Data(contentsOf: current),
                      let fm = Frontmatter.parse(data) else {
                    throw NSError(domain: "TrashService", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "unreadable file"])
                }
                let bodyHash = LibraryStore.contentHash(fm.body)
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
                //    leaves the file in trash while still indexed. S3 item 1:
                //    moveToTrash writes trashed_from/trashed_at itself, from
                //    the injectable clock, so delete and the indexer's dedup
                //    path record the same two fields the same way.
                _ = try store.moveToTrash(current, from: path, trashedAt: now(),
                                          expectedBodyHash: bodyHash)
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
        // S3 review 第 1 轮 应改 6: the file is out of the trash but not
        // indexed yet — if clearing the trash fields fails, the document
        // falls into neither the trash nor the index (两头落空). Same
        // contract as the enqueue-failure path below: put it back where it
        // was and let the user retry from the trash list. The frontmatter
        // still carries trashed_from/trashed_at, so it still shows there.
        do {
            // S3 item 1: the file is out of the trash, so the two trash fields
            // go with it. Leaving them behind makes the restored document read
            // as trashed — purgeExpired would still count it, and the next
            // dedup pass would trash it again.
            try store.clearTrashFields(at: dest)
        } catch {
            debugLog("TrashService: restore clearTrashFields failed for \(docId): \(error)")
            if dest != url { try? FileManager.default.moveItem(at: dest, to: url) }
            return false
        }
        // S3 item 4 (plan §8 default: a restored duplicate counts as "keep
        // both"): the dedup path appended this file's original path to the
        // survivor's `also_from`. Finding that document is how restore knows
        // which pair to dismiss, so the two never merge again.
        if !from.isEmpty, let survivor = survivorId(forTrashedFrom: from) {
            index.dismissPair(docId, survivor)
        }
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
    ///
    /// S3: two guards before a file is removed for good. The timestamp must
    /// be the one recorded in frontmatter — `trashList()`'s mtime fallback is
    /// for display only, and leaning on it is what would delete a 60-day-old
    /// file seconds after auto-clean was first enabled. And the path must
    /// still be inside THIS library's trash/, so a stale row or a moved
    /// directory cannot make the purge reach outside it.
    ///
    /// S3 review 第 1 轮 必改 2: the due date is `max(trashed_at, 启用时间)`
    /// — see the activation-window section below.
    @discardableResult
    func purgeExpired() -> Int { purgeExpired(candidates: trashFiles()) }

    // MARK: auto-clean activation window (S3 review 第 1 轮 必改 2)

    /// The moment auto-clean was first enabled, stamped in the index's meta
    /// table. Files already sitting in the trash when cleanup is enabled get
    /// their retention window from THIS day — enabling the 30-day retention
    /// must never mean "today, delete everything older than 30 days".
    static let cleanActivatedKey = "trash_autoclean_activated_at"

    /// S3 review 第 2 轮 必改 2: reading the stamp has three outcomes and
    /// only one of them may delete. "Unreadable" (DB error, or a value the
    /// clock cannot parse) must never degrade into distantPast — that is
    /// exactly the "delete everything at once" the stamp exists to prevent.
    enum CleanActivation {
        case absent          // never stamped: the recorded trashed_at alone decides
        case stamped(Date)   // the activation moment
        case unreadable      // cannot be verified: do not delete
    }

    func cleanActivation() -> CleanActivation {
        let s: String?
        do { s = try index.metaValue(Self.cleanActivatedKey) }
        catch {
            debugLog("TrashService: activation stamp unreadable (\(error))")
            return .unreadable
        }
        guard let raw = s else { return .absent }
        guard let d = Self.iso.date(from: raw) else { return .unreadable }
        return .stamped(d)
    }

    /// The activation stamp; nil = auto-clean never ran (or the stamp was
    /// lost with a rebuilt index): the recorded trashed_at alone decides.
    /// An UNREADABLE stamp also reads nil here — but the purge path must
    /// not use this: it switches on `cleanActivation()` so unreadable means
    /// "delete nothing", not "delete on distantPast".
    func cleanActivatedAt() -> Date? {
        if case .stamped(let d) = cleanActivation() { return d }
        return nil
    }

    /// Stamps the activation time when none exists yet. The REAL clock — the
    /// activation moment is a fact about the world, not something the
    /// injectable test clock should move; tests that need a different window
    /// pin it with `setCleanActivated`. Idempotent: an existing stamp is
    /// never moved.
    ///
    /// S3 review 第 2 轮 必改 2: true only when the stamp is present and
    /// readable, or was just recorded now. false = the caller must not
    /// purge: without a verifiable activation moment "delete expired"
    /// degrades into "delete everything".
    @discardableResult
    func ensureCleanActivated() -> Bool {
        switch cleanActivation() {
        case .stamped: return true
        case .unreadable: return false
        case .absent: return setCleanActivated(Date())
        }
    }

    /// Test seam: pins the activation stamp (e.g. 60 days ago, so the window
    /// has already elapsed for files older than that). S3 review 第 2 轮
    /// 必改 2: reports whether the stamp was actually recorded — a failed
    /// write must stop the pass instead of passing a missing stamp along.
    @discardableResult
    func setCleanActivated(_ date: Date) -> Bool {
        do {
            try index.setMeta(Self.cleanActivatedKey, Self.iso.string(from: date))
            return true
        } catch {
            debugLog("TrashService: activation stamp write failed (\(error))")
            return false
        }
    }

    /// S3 review 第 2 轮 必改 2: when auto-clean is turned OFF (days back
    /// to 0) the stamp goes with it — a later re-enable gives already-
    /// trashed files a FRESH window instead of resuming a months-old one.
    /// Best-effort: with days = 0 nothing is purged anyway, so a failed
    /// clear cannot delete anything on this pass.
    func clearCleanActivated() {
        do { try index.clearMeta(Self.cleanActivatedKey) }
        catch { debugLog("TrashService: activation stamp clear failed (\(error))") }
    }

    /// The seam the containment guard is tested through. The daily pass hands
    /// this the trash enumeration, so every candidate is inside trash/ by
    /// construction and removing the guard below changes nothing observable —
    /// the test passes a candidate from OUTSIDE trash/ and asserts it survives.
    func purgeExpired(candidates: [(URL, Frontmatter)]) -> Int {
        guard retentionDays > 0 else { return 0 }
        // Capture the clock once: the daily pass runs on a background queue
        // and must not see "now" move between the cutoff and the comparison.
        let clock = now()
        let cutoff = clock.addingTimeInterval(-Double(retentionDays) * 86400)
        // S3 review 第 1 轮 必改 2: a file's due date is max(trashed_at,
        // activation) — already-trashed files get a fresh window when
        // cleanup is enabled.
        // S3 review 第 2 轮 必改 2: an UNREADABLE stamp is not "no stamp" —
        // falling back to distantPast would wipe files the window exists to
        // protect, so nothing is due this pass. Absent (never stamped, or a
        // direct purgeExpired call in tests) keeps the round-1 behaviour:
        // the recorded timestamp alone decides.
        let activated: Date
        switch cleanActivation() {
        case .absent: activated = .distantPast
        case .stamped(let d): activated = d
        case .unreadable: return 0
        }
        var n = 0
        for (url, fm) in candidates {
            // S4 review 第 2 轮 必改 1: 自动清理只处理带 NotchDrop `id`
            // 的文档。用户自己的 .md 恰好躺在 trash/ 里（把已有文件夹
            // 当库选进来的场景）没有 id——一律不碰，永久删除前必须有
            // 证据这是 NotchDrop 管理的文档。
            guard let id = fm.string("id"), !id.isEmpty else { continue }
            // No valid trashed_at → not due. backStampMissingTimestamps()
            // gives these a clock on the next pass; until then they stay.
            guard let at = Self.iso.date(from: fm.string("trashed_at") ?? "") else { continue }
            // A timestamp in the future (the user moved the system clock) is
            // not yet due — `effective < cutoff` excludes it by construction.
            guard max(at, activated) < cutoff else { continue }
            guard isInsideTrash(url.path) else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { n += 1 }
        }
        return n
    }

    /// S3 item 6: files that entered trash/ before the timestamps existed
    /// carry no valid `trashed_at`. Deleting them on their modification time
    /// would wipe a 60-day-old file the moment auto-clean was first enabled,
    /// so they are back-stamped with the current time and the retention
    /// window starts from that day (plan §8 default). Returns how many were
    /// stamped.
    @discardableResult
    func backStampMissingTimestamps() -> Int {
        let clock = now()
        var n = 0
        for (url, fm) in trashFiles() {
            // S4 review 第 2 轮 必改 1: 补时间戳同样只处理带 NotchDrop
            // `id` 的文档——用户的文件不补戳，也就永远不会到期被删。
            guard let id = fm.string("id"), !id.isEmpty else { continue }
            guard Self.iso.date(from: fm.string("trashed_at") ?? "") == nil else { continue }
            guard (try? store.updateFrontmatter(at: url,
                                                fields: [("trashed_at",
                                                          Self.iso.string(from: clock))])) != nil
            else { continue }
            n += 1
        }
        return n
    }

    /// S3: the path must be inside this library's trash/ before anything is
    /// deleted for good. Internal (not private) so the guard itself has a
    /// test — a purge that reaches outside trash/ is the one failure mode
    /// here that cannot be undone.
    func isInsideTrash(_ path: String) -> Bool {
        let resolved = (path as NSString).standardizingPath
        let trash = store.trash.path
        return resolved == trash || resolved.hasPrefix(trash + "/")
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

    /// S3 item 4: the document that absorbed this file when it was trashed as
    /// a duplicate. The dedup path appended the trashed file's original path
    /// to the survivor's `also_from` frontmatter list; scanning the indexed
    /// documents for that path is the only link left, because the index row
    /// of the trashed file is gone.
    private func survivorId(forTrashedFrom path: String) -> String? {
        var ids: [String] = []
        _ = try? index.db.stmt("SELECT id FROM documents").each { if let id = $0.string(0) { ids.append(id) } }
        for id in ids {
            guard let p = dbPath(id) else { continue }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
                  let fm = Frontmatter.parse(data),
                  (fm.list("also_from") ?? []).contains(path) else { continue }
            return id
        }
        return nil
    }

    static let iso = ISO8601DateFormatter()
}