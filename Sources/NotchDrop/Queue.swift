import Foundation

/// Serial task queue with the phase-1 state machine. One convert in flight at a time.
///
/// Thread ownership: every mutable field here belongs to the MAIN thread.
/// Engine callbacks arrive on the reader queue and are hop-ed over with
/// DispatchQueue.main.async before touching anything; the supervisor's
/// scheduler and restart action are also main-thread.
final class Queue {
    enum TaskState: Equatable {
        case waiting
        case processing
        case success
        case failure(String)
        case cancelled
    }

    struct Task {
        let id: Int
        let target: String
        let options: [String: Any]
        var state: TaskState = .waiting
        /// 因崩溃重试次数 — how many times the engine crashed while this task
        /// was in flight. Capped at 1: a task that crashes twice is failed,
        /// because the supervisor's healthy-reset would otherwise let a file
        /// that crashes every 40 seconds restart the engine forever.
        var crashRetries = 0
        var finished: Bool {
            if case .failure = state { return true }
            return state == .success
        }
    }

    private(set) var tasks: [Task] = []
    private var nextId = 1
    private var running = false
    private let engine = EngineClient()
    /// Step S2: engine lifecycle supervisor — backoff restarts on unexpected
    /// exit, attempt budget, launch-failure surfacing, user retry.
    let supervisor = EngineSupervisor()

    /// Fired on the main thread whenever task states change.
    var onDirty: (() -> Void)?

    var remaining: Int { tasks.filter { $0.state == .waiting || $0.state == .processing }.count }
    var completed: Int { tasks.filter { $0.finished }.count }
    var total: Int { tasks.count }
    var progress: Double { total == 0 ? 0 : Double(completed) / Double(total) }
    private var failuresCleared = false
    private(set) var lastOutput: String?
    /// Result sink override: (target, markdown) → written-path. Injected by
    /// NotchController to route conversions into the Library inbox
    /// (output_mode = "library"); nil keeps the legacy Output folder.
    var resultWriter: ((String, String) throws -> String)?
    /// Engine-reported model usage (converter-internal OCR/transcribe/
    /// summarize); NotchController feeds this to the ModelGateway ledger.
    var onUsage: ((String, Int, Int) -> Void)?
    var failures: [(name: String, reason: String)] {
        if failuresCleared { return [] }
        return tasks.compactMap { t in
            if case let .failure(reason) = t.state { return (name: (t.target as NSString).lastPathComponent, reason: reason) }
            return nil
        }
    }

    /// Step S2: the queue only sends while the engine is actually running.
    /// A task enqueued during a restart stays `.waiting` instead of being
    /// failed by a send into a dead engine.
    private var engineReady: Bool { supervisor.phase == .running }

    /// Step S2: start the engine under supervision. Launch failure is
    /// reported to the supervisor (UI shows a prompt + 重试) AND rethrown.
    /// Unexpected exits later flow through supervisor.engineExited.
    func start() throws {
        // Set ONCE, for the life of the client: replacing it per task meant a
        // second dispatch dropped the first task's lines, and a late line from
        // a dying engine could land on the wrong task. Dispatch is by id.
        engine.onLine = { [weak self] line in
            guard let self,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? Int else { return }
            DispatchQueue.main.async { self.handle(id: id, obj: obj) }
        }
        engine.onUnexpectedExit = { [weak self] status in
            DispatchQueue.main.async {
                self?.supervisor.engineExited(status: status)
                self?.engineCrashed()
            }
        }
        supervisor.restartAction = { [weak self] in
            guard let self else {
                throw NSError(domain: "NotchDrop", code: 10,
                              userInfo: [NSLocalizedDescriptionKey: "queue 已释放"])
            }
            try self.engine.start()
            self.supervisor.engineStarted()
            // The engine is back: resume whatever was waiting for it.
            self.pump()
        }
        do {
            try engine.start()
            supervisor.engineStarted()
            pump()
        } catch {
            supervisor.launchFailed(error.localizedDescription)
            throw error
        }
    }

