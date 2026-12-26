import Foundation

/// Owns the Python engine subprocess and the JSON-lines protocol over its stdio.
/// One request in, one or more responses out, correlated by `id`.
final class EngineClient {
    private var process: Process?
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private var lineBuffer = Data()
    private let logURL: URL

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
        intentionalStop = false
        let p = Process()
        p.executableURL = py
        p.arguments = ["-m", "notch_engine.server"]
        p.currentDirectoryURL = Self.engineDir()
        if let vendor = Self.vendorPath() {
            var env = ProcessInfo.processInfo.environment
            env["PYTHONPATH"] = vendor
            p.environment = env
        }
        p.standardInput = stdinPipe
        p.standardOutput = stdoutPipe
        p.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil // EOF — stop the fd source
                return
            }
            self.lineBuffer.append(chunk)
            while let nl = self.lineBuffer.firstIndex(of: 0x0A) {
                let line = self.lineBuffer.subdata(in: self.lineBuffer.startIndex..<nl)
                self.lineBuffer.removeSubrange(self.lineBuffer.startIndex...nl)
                if let s = String(data: line, encoding: .utf8) {
                    self.onLine?(s)
                }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil // EOF — stop the fd source
                return
            }
            if let s = String(data: chunk, encoding: .utf8) { self.appendLog(s) }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.onExit?(proc.terminationStatus)
            // Step S2: unexpected termination (no matching stop()) → the
            // supervisor decides: backoff restart or a user retry prompt.
            if !self.intentionalStop {
                self.onUnexpectedExit?(proc.terminationStatus)
            }
        }
        try p.run()
        process = p
        appendLog("[engine] started pid=\(p.processIdentifier)\n")
    }

    func send(_ msg: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: msg, options: [])
        var line = data
        line.append(0x0A)
        stdinPipe.fileHandleForWriting.write(line)
    }

    func stop() {
        intentionalStop = true
        process?.terminate()
        process = nil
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