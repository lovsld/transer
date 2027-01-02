import Foundation
import Observation

/// Step 2e: view model for the knowledge-base window (three-column:
/// sidebar counts / list / detail). All heavy work (search, counts, detail
/// reads) runs on background queues; the model is written on the main
/// thread only. Search follows the 2e conventions: ~250ms debounce
/// (QueryDebouncer), stale queries cancelled at TWO layers — pending
/// schedules are replaced, and in-flight results carry a generation token
/// that is dropped on arrival if a newer query has started.
///
/// Step 2e fixes: browse pagination APPENDS (page > 0) with its own
/// generation check; `selectDoc` re-checks selection identity before
/// assigning (a slow read of an older selection can never overwrite a
/// newer one); `searching` is reset by the clear-query branch and by the
/// newest generation's callback — a dropped stale callback never leaves it
/// true; detail bodies over `detailBodyCap` render truncated with an
/// explicit "显示全部"; all SQL lives in IndexStore/services, never here.
///
/// Step 2f: sections (提问/待整理/疑似重复/处理失败/回收站/存储) load through
/// services with generation checks; destructive actions confirm in the view
/// and go through the services (trash/restore/merge — undoable).
@Observable
final class KnowledgeBaseModel {
    // MARK: sections (step 2f)

    enum Section: String, CaseIterable {
        case browse, ask, review, duplicates, failed, trash, storage
    }
    var section: Section = .browse

    // MARK: services

    let lib: LibraryStore
    let index: IndexStore
    let search: SearchService
    let review: ReviewService
    let cleanup: CleanupService
    let trash: TrashService
    let storage: StorageService
    let gateway: ModelGateway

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
    /// True when the body exceeded `detailBodyCap` and only a prefix is
    /// rendered — "显示全部" clears it (step 2e fix 7).
    var detailTruncated = false
    /// Step 2f fix §3: citation chip clicked — the detail view scrolls to
    /// the first block whose SOURCE range overlaps this body range
    /// (Character offsets into the document body). Replaces the old
    /// snippet-prefix string match, which broke on any Markdown markup.
    var detailScrollRange: Range<Int>?
    /// Bumped per consumed citation request so re-clicking the same chip
    /// (unchanged range) still re-scrolls — onChange needs a change.
    var detailScrollToken = 0
    /// §3 fallback: the cited chunk couldn't be located in the body — the
    /// document is still opened, with this prompt instead of a scroll.
    var citationNotFound = false
    /// S1: set when the index could not be opened — the window shows this
    /// prompt instead of content (the old silent `:memory:` fallback is
    /// gone; the user sees WHY the library looks empty).
    var indexError: String?
    /// S4 A9: 失败页出路（打开设置 / 选择知识库位置 / 新建知识库）与恢复
    /// 失败原因。由 main.swift 接线；失败页在 indexError 非空时渲染。
    var onOpenSettings: (() -> Void)?
    var onChooseLibrary: (() -> Void)?
    var onNewLibrary: (() -> Void)?
    var recoveryError: String?
    /// S1: set by the app wiring — retry/restore route through the index
    /// scheduler so the re-enqueued job runs without waiting for the next
    /// external trigger.
    var onReindex: (() -> Void)?
    /// Review #3: the indexer stopped on a write failure / no-progress round
    /// — the window shows the reason until the next successful pass.
    var indexerError: String?
    /// S3 review 第 1 轮 必改 1: settings.json could not be decoded — the
    /// window shows why trash auto-clean is paused (defaults are in use).
    var settingsNotice: String?
    /// S3 review 第 1 轮 必改 4: library subdirectories are missing and were
    /// not recreated — the window shows which ones (the old
    /// libraryDirsMissing array had no UI reader at all).
    var libraryNotice: String?
    /// S4 review 第 2 轮 应改 3: the rebuild enqueue after an embedding-model
    /// switch failed — the window shows why, and it clears when a later save
    /// re-queues the jobs successfully.
    var reembedNotice: String?
    /// Review #7: countsInFlight/lastCountsAt/pendingForceRefresh are only
    /// ever touched on the main thread (the entry hops through
    /// dispatchMain); a forced request arriving during an in-flight refresh
    /// is remembered and re-run when it completes — never dropped.
    private var pendingForceRefresh = false
    /// Test seam (review #7): completed refresh assemblies — a forced
    /// refresh dropped during flight would never increment it twice.
    var refreshRuns = 0
    /// Written by selectDoc BEFORE the async load; consumed by applyDetail
    /// when the blocks land (queue dispatch orders the write first, so the
    /// test seam's synchronous dispatcher can't race it).
    private var pendingScrollRange: Range<Int>?
    /// Bodies over this byte count render truncated first (step 2e fix 7).
    static let detailBodyCap = 200_000

