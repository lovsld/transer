import Foundation

/// Step S2: watches the conversion engine's lifecycle. The engine used to die
/// silently — engine.log evidence showed repeated launch failures
/// ("ModuleNotFoundError: No module named 'notch_engine'" in the dev setup)
/// with NO user-visible feedback and NO restart policy at all.
///
/// Policy (spec S2: 重启带退避、不无限重启):
/// - unexpected exit → restart with backoff 1s, 2s, 4s, 8s — at most
///   `maxRestarts` (4) per session;
/// - an engine that runs healthy for `healthyResetSeconds` (30s) resets the
///   attempt counter (a later crash gets a fresh budget);
/// - launch-time failure (missing venv/package) or an exhausted budget →
///   `failed(message)` — the UI shows a clear prompt with a 重试 button
///   (`userRetry`), which resets the budget and restarts on demand;
/// - intentional stop() never triggers a restart (EngineClient flags it).
///
/// The restart action and the scheduler are injectable so supervisortest can
/// drive every transition without spawning processes or waiting.
final class EngineSupervisor {
    enum Phase: Equatable {
        case idle
        case running
        case restarting(attempt: Int, delaySeconds: Int)
        case failed(String)
    }

    static let maxRestarts = 4
    static let healthyResetSeconds = 30.0

    /// Backoff delay (seconds) for the 1-based attempt number: 1, 2, 4, 8.
    static func backoffDelay(_ attempt: Int) -> Int {
        let table = [1, 2, 4, 8]
        return table[min(max(attempt - 1, 0), table.count - 1)]
    }

    private(set) var phase: Phase = .idle
    var onPhase: ((Phase) -> Void)?

    /// Performs the actual engine restart (Queue wires this to
    /// engine.start(); tests inject a recorder). Throws → launch failure.
    var restartAction: (() throws -> Void)?
    /// Schedules `body` after `seconds` on the main queue (tests: fake).
    var scheduler: ((Int, @escaping () -> Void) -> Void) = { seconds, body in
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(seconds)) { body() }
    }

    private var restartCount = 0
    /// Token invalidation for the pending healthy-reset (works with the
    /// injectable scheduler, which cannot honour DispatchWorkItem.cancel).
    private var healthyToken = UUID()

    // MARK: lifecycle events

    /// Engine process started successfully.
    func engineStarted() {
        healthyToken = UUID()
        let token = healthyToken
        scheduler(Int(Self.healthyResetSeconds)) { [weak self] in
            guard let self, self.healthyToken == token else { return }  // stale
            self.restartCount = 0
        }
        setPhase(.running)
    }

    /// Engine terminated without an intentional stop.
    func engineExited(status: Int32) {
        guard restartCount < Self.maxRestarts else {
            setPhase(.failed("转换引擎意外退出(代码 \(status)),重启 \(Self.maxRestarts) 次仍未恢复"))
            return
        }
        restartCount += 1
        let delay = Self.backoffDelay(restartCount)
        setPhase(.restarting(attempt: restartCount, delaySeconds: delay))
        scheduler(delay) { [weak self] in self?.performRestart() }
    }

    /// Launch-time failure (missing venv / engine package / spawn error).
    func launchFailed(_ message: String) {
        setPhase(.failed(message))
    }

    /// User pressed 重试: fresh attempt budget, restart now.
    func userRetry() {
        restartCount = 0
        performRestart()
    }

    private func performRestart() {
        guard let restartAction else {
            setPhase(.failed("引擎重启不可用"))
            return
        }
        do {
            try restartAction()
            // Success path calls engineStarted() through the wiring; if the
            // action did not report, treat it as running.
            if case .restarting = phase { setPhase(.running) }
        } catch {
            launchFailed(error.localizedDescription)
        }
    }

    private func setPhase(_ p: Phase) {
        guard p != phase else { return }
        phase = p
        debugLog("supervisor: \(p)")
        onPhase?(p)
    }
}