import Foundation

/// 给一段异步的活定个最后期限：到时间还没做完就不等了，返回 nil。
/// 那段活自己可能还在后台跑（里面的网络请求、模型加载不一定理会取消），它后来的结果就不要了。
/// 不能用 withTaskGroup 做：任务组返回前要等所有子任务结束，活卡住的话照样卡住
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

/// 两边（做完了 / 到时间了）谁先到谁返回，只返回一次
private final class DeadlineOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
