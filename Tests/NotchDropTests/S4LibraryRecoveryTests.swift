import XCTest
import AppKit
@testable import NotchDrop

/// S4 A9：设置页可以改知识库位置；库被移走时失败页有出路——打开设置、
/// 选择知识库位置、新建知识库（选目录 → 写设置 → 原地重试组装）。
/// 恢复核心 LibraryRecovery 可测；NSOpenPanel 交互无法无头验证（记未验证）。
/// 全部走注入口与独立临时目录，不读写真实设置、不访问外网。
final class S4LibraryRecoveryTests: XCTestCase {
    private var dir: URL!
    private var savedShared: AppServices?

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/notchdrop-s4a9-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4a9-\(UUID().uuidString)"
        savedShared = AppServices.shared
    }

    override func tearDownWithError() throws {
        AppServices.shared = savedShared
        Keychain.injectedService = nil
        SettingsStore.injectedURL = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: 设置页改知识库位置

    func testSettingsPageLibraryDirFieldPersists() {
        let c = SettingsWindowController()
        let f = c.field(named: "library-dir")
        XCTAssertNotNil(f, "设置页必须有知识库位置字段")
        let target = dir.appendingPathComponent("mylib")
        f?.stringValue = target.path
        c.saveAll()
        XCTAssertEqual(SettingsStore.load().library_dir, target.path)
        // 清空 = 回到默认（~/NotchDropLibrary）
        f?.stringValue = ""
        c.saveAll()
        XCTAssertEqual(SettingsStore.load().library_dir, "")
    }

    // MARK: 恢复核心

    func testPointLibrarySucceedsAndSwapsShared() throws {
        let target = dir.appendingPathComponent("newlib")
        let outcome = LibraryRecovery.pointLibrary(to: target)
        XCTAssertNil(outcome.error)
        XCTAssertNotNil(outcome.services, "目录可用时组装必须成功")
        XCTAssertEqual(SettingsStore.load().library_dir, target.path, "选择要落盘")
        XCTAssertTrue(AppServices.shared != nil, "成功后 AppServices.shared 必须被换上")
        // ensureDirs 应已把库子目录建出来（.created 路径）
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }

    func testPointLibraryFailureReportsAndKeepsChoice() {
        struct Boom: Error {}
        let target = dir.appendingPathComponent("whatever")
        let outcome = LibraryRecovery.pointLibrary(to: target) { _ in throw Boom() }
        XCTAssertNil(outcome.services)
        XCTAssertNotNil(outcome.error, "组装失败必须给出可读原因")
        XCTAssertEqual(SettingsStore.load().library_dir, target.path,
                       "用户的选择先落盘，重试是幂等的")
        XCTAssertNil(AppServices.shared, "失败时不得换上半成品")
    }

    func testPointLibraryRealFailureOnUnwritableDir() throws {
        let target = dir.appendingPathComponent("restricted")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: target.path)
        let outcome = LibraryRecovery.pointLibrary(to: target)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        XCTAssertNil(outcome.services, "只读目录里建不出库子目录 → 必须失败")
        XCTAssertNotNil(outcome.error)
    }

    // MARK: 失败页的出路

    func testFailureModelExposesRecoveryActions() {
        let m = makeIndexFailureModel("test reason")
        XCTAssertNotNil(m.indexError)
        var opened = false
        var chose = false
        var created = false
        m.onOpenSettings = { opened = true }
        m.onChooseLibrary = { chose = true }
        m.onNewLibrary = { created = true }
        m.onOpenSettings?()
        m.onChooseLibrary?()
        m.onNewLibrary?()
        XCTAssertTrue(opened && chose && created, "失败页必须能触发三个出路动作")
        XCTAssertNil(m.recoveryError)
    }
}