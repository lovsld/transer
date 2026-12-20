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

    /// Fired on the main thread whenever task states change.
    var onDirty: (() -> Void)?

    var remaining: Int { tasks.filter { $0.state == .waiting || $0.state == .processing }.count }
    var completed: Int { tasks.filter { $0.finished }.count }
    var total: Int { tasks.count }
    var progress: Double { total == 0 ? 0 : Double(completed) / Double(total) }
    private var failuresCleared = false
    private(set) var lastOutput: String?
    var failures: [(name: String, reason: String)] {
        if failuresCleared { return [] }
        return tasks.compactMap { t in
            if case let .failure(reason) = t.state { return (name: (t.target as NSString).lastPathComponent, reason: reason) }
            return nil
        }
    }

    func start() throws { try engine.start() }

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
                        let url = try Output.write(baseName: self.tasks[cur].target, text: text)
                        self.tasks[cur].state = .success
                        self.lastOutput = url.path
                    } catch {
                        self.tasks[cur].state = .failure((error as NSError).localizedDescription)
                    }
                case "error":
                    self.failuresCleared = false
                    self.tasks[cur].state = .failure((obj["reason"] as? String) ?? "unknown error")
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