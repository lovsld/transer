import XCTest
@testable import NotchDrop

/// S4 A1：设置文件路径可注入。没有注入时，Swift 侧跟 CFFIXED_USER_HOME 走、
/// Python 引擎跟 HOME 走，两边会解析到不同文件——测试就可能碰到真实设置。
/// 注入（NOTCH_SETTINGS_PATH 环境变量 / injectedURL）之后两侧读同一个文件。
/// 只能在假主目录里跑（CFFIXED_USER_HOME 或 NOTCH_SETTINGS_PATH 指到 /tmp）。
final class S4SettingsPathTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(SettingsStore.url.path.hasPrefix("/tmp/"), "only in a fake home")
        root = URL(fileURLWithPath: "/tmp/notchdrop-s4a1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        SettingsStore.injectedURL = nil   // 静态状态不能漏给后面的测试
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// 未注入时的默认路径 = 家目录下固定位置（与没有设置文件时的行为一致）。
    private func defaultURL() -> URL {
        SettingsStore.resolveURL(environment: ProcessInfo.processInfo.environment, injected: nil)
    }

    /// 注入的路径优先：save/load/loadState 全部落在注入文件上，
    /// 默认路径上的文件一个字节都不动（连跑时它可能已被别的测试建过）。
    func testInjectedURLRedirectsAllAccess() throws {
        let file = root.appendingPathComponent("settings.json")
        let def = defaultURL()
        let before = try? Data(contentsOf: def)
        SettingsStore.injectedURL = file
        XCTAssertEqual(SettingsStore.url, file)
        var s = AppSettings()
        s.trash_retention_days = 7
        try SettingsStore.save(s)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path),
                      "save must land on the injected path")
        XCTAssertEqual(SettingsStore.load().trash_retention_days, 7)
        guard case .ok(let loaded) = SettingsStore.loadState() else {
            return XCTFail("loadState must be .ok on the injected file")
        }
        XCTAssertEqual(loaded.trash_retention_days, 7)
        XCTAssertEqual(try? Data(contentsOf: def), before,
                       "the default settings file must stay untouched")
    }

    /// 环境变量注入：NOTCH_SETTINGS_PATH 优先于家目录默认；空值视为未设置；
    /// injectedURL 优先于环境变量（进程内测试改不了环境变量）。
    func testResolveURLPrecedence() {
        let homeDefault = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchDrop/settings.json")
        XCTAssertEqual(SettingsStore.resolveURL(environment: [:], injected: nil), homeDefault)
        XCTAssertEqual(SettingsStore.resolveURL(environment: ["NOTCH_SETTINGS_PATH": ""], injected: nil),
                       homeDefault, "an empty value must not masquerade as a path")
        let env = ["NOTCH_SETTINGS_PATH": "/tmp/notchdrop-s4a1-env/settings.json"]
        XCTAssertEqual(SettingsStore.resolveURL(environment: env, injected: nil).path,
                       "/tmp/notchdrop-s4a1-env/settings.json")
        let inj = URL(fileURLWithPath: "/tmp/notchdrop-s4a1-inj.json")
        XCTAssertEqual(SettingsStore.resolveURL(environment: env, injected: inj), inj)
    }

    /// 引擎子进程继承应用的环境变量（EngineClient 只在 vendor 路径时改
    /// PYTHONPATH，其余原样继承）——所以同一个 NOTCH_SETTINGS_PATH 会让
    /// Swift 与 Python 两侧读到同一个文件。这里用真实子进程验证继承本身；
    /// 引擎侧读到该变量的行为由 engine/tests/test_settings_path.py 验证。
    func testSubprocessInheritsSettingsPathEnv() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var env = ProcessInfo.processInfo.environment
        env["NOTCH_SETTINGS_PATH"] = root.path
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        XCTAssertTrue(out.contains("NOTCH_SETTINGS_PATH=\(root.path)"),
                      "the engine subprocess must inherit the settings path override")
    }
}