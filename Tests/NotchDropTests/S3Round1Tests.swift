import XCTest
@testable import NotchDrop

/// S3 第 1 轮 review 的参考测试。在 7bc65b7 上 5 条全部失败。
/// 只能在假主目录里跑（CFFIXED_USER_HOME 指到临时目录）：第 2 条会写 settings.json。
final class S3Round1Tests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3r1-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func services(_ mutate: (inout AppSettings) -> Void = { _ in }) throws -> AppServices {
        var s = AppSettings(); s.library_dir = root.path; mutate(&s)
        return try AppServices(settings: s)
    }
    private func add(_ v: AppServices, _ id: String, _ text: String) throws {
        try v.lib.writeNew(id: id, title: id, sourceType: "file", source: "/src/\(id)", body: Data(text.utf8))
        try v.indexer!.sweepInbox(); _ = v.indexer!.run()
    }
    private func trashOld(_ v: AppServices, _ id: String) throws {
        try add(v, id, "要保留的资料 \(id)")
        v.trash.now = { Date(timeIntervalSinceNow: -40 * 86400) }
        XCTAssertTrue(v.trash.delete(docId: id))
        v.trash.now = { Date() }
    }
    private func autoCleanOnce(_ v: AppServices) {
        v.startTrashAutoClean(); Thread.sleep(forTimeInterval: 1); v.stopTrashAutoClean()
    }

    /// 必改 1：用户设了“永不清理”，设置文件里别的字段类型写错。
    func testBrokenSettingsNeverPurges() throws {
        try XCTSkipUnless(SettingsStore.url.path.hasPrefix("/tmp/"), "only in a fake home")
        try FileManager.default.createDirectory(at: SettingsStore.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"trash_retention_days": 0, "daily_call_limit": "200"}"#.write(to: SettingsStore.url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: SettingsStore.url) }
        let loaded = SettingsStore.load()
        let v = try services { $0.trash_retention_days = loaded.trash_retention_days }
        try trashOld(v, "01KEEP")
        autoCleanOnce(v)
        XCTAssertEqual(v.trash.trashList().count, 1, "unreadable settings must not lead to permanent deletion")
    }

    /// 必改 2：第一次启用自动清理，回收站里已有的旧文件从启用日起算。
    func testFirstEnableGivesOldTrashAFreshWindow() throws {
        let v = try services()
        try trashOld(v, "01OLD")
        autoCleanOnce(v)
        XCTAssertEqual(v.trash.trashList().count, 1)
    }

    /// 必改 3：在 Finder 里删掉原文件后重投，旧索引行要清掉。
    func testFinderDeleteThenRedropLeavesNoGhost() throws {
        let v = try services()
        try add(v, "01OLD", "苹果 栽培 手册")
        var p = ""; _ = try v.index.db.stmt("SELECT path FROM documents WHERE id='01OLD'").each { p = $0.string(0) ?? "" }
        try FileManager.default.removeItem(atPath: p)
        try add(v, "01NEW", "苹果 栽培 手册")
        XCTAssertEqual(v.search.search(query: "苹果", limit: 10, offset: 0).hits.map(\.docId), ["01NEW"])
    }

    /// 必改 4：整个知识库被移走，不能悄悄建一个空库。
    func testMovedLibraryIsNotReplacedByAnEmptyOne() throws {
        do { let v = try services(); try add(v, "01A", "正文"); v.indexLock.release() }
        let moved = URL(fileURLWithPath: root.path + "-moved")
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        _ = try? services()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("library").path))
    }

    /// 应改 5：应用持有锁时，`index` 命令要退出。
    func testIndexCommandRefusesWhileTheLockIsHeld() throws {
        let v = try services()
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/NotchDrop")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "swift build first")
        let p = Process()
        p.executableURL = binary
        p.arguments = ["index"]
        p.environment = ProcessInfo.processInfo.environment.merging(["NOTCH_LIBRARY_DIR": root.path]) { _, b in b }
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        XCTAssertNotEqual(p.terminationStatus, 0)
        withExtendedLifetime(v) {}
    }
}
