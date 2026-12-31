import XCTest
@testable import NotchDrop

/// S2: engine lifecycle. Every test here drives a REAL subprocess — the
/// review rule is that a fake restart action proves the restart policy but
/// never found the queue deadlock, so these spawn an actual process.
///
/// The engine under test is a throwaway package written into a temp directory
/// (`notch_engine/server.py` + a `.venv/bin/python` symlink), and
/// `NOTCH_ENGINE_DIR` is pointed at it for the duration of the test. The
/// script's behaviour is chosen by `NOTCH_FAKE_MODE` in its environment, so
/// one harness covers exit / hang / half-line / bad-line.
final class EngineLifecycleTests: XCTestCase {

    // MARK: harness

    /// A temp directory that looks like an engine package to EngineClient.
    private final class FakeEngine {
        let dir: URL
        private let savedEngineDir: String?

        init(mode: String) throws {
            let root = URL(fileURLWithPath: "/tmp/notchdrop-s2-\(UUID().uuidString)",
                          isDirectory: true)
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("notch_engine"), withIntermediateDirectories: true)
            let venvBin = root.appendingPathComponent(".venv/bin")
            try FileManager.default.createDirectory(at: venvBin, withIntermediateDirectories: true)
            // EngineClient probes <engineDir>/.venv/bin/python first.
            try FileManager.default.createSymbolicLink(
                at: venvBin.appendingPathComponent("python"),
                withDestinationURL: URL(fileURLWithPath: Self.python()))
            let server = root.appendingPathComponent("notch_engine/server.py")
            try Self.script.write(to: server, atomically: true, encoding: .utf8)

            self.dir = root
            self.savedEngineDir = ProcessInfo.processInfo.environment["NOTCH_ENGINE_DIR"]
            setenv("NOTCH_ENGINE_DIR", root.path, 1)
            setenv("NOTCH_FAKE_MODE", mode, 1)
        }

        /// The interpreter the real engine uses, so the fake runs the same code.
        static func python() -> String {
            for cand in ["\(NSHomeDirectory())/notch-drop/engine/.venv/bin/python",
                         "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"] {
                if FileManager.default.isExecutableFile(atPath: cand) { return cand }
            }
            return "/usr/bin/python3"
        }

        /// The script body. Modes:
        ///   exit    — die on its own after 200ms (the crash case)
        ///   ping    — answer every ping, never exit
        ///   hang    — read and never answer (the "engine stuck" case)
        ///   half    — write a partial line with no newline, then hang
        ///   bad     — one malformed line, then keep answering pings
        ///   ignoreterm — trap SIGTERM, so only a kill ends it
        static let script = """
        import json, os, sys, time
        mode = os.environ.get("NOTCH_FAKE_MODE", "ping")
        if mode == "exit":
            time.sleep(0.2)
            sys.exit(3)
        if mode == "ignoreterm":
            import signal
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            # Announce readiness: terminate() can land while the interpreter
            # is still starting, before the handler exists, and the default
            # action would end it. Never reads stdin either — closing the
            # pipes must not end it, or the test passes with no kill at all.
            sys.stdout.write(json.dumps({"kind": "ready"}) + "\\n")
            sys.stdout.flush()
            time.sleep(300)
            sys.exit(0)
        if mode == "half":
            sys.stdout.write('{\\"id\\": 1, \\"kind\\": \\"res')
            sys.stdout.flush()
            time.sleep(30)
            sys.exit(0)
        if mode == "bad":
            sys.stdout.write("not json at all\\n")
            sys.stdout.flush()
        while True:
            line = sys.stdin.readline()
            if not line:
                break
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except Exception:
                sys.stdout.write(json.dumps({"kind": "error", "id": None,
                                             "reason": "bad"}) + "\\n")
                sys.stdout.flush()
                continue
            kind = msg.get("kind")
            if kind == "ping":
                sys.stdout.write(json.dumps({"kind": "pong", "id": msg.get("id")}) + "\\n")
            elif kind == "convert":
                sys.stdout.write(json.dumps({"kind": "result", "id": msg.get("id"),
                                             "text": "ok"}) + "\\n")
            sys.stdout.flush()
        """

        func restore() {
            if let saved = savedEngineDir {
                setenv("NOTCH_ENGINE_DIR", saved, 1)
            } else {
                unsetenv("NOTCH_ENGINE_DIR")
            }
            unsetenv("NOTCH_FAKE_MODE")
        }

