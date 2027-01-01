import XCTest
@testable import NotchDrop

/// S3 第 2 轮 review 的补充测试——评审要求在参考测试之外追加的断言，
/// 以及应改 4 要求的两种情况。只能在假主目录里跑
/// （CFFIXED_USER_HOME 指到临时目录）。
final class S3Round2ExtraTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        try XCTSkipUnless(SettingsStore.url.path.hasPrefix("/tmp/"), "only in a fake home")
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3r2x-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        for suffix in ["-moved-r2", "-moved-r2b"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: root.path + suffix))
        }
    }

    private func services(_ mutate: (inout AppSettings) -> Void = { _ in }) throws -> AppServices {
        var s = AppSettings(); s.library_dir = root.path; mutate(&s)
        return try AppServices(settings: s)
    }

    /// 必改 1（追加断言，评审原话「另加一条断言转换结果落在了输出目录」）：
    /// 库被移走后离线写入拒绝重建旧路径，转换结果回退到输出目录，不丢。
    func testMovedLibraryOfflineWriteFallsBackToOutputFolder() throws {
        do { let v = try services(); v.indexLock.release() }
        let moved = URL(fileURLWithPath: root.path + "-moved-r2")
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        XCTAssertThrowsError(try services())
        let offline = LibraryStore(root: root)
        let write = NotchController.offlineResultWriter(lib: offline, outputMode: "library")
        // 唯一文件名：Output.write 对重名会编号，连跑时不能钉死名字。
        let stem = "fallback-\(UUID().uuidString.prefix(8))"
        let path = try write("/tmp/notchdrop-none/\(stem).txt", "回退正文")
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertEqual(path, Output.folder.appendingPathComponent(stem + ".md").path,
                       "the result must land in the output folder")
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8),
                       "回退正文")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path),
                       "the fallback must not recreate the moved library's old path")
    }
}