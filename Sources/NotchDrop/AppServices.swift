import Foundation
import AppKit   // NSWorkspace sleep/wake notifications (S3 item 7)

/// S1: the ONE assembly point for the library's shared state. Directory
/// resolution, the IndexStore (one DB connection → one `db.critical`), the
/// embedding cache, the resident vector matrix (current embedding model
/// only), the gateway, and every service — the notch, the KB window, and
/// the settings calibration entry all take their pieces from here.
///
/// Before S1 three separate assemblies existed (NotchController.wireLibrary,
/// makeKnowledgeBaseModel, makeCalibrationContext), each building its own
/// IndexStore: the KB matrix never saw documents the notch indexed (until a
/// restart reloaded it), and `db.critical` could not serialize across two
/// connections. An unopenable index used to fall back silently to
/// `:memory:` — the user thought the library was gone; now init throws and
/// the caller surfaces the error (KB window banner + debugLog).
final class AppServices {

    /// Set once at launch (before NotchController.run wires the library);
    /// nil while the index could not be opened. Tests build their own
    /// instances and never touch this.
    static var shared: AppServices?

    /// S1 review#3 小问题: set by the wiring (wireIndexingToKB) so a matrix
    /// reload whose DB read failed is surfaced to the user instead of only
    /// landing in the debug log — the matrix stays empty and nothing retries
    /// it until the next model switch or restart.
    var onIndexError: ((String) -> Void)?

    private(set) var settings: AppSettings
    let lib: LibraryStore
    /// S3 item 5: held for the life of the assembly so `rebuild-index` can
    /// tell a live app from an idle library. Released on deinit.
    let indexLock: IndexLock
    /// S3: library directories that existed and are now gone. Empty on a
    /// normal start. The UI surfaces this instead of recreating them.
    private(set) var libraryDirsMissing: [String] = []
    /// S3 review 第 1 轮 必改 4: the user-facing notice for `.missing` —
    /// libraryDirsMissing alone was never read by any UI code, so the
    /// comment above promised a prompt that did not exist. Carried into the
    /// KB window (KnowledgeBaseModel.libraryNotice). nil on a normal start.
    /// (`.moved` never gets here — init throws instead.)
    private(set) var libraryNotice: String?
    /// S3 review 第 1 轮 必改 1: settings.json exists but cannot be decoded
    /// — the assembly carries the notice (KB window banner) and every trash
    /// pass refuses to run until the file is readable again. nil normally.
    private(set) var settingsNotice: String?
    /// S4 review 第 2 轮 应改 3：确认换模型后排重建任务失败的用户可见原因。
    /// 旧写法只有 debugLog——矩阵已按新模型清空，文档从向量检索里消失
    /// 而无从得知原因。知识库窗口经 onReembedNotice 显示（横幅），设置页
    /// 经 refreshFromDisk 读取；之后任何一次保存成功重排即清除（重试）。
    private(set) var reembedNotice: String?
    var onReembedNotice: ((String?) -> Void)?
    let index: IndexStore
    let embCache: EmbeddingCache
    /// Resident matrix for the CURRENT embedding model, loaded from the
    /// index after orphan cleanup. Empty-library start: dim is defined by
    /// the first vector (S1b); vectors of other models never enter.
    let vectors: ResidentVectorStore
    let gateway: ModelGateway
    let search: SearchService
    let review: ReviewService
    let trash: TrashService
    let cleanup: CleanupService
    let storage: StorageService
    /// Indexer exists only in "library" output mode — "file" mode keeps the
    /// legacy Output folder and never auto-indexes, but the KB window still
    /// opens (it consumes everything above regardless).
    let indexer: IndexerService?
    /// S1: the single indexing-trigger entry (startup, post-drop, retry,
    /// restore, settings change, budget/day rollover, sleep wake). nil in
    /// "file" mode together with the indexer.
    let scheduler: IndexScheduler?

