import AppKit

/// Provider settings: per-capability mode/base/model, key in keychain,
/// connectivity test, global summarize switch. Keys never touch disk or logs.
final class SettingsWindowController {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    /// S4 A5: one row per provider — display name, keychain account (the same
    /// account names the engine's `_cap(name)` reads), snapshot of settings,
    /// and the input fields.
    private struct CapabilityRow {
        let display: String
        let account: String
        let base: NSTextField
        let model: NSTextField
        let key: NSSecureTextField
    }
    private var rows: [CapabilityRow] = []
    private var transcribeMode: NSPopUpButton?
    private var dailyCallField: NSTextField!
    private var dailyTokenField: NSTextField!
    private var trashDaysField: NSTextField!
    /// S4 A9: knowledge-base location (empty = default ~/NotchDropLibrary).
    private var libraryDirField: NSTextField!
    private var summarizeCheck: NSButton!
    private var testLabel: NSTextField!
    /// Step 2f: calibration entry — "未标定" hint + "立即标定" (cost estimate
    /// + confirmation before spending).
    private var calLabel: NSTextField!
    /// S4 A7: confirmation gate for embedding-model changes — injected in
    /// tests; production shows an NSAlert. Returning false aborts the save.
    var reembedGate: ((String) -> Bool)?
    /// S4 A7: estimate source — injected in tests; production reads the
    /// live index and embedding cache through AppServices.
    var reembedEstimate: ((String) -> (chunks: Int, calls: Int))?
    /// S4 B6 回归修复：一次成功保存把密钥写入（或清除）之后调用——
    /// main.swift 接到「把当前完整密钥集合重发给运行中的引擎」。
    /// 引擎只在启动时收一次密钥的旧行为下，保存新密钥或清除密钥要
    /// 重启应用才生效；S4 要求保存立即生效。
    var onKeysSaved: (() -> Void)?

