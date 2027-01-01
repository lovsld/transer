import XCTest
@testable import NotchDrop

/// S3 — `rebuild-index` 命令行端到端（PLAN 第 4 节第 5 条的验收走法）：
/// 跑真实的二进制、真实的临时知识库，验收退出码、锁拒绝、先扫后清拒绝
/// 和排空循环的终止。S3DataTests 里的重建测试直接调 runRebuildIndex；
/// 这个文件测的是命令路径本身：NOTCH_LIBRARY_DIR 解析、索引锁、退出
/// 码，以及排空循环的回归——所有剩余任务都在等退避时循环空转烧 CPU。
///
/// 子进程隔离：NOTCH_LIBRARY_DIR 指向临时 root；CFFIXED_USER_HOME 把
/// homeDirectoryForCurrentUser 也折进临时目录（SettingsStore 和 Output
/// 都走它），所以子进程读不到真实设置、不发网络请求、不写真实输出。
final class S3RebuildCliTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        // Do NOT pre-create the root: ensureDirs() only creates the six
        // directories on FIRST use, and a root that already exists takes the
        // .missing branch and creates nothing.
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3cli-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: helpers

    private enum CLIError: Error { case noBinary }

    /// 与本测试目标一起构建的二进制。先找 Bundle.main（任何
    /// --scratch-path 下都成立），再退回仓库布局。找不到就抛错——
    /// 测试失败，不静默跳过（静默跳过等于悄悄丢掉这层覆盖）。
    private func binaryURL() throws -> URL {
        var candidates = [Bundle.main.bundleURL.deletingLastPathComponent()
                            .appendingPathComponent("NotchDrop")]
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/NotchDropTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
        candidates.append(repo.appendingPathComponent(".build/debug/NotchDrop"))
        for c in candidates where FileManager.default.isExecutableFile(atPath: c.path) {
            return c
        }
        throw CLIError.noBinary
    }

    /// 跑一次 CLI。超时把「排空循环空转」这类回归变成红的测试，而不是
    /// 挂死的测试套件。
    @discardableResult
    private func runCLI(_ args: [String], timeout: TimeInterval = 60,
                        file: StaticString = #filePath, line: UInt = #line) throws -> (status: Int32, out: String) {
        let bin = try binaryURL()
        let home = root.appendingPathComponent("home")
        let outd = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outd, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["NOTCH_LIBRARY_DIR"] = root.path
        env["CFFIXED_USER_HOME"] = home.path
        env["NOTCH_OUTPUT_DIR"] = outd.path
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning {
            p.terminate()
            _ = try? pipe.fileHandleForReading.readToEnd()
            p.waitUntilExit()
            XCTFail("CLI did not exit within \(timeout)s — killed (spin regression?)",
                    file: file, line: line)
            return (p.terminationStatus, "")
        }
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// 直接往 library/（重建的扫描根）写文档。ensureDirs() 建出全部
    /// 六个目录（含 .index/），子进程拿到的是完整的库骨架。
    private func writeDoc(_ id: String, title: String, body: String) throws {
        let lib = LibraryStore(root: root)
        _ = try lib.ensureDirs()
        let url = lib.library.appendingPathComponent("\(id).md")
        try "---\nid: \(id)\ntitle: \(title)\n---\n\(body)\n"
            .write(to: url, atomically: true, encoding: .utf8)
    }

    private func index() throws -> IndexStore {
        try IndexStore(path: root.appendingPathComponent(".index/index.sqlite").path)
    }

    // MARK: tests

    /// 正常路径：library/ 里两份文档，一次重建，退出码 0，两份都入了
    /// 索引、也都还在盘上。
    func testRebuildCliHappyPath() throws {
        try writeDoc("cli1", title: "C1", body: "正文 未")
        try writeDoc("cli2", title: "C2", body: "正文 申")
        let (status, out) = try runCLI(["rebuild-index"])
        XCTAssertEqual(status, 0, out)
        XCTAssertTrue(out.contains("indexed=2"), out)
        XCTAssertTrue(out.contains("processed=2"), out)
        XCTAssertTrue(out.contains("failed=0"), out)
        XCTAssertTrue(out.contains("docs=2"), out)
        let idx = try index()
        XCTAssertEqual(idx.documentCount(), 2)
        let lib = LibraryStore(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib.library.appendingPathComponent("cli1.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib.library.appendingPathComponent("cli2.md").path))
    }

    /// 先扫后清（S3 第 5 条）：索引里有文档、扫描一份文件都没有 →
    /// 拒绝重建，退出码 14，索引一行不动。
    func testRebuildCliRefusesWhenNothingScanned() throws {
        try writeDoc("cli3", title: "C3", body: "正文 酉")
        let (s1, o1) = try runCLI(["rebuild-index"])
        XCTAssertEqual(s1, 0, o1)
        // 把文件挪出扫描根（不是删掉——临时目录里删也行，挪着更便于
        // 核对「拒绝时什么都没动」）。
        let staging = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let lib = LibraryStore(root: root)
        try FileManager.default.moveItem(at: lib.library.appendingPathComponent("cli3.md"),
                                         to: staging.appendingPathComponent("cli3.md"))
        let (s2, o2) = try runCLI(["rebuild-index"])
        XCTAssertEqual(s2, 14, o2)
        XCTAssertTrue(o2.contains("refused"), o2)
        XCTAssertTrue(o2.contains("Nothing was cleared"), o2)
        let idx = try index()
        XCTAssertEqual(idx.documentCount(), 1, "the refusal must leave the index intact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent("cli3.md").path))
    }

    /// 锁拒绝（S3 第 5 条）：应用（或另一个重建）持有 .index 锁 →
    /// CLI 拒绝，退出码 13，索引不动。flock 按文件描述符算，所以本
    /// 进程里的第二个描述符就能像真实应用那样挡住子进程。
    func testRebuildCliRefusesWhenLockHeld() throws {
        try writeDoc("cli4", title: "C4", body: "正文 戌")
        let lib = LibraryStore(root: root)
        let holder = IndexLock(dir: lib.indexDir)
        XCTAssertTrue(holder.acquire(), "the test must be able to hold the lock")
        let (status, out) = try runCLI(["rebuild-index"])
        holder.release()
        XCTAssertEqual(status, 13, out)
        XCTAssertTrue(out.contains("is held"), out)
        let idx = try index()
        XCTAssertEqual(idx.documentCount(), 0, "a refused rebuild must not touch the index")
    }

    /// 排空循环的终止：两份同正文文档——第二份是重复，把它搬进回收站
    /// 失败（trash/ 不可读）→ .retry → 退避 → next_at 在未来。排空时
    /// 领不到任务的那一趟必须停下；修复前这里会无限空转（本测试的超
    /// 时把那个回归变成红的，而不是挂死的套件）。被重试的任务留在
    /// pending、next_at 在未来——没有丢，应用的调度器会到点再捡。
    func testRebuildCliDrainStopsWhenNoJobIsDue() throws {
        try writeDoc("cli5", title: "C5", body: "正文 亥")
        try writeDoc("cli6", title: "C6", body: "正文 亥")
        let lib = LibraryStore(root: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lib.trash.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lib.trash.path) }
        let (status, out) = try runCLI(["rebuild-index"], timeout: 30)
        XCTAssertEqual(status, 12, out)   // failed=1 → 退出码 12
        XCTAssertTrue(out.contains("processed=1"), out)
        XCTAssertTrue(out.contains("failed=1"), out)
        XCTAssertTrue(out.contains("docs=1"), out)
        // 重复文件没被搬走（搬失败）——两份都还在 library/，活下来的
        // 那份入了索引。哪份是重复取决于枚举顺序，所以两份都在是确定
        // 的，docs=1 也是确定的。
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib.library.appendingPathComponent("cli5.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib.library.appendingPathComponent("cli6.md").path))
        let idx = try index()
        var state: String?; var nextAt: Int?; var attempts: Int?
        _ = try? idx.db.stmt("SELECT state, next_at, attempts FROM jobs WHERE state='pending'")
            .each { state = $0.string(0); nextAt = $0.intOrNull(1); attempts = $0.int(2) }
        XCTAssertEqual(state, "pending", "the retried job stays pending")
        XCTAssertGreaterThanOrEqual(attempts ?? 0, 1)
        XCTAssertGreaterThan(nextAt ?? 0, Int(Date().timeIntervalSince1970) - 5,
                             "next_at is in the future — the job is on backoff, not lost")
    }
}