import Foundation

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

    private(set) var settings: AppSettings
    let lib: LibraryStore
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

    /// Load the matrix for `model` from the index (batched reads, no long
    /// lock) — used at init and when the embedding model changes (review
    /// #4: the matrix switches WITH the gateway, old-model rows cleared).
    func reloadMatrix(model: String) {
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
            debugLog("AppServices: matrix reload failed for \(model): \(error)")
        }
        if !loaded.isEmpty { vectors.loadAll(vectors: loaded) }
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
        try lib.ensureDirs()
        self.index = try IndexStore(
            path: lib.indexDir.appendingPathComponent("index.sqlite").path)
        // Zone exclusions (trash/, archive/) are relative to the library
        // root — the index needs to know it.
        index.libraryRoot = lib.root
        // Review (小问题): a CORRUPT embedding cache is rebuildable — back
        // it up and start fresh instead of failing the whole assembly (the
        // index is user data; the cache is not).
        let cachePath = lib.indexDir.appendingPathComponent("embcache.sqlite").path
        do {
            self.embCache = try EmbeddingCache(path: cachePath)
        } catch {
            let backup = cachePath + ".corrupt-\(Int(Date().timeIntervalSince1970))"
            try? FileManager.default.moveItem(atPath: cachePath, toPath: backup)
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
        // never land in the new matrix.
        let newModel = gateway.provider("embedding").model
        if newModel != vectors.model {
            reloadMatrix(model: newModel)
        }
        // Review #2: a settings change is an explicit event — it resurrects
        // failed jobs once (the user's per-job retry stays retryFailedJob).
        _ = index.resurrectFailedJobs()
        scheduler?.trigger()
    }
}