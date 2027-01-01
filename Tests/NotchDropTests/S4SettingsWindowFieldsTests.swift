import XCTest
import AppKit
@testable import NotchDrop

/// S4 A5：设置页必须暴露 对话/嵌入 能力行、转写 本地/云端 模式、每日预算
/// （调用次数 + token）、回收站保留天数，saveAll 必须全部落盘。
/// 密钥全部走可注入测试服务名，绝不读写 io.lovsld.notchdrop。
final class S4SettingsWindowFieldsTests: XCTestCase {
    private var dir: URL!
    private var keychainAccounts: [String] = []

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/notchdrop-s4a5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4a5-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        for acct in keychainAccounts { Keychain.delete(acct) }
        Keychain.injectedService = nil
        SettingsStore.injectedURL = nil
        try? FileManager.default.removeItem(at: dir)
    }

    /// 五个能力行 × (base/model/key) + 转写模式 + 预算两项 + 回收站天数。
    func testPageExposesAllCapabilityRowsAndNumericFields() {
        let c = SettingsWindowController()
        for name in ["vision", "transcribe", "summary", "chat", "embedding"] {
            XCTAssertNotNil(c.field(named: "\(name)-base"), "missing \(name) base url field")
            XCTAssertNotNil(c.field(named: "\(name)-model"), "missing \(name) model field")
            XCTAssertNotNil(c.field(named: "\(name)-key"), "missing \(name) key field")
        }
        XCTAssertNotNil(c.field(named: "daily-call-limit"), "missing daily call budget field")
        XCTAssertNotNil(c.field(named: "daily-token-limit"), "missing daily token budget field")
        XCTAssertNotNil(c.field(named: "trash-days"), "missing trash retention field")
        XCTAssertNotNil(c.modePopup(), "转写 needs a local/cloud selector")
        let titles = c.modePopup()!.itemTitles
        XCTAssertEqual(titles, ["local", "cloud"], "mode selector must offer exactly local/cloud")
    }

    /// 全部新字段经 saveAll 落盘；密钥进（测试）钥匙串，账户名与引擎
    /// `_cap(name)` 一致（chat-key / embedding-key）。
    func testSavePersistsNewFieldsAndKeys() {
        let c = SettingsWindowController()
        c.field(named: "chat-base")?.stringValue = "https://chat.example/v1"
        c.field(named: "chat-model")?.stringValue = "chat-m"
        c.field(named: "embedding-base")?.stringValue = "https://emb.example/v1"
        c.field(named: "embedding-model")?.stringValue = "emb-m"
        c.field(named: "daily-call-limit")?.stringValue = "50"
        c.field(named: "daily-token-limit")?.stringValue = "5000"
        c.field(named: "trash-days")?.stringValue = "7"
        c.modePopup()?.selectItem(withTitle: "local")
        c.field(named: "chat-key")?.stringValue = "sk-chat"
        keychainAccounts = ["chat-key", "embedding-key", "vision-key", "transcribe-key", "summary-key"]
        c.saveAll()
        let s = SettingsStore.load()
        XCTAssertEqual(s.chat.base_url, "https://chat.example/v1")
        XCTAssertEqual(s.chat.model, "chat-m")
        XCTAssertEqual(s.embedding.base_url, "https://emb.example/v1")
        XCTAssertEqual(s.embedding.model, "emb-m")
        XCTAssertEqual(s.daily_call_limit, 50)
        XCTAssertEqual(s.daily_token_limit, 5000)
        XCTAssertEqual(s.trash_retention_days, 7)
        XCTAssertEqual(s.transcribe.mode, "local")
        XCTAssertEqual(Keychain.get("chat-key"), "sk-chat",
                       "chat key must land under the engine-side account name")
        XCTAssertNil(Keychain.get("embedding-key"), "empty key fields must not fabricate keys")
    }

    /// 清空密钥字段再保存 = 清除旧密钥（A3 的 UI 路径）。
    func testClearingKeyFieldThroughSaveRemovesStoredKey() {
        keychainAccounts = ["transcribe-key"]
        Keychain.set("old-key", account: "transcribe-key")
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "transcribe-key")?.stringValue, "old-key",
                       "the page must prefill the stored key")
        c.field(named: "transcribe-key")?.stringValue = ""
        c.saveAll()
        XCTAssertNil(Keychain.get("transcribe-key"),
                     "saving with an empty key field must clear the stored key")
    }

    /// 非法数字不静默清零/归零：保留原值（校验提示是 A8 的事）。
    func testInvalidNumericInputKeepsPreviousValue() {
        let c = SettingsWindowController()
        c.field(named: "daily-call-limit")?.stringValue = "50"
        c.saveAll()
        XCTAssertEqual(SettingsStore.load().daily_call_limit, 50)
        c.field(named: "daily-call-limit")?.stringValue = "abc"
        c.field(named: "trash-days")?.stringValue = "-3"
        c.saveAll()
        let s = SettingsStore.load()
        XCTAssertEqual(s.daily_call_limit, 50, "garbage must not zero the budget")
        XCTAssertEqual(s.trash_retention_days, max(0, -3), "negative days clamp to 0, not stay garbage")
    }
}