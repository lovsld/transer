import AppKit
import SwiftUI

/// Single-slot reference box; lets init-time closures reach the controller
/// before its stored properties are all initialized.
final class Box<T> {
    var value: T?
}

/// Wires the queue to the SwiftUI shell: fixed-size panel, one `NotchModel`,
/// drag monitor, and the queue↔model sync. No `setFrame` animation and no
/// hand-written frame layout remain here.
final class NotchController {
    private let queue = Queue()
    private let model: NotchModel
    private let panel: NotchPanel
    private let hosting: NotchHostingView
    private let monitor: DragMonitor
    private var doneWork: DispatchWorkItem?
    private var screen: NSScreen

    init() {
        let scr = NotchGeometry.activeScreen()
        screen = scr
        let geometry = NotchGeometry.compute(for: scr)
        let model = NotchModel(geometry: geometry)
        let panel = NotchPanel(screen: scr)
        let monitor = DragMonitor(model: model)
        monitor.setTrackedScreen(scr)

        // Wiring closures are built before `self` is complete, so `[weak self]`
        // bodies that read stored properties don't compile yet ("used before
        // initialized"). A small `Box` captured by reference is initialized
        // first and filled in right after.
        let box = Box<NotchController>()
        let root = NotchRootView(
            model: model,
            onOpenFailures: { [weak box] in box?.value?.openFailures() },
            onClearFailures: { [weak box] in box?.value?.clearFailures() },
            onRetryEngine: { [weak box] in box?.value?.retryEngine() },
            panelSize: NotchPanel.size)
        let h = NotchHostingView(rootView: root)
        h.sizingOptions = [] // SwiftUI content never resizes the window
        h.shapeRectProvider = { [weak model] in
            guard let model else { return .zero }
            return model.shapeRect(in: CGRect(origin: .zero, size: NotchPanel.size))
        }
        h.onDropTargets = { [weak box] targets in box?.value?.dropped(targets) }
        h.onDragEnteredShape = { [weak box] in box?.value?.dragEntered() }
        h.onDragExitedShape = { [weak box] in box?.value?.dragExited() }
        panel.contentView = h

        monitor.isPanelEventProvider = { [weak panel] e in
            guard let panel else { return false }
            return e.windowNumber == panel.windowNumber
        }

        self.model = model
        self.panel = panel
        self.hosting = h
        self.monitor = monitor
        box.value = self

        queue.onDirty = { [weak self] in DispatchQueue.main.async { self?.syncQueue() } }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.rescreen() }
    }

    func run() {
        panel.orderFront(nil)
        debugLog("panel frame after orderFront: \(panel.frame)")
        // S1 diagnostics: log the panel state in BOTH active (becomeKey) and
        // inactive (resignKey) states — answers "is the active state pushed
        // down 33pt as well?" — plus a steady-state sample 1s after launch.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(
                forName: name, object: panel, queue: .main) { [weak self] _ in
                self?.logPanelState(name == NSWindow.didBecomeKeyNotification
                                    ? "becomeKey(active)" : "resignKey(inactive)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.logPanelState("steady+1s")
        }
        monitor.start()
        // Step S2: engine lifecycle → UI. Failed phase shows the clear prompt
        // + 重试; a recovered running phase dismisses it. Launch failure is
        // reported by Queue.start() through the same path (no more silent
        // `try?`).
        queue.supervisor.onPhase = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .failed(let message):
                self.model.engineError = message
                self.model.state = .engineFailed
            case .running:
                if self.model.state == .engineFailed {
                    self.model.engineError = nil
                    self.model.state = self.queue.remaining > 0 ? .working : .idle
                }
            case .idle, .restarting:
                break   // transient; the prompt stays up until resolved
            }
        }
        do {
            try queue.start()
        } catch {
            debugLog("engine start failed: \(error.localizedDescription)")
            // supervisor.launchFailed already fired .failed → prompt is up.
        }
        wireLibrary()
        if let env = ProcessInfo.processInfo.environment["NOTCH_DEBUG_ENQUEUE"], !env.isEmpty {
            queue.enqueue(targets: env.components(separatedBy: ",").filter { !$0.isEmpty })
        }
    }

    /// S1: frame vs the intended top-glued position, with the level.
    private func logPanelState(_ tag: String) {
        let targetTop = screen.frame.maxY
        debugLog("panel state [\(tag)]: frame=\(panel.frame) level=\(panel.level.rawValue) "
            + "topDelta(target-actual)=\(targetTop - panel.frame.maxY)")
    }

    // MARK: library wiring

    /// output_mode = "library" (default): conversion results go into the
    /// Library inbox and the Indexer internalizes them; "file" keeps the
    /// legacy Output folder (Queue default). The indexer runs on a utility
    /// queue so the UI never blocks.
    private lazy var indexerQueue = DispatchQueue(label: "io.lovsld.notchdrop.indexer",
                                                  qos: .utility)
    private var indexer: IndexerService?
    private var gateway: ModelGateway?

    private func wireLibrary() {
        let settings = SettingsStore.load()
        guard settings.output_mode != "file" else { return }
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
        guard let idx = try? IndexStore(
            path: lib.indexDir.appendingPathComponent("index.sqlite").path),
            let cache = try? EmbeddingCache(
                path: lib.indexDir.appendingPathComponent("embcache.sqlite").path) else { return }
        let gw = ModelGateway(settings: settings, usageStore: idx)
        let vs = ResidentVectorStore(model: idx.embeddingModel, dim: 0)
        let svc = IndexerService(store: lib, index: idx, cache: cache, gateway: gw, vectors: vs)
        indexer = svc
        gateway = gw
        // Engine-reported converter usage lands in the same ledger.
        queue.onUsage = { [weak gw] capability, calls, tokens in
            gw?.recordUsage(capability: capability, calls: calls, tokens: tokens)
        }

        let idGen = { ULID.make() }
        queue.resultWriter = { [weak lib, weak svc] target, text in
            guard let lib else { throw NSError(domain: "NotchDrop", code: 9) }
            let isURL = target.hasPrefix("http://") || target.hasPrefix("https://")
            let url = try lib.writeNew(
                id: idGen(), title: (target as NSString).lastPathComponent,
                sourceType: isURL ? "url" : "file", source: target,
                body: Data(text.utf8))
            debugLog("library: wrote inbox/\(url.lastPathComponent)")
            // Trigger internalization right after each conversion lands.
            self.indexerQueue.async { [weak svc] in
                svc?.sweepInbox()
                let r = svc?.run()
                debugLog("indexer: post-drop processed=\(r?.processed ?? -1)")
            }
            return url.path
        }
        // Startup sweep: pick up anything left in inbox/ from previous runs.
        indexerQueue.async { [weak svc] in
            svc?.sweepInbox()
            let r = svc?.run()
            debugLog("indexer: sweep done processed=\(r?.processed ?? -1)")
        }
    }

    // MARK: queue → model

    /// Single source of truth for the state implied by the queue.
    private func syncQueue() {
        let remaining = queue.remaining
        let failures = queue.failures
        model.remaining = remaining
        model.progress = queue.progress
        model.failures = failures
        debugLog("sync: state=\(model.state) rem=\(remaining) done=\(queue.completed)/\(queue.total) fails=\(failures.count)")

        if remaining > 0 {
            doneWork?.cancel()
            model.state = .working
            return
        }
        guard queue.total > 0 else { return } // fresh queue, nothing ran yet
        // Queue drained.
        if !failures.isEmpty {
            // NOTCH_DEBUG_OPENFAIL jumps straight to the expanded list so the
            // failure-list layout can be checked without a click.
            if ProcessInfo.processInfo.environment["NOTCH_DEBUG_OPENFAIL"] != nil {
                model.state = .failureList
            } else if model.state != .failureList {
                model.state = .failed
            }
            return
        }
        model.state = .done
        doneWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.queue.remaining == 0 else { return }
            if self.model.state == .done { self.model.state = .idle }
        }
        doneWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    // MARK: drag & drop

    private func dragEntered() {
        if model.state == .armed || model.state == .idle { model.state = .targeted }
    }

    private func dragExited() {
        if model.state == .targeted { model.state = .armed }
    }

    private func dropped(_ targets: [String]) {
        model.state = .armed // keep the shape up; syncQueue() flips to .working
        // File paths → DropExpander expands directories; link strings →
        // Router maps http(s) → url/online. Plain text has no converter
        // registered yet, so it surfaces as a failure — see the task's
        // follow-up list.
        let expanded = DropExpander.expand(targets)
        debugLog("drop: \(expanded.count) target(s)")
        queue.enqueue(targets: expanded)
    }

    private func openFailures() {
        if model.state == .failed || model.state == .failureList {
            model.state = .failureList
        }
    }

    private func clearFailures() {
        queue.clearFailures()
        model.state = queue.remaining > 0 ? .working : .idle
    }

    /// Step S2: the 重试 button — fresh attempt budget, restart now.
    private func retryEngine() {
        queue.supervisor.userRetry()
    }

    // MARK: screen changes

    private func rescreen() {
        let newScreen = NotchGeometry.activeScreen()
        screen = newScreen
        model.geometry = NotchGeometry.compute(for: newScreen)
        panel.position(on: newScreen)
        monitor.setTrackedScreen(newScreen)
        debugLog("rescreen: \(newScreen.localizedName)")
    }
}