    init() {
        window.title = "NotchDrop 设置"
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        // S4 review 第 1 轮 必改 4: fields start EMPTY and are filled by
        // refreshFromDisk() — the values no longer live only in init, so
        // show() can reload them from disk (see refreshFromDisk).
        for (display, account) in [("视觉", "vision"), ("转写", "transcribe"),
                                   ("总结", "summary"), ("对话", "chat"),
                                   ("嵌入", "embedding")] {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 6
            let title = NSTextField(labelWithString: display)
            title.font = .boldSystemFont(ofSize: 12)
            let base = NSTextField(string: "")
            let modelField = NSTextField(string: "")
            let key = NSSecureTextField(string: "")
            for f in [base, modelField] { f.placeholderString = "base url / model" }
            key.placeholderString = "api key(钥匙串)"
            row.addArrangedSubview(title)
            // S4 A5: transcribe can run local or cloud — mode selector.
            if account == "transcribe" {
                let mode = NSPopUpButton()
                mode.addItems(withTitles: ["local", "cloud"])
                transcribeMode = mode
                row.addArrangedSubview(mode)
            }
            row.addArrangedSubview(base)
            row.addArrangedSubview(modelField)
            row.addArrangedSubview(key)
            stack.addArrangedSubview(row)
            rows.append(CapabilityRow(display: display, account: account,
                                      base: base, model: modelField, key: key))
        }

        // S4 A5: daily budget (0 = unlimited) and trash retention days.
        let budgetRow = NSStackView()
        budgetRow.orientation = .horizontal
        budgetRow.spacing = 6
        let budgetTitle = NSTextField(labelWithString: "每日预算")
        budgetTitle.font = .boldSystemFont(ofSize: 12)
        dailyCallField = NSTextField(string: "")
        dailyCallField.placeholderString = "调用次数(0=不限)"
        dailyTokenField = NSTextField(string: "")
        dailyTokenField.placeholderString = "token 数(0=不限)"
        budgetRow.addArrangedSubview(budgetTitle)
        budgetRow.addArrangedSubview(dailyCallField)
        budgetRow.addArrangedSubview(dailyTokenField)
        stack.addArrangedSubview(budgetRow)

        let trashRow = NSStackView()
        trashRow.orientation = .horizontal
        trashRow.spacing = 6
        let trashTitle = NSTextField(labelWithString: "回收站保留")
        trashTitle.font = .boldSystemFont(ofSize: 12)
        trashDaysField = NSTextField(string: "")
        trashDaysField.placeholderString = "天数"
        trashRow.addArrangedSubview(trashTitle)
        trashRow.addArrangedSubview(trashDaysField)
        stack.addArrangedSubview(trashRow)

        // S4 A9: 知识库位置 — 留空 = 默认 ~/NotchDropLibrary。改路径在运行中的
        // 应用里不立即换根（重启生效）；库被移走时的原地出路在失败页。
        let libRow = NSStackView()
        libRow.orientation = .horizontal
        libRow.spacing = 6
        let libTitle = NSTextField(labelWithString: "知识库位置")
        libTitle.font = .boldSystemFont(ofSize: 12)
        libraryDirField = NSTextField(string: "")
        libraryDirField.placeholderString = "~/NotchDropLibrary(留空=默认)"
        let libPick = NSButton(title: "选择…", target: self, action: #selector(pickLibraryDir))
        libRow.addArrangedSubview(libTitle)
        libRow.addArrangedSubview(libraryDirField)
        libRow.addArrangedSubview(libPick)
        stack.addArrangedSubview(libRow)
        let libHint = NSTextField(labelWithString: Strings.libraryDirHint)
        libHint.font = .systemFont(ofSize: 10)
        libHint.textColor = .secondaryLabelColor
        libHint.maximumNumberOfLines = 2
        stack.addArrangedSubview(libHint)

        summarizeCheck = NSButton(checkboxWithTitle: "输出追加总结", target: nil, action: nil)
        stack.addArrangedSubview(summarizeCheck)

        let test = NSButton(title: "连通性测试", target: self, action: #selector(testAll))
        testLabel = NSTextField(labelWithString: "")
        testLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(test)
        stack.addArrangedSubview(testLabel)

        let save = NSButton(title: "保存", target: self, action: #selector(saveAll))
        stack.addArrangedSubview(save)

        // Step 2f: calibration entry (检索标定).
        let calRow = NSStackView()
        calRow.orientation = .horizontal
        calRow.spacing = 6
        calLabel = NSTextField(labelWithString: "")
        calLabel.textColor = .secondaryLabelColor
        let cal = NSButton(title: "立即标定", target: self, action: #selector(calibrateNow))
        calRow.addArrangedSubview(calLabel)
        calRow.addArrangedSubview(cal)
        stack.addArrangedSubview(calRow)

        refreshFromDisk()
        window.contentView = stack
        stack.frame = window.contentView!.bounds
    }

    /// S4 review 第 1 轮 必改 4: re-read EVERY field from disk. The controller
    /// is created ONCE at startup and reused (S4 A4); when the fields were
    /// only filled in init, an in-place library recovery (or any external
    /// settings change — the CLI `settings` path, another NotchDrop run) was
    /// silently overwritten by the stale startup values on the next save:
    /// `library_dir` went back to the old path and the next launch failed
    /// again. init and show() both go through this one method.
    /// S4 review 第 1 轮 应改 6：本窗口打开时钥匙串给出的值（nil → ""）。
    /// saveAll 只在字段值与它不同时才写或删密钥——钥匙串读不出
    /// （拒绝授权、上锁）时字段显示为空，一次无关的保存不得把这个
    /// 「空」当成「清除」把存着的密钥删掉。
    private var openedKeys: [String: String] = [:]

    func refreshFromDisk() {
        let s = SettingsStore.load()
        for row in rows {
            let cfg = ModelGateway.settings(for: row.account, in: s)
            row.base.stringValue = cfg.base_url
            row.model.stringValue = cfg.model
            if row.account == "transcribe" {
                transcribeMode?.selectItem(withTitle: cfg.mode)
            }
            let stored = Keychain.get("\(row.account)-key") ?? ""
            openedKeys[row.account] = stored
            row.key.stringValue = stored
        }
        dailyCallField.stringValue = s.daily_call_limit > 0 ? String(s.daily_call_limit) : ""
        dailyTokenField.stringValue = s.daily_token_limit > 0 ? String(s.daily_token_limit) : ""
        trashDaysField.stringValue = String(s.trash_retention_days)
        libraryDirField.stringValue = s.library_dir
        summarizeCheck.state = s.summarize ? .on : .off
        refreshCalLabel()
        // S4 review 第 2 轮 应改 3：排重建任务失败的原因显示在这里。失败
        // 发生在保存之后的异步 apply 里——知识库窗口的横幅实时显示，设置
        // 页在每次打开时显示；再次保存即重试，成功后提示清除。
        if let notice = AppServices.shared?.reembedNotice {
            testLabel.stringValue = notice
        }
    }

    /// "未标定" / "已标定(时间)" for the CURRENT embedding model.
    private func refreshCalLabel() {
        let model = ModelGateway(settings: SettingsStore.load()).provider("embedding").model
        let rec = CalibrationStore.shared.record(for: model)
        if let rec, rec.calibrated {
            calLabel.stringValue = "检索标定:已标定(\(rec.calibrated_at ?? "?"),库规模 \(rec.library_chunks ?? 0) chunk)"
        } else {
            calLabel.stringValue = "检索标定:未标定 — 阈值使用保守默认值"
        }
    }

    @objc private func calibrateNow() {
        guard let ctx = makeCalibrationContext() else {
            calLabel.stringValue = "检索标定:无法打开索引"
            return
        }
        let embModel = ctx.gateway.provider("embedding").model
        guard ctx.gateway.isConfigured("embedding"), !embModel.isEmpty else {
            calLabel.stringValue = "检索标定:embedding 未配置"
            return
        }
        var chunkCount = 0
        _ = try? ctx.index.db.stmt("SELECT COUNT(*) FROM chunks").each { chunkCount = $0.int(0) }
        guard chunkCount > 0 else {
            calLabel.stringValue = "检索标定:库内没有分块 — 先入库文档"
            return
        }
        let inCount = min(30, chunkCount)
        let outCount = CalibrationSamples.outOfLibrary.count
        let est = Calibrator.estimatedCalls(inCount: inCount, outCount: outCount,
                                            chatConfigured: ctx.gateway.isConfigured("chat"))
        // Cost estimate + confirmation BEFORE spending (spec §2d.6).
        let alert = NSAlert()
        alert.messageText = "立即标定 \(embModel)?"
        alert.informativeText = """
        库内样本 \(inCount) 条,库外样本 \(outCount) 条。
        预估调用:chat \(est.chat) 次 + embed \(est.embed) 次(计入用量;费用取决于服务商定价)。
        """
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        calLabel.stringValue = "检索标定:进行中…"
        DispatchQueue.global(qos: .userInitiated).async {
            var chunks: [(docId: String, chunkId: Int, text: String)] = []
            _ = try? ctx.index.db.stmt("SELECT doc_id, id, text FROM chunks ORDER BY RANDOM() LIMIT 30")
                .each { chunks.append(($0.string(0) ?? "", $0.int(1), $0.string(2) ?? "")) }
            do {
                _ = try Calibrator.run(gateway: ctx.gateway, index: ctx.index,
                                       vectors: ctx.vectors, store: .shared,
                                       inSource: .chunks(chunks),
                                       outSamples: CalibrationSamples.outOfLibrary)
                DispatchQueue.main.async { self.refreshCalLabel() }
            } catch {
                DispatchQueue.main.async {
                    self.calLabel.stringValue = "检索标定:失败 — \(error.localizedDescription)"
                }
            }
        }
    }

    func show() {
        // S4 review 第 1 轮 必改 4: the window is created once at startup —
        // reload from disk on EVERY show so external changes are visible
        // and a save cannot write the stale startup values back.
        refreshFromDisk()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// S4 A5: expose inputs by semantic name so tests can pin the page's
    /// structure and save behaviour without clicking.
    func field(named name: String) -> NSTextField? {
        switch name {
        case "daily-call-limit": return dailyCallField
        case "daily-token-limit": return dailyTokenField
        case "trash-days": return trashDaysField
        case "library-dir": return libraryDirField
        default: break
        }
        for row in rows {
            if name == "\(row.account)-base" { return row.base }
            if name == "\(row.account)-model" { return row.model }
            if name == "\(row.account)-key" { return row.key }
        }
        return nil
    }

    /// S4 A5: the transcribe local/cloud selector.
    func modePopup() -> NSPopUpButton? { transcribeMode }

    /// S4 A9: 「选择…」— pick the library directory. UI-only (NSOpenPanel);
    /// the persisted value goes through saveAll like any field.
    @objc func pickLibraryDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.begin { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            self?.libraryDirField?.stringValue = url.path
        }
    }

    @objc func saveAll() {
        var s = SettingsStore.load()
        // S4 A7: the embedding model as it stands BEFORE the fields are read
        // in — the confirmation gate below compares the new value against it.
        let oldEmbModel = s.embedding.model
        var keychainFailed = false
        /// S4 review 第 1 轮 应改 5：钥匙串写入不在这个循环里——旧接线在
        /// 确认框之前就写了钥匙串，用户点「取消」时新密钥已经进了钥匙串。
        /// 现在只收集，确认且设置保存成功后才写（见下方 pendingKeys 的落点）。
        var pendingKeys: [(account: String, value: String)] = []
        for row in rows {
            var cfg: CapabilitySettings
            switch row.account {
            case "vision": cfg = s.vision
            case "transcribe": cfg = s.transcribe
            case "summary": cfg = s.summary
            case "chat": cfg = s.chat
            default: cfg = s.embedding
            }
            cfg.base_url = row.base.stringValue
            cfg.model = row.model.stringValue
            if row.account == "transcribe" {
                cfg.mode = transcribeMode?.titleOfSelectedItem ?? cfg.mode
            }
            // S4 review 第 1 轮 应改 6：只有字段值与打开时读到的不同才排队
            // 写或删（A3 的空值清除、失败并入反馈的行为不变）。
            if row.key.stringValue != (openedKeys[row.account] ?? "") {
                pendingKeys.append((row.account, row.key.stringValue))
            }
            switch row.account {
            case "vision": s.vision = cfg
            case "transcribe": s.transcribe = cfg
            case "summary": s.summary = cfg
            case "chat": s.chat = cfg
            default: s.embedding = cfg
            }
        }
        // S4 A5: daily budget and trash retention days — unparseable input
        // keeps the previous value (validation display is A8), negatives clamp to 0.
        if let v = Int(dailyCallField.stringValue) { s.daily_call_limit = max(0, v) }
        if let v = Int(dailyTokenField.stringValue) { s.daily_token_limit = max(0, v) }
        if let v = Int(trashDaysField.stringValue) { s.trash_retention_days = max(0, v) }
        // S4 A9: 知识库位置——去空白后落盘；空串 = 默认 ~/NotchDropLibrary。
        // S4 缺口：手填位置旧写法绕过 pointLibrary 的准入检查，普通文件夹
        // （含自己的 trash/）和知识库内部目录照样落盘、重启后生效。现在
        // 位置有改动且非空时，保存前走与「选择知识库位置」同一套检查
        // （LibraryRecovery.validateLibraryChoice，共用函数）；被拒绝时
        // 整次保存中止——设置与钥匙串都不写，页面显示原因。留空（默认）、
        // 未改动、不存在的路径照常保存；未改动时不因现有库缺子目录拒绝。
        //
        // S4 合并前第 3 项：手填 "~/xxx" 旧写法按字面落盘，重启后
        // URL(fileURLWithPath:) 把它当相对路径 → 打不开库；相对路径按
        // 当前目录解释，重启后同样不可靠。现在：~ 展开为主目录；相对
        // 路径拒绝并提示；落盘一律绝对路径。展开后的路径参与「是否改动」
        // 比较——盘上已是同一绝对路径时不算改动。
        let rawLibDir = libraryDirField?.stringValue
            .trimmingCharacters(in: .whitespaces) ?? s.library_dir
        var newLibDir = rawLibDir
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if newLibDir == "~" {
            newLibDir = home
        } else if newLibDir.hasPrefix("~/") {
            newLibDir = home + newLibDir.dropFirst(1)
        }
        if !newLibDir.isEmpty && !newLibDir.hasPrefix("/") {
            testLabel.stringValue = Strings.libraryRelativePath(newLibDir)
            return
        }
        if newLibDir != s.library_dir && !newLibDir.isEmpty {
            if let reason = LibraryRecovery.validateLibraryChoice(of: URL(fileURLWithPath: newLibDir)) {
                testLabel.stringValue = reason
                return
            }
        }
        s.library_dir = newLibDir
        s.summarize = summarizeCheck.state == .on
        // S4 A7: switching the embedding model rebuilds the index and costs
        // paid embedding calls — confirm first (estimate minus cache hits);
        // cancel aborts the whole save, nothing is written. With no live
        // AppServices (tests, or an unopenable index) there is nothing to
        // rebuild, so the gate is skipped instead of alerting about 0 chunks.
        if s.embedding.model != oldEmbModel {
            var est = (chunks: 0, calls: 0)
            if let f = reembedEstimate { est = f(s.embedding.model) }
            else if let app = AppServices.shared { est = app.estimateReembed(newModel: s.embedding.model) }
            let msg = Strings.reembedWarning(est.chunks, est.calls)
            let ok: Bool
            if let gate = reembedGate { ok = gate(msg) }
            else if AppServices.shared != nil {
                let alert = NSAlert()
                alert.messageText = Strings.reembedConfirmTitle
                alert.informativeText = msg
                alert.addButton(withTitle: "重建并保存")
                alert.addButton(withTitle: "取消")
                ok = alert.runModal() == .alertFirstButtonReturn
            } else { ok = true }
            if !ok {
                testLabel.stringValue = "已取消：嵌入模型未更换"
                return
            }
        }
        // S4 A2: a failed save must be shown and must NOT be applied — the
        // old `try?` swallowed the error, showed 已保存 anyway, and pushed
        // the in-memory settings (defaults, when the file was corrupt) into
        // every service. SettingsSave.attempt applies only on success.
        // S1: a settings change (budget, thresholds, endpoints) takes
        // effect live — applySettings pushes it into every service and
        // re-triggers the scheduler; no restart needed.
        // S1 review#2 应改 5: applySettings runs resurrectFailedJobs() (a DB
        // write) and, on a model change, reloadMatrix() (reads EVERY vector) —
        // neither may run on the main thread while an indexing pass holds
        // db.critical. Hop to the serial background queue; consecutive saves
        // apply in order and the last one wins.
        var feedback = SettingsSave.attempt(s) { AppServices.shared?.applySettingsOnBackground($0) }
        // S4 review 第 1 轮 应改 5：钥匙串在确认（上面已 return）并且设置
        // 保存成功之后才写。S4 A3：空值清除、失败并入按钮反馈。
        if !feedback.hasPrefix("保存失败") {
            for k in pendingKeys {
                if !Keychain.setOrClear(k.value, account: "\(k.account)-key") {
                    keychainFailed = true
                }
            }
            if keychainFailed { feedback += "；密钥写入失败" }
            // S4 B6 回归修复：运行中的引擎只从这里得知密钥变化——把当前
            // 完整的密钥集合重发过去（清除后的空集合也发，让旧值失效），
            // 保存/清除立即生效，不必重启应用。
            onKeysSaved?()
        }
        testLabel.stringValue = feedback
    }

    /// S4 A6: build the test request from the current field values — invalid
    /// addresses return nil instead of force-unwrapping; the key comes from
    /// the field (unsaved edits included); an empty field sends no key.
    static func testRequest(base: String, key: String) -> URLRequest? {
        let b = base.trimmingCharacters(in: .whitespaces)
        guard !b.isEmpty else { return nil }
        let candidate = b.hasSuffix("/models") ? b : b + "/models"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        return req
    }

    func testResultLabel() -> String { testLabel.stringValue }

    @objc func testAll() {
        var lines: [String] = []
        var pending = 0
        for row in rows {
            let b = row.base.stringValue
            guard !b.trimmingCharacters(in: .whitespaces).isEmpty else {
                lines.append("\(row.display): 无 base url"); continue
            }
            // S4 A6: the old code force-unwrapped URL(string:)! (crash on any
            // garbage address) and read the key from the keychain instead of
            // the field, so an unsaved key could never be tested.
            guard let req = SettingsWindowController.testRequest(base: b, key: row.key.stringValue) else {
                lines.append("\(row.display): 无效地址"); continue
            }
            pending += 1
            URLSession.shared.dataTask(with: req) { data, resp, err in
                let ok = resp != nil && (resp as? HTTPURLResponse)?.statusCode == 200
                DispatchQueue.main.async {
                    lines.append("\(row.display): \(ok ? "OK" : "失败 \(err?.localizedDescription ?? "")")")
                    pending -= 1
                    // S4 A6: rejected rows never start a request, so the old
                    // lines.count == rows.count could never complete and the
                    // feedback stalled on 测试中… — only in-flight rows count.
                    if pending == 0 { self.testLabel.stringValue = lines.joined(separator: " | ") }
                }
            }.resume()
        }
        testLabel.stringValue = pending == 0 ? lines.joined(separator: " | ") : "测试中…"
    }
}