    /// Injectable document loader (step 2e test: controlled read delays for
    /// the selection-race test). nil → the real path/index/file read.
    var docLoader: ((String) -> (path: String, title: String, body: String)?)?

    /// Injectable main-thread dispatcher (test seam: swift-testing has no
    /// XCTest expectations/runloop here, so tests install a synchronous
    /// dispatcher and poll instead). Production: DispatchQueue.main.async.
    var dispatchMain: (@escaping () -> Void) -> Void = { body in
        DispatchQueue.main.async(execute: body)
    }

    // MARK: step 2f section state

    // 提问
    var askQuestion = ""
    var askResult: AskService.AskResult?
    var asking = false
    // 待整理
    var reviewItems: [ReviewService.QueueItem] = []
    // 疑似重复
    var dupPairs: [CleanupService.DuplicatePair] = []
    // 处理失败
    var failedJobs: [IndexStore.FailedJob] = []
    // 回收站
    var trashItems: [TrashService.TrashedItem] = []
    // 存储
    var storageStats: StorageStats?
    /// Status line for the settings calibration entry (未标定 / 已标定 …).
    var calibrationCalibrated = false
    var calibrationAt: String?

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
    /// Generation for section-list loads (step 2f): every loadSection bumps
    /// it; a callback whose generation is stale is dropped.
    private var listGen = 0
    private var askGen = 0
    private let searchQueue = DispatchQueue(label: "io.lovsld.notchdrop.kb.search",
                                            qos: .userInitiated)
    /// Step 2f fix §1: questions get their OWN queue — ask() used to share
    /// the serial searchQueue, so one in-flight chat call (up to chatTimeout)
    /// blocked every search behind it. Serial here: a new ask cancels the
    /// previous request first (AskService.cancelInFlight + beginAsk seq), so
    /// the queue never waits out a superseded 130s call.
    private let askQueue = DispatchQueue(label: "io.lovsld.notchdrop.kb.ask",
                                         qos: .userInitiated)
    private let bgQueue = DispatchQueue(label: "io.lovsld.notchdrop.kb.bg", qos: .utility)
    private let debouncer: QueryDebouncer
    private var countsInFlight = false
    private var lastCountsAt = Date.distantPast

    init(lib: LibraryStore, index: IndexStore, search: SearchService,
         review: ReviewService, cleanup: CleanupService, trash: TrashService,
         storage: StorageService, gateway: ModelGateway,
         debouncer: QueryDebouncer = QueryDebouncer()) {
        self.lib = lib
        self.index = index
        self.search = search
        self.review = review
        self.cleanup = cleanup
        self.trash = trash
        self.storage = storage
        self.gateway = gateway
        self.debouncer = debouncer
        self.askService = AskService(index: index, search: search, gateway: gateway)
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
            // Step 2e fix 3: an in-flight search whose generation this
            // replaces is dropped on arrival — it must not leave `searching`
            // stuck true. The newest request owns the flag from here.
            searching = false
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
            dispatchMain {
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
            dispatchMain {
                guard gen == self.generation else { return }
                self.results.append(contentsOf: r.hits)
                self.loadedPages += 1
            }
        }
    }

    var hasMore: Bool { loadedPages > 0 && loadedPages * KnowledgeBaseModel.pageSize < total }

    // MARK: browse (empty query)

