import XCTest
@testable import NotchDrop

/// S3 (数据正确性) — 回收站与时间戳。对应 PLAN_S2_S6.md 第 4 节的第 1、2、
/// 4、6、7 条，每一条都对着一个缺陷写，在 63462d6（建分支时的 main）上失败。
///
/// 全部跑在临时目录里：知识库、索引、回收站都建在 /tmp 下，不碰
/// ~/NotchDropLibrary，也不启动应用（应用启动会触发清理）。
final class S3TrashTests: XCTestCase {

    private var root: URL!
    private var lib: LibraryStore!
    private var idx: IndexStore!
    private var indexer: IndexerService!
    private var trash: TrashService!
    private var clock: Date!
    private var chmodded: [URL] = []

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3trash-\(UUID().uuidString)")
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
        // No chat/embedding provider → FTS-only mode. The dedup path does not
        // need enrichment, and no provider means no network in a test.
        let gw = ModelGateway(usageStore: idx)
        let vs = ResidentVectorStore(model: idx.embeddingModel, dim: 8)
        indexer = IndexerService(store: lib, index: idx, cache: embCache,
                                 gateway: gw, vectors: vs)
        // Whole seconds. ISO8601DateFormatter stores no fractional part, so a
        // sub-second clock makes the stored timestamp land a hair BELOW the
        // cutoff and the "exactly 30 days" file gets purged instead of kept.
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

