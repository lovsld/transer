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
        monitor.start()
        try? queue.start()
        if let env = ProcessInfo.processInfo.environment["NOTCH_DEBUG_ENQUEUE"], !env.isEmpty {
            queue.enqueue(targets: env.components(separatedBy: ",").filter { !$0.isEmpty })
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