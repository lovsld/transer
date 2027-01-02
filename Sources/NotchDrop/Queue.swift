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
        /// 应改 3: the user asked for this task to stop. Recorded here because
        /// the engine can die before its `cancelled` reply arrives — without
        /// this the crash path re-sent the task and reported it as success.
        var cancelRequested = false
        /// 应改 6: the engine's end message arrived and the result is being
        /// written off the main thread. The crash path must skip such a task —
        /// it is no longer in flight, only its file write is. Without this the
        /// crash landed on the task whose result was already in hand.
        var writingResult = false
        /// S2 round 2 必改 1: which dispatch owns this task. `pump` stamps a
        /// fresh number on every dispatch; `sendConvert` sends only while the
        /// task still carries that number. Without it a convert still sitting
        /// in the dispatch queue when the engine died was sent a second time
        /// after the restart — the engine saw the same id twice.
        var dispatchSeq = 0
        /// S2 round 2 必改 1: the convert for this task actually reached the
        /// engine. Only a task in this state may be charged a crash retry —
        /// a task whose convert never left the queue lost nothing, and charging
        /// it burned its single retry on a crash it never met.
        var convertSent = false
        var finished: Bool {
            // 应改 4: a cancelled task is over. It used to be left out, so a
            // queue that finished with one cancellation reported 1/2 done.
            switch state {
            case .failure, .success, .cancelled: return true
            case .waiting, .processing: return false
            }
        }
    }

    private(set) var tasks: [Task] = []
    private var nextId = 1
    private var running = false
    private let engine: EngineClient
    /// 应改 6: settings reads and result writes are file I/O. They run here so
    /// the main thread stays free; every state change hops back to main.
    private let io = DispatchQueue(label: "NotchDrop.queue.io", qos: .utility)
    /// S2 round 2 必改 1: dispatch gets its OWN serial queue. Sharing `io`
    /// put every dispatch behind the previous task's result write, so a slow
    /// write held the next convert in the queue while `pump` had already
    /// marked that task `.processing` — and an engine dying in that window was
    /// charged a crash retry against a convert that never went out, then the
    /// restart dispatched it a second time.
    private let dispatchQ = DispatchQueue(label: "NotchDrop.queue.dispatch", qos: .utility)
    /// S2 round 2 必改 1: monotonic dispatch counter, stamped onto the task.
    private var nextDispatchSeq = 0

    /// Step S2 review 必改 2: the engine log path is injectable so a test run
    /// never appends to ~/Library/Logs/NotchDrop/engine.log. nil keeps the
    /// real path.
    init(engineLogURL: URL? = nil) {
        engine = EngineClient(logURL: engineLogURL)
    }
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
    /// Test seam: called on the dispatch queue with the dispatch sequence
    /// number, just before the convert is prepared. nil in production. It lets
    /// a test hold a dispatch in the queue and fix the timing of the engine's
    /// death against it — the window 必改 1 lives in.
    var dispatchGate: ((Int) -> Void)?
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

    /// S4 B6 回归修复：设置页保存（写入或清除密钥）后，把当前完整的
    /// 密钥集合重新发给运行中的引擎——否则引擎继续用旧密钥，要重启
    /// 应用才生效（S4 要求保存立即生效）。引擎未运行时静默跳过：下一次
    /// start() 照常发。
    func refreshEngineKeys() {
        engine.sendKeysMessage()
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
            // 应改 3: record the request BEFORE asking. If the engine dies
            // before its reply, the crash path finishes the task from this
            // flag instead of re-running it.
            tasks[idx].cancelRequested = true
            do {
                try engine.send(["id": id, "kind": "cancel"])
            } catch {
                // The engine is gone; the crash path finishes this task from
                // the recorded request, so a cancel that never reached it is
                // not an error.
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
        // S2 round 2 必改 1: stamp the dispatch and clear the sent flag. A task
        // coming back from .waiting has not been sent by THIS dispatch, so it
        // must not inherit the previous one's convertSent.
        nextDispatchSeq += 1
        tasks[idx].state = .processing
        tasks[idx].dispatchSeq = nextDispatchSeq
        tasks[idx].convertSent = false
        onDirty?()
        dispatch(tasks[idx].id, seq: nextDispatchSeq)
    }

    private func dispatch(_ id: Int, seq: Int) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { running = false; return }
        let target = tasks[idx].target
        let opts = tasks[idx].options
        // 应改 6: SettingsStore.load() is a disk read. On the main thread it
        // stalls the UI and — worse — widens the window in which the engine
        // can die between the readiness check and the write.
        dispatchQ.async { [weak self] in
            guard let self else { return }
            self.dispatchGate?(seq)
            var o = opts
            o["kind"] = Router.kind(for: target)
            o["summarize"] = SettingsStore.load().summarize
            // Back on main for the write itself. The task is marked
            // .processing before its convert is actually sent, so a cancel
            // can overtake it; sendConvert checks the recorded request and
            // drops the task instead of sending something the user stopped.
            DispatchQueue.main.async { self.sendConvert(id: id, seq: seq, target: target, options: o) }
        }
    }

    private func sendConvert(id: Int, seq: Int, target: String, options: [String: Any]) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        // S2 round 2 必改 1: this dispatch may have been overtaken. The engine
        // died while the convert sat in the dispatch queue, the task went back
        // to .waiting, and a later dispatch already owns it — sending here
        // would put the same id on the wire twice. Only the dispatch that
        // still owns the task may send. `running` is left alone: whoever owns
        // the task now clears it.
        guard tasks[idx].state == .processing, tasks[idx].dispatchSeq == seq else { return }
        if tasks[idx].cancelRequested {
            tasks[idx].state = .cancelled
            running = false
            onDirty?()
            pump()
            return
        }
        do {
            try engine.send(["id": id, "kind": "convert", "target": target, "options": options])
            tasks[idx].convertSent = true
        } catch {
            sendFailed(id: id, error: error)
        }
    }

    /// 必改 1: the write failed. Two very different situations.
    /// - The engine is still alive: the task itself is the problem, so it is
    ///   retried once and then failed, and the queue moves on.
    /// - The engine is already gone: the task goes back to `.waiting` and the
    ///   queue stops here. The exit callback drives the supervisor, which
    ///   restarts the engine and pumps again. Retrying inside this catch used
    ///   to walk the whole queue in one synchronous pass — every task failed
    ///   with "engine send failed" and none recovered after the restart.
    private func sendFailed(id: Int, error: Error) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { running = false; return }
        running = false
        if tasks[idx].cancelRequested {
            tasks[idx].state = .cancelled
            onDirty?()
            return
        }
        guard engine.isRunning else {
            tasks[idx].state = .waiting
            onDirty?()
            return
        }
        retryOrFail(idx, reason: "engine send failed: \(error.localizedDescription)")
        onDirty?()
        pump()
    }

    /// The engine crashed while this task was in flight. One retry; a second
    /// crash fails the task so the queue can move on. A task the user already
    /// cancelled lands on `.cancelled` instead — 应改 3.
    private func engineCrashed() {
        guard running,
              let idx = tasks.firstIndex(where: { $0.state == .processing && !$0.writingResult })
        else { return }
        running = false
        if tasks[idx].cancelRequested {
            tasks[idx].state = .cancelled
        } else if tasks[idx].convertSent {
            // S2 round 2 必改 1: the engine had the convert, so the work was
            // really lost. This is the only case that earns a crash retry.
            retryOrFail(idx, reason: "引擎崩溃，重试后仍未完成")
        } else {
            // S2 round 2 必改 1: the convert never left the dispatch queue —
            // the engine died before it was written. Nothing was lost, so no
            // retry is charged; the task goes back to the queue and the
            // restart sends it. Charging it here burned the single retry on a
            // crash the task never met, so the next crash failed it outright.
            tasks[idx].state = .waiting
        }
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
            let target = tasks[cur].target
            let writer = resultWriter
            tasks[cur].writingResult = true
            // 应改 6: the write is file I/O. Off the main thread it stops
            // stalling the UI, and it stops holding the queue in `.processing`
            // while the engine may already be gone — that hold is what made
            // 必改 1 reproducible. The engine is done with this task the
            // moment the result arrives, so the slot is released here and the
            // next task can go out while this file is still being written.
            running = false
            onDirty?()
            pump()
            io.async { [weak self] in
                guard let self else { return }
                let path: String
                var failure: Error?
                do {
                    if let writer {
                        path = try writer(target, text)
                    } else {
                        path = try Output.write(baseName: target, text: text).path
                    }
                } catch {
                    path = ""
                    failure = error
                }
                DispatchQueue.main.async { self.finishWrite(id: id, path: path, failure: failure) }
            }
            return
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

    /// 应改 6: the off-main result write is done. The state change and the
    /// pump happen back on main, where every other Queue field lives.
    private func finishWrite(id: Int, path: String, failure: Error?) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        if let failure {
            failuresCleared = false
            tasks[idx].state = .failure((failure as NSError).localizedDescription)
        } else {
            tasks[idx].state = .success
            lastOutput = path
        }
        onDirty?()
        pump()
    }
}