    /// Load the matrix for `model` from the index — used at init and when the
    /// embedding model changes (review #4: the matrix switches WITH the
    /// gateway, old-model rows cleared).
    ///
    /// S1 review#3-3a: the WHOLE switch (reset → query → loadAll) runs inside
    /// ONE `index.db.critical`. The old code did it lock-free, so an indexer
    /// thread that had just checked `vectors.model == model` could have the
    /// matrix cleared and swapped underneath it, writing the old model's
    /// vectors into the new matrix; and a document written between the query
    /// and loadAll was overwritten by the stale snapshot (gone until restart,
    /// or a deleted doc reappearing). Lock order stays database → matrix.
    func reloadMatrix(model: String) {
        var loadError: Error?
        index.db.critical {
            vectors.reset(model: model)
            guard !model.isEmpty else { return }
            var loaded: [(id: Int, vec: [Float])] = []
            do {
                try index.db.stmt("SELECT chunk_id, vec FROM vectors WHERE model=?")
                    .bind(1, model).each { row in
                        guard let blob = row.data(1) else { return }
                        loaded.append((row.int(0), EmbeddingCache.decode(blob, dim: blob.count / 4)))
                    }
            } catch {
                loadError = error
                debugLog("AppServices: matrix reload failed for \(model): \(error)")
            }
            if !loaded.isEmpty { vectors.loadAll(vectors: loaded) }
        }
        // S1 review#3 小问题: report the failure OUTSIDE db.critical (the
        // handler may touch the database) — otherwise the matrix sits empty
        // with nothing but a debug log to show for it.
        if let loadError { onIndexError?(Strings.matrixReloadFailed(loadError.localizedDescription)) }
    }

