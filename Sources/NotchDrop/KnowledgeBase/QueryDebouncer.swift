import Foundation

/// Search-input debounce + stale-query cancellation (step 2e, spec:
/// 输入防抖约 250ms,新查询到来时取消旧查询). Consecutive `schedule` calls
/// within the window replace the pending one; a cancelled item never fires.
/// The scheduler is injectable so the logic is unit-testable without
/// waiting (Tests/NotchDropTests).
///
/// Cancellation has TWO layers by design:
/// 1. here — a pending (not yet started) query is dropped;
/// 2. in KnowledgeBaseModel — an in-flight search carries a generation
///    token; results from a stale generation are discarded on arrival, so a
///    slow query that already started cannot overwrite newer results.
final class QueryDebouncer {
    static let defaultDelay: TimeInterval = 0.25

    let delay: TimeInterval
    private var pending: DispatchWorkItem?
    private let scheduler: (TimeInterval, @escaping () -> Void) -> Void

    init(delay: TimeInterval = QueryDebouncer.defaultDelay,
         scheduler: @escaping (TimeInterval, @escaping () -> Void) -> Void = { d, body in
             DispatchQueue.main.asyncAfter(deadline: .now() + d, execute: body)
         }) {
        self.delay = delay
        self.scheduler = scheduler
    }

    /// Schedule `work` after `delay`; replaces any pending schedule.
    func schedule(_ work: @escaping () -> Void) {
        pending?.cancel()
        let item = DispatchWorkItem(block: {})
        pending = item
        scheduler(delay) {
            // Cancelled schedules never fire (the replaced item is cancelled
            // by the next schedule call).
            guard !item.isCancelled else { return }
            work()
        }
    }

    /// Drop any pending schedule (window closing).
    func cancelPending() {
        pending?.cancel()
        pending = nil
    }
}