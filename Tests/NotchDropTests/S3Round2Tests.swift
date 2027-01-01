import XCTest
@testable import NotchDrop

/// S3 第 2 轮 review 的参考测试。在 d40c96a 上 3 条全部失败。
/// 只能在假主目录里跑（CFFIXED_USER_HOME 指到临时目录）。
final class S3Round2Tests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        try XCTSkipUnless(SettingsStore.url.path.hasPrefix("/tmp/"), "only in a fake home")
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3r2-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { if let root { try? FileManager.default.removeItem(at: root) } }

    private func services(_ mutate: (inout AppSettings) -> Void = { _ in }) throws -> AppServices {
        var s = AppSettings(); s.library_dir = root.path; mutate(&s)
        return try AppServices(settings: s)
    }
    private func add(_ v: AppServices, _ id: String, _ text: String) throws {
        try v.lib.writeNew(id: id, title: id, sourceType: "file", source: "/src/\(id)", body: Data(text.utf8))
        try v.indexer!.sweepInbox(); _ = v.indexer!.run()
    }

    /// 必改 1：库被移走后，拖入一个文件不能把原路径重新建出来。
    func testDropAfterMoveDoesNotRecreateTheLibrary() throws {
        do { let v = try services(); try add(v, "01A", "正文"); v.indexLock.release() }
        let moved = URL(fileURLWithPath: root.path + "-moved")
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        XCTAssertThrowsError(try services())
        // 主程序装配失败后走的就是这条离线写入
        let offline = LibraryStore(root: root)
        _ = try? offline.ensureDirs()
        let write = NotchController.offlineResultWriter(lib: offline, outputMode: "library")
        _ = try? write("/tmp/notchdrop-none/x.txt", "新内容")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path),
                       "the drop recreated the moved library's old path")
        XCTAssertThrowsError(try services(), "the next launch must still report the move")
    }

    /// 必改 2：天数为 0（永不清理）期间不算“启用”。
    func testDisabledRetentionDoesNotStartTheWindow() throws {
        let v = try services { $0.trash_retention_days = 0 }
        v.startTrashAutoClean(); Thread.sleep(forTimeInterval: 1); v.stopTrashAutoClean()
        XCTAssertNil(v.trash.cleanActivatedAt(), "auto-clean was never enabled")
    }

    /// 必改 3：设置文件损坏时保存，原文件要有备份。
    func testSavingOverACorruptSettingsFileKeepsACopy() throws {
        let dir = SettingsStore.url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let broken = #"{"trash_retention_days": 0, "daily_call_limit": "200"}"#
        try broken.write(to: SettingsStore.url, atomically: true, encoding: .utf8)
        defer {
            for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasPrefix("settings.json") { try? FileManager.default.removeItem(at: f) }
        }
        try SettingsStore.save(SettingsStore.load())   // 设置窗口的“保存”就是这两步
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { (try? String(contentsOf: $0, encoding: .utf8)) == broken }
        XCTAssertFalse(kept.isEmpty, "the user's settings were overwritten with defaults")
    }
}
