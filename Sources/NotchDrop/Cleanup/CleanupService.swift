import Foundation
import Accelerate

/// Step 2d (spec §3.5): cleanup suggestions — every method here only
/// SUGGESTS; nothing moves without an explicit user action (merge/archive/
/// keepBoth). Suspected duplicates come from doc-level mean-vector cosine
/// similarity (≥ threshold, default 0.95); cold documents (no hits, nothing
/// opened for `coldDays`) are suggested for archiving. Archiving moves the
/// file to archive/ and syncs the index path — search excludes archive/ by
/// default (SearchFilters.includeArchive opts back in).
///
/// Step 2f fix §2: mean vectors live in the index cache table
/// (doc_mean_vectors, maintained by IndexerService); similarity is computed
/// with BLOCKED cblas_sgemm (upper blocks only — the Gram matrix is
/// symmetric) instead of a per-document DB round-trip plus a scalar O(n²)·dim
/// loop. The service keeps an in-memory matrix + pair cache: first call does
/// a full build (10k×768 ≈ 77 GFLOP, target < 5s), later calls recompute
/// only rows whose updated_at passed the watermark (target < 200ms for 10
/// new docs). All model-side callers run on the serial bgQueue; CLI callers
/// are single-threaded — the cache needs no lock.
final class CleanupService {
    private let store: LibraryStore
    private let index: IndexStore
    private let trash: TrashService

