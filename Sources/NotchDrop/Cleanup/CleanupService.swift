import Foundation

/// Step 2d (spec §3.5): cleanup suggestions — every method here only
/// SUGGESTS; nothing moves without an explicit user action (merge/archive/
/// keepBoth). Suspected duplicates come from doc-level mean-vector cosine
/// similarity (≥ threshold, default 0.95); cold documents (no hits, nothing
/// opened for `coldDays`) are suggested for archiving. Archiving moves the
/// file to archive/ and syncs the index path — search excludes archive/ by
/// default (SearchFilters.includeArchive opts back in).
final class CleanupService {
    private let store: LibraryStore
    private let index: IndexStore
    private let trash: TrashService

    /// Doc-level mean-vector cosine at/above which a pair is suspected
    /// duplicate (default 0.95, spec §3.5).
    var duplicateThreshold: Double
    /// Cold-document gate in days (default 90).
    var coldDays: Int
    /// Injectable clock (tests).
    var now: () -> Date = { Date() }

    init(store: LibraryStore, index: IndexStore, trash: TrashService,
         duplicateThreshold: Double = AppSettings().duplicate_similarity_threshold,
         coldDays: Int = AppSettings().archive_cold_days) {
        self.store = store
        self.index = index
        self.trash = trash
        self.duplicateThreshold = duplicateThreshold
        self.coldDays = coldDays
    }

    // MARK: suspected duplicates

    struct DuplicatePair {
        var docIdA: String
        var titleA: String
        var docIdB: String
        var titleB: String
        var similarity: Double
    }

    /// Pairs of active (indexed, non-trash, non-archive) documents whose
    /// mean chunk vectors agree at ≥ `duplicateThreshold`. Dismissed pairs
    /// ("keep both") never reappear. Exact-content duplicates are already
    /// handled at ingest (content_hash → also_from + trash), so this is for
    /// NEAR duplicates with different bodies.
    func suggestDuplicates(limit: Int = 20) -> [DuplicatePair] {
        let model = index.embeddingModel
        guard !model.isEmpty else { return [] }
        var docs: [(id: String, title: String, vec: [Float])] = []
        for (id, title) in activeDocs() {
            guard let v = meanVector(docId: id, model: model),
                  Self.norm(v) > 0 else { continue }
            docs.append((id, title, Self.normalize(v)))
        }
        var pairs: [DuplicatePair] = []
        for i in docs.indices {
            for j in (i + 1)..<docs.count {
                let cos = Self.dot(docs[i].vec, docs[j].vec)   // both normalized
                guard Double(cos) >= duplicateThreshold else { continue }
                if index.isDismissed(docs[i].id, docs[j].id) { continue }
                pairs.append(DuplicatePair(docIdA: docs[i].id, titleA: docs[i].title,
                                           docIdB: docs[j].id, titleB: docs[j].title,
                                           similarity: Double(cos)))
            }
        }
        return pairs.sorted { $0.similarity > $1.similarity }.prefix(limit).map { $0 }
    }

    /// "Keep both": the pair is dismissed permanently (survives rebuilds —
    /// it is user intent, not file state).
    func keepBoth(_ a: String, _ b: String) {
        index.dismissPair(a, b)
    }

