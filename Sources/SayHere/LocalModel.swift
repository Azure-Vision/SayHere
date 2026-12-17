import Foundation
import WhisperKit

/// Download of the on-device transcription model (~0.6 GB), with progress. Needed on the Free plan, where the cloud isn't available: the download starts in the background as soon as Free is known
/// (Account.prepareFree); if it hasn't finished when a recording ends, the pill shows a percentage and waits for it.
/// Only one download at a time: the settings page, the sidebar and transcription all watch the same progress. An interrupted download resumes next time (Hub skips files already downloaded).
/// The download task and progress live in locked static vars and don't depend on the main thread (debug commands wait synchronously on the main thread for transcription results); the UI's @Published follows asynchronously
@MainActor
final class LocalModel: ObservableObject {
    static let shared = LocalModel()

    /// Download progress 0–1; nil when not downloading
    @Published private(set) var fraction: Double?
    /// Why the last download failed (cleared on the next retry)
    @Published private(set) var failure: String?

    var downloading: Bool { fraction != nil }

    /// Start downloading (if already downloading, keep using that one)
    func download() { _ = Self.start() }

    // MARK: Usable off the main thread too

    private static let lock = NSLock()
    nonisolated(unsafe) private static var task: Task<Void, Error>?
    nonisolated(unsafe) private static var progress = 0.0

    /// Downloading (Transcriber.modelDownloaded is false meanwhile: don't load it and don't start another download)
    nonisolated static var inFlight: Bool { lock.withLock { task != nil } }

    /// Start downloading (or get the one in progress)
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

    /// For transcription (off the main thread): download the model if it isn't there and wait for it; progress reports "Downloading the on-device speech model… 37%" every half second.
    /// Progress uses a GCD timer rather than a Task: during a download the cooperative thread pool may be saturated and a Task can't get scheduled (measured: not a single line was reported)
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
