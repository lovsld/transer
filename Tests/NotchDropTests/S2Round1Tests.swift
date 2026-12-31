import XCTest
@testable import NotchDrop

/// S2 第 1 轮 review 的参考测试。在 dbeb7db 上 4 条全部失败。
/// 结果走 resultWriter，不写 ~/NotchDropOut；引擎日志走 Queue 新加的
/// engineLogURL 注入，写进本测试的临时目录（必改 2）。
///
/// 第 5 条 testBigResultThenImmediateExitIsNotACrash 是应改 5 要求的
/// 「回大结果后立刻退出」覆盖：参考文件里有 dieafterresult 模式却没有
/// 测试用它，这里补上。

final class S2Round1Tests: XCTestCase {
    private var root: URL!
    private var queues: [Queue] = []

    static let script = """
    import json, os, sys, time
    mode = os.environ.get("NOTCH_FAKE_MODE", "ok")
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    log = open(os.path.join(root, "converts"), "a")
    def out(o):
        sys.stdout.write(json.dumps(o) + "\\n"); sys.stdout.flush()
    if mode == "spam":
        while True:
            out({"kind": "progress", "id": 1, "frac": 0.1})
    while True:
        line = sys.stdin.readline()
        if not line: break
        m = json.loads(line)
        if m["kind"] == "ping": out({"kind": "pong", "id": 0})
        if m["kind"] == "convert":
            log.write(str(m["id"]) + "\\n"); log.flush()
            n = len(open(os.path.join(root, "converts")).read().split())
            if mode == "dieafterresult" and n == 1:
                out({"kind": "result", "id": m["id"], "text": "x" * 3000000}); os._exit(3)
            if mode == "diesmall" and n == 1:
                out({"kind": "result", "id": m["id"], "text": "ok"}); os._exit(3)
            if mode == "cancelthencrash" and n == 1:
                sys.stdin.readline(); os._exit(3)
            out({"kind": "result", "id": m["id"], "text": "ok"})
    """

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s2r1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notch_engine"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".venv/bin"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".venv/bin/python"),
            withDestinationURL: URL(fileURLWithPath: "/opt/homebrew/bin/python3"))
        try Self.script.write(to: root.appendingPathComponent("notch_engine/server.py"),
                              atomically: true, encoding: .utf8)
        setenv("NOTCH_ENGINE_DIR", root.path, 1)
    }
    override func tearDown() { for q in queues { q.shutdown() }; queues = [] }

    private func queue(_ mode: String) throws -> Queue {
        setenv("NOTCH_FAKE_MODE", mode, 1)
        let q = Queue(engineLogURL: root.appendingPathComponent("engine.log"))
        queues.append(q)
        q.resultWriter = { _, _ in "/dev/null" }
        try q.start()
        return q
    }
    private func spin(_ s: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
    private func converts() -> String {
        ((try? String(contentsOf: root.appendingPathComponent("converts"), encoding: .utf8)) ?? "")
            .split(separator: "\n").joined(separator: ",")
    }

    /// Engine died, the exit notice has not reached the main thread yet.
    /// 必改 1：引擎空闲时死掉，退出通知还没到主线程，这时拖入 5 个文件。
    func testDropOntoDeadEngineKeepsTheQueue() throws {
        let q = try queue("ok")
        spin(0.3)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-9", "-P", "\(getpid())", "-f", "notch_engine.server"]
        try p.run()
        while p.isRunning { usleep(10_000) }     // 不跑 run loop：主线程保持忙
        usleep(300_000)
        q.enqueue(targets: (1...5).map { "/tmp/notchdrop-none/f\($0).txt" })
        spin(4)
        XCTAssertEqual(q.tasks.map(\.state), Array(repeating: .success, count: 5))
    }

    /// 必改 1：引擎回完结果就退出，写结果花了一点时间。
    func testSlowWriterThenEngineExitKeepsTheQueue() throws {
        let q = try queue("diesmall")
        q.resultWriter = { _, _ in usleep(500_000); return "/dev/null" }
        q.enqueue(targets: (1...5).map { "/tmp/notchdrop-none/f\($0).txt" })
        spin(8)
        XCTAssertEqual(q.tasks.map(\.state), Array(repeating: .success, count: 5),
                       "converts=\(converts()) phase=\(q.supervisor.phase)")
    }

    /// 应改 3：已取消的任务，引擎在回 cancelled 之前崩溃。
    func testCancelThenCrashStaysCancelled() throws {
        let q = try queue("cancelthencrash")
        q.enqueue(targets: ["/tmp/notchdrop-none/a.txt"])
        spin(0.5); q.cancel(id: 1); spin(4)
        XCTAssertEqual(q.tasks[0].state, .cancelled)
        XCTAssertEqual(converts(), "1", "a cancelled task must not be sent again")
    }

    /// 应改 4：取消的任务算已结束。
    func testCancelledCountsAsFinished() throws {
        let q = try queue("ok")
        q.enqueue(targets: ["/tmp/notchdrop-none/a.txt", "/tmp/notchdrop-none/b.txt"]); q.cancel(id: 2); spin(2)
        XCTAssertEqual(q.completed, 2)
        XCTAssertEqual(q.progress, 1)
    }

    /// 应改 5：引擎回一个 3 MB 的结果后立刻退出。退出回调必须等 stdout 读到
    /// EOF 才发，否则结果行还在管道里，崩溃处理先跑，任务被记一次崩溃重试。
    func testBigResultThenImmediateExitIsNotACrash() throws {
        let q = try queue("dieafterresult")
        q.enqueue(targets: ["/tmp/notchdrop-none/big.txt"])
        spin(4)
        XCTAssertEqual(q.tasks[0].state, .success, "the big result was lost to the exit race")
        XCTAssertEqual(q.tasks[0].crashRetries, 0,
                       "the exit callback overtook the result line")
    }
}