import Foundation

/// Owns the Python engine subprocess and the JSON-lines protocol over its stdio.
/// One request in, one or more responses out, correlated by `id`.
final class EngineClient {
    /// One engine process with its own three pipes and line buffer.
    ///
    /// Every `start()` builds a new session and the old one is closed, so a
    /// restart never reuses a file descriptor the dead process already gave
    /// back — that reuse is what raised NSFileHandleOperationException out of
    /// `Process.run()` and took the whole app down. `generation` is the
    /// session's identity token: every callback captures its own session and
    /// drops the event unless it is still the current one, so late stdout from
    /// a dying engine and its terminationHandler cannot reach the queue.
    private final class Session {
        let generation: Int
        let process: Process
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        var lineBuffer = Data()
        /// Set once stdout has been read to EOF, so the caller can tell "the
        /// process is gone" from "the process is gone AND we drained it".
        var stdoutDrained = false
        var exited = false
        var exitStatus: Int32 = 0
        var intentionalStop = false
        /// Signalled by the terminationHandler, so stopAndWait can tell a
        /// graceful exit from one that needs a kill.
        let terminated = DispatchSemaphore(value: 0)
        /// Signalled when stdout has been read to EOF. The terminationHandler
        /// waits on it before reporting the exit, so the last lines are never
        /// overtaken by the crash notice.
        let drained = DispatchSemaphore(value: 0)

        init(generation: Int, process: Process) {
            self.generation = generation
            self.process = process
        }

        func close() {
            for pipe in [stdin, stdout, stderr] {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        }
    }

    private var session: Session?
    private var nextGeneration = 0
    /// Set by stop(): the session stays referenced so its terminationHandler
    /// can still report, but nothing may be written to it again.
    private var stopped = false
    private let logURL: URL

    /// SIGPIPE's default action ends the process, so writing to an engine that
    /// has already exited would kill the app instead of reporting a failure.
    /// Ignored once per process; `send` then uses the throwing write, which
    /// turns the EPIPE into a catchable error.
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    /// 应改 5: how long the terminationHandler waits for stdout to reach EOF
    /// before reporting the exit anyway. A pipe whose writer died without
    /// closing it would otherwise hang the callback forever.
    static let exitDrainTimeout: TimeInterval = 2

    /// Called on the reader queue for each complete line the engine writes.
    var onLine: ((String) -> Void)?
    /// Called once when the engine process terminates.
    var onExit: ((Int32) -> Void)?
    /// Step S2: called (reader queue) when the engine terminates WITHOUT a
    /// matching stop() — the supervisor restarts with backoff or surfaces a
    /// retry prompt after the attempt budget is exhausted.
    var onUnexpectedExit: ((Int32) -> Void)?
    private var intentionalStop = false

    init(logURL: URL? = nil) {
        _ = Self.ignoreSIGPIPE
        self.logURL = logURL ?? FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/NotchDrop/engine.log")
    }

    /// Directory holding the Python engine (venv at .venv/).
    static func engineDir() -> URL {
        if let env = ProcessInfo.processInfo.environment["NOTCH_ENGINE_DIR"] {
            return URL(fileURLWithPath: env)
        }
        // Inside a bundle: Contents/Resources/engine
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("engine")
        if let bundled, FileManager.default.fileExists(atPath: bundled.appendingPathComponent("notch_engine").path) {
            return bundled
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("notch-drop/engine")
    }

    static func pythonBinary() -> URL {
        let venv = engineDir().appendingPathComponent(".venv/bin/python")
        if FileManager.default.isExecutableFile(atPath: venv.path) { return venv }
        // Bundled self-contained interpreter (python-build-standalone).
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("python/bin/python3")
        if let bundled, FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("notch-drop/engine/.venv/bin/python")
    }

    /// PYTHONPATH for the bundled interpreter (vendored site-packages);
    /// nil for venv-based dev setups.
    static func vendorPath() -> String? {
        let v = Bundle.main.resourceURL?.appendingPathComponent("engine/_vendor")
        if let v, FileManager.default.fileExists(atPath: v.path) { return v.path }
        return nil
    }

    func start() throws {
        let py = Self.pythonBinary()
        guard FileManager.default.isExecutableFile(atPath: py.path) else {
            throw NSError(domain: "NotchDrop", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "engine venv missing at \(py.path) — run: python3.15 -m venv engine/.venv"])
        }
        // Step S2: pre-flight the engine PACKAGE — the dev-path failure mode
        // (engine.log evidence: repeated "ModuleNotFoundError: No module
        // named 'notch_engine'") is a missing package, not a missing venv,
        // and the old code only checked the interpreter. Fail with an
        // actionable message BEFORE spawning instead of letting the process
        // die silently a millisecond after launch.
        let server = Self.engineDir().appendingPathComponent("notch_engine/server.py")
        guard FileManager.default.fileExists(atPath: server.path) else {
            throw NSError(domain: "NotchDrop", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                            "engine package missing at \(Self.engineDir().path) — dev setup: copy the repo's engine/ directory there; packaged app: reinstall"])
        }
        // Retire whatever is running before building the replacement: the old
        // pipes must be closed, or the new Process inherits dead descriptors.
        if let old = session {
            old.intentionalStop = true
            old.process.terminate()
            old.close()
            session = nil
        }
        nextGeneration += 1
        stopped = false
        let p = Process()
        p.executableURL = py
        p.arguments = ["-m", "notch_engine.server"]
        p.currentDirectoryURL = Self.engineDir()
        if let vendor = Self.vendorPath() {
            var env = ProcessInfo.processInfo.environment
            env["PYTHONPATH"] = vendor
            p.environment = env
        }
        let s = Session(generation: nextGeneration, process: p)
        p.standardInput = s.stdin
        p.standardOutput = s.stdout
        p.standardError = s.stderr

