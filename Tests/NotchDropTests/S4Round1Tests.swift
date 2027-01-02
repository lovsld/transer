import XCTest
import AppKit
@testable import NotchDrop

/// S4-A 第 1 轮 review 的修复测试。按意见顺序，每项一组，各自独立提交。
/// 全部走注入口（SettingsStore.injectedURL / Keychain.injectedService /
/// providerFactory / reembedGate）与临时目录，不弹 NSAlert、不访问外网、
/// 不碰 io.lovsld.notchdrop。
final class S4Round1Tests: XCTestCase {
    private var dir: URL!
    private var savedShared: AppServices?

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/notchdrop-s4r1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4r1-\(UUID().uuidString)"
        savedShared = AppServices.shared
    }

    override func tearDownWithError() throws {
        // 清掉本测试自建的钥匙串条目（应改 5/6 的测试会真的写入密钥）——
        // CFFIXED_USER_HOME 隔离不了钥匙串，测试条目不能留给下一轮。
        for account in ["vision-key", "transcribe-key", "summary-key",
                        "chat-key", "embedding-key"] {
            Keychain.delete(account)
        }
        AppServices.shared = savedShared
        Keychain.injectedService = nil
        Keychain.injectedGetFailure = false
        SettingsStore.injectedURL = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: harness

    /// 确定性假嵌入：任何文本都得到同一个固定向量（维度一致即可）。
    /// 不发网络请求；模型名决定 isConfigured，与 GateEmbed 同规则。
    private final class FakeEmbed: ModelProvider {
        let capability = "embedding"
        var baseURL = "stub"
        var model: String
        var isConfigured: Bool { !model.isEmpty }
        init(_ m: String) { model = m }
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            let n = texts.count
            DispatchQueue.global().async {
                completion(.success((0..<n).map { _ in [0.5, 0.25, 0.125, 0.0625] }))
            }
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) { completion(.success("")) }
    }

    private func waitUntil(_ cond: () -> Bool, _ timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return cond()
    }

    private func count(_ db: DB, _ sql: String) -> Int {
        var n = -1
        _ = try? db.stmt(sql).each { n = $0.int(0) }
        return n
    }

    // MARK: 必改 1 —— 确认「重建并保存」后必须真的重建

    /// 换模型并确认 → 排出的持久任务跑完 → 新模型的向量数等于分块数。
    /// 旧写法：确认后只换矩阵、复活失败任务、触发调度——已入库文档没有
    /// 任务，不会重新嵌入，旧文档从向量检索里消失。
    func testConfirmedModelChangeReembedsEveryDocument() throws {
        var s = AppSettings()
        s.library_dir = dir.appendingPathComponent("lib").path
        s.output_mode = "library"
        s.embedding.model = "m1"
        s.embedding.base_url = "http://a.test/v1"
        try SettingsStore.save(s)
        let services = try AppServices(settings: s)
        services.gateway.providerFactory = { cap, st in
            if cap != "embedding" { return OpenAICompatibleProvider(capability: cap, settings: st) }
            return FakeEmbed(st.model)
        }
        // init 时已缓存过真实 provider——丢弃缓存，下一次 provider() 才走注入的 factory。
        services.gateway.updateSettings(s)
        AppServices.shared = services

        try services.lib.writeNew(id: "d1", title: "t1", sourceType: "file",
                                  source: "/s/1", body: Data("content one".utf8))
        try services.lib.writeNew(id: "d2", title: "t2", sourceType: "file",
                                  source: "/s/2", body: Data("content two".utf8))
        try services.indexer!.sweepInbox()
        XCTAssertEqual(services.indexer!.run().processed, 2, "precondition: both indexed")
        let db = services.index.db
        let chunks = count(db, "SELECT COUNT(*) FROM chunks")
        let vecM1 = count(db, "SELECT COUNT(*) FROM vectors WHERE model='m1'")
        XCTAssertEqual(vecM1, chunks, "precondition: m1 vectors complete")
        XCTAssertGreaterThan(chunks, 0)

        // 设置页：换嵌入模型并确认。
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "embedding-model")?.stringValue, "m1")
        c.reembedGate = { _ in true }
        c.field(named: "embedding-model")?.stringValue = "m2"
        c.saveAll()
        XCTAssertEqual(SettingsStore.load().embedding.model, "m2")

        // applySettings 在后台队列排任务并触发调度——等到任务跑完。
        let done = waitUntil {
            self.count(db, "SELECT COUNT(*) FROM jobs WHERE state IN ('pending','running')") == 0
                && self.count(db, "SELECT COUNT(*) FROM vectors WHERE model='m2'") == chunks
        }
        XCTAssertTrue(done, "确认后必须重建：m2 向量 \(self.count(db, "SELECT COUNT(*) FROM vectors WHERE model='m2'")) ≠ 分块数 \(chunks)，"
                        + "未跑完任务 \(self.count(db, "SELECT COUNT(*) FROM jobs WHERE state IN ('pending','running')"))")
    }

    /// 取消 → 不排任何任务、磁盘不动。
    func testCancelledModelChangeEnqueuesNothing() throws {
        var s = AppSettings()
        s.library_dir = dir.appendingPathComponent("lib").path
        s.output_mode = "library"
        s.embedding.model = "m1"
        s.embedding.base_url = "http://a.test/v1"
        try SettingsStore.save(s)
        let services = try AppServices(settings: s)
        services.gateway.providerFactory = { cap, st in
            if cap != "embedding" { return OpenAICompatibleProvider(capability: cap, settings: st) }
            return FakeEmbed(st.model)
        }
        // init 时已缓存过真实 provider——丢弃缓存，下一次 provider() 才走注入的 factory。
        services.gateway.updateSettings(s)
        AppServices.shared = services
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/s/1", body: Data("content one".utf8))
        try services.indexer!.sweepInbox()
        XCTAssertEqual(services.indexer!.run().processed, 1)

        let c = SettingsWindowController()
        c.reembedGate = { _ in false }
        c.reembedEstimate = { _ in (chunks: 1, calls: 1) }
        c.field(named: "embedding-model")?.stringValue = "m3"
        c.saveAll()
        XCTAssertEqual(c.testResultLabel(), "已取消：嵌入模型未更换")
        XCTAssertEqual(SettingsStore.load().embedding.model, "m1", "取消不得写盘")
        let db = services.index.db
        let pending = count(db, "SELECT COUNT(*) FROM jobs WHERE state IN ('pending','running')")
        XCTAssertEqual(pending, 0, "取消后不得有排队的重建任务")
        XCTAssertEqual(count(db, "SELECT COUNT(*) FROM vectors WHERE model='m3'"), 0)
    }

    // MARK: 必改 2 —— 「新建知识库」建出来的必须是完整库

    /// 空目录且从没记录过 → 按首次使用创建全部子目录。
    /// 旧写法：空文件夹已经存在 → 走 .missing 分支，子目录一个不建，
    /// 界面提示「子目录缺失，可能卷宗已卸载」——面板里新建的库是残缺的。
    func testEnsureDirsCreatesStructureInEmptyUnrememberedFolder() throws {
        let empty = dir.appendingPathComponent("emptylib")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let store = LibraryStore(root: empty)
        let result = try store.ensureDirs()
        guard case .created = result else {
            return XCTFail("空目录且没记录过应按首次使用创建，实际：\(result)")
        }
        for d in [store.inbox, store.library, store.topics, store.archiveDir,
                  store.trash, store.indexDir] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: d.path),
                          "新建后 \(d.lastPathComponent) 必须存在")
        }
    }

    /// 记录过的空目录（可能是卸载后的挂载点）在启动时仍按缺失处理——
    /// 在挂载点上建空库会盖住卷里的真库。
    func testRememberedEmptyFolderIsStillMissingAtStartup() throws {
        let empty = dir.appendingPathComponent("mountpoint")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        LibraryRegistry.remember(empty.path)
        let store = LibraryStore(root: empty)
        let result = try store.ensureDirs()
        guard case .missing(let gone) = result else {
            return XCTFail("记录过的空目录仍应判缺失，实际：\(result)")
        }
        XCTAssertEqual(gone.count, 6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.inbox.path),
                       "缺失分支不得创建任何子目录")
    }

    /// 用户明确点「新建知识库」→ 选定的文件夹里建出完整结构并组装成功。
    /// 文件夹里先放一个用户自己的文件——「新建」不看已有内容，照样建库；
    /// 这一条同时钉住 ensureDirs(forceCreate:)（空目录会被「空且没记录过」
    /// 分支盖住，非空才只有 forceCreate 能建）。
    func testPointLibraryExplicitNewCreatesACompleteLibrary() throws {
        let newRoot = dir.appendingPathComponent("newlib")
        try FileManager.default.createDirectory(at: newRoot, withIntermediateDirectories: true)
        try "mine".write(to: newRoot.appendingPathComponent("notes.txt"),
                         atomically: true, encoding: .utf8)
        let outcome = LibraryRecovery.pointLibrary(to: newRoot, explicitNew: true)
        XCTAssertNil(outcome.error)
        XCTAssertNotNil(outcome.services)
        let store = LibraryStore(root: newRoot)
        for d in [store.inbox, store.library, store.topics, store.archiveDir,
                  store.trash, store.indexDir] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: d.path),
                          "新建后 \(d.lastPathComponent) 必须存在")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: newRoot.appendingPathComponent("notes.txt").path),
                      "用户已有的文件不得被动")
        XCTAssertEqual(SettingsStore.load().library_dir, newRoot.path)
    }

    /// 「选择知识库位置」选到非空且不是知识库的目录 → 拒绝并说明，不落盘。
    func testPointLibrarySelectRejectsNonEmptyNonLibraryDirectory() throws {
        let other = dir.appendingPathComponent("random")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "notes".write(to: other.appendingPathComponent("notes.txt"),
                          atomically: true, encoding: .utf8)
        let outcome = LibraryRecovery.pointLibrary(to: other)
        XCTAssertNil(outcome.services, "非空且不是知识库的目录必须被拒绝")
        XCTAssertNotNil(outcome.error)
        // 文案中英文随系统语言（测试进程可能是 en）——两边都认。
        XCTAssertTrue(outcome.error?.contains("知识库") == true
                      || outcome.error?.lowercased().contains("library") == true,
                      "报错必须可读并说明原因：\(outcome.error ?? "")")
        XCTAssertEqual(SettingsStore.load().library_dir, "", "被拒绝的选择不得落盘")
    }

    // MARK: 必改 3 —— 失败页恢复后，刘海拖入必须走新接线

    /// 评审场景：旧库被移走（记过名、根没了）→ 启动组装失败（shared = nil）
    /// → 刘海接线是启动时的离线写入器。恢复（pointLibrary 到新根）→ 生产
    /// 接线重跑 → 经队列写一个结果必须进新库 inbox，跑完调度后文档入库。
    /// 旧写法：恢复后只换知识库窗口的模型，queue.resultWriter 仍指向旧路径
    /// 的离线写入器——拖入的结果落进输出目录，不入库，启动扫描也没触发。
    func testRecoveryRewiresQueueIntoTheNewLibrary() throws {
        let oldRoot = dir.appendingPathComponent("oldlib")   // 记过名、不存在
        let newRoot = dir.appendingPathComponent("newlib")
        var s = AppSettings()
        s.library_dir = oldRoot.path
        s.output_mode = "library"
        try SettingsStore.save(s)
        LibraryRegistry.remember(oldRoot.path)
        // 启动组装：记过名的根没了 → .moved → 失败页。
        XCTAssertThrowsError(try AppServices(settings: s))
        AppServices.shared = nil

        // 启动时的刘海接线（生产离线分支）。
        let q = Queue()
        NotchController.wireLibrary(q, shared: AppServices.shared, settings: SettingsStore.load())

        // 旧接线的前置事实：库移走后写入被拒 → 结果落输出目录。
        let oldPath = try q.resultWriter?("/src/old-note.md", "旧接线内容") ?? ""
        XCTAssertTrue(oldPath.hasPrefix(Output.folder.path),
                      "前置：旧接线的结果应落输出目录，实际：\(oldPath)")

        // 恢复：选到新根（生产的 pointLibrary）。
        let outcome = LibraryRecovery.pointLibrary(to: newRoot)
        XCTAssertNil(outcome.error)

        // 失败页出路的编排 → onRecovered 带着新组装 → 生产重接线。
        let failureModel = makeIndexFailureModel("library moved")
        var recovered: AppServices?
        completeLibraryRecovery(outcome, model: failureModel) { services in
            recovered = services
            NotchController.wireLibrary(q, shared: services, settings: SettingsStore.load())
        }
        XCTAssertNotNil(recovered, "onRecovered 必须带着新组装被调用")
        XCTAssertNil(failureModel.recoveryError)
        let services = try XCTUnwrap(recovered)

        // 经重接线后的队列写一个结果：必须进新库 inbox，不再是输出目录。
        let path = try q.resultWriter?("/src/recovered.md", "恢复内容") ?? ""
        XCTAssertTrue(path.hasPrefix(services.lib.inbox.path),
                      "恢复后结果必须进新库 inbox，实际：\(path)")

        // 并且入库：跑完扫描与调度，文档在库里、文件已进 library/。
        try services.indexer?.sweepInbox()
        _ = services.indexer?.run()
        XCTAssertEqual(count(services.index.db, "SELECT COUNT(*) FROM documents"), 1,
                       "恢复后拖入的文档必须入库")
        var docPath: String?
        _ = try? services.index.db.stmt("SELECT path FROM documents").each { docPath = $0.string(0) }
        XCTAssertTrue(docPath?.hasPrefix(services.lib.library.path) == true,
                      "文档必须已移入 library/，实际：\(docPath ?? "?")")
    }

    // MARK: 必改 4 —— 设置窗口每次显示都从磁盘重读，不得用启动时的旧值覆盖

    /// 设置窗口在启动时创建一次并复用（A4）；字段只在 init 填充。
    /// 失败页选了新位置后打开设置点保存，旧写法把 library_dir 写回旧路径，
    /// 下次启动又失败。现在：外部改设置 → show → save，外部改动保留。
    func testShowRereadsSettingsFromDisk() throws {
        var s = AppSettings()
        s.library_dir = dir.appendingPathComponent("oldlib").path
        s.embedding.model = "m1"
        s.daily_call_limit = 7
        s.trash_retention_days = 12
        try SettingsStore.save(s)
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "library-dir")?.stringValue,
                       dir.appendingPathComponent("oldlib").path)

        // 外部改动（失败页原地恢复就是把新位置落盘）。
        s.library_dir = dir.appendingPathComponent("newlib").path
        s.embedding.model = "m2"
        s.trash_retention_days = 30
        try SettingsStore.save(s)

        c.reembedGate = { _ in true }   // 无 NSAlert；外部已把模型改成 m2
        c.show()
        c.saveAll()
        let after = SettingsStore.load()
        XCTAssertEqual(after.library_dir, dir.appendingPathComponent("newlib").path,
                       "外部改动不得被启动时的旧值覆盖")
        XCTAssertEqual(after.embedding.model, "m2")
        XCTAssertEqual(after.trash_retention_days, 30)
        XCTAssertEqual(after.daily_call_limit, 7, "未动的字段保持外部值")
    }

    // MARK: 应改 5 —— 取消重建时密钥不得已经改了

    /// 旧写法：钥匙串写入发生在确认框之前——用户点了「取消」，密钥字段里
    /// 的新值已经写进钥匙串。现在：确认并且设置保存成功后才写钥匙串。
    func testCancelledSaveDoesNotTouchKeychain() throws {
        try Keychain.set("old-key", account: "chat-key")
        var s = AppSettings()
        s.embedding.model = "m1"
        s.embedding.base_url = "http://a.test/v1"
        try SettingsStore.save(s)
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "chat-key")?.stringValue, "old-key")
        c.field(named: "chat-key")?.stringValue = "new-key"
        c.field(named: "embedding-model")?.stringValue = "m2"
        c.reembedGate = { _ in false }   // 取消
        c.reembedEstimate = { _ in (chunks: 0, calls: 0) }
        c.saveAll()
        XCTAssertEqual(c.testResultLabel(), "已取消：嵌入模型未更换")
        XCTAssertEqual(Keychain.get("chat-key"), "old-key",
                       "取消时钥匙串不得被碰——写入发生在确认且保存成功之后")
        XCTAssertEqual(SettingsStore.load().embedding.model, "m1", "取消也不写盘")
    }

    /// 设置保存失败 → 密钥同样不写（要求：确认并且保存成功后才写）。
    func testFailedSaveDoesNotWriteKeys() throws {
        try Keychain.set("old-key", account: "chat-key")
        // 设置文件路径指到目录 → 保存必失败。
        let dirPath = dir.appendingPathComponent("settings-as-dir")
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dirPath
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "chat-key")?.stringValue, "old-key")
        c.field(named: "chat-key")?.stringValue = "new-key"
        c.saveAll()
        XCTAssertTrue(c.testResultLabel().contains("保存失败"),
                      "保存失败必须显示：\(c.testResultLabel())")
        XCTAssertEqual(Keychain.get("chat-key"), "old-key",
                       "设置保存失败时密钥不得写进钥匙串")
    }

    // MARK: 应改 6 —— 读不出密钥时，保存不得把它删掉

    /// Keychain.get 返回 nil（拒绝授权、钥匙串锁定）时字段为空；旧接线把
    /// 空字段按「清除」处理，一次无关的保存就删掉了存着的密钥。现在：
    /// 只有字段值与打开时读到的不同才写或删。
    func testUnreadableKeychainDoesNotClearOnSave() throws {
        try Keychain.set("secret", account: "chat-key")
        try SettingsStore.save(AppSettings())
        Keychain.injectedGetFailure = true   // 模拟拒绝授权 / 钥匙串上锁
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "chat-key")?.stringValue, "",
                       "读不出时字段为空——这正是缺陷的入口")
        c.saveAll()                          // 用户没碰密钥字段
        Keychain.injectedGetFailure = false
        XCTAssertEqual(Keychain.get("chat-key"), "secret",
                       "读不出的密钥不得因为字段为空而被清除")
    }

    /// 对照：字段值与打开时读到的不同（用户真的改了/清了）→ 照常写或删。
    func testChangedKeyFieldIsStillWrittenAndCleared() throws {
        try Keychain.set("old-key", account: "chat-key")
        try SettingsStore.save(AppSettings())
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "chat-key")?.stringValue, "old-key")
        c.field(named: "chat-key")?.stringValue = "new-key"
        c.saveAll()
        XCTAssertEqual(Keychain.get("chat-key"), "new-key", "改动必须写入")
        c.field(named: "chat-key")?.stringValue = ""
        c.saveAll()
        XCTAssertNil(Keychain.get("chat-key"), "清空必须删除")
    }
}