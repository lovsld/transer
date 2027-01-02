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
        AppServices.shared = savedShared
        Keychain.injectedService = nil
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
}