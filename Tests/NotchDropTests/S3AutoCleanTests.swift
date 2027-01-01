import XCTest
@testable import NotchDrop

/// S3（PLAN 第 4 节第 7 条的验收走法）——自动清理的接线：
/// startTrashAutoClean 必须立刻在后台队列跑第一轮（补时间戳 + 清理），
/// 而不是只把每日零点的定时器排上。purgeExpired 和
/// backStampMissingTimestamps 本身在 S3TrashTests 里单测过；这个文件
/// 测的是生产接线真的会调用它们——一个只排定时器、不跑首轮的
/// startTrashAutoClean 能通过那些单测，却要等到下一个午夜才清掉任何
/// 东西。
///
/// 全部跑在临时目录里：知识库建在 /tmp 下，不碰 ~/NotchDropLibrary，
/// 也不启动应用界面。
final class S3AutoCleanTests: XCTestCase {

    private var root: URL!
    private var services: AppServices?

    override func setUpWithError() throws {
        // AppServices.resolveRoot 优先读 NOTCH_LIBRARY_DIR 环境变量——
        // 设了它，这个测试的临时 root 就会被绕开，测试会写到别处去。
        // 大声失败，而不是安静地污染。
        XCTAssertNil(ProcessInfo.processInfo.environment["NOTCH_LIBRARY_DIR"],
                     "NOTCH_LIBRARY_DIR would override this test's temp library root")
        root = URL(fileURLWithPath: "/tmp/notchdrop-s3clean-\(UUID().uuidString)")
        var s = AppSettings()
        s.library_dir = root.path
        services = try AppServices(settings: s)
    }

    override func tearDown() {
        services?.stopTrashAutoClean()
        services = nil
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    /// 首轮清理：过期的被永久删除、没过期的是保留、没时间戳的旧文件被
    /// 补上时间戳（保留期从今天起算，而不是从修改时间起算）。索引不动。
    func testFirstPassPurgesExpiredAndBackStamps() throws {
        let services = try XCTUnwrap(services)
        let trash = services.lib.trash
        let iso = TrashService.iso
        let now = Date()
        // 31 天前 → 过期（默认保留期 30 天，AppSettings 默认值）。
        let expired = trash.appendingPathComponent("expired.md")
        try "---\nid: exp\ntitle: Exp\ntrashed_at: \(iso.string(from: now.addingTimeInterval(-31 * 86400)))\n---\n正文\n"
            .write(to: expired, atomically: true, encoding: .utf8)
        // 刚刚 → 保留。
        let fresh = trash.appendingPathComponent("fresh.md")
        try "---\nid: fresh\ntitle: Fresh\ntrashed_at: \(iso.string(from: now))\n---\n正文\n"
            .write(to: fresh, atomically: true, encoding: .utf8)
        // 没时间戳、修改时间 60 天前 → 补时间戳，不删。
        let nostamp = trash.appendingPathComponent("nostamp.md")
        try "---\nid: nostamp\ntitle: NoStamp\n---\n正文\n"
            .write(to: nostamp, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-60 * 86400)], ofItemAtPath: nostamp.path)

        // S3 review 第 1 轮 必改 2: 首次启用自动清理时，回收站里已有的旧文件
        // 从启用日起算（max(trashed_at, 启用时间)）——「启用当天就把 31 天前
        // 的文件清掉」不再是正确行为，那条语义由
        // S3Round1Tests.testFirstEnableGivesOldTrashAFreshWindow 钉住。这里
        // 测的是到期计算与首轮接线，所以把启用时间预钉到 60 天前：31 天前的
        // 文件窗口早已走完，仍须被清掉。
        services.trash.setCleanActivated(now.addingTimeInterval(-60 * 86400))
        services.startTrashAutoClean()
        // 第一轮在后台队列异步跑。等过期文件消失——补时间戳和清理在
        // 同一轮里先后执行（runTrashPass），所以过期文件一消失，下面
        // 对补时间戳的断言就是稳定的。
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, FileManager.default.fileExists(atPath: expired.path) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path),
                       "the first pass must purge the expired file")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path),
                      "a fresh file is not expired")
        XCTAssertTrue(FileManager.default.fileExists(atPath: nostamp.path),
                      "a back-stamped file's retention window starts today")
        let fm = try XCTUnwrap(Frontmatter.parse(try Data(contentsOf: nostamp)))
        XCTAssertNotNil(fm.string("trashed_at"), "the first pass back-stamps too")
        XCTAssertEqual(services.index.documentCount(), 0, "cleanup must not touch the index")
    }

    /// 定时器不能把「距离零点的秒数」当成 uptime 的绝对值用：机器开机
    /// 早就超过那个数，deadline 永远落在过去，DispatchSource 会立刻触发，
    /// 而每次触发又用同一个过去的 deadline 重排——runTrashPass 变成死
    /// 循环，永远在扫回收站。用可观察的副作用钉住：第一轮跑完后，再丢一
    /// 个过期文件进 trash/，接下来几秒内不允许有任何清理把它吃掉——下一
    /// 次清理在零点，几小时后。
    func testNoPassRunsBetweenTheFirstPassAndMidnight() throws {
        // 离零点太近时 deadline 本来就短（生产代码兜底 1 秒），跳过，
        // 免得午夜边界抖动。
        let toMidnight = Calendar.current
            .dateComponents([.second], from: Date(),
                            to: AppServices.nextLocalMidnight(from: Date())).second ?? 0
        try XCTSkipIf(toMidnight < 300, "within five minutes of midnight")

        let services = try XCTUnwrap(services)
        let trash = services.lib.trash
        let iso = TrashService.iso
        let now = Date()
        let expired = trash.appendingPathComponent("first.md")
        try "---\nid: first\ntitle: First\ntrashed_at: \(iso.string(from: now.addingTimeInterval(-31 * 86400)))\n---\n正文\n"
            .write(to: expired, atomically: true, encoding: .utf8)

        // S3 review 第 1 轮 必改 2: 同上——「第一轮必须跑」的断言要求 31 天前
        // 的文件已到期，把启用时间预钉到 60 天前。后面 late.md 的等待断言
        // 不受影响：多跑的一轮清理会把它吃掉（它同样已到期），死循环定时器
        // 依旧会被抓住。
        services.trash.setCleanActivated(now.addingTimeInterval(-60 * 86400))
        services.startTrashAutoClean()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, FileManager.default.fileExists(atPath: expired.path) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path),
                       "the first pass must run")

        // 第一轮之后、零点之前：不该再有任何清理。带 bug 的定时器此刻正在
        // 死循环里，这个文件毫秒级就会被吃掉；修好后它要等到零点。
        let late = trash.appendingPathComponent("late.md")
        try "---\nid: late\ntitle: Late\ntrashed_at: \(iso.string(from: now.addingTimeInterval(-31 * 86400)))\n---\n正文\n"
            .write(to: late, atomically: true, encoding: .utf8)
        var purgedEarly = false
        let pollUntil = Date().addingTimeInterval(2)
        while Date() < pollUntil {
            Thread.sleep(forTimeInterval: 0.05)
            if !FileManager.default.fileExists(atPath: late.path) {
                purgedEarly = true
                break
            }
        }
        XCTAssertFalse(purgedEarly,
                       "no pass may run between the first pass and midnight — a timer that mistakes seconds-to-midnight for uptime fires at once and loops")
        XCTAssertTrue(FileManager.default.fileExists(atPath: late.path),
                      "the late file waits for the next midnight")
    }
}