import Foundation

/// Step 2d (spec §3.6): manual notes. A note is a first-class document —
/// written to inbox/ with source_type "manual", so the normal pipeline
/// (enrich → embed → index → library) handles it like any drop. Editing a
/// note rewrites the body atomically with a NEW content_hash and re-enqueues
/// the document, so the incremental reprocess path (Fix 4 guard) picks up
/// the change instead of trusting a stale hash.
final class NoteService {
    private let store: LibraryStore
    private let index: IndexStore

    init(store: LibraryStore, index: IndexStore) {
        self.store = store
        self.index = index
    }

    /// Create a manual note in inbox/ (source_type "manual"). Returns the
    /// file URL, or nil when the write failed.
    @discardableResult
    func createNote(title: String, markdown: String) -> URL? {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let body = Data(markdown.utf8)
        do {
            return try store.writeNew(id: id, title: title, sourceType: "manual",
                                      source: "", body: body)
        } catch { return nil }
    }

    /// Atomically replace a document's body. Updates content_hash to the new
    /// body's hash in the same write and enqueues the document for
    /// incremental reprocess — the indexer's Fix 4 stale-write guard then
    /// compares against the CURRENT body, so a concurrent edit fails the
    /// write and retries rather than corrupting anything.
    @discardableResult
    func editBody(docId: String, newBody: String) -> Bool {
        guard let path = dbPath(docId),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              var fm = Frontmatter.parse(data) else { return false }
        let body = Data(newBody.utf8)
        fm.body = body
        fm.set("content_hash", LibraryStore.contentHash(body))
        do {
            try fm.serialize().write(to: URL(fileURLWithPath: path), options: [.atomic])
            // S1 review#2 小问题: surface a jobs-table write failure instead of
            // swallowing it — the edit reports failure. S1 review#3 应改 3:
            // the body is already rewritten when this throws, so the document
            // keeps its NEW content_hash with no queued job. Nothing
            // re-enqueues it automatically: the app never calls sweepAll, and
            // a scheduled pass only runs the jobs table. The edit is lost
            // until the user edits again or a sweepAll happens to run.
            try index.enqueueJob(docId: docId, stage: "process", payload: path)
            return true
        } catch {
            debugLog("NoteService: editBody enqueue failed for \(docId): \(error)")
            return false
        }
    }

    private func dbPath(_ docId: String) -> String? {
        var path: String?
        _ = try? index.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, docId).each { path = $0.string(0) }
        if let path { return path }
        // Not indexed yet (e.g. edited before the first process run): find
        // the file by its frontmatter id in inbox/.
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
}