import Foundation

/// Step 2e: assembles the KnowledgeBaseModel from the user's settings and
/// library — the same wiring the notch uses (LibraryStore / IndexStore /
/// ModelGateway), plus the resident vector matrix loaded from the index DB
/// for the CURRENT embedding model (hybrid search needs it; FTS-only when
/// embeddings are unconfigured or the model has no vectors yet).
func makeKnowledgeBaseModel() -> KnowledgeBaseModel {
    let settings = SettingsStore.load()
    let libRoot: URL = {
        if let env = ProcessInfo.processInfo.environment["NOTCH_LIBRARY_DIR"] {
            return URL(fileURLWithPath: env)
        }
        if !settings.library_dir.isEmpty { return URL(fileURLWithPath: settings.library_dir) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NotchDropLibrary")
    }()
    let lib = LibraryStore(root: libRoot)
    try? lib.ensureDirs()
    let indexURL = lib.indexDir.appendingPathComponent("index.sqlite").path
    let idx = (try? IndexStore(path: indexURL)) ?? (try! IndexStore(path: ":memory:"))
    // Zone exclusions (trash/, archive/) are relative to the library root
    // (step 2e fix 6) — the index needs to know it.
    idx.libraryRoot = lib.root
    let cache = (try? EmbeddingCache(
        path: lib.indexDir.appendingPathComponent("embcache.sqlite").path))
        ?? (try! EmbeddingCache(path: ":memory:"))

    let gw = ModelGateway(settings: settings, usageStore: idx)
    let embModel = gw.provider("embedding").model

    // Resident matrix for the current model (empty → FTS-only search).
    var dim = 0
    var vecs: [(id: Int, vec: [Float])] = []
    if !embModel.isEmpty {
        _ = try? idx.db.stmt("SELECT chunk_id, vec FROM vectors WHERE model=?")
            .bind(1, embModel).each { row in
                guard let blob = row.data(1) else { return }
                let d = blob.count / 4
                if dim == 0 { dim = d }
                vecs.append((row.int(0), EmbeddingCache.decode(blob, dim: d)))
            }
    }
    let vs = ResidentVectorStore(model: embModel, dim: max(dim, 1))
    if !vecs.isEmpty { vs.loadAll(vectors: vecs) }

    let search = SearchService(index: idx, vectors: vs, gateway: gw, libraryRoot: lib.root)
    let review = ReviewService(store: lib, index: idx)
    let trash = TrashService(store: lib, index: idx, vectors: vs)
    let cleanup = CleanupService(store: lib, index: idx, trash: trash)
    let storage = StorageService(store: lib, index: idx, embCache: cache)
    return KnowledgeBaseModel(lib: lib, index: idx, search: search, review: review,
                              cleanup: cleanup, trash: trash, storage: storage, gateway: gw)
}

/// Calibration context for the settings entry (step 2f): the gateway, the
/// index, and the resident matrix for the CURRENT embedding model — the same
/// trio `NotchDrop calibrate` uses. nil when the index cannot be opened.
func makeCalibrationContext() -> (gateway: ModelGateway, index: IndexStore,
                                  vectors: ResidentVectorStore)? {
    let settings = SettingsStore.load()
    let libRoot: URL = {
        if let env = ProcessInfo.processInfo.environment["NOTCH_LIBRARY_DIR"] {
            return URL(fileURLWithPath: env)
        }
        if !settings.library_dir.isEmpty { return URL(fileURLWithPath: settings.library_dir) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NotchDropLibrary")
    }()
    let lib = LibraryStore(root: libRoot)
    guard let idx = try? IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
    else { return nil }
    idx.libraryRoot = lib.root
    let gw = ModelGateway(settings: settings, usageStore: idx)
    let embModel = gw.provider("embedding").model
    var dim = 0
    var vecs: [(id: Int, vec: [Float])] = []
    if !embModel.isEmpty {
        _ = try? idx.db.stmt("SELECT chunk_id, vec FROM vectors WHERE model=?")
            .bind(1, embModel).each { row in
                guard let blob = row.data(1) else { return }
                let d = blob.count / 4
                if dim == 0 { dim = d }
                vecs.append((row.int(0), EmbeddingCache.decode(blob, dim: d)))
            }
    }
    let vs = ResidentVectorStore(model: embModel, dim: max(dim, 1))
    if !vecs.isEmpty { vs.loadAll(vectors: vecs) }
    return (gw, idx, vs)
}