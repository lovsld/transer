import AppKit
import SwiftUI

/// Hosts the SwiftUI shell inside the fixed-size panel.
///
/// Two responsibilities:
/// 1. **Hit testing** — the window is 640×240 but the shape is much smaller;
///    clicks outside the shape's rect must fall through to the menu bar and
///    whatever is under the window. `hitTest` returns nil there.
/// 2. **Drag destination fallback** — `.onDrop` on a borderless NSPanel proved
///    unreliable in testing (the SwiftUI drop machinery needs a key window for
///    drag highlighting), so this NSView implements `NSDraggingDestination`
///    directly.
final class NotchHostingView: NSHostingView<NotchRootView> {
    /// Rect of the current shape in this view's coordinates (y up).
    var shapeRectProvider: () -> CGRect = { .zero }
    /// Accepted drop targets: file paths, link strings, or raw text strings.
    var onDropTargets: ([String]) -> Void = { _ in }
    var onDragEnteredShape: () -> Void = {}
    var onDragExitedShape: () -> Void = {}

    required init(rootView: NotchRootView) {
        super.init(rootView: rootView)
        registerForDraggedTypes([.fileURL, .URL, .string])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Only the shape's rect receives events; everything else passes through.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let r = shapeRectProvider()
        debugLog("hitTest \(point) shape=\(r)")
        guard r.width > 0, r.height > 0 else { return nil }
        return r.contains(convert(point, from: superview)) ? super.hitTest(point) : nil
    }

    override var acceptsFirstResponder: Bool { true }

    // MARK: NSDraggingDestination

    private func shapeContains(_ info: NSDraggingInfo) -> Bool {
        let p = convert(info.draggingLocation, from: nil)
        return shapeRectProvider().contains(p)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        debugLog("drag: entered")
        onDragEnteredShape()
        return shapeContains(sender) ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        return shapeContains(sender) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        debugLog("drag: exited")
        onDragExitedShape()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        debugLog("drag: ended")
        onDragExitedShape()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        var targets: [String] = []
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            targets.append(contentsOf: fileURLs.map { $0.isFileURL ? $0.path : $0.absoluteString })
        }
        // Links dragged as URLs, and plain text (no converter registered yet,
        // so it surfaces as a failure — the task's follow-up list).
        if targets.isEmpty, let str = pb.string(forType: .string), !str.isEmpty {
            targets = [str]
        }
        guard !targets.isEmpty else { return false }
        debugLog("drag: dropped \(targets.count) item(s)")
        onDropTargets(targets)
        return true
    }
}