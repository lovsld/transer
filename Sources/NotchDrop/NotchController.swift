import AppKit

/// Owns geometry, panel states and the queue↔UI wiring.
final class NotchController {
    private let queue = Queue()
    private let panel: NotchPanel
    private let view: NotchView
    private let failPanel = FailurePanel()
    private var toastWork: DispatchWorkItem?
    private let screen: NSScreen

    // Idle width covers the whole notch (~200pt on 14") so drags near its edges land.
    private let idleW: CGFloat = 220
    private let expW: CGFloat = 320
    /// Active height: extends below the notch so the count/ring are not hidden by
    /// the physical cutout.
    private var actH: CGFloat { notchH + 56 }

    init() {
        screen = NSScreen.main ?? NSScreen.screens.first!
        let notchH = max(screen.safeAreaInsets.top, 12)
        let h = notchH
        panel = NotchPanel(contentRect: NSRect(x: 0, y: screen.frame.maxY - h, width: idleW, height: h))
        view = NotchView(frame: panel.contentLayoutRect)
        view.notchHeight = notchH
        panel.contentView = view
        view.onDrop = { [weak self] paths in
            self?.queue.enqueue(targets: DropExpander.expand(paths))
        }
        view.onRedClick = { [weak self] in self?.showFailures() }
        view.onDragActive = { [weak self] active in self?.setDragActive(active) }
        queue.onDirty = { [weak self] in DispatchQueue.main.async { self?.refresh() } }
    }

    func run() {
        setFrame(width: idleW, height: notchH) // park the receive zone under the notch
        panel.orderFront(nil)
        view.setHover(false)
        // Keep the panel at alpha 1 so it keeps receiving drags while idle;
        // NotchView.draw() paints nothing at idle, so it reads as invisible.
        panel.alphaValue = 1
        try? queue.start()
        if let env = ProcessInfo.processInfo.environment["NOTCH_DEBUG_ENQUEUE"], !env.isEmpty {
            queue.enqueue(targets: env.components(separatedBy: ",").filter { !$0.isEmpty })
        }
    }

    private var notchH: CGFloat { max(screen.safeAreaInsets.top, 12) }

    /// Drag entered/left the receive zone. Animate the notch open (green-rimmed,
    /// faded in) so the user sees it is a drop target; collapse back when idle.
    private func setDragActive(_ active: Bool) {
        guard queue.remaining == 0 else { return } // don't fight a running task's UI
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            if active {
                self.setFrame(width: self.expW, height: self.actH)
            } else {
                self.setFrame(width: self.idleW, height: self.notchH)
                self.view.setHover(false)
            }
        }
    }

    private func setFrame(width: CGFloat, height: CGFloat) {
        var f = panel.frame
        f.size.width = width
        f.size.height = height
        f.origin.x = screen.frame.midX - width / 2
        f.origin.y = screen.frame.maxY - height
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
            setFrame(width: expW, height: actH)
            view.update(remaining: queue.remaining, progress: queue.progress, failures: queue.failures.count)
            toastWork?.cancel()
        } else if done {
            view.update(remaining: 0, progress: 1, failures: queue.failures.count)
            panel.alphaValue = 1
            setFrame(width: expW, height: actH)
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.queue.failures.isEmpty {
                    self.view.setToast(nil)
                    self.setFrame(width: self.idleW, height: self.notchH)
                    self.view.setHover(false)
                }
            }
            toastWork?.cancel()
            toastWork = w
            view.setToast(queue.failures.isEmpty ? "完成" : "完成,\(queue.failures.count) 失败")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
        } else {
            setFrame(width: idleW, height: notchH)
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