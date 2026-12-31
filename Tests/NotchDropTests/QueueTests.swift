import XCTest
@testable import NotchDrop

/// S2 items 6–8: the queue's side of the engine lifecycle.
///
/// Every test drives a REAL subprocess through the REAL EngineClient — the
/// review rule from S1 is that an injected fake proves the wiring exists but
/// never finds the deadlock, so these spawn an actual engine and let the
/// queue's own pump, supervisor and cancel path run.
///
/// The engine is a throwaway package in a temp directory; `NOTCH_FAKE_MODE`
/// picks its behaviour. Control files in the same directory let a test release
/// a blocked conversion or make the engine crash on a chosen convert.
final class QueueTests: XCTestCase {

    // MARK: harness

    private final class FakeEngine {
        let dir: URL
        private let savedEngineDir: String?

        init(mode: String) throws {
            let root = URL(fileURLWithPath: "/tmp/notchdrop-s2q-\(UUID().uuidString)",
                          isDirectory: true)
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("notch_engine"), withIntermediateDirectories: true)
            let venvBin = root.appendingPathComponent(".venv/bin")
            try FileManager.default.createDirectory(at: venvBin, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: venvBin.appendingPathComponent("python"),
                withDestinationURL: URL(fileURLWithPath: Self.python()))
            try Self.script.write(to: root.appendingPathComponent("notch_engine/server.py"),
                                  atomically: true, encoding: .utf8)
            self.dir = root
            self.savedEngineDir = ProcessInfo.processInfo.environment["NOTCH_ENGINE_DIR"]
            setenv("NOTCH_ENGINE_DIR", root.path, 1)
            setenv("NOTCH_FAKE_MODE", mode, 1)
        }

        static func python() -> String {
            for cand in ["\(NSHomeDirectory())/notch-drop/engine/.venv/bin/python",
                         "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"] {
                if FileManager.default.isExecutableFile(atPath: cand) { return cand }
            }
            return "/usr/bin/python3"
        }

        /// Modes:
        ///   ok         — every convert answers result at once
        ///   crashonce  — the FIRST convert kills the engine (exit 3), later
        ///                ones answer normally
        ///   crash2     — the first TWO converts kill the engine, later ones
        ///                answer normally
        ///   block      — convert emits progress, then waits for a `release`
        ///                file before answering
        ///   cancelwait — convert waits for a `cancel` line for its own id
        static let script = """
        import json, os, sys, threading, time
        mode = os.environ.get("NOTCH_FAKE_MODE", "ok")
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        counter = os.path.join(root, "counter")
        release = os.path.join(root, "release")
        cancels = {}

        def count():
            try:
                return int(open(counter).read())
            except Exception:
                return 0

        def out(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        def wait_cancel(mid, ev):
            deadline = time.time() + 30
            while time.time() < deadline and not ev.is_set():
                time.sleep(0.01)
            if ev.is_set():
                out({"kind": "cancelled", "id": mid})

        while True:
            line = sys.stdin.readline()
            if not line:
                break
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            kind = msg.get("kind")
            mid = msg.get("id")
            if kind == "ping":
                out({"kind": "pong", "id": mid})
            elif kind == "convert":
                if mode == "crashonce" or mode == "crash2":
                    n = count()
                    open(counter, "w").write(str(n + 1))
                    if n < (2 if mode == "crash2" else 1):
                        time.sleep(0.1)
                        sys.exit(3)
                elif mode == "block":
                    out({"kind": "progress", "id": mid, "frac": 0.5})
                    deadline = time.time() + 30
                    while time.time() < deadline and not os.path.exists(release):
                        time.sleep(0.01)
                elif mode == "cancelwait":
                    # Only the first convert waits for a cancel; later ones
                    # answer at once, so the queue can move on. The wait is on
                    # an event the main loop sets, on a thread of its own —
                    # never on stdin. A worker that reads stdin swallows the
                    # NEXT task's convert line whenever it is already in the
                    # pipe, and the queue then waits forever for a result that
                    # never comes. The real engine's workers never read stdin
                    # either; the main loop is its only reader.
                    n = count()
                    open(counter, "w").write(str(n + 1))
                    if n == 0:
                        ev = threading.Event()
                        cancels[mid] = ev
                        threading.Thread(target=wait_cancel, args=(mid, ev),
                                         daemon=True).start()
                        continue
                out({"kind": "result", "id": mid, "text": "ok-" + str(mid)})
            elif kind == "cancel":
                ev = cancels.pop(mid, None)
                if ev:
                    ev.set()
        """