    /// Doc-level mean-vector cosine at/above which a pair is suspected
    /// duplicate (default 0.95, spec §3.5).
    private let settingsLock = NSLock()
    private var _duplicateThreshold: Double
    var duplicateThreshold: Double {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _duplicateThreshold }
        set { settingsLock.lock(); _duplicateThreshold = newValue; settingsLock.unlock() }
    }
    /// Cold-document gate in days (default 90).
    private var _coldDays: Int
    var coldDays: Int {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _coldDays }
        set { settingsLock.lock(); _coldDays = newValue; settingsLock.unlock() }
    }
    /// Injectable clock (tests).
    var now: () -> Date = { Date() }

    init(store: LibraryStore, index: IndexStore, trash: TrashService,
         duplicateThreshold: Double = AppSettings().duplicate_similarity_threshold,
         coldDays: Int = AppSettings().archive_cold_days) {
        self.store = store
        self.index = index
        self.trash = trash
        self._duplicateThreshold = duplicateThreshold
        self._coldDays = coldDays
    }

    // MARK: suspected duplicates

    struct DuplicatePair {
        var docIdA: String
        var titleA: String
        var docIdB: String
        var titleB: String
        var similarity: Double
    }

    /// In-memory duplicate cache: the normalized mean-vector matrix (row
    /// order == doc-id order), all pairs ≥ threshold, and the updated_at
    /// watermark they were built from. Titles are resolved at READ time from
    /// `titles` (a document renamed between builds never shows a stale title).
    private struct DupCache {
        var built = false
        var model = ""
        var threshold: Double = 0
        var dim = 0
        var ids: [String] = []
        var titles: [String: String] = [:]
        var mat: [Float] = []
        var pairs: [DuplicatePair] = []
        var watermark = 0
        /// Active documents with a mean row when the cache was built — the
        /// second staleness probe (archive/trash/merge drift).
        var activeCount = 0
    }
    private var cache = DupCache()

    /// Drop the cached matrix/pairs — the next suggestDuplicates does a full
    /// build (a threshold change rebuilds on its own; tests use this).
    func invalidateDuplicateCache() { cache = DupCache() }

    /// Normalized "a\0b" pair key (matches IndexStore.dismissPair's storage).
    static func pairKey(_ a: String, _ b: String) -> String {
        a < b ? a + "\u{0}" + b : b + "\u{0}" + a
    }

    /// Pairs of active (indexed, non-trash, non-archive) documents whose
    /// mean chunk vectors agree at ≥ `duplicateThreshold`. Dismissed pairs
    /// ("keep both") never reappear. Exact-content duplicates are already
    /// handled at ingest (content_hash → also_from + trash), so this is for
    /// NEAR duplicates with different bodies.
    ///
    /// Step 2f fix §2: full build on first call / cache invalidation, then
    /// incremental (changed rows only) while the index watermark is fresh.
    func suggestDuplicates(limit: Int = 20) -> [DuplicatePair] {
        let model = index.embeddingModel
        guard !model.isEmpty else { return [] }
        rebuildIfStale(model: model)
        let dismissed = index.dismissedSet()
        return cache.pairs
            .filter { !dismissed.contains(Self.pairKey($0.docIdA, $0.docIdB)) }
            .sorted { $0.similarity > $1.similarity }
            .prefix(limit)
            .map { p in
                var q = p
                q.titleA = cache.titles[p.docIdA] ?? ""
                q.titleB = cache.titles[p.docIdB] ?? ""
                return q
            }
    }

    private func rebuildIfStale(model: String) {
        guard cache.built, cache.model == model, cache.threshold == duplicateThreshold
        else { fullBuild(model: model); return }
        // Two cheap SQL aggregates decide whether ANY recomputation is
        // needed: the updated_at watermark (docs changed) and the active
        // mean-row count (docs entered/left the active set).
        let wm = index.meanWatermark(model: model)
        let active = index.activeMeanRowCount(model: model, root: store.root)
        guard wm > cache.watermark || active != cache.activeCount else { return }
        incrementalBuild(model: model)
    }

    private func fullBuild(model: String) {
        // Legacy libraries (indexed before §2): aggregate the missing mean
        // rows once — per-doc short transactions on the caller's queue.
        for docId in index.meanRowsMissingFor(model: model) {
            try? index.refreshMeanVector(docId: docId, model: model)
        }
        var c = DupCache(built: true, model: model, threshold: duplicateThreshold,
                         watermark: index.meanWatermark(model: model),
                         activeCount: index.activeMeanRowCount(model: model, root: store.root))
        if let m = loadMatrix(model: model) {
            c.ids = m.ids
            c.titles = m.titles
            c.mat = m.mat
            c.dim = m.dim
            c.pairs = sgemmPairs(ids: m.ids, mat: m.mat, dim: m.dim,
                                 threshold: duplicateThreshold)
        }
        cache = c
    }

    private func incrementalBuild(model: String) {
        let since = cache.watermark
        guard let m = loadMatrix(model: model) else {
            // Nothing active with mean vectors anymore — reset the matrix.
            cache = DupCache(built: true, model: model, threshold: duplicateThreshold,
                             watermark: index.meanWatermark(model: model),
                             activeCount: 0)
            return
        }
        let oldSet = Set(cache.ids)
        let newSet = Set(m.ids)
        // Rows to recompute pairs for: mean rows updated since the watermark
        // (covers edits AND clock regressions for existing docs), docs that
        // entered the matrix, docs that left it (trashed / merged / archived /
        // re-indexed without embeddings).
        var touch = Set(index.changedMeanRowIds(model: model, since: since))
            .intersection(oldSet.union(newSet))
        touch.formUnion(newSet.subtracting(oldSet))
        touch.formUnion(oldSet.subtracting(newSet))
        let watermark = max(index.meanWatermark(model: model), since)
        let activeCount = index.activeMeanRowCount(model: model, root: store.root)
        guard !touch.isEmpty else {
            cache = DupCache(built: true, model: model, threshold: duplicateThreshold,
                             dim: m.dim, ids: m.ids, titles: m.titles, mat: m.mat,
                             pairs: cache.pairs, watermark: watermark,
                             activeCount: activeCount)
            return
        }
        var pairs = cache.pairs.filter {
            !touch.contains($0.docIdA) && !touch.contains($0.docIdB)
        }
        let subRows = m.ids.enumerated().filter { touch.contains($0.element) }.map(\.offset)
        var seen = Set(pairs.map { Self.pairKey($0.docIdA, $0.docIdB) })
        for (a, b, cos) in sgemmSubsetRows(subRows: subRows, ids: m.ids, mat: m.mat,
                                           dim: m.dim, threshold: duplicateThreshold) {
            let key = Self.pairKey(a, b)
            guard seen.insert(key).inserted else { continue }
            pairs.append(DuplicatePair(docIdA: a, titleA: "", docIdB: b, titleB: "",
                                       similarity: Double(cos)))
        }
        cache = DupCache(built: true, model: model, threshold: duplicateThreshold,
                         dim: m.dim, ids: m.ids, titles: m.titles, mat: m.mat,
                         pairs: pairs, watermark: watermark, activeCount: activeCount)
    }

    /// Active documents (id-ordered, zone-excluded) joined with their mean
    /// rows — the shared input for full and incremental builds. Mean rows are
    /// loaded in 500-doc pages (short DB critical sections); decode +
    /// normalize happen outside any lock. nil when no active document has a
    /// usable mean vector (FTS-only library).
    private func loadMatrix(model: String)
        -> (ids: [String], titles: [String: String], mat: [Float], dim: Int)? {
        let actives = activeDocs()
        guard !actives.isEmpty else { return nil }
        var means: [String: Data] = [:]
        var cursor = ""
        while true {
            let page = index.meanRowsPage(model: model, afterId: cursor, limit: 500)
            guard !page.isEmpty else { break }
            for r in page {
                means[r.docId] = r.vec
                cursor = r.docId
            }
        }
        var ids: [String] = []
        var titles: [String: String] = [:]
        var mat: [Float] = []
        var dim = 0
        for (id, title) in actives {
            guard let blob = means[id] else { continue }
            let vec = EmbeddingCache.decode(blob, dim: blob.count / 4)
            let nrm = Self.norm(vec)
            guard nrm > 0 else { continue }
            if dim == 0 { dim = vec.count }
            guard vec.count == dim else { continue }   // mixed dims: skip the row
            ids.append(id)
            titles[id] = title
            mat.append(contentsOf: vec.map { $0 / nrm })
        }
        guard !ids.isEmpty else { return nil }
        return (ids, titles, mat, dim)
    }

    /// All pairs (i<j in `ids` order) with cosine ≥ threshold, as blocked
    /// M·Mᵀ via cblas_sgemm — upper blocks only (the Gram matrix of a matrix
    /// with itself is symmetric), 512×512 output buffers reused per block.
    private func sgemmPairs(ids: [String], mat: [Float], dim: Int,
                            threshold: Double) -> [DuplicatePair] {
        var pairs: [DuplicatePair] = []
        let n = ids.count
        guard n > 1, dim > 0 else { return pairs }
        let block = min(n, 512)
        var sBuf = [Float](repeating: 0, count: block * block)
        var seen = Set<String>()
        mat.withUnsafeBufferPointer { M in
            sBuf.withUnsafeMutableBufferPointer { S in
                var b0 = 0
                while b0 < n {
                    let rowsB = min(block, n - b0)
                    var c0 = b0
                    while c0 < n {
                        let colsC = min(block, n - c0)
                        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans,
                                    Int32(rowsB), Int32(colsC), Int32(dim),
                                    1.0, M.baseAddress! + b0 * dim, Int32(dim),
                                    M.baseAddress! + c0 * dim, Int32(dim),
                                    0.0, S.baseAddress!, Int32(colsC))
                        for r in 0..<rowsB {
                            let start = (c0 == b0) ? r + 1 : 0
                            for cc in start..<colsC {
                                let cos = S[r * colsC + cc]
                                guard Double(cos) >= threshold else { continue }
                                let i = b0 + r, j = c0 + cc
                                let key = Self.pairKey(ids[i], ids[j])
                                guard seen.insert(key).inserted else { continue }
                                pairs.append(DuplicatePair(docIdA: ids[i], titleA: "",
                                                           docIdB: ids[j], titleB: "",
                                                           similarity: Double(cos)))
                            }
                        }
                        c0 += block
                    }
                    b0 += block
                }
            }
        }
        return pairs
    }

    /// Cosines ≥ threshold between the subset rows and ALL matrix rows (the
    /// incremental recompute), as canonical (docIdA, docIdB, cos) triples.
    /// Pairs between two subset docs come out twice — the caller dedups.
    private func sgemmSubsetRows(subRows: [Int], ids: [String], mat: [Float], dim: Int,
                                 threshold: Double) -> [(String, String, Float)] {
        var out: [(String, String, Float)] = []
        guard !subRows.isEmpty, dim > 0 else { return out }
        var a = [Float](repeating: 0, count: subRows.count * dim)
        for (r, src) in subRows.enumerated() {
            for c in 0..<dim { a[r * dim + c] = mat[src * dim + c] }
        }
        var s = [Float](repeating: 0, count: subRows.count * ids.count)
        a.withUnsafeBufferPointer { A in
            s.withUnsafeMutableBufferPointer { S in
                mat.withUnsafeBufferPointer { M in
                    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans,
                                Int32(subRows.count), Int32(ids.count), Int32(dim),
                                1.0, A.baseAddress!, Int32(dim),
                                M.baseAddress!, Int32(dim),
                                0.0, S.baseAddress!, Int32(ids.count))
                }
            }
        }
        for (ri, src) in subRows.enumerated() {
            for ci in ids.indices where ci != src {
                let cos = s[ri * ids.count + ci]
                guard Double(cos) >= threshold else { continue }
                let (x, y) = ids[src] < ids[ci] ? (ids[src], ids[ci]) : (ids[ci], ids[src])
                out.append((x, y, cos))
            }
        }
        return out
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
}