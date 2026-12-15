import Foundation
import WhisperKit

/// 本机转写模型（约 0.6 GB）的下载，带进度。Free 套餐用不了云端时要用它：一知道是 Free 就在后台开始下
/// （Account.prepareFree），录完时还没下完就在胶囊上显示百分比、等它下完。
/// 同一时间只下一份：设置页、侧边栏、转写都看同一个进度。下载断了下次接着下（Hub 会跳过已经下好的文件）。
/// 下载任务和进度放在加锁的静态变量里，不依赖主线程（调试命令会在主线程上同步等转写结果）；界面用的 @Published 异步跟上
@MainActor
final class LocalModel: ObservableObject {
    static let shared = LocalModel()

    /// 下载进度 0~1；没在下载时为 nil
    @Published private(set) var fraction: Double?
    /// 上次下载失败的原因（下次重试时清掉）
    @Published private(set) var failure: String?

    var downloading: Bool { fraction != nil }

    /// 开始下载（已经在下就接着用那一份）
    func download() { _ = Self.start() }

    // MARK: 不在主线程也能用

    private static let lock = NSLock()
    nonisolated(unsafe) private static var task: Task<Void, Error>?
    nonisolated(unsafe) private static var progress = 0.0

    /// 正在下载（Transcriber.modelDownloaded 这时为 false：别去加载、也别另起一份下载）
    nonisolated static var inFlight: Bool { lock.withLock { task != nil } }

    /// 开始下载（或者拿到正在进行的那一份）
    private nonisolated static func start() -> Task<Void, Error> {
        lock.lock()
        defer { lock.unlock() }
        if let task { return task }
        progress = 0
        let model = Transcriber.modelName
        let t = Task.detached(priority: .utility) {
            defer { finished() }
            do {
                try FileManager.default.createDirectory(at: Storage.modelsRoot, withIntermediateDirectories: true)
                _ = try await WhisperKit.download(variant: model, downloadBase: Storage.modelsRoot) { p in
                    let f = min(1, p.fractionCompleted)
                    lock.withLock { progress = max(progress, f) }
                    publish(fraction: f)
                }
                if !Transcriber.modelFilesPresent { throw CocoaError(.fileNoSuchFile) }
            } catch {
                DispatchQueue.main.async { MainActor.assumeIsolated { LocalModel.shared.failure = error.localizedDescription } }
                throw error
            }
        }
        task = t
        DispatchQueue.main.async { MainActor.assumeIsolated { LocalModel.shared.failure = nil; LocalModel.shared.fraction = 0 } }
        return t
    }

    private nonisolated static func finished() {
        lock.withLock { task = nil }
        DispatchQueue.main.async { MainActor.assumeIsolated { LocalModel.shared.fraction = nil } }
    }

    private nonisolated static func publish(fraction f: Double) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let m = LocalModel.shared
                if lock.withLock({ task != nil }) { m.fraction = max(m.fraction ?? 0, f) }
            }
        }
    }

    /// 转写用（不在主线程）：模型没下载就下载、等它下完；progress 每半秒报一次“正在下载本机转写模型… 37%”。
    /// 报进度用 GCD 定时器而不是 Task：下载时协作线程池可能被占满，Task 排不上队（实测一行都没报出来）
    nonisolated static func ensure(progress report: @escaping (String) -> Void) async throws {
        if Transcriber.modelDownloaded { return }
        let t = start()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(500))
        timer.setEventHandler {
            let f = lock.withLock { progress }
            report(L.t("progress.downloadModelPct", "\(Int((f * 100).rounded(.down)))%"))
        }
        timer.resume()
        defer { timer.cancel() }
        try await t.value
    }
}
