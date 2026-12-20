import AppKit

/// Borderless panel glued to the notch area. Idle: invisible. Hover: expanded
/// receive zone. Tasks: remaining-count digit + green progress ring + red
/// failure count; red count opens the failure panel; drain shows a toast.
final class NotchPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level.statusBar + 2
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
    }
    override var canBecomeKey: Bool { true }
}

final class NotchView: NSView {
    var onRedClick: (() -> Void)?
    var onDrop: (([String]) -> Void)?
    /// Fired true when a drag enters the receive zone, false when it leaves/ends.
    var onDragActive: ((Bool) -> Void)?
    /// Height of the physical notch band at the top of the panel. The notch is a
    /// cutout that emits no light, so anything drawn in that band is invisible;
    /// content is therefore drawn below it.
    var notchHeight: CGFloat = 32

    private let ring = CAShapeLayer()
    private var hover = false
    private var toastText: String?
    private var remainingCount = 0
    private var failureCount = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        ring.fillColor = nil
        ring.strokeColor = NSColor.systemGreen.cgColor
        ring.lineWidth = 2.5
        ring.strokeEnd = 0
        layer?.addSublayer(ring)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Vertical center of the region below the notch, where content is visible.
    private var contentCY: CGFloat {
        let below = bounds.height - notchHeight
        return below > 24 ? below / 2 : bounds.midY
    }

    override func draw(_ dirty: NSRect) {
        // Always paint the black plate: the window must have opaque pixels to be
        // hit-tested for drags (a fully transparent window receives none).
        NSColor.black.setFill()
        let path = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        path.fill()
        if hover {
            NSColor.systemGreen.withAlphaComponent(0.9).setStroke()
            path.lineWidth = 2
            path.stroke()
        }
        let cy = contentCY
        if remainingCount > 0 {
            let s = NSAttributedString(string: "\(remainingCount)", attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: NSColor.white])
            let sz = s.size()
            s.draw(at: NSPoint(x: bounds.midX - sz.width / 2, y: cy - sz.height / 2))
        }
        if failureCount > 0 {
            let s = NSAttributedString(string: "✕\(failureCount)", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.systemRed])
            s.draw(at: NSPoint(x: bounds.maxX - 40, y: cy - 8))
        }
        if let toastText {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
            let s = NSAttributedString(string: toastText, attributes: attrs)
            let sz = s.size()
            s.draw(at: NSPoint(x: bounds.midX - sz.width / 2, y: cy - sz.height / 2))
        }
    }

    override func mouseDown(with event: NSEvent) {
        // The red failure count sits at the right edge; clicking it opens the list.
        if failureCount > 0 {
            let p = convert(event.locationInWindow, from: nil)
            if p.x > bounds.maxX - 48 { onRedClick?() }
        }
    }

    func setHover(_ h: Bool) { hover = h; needsDisplay = true }
    func setToast(_ t: String?) { toastText = t; needsDisplay = true }

    func update(remaining: Int, progress: Double, failures: Int) {
        remainingCount = remaining
        failureCount = failures
        let cy = contentCY
        let d = min(bounds.height - notchHeight, bounds.width) - 8
        if d > 0 {
            ring.path = CGPath(ellipseIn: CGRect(x: bounds.midX - d / 2, y: cy - d / 2,
                                                 width: d, height: d), transform: nil)
            ring.strokeEnd = CGFloat(max(0, min(1, progress)))
        }
        needsDisplay = true
        if dragLog {
            FileHandle.standardError.write("update: rem=\(remaining) fails=\(failures) cy=\(cy) bounds=\(bounds)\n".data(using: .utf8)!)
        }
    }

    // MARK: drag & drop
    private var dragLog: Bool { ProcessInfo.processInfo.environment["NOTCH_DEBUG_LOG"] != nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if dragLog { FileHandle.standardError.write("drag: entered\n".data(using: .utf8)!) }
        setHover(true); onDragActive?(true); return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        if dragLog { FileHandle.standardError.write("drag: exited\n".data(using: .utf8)!) }
        setHover(false); onDragActive?(false)
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        if dragLog { FileHandle.standardError.write("drag: ended\n".data(using: .utf8)!) }
        setHover(false); onDragActive?(false)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let items = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                                options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !items.isEmpty else { return false }
        if dragLog { FileHandle.standardError.write("drag: dropped \(items.count) item(s)\n".data(using: .utf8)!) }
        // Enqueue before deactivating, so setDragActive sees a non-empty queue and
        // does not collapse the panel out from under the fresh count.
        onDrop?(items.map { $0.path })
        setHover(false); onDragActive?(false)
        return true
    }
}

/// Failure list panel shown under the notch when the red count is clicked.
final class FailurePanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 420, height: 200),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        level = NSWindow.Level.statusBar + 1
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }
    override var canBecomeKey: Bool { true }
}