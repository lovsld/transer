import XCTest
@testable import NotchDrop

/// 第 1 轮 review 的补充测试——参考测试（S3Round1Tests）是评审方写的、
/// 保持原样；这里是我自己补的，每个修复至少一条，防的是「修过头」的
/// 变异：比如把保留窗口做成「永不清理」，参考测试照样绿，这条会红。
final class S3Round1ExtraTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3r1x-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func services(_ mutate: (inout AppSettings) -> Void = { _ in }) throws -> AppServices {
        var s = AppSettings(); s.library_dir = root.path; mutate(&s)
        return try AppServices(settings: s)
    }

    /// 必改 2 防变异：启用窗口走完之后，到期的旧文件仍要被永久删除——
    /// 「max(trashed_at, 启用时间)」不能退化成「从不清理」。
    func testExpiredFileIsPurgedOnceTheActivationWindowHasElapsed() throws {
        let v = try services()
        let trash = v.lib.trash
        let iso = TrashService.iso
        let url = trash.appendingPathComponent("old.md")
        try "---\nid: old\ntitle: Old\ntrashed_at: \(iso.string(from: Date().addingTimeInterval(-31 * 86400)))\n---\n正文\n"
            .write(to: url, atomically: true, encoding: .utf8)
        // 启用时间钉在 60 天前：31 天前的文件窗口早已走完。
        v.trash.setCleanActivated(Date().addingTimeInterval(-60 * 86400))
        XCTAssertEqual(v.trash.purgeExpired(), 1,
                       "a file past its window after activation must still be purged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        withExtendedLifetime(v) {}
    }

    /// 必改 2 防变异：启用戳只打一次——后续的清理传递不得把窗口往后推，
    /// 否则每天零点都在「重新启用」，文件永远等不到清理。
    func testActivationStampIsNotMovedByLaterPasses() throws {
        let v = try services()
        let first = Date().addingTimeInterval(-86400)
        v.trash.setCleanActivated(first)
        // meta 里存的是 ISO8601（秒级精度），比较用往返后的值。
        let expected = TrashService.iso.date(from: TrashService.iso.string(from: first))
        v.trash.ensureCleanActivated()
        XCTAssertEqual(v.trash.cleanActivatedAt(), expected,
                       "an existing activation stamp must never be overwritten")
        withExtendedLifetime(v) {}
    }
}