    /// The path the index holds for a document.
    private func docPath(_ id: String) -> URL {
        var path: String?
        _ = try? idx.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, id).each { path = $0.string(0) }
        return URL(fileURLWithPath: path ?? "")
    }

    private func trashFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: lib.trash,
                                                      includingPropertiesForKeys: nil)) ?? []
    }

    private func frontmatter(of url: URL) -> Frontmatter? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return Frontmatter.parse(data)
    }

    private func docCount() -> Int { idx.documentCount() }

    // MARK: item 1 — one entry point writes both trash fields

    /// 缺陷：判重路径把重复文件搬进 trash/ 时两个字段都不写，于是
    /// trashList() 报空来源、purgeExpired() 按修改时间算龄。
    func testDedupPathStampsBothTrashFields() throws {
        try addDoc("aaa", title: "First", body: "同一份正文 甲")
        try addDoc("bbb", title: "Second", body: "同一份正文 甲")
        try indexer.sweepInbox()
        let r = indexer.run(limit: 10)
        XCTAssertEqual(r.processed, 2)
        let trashed = trashFiles()
        XCTAssertEqual(trashed.count, 1, "exactly one duplicate should be in the trash")
        let fm = try XCTUnwrap(frontmatter(of: trashed[0]))
        XCTAssertFalse(fm.string("trashed_from").map(\.isEmpty) ?? true,
                       "trashed_from must record where the duplicate came from")
        XCTAssertEqual(fm.string("trashed_at"), TrashService.iso.string(from: clock),
                       "trashed_at must be the clock's value, not Date()")
    }

    /// 缺陷：恢复后两个字段留在文件上，文档看起来还在回收站里。
    func testRestoreClearsBothTrashFields() throws {
        try addDoc("ccc", title: "Keep", body: "正文 丙")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        let indexed = docPath("ccc")
        XCTAssertTrue(trash.delete(docId: "ccc"))
        let trashed = try XCTUnwrap(trashFiles().first)
        let inTrash = try XCTUnwrap(frontmatter(of: trashed))
        XCTAssertNotNil(inTrash.string("trashed_at"))
        XCTAssertEqual(inTrash.string("trashed_from"), indexed.path)
        XCTAssertTrue(trash.restore(docId: "ccc"))
        let after = try XCTUnwrap(frontmatter(of: indexed))
        XCTAssertNil(after.string("trashed_from"), "trashed_from must not survive the restore")
        XCTAssertNil(after.string("trashed_at"), "trashed_at must not survive the restore")
        XCTAssertEqual(trashFiles().count, 0)
    }

    // MARK: item 2 — the original must still be there

    /// 缺陷：判重只看索引行。用户在 Finder 里删掉原文件、再把同样内容放
    /// 回来，新文件被当成重复清掉，库里什么都没有了。
    func testDedupIsSkippedWhenTheOriginalIsGone() throws {
        try addDoc("ddd", title: "Original", body: "正文 丁")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        XCTAssertEqual(docCount(), 1)
        let original = docPath("ddd")
        try FileManager.default.removeItem(at: original)   // gone from disk, row remains
        try addDoc("eee", title: "SameBody", body: "正文 丁")
        try indexer.sweepInbox()
        let r = indexer.run(limit: 10)
        XCTAssertEqual(r.processed, 1)
        // S3 review 第 1 轮 必改 3：重投的重复文档现在会把「原文件已没了」
        // 的旧索引行一并清掉，而不是只跳过判重——docCount 是 1（只剩新
        // 文件）。只跳判重的话新文件进来了，幽灵行还在污染搜索结果。
        XCTAssertEqual(docCount(), 1, "the new file is indexed and the ghost row is cleared")
        XCTAssertEqual(trashFiles().count, 0, "nothing should be in the trash")
    }

    // MARK: item 4 — a restored duplicate counts as "keep both"

    /// 缺陷：恢复一份重复文件后，下一次判重又把它清掉。
    func testRestoreRecordsTheDismissedPair() throws {
        try addDoc("iii", title: "Survivor", body: "正文 辛")
        try addDoc("jjj", title: "Duplicate", body: "正文 辛")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        XCTAssertEqual(docCount(), 1)
        XCTAssertTrue(trash.restore(docId: "jjj"))
        XCTAssertTrue(idx.isDismissed("iii", "jjj"),
                      "restoring one half of a pair must dismiss the pair")
        XCTAssertTrue(idx.isDismissed("jjj", "iii"), "the pair is order-insensitive")
    }

    /// 判重时跳过已记录的组合。
    func testDismissedPairIsNeverADuplicateAgain() throws {
        try addDoc("kkk", title: "A", body: "正文 壬")
        try addDoc("lll", title: "B", body: "正文 壬")
        try indexer.sweepInbox()
        _ = indexer.run(limit: 10)
        XCTAssertTrue(trash.restore(docId: "lll"))
        // Both files are back on disk with the same body. Re-indexing must
        // not merge them again.
        try idx.enqueueJob(docId: "kkk", stage: "process", payload: nil)
        try idx.enqueueJob(docId: "lll", stage: "process", payload: nil)
        _ = indexer.run(limit: 10)
        XCTAssertEqual(docCount(), 2, "a dismissed pair must never merge again")
        XCTAssertEqual(trashFiles().count, 0)
    }

    // MARK: item 6 — old files are back-stamped, not deleted on their mtime

    /// 缺陷：回收站里没有时间戳的旧文件按修改时间算龄，自动清理一开就把
    /// 一个 60 天前的文件永久删掉。
    func testOldTrashFileIsBackStampedNotPurged() throws {
        let old = clock.addingTimeInterval(-60 * 86400)
        let url = lib.trash.appendingPathComponent("old-doc.md")
        try "---\nid: ppp\ntitle: Old\n---\n正文 寅\n".write(to: url, atomically: true,
                                                             encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        XCTAssertEqual(trash.backStampMissingTimestamps(), 1)
        let fm = try XCTUnwrap(frontmatter(of: url))
        XCTAssertEqual(fm.string("trashed_at"), TrashService.iso.string(from: clock),
                       "the retention window starts on the day it was back-stamped")
        XCTAssertEqual(trash.purgeExpired(), 0, "a back-stamped file is not yet due")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: item 7 — the retention boundaries

    /// 29 天留、30 天整留、31 天删、未来时间戳留、设为 0 全留。
    func testPurgeBoundaries() throws {
        func put(_ id: String, daysAgo: Double) throws -> URL {
            let url = lib.trash.appendingPathComponent("\(id).md")
            let at = TrashService.iso.string(from: clock.addingTimeInterval(-daysAgo * 86400))
            try "---\nid: \(id)\ntrashed_at: \(at)\n---\n正文\n".write(to: url, atomically: true,
                                                                       encoding: .utf8)
            return url
        }
        let d29 = try put("q29", daysAgo: 29)
        let d30 = try put("q30", daysAgo: 30)
        let d31 = try put("q31", daysAgo: 31)
        let future = try put("qfuture", daysAgo: -10)
        XCTAssertEqual(trash.purgeExpired(), 1, "only the 31-day file is due")
        XCTAssertTrue(FileManager.default.fileExists(atPath: d29.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: d30.path),
                      "exactly 30 days is not yet expired")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d31.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: future.path),
                      "a future timestamp is not yet due")
        trash.retentionDays = 0
        XCTAssertEqual(trash.purgeExpired(), 0, "0 days means never clean")
        XCTAssertTrue(FileManager.default.fileExists(atPath: d29.path))
    }

    /// 永久删除前再确认文件确实在当前知识库的 trash/ 里。
    ///
    /// Tested through the `purgeExpired(candidates:)` seam: the daily pass
    /// enumerates trash/, so every candidate it produces is inside trash/ by
    /// construction and the guard is unobservable from there. Handing the
    /// purge a candidate from OUTSIDE trash/ is the only way to make removing
    /// the guard turn this red.
    func testPurgeNeverDeletesOutsideTrash() throws {
        XCTAssertTrue(trash.isInsideTrash(lib.trash.appendingPathComponent("a.md").path))
        XCTAssertFalse(trash.isInsideTrash(lib.library.appendingPathComponent("a.md").path),
                       "a path outside trash/ must never be purged")
        XCTAssertFalse(trash.isInsideTrash("/tmp/somewhere-else.md"))

        let outside = lib.library.appendingPathComponent("precious.md")
        let at = TrashService.iso.string(from: clock.addingTimeInterval(-90 * 86400))
        try "---\nid: out\ntitle: Outside\ntrashed_at: \(at)\n---\n正文\n"
            .write(to: outside, atomically: true, encoding: .utf8)
        let outsideFM = try XCTUnwrap(Frontmatter.parse(Data(contentsOf: outside)))
        let purged = trash.purgeExpired(candidates: [(outside, outsideFM)])
        XCTAssertEqual(purged, 0, "a candidate outside trash/ must not be purged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    /// 回收站里解析不了 frontmatter 的文件不自动删除。
    func testUnparseableTrashFileIsNeverPurged() throws {
        let url = lib.trash.appendingPathComponent("broken.md")
        try "没有 frontmatter 的正文\n".write(to: url, atomically: true, encoding: .utf8)
        clock = clock.addingTimeInterval(-365 * 86400)
        XCTAssertEqual(trash.purgeExpired(), 0, "an unparseable file is never auto-deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// 缺陷：purgeExpired 在没有 trashed_at 时退回文件的修改时间。回收站里
    /// 一个能解析、但没有时间戳、修改时间在 60 天前的文件，自动清理一开就被
    /// 永久删掉——补时间戳那一步失败或还没跑时就是这样。
    func testMissingTimestampFallsBackToNothingNotMtime() throws {
        let url = lib.trash.appendingPathComponent("no-stamp.md")
        try "---\nid: nostamp\ntitle: NoStamp\n---\n正文\n"
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: clock.addingTimeInterval(-60 * 86400)], ofItemAtPath: url.path)
        XCTAssertEqual(trash.purgeExpired(), 0,
                       "no trashed_at means not due — never the modification time")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// trash/ 读不了（权限、挂载问题）时，补时间戳和清理都必须是空转：
    /// 数不出文件就不动任何文件，更不能因为「看起来该删」就删。恢复
    /// 权限后文件原样都在、也没被补过时间戳。
    func testUnreadableTrashDirectoryPurgesNothing() throws {
        let expired = lib.trash.appendingPathComponent("expired.md")
        let at = TrashService.iso.string(from: clock.addingTimeInterval(-31 * 86400))
        try "---\nid: exp\ntitle: Exp\ntrashed_at: \(at)\n---\n正文\n"
            .write(to: expired, atomically: true, encoding: .utf8)
        let nostamp = lib.trash.appendingPathComponent("nostamp.md")
        try "---\nid: nostamp\ntitle: NoStamp\n---\n正文\n"
            .write(to: nostamp, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: clock.addingTimeInterval(-60 * 86400)], ofItemAtPath: nostamp.path)

        chmodded.append(lib.trash)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lib.trash.path)
        XCTAssertEqual(trash.backStampMissingTimestamps(), 0,
                       "an unreadable trash/ has no files to stamp")
        XCTAssertEqual(trash.purgeExpired(), 0,
                       "an unreadable trash/ purges nothing")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lib.trash.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expired.path),
                      "the expired file survived — nothing was purged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: nostamp.path))
        let fm = try XCTUnwrap(frontmatter(of: nostamp))
        XCTAssertNil(fm.string("trashed_at"),
                     "the no-stamp file was not stamped while the directory was unreadable")
        XCTAssertEqual(docCount(), 0, "cleanup must not touch the index")
    }
}