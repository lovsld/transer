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
        /// S2 round 2 必改 2: every mutable field below is touched from more
        /// than one thread — the main thread writes them in start()/stop(),
        /// the stdout reader, the stderr reader and the terminationHandler all
        /// read them. They are guarded by stateLock; nothing reads them
        /// directly.
        private let stateLock = NSLock()
        private var lineBuffer = Data()
        /// Set once stdout has been read to EOF, so the caller can tell "the
        /// process is gone" from "the process is gone AND we drained it".
        private var stdoutDrained = false
        private var exited = false
        private var exitStatus: Int32 = 0
        private var intentionalStop = false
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

        // MARK: guarded state

        func markDrained() {
            stateLock.lock(); stdoutDrained = true; stateLock.unlock()
        }
        func markExited(_ status: Int32) {
            stateLock.lock(); exited = true; exitStatus = status; stateLock.unlock()
        }
        func setIntentionalStop() {
            stateLock.lock(); intentionalStop = true; stateLock.unlock()
        }
        var isIntentionalStop: Bool {
            stateLock.lock(); defer { stateLock.unlock() }; return intentionalStop
        }
        var isDrained: Bool {
            stateLock.lock(); defer { stateLock.unlock() }; return stdoutDrained
        }

        /// Append a stdout chunk and return every complete line in it. The
        /// buffer is only ever written by the stdout reader, but the lock keeps
        /// it honest against the terminationHandler's reads of its siblings.
        func append(_ chunk: Data) -> [Data] {
            stateLock.lock()
            lineBuffer.append(chunk)
            var lines: [Data] = []
            while let nl = lineBuffer.firstIndex(of: 0x0A) {
                lines.append(lineBuffer.subdata(in: lineBuffer.startIndex..<nl))
                lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            }
            stateLock.unlock()
            return lines
        }

        func close() {
            for pipe in [stdin, stdout, stderr] {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        }
    }

    /// S2 round 2 必改 2: guards `session`, `nextGeneration` and `stopped`.
    /// The main thread writes all three in start()/stop(); the three callback
    /// threads and `send`/`isRunning` read them.
    private let lock = NSLock()
    private var session: Session?
    private var nextGeneration = 0
    /// Set by stop(): the session stays referenced so its terminationHandler
    /// can still report, but nothing may be written to it again.
    private var stopped = false
    private let logURL: URL

    // MARK: guarded accessors

    private func currentSession() -> Session? {
        lock.lock(); defer { lock.unlock() }; return session
    }
    private func isCurrent(_ s: Session) -> Bool {
        lock.lock(); defer { lock.unlock() }; return session === s
    }
    private func isStopped() -> Bool {
        lock.lock(); defer { lock.unlock() }; return stopped
    }
    private func setSession(_ s: Session?) {
        lock.lock(); session = s; lock.unlock()
    }
    private func setStopped(_ v: Bool) {
        lock.lock(); stopped = v; lock.unlock()
    }
    /// Bump the generation and clear the stop flag in one critical section, so
    /// a callback cannot see the new generation against the old stop flag.
    private func beginGeneration() -> Int {
        lock.lock(); defer { lock.unlock() }
        nextGeneration += 1
        stopped = false
        return nextGeneration
    }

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

    /// S4 B4/B5: the engine's environment, in one testable place — the dev
    /// path and the packaged path both go through start(), so both get it.
    /// - B4: launched from Finder, PATH is launchd's default and holds no
    ///   Homebrew directories, so `shutil.which` misses external tools
    ///   (whisper-cli & co). Append the two conventional directories,
    ///   keeping every existing entry and its order; never duplicate.
    /// - B5: PYTHONDONTWRITEBYTECODE=1 — Python must not write __pycache__
    ///   into the bundle (measured: the previous cached interpreter had
    ///   accumulated 9M of .pyc files; bundle writes also dirty the
    ///   ad-hoc signature).
    /// - vendor != nil (packaged): PYTHONPATH points at the vendored
    ///   site-packages; nil (dev venv): leave PYTHONPATH alone, as before.
    /// S4 B6: the API keys the engine should use, handed to it over STDIN
    /// at startup. The engine's old path shelled out to `security
    /// find-generic-password` per lookup — the ad-hoc signature changes
    /// with every build, so that child process can raise an authorization
    /// dialog or time out after 5 s and be treated as "no key". The app
    /// reads its OWN keychain entries (SecItemCopyMatching from the
    /// creator app — no dialog) and sends the values on the stdin pipe:
    /// never in argv, never in the environment, never in logs. Empty
    /// accounts are omitted; nil when there is nothing to deliver (the
    /// engine then falls back to the `security` CLI, dev path unchanged).
    static let keychainKeyAccounts = ["vision-key", "transcribe-key", "summary-key",
                                      "chat-key", "embedding-key"]

    static func engineKeys() -> [String: String]? {
        var keys: [String: String] = [:]
        for account in keychainKeyAccounts {
            if let v = Keychain.get(account), !v.isEmpty { keys[account] = v }
        }
        return keys.isEmpty ? nil : keys
    }

    static func engineEnvironment(existing: [String: String], vendor: String?) -> [String: String] {
        var env = existing
        var parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in ["/opt/homebrew/bin", "/usr/local/bin"] where !parts.contains(dir) {
            parts.append(dir)
        }
        env["PATH"] = parts.joined(separator: ":")
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        if let vendor { env["PYTHONPATH"] = vendor }
        return env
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
        if let old = currentSession() {
            old.setIntentionalStop()
            old.process.terminate()
            old.close()
            setSession(nil)
        }
        let generation = beginGeneration()
        let p = Process()
        p.executableURL = py
        p.arguments = ["-m", "notch_engine.server"]
        p.currentDirectoryURL = Self.engineDir()
        // S4 B4/B5: PATH gains the conventional tool directories and
        // PYTHONDONTWRITEBYTECODE is set — on BOTH paths (the old code only
        // touched the environment when a vendor directory existed).
        p.environment = Self.engineEnvironment(existing: ProcessInfo.processInfo.environment,
                                               vendor: Self.vendorPath())
        let s = Session(generation: generation, process: p)
        p.standardInput = s.stdin
        p.standardOutput = s.stdout
        p.standardError = s.stderr

        s.stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self, self.isCurrent(s) else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil // EOF — stop the fd source
                s.markDrained()
                s.drained.signal()
                return
            }
            for line in s.append(chunk) {
                if let str = String(data: line, encoding: .utf8) {
                    self.onLine?(str)
                }
            }
        }
        s.stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self, self.isCurrent(s) else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil // EOF — stop the fd source
                return
            }
            if let str = String(data: chunk, encoding: .utf8) { self.appendLog(str) }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self, self.isCurrent(s) else { return }
            s.markExited(proc.terminationStatus)
            s.terminated.signal()
            // 应改 5: the process is gone, but its last lines may still be in
            // the pipe. Firing the exit callback here used to reach the queue
            // before the result line did, so a task that had already answered
            // was marked crashed and re-run. Wait for stdout to read to EOF
            // first; the timeout is the fallback for a pipe that never closes.
            //
            // S2 round 2 必改 2: the wait must happen WITHOUT the session lock
            // held. The reader thread needs that lock to set stdoutDrained, so
            // holding it here would deadlock the drain this wait is waiting
            // for. Each read takes the lock and releases it.
            if !s.isIntentionalStop && !s.isDrained {
                _ = s.drained.wait(timeout: .now() + Self.exitDrainTimeout)
            }
            let intentional = s.isIntentionalStop
            self.onExit?(proc.terminationStatus)
            // Step S2: unexpected termination (no matching stop()) → the
            // supervisor decides: backoff restart or a user retry prompt.
            if !intentional {
                self.onUnexpectedExit?(proc.terminationStatus)
            }
        }
        // Publish before run(): a process that dies the instant it starts must
        // still have its terminationHandler match the current session, or the
        // exit is never reported and the queue waits forever.
        setSession(s)
        do {
            try p.run()
        } catch {
            if isCurrent(s) { setSession(nil) }
            throw error
        }
        appendLog("[engine] started pid=\(p.processIdentifier)\n")
        // S4 B6: hand the engine its keys over stdin BEFORE any convert
        // that might need one. Failure to write is not fatal — the engine
        // falls back to the `security` CLI (dev path), at worst the old
        // behavior; the send itself uses the same pipe mechanism as every
        // request, so nothing lands in argv, env or logs.
        sendKeysMessage()
    }

    /// S4 B6 回归修复：把当前完整的密钥集合发给引擎。启动时发一次，
    /// 之后设置页每次成功保存（写入或清除密钥）再发一次——引擎对 keys
    /// 消息整表替换，所以清除后的空集合也会让旧值失效，运行中的引擎
    /// 不必等应用重启。一个密钥都没有时发空集合同样是有意的：旧写法
    /// 发 nil（什么都不发），引擎会一直用着上一个会话的旧密钥。
    /// 密钥仍只走 stdin：不进参数、不进环境、不进日志。
    func sendKeysMessage() {
        let keys = Self.engineKeys() ?? [:]
        try? send(["kind": "keys", "keys": keys])
    }

    func send(_ msg: [String: Any]) throws {
        guard !isStopped(), let s = currentSession() else {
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
    var isRunning: Bool { currentSession()?.process.isRunning ?? false }

    func stop() {
        guard let s = currentSession() else { return }
        s.setIntentionalStop()
        setStopped(true)
        s.process.terminate()
        s.close()
    }

    /// Step S2 (建议并入): stop the engine on app exit. The stop signal goes
    /// first; an engine that ignores it is killed once the timeout expires.
    /// Only the process this client started is touched — the session holds it
    /// and nothing else.
    func stopAndWait(timeout: TimeInterval = 2) {
        guard let s = currentSession() else { return }
        s.setIntentionalStop()
        setStopped(true)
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