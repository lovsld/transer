import AppKit
import SwiftUI

/// Step 2e: the knowledge-base window + the menu-bar entry ("打开知识库…").
///
/// The app is LSUIElement (.accessory — no Dock icon, no main menu), so the
/// menu-bar entry is an NSStatusItem. The window is a standard titled NSWindow
/// hosting KnowledgeBaseView.
///
/// Automation hooks (screenshots + Instruments; ALL compiled only into DEBUG
/// builds — step 2e fix 4: a release binary must not contain them, especially
/// the view-hierarchy-walking scroll hook):
///   NOTCH_OPEN_KB=1          open the window at launch
///   NOTCH_KB_QUERY=<text>    type the query after opening (debounced search)
///   NOTCH_KB_SELECT=1        select the first result once it arrives
///   NOTCH_KB_SCROLL=<n>      scroll the result list to the bottom n times
///   NOTCH_KB_SECTION=<name>  switch to a section (browse/ask/review/
///                            duplicates/failed/trash/storage) after opening
///   NOTCH_KB_ASK=1           drive the ask view (with NOTCH_KB_QUESTION)
///   NOTCH_KB_QUESTION=<txt>  the question to ask
///   NOTCH_KB_ASK_STUB=1      install a canned chat provider (screenshot of
///                            an answer WITH citations without an API key)
///   NOTCH_KB_POS=1           pin the window at (100,100) and publish its
///                            window id to /tmp/kb_window_id.txt — the
///                            screenshot harness captures it with
///                            `screencapture -l <id>` (real window capture;
///                            the old ImageRenderer path is gone)
///   NOTCH_KB_SHOT=<path>     after the above, ALSO render offscreen to a
///                            PNG and terminate (exit 0) — kept as a
///                            fallback capture path
final class KnowledgeBaseWindowController: NSWindowController {
    static var shared: KnowledgeBaseWindowController?

    /// S4 A9: `private(set) var` — the failure page can swap in a healthy
    /// model after an in-place library recovery (replaceModel), so the
    /// window stops showing the dead failure screen.
    private(set) var model: KnowledgeBaseModel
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

    /// S4 A9: swap in a healthy model after an in-place library recovery —
    /// rebuild the content view so the failure screen is replaced.
    func replaceModel(with newModel: KnowledgeBaseModel) {
        model = newModel
        window?.contentView = NSHostingView(rootView: KnowledgeBaseView(model: newModel))
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        #if DEBUG
        // NOTCH_KB_POS: pin the window to a deterministic on-screen position
        // and publish its window id — the screenshot harness then captures
        // exactly this window with `screencapture -l <id>` (rect captures
        // (-R) fail in headless-ish sessions; -l works).
        if ProcessInfo.processInfo.environment["NOTCH_KB_POS"] != nil {
            window?.setFrameOrigin(NSPoint(x: 100, y: 100))
            // screencapture -l wants the CGWindowID, NOT NSWindow.windowNumber
            // (the old value made every capture fail with "could not create
            // image from window"). Match our own pid in the on-screen window
            // list and publish that number — AFTER order-front, so the window
            // is in the list.
            let pid = ProcessInfo.processInfo.processIdentifier
            // The window server may not list a just-ordered-front window yet —
            // poll for up to ~3s before giving up.
            var mineId: Int?
            let deadline = Date().addingTimeInterval(3)
            while mineId == nil && Date() < deadline {
                let rows = CGWindowListCopyWindowInfo([], kCGNullWindowID)
                    as? [[String: Any]]
                for row in rows ?? [] {
                    guard let owner = (row[kCGWindowOwnerPID as String] as? NSNumber)?.intValue,
                          owner == pid,
                          let id = (row[kCGWindowNumber as String] as? NSNumber)?.intValue
                    else { continue }
                    mineId = id
                    break
                }
                if mineId == nil { Thread.sleep(forTimeInterval: 0.1) }
            }
            if let id = mineId {
                try? "\(id)".write(toFile: "/tmp/kb_window_id.txt",
                                   atomically: true, encoding: .utf8)
            }
        }
        runAutomationHooks()
        #endif
    }

    #if DEBUG
    // MARK: automation hooks (screenshots + Instruments) — DEBUG only

