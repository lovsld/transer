import AppKit
import Foundation

// NotchDrop: `ping` = protocol round-trip, `selftest` = headless queue run,
// no args = notch UI.
let args = CommandLine.arguments

if args.contains("ping") {
    let client = EngineClient()
    let pong = DispatchSemaphore(value: 0)
    var ok = false
    var died = false
    client.onLine = { line in
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["kind"] as? String == "pong" else { return }
        ok = true
        pong.signal()
    }
    client.onExit = { _ in died = true; pong.signal() }
    do {
        try client.start()
        try client.send(["id": 1, "kind": "ping"])
    } catch {
        print("start failed: \(error.localizedDescription)")
        exit(1)
    }
    let deadline = Date().addingTimeInterval(10)
    while pong.wait(timeout: .now() + 0.1) == .timedOut, Date() < deadline, !died {}
    print(ok ? "PONG OK" : (died ? "PING FAILED: engine died" : "PING TIMEOUT"))
    client.stop()
    exit(ok ? 0 : 2)
}

if args.contains("selftest") {
    // Headless queue run: 3 fake tasks, print every state change until drained.
    let q = Queue()
    q.onDirty = {
        for t in q.tasks {
            print("task \(t.id) \((t.target as NSString).lastPathComponent): \(t.state)")
        }
        print("-- remaining=\(q.remaining) done=\(q.completed)/\(q.total) failures=\(q.failures.count)")
    }
    try! q.start()
    let raw = args.dropFirst(args.firstIndex(of: "selftest")! + 1)
    var targets: [String] = []
    var opts: [String: Any] = [:]
    for a in raw {
        if let eq = a.lastIndex(of: "=") {
            targets.append(String(a[a.startIndex..<eq]))
            opts["language"] = String(a[a.index(after: eq)...])
        } else {
            targets.append(a)
        }
    }
    q.enqueue(targets: targets.isEmpty ? ["/tmp/a.txt", "/tmp/b.txt", "/tmp/c.txt"] : targets,
              options: opts)
    let deadline = Date().addingTimeInterval(600)
    while Date() < deadline, q.remaining > 0 || q.tasks.isEmpty {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    print("SELFTEST DONE remaining=\(q.remaining) done=\(q.completed)/\(q.total)")
    exit(q.remaining == 0 ? 0 : 4)
}

if args.contains("expand") {
    let paths = args.dropFirst(args.firstIndex(of: "expand")! + 1)
    for p in DropExpander.expand(Array(paths)) { print(p) }
    exit(0)
}

if args.contains("login") {
    let appPath = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/NotchDrop").path
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key><string>io.lovsld.notchdrop</string>
      <key>ProgramArguments</key><array><string>\(appPath)</string></array>
      <key>RunAtLoad</key><true/>
    </dict>
    </plist>
    """
    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("io.lovsld.notchdrop.plist")
    try! plist.write(to: url, atomically: true, encoding: .utf8)
    let r = Process()
    r.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    r.arguments = ["bootstrap", "gui/\(getuid())", url.path]
    try? r.run()
    r.waitUntilExit()
    print("login item installed: \(url.path)")
    exit(0)
}

if args.contains("settings") {
    let s = SettingsStore.load()
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(data: try! enc.encode(s), encoding: .utf8)!)
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = NotchController()
controller.run()
if ProcessInfo.processInfo.environment["NOTCH_OPEN_SETTINGS"] != nil {
    SettingsWindowController().show()
}
app.run()