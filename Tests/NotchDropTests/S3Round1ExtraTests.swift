import XCTest
@testable import NotchDrop

/// 第 1 轮 review 的补充测试——参考测试（S3Round1Tests）是评审方写的、
/// 保持原样；这里是我自己补的，每个修复至少一条，防的是「修过头」的
/// 变异：比如把保留窗口做成「永不清理」，参考测试照样绿，这条会红。
final class S3Round1ExtraTests: XCTestCase {
    private var root: URL!
    private var chmodded: [URL] = []
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3r1x-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws {
        for d in chmodded {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path)
        }
        chmodded = []
        try? FileManager.default.removeItem(at: root)
    }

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

    /// 必改 3 防变异：重复候选读不了（权限）时，既不能把它判成重复清掉新
    /// 文件，也不能顺手清掉它的索引行——只能重新排队。否则一次权限抖动
    /// 就会「先清行、再发现判错」。
    func testUnreadableDuplicateCandidateIsNeitherJudgedNorCleared() throws {
        let v = try services()
        try v.lib.writeNew(id: "01A", title: "01A", sourceType: "file", source: "/src/01A",
                           body: Data("苹果 栽培 手册".utf8))
        try v.indexer!.sweepInbox()
        _ = v.indexer!.run()
        var pathA = ""
        _ = try v.index.db.stmt("SELECT path FROM documents WHERE id='01A'").each { pathA = $0.string(0) ?? "" }
        XCTAssertFalse(pathA.isEmpty, "01A must be indexed first")
        let dirA = URL(fileURLWithPath: pathA).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dirA.path)
        chmodded.append(dirA)
        // 重投同样内容：候选读不了 → 重新排队，不判重、不清行。
        try v.lib.writeNew(id: "01B", title: "01B", sourceType: "file", source: "/src/01B",
                           body: Data("苹果 栽培 手册".utf8))
        try v.indexer!.sweepInbox()
        let r = v.indexer!.run()
        XCTAssertEqual(r.inaccessible, 1, "an unreadable duplicate candidate must requeue, not be judged")
        XCTAssertEqual(docCount(v), 1, "01A's row must survive — clearing needs a readable file")
        XCTAssertEqual(v.trash.trashList().count, 0, "01B must not be trashed")
        XCTAssertEqual(v.index.jobState(docId: "01B", stage: "process"), "pending",
                       "01B's job waits for the candidate to become readable")
        withExtendedLifetime(v) {}
    }

    private func docCount(_ v: AppServices) -> Int {
        var n = 0
        _ = try? v.index.db.stmt("SELECT COUNT(*) FROM documents").each { n = $0.int(0) }
        return n
    }

    /// 必改 4 防变异：库被整体移走后装配必须拒绝启动，且原因要出现在
    /// 失败屏模型上（main.swift 的泛用路径）——而不是悄悄在原路径建
    /// 一个空库。参考测试只查目录没建；这条补上「提示文字上模型」。
    func testMovedLibraryRefusesToStartAndTheNoticeReachesTheFailureModel() throws {
        let v = try services()
        try v.lib.writeNew(id: "01A", title: "01A", sourceType: "file", source: "/src/01A",
                           body: Data("正文".utf8))
        v.indexLock.release()
        let moved = URL(fileURLWithPath: root.path + "-moved4")
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        XCTAssertThrowsError(try services()) { error in
            // main.swift: 装配失败 → makeIndexFailureModel(reason) 把原因显示出来。
            let model = makeIndexFailureModel("\(error)")
            XCTAssertTrue(model.indexError?.contains(root.lastPathComponent) ?? false,
                          "the moved-library reason must reach the failure screen")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("library").path),
            "no empty library may appear at the old path")
        withExtendedLifetime(v) {}
    }

    /// 必改 4（后半）：子目录缺失不得悄悄重建，提示文字要上知识库窗口
    /// 模型——libraryDirsMissing 原本没有任何界面代码读它。
    func testMissingSubdirectoriesAreReportedOnTheModelNotSilentlyRecreated() throws {
        let v = try services()
        try FileManager.default.removeItem(at: v.lib.trash)
        v.indexLock.release()
        let v2 = try services()
        XCTAssertEqual(v2.libraryDirsMissing, ["trash"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: v2.lib.trash.path),
                       "a missing directory must not be recreated behind the user's back")
        let model = makeKnowledgeBaseModel(services: v2)
        XCTAssertTrue(model.libraryNotice?.contains("trash") ?? false,
                      "the notice must reach the KB window model")
        withExtendedLifetime(v) {}
    }
}