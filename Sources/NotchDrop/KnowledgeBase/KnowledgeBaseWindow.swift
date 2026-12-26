import AppKit
import SwiftUI

/// Step 2e: the knowledge-base window + the menu-bar entry ("打开知识库…").
///
/// The app is LSUIElement (.accessory — no Dock icon, no main menu), so the
/// menu-bar entry is an NSStatusItem. The window is a standard titled NSWindow
/// hosting KnowledgeBaseView.
///
/// Automation hooks (used for the 2e screenshot deliverable and the
/// Instruments scroll/search profiling — no manual clicking needed):
///   NOTCH_OPEN_KB=1          open the window at launch
///   NOTCH_KB_QUERY=<text>    type the query after opening (debounced search)
///   NOTCH_KB_SELECT=1        select the first result once it arrives
///   NOTCH_KB_SCROLL=<n>      scroll the result list to the bottom n times
///   NOTCH_KB_SHOT=<path.png> after the above, capture the window to a PNG
///                            and terminate (exit 0)
final class KnowledgeBaseWindowController: NSWindowController {
    static var shared: KnowledgeBaseWindowController?

    let model: KnowledgeBaseModel
    private var shotWork: DispatchWorkItem?

    init(model: KnowledgeBaseModel) {
        self.model = model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "NotchDrop 知识库"
        window.center()
        window.contentView = NSHostingView(rootView: KnowledgeBaseView(model: model))
        window.setContentSize(NSSize(width: 980, height: 620))
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        // NOTCH_KB_POS: pin the window to a deterministic on-screen position
        // and publish its window id — the screenshot harness then captures
        // exactly this window with `screencapture -l <id>` (rect captures
        // (-R) fail in headless-ish sessions; -l works).
        if ProcessInfo.processInfo.environment["NOTCH_KB_POS"] != nil {
            window?.setFrameOrigin(NSPoint(x: 100, y: 100))
            if let id = window?.windowNumber {
                try? "\(id)".write(toFile: "/tmp/kb_window_id.txt",
                                   atomically: true, encoding: .utf8)
            }
        }
        window?.makeKeyAndOrderFront(nil)
        runAutomationHooks()
    }

    // MARK: automation hooks (screenshots + Instruments)

    private func runAutomationHooks() {
        let env = ProcessInfo.processInfo.environment
        guard env["NOTCH_OPEN_KB"] != nil || env["NOTCH_KB_SHOT"] != nil else { return }

        // Always enter browse mode first (empty query loads the doc list);
        // a NOTCH_KB_QUERY below then drives the search path on top.
        model.queryChanged(model.query)

        if let q = env["NOTCH_KB_QUERY"], !q.isEmpty {
            // Drive the search through the same path as typing (debounce +
            // generation cancellation), wait until results land, then
            // optionally select the first result and/or scroll, then shoot.
            model.queryChanged(q)
            waitForResults(timeoutS: 20) { [weak self] ok in
                guard let self else { return }
                if env["NOTCH_KB_SELECT"] != nil, ok, let first = self.model.results.first {
                    self.model.selectDoc(first.docId)
                }
                let scrolls = Int(env["NOTCH_KB_SCROLL"] ?? "") ?? 0
                if scrolls > 0 { self.scrollResults(scrolls) }
                if let shot = env["NOTCH_KB_SHOT"] {
                    self.shoot(afterS: 1.2, to: shot)
                }
            }
        } else if let shot = env["NOTCH_KB_SHOT"] {
            shoot(afterS: 1.0, to: shot)
        }
    }