    /// Loads one browse page. page 0 replaces; page > 0 APPENDS (step 2e
    /// fix 1). The generation is the search generation — a new query (or a
    /// cleared query) invalidates in-flight browse loads.
    func loadBrowsePage(_ page: Int) {
        let off = page * KnowledgeBaseModel.pageSize
        let gen = generation
        bgQueue.async { [weak self] in
            guard let self else { return }
            let docs = self.index.browseDocuments(offset: off, limit: KnowledgeBaseModel.pageSize)
            let tot = page == 0 ? self.index.browseCount() : -1
            dispatchMain {
                guard gen == self.generation else { return }   // stale → drop
                if page == 0 {
                    self.browseDocs = docs
                    self.browseTotal = tot
                } else {
                    self.browseDocs.append(contentsOf: docs)
                }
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

    /// `citation` — step 2f fix §3: openCitation routes through here so the
    /// scroll request travels WITH the selection (set before the async read;
    /// a plain browse selection clears all citation scroll state).
    func selectDoc(_ id: String, citation: AskService.Citation? = nil) {
        selectedDocId = id
        detailScrollRange = nil
        if let c = citation, let s = c.bodyStart, let e = c.bodyEnd, e > s {
            pendingScrollRange = s..<e
            citationNotFound = false
        } else {
            pendingScrollRange = nil
            citationNotFound = citation != nil   // nil-range citation → 提示
        }
        let loader = docLoader
        bgQueue.async { [weak self] in
            guard let self else { return }
            var path = ""
            var title = ""
            var body = ""
            if let loader {
                if let d = loader(id) { path = d.path; title = d.title; body = d.body }
            } else {
                path = self.index.documentPath(id) ?? ""
                title = self.index.documentTitle(id) ?? ""
                if !path.isEmpty,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                   let fm = Frontmatter.parse(data) {
                    title = fm.string("title") ?? title
                    body = String(data: fm.body, encoding: .utf8) ?? ""
                }
            }
            // Step 2e fix 2: the selection may have moved on while this read
            // was in flight — a stale read must never overwrite the newer
            // document's detail. S1 review#3 应改 5: the check AND the write
            // both happen on the main thread. applyDetail writes
            // detailTitle/detailPath/detailTruncated/detailFullBody/
            // detailBlocks/detailScrollRange, which the view reads on main;
            // running it here wrote them from bgQueue (the s1.md claim that
            // the TSan warnings were test artifacts did not hold for these).
            self.dispatchMain {
                guard self.selectedDocId == id else { return }
                self.applyDetail(id: id, path: path, title: title, body: body)
            }
        }
    }

    private func applyDetail(id: String, path: String, title: String, body: String) {
        // Step 2e fix 7: huge bodies render a prefix first; "显示全部"
        // re-renders the whole thing on demand.
        if body.utf8.count > KnowledgeBaseModel.detailBodyCap {
            detailTitle = title
            detailPath = path
            detailTruncated = true
            detailFullBody = body
            detailBlocks = SafeMarkdown.blocks(String(body.prefix(KnowledgeBaseModel.detailBodyCap)))
        } else {
            detailTitle = title
            detailPath = path
            detailTruncated = false
            detailFullBody = ""
            detailBlocks = SafeMarkdown.blocks(body)
        }
        // Step 2f fix §3: a pending citation scroll attaches to the freshly
        // parsed blocks; the view re-scrolls on the token change.
        if let r = pendingScrollRange {
            detailScrollRange = r
            detailScrollToken &+= 1
            pendingScrollRange = nil
        }
    }

    private var detailFullBody = ""

    /// "显示全部" (step 2e fix 7): render the whole truncated body.
    func showAllDetail() {
        guard detailTruncated else { return }
        detailTruncated = false
        detailBlocks = SafeMarkdown.blocks(detailFullBody)
        detailFullBody = ""
    }

    // MARK: step 2f — sections

    /// Switch section + load its list (services only, generation-checked).
    func loadSection(_ s: Section) {
        section = s
        listGen &+= 1
        let gen = listGen
        switch s {
        case .browse:
            loadBrowsePage(0)
        case .ask:
            break
        case .review:
            bgQueue.async { [weak self] in
                guard let self else { return }
                let items = self.review.reviewQueue()
                dispatchMain {
                    guard gen == self.listGen else { return }
                    self.reviewItems = items
                }
            }
        case .duplicates:
            bgQueue.async { [weak self] in
                guard let self else { return }
                let pairs = self.cleanup.suggestDuplicates(limit: 50)
                dispatchMain {
                    guard gen == self.listGen else { return }
                    self.dupPairs = pairs
                }
            }
        case .failed:
            bgQueue.async { [weak self] in
                guard let self else { return }
                let jobs = self.index.failedJobs()
                dispatchMain {
                    guard gen == self.listGen else { return }
                    self.failedJobs = jobs
                }
            }
        case .trash:
            bgQueue.async { [weak self] in
                guard let self else { return }
                let items = self.trash.trashList()
                dispatchMain {
                    guard gen == self.listGen else { return }
                    self.trashItems = items
                }
            }
        case .storage:
            bgQueue.async { [weak self] in
                guard let self else { return }
                let st = self.storage.stats()
                dispatchMain {
                    guard gen == self.listGen else { return }
                    self.storageStats = st
                }
            }
        }
        refreshCalibration()
    }

    // MARK: 2f actions (views confirm; services execute)
    //
    // S1 task 8: every action below touches the DB and/or the files, and
    // the shared db.critical can be held by an indexing pass — none of it
    // may run on the main thread. Each hops to bgQueue; the reloads
    // (which dispatch back to main themselves) follow the result.

    func confirmReview(_ docId: String) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            _ = self.review.confirm(docId: docId)
            self.reloadReview()
        }
    }

    func changeReviewCategory(_ docId: String, to new: String) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            _ = self.review.changeCategory(docId: docId, new: new)
            self.reloadReview()
        }
    }

    func mergePair(keepId: String, trashId: String) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            _ = self.cleanup.merge(keepId: keepId, trashId: trashId)
            self.reloadDuplicates()
            self.refreshCounts(force: true)
        }
    }

    func keepBoth(_ a: String, _ b: String) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            self.cleanup.keepBoth(a, b)
            self.reloadDuplicates()
        }
    }

    func retryFailedJob(_ id: Int) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            _ = self.index.retryFailedJob(id)
            self.reloadFailed()
            self.refreshCounts(force: true)
            self.onReindex?()
        }
    }

    func restoreTrashed(_ docId: String) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            let title = self.trash.trashList().first { $0.docId == docId }?.title ?? docId
            let ok = self.trash.restore(docId: docId)
            self.reloadTrash()
            self.refreshCounts(force: true)
            // S1 review#3 应改 3: a restore whose jobs-table write failed
            // leaves the document in the trash — surface it instead of
            // discarding the false.
            if !ok {
                let msg = Strings.trashRestoreFailed(title)
                self.dispatchMain { self.indexerError = msg }
            }
            self.onReindex?()
        }
    }

    /// S1: the indexer finished a pass — refresh the sidebar counts and
    /// reload the open section (its list may have changed). Called on the
    /// scheduler queue; refreshCounts hops to bgQueue itself, and
    /// loadSection goes through dispatchMain so `section`/`listGen` are
    /// only ever written on the main thread (the view writes them there
    /// too — a direct call would race the two writers).
    /// Review #5: a pass that moved nothing refreshes NOTHING (a scheduled
    /// retry wake must not yank the user's browse list back to page 1);
    /// a browse reload keeps the pages the user already loaded; a search
    /// state re-runs its query instead.
    ///
    /// S1 review#2 必改 2: the banner is cleared ONLY when this round had no
    /// write error — a failed retryOrFail/completeJob/markFailed write must
    /// not have its just-shown reason wiped by the same round's onPass.
    /// S1 review#2 应改 7: list CONTENT refreshes only when something was
    /// PROCESSED; a failures-only round updates the counts (above) and the
    /// 失败 section, leaving the user's browse/search pages intact.
    func refreshAfterIndexing(_ r: IndexerService.Result) {
        let moved = r.processed + r.deleted + r.failed + r.canceled + r.inaccessible
        guard moved > 0 else { return }
        refreshCounts(force: true)
        dispatchMain { [weak self] in
            guard let self else { return }
            if r.writeError == nil { self.indexerError = nil }
            if r.processed > 0 {
                if self.section == .browse {
                    if !self.query.trimmingCharacters(in: .whitespaces).isEmpty {
                        self.reloadSearchPreservingPages()
                    } else {
                        self.reloadBrowsePreservingPages()
                    }
                } else {
                    self.loadSection(self.section)
                }
            } else if self.section == .failed {
                self.loadSection(.failed)
            }
        }
    }

    /// Review #5: reload the browse list keeping the loaded page count —
    /// page 0 replaces the list, pages 1… append (loadBrowsePage's own
    /// semantics), so the user's scroll depth survives an indexing pass.
    private func reloadBrowsePreservingPages() {
        let pages = max(1, browseLoaded)
        loadBrowsePage(0)
        for p in 1..<pages { loadBrowsePage(p) }
    }

    /// S1 review#2 应改 7: re-run the current search query but KEEP the
    /// loaded page count — page 0 replaces, pages 1… append, so an indexing
    /// pass never collapses "加载更多" results back to the first page.
    private func reloadSearchPreservingPages(retry: Int = 0) {
        let pages = max(1, loadedPages)
        // What the guard below compares against: the count WHEN THIS RELOAD WAS
        // DISPATCHED, not `pages`. On a no-result page loadedPages is 0 and
        // `pages` is 1, so comparing against `pages` never held and every
        // indexing round burned the whole retry budget re-searching.
        let atDispatch = loadedPages
        let q = query
        let gen = generation
        searchQueue.async { [weak self] in
            guard let self else { return }
            let first = self.search.search(query: q, limit: KnowledgeBaseModel.pageSize, offset: 0)
            var all = first.hits
            for p in 1..<pages {
                all.append(contentsOf: self.search.search(
                    query: q, limit: KnowledgeBaseModel.pageSize,
                    offset: p * KnowledgeBaseModel.pageSize).hits)
            }
            self.dispatchMain {
                guard gen == self.generation else { return }
                // S1 review#3 小问题: a "加载更多" that landed while this
                // reload was in flight raised loadedPages — writing the stale
                // `pages` back would collapse the list to the old depth.
                // Re-fetch against the new count instead (bounded, so a
                // continuously growing list cannot livelock; the last
                // attempt lands whatever happened).
                guard self.loadedPages == atDispatch || retry >= 3 else {
                    self.reloadSearchPreservingPages(retry: retry + 1)
                    return
                }
                self.searching = false
                self.results = all
                self.total = first.total
                self.loadedPages = pages
            }
        }
    }

    /// The view asks for confirmation first (double confirm, spec §3.5);
    /// the emptied result is no longer returned — nothing on the main
    /// thread waits for the file deletions.
    func emptyTrash(confirmed: Bool) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            _ = self.trash.emptyTrash(confirmed: confirmed)
            self.reloadTrash()
            self.refreshCounts(force: true)
        }
    }

    func cleanEmbeddingCache() {
        bgQueue.async { [weak self] in
            guard let self else { return }
            _ = self.storage.cleanEmbeddingCache(model: self.gateway.provider("embedding").model)
            self.refreshCounts(force: true)
        }
    }

    private func reloadReview() {
        // Review #7: listGen is main-thread state — capture it there, then
        // hop to bgQueue for the work and back for the assignment.
        dispatchMain { [weak self] in
            guard let self else { return }
            let gen = self.listGen
            self.bgQueue.async { [weak self] in
                guard let self else { return }
                let items = self.review.reviewQueue()
                self.dispatchMain {
                    guard gen == self.listGen else { return }
                    self.reviewItems = items
                }
            }
        }
    }

    private func reloadDuplicates() {
        // Review #7: listGen is main-thread state — capture it there, then
        // hop to bgQueue for the work and back for the assignment.
        dispatchMain { [weak self] in
            guard let self else { return }
            let gen = self.listGen
            self.bgQueue.async { [weak self] in
                guard let self else { return }
                let pairs = self.cleanup.suggestDuplicates(limit: 50)
                self.dispatchMain {
                    guard gen == self.listGen else { return }
                    self.dupPairs = pairs
                }
            }
        }
    }

    private func reloadFailed() {
        // Review #7: listGen is main-thread state — capture it there, then
        // hop to bgQueue for the work and back for the assignment.
        dispatchMain { [weak self] in
            guard let self else { return }
            let gen = self.listGen
            self.bgQueue.async { [weak self] in
                guard let self else { return }
                let jobs = self.index.failedJobs()
                self.dispatchMain {
                    guard gen == self.listGen else { return }
                    self.failedJobs = jobs
                }
            }
        }
    }

    private func reloadTrash() {
        // Review #7: listGen is main-thread state — capture it there, then
        // hop to bgQueue for the work and back for the assignment.
        dispatchMain { [weak self] in
            guard let self else { return }
            let gen = self.listGen
            self.bgQueue.async { [weak self] in
                guard let self else { return }
                let items = self.trash.trashList()
                self.dispatchMain {
                    guard gen == self.listGen else { return }
                    self.trashItems = items
                }
            }
        }
    }

    // MARK: 2f ask

    func ask(_ question: String) {
        askQuestion = question
        askGen &+= 1
        let gen = askGen
        // Step 2f fix §1: register the new ask FIRST (a queued older ask sees
        // it was superseded even before issuing its request), then cancel any
        // in-flight network request — stop the spend, don't just drop the
        // callback.
        let seq = askService.beginAsk()
        askService.cancelInFlight()
        asking = true
        askQueue.async { [weak self] in
            guard let self else { return }
            let r = self.askService.ask(question, seq: seq)
            dispatchMain {
                guard gen == self.askGen else { return }
                self.asking = false
                self.askResult = r
            }
        }
    }

    /// Citation chip clicked: select the cited document and scroll the
    /// detail to the cited chunk's SOURCE range (§3). When the chunk
    /// couldn't be located in the body (unreadable file / drifted text),
    /// the document still opens and the view prompts instead — no guessing
    /// with stripped-text matching.
    func openCitation(_ c: AskService.Citation) {
        selectDoc(c.docId, citation: c)
    }

    /// AskService is built per model instance (shares the SearchService, so
    /// the query-vector LRU/ledger stay shared with search).
    let askService: AskService

    // MARK: calibration state (settings entry, step 2f)

    func refreshCalibration() {
        let model = gateway.provider("embedding").model
        let rec = CalibrationStore.shared.record(for: model)
        calibrationCalibrated = rec?.calibrated ?? false
        calibrationAt = rec?.calibrated_at
    }

    // MARK: sidebar counts (background, throttled, in-flight guarded)

    /// Step 2f fix §2: the duplicates count no longer recomputes an O(n²)
    /// scan per refresh — CleanupService keeps the mean-vector matrix + pair
    /// cache and only rebuilds INCREMENTALLY when the index watermark moved
    /// (docs changed) or the active-row count drifted (archive/trash/merge).
    /// The staleness probe is two cheap SQL aggregates on this background
    /// queue; the heavy blocked-sgemm build happens once (first open /
    /// invalidation), also off the main thread.
    func refreshCounts(force: Bool = false) {
        dispatchMain { [weak self] in
            guard let self else { return }
            if self.countsInFlight {
                if force { self.pendingForceRefresh = true }
                return
            }
            guard force || Date().timeIntervalSince(self.lastCountsAt) > 60 else { return }
            self.countsInFlight = true
            self.bgQueue.async { [weak self] in
                guard let self else { return }
                var c = SidebarCounts()
                c.review = self.review.reviewQueue().count
                c.duplicates = self.cleanup.suggestDuplicates(limit: 50).count
                c.failedJobs = self.index.failedJobCount()
                c.trash = self.trash.trashList().count
                c.docs = self.index.documentCount()
                let s = self.storage.stats()
                c.libraryMB = Double(s.libraryBytes) / 1_048_576
                c.indexMB = Double(s.indexBytes) / 1_048_576
                c.cacheMB = Double(s.cacheBytes) / 1_048_576
                self.dispatchMain {
                    self.counts = c
                    self.countsInFlight = false
                    self.lastCountsAt = Date()
                    self.refreshRuns += 1
                    if self.pendingForceRefresh {
                        self.pendingForceRefresh = false
                        self.refreshCounts(force: true)
                    }
                }
            }
        }
    }
}