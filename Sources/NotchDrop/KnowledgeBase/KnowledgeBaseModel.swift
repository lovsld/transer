import Foundation
import Observation

/// Step 2e: view model for the knowledge-base window (three-column:
/// sidebar counts / list / detail). All heavy work (search, counts, detail
/// reads) runs on background queues; the model is written on the main
/// thread only. Search follows the 2e conventions: ~250ms debounce
/// (QueryDebouncer), stale queries cancelled at TWO layers — pending
/// schedules are replaced, and in-flight results carry a generation token
/// that is dropped on arrival if a newer query has started.
@Observable
final class KnowledgeBaseModel {
    // MARK: services

    let lib: LibraryStore
    let index: IndexStore
    let search: SearchService
    let review: ReviewService
    let cleanup: CleanupService
    let trash: TrashService
    let storage: StorageService

    // MARK: search state

    var query: String = ""
    var results: [SearchHit] = []
    var total = 0
    var searching = false
    var loadedPages = 0
    static let pageSize = 50

    // MARK: browse state (empty query → document browser)

    var browseDocs: [(id: String, title: String)] = []
    var browseTotal = 0
    var browseLoaded = 0

    // MARK: selection + detail

    var selectedDocId: String?
    var detailTitle = ""
    var detailBlocks: [SafeMarkdown.Block] = []
    var detailPath = ""

    // MARK: sidebar counts

    struct SidebarCounts {
        var review = 0
        var duplicates = 0
        var failedJobs = 0
        var trash = 0
        var docs = 0
        var libraryMB = 0.0
        var indexMB = 0.0
        var cacheMB = 0.0
    }
    var counts = SidebarCounts()

    // MARK: internals

    private var generation = 0
    private let searchQueue = DispatchQueue(label: "io.lovsld.notchdrop.kb.search",
                                            qos: .userInitiated)
    private let bgQueue = DispatchQueue(label: "io.lovsld.notchdrop.kb.bg", qos: .utility)
    private let debouncer: QueryDebouncer
    private var countsInFlight = false
    private var lastCountsAt = Date.distantPast

    init(lib: LibraryStore, index: IndexStore, search: SearchService,
         review: ReviewService, cleanup: CleanupService, trash: TrashService,
         storage: StorageService, debouncer: QueryDebouncer = QueryDebouncer()) {
        self.lib = lib
        self.index = index
        self.search = search
        self.review = review
        self.cleanup = cleanup
        self.trash = trash
        self.storage = storage
        self.debouncer = debouncer
    }

    // MARK: search (debounce + generation cancellation)

    func queryChanged(_ q: String) {
        query = q
        let gen = generation &+ 1
        generation = gen
        if q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            debouncer.cancelPending()
            results = []
            total = 0
            loadedPages = 0
            loadBrowsePage(0)
            return
        }
        debouncer.schedule { [weak self] in
            self?.runSearch(q, gen)
        }
    }

    private func runSearch(_ q: String, _ gen: Int) {
        searching = true
        searchQueue.async { [weak self] in
            guard let self else { return }
            let r = self.search.search(query: q, limit: KnowledgeBaseModel.pageSize, offset: 0)
            DispatchQueue.main.async {
                guard gen == self.generation else { return }   // stale → drop
                self.searching = false
                self.results = r.hits
                self.total = r.total
                self.loadedPages = r.hits.isEmpty ? 0 : 1
            }
        }
    }

    /// Next results page (search mode).
    func loadMore() {
        let offset = loadedPages * KnowledgeBaseModel.pageSize
        guard loadedPages > 0, offset < total, !searching else { return }
        let gen = generation
        let q = query
        searchQueue.async { [weak self] in
            guard let self else { return }
            let r = self.search.search(query: q, limit: KnowledgeBaseModel.pageSize, offset: offset)
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.results.append(contentsOf: r.hits)
                self.loadedPages += 1
            }
        }
    }

    var hasMore: Bool { loadedPages > 0 && loadedPages * KnowledgeBaseModel.pageSize < total }

    // MARK: browse (empty query)

    func loadBrowsePage(_ page: Int) {
        let off = page * KnowledgeBaseModel.pageSize
        bgQueue.async { [weak self] in
            guard let self else { return }
            var docs: [(String, String)] = []
            var tot = 0
            let zone = "d.path NOT LIKE '%/trash/%' AND d.path NOT LIKE '%/archive/%'"
            _ = try? self.index.db.stmt("""
            SELECT COUNT(*) FROM documents d WHERE \(zone)
            """).each { tot = $0.int(0) }
            _ = try? self.index.db.stmt("""
            SELECT d.id, d.title FROM documents d WHERE \(zone)
            ORDER BY d.indexed_at DESC LIMIT ? OFFSET ?
            """).bind(1, KnowledgeBaseModel.pageSize).bind(2, off)
                .each { docs.append(($0.string(0) ?? "", $0.string(1) ?? "")) }
            DispatchQueue.main.async {
                self.browseDocs = docs
                self.browseTotal = tot
                self.browseLoaded = page + 1
            }
        }
    }

    func loadBrowseMore() {
        guard browseLoaded * KnowledgeBaseModel.pageSize < browseTotal else { return }
        loadBrowsePage(browseLoaded)
    }

    var hasMoreBrowse: Bool {
        browseLoaded * KnowledgeBaseModel.pageSize < browseTotal
    }

    // MARK: detail

    func selectDoc(_ id: String) {
        selectedDocId = id
        bgQueue.async { [weak self] in
            guard let self else { return }
            var path = ""
            var title = ""
            _ = try? self.index.db.stmt("SELECT path, title FROM documents WHERE id=?")
                .bind(1, id).each { path = $0.string(0) ?? ""; title = $0.string(1) ?? "" }
            guard !path.isEmpty,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let fm = Frontmatter.parse(data) else {
                DispatchQueue.main.async {
                    self.detailTitle = title
                    self.detailBlocks = []
                    self.detailPath = path
                }
                return
            }
            let body = String(data: fm.body, encoding: .utf8) ?? ""
            let blocks = SafeMarkdown.blocks(body)
            DispatchQueue.main.async {
                self.detailTitle = fm.string("title") ?? title
                self.detailBlocks = blocks
                self.detailPath = path
            }
        }
    }

    // MARK: sidebar counts (background, throttled, in-flight guarded)

    func refreshCounts(force: Bool = false) {
        guard !countsInFlight else { return }
        guard force || Date().timeIntervalSince(lastCountsAt) > 60 else { return }
        countsInFlight = true
        bgQueue.async { [weak self] in
            guard let self else { return }
            var c = SidebarCounts()
            c.review = self.review.reviewQueue().count
            c.duplicates = self.cleanup.suggestDuplicates(limit: 50).count
            _ = try? self.index.db.stmt(
                "SELECT COUNT(DISTINCT doc_id) FROM jobs WHERE state='failed'")
                .each { c.failedJobs = $0.int(0) }
            c.trash = self.trash.trashList().count
            _ = try? self.index.db.stmt("SELECT COUNT(*) FROM documents")
                .each { c.docs = $0.int(0) }
            let s = self.storage.stats()
            c.libraryMB = Double(s.libraryBytes) / 1_048_576
            c.indexMB = Double(s.indexBytes) / 1_048_576
            c.cacheMB = Double(s.cacheBytes) / 1_048_576
            DispatchQueue.main.async {
                self.counts = c
                self.countsInFlight = false
                self.lastCountsAt = Date()
            }
        }
    }
}