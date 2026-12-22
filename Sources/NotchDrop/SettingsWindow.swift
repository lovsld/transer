import AppKit

/// Provider settings: per-capability mode/base/model, key in keychain,
/// connectivity test, global summarize switch. Keys never touch disk or logs.
final class SettingsWindowController {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private var caps: [(String, CapabilitySettings, NSTextField, NSTextField, NSSecureTextField)] = []
    private var summarizeCheck: NSButton!
    private var testLabel: NSTextField!

    init() {
        window.title = "NotchDrop 设置"
        let s = SettingsStore.load()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        for (name, cfg) in [("视觉", s.vision), ("转写", s.transcribe), ("总结", s.summary)] {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 6
            let title = NSTextField(labelWithString: name)
            title.font = .boldSystemFont(ofSize: 12)
            let base = NSTextField(string: cfg.base_url)
            let modelField = NSTextField(string: cfg.model)
            let key = NSSecureTextField(string: Keychain.get("\(name == "视觉" ? "vision" : name == "转写" ? "transcribe" : "summary")-key") ?? "")
            for f in [base, modelField] { f.placeholderString = "base url / model" }
            key.placeholderString = "api key(钥匙串)"
            row.addArrangedSubview(title)
            row.addArrangedSubview(base)
            row.addArrangedSubview(modelField)
            row.addArrangedSubview(key)
            stack.addArrangedSubview(row)
            caps.append((name, cfg, base, modelField, key))
        }

        summarizeCheck = NSButton(checkboxWithTitle: "输出追加总结", target: nil, action: nil)
        summarizeCheck.state = s.summarize ? .on : .off
        stack.addArrangedSubview(summarizeCheck)

        let test = NSButton(title: "连通性测试", target: self, action: #selector(testAll))
        testLabel = NSTextField(labelWithString: "")
        testLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(test)
        stack.addArrangedSubview(testLabel)

        let save = NSButton(title: "保存", target: self, action: #selector(saveAll))
        stack.addArrangedSubview(save)

        window.contentView = stack
        stack.frame = window.contentView!.bounds
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func saveAll() {
        var s = SettingsStore.load()
        let keys = ["vision", "transcribe", "summary"]
        for (i, cap) in caps.enumerated() {
            var cfg: CapabilitySettings
            switch i {
            case 0: cfg = s.vision
            case 1: cfg = s.transcribe
            default: cfg = s.summary
            }
            cfg.base_url = cap.2.stringValue
            cfg.model = cap.3.stringValue
            if !cap.4.stringValue.isEmpty {
                Keychain.set(cap.4.stringValue, account: "\(keys[i])-key")
            }
            switch i {
            case 0: s.vision = cfg
            case 1: s.transcribe = cfg
            default: s.summary = cfg
            }
        }
        s.summarize = summarizeCheck.state == .on
        try? SettingsStore.save(s)
        testLabel.stringValue = "已保存(key 进钥匙串)"
    }

    @objc private func testAll() {
        var lines: [String] = []
        for (name, _, base, _, _) in caps {
            let b = base.stringValue
            guard !b.isEmpty else { lines.append("\(name): 无 base url"); continue }
            var req = URLRequest(url: URL(string: b.hasSuffix("/models") ? b : b + "/models")!)
            req.timeoutInterval = 10
            if let k = Keychain.get("\(name == "视觉" ? "vision" : name == "转写" ? "transcribe" : "summary")-key") {
                req.setValue("Bearer " + k, forHTTPHeaderField: "Authorization")
            }
            URLSession.shared.dataTask(with: req) { data, resp, err in
                let ok = resp != nil && (resp as? HTTPURLResponse)?.statusCode == 200
                DispatchQueue.main.async {
                    lines.append("\(name): \(ok ? "OK" : "失败 \(err?.localizedDescription ?? "")")")
                    if lines.count == self.caps.count { self.testLabel.stringValue = lines.joined(separator: " | ") }
                }
            }.resume()
        }
        testLabel.stringValue = "测试中…"
    }
}