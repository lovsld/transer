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
}