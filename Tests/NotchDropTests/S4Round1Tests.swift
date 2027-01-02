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
}