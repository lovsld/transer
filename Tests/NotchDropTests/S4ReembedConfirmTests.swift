import XCTest
import AppKit
@testable import NotchDrop

/// S4 A7：更换嵌入模型必须先提示「重建索引 + 大致调用量」并确认后才执行，
/// 估算要减去嵌入缓存能命中的部分。测试全部走注入口（reembedGate /
/// reembedEstimate）与独立临时目录，不弹 NSAlert、不发网络请求。
final class S4ReembedConfirmTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/notchdrop-s4a7-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4a7-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        Keychain.injectedService = nil
        SettingsStore.injectedURL = nil
        try? FileManager.default.removeItem(at: dir)
    }

    /// 估算 = 全部分块 − 新模型在嵌入缓存里已能命中的条数（下限 0）；
    /// 走真实 AppServices（临时库根），分块直接种进 index，缓存条目种进
    /// embCache（键 = 文本哈希 + 模型，与 IndexerService 写入规则一致）。
    func testEstimateSubtractsCacheHitsForNewModel() throws {
        var s = AppSettings()
        s.library_dir = dir.path
        s.output_mode = "library"
        let services = try AppServices(settings: s)
        for i in 0..<10 {
            try services.index.db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                .bind(1, "d\(i)").bind(2, 0).bind(3, "chunk \(i)").bind(4, 0).run()
        }
        for i in 0..<4 {
            services.embCache.put(textHash: EmbeddingCache.textHash("chunk \(i)"),
                                  model: "model-b", vector: [0.1, 0.2])
        }
        for i in 0..<20 {
            services.embCache.put(textHash: EmbeddingCache.textHash("gone \(i)"),
                                  model: "model-c", vector: [0.1, 0.2])
        }
        let estB = services.estimateReembed(newModel: "model-b")
        XCTAssertEqual(estB.chunks, 10)
        XCTAssertEqual(estB.calls, 6, "4 cached chunks for model-b must be subtracted")
        let estA = services.estimateReembed(newModel: "model-a")
        XCTAssertEqual(estA.calls, 10, "a model with no cache entries pays for every chunk")
        let estC = services.estimateReembed(newModel: "model-c")
        XCTAssertEqual(estC.calls, 0, "cached entries beyond the chunk count clamp at 0")
    }

    /// 更换嵌入模型 → 确认门必须带着「重建索引 + 估算调用量」文案被问到；
    /// 取消 → 整次保存中止，磁盘上的模型不变，反馈显示已取消。
    func testModelChangeGatesSaveAndCancelAborts() {
        let c = SettingsWindowController()
        // 基线保存：测试进程里 AppServices.shared 为 nil（无活动索引、无
        // 重建可言），确认门跳过，正常落盘。
        c.field(named: "embedding-model")?.stringValue = "model-a"
        c.saveAll()
        XCTAssertEqual(SettingsStore.load().embedding.model, "model-a")

        var gateMsg: String?
        c.reembedGate = { msg in gateMsg = msg; return false }
        c.reembedEstimate = { _ in (chunks: 120, calls: 42) }
        c.field(named: "embedding-model")?.stringValue = "model-b"
        c.saveAll()
        XCTAssertEqual(gateMsg, Strings.reembedWarning(120, 42),
                       "the gate must quote the rebuild warning with the estimate")
        XCTAssertEqual(c.testResultLabel(), "已取消：嵌入模型未更换")
        XCTAssertEqual(SettingsStore.load().embedding.model, "model-a",
                       "cancelling must not write anything")
    }

    /// 确认后照常执行：新模型落盘、反馈显示已保存。
    func testConfirmedModelChangeSaves() {
        let c = SettingsWindowController()
        c.field(named: "embedding-model")?.stringValue = "model-a"
        c.saveAll()
        var gateMsg: String?
        c.reembedGate = { msg in gateMsg = msg; return true }
        c.reembedEstimate = { model in
            XCTAssertEqual(model, "model-b", "the estimate must be for the NEW model")
            return (chunks: 10, calls: 3)
        }
        c.field(named: "embedding-model")?.stringValue = "model-b"
        c.saveAll()
        XCTAssertEqual(gateMsg, Strings.reembedWarning(10, 3))
        XCTAssertEqual(SettingsStore.load().embedding.model, "model-b")
        XCTAssertTrue(c.testResultLabel().contains("已保存"),
                      "a confirmed save reports success: \(c.testResultLabel())")
    }

    /// 只改其他能力（不动嵌入模型）→ 确认门不得被问。
    func testUnchangedModelDoesNotGate() {
        let c = SettingsWindowController()
        c.field(named: "embedding-model")?.stringValue = "model-a"
        c.saveAll()
        var gateCalled = false
        c.reembedGate = { _ in gateCalled = true; return false }
        c.field(named: "summary-model")?.stringValue = "gpt-x"
        c.saveAll()
        XCTAssertFalse(gateCalled, "a non-embedding change must not trigger the reembed gate")
        XCTAssertEqual(SettingsStore.load().summary.model, "gpt-x")
        XCTAssertNotEqual(c.testResultLabel(), "已取消：嵌入模型未更换")
    }
}