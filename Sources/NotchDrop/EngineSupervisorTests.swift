import Foundation

/// supervisortest — acceptance for step S2 (engine restart policy). Drives
/// EngineSupervisor with a fake scheduler + recorder restart action (no
/// processes, no waiting):
/// 1. backoff sequence 1s/2s/4s/8s, at most 4 restarts per session;
/// 2. a healthy 30s run resets the attempt budget;
/// 3. exhausted budget / launch failure → failed(message) (UI prompt + 重试);
/// 4. userRetry resets the budget and restarts; a throwing restart surfaces
///    the launch error.
func runSupervisortest() -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    final class FakeClock {
        var pending: [(delay: Int, body: () -> Void)] = []
        /// Run ALL bodies scheduled at `d` (stale healthy-reset tokens skip
        /// themselves via the supervisor's token check — that is part of the
        /// behavior under test).
        func runDelay(_ d: Int) {
            let items = pending.filter { $0.delay == d }
            pending.removeAll { $0.delay == d }
            for item in items { item.body() }
        }
        /// Drop pending items WITHOUT running them (test hygiene: remove
        /// stale scheduled work between phases).
        func drain() { pending.removeAll() }
    }

    // Policy constants.
    check("0 backoff table", [1, 2, 4, 8] == (1...4).map(EngineSupervisor.backoffDelay))
    check("0 backoff clamps past table", EngineSupervisor.backoffDelay(9) == 8)
    check("0 maxRestarts == 4", EngineSupervisor.maxRestarts == 4)
    check("0 healthy reset == 30s", EngineSupervisor.healthyResetSeconds == 30.0)

    let sv = EngineSupervisor()
    let clock = FakeClock()
    sv.scheduler = { delay, body in clock.pending.append((delay, body)) }
    var restarts = 0
    var restartThrows = false
    sv.restartAction = {
        if restartThrows {
            throw NSError(domain: "T", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "launch boom"])
        }
        restarts += 1
        sv.engineStarted()
    }
    var phases: [EngineSupervisor.Phase] = []
    sv.onPhase = { phases.append($0) }

    // 1. start → running, healthy-reset scheduled at 30s.
    sv.engineStarted()
    check("1 running phase", sv.phase == .running)
    check("1 healthy reset scheduled at 30s",
          clock.pending.contains { $0.delay == 30 })

    // 2. unexpected exit → restarting(1, 1s); running the scheduled body
    //    restarts the engine.
    sv.engineExited(status: 1)
    check("2 exit → restarting(1, 1s)", sv.phase == .restarting(attempt: 1, delaySeconds: 1))
    clock.runDelay(1)
    check("2 restart executed → running", restarts == 1 && sv.phase == .running)

    // 3. second exit (budget NOT yet reset) → attempt 2, delay 2s.
    sv.engineExited(status: 1)
    check("3 second exit → attempt 2 delay 2",
          sv.phase == .restarting(attempt: 2, delaySeconds: 2))

    // 4. healthy 30s run resets the budget → next exit is attempt 1 again.
    //    (Two 30s bodies are pending: the stale token from the FIRST start
    //    — skipped by the token check — and the valid one from the second.)
    clock.runDelay(30)
    clock.drain()   // drop the stale attempt-2 restart body left from step 3
    sv.engineExited(status: 1)
    check("4 healthy reset → attempt 1 delay 1",
          sv.phase == .restarting(attempt: 1, delaySeconds: 1))

    // 5. exhaust the budget: four exits, each restart executed, no healthy
    //    runs in between → the fifth exit fails the session. Delays restart
    //    at 1s because step 4 reset the counter.
    clock.runDelay(1)                       // restart (attempt 1 after reset)
    check("5 restart #1 ran", restarts == 2 && sv.phase == .running)
    sv.engineExited(status: 1)              // attempt 2 → 2s
    clock.runDelay(2)
    sv.engineExited(status: 1)              // attempt 3 → 4s
    clock.runDelay(4)
    sv.engineExited(status: 1)              // attempt 4 → 8s
    clock.runDelay(8)
    check("5 four restarts ran", restarts == 5 && sv.phase == .running)
    sv.engineExited(status: 1)              // budget exhausted
    if case .failed(let msg) = sv.phase {
        check("5 exhausted → failed with message", msg.contains("重启"))
    } else {
        check("5 exhausted → failed with message", false)
    }

    // 6. userRetry resets the budget and restarts.
    restarts = 0
    sv.userRetry()
    check("6 userRetry → running", sv.phase == .running && restarts == 1)
    sv.engineExited(status: 1)
    check("6 fresh budget → attempt 1", sv.phase == .restarting(attempt: 1, delaySeconds: 1))
    clock.runDelay(1)

    // 7. throwing restart surfaces the launch error.
    restartThrows = true
    sv.userRetry()
    if case .failed(let msg) = sv.phase {
        check("7 throwing restart → failed(launch error)", msg.contains("launch boom"))
    } else {
        check("7 throwing restart → failed(launch error)", false)
    }

    // 8. direct launch failure (missing venv/package path).
    sv.launchFailed("engine package missing at /x")
    check("8 launchFailed → failed", sv.phase == .failed("engine package missing at /x"))

    // 9. phase transition log fired for each state change.
    check("9 onPhase fired", phases.count >= 8)

    return testSummary("SUPERVISORTEST", fails: fails)
}