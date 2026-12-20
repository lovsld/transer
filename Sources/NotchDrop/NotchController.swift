import AppKit

/// Owns geometry, panel states and the queue↔UI wiring.
final class NotchController {
    private let queue = Queue()
    private let panel: NotchPanel
    private let view: NotchView
    private let failPanel = FailurePanel()
    private var toastWork: DispatchWorkItem?
    private let screen: NSScreen

    private let idleW: CGFloat = 110
    private let expW: CGFloat = 320

    init() {
        screen = NSScreen.main ?? NSScreen.screens.first!
        let notchH = max(screen.safeAreaInsets.top, 12)
        let h = notchH
        panel = NotchPanel(contentRect: NSRect(x: 0, y: screen.frame.maxY - h, width: idleW, height: h))
        view = NotchView(frame: panel.contentLayoutRect)
        panel.contentView = view
        view.onDrop = { [weak self] paths in
            self?.queue.enqueue(targets: DropExpander.expand(paths))
        }
        view.onRedClick = { [weak self] in self?.showFailures() }
        queue.onDirty = { [weak self] in DispatchQueue.main.async { self?.refresh() } }
    }

    func run() {
        panel.orderFront(nil)
        view.setHover(false)
        panel.alphaValue = 0
        try? queue.start()
        if let env = ProcessInfo.processInfo.environment["NOTCH_DEBUG_ENQUEUE"], !env.isEmpty {
            queue.enqueue(targets: env.components(separatedBy: ",").filter { !$0.isEmpty })
        }
    }

    private var notchH: CGFloat { max(screen.safeAreaInsets.top, 12) }

    private func setFrame(width: CGFloat) {
        var f = panel.frame
        f.size.width = width
        f.size.height = notchH
        f.origin.x = screen.frame.midX - width / 2
        f.origin.y = screen.frame.maxY - notchH
        panel.setFrame(f, display: true, animate: true)
    }

    private func refresh() {
        if ProcessInfo.processInfo.environment["NOTCH_DEBUG_LOG"] != nil {
            FileHandle.standardError.write("ui: remaining=\(queue.remaining) done=\(queue.completed)/\(queue.total) fails=\(queue.failures.count)\n".data(using: .utf8)!)
        }
        let busy = queue.remaining > 0
        let hasFail = !queue.failures.isEmpty
        let done = queue.total > 0 && queue.remaining == 0
        if busy || hasFail {
            panel.alphaValue = 1
            setFrame(width: expW)
            view.update(remaining: queue.remaining, progress: queue.progress, failures: queue.failures.count)
            toastWork?.cancel()
        } else if done {
            view.update(remaining: 0, progress: 1, failures: queue.failures.count)
            panel.alphaValue = 1
            setFrame(width: expW)
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.queue.failures.isEmpty {
                    self.view.setToast(nil)
                    self.panel.alphaValue = 0
                    self.setFrame(width: self.idleW)
                    self.view.setHover(false)
                }
            }
            toastWork?.cancel()
            toastWork = w
            view.setToast(queue.failures.isEmpty ? "完成" : "完成,\(queue.failures.count) 失败")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
        } else {
            panel.alphaValue = 0
            setFrame(width: idleW)
            view.setHover(false)
        }
    }

    private func showFailures() {
        let fails = queue.failures
        guard !fails.isEmpty else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        for f in fails {
            let l = NSTextField(wrappingLabelWithString: "\(f.name) — \(f.reason)")
            l.font = .systemFont(ofSize: 11)
            l.textColor = .white
            l.maximumNumberOfLines = 3
            stack.addArrangedSubview(l)
        }
        let clear = NSButton(title: "清除", target: self, action: #selector(clearFails))
        clear.bezelStyle = .rounded
        stack.addArrangedSubview(clear)
        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.92).cgColor
        bg.layer?.cornerRadius = 10
        let scroll = NSScrollView()
        scroll.documentView = stack
        scroll.hasVerticalScroller = true
        bg.addSubview(scroll)
        failPanel.contentView = bg
        var f = failPanel.frame
        f.size = NSSize(width: 420, height: min(240, 40 + CGFloat(fails.count) * 34))
        f.origin = NSPoint(x: screen.frame.midX - 210, y: screen.frame.maxY - notchH - f.size.height - 6)
        failPanel.setFrame(f, display: true)
        failPanel.orderFront(nil)
        // layout scroll inside bg after frame set
        scroll.frame = bg.bounds.insetBy(dx: 8, dy: 8)
        stack.frame = NSRect(x: 0, y: 0, width: 400, height: stack.fittingSize.height)
    }

    @objc private func clearFails() {
        queue.clearFailures()
        failPanel.orderOut(nil)
        refresh()
    }
}