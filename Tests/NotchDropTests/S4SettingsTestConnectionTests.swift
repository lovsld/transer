import XCTest
import AppKit
@testable import NotchDrop

/// S4 A6：「连通性测试」必须用当前输入值（含未保存的密钥），无效 URL
/// 显示错误而不是崩溃（旧代码 URL(string:)! 强制解包），且全部行都
/// 无效时按钮反馈不能永远停在「测试中…」。
/// 测试只喂无效/空地址——不发任何真实网络请求。
final class S4SettingsTestConnectionTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/notchdrop-s4a6-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4a6-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        Keychain.injectedService = nil
        SettingsStore.injectedURL = nil
        try? FileManager.default.removeItem(at: dir)
    }

    /// 请求构造是纯函数：无效地址返回 nil（不再强制解包崩溃）；
    /// 密钥取字段当前值——未保存的新密钥也用来测试；空字段不发
    /// Authorization。
    func testRequestBuildsFromFieldValuesAndRejectsGarbage() {
        XCTAssertNil(SettingsWindowController.testRequest(base: "", key: "k"))
        XCTAssertNil(SettingsWindowController.testRequest(base: "   ", key: "k"))
        XCTAssertNil(SettingsWindowController.testRequest(base: "not a url", key: "k"))
        XCTAssertNil(SettingsWindowController.testRequest(base: "http://exa mple", key: "k"))
        XCTAssertNil(SettingsWindowController.testRequest(base: "ftp://example.invalid", key: "k"),
                     "only http(s) endpoints are testable")
        XCTAssertNil(SettingsWindowController.testRequest(base: "https://", key: "k"),
                     "a URL without a host is not testable")
        let req = SettingsWindowController.testRequest(base: "https://api.example/v1",
                                                       key: "sk-unsaved")
        XCTAssertNotNil(req)
        XCTAssertEqual(req?.url?.absoluteString, "https://api.example/v1/models")
        XCTAssertEqual(req?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-unsaved",
                     "the test must use the field's current key, even unsaved")
        let suffixed = SettingsWindowController.testRequest(base: "https://api.example/v1/models",
                                                            key: "k")
        XCTAssertEqual(suffixed?.url?.absoluteString, "https://api.example/v1/models",
                       "an existing /models suffix must not be doubled")
        let trimmed = SettingsWindowController.testRequest(base: "  https://api.example/v1 ", key: "")
        XCTAssertEqual(trimmed?.url?.absoluteString, "https://api.example/v1/models")
        XCTAssertNil(trimmed?.value(forHTTPHeaderField: "Authorization"),
                     "an empty key field sends no Authorization")
    }

    /// 全部行无效：testAll 不崩溃、显示每行错误、反馈不能停在「测试中…」。
    func testAllInvalidUrlsShowErrorsWithoutStalling() {
        let c = SettingsWindowController()
        let garbage = ["not a url", "http://exa mple", "ftp://example.invalid", "   ", "https://"]
        for (i, name) in ["vision", "transcribe", "summary", "chat", "embedding"].enumerated() {
            c.field(named: "\(name)-base")?.stringValue = garbage[i]
        }
        c.testAll()
        let label = c.testResultLabel()
        XCTAssertNotEqual(label, "测试中…",
                          "with no request in flight the feedback must not stall on 测试中…")
        XCTAssertEqual(label.components(separatedBy: "无效地址").count - 1, 4,
                       "four garbage rows must each show 无效地址: \(label)")
        XCTAssertTrue(label.contains("无 base url"),
                      "the blank row must show 无 base url: \(label)")
    }
}