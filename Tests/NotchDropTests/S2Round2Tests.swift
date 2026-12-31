import XCTest
@testable import NotchDrop

/// S2 第 2 轮 review 必改 1 的测试：写结果慢时引擎退出。
///
/// 复现路径（评审给的探针 `R2Probes.testProbeDoubleSend` / `testProbeSlowWrite`）：
/// 派发准备和结果写入共用一个串行 `io` 队列，任务在 convert 真正发出之前就标成
/// `.processing`。第 1 个结果写 2.5 秒，引擎回完第 2 个文件后退出，此时第 3 个
/// 任务已标 `.processing` 但 convert 还排在队列里；`engineCrashed` 给它记一次崩溃
/// 重试、放回 `.waiting`，重启后再派发一次，两个 `sendConvert` 都发出去。
/// 实测 `converts=1,2,3,3`，f3 的结果写了两次，任务 3 `retries=1`。
///
/// 断言的确定性来自引擎自己：每收到一个 convert 就往 `converts` 记一行 id，退出
/// 前把「我死之前收到过哪些 id」写进 `dead`。于是「这个任务的 convert 有没有到过
/// 崩溃的引擎」是引擎记下来的事实，不靠时序猜测。
final class S2Round2Tests: XCTestCase {
    private var root: URL!
    private var queues: [Queue] = []

    /// 与评审探针同一个假引擎，多了退出前的 `dead` 记录。
    /// `diesecond` 回完第 2 个文件后退出，`diesmall` 回完第 1 个文件后退出。
    static let script = """
    import json, os, sys, time
    mode = os.environ.get("NOTCH_FAKE_MODE", "ok")
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    log = open(os.path.join(root, "converts"), "a")
    dead = os.path.join(root, "dead")
    seen = []
    def out(o):
        sys.stdout.write(json.dumps(o) + "\\n"); sys.stdout.flush()
    def die():
        with open(dead, "a") as f:
            f.write(" ".join(str(i) for i in seen) + "\\n")
        os._exit(3)
    while True:
        line = sys.stdin.readline()
        if not line: break
        m = json.loads(line)
        if m["kind"] == "ping": out({"kind": "pong", "id": 0})
        if m["kind"] == "convert":
            seen.append(m["id"])
            log.write(str(m["id"]) + "\\n"); log.flush()
            n = len(open(os.path.join(root, "converts")).read().split())
            if mode == "diesecond" and n == 2:
                out({"kind": "result", "id": m["id"], "text": "ok"}); die()
            if mode == "diesmall" and n == 1:
                out({"kind": "result", "id": m["id"], "text": "ok"}); die()
            time.sleep(0.05)
            out({"kind": "result", "id": m["id"], "text": "ok"})
    """

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s2r2-\(UUID().uuidString)")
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