        func restore() {
            if let saved = savedEngineDir { setenv("NOTCH_ENGINE_DIR", saved, 1) }
            else { unsetenv("NOTCH_ENGINE_DIR") }
            unsetenv("NOTCH_FAKE_MODE")
        }

        func setMode(_ mode: String) { setenv("NOTCH_FAKE_MODE", mode, 1) }

        func touch(_ name: String) throws {
            try "".write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    private var engine: FakeEngine?
    private var queues: [Queue] = []
    /// 必改 2: every result and every engine log line this class produces
    /// lands here. Before the fix `Queue()` used both defaults, so a test run
    /// wrote ok-N files into ~/NotchDropOut and appended to
    /// ~/Library/Logs/NotchDrop/engine.log.
    private var outDir: URL!
    private var savedOutputDir: String?

    override func setUpWithError() throws {
        outDir = URL(fileURLWithPath: "/tmp/notchdrop-s2q-out-\(UUID().uuidString)",
                     isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        savedOutputDir = ProcessInfo.processInfo.environment["NOTCH_OUTPUT_DIR"]
        setenv("NOTCH_OUTPUT_DIR", outDir.path, 1)
    }

    override func tearDown() {
        for q in queues { q.shutdown() }
        queues.removeAll()
        engine?.restore()
        engine = nil
        if let saved = savedOutputDir { setenv("NOTCH_OUTPUT_DIR", saved, 1) }
        else { unsetenv("NOTCH_OUTPUT_DIR") }
        super.tearDown()
    }

    /// A queue wired to a real fake engine, with the supervisor's scheduler
    /// running for real (the backoff delays are part of what is under test).
    /// The engine log goes into the test's temp directory — 必改 2.
    private func makeQueue(mode: String) throws -> Queue {
        let fe = try FakeEngine(mode: mode)
        engine = fe
        let q = Queue(engineLogURL: fe.dir.appendingPathComponent("engine.log"))
        queues.append(q)
        try q.start()
        return q
    }

    /// Poll on the main run loop, not with usleep: the queue's state changes
    /// arrive through DispatchQueue.main.async and the supervisor's backoff
    /// through asyncAfter, and a sleeping main thread drains neither.
    private func waitUntil(_ timeout: TimeInterval = 10, _ body: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if body() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return body()
    }

    private func state(of q: Queue, id: Int) -> Queue.TaskState? {
        q.tasks.first(where: { $0.id == id })?.state
    }

    // MARK: 必改 2 — nothing leaves the temp directory

    /// The result path is inside this test's temp output directory. Before the
    /// fix `Queue()` had no injectable engine log and the tests never set
    /// `resultWriter`, so a whole run landed in ~/NotchDropOut and
    /// ~/Library/Logs/NotchDrop/engine.log.
    func testResultsLandInTheTempOutputDir() throws {
        let q = try makeQueue(mode: "ok")
        q.enqueue(targets: ["/tmp/notchdrop-none/a.txt"])
        XCTAssertTrue(waitUntil(15) { state(of: q, id: 1) == .success },
                      "the task never completed: \(q.tasks.map { $0.state })")
        let path = try XCTUnwrap(q.lastOutput, "no output path was recorded")
        XCTAssertTrue(path.hasPrefix(outDir.path),
                      "the result went outside the temp output dir: \(path)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        // The engine log went to the temp directory too, not the user's.
        let log = try XCTUnwrap(engine?.dir.appendingPathComponent("engine.log"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path),
                      "the engine log was not written to the temp directory")
    }

    // MARK: item 6 — dispatch by id, one crash retry per task

    /// One crash is survived: the task is re-sent after the restart and
    /// completes. Before the fix the task was simply lost — `onLine` was
    /// replaced per task and nothing re-sent it once the engine came back.
    func testTaskSurvivesOneCrash() throws {
        let q = try makeQueue(mode: "crashonce")
        q.enqueue(targets: ["/tmp/a.txt"])
        XCTAssertTrue(waitUntil(15) { state(of: q, id: 1) == .success },
                      "the task never completed after its crash: \(q.tasks.map { $0.state })")
        XCTAssertEqual(q.tasks.first?.crashRetries, 1)
    }

    /// 同一文件连续崩溃 2 次 → 标记失败，下一个任务正常完成。
    func testSecondCrashFailsTheTaskAndTheQueueContinues() throws {
        let q = try makeQueue(mode: "crash2")
        q.enqueue(targets: ["/tmp/a.txt", "/tmp/b.txt"])
        XCTAssertTrue(waitUntil(20) {
            if case .failure = state(of: q, id: 1) ?? .waiting { return true }
            return false
        }, "the task never failed after its second crash")
        XCTAssertEqual(q.tasks.first?.crashRetries, 1, "more than one retry was allowed")
        XCTAssertTrue(waitUntil(15) { state(of: q, id: 2) == .success },
                      "the queue stopped after the failure")
    }

    // MARK: item 7 — engine state gates the queue

    /// A task enqueued while the engine is down stays waiting and is sent once
    /// the engine is back. Before the fix `pump()` sent into a dead engine and
    /// marked the task failed on the send error.
    func testTaskWaitsWhileTheEngineIsDownAndRunsWhenItReturns() throws {
        let q = try makeQueue(mode: "ok")
        // Kill the engine behind the queue's back.
        q.supervisor.engineExited(status: 3)
        XCTAssertEqual(q.supervisor.phase, .restarting(attempt: 1, delaySeconds: 1))
        q.enqueue(targets: ["/tmp/a.txt"])
        XCTAssertEqual(state(of: q, id: 1), .waiting,
                       "a task was sent while the engine was restarting")
        XCTAssertTrue(waitUntil(15) { state(of: q, id: 1) == .success },
                      "the task never ran after the engine came back")
    }

    /// Exhausted restarts keep the waiting tasks; the user's 重试 continues.
    func testWaitingTasksSurviveExhaustedRestartsAndResumeOnRetry() throws {
        let q = try makeQueue(mode: "ok")
        for _ in 0..<EngineSupervisor.maxRestarts { q.supervisor.engineExited(status: 3) }
        q.supervisor.engineExited(status: 3)  // one past the budget
        if case .failed = q.supervisor.phase {} else {
            XCTFail("expected .failed, got \(q.supervisor.phase)")
        }
        q.enqueue(targets: ["/tmp/a.txt"])
        XCTAssertEqual(state(of: q, id: 1), .waiting,
                       "a waiting task was failed by the exhausted restart budget")
        // 重试: fresh budget, engine back, the task runs.
        q.supervisor.userRetry()
        XCTAssertTrue(waitUntil(15) { state(of: q, id: 1) == .success },
                      "the task never ran after the user's retry")
    }

    // MARK: item 8 — cancel

    /// 五个任务，第五个在排队时被取消 → 永远不运行，前四个全部完成。
    func testCancelWhileQueuedNeverRuns() throws {
        let q = try makeQueue(mode: "ok")
        q.enqueue(targets: ["/tmp/a.txt", "/tmp/b.txt", "/tmp/c.txt", "/tmp/d.txt", "/tmp/e.txt"])
        q.cancel(id: 5)
        XCTAssertTrue(waitUntil(15) { q.tasks.filter { $0.state == .success }.count == 4 },
                      "the first four never finished: \(q.tasks.map { $0.state })")
        XCTAssertEqual(state(of: q, id: 5), .cancelled)
        XCTAssertEqual(q.remaining, 0)
        // 应改 4: the cancelled task counts as finished, so the queue reports
        // 5/5 done, not 4/5.
        XCTAssertEqual(q.completed, 5)
        XCTAssertEqual(q.progress, 1)
    }

    /// 压缩包处理到一半取消 → 回 cancelled，不再处理后面的文件。
    /// The in-flight task is cancelled through the engine and reports
    /// `cancelled` exactly once; the next task still runs.
    func testCancelInFlightReportsCancelledOnce() throws {
        let q = try makeQueue(mode: "cancelwait")
        q.enqueue(targets: ["/tmp/a.txt", "/tmp/b.txt"])
        XCTAssertTrue(waitUntil(10) { state(of: q, id: 1) == .processing },
                      "the first task never started")
        // .processing alone does not mean the engine has the task: the convert
        // is written after the settings read, so wait for the engine's own
        // record before cancelling, or the cancel overtakes the send and the
        // engine round trip is never exercised.
        XCTAssertTrue(waitUntil(10) {
            (try? String(contentsOf: engine!.dir.appendingPathComponent("counter"),
                         encoding: .utf8)) != nil
        }, "the engine never took the task")
        q.cancel(id: 1)
        XCTAssertTrue(waitUntil(10) { state(of: q, id: 1) == .cancelled },
                      "the in-flight task was never cancelled")
        XCTAssertTrue(waitUntil(15) { state(of: q, id: 2) == .success },
                      "the queue stopped after the cancellation")
        // Exactly one cancelled event for id 1 — not a second one when the
        // engine's late reply arrives.
        let cancelled = q.tasks.filter { $0.state == .cancelled }
        XCTAssertEqual(cancelled.count, 1)
    }
}
