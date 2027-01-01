import XCTest
@testable import NotchDrop

/// S3 (数据正确性) — 读失败分类、重建保护、目录首用。对应
/// PLAN_S2_S6.md 第 4 节的第 3、5 条，每一条都对着一个缺陷写，在
/// 63462d6（建分支时的 main）上失败。
///
/// 回收站与时间戳的测试在 S3TrashTests.swift。
///
/// 全部跑在临时目录里：知识库、索引都建在 /tmp 下，不碰
/// ~/NotchDropLibrary，也不启动应用（应用启动会触发清理）。
final class S3DataTests: XCTestCase {

    private var root: URL!
    private var lib: LibraryStore!
    private var idx: IndexStore!
    private var indexer: IndexerService!
    private var trash: TrashService!
    private var clock: Date!
    private var chmodded: [URL] = []

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3-\(UUID().uuidString)")
        lib = LibraryStore(root: root)
        // Do NOT pre-create the root: ensureDirs() only creates the six
        // directories on FIRST use, and a root that already exists takes the
        // .missing branch and creates nothing.
        guard case .created = try lib.ensureDirs() else {
            return XCTFail("expected a fresh library root")
        }
        idx = try IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
        let embCache = try EmbeddingCache(
            path: lib.indexDir.appendingPathComponent("embcache.sqlite").path)
        // No chat/embedding provider → FTS-only mode, and no network in a test.
        let gw = ModelGateway(usageStore: idx)
        let vs = ResidentVectorStore(model: idx.embeddingModel, dim: 8)
        indexer = IndexerService(store: lib, index: idx, cache: embCache,
                                 gateway: gw, vectors: vs)
        clock = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        trash = TrashService(store: lib, index: idx, vectors: vs, retentionDays: 30)
        trash.now = { self.clock }
        indexer.now = { self.clock }
    }

    override func tearDown() {
        for d in chmodded { try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                                   ofItemAtPath: d.path) }
        chmodded = []
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: helpers

    /// Write a document into inbox/ and return its id.
    @discardableResult
    private func addDoc(_ id: String, title: String, body: String) throws -> URL {
        try lib.writeNew(id: id, title: title, sourceType: "file",
                         source: "/src/\(id)", body: Data(body.utf8))
    }

    /// The path the index holds for a document. Written out longhand in six
    /// places otherwise, and `try XCTUnwrap(path).map { URL(...) }` infers
    /// T = String? and hands back a URL? — hence the helper.
    private func docPath(_ id: String) -> URL {
        var path: String?
        _ = try? idx.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, id).each { path = $0.string(0) }
        return URL(fileURLWithPath: path ?? "")
    }

    private func jobState(_ docId: String) -> String? {
        var s: String?
        _ = try? idx.db.stmt("SELECT state FROM jobs WHERE doc_id=? ORDER BY id DESC LIMIT 1")
            .bind(1, docId).each { s = $0.string(0) }
        return s
    }

    private func jobAttempts(_ docId: String) -> Int {
        var n = -1
        _ = try? idx.db.stmt("SELECT attempts FROM jobs WHERE doc_id=? ORDER BY id DESC LIMIT 1")
            .bind(1, docId).each { n = $0.int(0) }
        return n
    }

    private func trashFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: lib.trash,
                                                      includingPropertiesForKeys: nil)) ?? []
    }

    private func docCount() -> Int { idx.documentCount() }

    // MARK: item 3 — inaccessible is its own outcome

    /// 缺陷：目录不见了，读文件失败被当成「已删除」，任务完成、失败历史
    /// 被清掉，文档再也没被索引。
    ///
    /// 第 2 轮 review 应改 4 在此细化了规则：库根目录与 library/ 都可读时，
    /// 它们下面的子目录缺失（如整个月份文件夹被在 Finder 里删掉）说明是
    /// 用户删了这份文档——判「已删除」，任务正常完成，不再永远挂着；真正
    /// 「读不到」的情况（根目录或 library/ 本身缺失、权限不足、iCloud 占位
    /// 未下载）仍重挂，见 testUnreadableDirectoryIsInaccessibleNotDeleted
    /// 与 S3Round2ExtraTests 的应改 4 用例。本用例是第 1 轮「目录缺失」
    /// 缺陷的代理场景，第 2 轮把它重新定义为删除。
    func testMonthFolderDeletionUnderIntactLibraryIsDeleted() throws {
        try addDoc("fff", title: "Gone", body: "正文 戊")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        let file = docPath("fff")
        let dir = file.deletingLastPathComponent()
        try FileManager.default.removeItem(at: dir)        // the whole month folder is gone
        try idx.enqueueJob(docId: "fff", stage: "process", payload: file.path)
        let r = indexer.run(limit: 10)
        XCTAssertEqual(r.deleted, 1, "a month folder deleted under an intact library is deleted")
        XCTAssertEqual(r.inaccessible, 0)
        XCTAssertEqual(jobState("fff"), "done", "the job must complete, not requeue forever")
        XCTAssertEqual(trashFiles().count, 0)
    }

    /// 缺陷：权限不足同样被当成「已删除」。
    func testUnreadableDirectoryIsInaccessibleNotDeleted() throws {
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let file = locked.appendingPathComponent("x.md")
        try "---\nid: ggg\ntitle: Locked\n---\n正文 己\n".write(to: file, atomically: true,
                                                                encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                              ofItemAtPath: locked.path)
        chmodded.append(locked)
        try idx.enqueueJob(docId: "ggg", stage: "process", payload: file.path)
        let r = indexer.run(limit: 10)
        XCTAssertEqual(r.inaccessible, 1)
        XCTAssertEqual(r.deleted, 0)
        XCTAssertEqual(jobState("ggg"), "pending")
        XCTAssertEqual(jobAttempts("ggg"), 0)
    }

    /// 另一半：文件真的没了，任务要完成，不能一直挂着。
    func testDeletedFileCompletesTheJob() throws {
        try addDoc("hhh", title: "Deleted", body: "正文 庚")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        try FileManager.default.removeItem(at: docPath("hhh"))
        try idx.enqueueJob(docId: "hhh", stage: "process", payload: nil)
        let r = indexer.run(limit: 10)
        XCTAssertEqual(r.deleted, 1, "a genuinely missing file is deleted, not inaccessible")
        XCTAssertEqual(r.inaccessible, 0)
        XCTAssertEqual(jobState("hhh"), "done")
    }

    // MARK: item 5 — a rebuild keeps the user's data

    /// 缺陷：重建清掉 corrections 和 last_opened/hit_count，且没有任何
    /// 东西把它们写回来。
    func testRebuildKeepsCorrectionsAndCounters() throws {
        try addDoc("mmm", title: "Counted", body: "正文 癸")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        idx.recordOpen(docId: "mmm")
        idx.recordOpen(docId: "mmm")
        idx.recordCorrection(docId: "mmm", field: "title", old: "Counted", new: "改过的标题")
        let before = idx.recentCorrections(field: "title")
        var opened: Int?; var hits: Int?
        _ = try? idx.db.stmt("SELECT last_opened, hit_count FROM documents WHERE id='mmm'")
            .each { opened = $0.intOrNull(0); hits = $0.intOrNull(1) }
        let out = runRebuildIndex(lib: lib, idx: idx, indexer: indexer)
        XCTAssertNil(out.refused)
        XCTAssertEqual(out.scanned, 1)
        XCTAssertEqual(idx.recentCorrections(field: "title").count, before.count,
                       "corrections must survive the rebuild")
        var opened2: Int?; var hits2: Int?
        _ = try? idx.db.stmt("SELECT last_opened, hit_count FROM documents WHERE id='mmm'")
            .each { opened2 = $0.intOrNull(0); hits2 = $0.intOrNull(1) }
        XCTAssertEqual(opened2, opened, "last_opened must survive the rebuild")
        XCTAssertEqual(hits2, hits, "hit_count must survive the rebuild")
    }

    /// 缺陷：重建只扫 library/ 和 topics/，archive/ 里的文档行被清掉且
    /// 再也不会入队。
    func testRebuildScansArchive() throws {
        try addDoc("nnn", title: "Archived", body: "正文 子")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        let file = docPath("nnn")
        try FileManager.default.createDirectory(at: lib.archiveDir, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: file, to: lib.archiveDir.appendingPathComponent(file.lastPathComponent))
        let out = runRebuildIndex(lib: lib, idx: idx, indexer: indexer)
        XCTAssertEqual(out.scanned, 1, "archive/ must be scanned")
        XCTAssertEqual(docCount(), 1)
    }

    /// 缺陷：先清后扫，扫不到东西时索引已经空了。
    func testRebuildRefusesWhenNothingWasScanned() throws {
        try addDoc("ooo", title: "Only", body: "正文 丑")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        XCTAssertEqual(docCount(), 1)
        try FileManager.default.removeItem(at: docPath("ooo"))
        let out = runRebuildIndex(lib: lib, idx: idx, indexer: indexer)
        XCTAssertNotNil(out.refused, "an index with documents but zero scanned files must refuse")
        XCTAssertEqual(docCount(), 1, "nothing may be cleared when the rebuild refuses")
    }

    /// 验收链（PLAN 第 4 节第 2 条的完整走法）：恢复一份被判重清掉的文件
    /// → 两份都在库里 → 重建索引 → 两份仍然都在。恢复会记录 dismissed
    /// pair，重建清索引时不能把它弄丢，否则重建的判重会把恢复的文件
    /// 再清一次——用户恢复了两回，文件两回都不在。
    func testRestoredDuplicateSurvivesRebuild() throws {
        try addDoc("www", title: "W1", body: "同一份正文 巳")
        try addDoc("xxx", title: "W2", body: "同一份正文 巳")
        try indexer.sweepInbox()
        let r = indexer.run(limit: 10)
        XCTAssertEqual(r.processed, 2)
        XCTAssertEqual(docCount(), 1, "the duplicate was trashed, one row remains")
        let trashed = try XCTUnwrap(trashFiles().first)
        let tfm = try XCTUnwrap(Frontmatter.parse(try Data(contentsOf: trashed)))
        // Which of the two was trashed depends on enumeration order — read
        // it off the file instead of assuming.
        let trashedId = try XCTUnwrap(tfm.string("id"))
        let survivorId = trashedId == "www" ? "xxx" : "www"
        XCTAssertTrue(trash.restore(docId: trashedId), "restore puts the file back and re-enqueues it")
        _ = indexer.run(limit: 10)
        XCTAssertEqual(docCount(), 2, "the restored copy is indexed again — the pair is dismissed")
        XCTAssertEqual(trashFiles().count, 0)
        let survivorPath = docPath(survivorId)
        let restoredPath = docPath(trashedId)
        XCTAssertTrue(FileManager.default.fileExists(atPath: survivorPath.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: restoredPath.path),
                      "both copies are in the library")
        let out = runRebuildIndex(lib: lib, idx: idx, indexer: indexer)
        XCTAssertNil(out.refused)
        XCTAssertEqual(out.scanned, 2, "the rebuild scans both copies")
        XCTAssertEqual(docCount(), 2, "both copies stay indexed after the rebuild")
        XCTAssertTrue(FileManager.default.fileExists(atPath: survivorPath.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: restoredPath.path),
                      "the rebuild must not eat the restored copy")
        XCTAssertEqual(trashFiles().count, 0,
                       "the dismissed pair must not merge again during the rebuild")
    }

    /// 验收（PLAN 第 4 节第 5 条）：重建前后，corrections、dismissed_pairs、
    /// usage、打开和命中次数完全一致。corrections 和计数器由
    /// testRebuildKeepsCorrectionsAndCounters 看着；dismissed_pairs 和
    /// usage 此前只靠读代码确认「clearForRebuild 不删它们」——这里把
    /// 断言补上，clearForRebuild 一旦多删一张表就红。
    func testRebuildKeepsDismissedPairsAndUsage() throws {
        try addDoc("yyy", title: "Y1", body: "同一份正文 午")
        try addDoc("zzz", title: "Y2", body: "同一份正文 午")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        let trashed = try XCTUnwrap(trashFiles().first)
        let tfm = try XCTUnwrap(Frontmatter.parse(try Data(contentsOf: trashed)))
        let trashedId = try XCTUnwrap(tfm.string("id"))
        let survivorId = trashedId == "yyy" ? "zzz" : "yyy"
        XCTAssertTrue(trash.restore(docId: trashedId))
        XCTAssertTrue(idx.isDismissed(survivorId, trashedId))
        // 恢复会把文件放回 inbox 并重新入队——先跑完索引，两份都落到
        // library/ 再拍快照。不然重建的排空会顺手把这个待处理任务也
        // 索引了（那是正确行为），快照里就多出一行新文档。
        _ = indexer.run(limit: 10)
        XCTAssertEqual(docCount(), 2)
        idx.addUsage(capability: "chat", calls: 7, tokens: 210)
        idx.recordOpen(docId: survivorId)
        idx.recordOpen(docId: survivorId)
        idx.recordCorrection(docId: survivorId, field: "title", old: "旧题", new: "改过的题")

        func dump(_ sql: String) -> [String] {
            var rows: [String] = []
            _ = try? idx.db.stmt(sql).each { row in
                var cells: [String] = []
                for i in 0..<Int(row.count) { cells.append(row.string(Int32(i)) ?? "NULL") }
                rows.append(cells.joined(separator: "|"))
            }
            return rows
        }
        let dismissedBefore = dump("SELECT a, b FROM dismissed_pairs ORDER BY a, b")
        let usageBefore = dump("SELECT day, capability, calls, tokens FROM usage ORDER BY day, capability")
        let correctionsBefore = dump("SELECT doc_id, field, old, new FROM corrections ORDER BY id")
        let countersBefore = dump("SELECT id, last_opened, hit_count FROM documents ORDER BY id")
        XCTAssertEqual(dismissedBefore.count, 1, "sanity: the restored pair is on record")

        let out = runRebuildIndex(lib: lib, idx: idx, indexer: indexer)
        XCTAssertNil(out.refused)
        XCTAssertEqual(dump("SELECT a, b FROM dismissed_pairs ORDER BY a, b"), dismissedBefore,
                       "dismissed_pairs must survive the rebuild")
        XCTAssertEqual(dump("SELECT day, capability, calls, tokens FROM usage ORDER BY day, capability"),
                       usageBefore, "usage must survive the rebuild")
        XCTAssertEqual(dump("SELECT doc_id, field, old, new FROM corrections ORDER BY id"),
                       correctionsBefore, "corrections must survive the rebuild")
        XCTAssertEqual(dump("SELECT id, last_opened, hit_count FROM documents ORDER BY id"),
                       countersBefore, "open/hit counters must survive the rebuild")
    }

    // MARK: ensureDirs — first use vs. "was there, now gone"

    func testEnsureDirsDoesNotRecreateAMissingDirectory() throws {
        try FileManager.default.removeItem(at: lib.trash)
        let result = try lib.ensureDirs()
        guard case .missing(let gone) = result else {
            return XCTFail("expected .missing, got \(result)")
        }
        XCTAssertEqual(gone, ["trash"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: lib.trash.path),
                       "a directory that was there and is now gone must not be recreated")
    }

    func testEnsureDirsCreatesEverythingOnFirstUse() throws {
        let fresh = root.appendingPathComponent("freshlib")
        let store = LibraryStore(root: fresh)
        guard case .created = try store.ensureDirs() else {
            return XCTFail("expected .created on a root that does not exist")
        }
        for d in [store.inbox, store.library, store.topics, store.archiveDir,
                  store.trash, store.indexDir] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: d.path))
        }
    }
}