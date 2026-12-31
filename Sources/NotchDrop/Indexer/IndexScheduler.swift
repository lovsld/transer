import Foundation
import AppKit   // NSWorkspace sleep/wake notifications

/// S1: the ONE entry for every indexing trigger — startup sweep, post-drop,
/// the retry button, trash restore, settings changes, budget pause/resume,
/// and wake from sleep. A serial queue guarantees one run at a time; a
/// trigger arriving during a run coalesces into exactly one more pass.
/// After a pass the scheduler keeps going while jobs are due, then sleeps
/// until the earliest `next_at` — or, when the daily budget is exhausted,
/// until the next day boundary (never spinning) — and re-checks on wake.
/// The clock, the wake mechanism, and the day boundary are injectable so
/// tests run on a fake clock.
final class IndexScheduler {
    private let index: IndexStore
    private let indexer: IndexerService
    private let gateway: ModelGateway
    private let queue = DispatchQueue(label: "io.lovsld.notchdrop.indexscheduler", qos: .utility)

    /// Injectable: current epoch seconds.
    var now: () -> Int = { Int(Date().timeIntervalSince1970) }
    /// Injectable: schedule a wake at `epoch`, calling `fire` when due.
    var wakeScheduler: (_ epoch: Int, _ fire: @escaping () -> Void) -> Void = { epoch, fire in
        let delay = max(0, Double(epoch - Int(Date().timeIntervalSince1970)))
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: fire)
    }
    /// Injectable: the next day boundary — where a budget-paused scheduler
    /// wakes instead of spinning (usageToday resets per calendar day).
    var dayBoundary: () -> Int = {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        return Int(tomorrow.timeIntervalSince1970)
    }
    /// Called on the scheduler queue after each completed pass (the
    /// aggregated result) — the app wiring refreshes the KB window here.
    var onPass: ((IndexerService.Result) -> Void)?
    /// Review #3: a jobs-table write failed (or a round made no progress) —
    /// the loop stopped and a delayed wake is scheduled; the app wiring
    /// surfaces the reason to the user.
    var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var running = false
    private var pendingTrigger = false
    /// The earliest scheduled wake epoch (Int.max = none) and its generation:
    /// a reschedule bumps the generation, so an already-dispatched wake that
    /// fires late recognises itself as superseded — and never clears the
    /// newer wake's state (review #1: the old bool flag dropped any later
    /// EARLIER wake, e.g. a budget-boundary wake hiding a now+60 retry).
    private var wakeEpoch = Int.max
    private var wakeGeneration = 0
    private var wakeObserver: NSObjectProtocol?

    init(index: IndexStore, indexer: IndexerService, gateway: ModelGateway) {
        self.index = index
        self.indexer = indexer
        self.gateway = gateway
        // Sleep wake: re-check due jobs after the machine wakes up.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.trigger()
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    /// The single trigger entry — safe from any thread; coalesces.
    func trigger() {
        lock.lock()
        if running {
            pendingTrigger = true
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        queue.async { [weak self] in self?.pass() }
    }

    private func pass() {
        var agg = IndexerService.Result()
        repeat {
            // sweepInbox picks up files that landed without a trigger (the
            // crash window between writeNew and the next trigger).
            indexer.sweepInbox()
            let r = indexer.run()
            agg.processed += r.processed
            agg.skipped += r.skipped
            agg.failed += r.failed
            agg.canceled += r.canceled
            if let we = r.writeError { agg.writeError = we; break }
            if gateway.budgetExceeded() { break }   // pause — wake at day boundary
            let due = (index.earliestNextAt(stage: "process") ?? Int.max) <= now()
            if !due { break }
            // Review #3: jobs are due but the round moved nothing — the loop
            // would spin without a pause; stop and delay like a write error.
            if r.processed + r.skipped + r.failed + r.canceled == 0 {
                agg.writeError = Strings.indexerNoProgress
                break
            }
        } while true

        lock.lock()
        running = false
        let again = pendingTrigger
        pendingTrigger = false
        lock.unlock()
        if again {
            onPass?(agg)
            trigger()
            return
        }
        // Wake scheduling BEFORE the callback: onPass consumers (tests, the
        // KB refresh) may inspect the scheduler's state right after it.
        if let we = agg.writeError {
            scheduleWake(at: now() + 30)   // delay, then try again
            onError?(we)
        } else if gateway.budgetExceeded() {
            scheduleWake(at: dayBoundary())
        } else if let next = index.earliestNextAt(stage: "process"), next > now() {
            scheduleWake(at: next)
        }
        onPass?(agg)
    }

    private func scheduleWake(at epoch: Int) {
        lock.lock()
        guard epoch < wakeEpoch else { lock.unlock(); return }   // keep the EARLIEST
        wakeEpoch = epoch
        wakeGeneration += 1
        let gen = wakeGeneration
        lock.unlock()
        wakeScheduler(epoch) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            // Superseded by an earlier reschedule — do not fire, and do not
            // touch the newer wake's state.
            guard self.wakeGeneration == gen else { self.lock.unlock(); return }
            self.wakeEpoch = Int.max
            self.lock.unlock()
            self.trigger()
        }
    }
}