    /// 线程安全的结果记录：resultWriter 跑在 Queue 的 io 队列上。
    private final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func record(_ n: String) { lock.lock(); names.append(n); lock.unlock() }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return names }
    }

    private func queue(_ mode: String, writeDelay: UInt32) throws -> (Queue, Writes) {
        setenv("NOTCH_FAKE_MODE", mode, 1)
        let q = Queue(engineLogURL: root.appendingPathComponent("engine.log"))
        queues.append(q)
        let writes = Writes()
        q.resultWriter = { target, _ in
            writes.record((target as NSString).lastPathComponent)
            if target.hasSuffix("f1.txt") { usleep(writeDelay) }
            return "/dev/null"
        }
        try q.start()
        return (q, writes)
    }

    private func file(_ name: String) -> [String] {
        ((try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "")
            .split(separator: "\n").flatMap { $0.split(separator: " ").map(String.init) }
    }
    private var converts: [Int] { file("converts").compactMap { Int($0) } }
    /// 每个 dying 引擎死之前收到过的 id。
    private var dead: Set<Int> { Set(file("dead").compactMap { Int($0) }) }

    /// 等所有任务结束，不用固定 spin：状态变更走 main.async，监督器的退避走
    /// asyncAfter，睡死的主线程两个都排不空。
    @discardableResult
    private func waitDone(_ q: Queue, _ timeout: TimeInterval = 25) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if q.tasks.allSatisfy(\.finished) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return q.tasks.allSatisfy(\.finished)
    }

    /// 必改 1 的主路径：第 1 个结果写 2.5 秒，引擎回完第 2 个文件后退出。
    func testSlowResultWriteDoesNotSendTheConvertTwice() throws {
        let (q, writes) = try queue("diesecond", writeDelay: 2_500_000)
        q.enqueue(targets: (1...3).map { "/tmp/notchdrop-s2r2-none/f\($0).txt" })
        XCTAssertTrue(waitDone(q),
                      "the queue never drained: \(q.tasks.map { "\($0.state)/retries=\($0.crashRetries)" })")

        XCTAssertEqual(converts, [1, 2, 3], "each convert must reach the engine exactly once")
        XCTAssertEqual(writes.all().sorted(), ["f1.txt", "f2.txt", "f3.txt"],
                       "each result must be written exactly once")
        XCTAssertEqual(q.tasks.map(\.state), Array(repeating: Queue.TaskState.success, count: 3))
        // 重试上限没被突破；被记重试的只可能是 convert 真的发出去过的那个。
        XCTAssertTrue(q.tasks.allSatisfy { $0.crashRetries <= 1 }, "the retry cap was exceeded")
        for t in q.tasks where t.crashRetries > 0 {
            XCTAssertTrue(dead.contains(t.id) || converts.contains(t.id),
                          "task \(t.id) was charged a retry but its convert never went out")
        }
    }

    /// 同一根因的另一面：convert 还排在派发队列里时引擎就死了。这个任务没发出过，
    /// 不该记崩溃重试——记了就把唯一一次重试花在它没遇到的崩溃上，再崩一次直接失败。
    ///
    /// 时序用 `dispatchGate` 钉死：第 2 次派发进队列后停在闸口，引擎回完第 1 个文件
    /// 就退出，`engineCrashed` 在闸口还关着的时候看到任务 2 是 `.processing` 且
    /// convert 没发出。放开闸口后，那次过期的派发必须被序号挡掉，重启后的派发只发一次。
    func testUnsentTaskIsNotChargedACrashRetry() throws {
        let (q, writes) = try queue("diesmall", writeDelay: 500_000)
        let gate = DispatchSemaphore(value: 0)
        let held = Flag()
        q.dispatchGate = { seq in
            if seq == 2 { held.set(); gate.wait() }
        }
        q.enqueue(targets: (1...3).map { "/tmp/notchdrop-s2r2-none/f\($0).txt" })

        // 等闸口真的关上：任务 2 已经标成 .processing，convert 还压在派发队列里。
        let heldDeadline = Date().addingTimeInterval(10)
        while Date() < heldDeadline && !held.get() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(held.get(), "the second dispatch never reached the gate")

        // 引擎回完第 1 个文件就退出；engineCrashed 在闸口关着的时候跑完。
        let crashDeadline = Date().addingTimeInterval(10)
        while Date() < crashDeadline && q.tasks[1].state != .waiting {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(q.tasks[1].state, .waiting,
                       "the unsent task should go back to the queue, not be charged")

        // 等重启后的派发也排上了再放闸：这样过期的那次派发到达主线程时，任务
        // 已经是 .processing，只有序号判断能挡住它。早放闸的话，这条保护测不到。
        let redispatched = Date().addingTimeInterval(10)
        while Date() < redispatched
                && !(q.supervisor.phase == .running && q.tasks[1].state == .processing) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(q.tasks[1].state, .processing, "the restart never re-dispatched task 2")
        gate.signal()
        XCTAssertTrue(waitDone(q),
                      "the queue never drained: \(q.tasks.map { "\($0.state)/retries=\($0.crashRetries)" })")

        XCTAssertEqual(converts, [1, 2, 3], "each convert must reach the engine exactly once")
        XCTAssertEqual(writes.all().sorted(), ["f1.txt", "f2.txt", "f3.txt"],
                       "each result must be written exactly once")
        XCTAssertEqual(q.tasks.map(\.state), Array(repeating: Queue.TaskState.success, count: 3))
        XCTAssertEqual(q.tasks[1].crashRetries, 0,
                       "task 2 never reached a crashed engine but was charged a retry")
        XCTAssertTrue(q.tasks.allSatisfy { $0.crashRetries <= 1 }, "the retry cap was exceeded")
    }
}

/// 闸口标志：派发队列写，主线程读。
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return v }
}