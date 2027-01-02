import XCTest
@testable import NotchDrop

/// S4 B 批（打包）的可测部分。B4/B5：引擎启动环境——
/// - 从 Finder 启动时 PATH 不含 Homebrew 目录（launchd 默认），
///   `shutil.which` 找不到外部工具；补 /opt/homebrew/bin 与
///   /usr/local/bin，保留既有条目与顺序。
/// - PYTHONDONTWRITEBYTECODE=1：不让 Python 往包里写 __pycache__
///   （实测上一版缓存的 Python 里积累了 9M 的 .pyc）。
/// 开发与打包两条路径共用 EngineClient.start()，环境函数对两者生效。
final class S4PackageTests: XCTestCase {

    func testEngineEnvironmentAddsHomebrewPathsAndKeepsExisting() {
        let env = EngineClient.engineEnvironment(
            existing: ["PATH": "/usr/bin:/bin:/custom/bin"], vendor: nil)
        let path = env["PATH"]!.split(separator: ":").map(String.init)
        XCTAssertEqual(path.first, "/usr/bin", "既有 PATH 的顺序不得被打乱")
        XCTAssertTrue(path.contains("/custom/bin"), "既有条目必须保留")
        XCTAssertTrue(path.contains("/opt/homebrew/bin"))
        XCTAssertTrue(path.contains("/usr/local/bin"))
    }

    func testEngineEnvironmentDoesNotDuplicateExistingEntries() {
        let env = EngineClient.engineEnvironment(
            existing: ["PATH": "/opt/homebrew/bin:/usr/bin"], vendor: nil)
        let path = env["PATH"]!.split(separator: ":").map(String.init)
        XCTAssertEqual(path.filter { $0 == "/opt/homebrew/bin" }.count, 1,
                       "已在 PATH 里的目录不得重复添加")
        XCTAssertTrue(path.contains("/usr/local/bin"))
    }

    func testEngineEnvironmentWithoutExistingPath() {
        let env = EngineClient.engineEnvironment(existing: [:], vendor: nil)
        let path = env["PATH"]!.split(separator: ":").map(String.init)
        XCTAssertEqual(Set(path), Set(["/opt/homebrew/bin", "/usr/local/bin"]),
                       "原本没有 PATH 时补上两个常用目录")
    }

    func testEngineEnvironmentVendorPath() {
        let env = EngineClient.engineEnvironment(existing: [:], vendor: "/x/_vendor")
        XCTAssertEqual(env["PYTHONPATH"], "/x/_vendor", "打包路径：vendored site-packages")
        let noVendor = EngineClient.engineEnvironment(existing: [:], vendor: nil)
        XCTAssertNil(noVendor["PYTHONPATH"], "开发 venv 路径：没有 vendor 时不设 PYTHONPATH")
    }

    /// S4 B5：Python 不得往包里写 __pycache__——实测上一版缓存的
    /// Python 里积累了 9M 的 .pyc（151 处），包内写缓存还会弄脏
    /// 临时签名。对开发与打包两条路径都要生效。
    func testEngineEnvironmentSetsNoBytecode() {
        let env = EngineClient.engineEnvironment(existing: [:], vendor: "/x/_vendor")
        XCTAssertEqual(env["PYTHONDONTWRITEBYTECODE"], "1", "B5：包内运行不写 __pycache__")
        let noVendor = EngineClient.engineEnvironment(existing: [:], vendor: nil)
        XCTAssertEqual(noVendor["PYTHONDONTWRITEBYTECODE"], "1",
                       "B5 对开发与打包两条路径都要生效")
    }

    // MARK: S4 B6 — 密钥经 stdin 交给引擎