    /// The one directory resolution: NOTCH_LIBRARY_DIR env → settings
    /// .library_dir → ~/NotchDropLibrary.
    static func resolveRoot(settings: AppSettings) -> URL {
        if let env = ProcessInfo.processInfo.environment["NOTCH_LIBRARY_DIR"] {
            return URL(fileURLWithPath: env)
        }
        if !settings.library_dir.isEmpty { return URL(fileURLWithPath: settings.library_dir) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NotchDropLibrary")
    }

    init(settings: AppSettings) throws {
        self.settings = settings
        let root = AppServices.resolveRoot(settings: settings)
        self.lib = LibraryStore(root: root)
        // S3: a directory that was there and is now gone is reported, not
        // silently recreated — recreating it would hide a moved root or an
        // unmounted volume behind an empty library.
        //
        // S3 review 第 1 轮 必改 4: two upgrades. (1) `.missing` now carries a
        // user-facing notice (libraryDirsMissing had no UI reader at all).
        // (2) A root that the registry remembers but that is GONE is `.moved`
        // — init throws instead of letting ensureDirs create an empty library
        // at the old path; main.swift's generic assembly-failure path shows
        // the reason on the KB window's failure screen.
        switch try lib.ensureDirs() {
        case .missing(let gone):
            self.libraryDirsMissing = gone
            self.libraryNotice = Strings.libraryDirsMissing(gone)
            LibraryRegistry.remember(root.path)
            debugLog("AppServices: library directories missing, not recreated: \(gone.joined(separator: ", "))")
        case .moved:
            throw NSError(domain: "AppServices", code: 5, userInfo: [
                NSLocalizedDescriptionKey: Strings.libraryMoved(root.path)])
        case .created, .alreadyThere:
            self.libraryDirsMissing = []
            LibraryRegistry.remember(root.path)
        }
        // S3 review 第 1 轮 必改 1: a settings file that exists but cannot be
        // decoded used to fall back to defaults in silence — retention days
        // and thresholds became invisible choices the user never made.
        // Carry the notice here; runTrashPass re-checks per pass, so a
        // fixed file re-enables cleanup without a restart.
        if case .corrupt(let reason) = SettingsStore.loadState() {
            // S4 A2: 损坏时先备份再提示——不等用户点保存，检测到这里
            // 就留下逐字节备份，提示文案指向它。
            let backup = SettingsStore.backupCorruptIfNeeded()
            self.settingsNotice = Strings.settingsCorrupt(reason, backupName: backup?.lastPathComponent)
            debugLog("AppServices: settings unreadable — \(reason); trash auto-clean paused")
        }
        // S3 item 5: hold the advisory lock on `.index/` for the life of the
        // assembly, so a `rebuild-index` command refuses to run against a
        // live app instead of clearing the index out from under it.
        let lock = IndexLock(dir: lib.indexDir)
        guard lock.acquire() else {
            throw NSError(domain: "AppServices", code: 4, userInfo: [
                NSLocalizedDescriptionKey:
                    "\(lib.indexDir.path)/index.lock is held — another NotchDrop is already running"])
        }
        self.indexLock = lock
        self.index = try IndexStore(
            path: lib.indexDir.appendingPathComponent("index.sqlite").path)
        // Zone exclusions (trash/, archive/) are relative to the library
        // root — the index needs to know it.
        index.libraryRoot = lib.root
        // Review (小问题): a CORRUPT embedding cache is rebuildable — back
        // it up and start fresh instead of failing the whole assembly (the
        // index is user data; the cache is not). S1 review#2 小问题: only a
        // CONFIRMED-corrupt open is rebuilt — a permission/IO error must not
        // move the user's file aside. The -wal/-shm sidecars go with it so a
        // stale WAL never re-poisons the fresh rebuild.
        let cachePath = lib.indexDir.appendingPathComponent("embcache.sqlite").path
        do {
            self.embCache = try EmbeddingCache(path: cachePath)
        } catch {
            guard Self.isCorruption(error) else { throw error }
            let backup = cachePath + ".corrupt-\(Int(Date().timeIntervalSince1970))"
            try? FileManager.default.moveItem(atPath: cachePath, toPath: backup)
            for suffix in ["-wal", "-shm"] {
                let p = cachePath + suffix
                if FileManager.default.fileExists(atPath: p) {
                    try? FileManager.default.moveItem(atPath: p, toPath: backup + suffix)
                }
            }
            debugLog("AppServices: embedding cache corrupted — backed up to \(backup), rebuilding")
            self.embCache = try EmbeddingCache(path: cachePath)
        }
        // Orphan vectors (residue of the old deleteDocument order) are
        // cleaned BEFORE the matrix loads, so the matrix never sees them.
        _ = try index.cleanupOrphanVectors()

        self.gateway = ModelGateway(settings: settings, usageStore: index)
        let embModel = gateway.provider("embedding").model
        self.vectors = ResidentVectorStore(model: embModel, dim: 0)
        // Inline (not reloadMatrix): init must finish all stored properties
        // before any method call on self.
        var loaded: [(id: Int, vec: [Float])] = []
        if !embModel.isEmpty {
            try index.db.stmt("SELECT chunk_id, vec FROM vectors WHERE model=?")
                .bind(1, embModel).each { row in
                    guard let blob = row.data(1) else { return }
                    loaded.append((row.int(0), EmbeddingCache.decode(blob, dim: blob.count / 4)))
                }
        }
        if !loaded.isEmpty { vectors.loadAll(vectors: loaded) }

        // User settings into every service — the old assemblies passed
        // none, so retention/thresholds/confidence/search gates all ran on
        // AppSettings() defaults instead of what the user saved.
        self.search = SearchService(index: index, vectors: vectors, gateway: gateway,
                                    libraryRoot: lib.root,
                                    maxTokenDF: settings.search_max_token_df,
                                    ftsHitBudget: settings.search_fts_hit_budget)
        self.review = ReviewService(store: lib, index: index,
                                    confidenceThreshold: settings.review_confidence_threshold)
        self.trash = TrashService(store: lib, index: index, vectors: vectors,
                                  retentionDays: settings.trash_retention_days)
        self.cleanup = CleanupService(store: lib, index: index, trash: trash,
                                      duplicateThreshold: settings.duplicate_similarity_threshold,
                                      coldDays: settings.archive_cold_days)
        self.storage = StorageService(store: lib, index: index, embCache: embCache)

        if settings.output_mode != "file" {
            let ix = IndexerService(store: lib, index: index, cache: embCache,
                                    gateway: gateway, vectors: vectors)
            self.indexer = ix
            self.scheduler = IndexScheduler(index: index, indexer: ix, gateway: gateway)
        } else {
            self.indexer = nil
            self.scheduler = nil
        }
    }

    /// S1: the settings page saved — push the new values into every mutable
    /// service property and re-trigger the scheduler (budget / threshold /
    /// endpoint changes take effect without a restart). The library root
    /// and output_mode changes need a restart (the assemblies are built
    /// once at launch — documented in the handoff).
    func applySettings(_ s: AppSettings) {
        settings = s
        // S3 review 第 1 轮 必改 1: re-check the file after a save — the
        // notice clears as soon as settings.json decodes again.
        if case .corrupt(let reason) = SettingsStore.loadState() {
            let backup = SettingsStore.backupCorruptIfNeeded()
            settingsNotice = Strings.settingsCorrupt(reason, backupName: backup?.lastPathComponent)
        } else {
            settingsNotice = nil
        }
        // S1 review#3 必改 2: capture the model the gateway had BEFORE the
        // update. Comparing only against vectors.currentModel misses the
        // clear-and-re-enter path: the user clears the embedding config
        // (matrix emptied, currentModel ""), an in-flight document's
        // adoptModelIfEmpty("m1") re-adopts the empty matrix, and filling
        // m1 back in then looks like "no change" — the matrix keeps only
        // that one document while the DB holds all of them.
        let oldModel = gateway.provider("embedding").model
        gateway.updateSettings(s)
        trash.retentionDays = s.trash_retention_days
        cleanup.duplicateThreshold = s.duplicate_similarity_threshold
        cleanup.coldDays = s.archive_cold_days
        review.confidenceThreshold = s.review_confidence_threshold
        search.maxTokenDF = s.search_max_token_df
        search.ftsHitBudget = s.search_fts_hit_budget
        // Review #4: an embedding-model change switches the matrix with
        // the gateway — cleared and reloaded for the new model. In-flight
        // indexing is model-guarded (IndexerService), so old-model results
        // never land in the new matrix. S1 review#3-3b: the model comparison
        // reads vectors.currentModel UNDER the matrix lock (was a bare
        // `vectors.model`, racing reset()).
        let newModel = gateway.provider("embedding").model
        if newModel != oldModel || newModel != vectors.currentModel {
            reloadMatrix(model: newModel)
        }
        // S4 review 第 1 轮 必改 1：确认换模型后必须真的重建——给每个
        // 缺新模型向量的已入库文档排一个持久 process 任务（重启不丢、
        // 受每日预算限制、失败照常重试）。本方法末尾的 scheduler
        // trigger 会立刻开始跑。清空嵌入（newModel ""）没有向量可排，
        // 跳过。「清空再填回同一模型」（newModel == oldModel）时数据库
        // 里已有该模型的向量，reloadMatrix 会装回来，同样不用排。
        //
        // S4 review 第 2 轮 应改 3：排任务失败要让用户看见并重试——失败
        // 留下 reembedNotice（KB 窗口横幅 + 设置页），且只要提示还在，
        // 之后每一次保存都重排一次（再次保存即可重试；这一步故意放在
        // reloadMatrix 的 if 之外——同模型重存时外层条件为假，重排仍
        // 要发生）。重排成功即清除。
        if newModel != oldModel || reembedNotice != nil {
            do {
                let n = try index.enqueueReembedJobs(forModel: newModel)
                debugLog("applySettings: enqueued \(n) re-embed jobs for model \(newModel)")
                if reembedNotice != nil {
                    reembedNotice = nil
                    onReembedNotice?(nil)
                }
            } catch {
                let msg = Strings.reembedEnqueueFailed(error.localizedDescription)
                reembedNotice = msg
                debugLog("applySettings: re-embed enqueue failed — \(error.localizedDescription)")
                onReembedNotice?(msg)
            }
        }
        // Review #2: a settings change is an explicit event — it resurrects
        // failed jobs once (the user's per-job retry stays retryFailedJob).
        _ = index.resurrectFailedJobs()
        scheduler?.trigger()
    }

    /// S1 review#2 应改 5: saveAll used to call applySettings ON THE MAIN
    /// THREAD — and applySettings runs resurrectFailedJobs() (a DB write) and,
    /// on a model change, reloadMatrix() (reads EVERY vector out of the DB).
    /// While an indexing pass holds db.critical that froze the UI. Both now
    /// run on ONE serial background queue, so consecutive saves are applied in
    /// order and the last one wins.
    private let settingsQueue = DispatchQueue(label: "io.lovsld.notchdrop.settings",
                                              qos: .utility)
    func applySettingsOnBackground(_ s: AppSettings) {
        settingsQueue.async { [weak self] in self?.applySettings(s) }
    }

    /// S4 A7: approximate paid-embedding calls after an embedding-model
    /// switch — total chunks minus what EmbeddingCache already holds for
    /// the NEW model (the settings confirmation quotes this). Approximate
    /// by design: stale cache entries for chunks that no longer exist make
    /// the estimate slightly low, and the stored count is the ceiling of
    /// real hits.
    func estimateReembed(newModel: String) -> (chunks: Int, calls: Int) {
        var chunks = 0
        _ = try? index.db.stmt("SELECT COUNT(*) FROM chunks").each { chunks = $0.int(0) }
        return (chunks, max(0, chunks - embCache.count(model: newModel)))
    }

    // MARK: trash auto-clean (S3 item 7)

    /// Serial queue the purge runs on. The trash is FILES, not index rows, so
    /// this must work even when the index is offline — which is why it lives
    /// here and not in NotchController.wireLibrary: that returns early in
    /// "file" output mode and again when the index failed to open, and in
    /// both cases the trash would never be cleaned.
    private let trashQueue = DispatchQueue(label: "io.lovsld.notchdrop.trashclean",
                                           qos: .utility)
    private let cleanLock = NSLock()
    private var cleanTimer: DispatchSourceTimer?
    private var cleanWakeObserver: Any?
    /// Bumped on every start/stop so a timer or wake callback from a
    /// superseded generation is ignored instead of firing a stale pass.
    private var cleanGeneration = 0

    /// S3 item 7: enable the retention auto-clean — once at startup, then
    /// every day at the local midnight boundary. `retentionDays == 0` means
    /// never: the timer stays scheduled and simply no-ops, so a 0 → 30 change
    /// in settings takes effect without a restart (applySettings already
    /// pushes the new value into `trash.retentionDays`).
    ///
    /// Call once, after the assembly exists. NOT from init: init must finish
    /// all stored properties before any method call, and it runs for every
    /// test-constructed instance — a timer started there would outlive the
    /// test.
    func startTrashAutoClean() {
        cleanLock.lock()
        cleanGeneration += 1
        let gen = cleanGeneration
        cleanLock.unlock()
        // First pass now, off the main thread.
        trashQueue.async { [weak self] in self?.runTrashPass() }
        scheduleTrashPass(at: Self.nextLocalMidnight(from: Date()), gen: gen)
        // A machine that slept past the boundary must clean on wake, not 24 h
        // later — the same reason IndexScheduler watches for it.
        cleanLock.lock()
        cleanWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil,
            queue: OperationQueue.main) { [weak self] _ in
            guard let self else { return }
            self.cleanLock.lock()
            let g = self.cleanGeneration
            self.cleanLock.unlock()
            guard g == gen else { return }
            self.trashQueue.async { [weak self] in self?.runTrashPass() }
            self.scheduleTrashPass(at: Self.nextLocalMidnight(from: Date()), gen: gen)
        }
        cleanLock.unlock()
    }

