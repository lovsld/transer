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

    private let countLabel = NSTextField(labelWithString: "")
    private let failLabel = NSButton(title: "", target: nil, action: nil)
    private let ring = CAShapeLayer()
    private var hover = false
    private var toastText: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        countLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        countLabel.textColor = .white
        countLabel.alignment = .center
        countLabel.isHidden = true
        addSubview(countLabel)
        failLabel.isBordered = false
        failLabel.bezelStyle = .inline
        failLabel.contentTintColor = .systemRed
        failLabel.attributedTitle = NSAttributedString(string: "", attributes: [
            .foregroundColor: NSColor.systemRed, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        failLabel.isHidden = true
        failLabel.target = self
        failLabel.action = #selector(redClicked)
        addSubview(failLabel)
        ring.fillColor = nil
        ring.strokeColor = NSColor.systemGreen.cgColor
        ring.lineWidth = 2.5
        ring.strokeEnd = 0
        layer?.addSublayer(ring)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func redClicked() { onRedClick?() }

    override func draw(_ dirty: NSRect) {
        NSColor.black.setFill()
        let path = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        path.fill()
        if hover {
            NSColor.systemGreen.withAlphaComponent(0.9).setStroke()
            path.lineWidth = 2
            path.stroke()
        }
        if let toastText {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
            let s = NSAttributedString(string: toastText, attributes: attrs)
            let sz = s.size()
            s.draw(at: NSPoint(x: bounds.midX - sz.width / 2, y: bounds.midY - sz.height / 2))
        }
    }

    func setHover(_ h: Bool) { hover = h; needsDisplay = true; layoutBits() }
    func setToast(_ t: String?) { toastText = t; needsDisplay = true }

    func update(remaining: Int, progress: Double, failures: Int) {
        let busy = remaining > 0 || failures > 0
        countLabel.isHidden = !busy || remaining == 0
        countLabel.stringValue = "\(remaining)"
        failLabel.isHidden = failures == 0
        failLabel.attributedTitle = NSAttributedString(string: "✕\(failures)", attributes: [
            .foregroundColor: NSColor.systemRed, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        let inset: CGFloat = 4
        let d = min(bounds.height, bounds.width) - inset * 2
        ring.path = CGPath(ellipseIn: CGRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2,
                                             width: d, height: d), transform: nil)
        ring.strokeEnd = CGFloat(max(0, min(1, progress)))
        layoutBits()
        needsDisplay = true
    }

    private func layoutBits() {
        countLabel.frame = CGRect(x: bounds.midX - 30, y: bounds.midY - 10, width: 60, height: 20)
        failLabel.frame = CGRect(x: bounds.maxX - 44, y: bounds.midY - 10, width: 40, height: 20)
    }

    // MARK: drag & drop
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        setHover(true); return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { setHover(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { setHover(false) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setHover(false)
        guard let items = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                                options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !items.isEmpty else { return false }
        onDrop?(items.map { $0.path })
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