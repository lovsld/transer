import AppKit

/// Watches global mouse drags so the notch arms as soon as a file/link/text
/// drag starts near the top of the screen — no need to aim at a thin strip.
///
/// Detection: on `leftMouseDragged`, the `.drag` pasteboard's changeCount is
/// compared against the last seen value; a change plus one of the accepted
/// types (.fileURL/.URL/.string) means a new valid drag began.
///
/// Local events (drags started inside this app) come from a local monitor,
/// which fires alongside the global one.
final class DragMonitor {
    private var globalMonitors: [Any] = []
    private var localMonitors: [Any] = []
    private var lastDragCount = 0
    private weak var model: NotchModel?
    private var collapseWork: DispatchWorkItem?
    /// True when the click is destined for the notch panel itself (matched by
    /// window number, which is immune to cursor-position lag). Those clicks
    /// must not count as "click outside" — the global monitor sees every click.
    var isPanelEventProvider: (NSEvent) -> Bool = { _ in false }
    /// The screen whose notch we track; the controller keeps this current on
    /// screen-parameter changes.
    private var trackedScreen: NSScreen = NotchGeometry.activeScreen()

    init(model: NotchModel) {
        self.model = model
    }

    func setTrackedScreen(_ screen: NSScreen) {
        trackedScreen = screen
    }

    func start() {
        let drag = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] e in
            self?.handle(e)
        }
        let localDrag = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] e in
            self?.handle(e)
            return e
        }
        // Clicking anywhere outside the shape collapses an open failure list.
        // The global monitor sees every click, including ones inside the
        // shape (e.g. the 清除 button), so those must not count as outside.
        let down = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] e in
            guard let self, let model = self.model else { return }
            if self.isPanelEventProvider(e) { return }
            if model.state == .failureList { model.state = .failed }
        }
        let localDown = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { e in
            debugLog("local click at \(NSEvent.mouseLocation)")
            return e
        }
        globalMonitors = [drag, down].compactMap { $0 }
        localMonitors = [localDrag, localDown].compactMap { $0 }
    }

    private func handle(_ event: NSEvent) {
        guard let model else { return }
        let pb = NSPasteboard(name: .drag)
        switch event.type {
        case .leftMouseDragged:
            // New drag? changeCount bumps when a drag session starts.
            if pb.changeCount != lastDragCount {
                lastDragCount = pb.changeCount
                // Accepted drag types: files, links, plain text.
                let types = pb.types ?? []
                let hasContent = types.contains(.fileURL) || types.contains(.URL)
                    || types.contains(.string)
                guard hasContent else { return }
            }
            collapseWork?.cancel()
            let inHot = hotZoneContains(model: model, event: event)
            if inHot, model.state == .idle || model.state == .armed {
                model.state = .armed
            } else if !inHot, model.state == .armed {
                model.state = .idle
            }
        case .leftMouseUp:
            // Drop handled by the view's DropDelegate; if no drop happened,
            // collapse after a short delay.
            if model.isReceivingDrag {
                let w = DispatchWorkItem { [weak model] in
                    if model?.isReceivingDrag == true { model?.state = .idle }
                }
                collapseWork?.cancel()
                collapseWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
            }
        default:
            break
        }
    }

    /// Hot zone: top band of the screen, centered on the notch, 100pt tall.
    /// The band follows the screen the controller tracks (notched display
    /// preferred), not whatever screen is under the cursor.
    private func hotZoneContains(model: NotchModel, event: NSEvent) -> Bool {
        let loc = NSEvent.mouseLocation // global, y up from screen bottom
        let screen = trackedScreen
        let hotH: CGFloat = 100
        let hotW = model.geometry.notchWidth + 200
        let topY = screen.frame.maxY
        let inY = loc.y >= topY - hotH
        let inX = abs(loc.x - screen.frame.midX) <= hotW / 2
        return inY && inX
    }
}