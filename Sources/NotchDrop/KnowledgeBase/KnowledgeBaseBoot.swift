import Foundation
import AppKit

/// S1: assembles the KnowledgeBaseModel from the ONE AppServices assembly
/// (shared DB connection, matrix, gateway, services — all carrying the
/// user's settings). The KB window opens regardless of `output_mode`; only
/// auto-indexing is mode-gated (inside AppServices).
func makeKnowledgeBaseModel(services: AppServices) -> KnowledgeBaseModel {
    let model = KnowledgeBaseModel(lib: services.lib, index: services.index,
                                   search: services.search, review: services.review,
                                   cleanup: services.cleanup, trash: services.trash,
                                   storage: services.storage, gateway: services.gateway)
    // S3 review 第 1 轮 必改 1: carry the corrupt-settings notice into the
    // window (nil on a normal start).
    model.settingsNotice = services.settingsNotice
    // S3 review 第 1 轮 必改 4: missing-subdirectory notice (nil normally).
    model.libraryNotice = services.libraryNotice
    // S4 review 第 2 轮 应改 3: a failed rebuild enqueue (nil normally).
    model.reembedNotice = services.reembedNotice
    return model
}

/// The KB model for the index-open-failure state (S1): the window opens and
/// shows the prompt instead of content. The placeholder :memory: index is
/// never used for data — it only keeps the model's services non-optional —
/// and the old silent `:memory:` fallback is gone: the user sees WHY.
func makeIndexFailureModel(_ reason: String) -> KnowledgeBaseModel {
    let settings = SettingsStore.load()
    let lib = LibraryStore(root: AppServices.resolveRoot(settings: settings))
    let idx = try! IndexStore(path: ":memory:")   // placeholder, never user data
    idx.libraryRoot = lib.root
    let cache = try! EmbeddingCache(path: ":memory:")
    let gw = ModelGateway(settings: settings, usageStore: idx)
    let vs = ResidentVectorStore(model: "", dim: 0)
    let trash = TrashService(store: lib, index: idx, vectors: vs)
    let model = KnowledgeBaseModel(lib: lib, index: idx,
                                   search: SearchService(index: idx, vectors: vs,
                                                         gateway: gw, libraryRoot: lib.root),
                                   review: ReviewService(store: lib, index: idx),
                                   cleanup: CleanupService(store: lib, index: idx, trash: trash),
                                   trash: trash,
                                   storage: StorageService(store: lib, index: idx, embCache: cache),
                                   gateway: gw)
    model.indexError = Strings.indexOpenFailed(reason)
    return model
}

/// S4 A9: the failure page's way out. Both buttons open a directory picker;
/// the "new library" variant lets the user create a folder inside the panel.
/// Once a directory is chosen, `LibraryRecovery.pointLibrary` persists the
/// choice and retries the assembly in place — on success the window swaps in
/// a healthy model (replaceModel) instead of staying on the dead screen.
/// `onRecovered` runs with the new assembly so the caller can re-wire the
/// rest of the app (S4 review 第 1 轮 必改 3: the notch's queue wiring).
func presentLibraryPanel(model: KnowledgeBaseModel, allowCreate: Bool,
                         onRecovered: ((AppServices) -> Void)? = nil) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = allowCreate
    panel.prompt = allowCreate ? "新建" : "选择"
    panel.begin { resp in
        guard resp == .OK, let url = panel.url else { return }
        // S4 review 第 1 轮 必改 2: the「新建」variant creates the library
        // structure in the chosen folder; the「选择」variant validates it.
        let outcome = LibraryRecovery.pointLibrary(to: url, explicitNew: allowCreate)
        completeLibraryRecovery(outcome, model: model, onRecovered: onRecovered)
    }
}

/// S4 review 第 1 轮 必改 3: everything that happens AFTER a directory was
/// chosen — extracted from the panel callback so tests drive the same
/// orchestration without NSOpenPanel. On success: swap in a healthy KB model,
/// wire indexing, start the retention pass (the failed start never reached
/// it), replace the dead failure screen, and hand the new assembly to
/// `onRecovered` — the notch's queue must be re-wired to it, or every drop
/// keeps using the startup wiring's old-path offline writer.
func completeLibraryRecovery(_ outcome: LibraryRecovery.Outcome,
                             model: KnowledgeBaseModel,
                             onRecovered: ((AppServices) -> Void)? = nil) {
    guard let services = outcome.services else {
        model.recoveryError = outcome.error
        return
    }
    let newModel = makeKnowledgeBaseModel(services: services)
    wireIndexingToKB(services: services, model: newModel)
    // The failed start never got here — start the retention pass now.
    services.startTrashAutoClean()
    KnowledgeBaseWindowController.shared?.replaceModel(with: newModel)
    onRecovered?(services)
}

/// S1 review#6: the indexing↔KB wiring in one testable place — onPass
/// refreshes the window after a pass that moved something, onError shows
/// the stopped-loop reason, onReindex routes retry/restore through the
/// scheduler. main.swift calls this BEFORE the scheduler's first trigger
/// (controller.run() → wireLibrary → trigger), so no pass can complete
/// before the window is listening.
func wireIndexingToKB(services: AppServices, model: KnowledgeBaseModel) {
    // S1 review#2 必改 2: hand the WHOLE result to refreshAfterIndexing so it
    // can tell "this round had a write error" (keep the banner) from "a round
    // moved nothing" (refresh nothing) — the old moved:Int sum lost both.
    services.scheduler?.onPass = { [weak model] r in
        model?.refreshAfterIndexing(r)
    }
    services.scheduler?.onError = { [weak model] msg in
        model?.dispatchMain { model?.indexerError = msg }
    }
    // S1 review#3 小问题: a matrix reload whose DB read failed used to land
    // only in the debug log — the matrix sat empty with nothing on screen.
    services.onIndexError = { [weak model] msg in
        model?.dispatchMain { model?.indexerError = msg }
    }
    // S4 review 第 2 轮 应改 3: a failed rebuild enqueue shows here and
    // clears when a later save re-queues it successfully.
    services.onReembedNotice = { [weak model] msg in
        model?.dispatchMain { model?.reembedNotice = msg }
    }
    model.onReindex = { [weak services] in services?.scheduler?.trigger() }
}

/// Calibration context for the settings entry: the gateway, the index, and
/// the resident matrix for the CURRENT embedding model — the same trio
/// `NotchDrop calibrate` uses, now straight from the shared assembly.
/// nil when the index could not be opened.
func makeCalibrationContext() -> (gateway: ModelGateway, index: IndexStore,
                                  vectors: ResidentVectorStore)? {
    guard let s = AppServices.shared else { return nil }
    return (s.gateway, s.index, s.vectors)
}