    /// Re-arm the daily timer. A non-repeating source rescheduled after every
    /// fire, so a missed fire (sleep, a long pass) cannot drift the boundary.
    private func scheduleTrashPass(at when: Date, gen: Int) {
        cleanLock.lock()
        cleanTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: trashQueue)
        // Monotonic deadline: add the gap to *now's* uptime, not to zero.
        // Turning the gap into a raw uptime value lands the deadline in the
        // past on any machine up longer than the gap — always, past a few
        // hours — so the source fires at once, and rescheduling into the same
        // past deadline turns the pass into a tight loop. A wall deadline
        // would be more correct across sleep (IndexScheduler.wakeScheduler
        // uses one), but DispatchTime in this SDK only exposes
        // uptimeNanoseconds; the wake observer below covers the
        // slept-past-the-boundary case, and rescheduling at the next midnight
        // after every fire keeps any drift to one day.
        let interval = max(1.0, when.timeIntervalSinceNow)
        t.schedule(deadline: DispatchTime.now() + DispatchTimeInterval.seconds(Int(interval)),
                   repeating: 86400)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.cleanLock.lock()
            let g = self.cleanGeneration
            self.cleanLock.unlock()
            guard g == gen else { return }
            self.runTrashPass()
            self.scheduleTrashPass(at: Self.nextLocalMidnight(from: Date()), gen: gen)
        }
        cleanTimer = t
        cleanLock.unlock()
        t.resume()
    }

    static func nextLocalMidnight(from date: Date) -> Date {
        let c = Calendar.current
        return c.date(byAdding: .day, value: 1, to: c.startOfDay(for: date))
            ?? date.addingTimeInterval(86400)
    }

    /// One purge pass: back-stamp first (item 6 — files that entered the
    /// trash before timestamps existed get the current time, so the retention
    /// window starts now instead of their modification time), then purge.
    private func runTrashPass() {
        // S3 review 第 1 轮 必改 1: never act on defaults the user never
        // chose. An unreadable settings file blocks the WHOLE pass —
        // back-stamping writes to files too. Re-checked per pass, so fixing
        // the file re-enables the next scheduled pass without a restart.
        if case .corrupt(let reason) = SettingsStore.loadState() {
            debugLog("AppServices: trash pass skipped — settings unreadable (\(reason))")
            return
        }
        // S3 review 第 2 轮 必改 2: only days > 0 count as "enabled".
        // During a 0 (never clean) stretch the activation stamp must not
        // exist: a user who runs 0 for two months and then switches to 30
        // would otherwise resume a two-month-old window and delete old
        // files at once. Turning it off also clears any earlier stamp, so
        // a later re-enable starts a fresh window.
        guard trash.retentionDays > 0 else {
            trash.clearCleanActivated()
            return
        }
        // S3 review 第 1 轮 必改 2: stamp the first-enable moment BEFORE the
        // purge — already-trashed files get their retention window from this
        // day (max(trashed_at, activation)), never from their old timestamp.
        // S3 review 第 2 轮 必改 2: if the stamp cannot be recorded or read,
        // do NOT purge — without a verifiable activation moment the window
        // math degrades into "delete everything at once", the one thing the
        // stamp exists to prevent.
        guard trash.ensureCleanActivated() else {
            debugLog("AppServices: trash pass skipped — activation stamp unavailable")
            return
        }
        trash.backStampMissingTimestamps()
        trash.purgeExpired()
    }

    /// Cancel the timer and the wake observer. Called on
    /// NSApplication.willTerminateNotification; without it the observer keeps
    /// a closure alive past teardown.
    func stopTrashAutoClean() {
        cleanLock.lock()
        cleanGeneration += 1
        cleanTimer?.cancel()
        cleanTimer = nil
        if let o = cleanWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            cleanWakeObserver = nil
        }
        cleanLock.unlock()
    }

    /// True when an open error means the file is CORRUPT (vs. a permission /
    /// IO problem that must leave the file alone).
    static func isCorruption(_ error: Error) -> Bool {
        let m = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return m.contains("not a database") || m.contains("file is encrypted")
            || m.contains("malformed")
    }
}