    /// S4 B6 回归：密钥只在引擎启动时发一次——设置页保存新密钥或清除
    /// 密钥后，运行中的引擎继续用旧值，要重启应用才生效（S4 要求保存
    /// 立即生效）。现在：保存成功且密钥写入后，把当前完整的密钥集合
    /// 重新发给引擎（清空也要发——引擎整表替换，空表让旧值失效）；
    /// 引擎重启后照常发。本测试走生产接线：
    /// saveAll → onKeysSaved → Queue.refreshEngineKeys → 引擎 stdin，
    /// 假引擎把收到的每一行记进文件。
    func testSaveAllResendsKeysToRunningEngine() throws {
        let root = URL(fileURLWithPath: "/tmp/notchdrop-s4b6r-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("notch_engine"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".venv/bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".venv/bin/python"),
            withDestinationURL: URL(fileURLWithPath: "/opt/homebrew/bin/python3"))
        try """
        import json, os, sys
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        log = open(os.path.join(root, "received"), "a")
        while True:
            line = sys.stdin.readline()
            if not line:
                break
            log.write(line)
            log.flush()
            try:
                m = json.loads(line)
            except Exception:
                continue
            if m.get("kind") == "ping":
                sys.stdout.write(json.dumps({"kind": "pong", "id": m.get("id")}) + "\\n")
                sys.stdout.flush()
        """.write(to: root.appendingPathComponent("notch_engine/server.py"),
                  atomically: true, encoding: .utf8)
        let savedEngineDir = ProcessInfo.processInfo.environment["NOTCH_ENGINE_DIR"]
        setenv("NOTCH_ENGINE_DIR", root.path, 1)
        let service = "io.lovsld.notchdrop.s4b6r-\(UUID().uuidString)"
        Keychain.injectedService = service
        SettingsStore.injectedURL = root.appendingPathComponent("settings.json")
        let receivedURL = root.appendingPathComponent("received")

        func receivedText() -> String {
            (try? String(contentsOf: receivedURL, encoding: .utf8)) ?? ""
        }
        func waitFor(_ cond: @escaping () -> Bool, _ timeout: TimeInterval = 10) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !cond(), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            return cond()
        }

        defer {
            for account in ["vision-key", "transcribe-key", "summary-key",
                            "chat-key", "embedding-key"] {
                Keychain.delete(account)
            }
            Keychain.injectedService = nil
            SettingsStore.injectedURL = nil
            if let savedEngineDir { setenv("NOTCH_ENGINE_DIR", savedEngineDir, 1) }
            else { unsetenv("NOTCH_ENGINE_DIR") }
            try? FileManager.default.removeItem(at: root)
        }

        // 启动前已有密钥 → 引擎启动时发出（既有行为，回归保护）。
        XCTAssertTrue(Keychain.set("sk-boot", account: "chat-key"))
        let q = Queue(engineLogURL: root.appendingPathComponent("engine.log"))
        try q.start()
        XCTAssertTrue(waitFor { receivedText().contains("sk-boot") },
                      "引擎启动时必须收到当前密钥集合")

        // 生产接线（main.swift 同款）：saveAll → onKeysSaved → 重发。
        let c = SettingsWindowController()
        c.onKeysSaved = { q.refreshEngineKeys() }
        c.field(named: "chat-key")?.stringValue = "sk-new"
        c.saveAll()
        XCTAssertTrue(waitFor { receivedText().contains("sk-new") },
                      "保存新密钥后，运行中的引擎必须收到新密钥集合（旧写法要重启才生效）")

        // 清除密钥 → 引擎必须收到空集合：整表替换让旧值失效，
        // 之后不得再用 sk-new。
        c.field(named: "chat-key")?.stringValue = ""
        c.saveAll()
        XCTAssertTrue(waitFor { receivedText().contains("\"keys\":{}") },
                      "清除密钥后必须发出空集合，旧值失效")
        q.shutdown()
    }

    /// 应用从自己的钥匙串读出密钥（测试服务名，不碰 io.lovsld.notchdrop）：
    /// engineKeys() 只收非空账户，一个都没有 → nil；发送处（sendKeysMessage）
    /// 把 nil 换成空集合发出——引擎整表替换，空集合让旧值失效。
    func testEngineKeysFromKeychain() throws {
        let service = "io.lovsld.notchdrop.s4b6-\(UUID().uuidString)"
        Keychain.injectedService = service
        defer {
            for account in ["vision-key", "transcribe-key", "summary-key",
                            "chat-key", "embedding-key"] {
                Keychain.delete(account)
            }
            Keychain.injectedService = nil
        }
        XCTAssertNil(EngineClient.engineKeys(), "什么也没存 → nil，不发空消息")
        XCTAssertTrue(Keychain.set("sk-chat", account: "chat-key"))
        XCTAssertTrue(Keychain.set("sk-emb", account: "embedding-key"))
        // 空值条目（存过又清空）也不得进表。
        XCTAssertTrue(Keychain.set("", account: "vision-key"))
        let keys = EngineClient.engineKeys()
        XCTAssertEqual(keys?["chat-key"], "sk-chat")
        XCTAssertEqual(keys?["embedding-key"], "sk-emb")
        XCTAssertNil(keys?["vision-key"], "空值账户不得进表")
        XCTAssertEqual(keys?.count, 2)
    }
}