    /// Merge a suspected-duplicate pair: the kept document gains the other's
    /// source in `also_from` (frontmatter), the other goes to trash (with
    /// trashed_from/trashed_at, index + vectors dropped via TrashService),
    /// and the pair is dismissed so it never reappears.
    @discardableResult
    func merge(keepId: String, trashId: String) -> Bool {
        guard keepId != trashId,
              let keepPath = dbPath(keepId),
              FileManager.default.fileExists(atPath: keepPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: keepPath)),
              let fm = Frontmatter.parse(data) else { return false }
        // The trashed doc's provenance (source, else its file path) lands in
        // the kept doc's also_from list.
        let lostSource = dbSource(trashId) ?? dbPath(trashId) ?? trashId
        var also = fm.list("also_from") ?? []
        if !also.contains(lostSource) { also.append(lostSource) }
        do {
            try store.updateFrontmatter(at: URL(fileURLWithPath: keepPath),
                                        fields: [], listFields: [("also_from", also)],
                                        expectedBodyHash: LibraryStore.contentHash(fm.body))
        } catch { return false }
        guard trash.delete(docId: trashId) else { return false }
        index.recordCorrection(docId: keepId, field: "merge", old: trashId, new: keepId)
        index.dismissPair(keepId, trashId)
        return true
    }

    // MARK: cold documents → archive suggestions

    struct ColdDoc {
        var docId: String
        var title: String
        /// last_opened when present, else indexed_at — last known activity.
        var lastActivity: Date?
        var hitCount: Int
    }

    /// Active documents with zero hits whose last activity is older than
    /// `coldDays`. Suggestion only — `archive(docId:)` is the action.
    func suggestColdDocs(limit: Int = 50) -> [ColdDoc] {
        let cutoff = Int(now().addingTimeInterval(-Double(coldDays) * 86400)
            .timeIntervalSince1970)
        var out: [ColdDoc] = []
        let (zoneSQL, zoneVals) = IndexStore.zoneExclusion(column: "path", root: store.root)
        _ = try? index.db.stmt("""
        SELECT id, title, COALESCE(last_opened, indexed_at), COALESCE(hit_count, 0)
        FROM documents
        WHERE status='indexed'
          AND \(zoneSQL)
          AND COALESCE(hit_count, 0) = 0
          AND COALESCE(last_opened, indexed_at) < ?
        ORDER BY COALESCE(last_opened, indexed_at) ASC
        LIMIT ?
        """).bindAll(zoneVals).bind(1 + zoneVals.count, cutoff)
            .bind(2 + zoneVals.count, limit).each { row in
            let epoch = row.int(2)
            out.append(ColdDoc(docId: row.string(0) ?? "", title: row.string(1) ?? "",
                               lastActivity: epoch > 0 ? Date(timeIntervalSince1970: Double(epoch)) : nil,
                               hitCount: row.int(3)))
        }
        return out
    }

    // MARK: archive

    /// Move an indexed document to archive/ and sync documents.path (search
    /// excludes archive/ by default; includeArchive opts back in). The file
    /// stays indexed — archiving is a location change, not a deletion.
    @discardableResult
    func archive(docId: String) -> Bool {
        guard let path = dbPath(docId),
              !IndexStore.pathInZone(path, root: store.root, zone: "archive"),
              FileManager.default.fileExists(atPath: path) else { return false }
        let url = URL(fileURLWithPath: path)
        let dest = store.archiveDir.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: store.archiveDir,
                                                    withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: dest)
            let n = try index.db.stmt("UPDATE documents SET path=? WHERE id=?")
                .bind(1, dest.path).bind(2, docId).run()
            return n > 0
        } catch {
            // Move succeeded but the index write failed → put the file back.
            try? FileManager.default.moveItem(at: dest, to: url)
            return false
        }
    }

    // MARK: internals

    /// Active documents (indexed, outside trash/ and archive/).
    private func activeDocs() -> [(String, String)] {
        var out: [(String, String)] = []
        let (zoneSQL, zoneVals) = IndexStore.zoneExclusion(column: "path", root: store.root)
        _ = try? index.db.stmt("""
        SELECT id, title FROM documents
        WHERE status='indexed' AND \(zoneSQL)
        ORDER BY id
        """).bindAll(zoneVals).each { out.append(($0.string(0) ?? "", $0.string(1) ?? "")) }
        return out
    }

    /// Mean of a document's chunk vectors for `model` (DB vectors table —
    /// works after a reload, no resident matrix needed). nil when the
    /// document has no vectors for that model.
    func meanVector(docId: String, model: String) -> [Float]? {
        var sums: [Float]?
        var n = 0
        _ = try? index.db.stmt("""
        SELECT v.vec FROM vectors v JOIN chunks c ON c.id = v.chunk_id
        WHERE c.doc_id=? AND v.model=?
        """).bind(1, docId).bind(2, model).each { row in
            guard let blob = row.data(0) else { return }
            let vec = EmbeddingCache.decode(blob, dim: blob.count / 4)   // f32 LE
            if sums == nil { sums = [Float](repeating: 0, count: vec.count) }
            for (i, x) in vec.enumerated() where i < sums!.count { sums![i] += x }
            n += 1
        }
        guard let s = sums, n > 0 else { return nil }
        return s.map { $0 / Float(n) }
    }

    private func dbPath(_ docId: String) -> String? {
        var path: String?
        _ = try? index.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, docId).each { path = $0.string(0) }
        return path
    }

    private func dbSource(_ docId: String) -> String? {
        var s: String?
        _ = try? index.db.stmt("SELECT source FROM documents WHERE id=?")
            .bind(1, docId).each { s = $0.string(0) }
        return s
    }

    // MARK: vector math

    static func norm(_ v: [Float]) -> Float {
        var s: Float = 0
        for x in v { s += x * x }
        return sqrt(s)
    }

    static func normalize(_ v: [Float]) -> [Float] {
        let n = norm(v)
        guard n > 0 else { return v }
        return v.map { $0 / n }
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var s: Float = 0
        for (x, y) in zip(a, b) { s += x * y }
        return s
    }
}