        /// Change the script's behaviour for the NEXT start() — the child
        /// inherits the environment when it is spawned.
        func setMode(_ mode: String) { setenv("NOTCH_FAKE_MODE", mode, 1) }
    }

    private var engine: FakeEngine?
    private var clients: [EngineClient] = []

    override func tearDown() {
        for c in clients { c.stop() }
        clients.removeAll()
        engine?.restore()
        engine = nil
        super.tearDown()
    }

    /// Start a fake engine and hand back a client wired to collect lines.
    /// `configure` runs BEFORE start(): the callbacks are read by the reader
    /// and termination queues the moment the process is up, so assigning them
    /// afterwards is a data race (TSan flagged exactly that).
    private func makeClient(mode: String, log: Bool = true,
                            configure: (EngineClient) -> Void = { _ in })
        throws -> (EngineClient, FakeEngine) {
        let fe = try FakeEngine(mode: mode)
        engine = fe
        let logURL = URL(fileURLWithPath: "/tmp/notchdrop-s2-log-\(UUID().uuidString).log")
        let c = EngineClient(logURL: logURL)
        clients.append(c)
        configure(c)
        try c.start()
        return (c, fe)
    }

    /// Wait until `body` returns true, polling without sleeping the test loop.
    private func waitUntil(_ timeout: TimeInterval = 10, _ body: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if body() { return true }
            usleep(20_000)
        }
        return body()
    }

    // MARK: tests

    /// S2 item 1: the engine dies on its own; the SAME EngineClient must be
    /// able to start again and still talk. Before the fix the three Pipes were
    /// `let` and got reused, so `p.run()` raised NSFileHandleOperationException
    /// — an Objective-C exception Swift's catch cannot trap — and took the
    /// whole process down.
    func testRestartAfterUnexpectedExitKeepsWorking() throws {
        let exited = DispatchSemaphore(value: 0)
        let pong = DispatchSemaphore(value: 0)
        let box = Box<Int32>()
        let (client, fe) = try makeClient(mode: "exit") { c in
            c.onExit = { s in box.value = s; exited.signal() }
            c.onLine = { line in
                guard let d = line.data(using: .utf8),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      o["kind"] as? String == "pong" else { return }
                pong.signal()
            }
        }
        XCTAssertEqual(exited.wait(timeout: .now() + 10), .success, "engine never exited")
        XCTAssertEqual(box.value, 3)

        // The restart itself: same client, fresh pipes, and this time the
        // engine lives — that is the whole point of restarting it.
        fe.setMode("ping")
        try client.start()

        try client.send(["id": 7, "kind": "ping"])
        XCTAssertEqual(pong.wait(timeout: .now() + 10), .success,
                       "the restarted engine did not answer")
    }

    /// S2 item 2: writing to an engine that already exited must come back as
    /// a catchable error. `FileHandle.write(_:)` raises SIGPIPE, whose default
    /// action ends the process — the app died instead of reporting a failure.
    func testSendToDeadEngineThrowsInsteadOfKillingTheProcess() throws {
        let exited = DispatchSemaphore(value: 0)
        let (client, _) = try makeClient(mode: "exit") { c in
            c.onExit = { _ in exited.signal() }
        }
        XCTAssertEqual(exited.wait(timeout: .now() + 10), .success, "engine never exited")

        XCTAssertThrowsError(try client.send(["id": 1, "kind": "ping"]),
                             "a write to a dead engine must throw, not signal")
        // Reaching this line at all is the assertion: before the fix the
        // SIGPIPE ended the process here instead of returning.
        client.stop()
    }

    /// 建议并入: the app used to exit without stopping the engine, leaving an
    /// orphan behind. A well-behaved engine ends on the stop signal alone.
    func testStopAndWaitStopsAWellBehavedEngine() throws {
        let (client, _) = try makeClient(mode: "ping")
        XCTAssertTrue(client.isRunning)
        client.stopAndWait(timeout: 2)
        XCTAssertFalse(client.isRunning, "the engine survived the stop signal")
    }

    /// An engine that traps SIGTERM must still be ended — by a kill, after the
    /// timeout — and only the one this client started.
    func testStopAndWaitKillsAnEngineThatIgnoresSIGTERM() throws {
        let ready = DispatchSemaphore(value: 0)
        let (client, _) = try makeClient(mode: "ignoreterm") { c in
            c.onLine = { line in
                if line.contains("\"ready\"") { ready.signal() }
            }
        }
        // Wait for the handler to exist: terminate() before that hits the
        // default action and the test would pass for the wrong reason.
        XCTAssertEqual(ready.wait(timeout: .now() + 10), .success,
                       "the engine never announced readiness")
        XCTAssertTrue(client.isRunning)
        client.stopAndWait(timeout: 0.5)
        XCTAssertFalse(client.isRunning,
                       "an engine that ignored SIGTERM was never killed")
    }
}