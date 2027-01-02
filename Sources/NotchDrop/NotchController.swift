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

    /// Step S2 (建议并入): the app used to exit without stopping the engine,
    /// leaving the Python process orphaned. Stop signal first, kill after the
    /// timeout — and only the process this controller started.
    func shutdown() {
        queue.shutdown()
    }

    /// S4 B6 回归修复：设置页保存密钥后由 main.swift 的 onKeysSaved 调到
    /// 这里——把当前完整的密钥集合重发给运行中的引擎（见 Queue）。
    func refreshEngineKeys() {
        queue.refreshEngineKeys()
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

    /// S1 review#2-1: the index-offline result writer, extracted so it can be
    /// tested without a running controller. `library` mode writes the
    /// conversion into the Library inbox (the next launch's startup sweep
    /// indexes it once the index is reachable); `file` mode keeps the legacy
    /// Output folder. The closure captures `lib` STRONGLY — the old `[weak lib]`
    /// let the store dealloc the moment wireLibrary returned, so every write
    /// hit `guard let lib else { throw }` and the conversion result was lost.
    static func offlineResultWriter(lib: LibraryStore,
                                    outputMode: String) -> (String, String) throws -> String {
        let idGen = { ULID.make() }
        return { target, text in
            if outputMode == "file" {
                return try Output.write(baseName: target, text: text).path
            }
            let isURL = target.hasPrefix("http://") || target.hasPrefix("https://")
            do {
                let url = try lib.writeNew(
                    id: idGen(), title: (target as NSString).lastPathComponent,
                    sourceType: isURL ? "url" : "file", source: target,
                    body: Data(text.utf8))
                debugLog("library: wrote inbox/\(url.lastPathComponent) (index offline)")
                return url.path
            } catch LibraryStore.WriteError.libraryMoved {
                // S3 review 第 2 轮 必改 1: the library was moved — the inbox
                // write refused (rightly: recreating the old path would hide
                // the real library). The conversion result must not be lost:
                // it goes to the Output folder instead, where the user still
                // finds it; the move stays visible on the next launch.
                let out = try Output.write(baseName: target, text: text)
                debugLog("library moved: wrote \(out.lastPathComponent) to the Output folder instead of the inbox")
                return out.path
            }
        }
    }

    /// output_mode = "library" (default): conversion results go into the
    /// Library inbox and the Indexer internalizes them; "file" keeps the
    /// legacy Output folder (Queue default). Indexing runs on the
    /// scheduler's utility queue so the UI never blocks.
    private func wireLibrary() {
        Self.wireLibrary(queue, shared: AppServices.shared, settings: SettingsStore.load())
    }

    /// S4 review 第 1 轮 必改 3: the in-place library recovery must re-run
    /// the PRODUCTION wiring against the new assembly — the startup call
    /// pointed `queue.resultWriter` at the old (missing) root's offline
    /// writer, so every drop kept landing in the Output folder instead of
    /// the recovered library, and the recovered scheduler's startup sweep
    /// never ran. The instance method only re-reads `AppServices.shared`
    /// (pointLibrary already swapped it) and re-applies this wiring.
    func rewireLibraryAfterRecovery() {
        wireLibrary()
    }

    /// S4 review 第 1 轮 必改 3: the queue↔library wiring in one testable
    /// place — the startup path, the recovery path (rewireLibraryAfterRecovery)
    /// and the tests all drive THIS code, not a copy of it.
    static func wireLibrary(_ queue: Queue, shared: AppServices?, settings: AppSettings) {
        // S1: the notch consumes the ONE assembly (AppServices.shared) — no
        // second IndexStore/gateway/matrix here, so db.critical serializes
        // against the KB window and the indexer shares the resident matrix.
        guard let services = shared else {
            // Review (小问题): the index could not be opened — dropped files
            // still go to the library inbox (never silently to the legacy
            // Output folder); the next launch's startup sweep indexes them
            // once the index is reachable. The KB window shows the reason
            // (indexError banner).
            debugLog("wireLibrary: no AppServices (index open failed) — drops go to inbox")
            let lib = LibraryStore(root: AppServices.resolveRoot(settings: settings))
            _ = try? lib.ensureDirs()
            queue.resultWriter = NotchController.offlineResultWriter(
                lib: lib, outputMode: settings.output_mode)
            return
        }
        // "file" mode: no auto-indexing, but everything else stays wired
        // (the KB window opens regardless — it never depended on this).
        guard services.indexer != nil, let sched = services.scheduler else { return }
        let lib = services.lib
        // Engine-reported converter usage lands in the same ledger.
        queue.onUsage = { [weak gw = services.gateway] capability, calls, tokens in
            gw?.recordUsage(capability: capability, calls: calls, tokens: tokens)
        }

        let idGen = { ULID.make() }
        queue.resultWriter = { [weak lib, weak sched] target, text in
            guard let lib else { throw NSError(domain: "NotchDrop", code: 9) }
            let isURL = target.hasPrefix("http://") || target.hasPrefix("https://")
            let url = try lib.writeNew(
                id: idGen(), title: (target as NSString).lastPathComponent,
                sourceType: isURL ? "url" : "file", source: target,
                body: Data(text.utf8))
            debugLog("library: wrote inbox/\(url.lastPathComponent)")
            // Trigger internalization right after each conversion lands —
            // through the ONE scheduler entry (coalesces with any run in
            // flight; the pass sweeps the inbox itself).
            sched?.trigger()
            return url.path
        }
        // Startup sweep: pick up anything left in inbox/ from previous runs.
        sched.trigger()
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