    private func runAutomationHooks() {
        let env = ProcessInfo.processInfo.environment
        guard env["NOTCH_OPEN_KB"] != nil || env["NOTCH_KB_SHOT"] != nil else { return }

        // Always enter browse mode first (empty query loads the doc list);
        // a NOTCH_KB_QUERY below then drives the search path on top.
        model.queryChanged(model.query)

        if let sec = env["NOTCH_KB_SECTION"],
           let s = KnowledgeBaseModel.Section(rawValue: sec) {
            model.loadSection(s)
        }
        if env["NOTCH_KB_ASK_STUB"] != nil {
            model.gateway.setProvider(StubChatProvider())
        }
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
                if env["NOTCH_KB_ASK"] != nil {
                    self.model.ask(env["NOTCH_KB_QUESTION"] ?? q)
                }
                if let shot = env["NOTCH_KB_SHOT"] {
                    self.shoot(afterS: 1.2, to: shot)
                }
            }
        } else if env["NOTCH_KB_ASK"] != nil {
            model.ask(env["NOTCH_KB_QUESTION"] ?? "")
            if let shot = env["NOTCH_KB_SHOT"] {
                shoot(afterS: 1.2, to: shot)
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

    /// Offscreen fallback capture (ImageRenderer). The primary screenshot
    /// path is the real-window `screencapture -l <id>` driven by
    /// scripts/kb_shots.sh; this stays for environments without a window
    /// server.
    private func shoot(afterS delay: TimeInterval, to path: String) {
        shotWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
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
    #endif
}

#if DEBUG
/// Canned chat provider for the ask-with-citations screenshot (no API key
/// needed): returns a valid JSON answer citing S1, so the citation chips
/// render through the real AskService validation path.
final class StubChatProvider: ModelProvider {
    let capability = "chat"
    let baseURL = "stub"
    let model = "stub-chat"
    let isConfigured = true

    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        completion(.success(ChatReply(
            content: #"{"answer":"这是桩答案:知识库中的片段可以回答这个问题。","citations":["S1"],"insufficient":false}"#,
            calls: 1, tokens: 32)))
    }

    func embed(texts: [String],
               completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.success(texts.map { _ in [0.0, 0.0, 0.0] }))
    }

    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}
#endif

/// Menu-bar (status item) entry: "打开知识库…" + "设置…" + "退出". Built once
/// at launch. The app is LSUIElement (.accessory), so this NSStatusItem IS the
/// menu-bar entry (there is no main menu to hang items on).
enum KnowledgeBaseMenu {
    private static var statusItem: NSStatusItem?
    /// S4 A4: expose the built menu so tests can pin its structure.
    static var installedMenu: NSMenu?
    static let actionBox = ActionBox()

    static func install(openKB: @escaping () -> Void, openSettings: @escaping () -> Void) {
        actionBox.install(openKb: openKB, openSettings: openSettings)
        guard statusItem == nil else { return }   // re-install only refreshes the actions
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "books.vertical",
                                     accessibilityDescription: "NotchDrop")
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "打开知识库…",
                                  action: #selector(ActionBox.openKbAction), keyEquivalent: "")
        openItem.target = actionBox
        menu.addItem(openItem)
        // S4 A4: the only settings entry used to be the NOTCH_OPEN_SETTINGS
        // env var; the status menu now offers it, and main.swift holds the
        // window controller so repeated clicks reuse one window.
        let settingsItem = NSMenuItem(title: "设置…",
                                      action: #selector(ActionBox.openSettingsAction),
                                      keyEquivalent: ",")
        settingsItem.target = actionBox
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 NotchDrop",
                                  action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
        installedMenu = menu
    }

    /// S4 A4: an LSUIElement app has no main menu, and without an Edit menu
    /// ⌘V cannot paste into text fields — the settings page's key fields
    /// would be unpasteable. Install a minimal main menu (Edit).
    static func installMainMenu() {
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        editItem.title = "Edit"
        mainMenu.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        // NSApplication.shared (not the NSApp global): the xctest process has
        // no pre-bootstrapped app object, and NSApp would be nil there.
        NSApplication.shared.mainMenu = mainMenu
    }

    /// Menu target holder (NSMenuItem.target is weak — the box is static).
    final class ActionBox: NSObject {
        private var openKb: (() -> Void)?
        private var openSettings: (() -> Void)?
        func install(openKb: @escaping () -> Void, openSettings: @escaping () -> Void) {
            self.openKb = openKb
            self.openSettings = openSettings
        }
        @objc func openKbAction() { openKb?() }
        @objc func openSettingsAction() { openSettings?() }
    }
}