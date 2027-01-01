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

    /// 必改 2（评审要求自加「记录写不进去时不删」）：启用戳写不进去
    /// （meta 表写被 RAISE(ABORT) 触发器挡住，读不受影响）→ 清理轮不得删
    /// 任何文件、不得留下戳；故障解除后下一轮照常记上，窗口从再次启用日
    /// 起算——旧文件仍受保护，证明守卫是「记不上就不删」而非「永不删」。
    func testUnwritableActivationStampMeansNoDeletion() throws {
        let v = try services()   // 默认保留期 30 天
        let iso = TrashService.iso
        let now = Date()
        // 31 天前入回收站 → 已到期；戳缺失的那一轮若照跑就会把它删掉。
        let old = v.lib.trash.appendingPathComponent("old.md")
        try "---\nid: old\ntitle: Old\ntrashed_at: \(iso.string(from: now.addingTimeInterval(-31 * 86400)))\n---\n正文\n"
            .write(to: old, atomically: true, encoding: .utf8)
        try v.index.db.exec("""
            CREATE TRIGGER meta_write_blocked BEFORE INSERT ON meta
            BEGIN SELECT RAISE(ABORT, 'meta writes blocked'); END
            """)
        v.startTrashAutoClean()
        Thread.sleep(forTimeInterval: 1)
        v.stopTrashAutoClean()
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path),
                      "an unrecordable activation stamp must mean no deletion")
        XCTAssertNil(v.trash.cleanActivatedAt(), "the stamp was never recorded")
        // 解除故障：下一轮把戳记上，窗口从再次启用日起算，文件仍不到期。
        try v.index.db.exec("DROP TRIGGER meta_write_blocked")
        v.startTrashAutoClean()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, v.trash.cleanActivatedAt() == nil {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertNotNil(v.trash.cleanActivatedAt(), "the stamp must be recorded once writable again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path),
                      "the re-enabled window restarts from today — the old file is not due")
        v.stopTrashAutoClean()
    }

    /// 必改 3 防变异：损坏文件保存前留下的备份必须逐字节等于原文件；
    /// 而正常（文件健康）的保存不得产生任何新备份，否则设置窗口每保存
    /// 一次都在目录里留垃圾。
    ///
    /// 计数只认 `settings.json.corrupt-` 前缀，并在开头清场——同目录还有
    /// `known-libraries.json`（别的用例建的）和历次运行可能残留的 `.bak`，
    /// 用「非 settings.json 即备份」会把它们误算进来。
    func testCorruptBackupIsByteExactAndNormalSavesLeaveNoBackup() throws {
        let dir = SettingsStore.url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func files() -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        }
        func backupNames() -> Set<String> {
            Set(files().filter { $0.lastPathComponent.hasPrefix("settings.json.corrupt-") }
                      .map { $0.lastPathComponent })
        }
        func clear() {
            for f in files() where f.lastPathComponent.hasPrefix("settings.json") {
                try? FileManager.default.removeItem(at: f)
            }
        }
        clear()
        defer { clear() }
        // 1) 损坏 → 保存：备份存在、内容逐字节一致、新文件可正常解码。
        let broken = #"{"trash_retention_days": 0, "daily_call_limit": "200"}"#
        try broken.write(to: SettingsStore.url, atomically: true, encoding: .utf8)
        try SettingsStore.save(SettingsStore.load())
        let backups = files().filter {
            $0.lastPathComponent.hasPrefix("settings.json.corrupt-")
                && (try? Data(contentsOf: $0)) == Data(broken.utf8)
        }
        XCTAssertEqual(backups.count, 1, "the corrupt file must be kept byte-exactly, once")
        XCTAssertNoThrow(try JSONDecoder().decode(AppSettings.self,
                                                  from: Data(contentsOf: SettingsStore.url)),
                         "after the save the settings file must be decodable")
        // 2) 健康文件再保存：不得产生新备份（用前后差集，免疫残留文件）。
        let before = backupNames()
        try SettingsStore.save(SettingsStore.load())
        XCTAssertEqual(backupNames().subtracting(before).count, 0,
                       "a healthy save must not leave another backup behind")
    }

    /// 应改 4 情况一（按已删除）：在 Finder 里把整个月份文件夹删掉后重投
    /// 同一份内容。旧文档的行成了指向不存在文件的幽灵行，判重时读旧路径
    /// 报「父目录缺失」——库根与 library/ 都完好，这说明是用户删了这份
    /// 文档，应判已删除：清幽灵行、新文件正常入库。修复前这个错误被一律
    /// 判「读不到」：新任务永远 pending、幽灵行永远留在索引里、搜索一直
    /// 命中不存在的路径。
    func testReDropAfterMonthFolderDeletedIndexesNormally() throws {
        let v = try services()
        try v.lib.writeNew(id: "04A", title: "栽培手册", sourceType: "file", source: "/src/04A",
                           body: Data("同一份正文".utf8))
        try v.indexer!.sweepInbox()
        _ = v.indexer!.run(limit: 10)
        var pathA = ""
        _ = try? v.index.db.stmt("SELECT path FROM documents WHERE id='04A'")
            .each { pathA = $0.string(0) ?? "" }
        XCTAssertFalse(pathA.isEmpty, "04A must be indexed before the folder disappears")
        let monthDir = URL(fileURLWithPath: pathA).deletingLastPathComponent()
        try FileManager.default.removeItem(at: monthDir)   // 整个月份文件夹被删
        // 重投同一份内容（新 id）：判重命中幽灵行 04A，读旧路径报父目录缺失。
        try v.lib.writeNew(id: "04B", title: "栽培手册", sourceType: "file", source: "/src/04B",
                           body: Data("同一份正文".utf8))
        try v.indexer!.sweepInbox()
        let r = v.indexer!.run(limit: 10)
        XCTAssertEqual(r.processed, 1, "the re-dropped file must be processed, not requeued forever")
        XCTAssertEqual(r.inaccessible, 0)
        XCTAssertEqual(v.index.jobState(docId: "04B", stage: "process"), "done")
        XCTAssertEqual(v.index.documentCount(), 1, "the ghost row is cleared; only the new doc remains")
        var ghosts = -1
        _ = try? v.index.db.stmt("SELECT COUNT(*) FROM documents WHERE id='04A'")
            .each { ghosts = $0.int(0) }
        XCTAssertEqual(ghosts, 0, "the ghost row must not survive")
        // 索引行必须指向真实存在的文件（月份文件夹被重建）。
        var pathB = ""
        _ = try? v.index.db.stmt("SELECT path FROM documents WHERE id='04B'")
            .each { pathB = $0.string(0) ?? "" }
        XCTAssertTrue(FileManager.default.fileExists(atPath: pathB),
                      "the index row must point at a real file")
    }

    /// 应改 4 情况二（仍按读不到）：library/ 本身被删（根目录还在）。此时
    /// 「父目录缺失」不再是用户删了某份文档，而是整个库不可达——必须仍判
    /// 「读不到」：任务重挂、不花预算、索引行保留。与情况一的区别只在库
    /// 自身的完整性，判定规则不能把两种情况混为一谈。
    func testMissingLibraryFolderIsInaccessibleNotDeleted() throws {
        let v = try services()
        try v.lib.writeNew(id: "05A", title: "权限", sourceType: "file", source: "/src/05A",
                           body: Data("正文 未".utf8))
        try v.indexer!.sweepInbox()
        _ = v.indexer!.run(limit: 10)
        var pathA = ""
        _ = try? v.index.db.stmt("SELECT path FROM documents WHERE id='05A'")
            .each { pathA = $0.string(0) ?? "" }
        XCTAssertFalse(pathA.isEmpty)
        try FileManager.default.removeItem(at: v.lib.library)   // library/ 本身没了
        try v.index.enqueueJob(docId: "05A", stage: "process", payload: pathA)
        let r = v.indexer!.run(limit: 10)
        XCTAssertEqual(r.inaccessible, 1, "the whole library missing is unreadable, not deleted")
        XCTAssertEqual(r.deleted, 0)
        XCTAssertEqual(v.index.jobState(docId: "05A", stage: "process"), "pending")
        XCTAssertEqual(v.index.documentCount(), 1, "the index row must survive")
    }

    /// 应改 4 的判定规则直接钉在 readDocument 层面：根与 library/ 都可读时，
    /// 子文件夹缺失（如整月份文件夹被删）→ 已删除；根目录本身没了（如卷
    /// 被卸载），同样的「父目录缺失」错误 → 仍读不到。两个方向不能颠倒。
    func testMissingParentClassifiedByLibraryIntegrity() throws {
        let v = try services()
        // 根 + library/ 完好：子文件夹缺失 → 已删除。
        let subfolderGhost = v.lib.library.appendingPathComponent("2099/12/gone.md")
        XCTAssertThrowsError(try v.lib.readDocument(at: subfolderGhost)) { error in
            guard case LibraryStore.ReadError.notFound = error else {
                return XCTFail("a missing subfolder under an intact library is deleted, got \(error)")
            }
        }
        // 根本身没了：同样的「父目录缺失」，但含义是库不可达 → 读不到。
        let phantom = LibraryStore(root: root.appendingPathComponent("phantom-unmounted"))
        let rootGhost = phantom.library.appendingPathComponent("2099/12/gone.md")
        XCTAssertThrowsError(try phantom.readDocument(at: rootGhost)) { error in
            guard case LibraryStore.ReadError.inaccessible = error else {
                return XCTFail("a missing root is unreadable, got \(error)")
            }
        }
    }
}