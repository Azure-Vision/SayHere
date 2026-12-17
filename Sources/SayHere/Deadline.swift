import Foundation

/// Gives a piece of async work a deadline: if it isn't done in time, stop waiting and return nil.
/// The work itself may keep running in the background (its network requests and model loading don't necessarily honor cancellation);
/// its later result is discarded.
/// Can't be done with withTaskGroup: a task group waits for all child tasks before returning, so stuck work would still be stuck
func withDeadline<T>(_ seconds: Double, _ op: @escaping () async -> T) async -> T? {
    let once = DeadlineOnce()
    return await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
        let work = Task {
            let v = await op()
            if once.claim() { c.resume(returning: v) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            if once.claim() { work.cancel(); c.resume(returning: nil) }
        }
    }
}

/// Whichever comes first (done / time's up) returns, and only once
private final class DeadlineOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