        s.stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self, let cur = self.session, cur.generation == s.generation else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil // EOF — stop the fd source
                cur.stdoutDrained = true
                cur.drained.signal()
                return
            }
            cur.lineBuffer.append(chunk)
            while let nl = cur.lineBuffer.firstIndex(of: 0x0A) {
                let line = cur.lineBuffer.subdata(in: cur.lineBuffer.startIndex..<nl)
                cur.lineBuffer.removeSubrange(cur.lineBuffer.startIndex...nl)
                if let str = String(data: line, encoding: .utf8) {
                    self.onLine?(str)
                }
            }
        }
        s.stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self, let cur = self.session, cur.generation == s.generation else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil // EOF — stop the fd source
                return
            }
            if let str = String(data: chunk, encoding: .utf8) { self.appendLog(str) }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self, let cur = self.session, cur.generation == s.generation else { return }
            cur.exited = true
            cur.exitStatus = proc.terminationStatus
            cur.terminated.signal()
            // 应改 5: the process is gone, but its last lines may still be in
            // the pipe. Firing the exit callback here used to reach the queue
            // before the result line did, so a task that had already answered
            // was marked crashed and re-run. Wait for stdout to read to EOF
            // first; the timeout is the fallback for a pipe that never closes.
            if !cur.intentionalStop && !cur.stdoutDrained {
                _ = cur.drained.wait(timeout: .now() + Self.exitDrainTimeout)
            }
            self.onExit?(proc.terminationStatus)
            // Step S2: unexpected termination (no matching stop()) → the
            // supervisor decides: backoff restart or a user retry prompt.
            if !cur.intentionalStop {
                self.onUnexpectedExit?(proc.terminationStatus)
            }
        }
        try p.run()
        session = s
        appendLog("[engine] started pid=\(p.processIdentifier)\n")
    }

    func send(_ msg: [String: Any]) throws {
        guard !stopped, let s = session else {
            throw NSError(domain: "NotchDrop", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "engine is not running"])
        }
        let data = try JSONSerialization.data(withJSONObject: msg, options: [])
        var line = data
        line.append(0x0A)
        // Throwing write: with SIGPIPE ignored this returns a catchable error
        // instead of ending the process.
        try s.stdin.fileHandleForWriting.write(contentsOf: line)
    }

    /// Whether the engine this client started is still alive.
    var isRunning: Bool { session?.process.isRunning ?? false }

    func stop() {
        guard let s = session else { return }
        s.intentionalStop = true
        stopped = true
        s.process.terminate()
        s.close()
    }

    /// Step S2 (建议并入): stop the engine on app exit. The stop signal goes
    /// first; an engine that ignores it is killed once the timeout expires.
    /// Only the process this client started is touched — the session holds it
    /// and nothing else.
    func stopAndWait(timeout: TimeInterval = 2) {
        guard let s = session else { return }
        s.intentionalStop = true
        stopped = true
        s.process.terminate()
        if s.terminated.wait(timeout: .now() + timeout) == .timedOut {
            // Process has no kill(); SIGKILL by pid is the only thing that
            // ends an engine trapping the stop signal. Only while it is
            // actually alive — a pid that already exited can be reused, and
            // the kill would land on whatever took it.
            if s.process.isRunning {
                kill(s.process.processIdentifier, SIGKILL)
            }
            _ = s.terminated.wait(timeout: .now() + timeout)
        }
        s.close()
    }

    private func appendLog(_ s: String) {
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(s.data(using: .utf8) ?? Data()); try? h.close()
        } else {
            try? s.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }
}