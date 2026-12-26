import Foundation

/// Serial task queue with the phase-1 state machine. One convert in flight at a time.
final class Queue {
    enum TaskState: Equatable {
        case waiting
        case processing
        case success
        case failure(String)
    }

    struct Task {
        let id: Int
        let target: String
        let options: [String: Any]
        var state: TaskState = .waiting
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

    /// Step S2: start the engine under supervision. Launch failure is
    /// reported to the supervisor (UI shows a prompt + 重试) AND rethrown.
    /// Unexpected exits later flow through supervisor.engineExited.
    func start() throws {
        engine.onUnexpectedExit = { [weak self] status in
            DispatchQueue.main.async { self?.supervisor.engineExited(status: status) }
        }
        supervisor.restartAction = { [weak self] in
            guard let self else {
                throw NSError(domain: "NotchDrop", code: 10,
                              userInfo: [NSLocalizedDescriptionKey: "queue 已释放"])
            }
            try self.engine.start()
            self.supervisor.engineStarted()
        }
        do {
            try engine.start()
            supervisor.engineStarted()
        } catch {
            supervisor.launchFailed(error.localizedDescription)
            throw error
        }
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

    private func pump() {
        guard !running, let idx = tasks.firstIndex(where: { $0.state == .waiting }) else { return }
        running = true
        tasks[idx].state = .processing
        onDirty?()
        let id = tasks[idx].id
        engine.onLine = { [weak self] line in
            guard let self,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let objId = obj["id"] as? Int, objId == id else { return }
            let kind = obj["kind"] as? String
            DispatchQueue.main.async {
                guard let cur = self.tasks.firstIndex(where: { $0.id == id }) else { return }
                switch kind {
                case "result":
                    let text = (obj["text"] as? String) ?? ""
                    do {
                        let path: String
                        if let writer = self.resultWriter {
                            path = try writer(self.tasks[cur].target, text)
                        } else {
                            path = try Output.write(baseName: self.tasks[cur].target, text: text).path
                        }
                        self.tasks[cur].state = .success
                        self.lastOutput = path
                    } catch {
                        self.tasks[cur].state = .failure((error as NSError).localizedDescription)
                    }
                case "error":
                    self.failuresCleared = false
                    self.tasks[cur].state = .failure((obj["reason"] as? String) ?? "unknown error")
                case "usage":
                    self.onUsage?(obj["capability"] as? String ?? "",
                                  obj["calls"] as? Int ?? 1, obj["tokens"] as? Int ?? 0)
                    return // task already finished with result/error
                default: return
                }
                self.running = false
                self.onDirty?()
                self.pump()
            }
        }
        do {
            var opts = tasks[idx].options
            opts["kind"] = Router.kind(for: tasks[idx].target)
            opts["summarize"] = SettingsStore.load().summarize
            try engine.send(["id": id, "kind": "convert", "target": tasks[idx].target,
                             "options": opts])
        } catch {
            tasks[idx].state = .failure("engine send failed: \(error.localizedDescription)")
            running = false
            onDirty?()
            pump()
        }
    }
}