    /// Stop the engine this queue started. Only our own process — the client
    /// holds the single session it spawned. The stop signal goes first; an
    /// engine that ignores it is killed after the timeout.
    func shutdown() {
        engine.stopAndWait()
    }

    func enqueue(targets: [String], options: [String: Any] = [:]) {
        for t in targets { tasks.append(Task(id: nextId, target: t, options: options)); nextId += 1 }
        onDirty?()
        pump()
    }

    func clearFailures() {
        failuresCleared = true
        onDirty?()
    }

    /// Step S2: cancel a task. A waiting task is cancelled outright and never
    /// sent; an in-flight one is asked of the engine, whose `cancelled` reply
    /// finishes it. A task that already finished is left alone, so the reply
    /// arrives exactly once.
    func cancel(id: Int) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        switch tasks[idx].state {
        case .waiting:
            tasks[idx].state = .cancelled
            onDirty?()
        case .processing:
            do {
                try engine.send(["id": id, "kind": "cancel"])
            } catch {
                // The engine is gone; the crash path retries or fails this
                // task, so a cancel that never reached it is not an error.
                debugLog("cancel send failed: \(error.localizedDescription)")
            }
        case .success, .failure, .cancelled:
            break
        }
    }

    private func pump() {
        guard !running, engineReady,
              let idx = tasks.firstIndex(where: { $0.state == .waiting }) else { return }
        running = true
        tasks[idx].state = .processing
        onDirty?()
        dispatch(tasks[idx].id)
    }

    private func dispatch(_ id: Int) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { running = false; return }
        var opts = tasks[idx].options
        opts["kind"] = Router.kind(for: tasks[idx].target)
        opts["summarize"] = SettingsStore.load().summarize
        do {
            try engine.send(["id": id, "kind": "convert", "target": tasks[idx].target,
                             "options": opts])
        } catch {
            // The engine died between the readiness check and the write.
            // Treat it as a crash: retry once, then fail the task.
            running = false
            retryOrFail(idx, reason: "engine send failed: \(error.localizedDescription)")
            onDirty?()
            pump()
        }
    }

    /// The engine crashed while this task was in flight. One retry; a second
    /// crash fails the task so the queue can move on.
    private func engineCrashed() {
        guard running, let idx = tasks.firstIndex(where: { $0.state == .processing }) else { return }
        running = false
        retryOrFail(idx, reason: "引擎崩溃，重试后仍未完成")
        onDirty?()
    }

    private func retryOrFail(_ idx: Int, reason: String) {
        if tasks[idx].crashRetries < 1 {
            tasks[idx].crashRetries += 1
            tasks[idx].state = .waiting
        } else {
            failuresCleared = false
            tasks[idx].state = .failure(reason)
        }
    }

    private func handle(id: Int, obj: [String: Any]) {
        guard let cur = tasks.firstIndex(where: { $0.id == id }) else { return }
        let kind = obj["kind"] as? String
        switch kind {
        case "usage":
            onUsage?(obj["capability"] as? String ?? "",
                     obj["calls"] as? Int ?? 1, obj["tokens"] as? Int ?? 0)
            return // usage precedes the end message; the task is not finished
        case "progress":
            return
        case "result":
            let text = (obj["text"] as? String) ?? ""
            do {
                let path: String
                if let writer = resultWriter {
                    path = try writer(tasks[cur].target, text)
                } else {
                    path = try Output.write(baseName: tasks[cur].target, text: text).path
                }
                tasks[cur].state = .success
                lastOutput = path
            } catch {
                tasks[cur].state = .failure((error as NSError).localizedDescription)
            }
        case "error":
            failuresCleared = false
            tasks[cur].state = .failure((obj["reason"] as? String) ?? "unknown error")
        case "cancelled":
            tasks[cur].state = .cancelled
        default:
            return
        }
        running = false
        onDirty?()
        pump()
    }
}