    /// Polls the model for the first non-empty result set (the search runs
    /// on a background queue; the hook needs to know when it landed).
    private func waitForResults(timeoutS: TimeInterval, _ done: @escaping (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(timeoutS)
        func tick() {
            if !self.model.results.isEmpty || Date() > deadline {
                done(!self.model.results.isEmpty)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { tick() }
        }
        tick()
    }

    private func scrollResults(_ times: Int) {
        // The list is a SwiftUI List inside the hosting view; drive scrolling
        // through the enclosing scroll view when present (best effort — the
        // profiling goal is measuring search+list cost under repeated input,
        // and the queries themselves re-render the list each time).
        guard let scroll = findScrollView(in: window?.contentView) else { return }
        // SwiftUI bridges ScrollView to HostingScrollView, which does NOT
        // respond to scrollToEndOfDocument: (unguarded call crashed the app
        // with NSInvalidArgumentException). Gate on responds(to:) and fall
        // back to moving the content view's bounds.
        let canScroll = scroll.responds(to: #selector(NSScrollView.scrollToEndOfDocument(_:)))
        for _ in 0..<times {
            if canScroll {
                scroll.scrollToEndOfDocument(nil)
            } else {
                let cv = scroll.contentView
                cv.setBoundsOrigin(NSPoint(x: 0, y: max(0, cv.bounds.maxY - cv.bounds.height)))
            }
        }
    }

    private func findScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    /// Render the knowledge-base view OFFSCREEN via SwiftUI's ImageRenderer
    /// (the screenshot deliverable's capture path). Two earlier attempts
    /// failed and are worth recording: `cacheDisplay` on the NSHostingView
    /// captured black panes (SwiftUI's layer-backed content does not commit
    /// into the backing store), and `CGWindowListCreateImage` is deprecated
    /// in macOS 14 (test_all treats warnings as errors). ImageRenderer needs
    /// no window, no screen-recording permission, and renders exactly what
    /// the view shows for the current model state.
    private func shoot(afterS delay: TimeInterval, to path: String) {
        shotWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Temporary shot diagnostics: distinguish "model data missing at
            // render time" from "ScrollView/LazyVStack not rendered
            // offscreen" (the two candidate causes of empty panes).
            NSLog("KB shot diag: docs=\(self.model.counts.docs) browse=\(self.model.browseDocs.count) "
                + "results=\(self.model.results.count) sel=\(self.model.selectedDocId ?? "nil") "
                + "blocks=\(self.model.detailBlocks.count)")
            let renderer = ImageRenderer(
                content: KnowledgeBaseView(model: self.model, renderSafe: true)
                    .frame(width: 980, height: 620))
            renderer.scale = 2
            guard let cg = renderer.cgImage else {
                NSLog("KB shot: capture failed")
                exit(1)
            }
            let rep = NSBitmapImageRep(cgImage: cg)
            guard let data = rep.representation(using: .png, properties: [:]) else {
                NSLog("KB shot: capture failed")
                exit(1)
            }
            do {
                try data.write(to: URL(fileURLWithPath: path))
                NSLog("KB shot: wrote \(path)")
                exit(0)
            } catch {
                NSLog("KB shot: write failed: \(error)")
                exit(1)
            }
        }
        shotWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }
}

/// Menu-bar (status item) entry: "打开知识库…" + "退出". Built once at launch.
/// The app is LSUIElement (.accessory), so this NSStatusItem IS the menu-bar
/// entry (there is no main menu to hang items on).
enum KnowledgeBaseMenu {
    private static var statusItem: NSStatusItem?
    static let actionBox = ActionBox()

    static func install(openKB: @escaping () -> Void) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "books.vertical",
                                     accessibilityDescription: "NotchDrop")
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "打开知识库…",
                                  action: #selector(ActionBox.openKbAction), keyEquivalent: "")
        openItem.target = actionBox
        menu.addItem(openItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 NotchDrop",
                                  action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
        actionBox.install(openKB)
    }

    /// Menu target holder (NSMenuItem.target is weak — the box is static).
    final class ActionBox: NSObject {
        private var action: (() -> Void)?
        func install(_ a: @escaping () -> Void) { action = a }
        @objc func openKbAction() { action?() }
    }
}