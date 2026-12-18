import AppKit
import MetricKit

// Collecting usage and errors (test users reported "the first time I used it, it got stuck spinning on transcribing",
// and we had no way at all to see what happened).
// Three layers, none with any content (no transcript text, screenshots, window titles or app names):
// 1. RecordingDiag: a diagnostic record per recording (time per step, which transcription was used,
//    the cleanup model, how it was pasted, error causes), written to .diag.json in the session folder.
//    "Send Feedback" attaches the last few.
// 2. Telemetry: usage stats with this Mac's random ID, and the account while signed in (a switch in Settings; off by default in the EU / EEA, UK and Switzerland, on elsewhere).
//    One event each per recording, launch, error, and processing still unfinished after 30 seconds, sent to say.here/api/events;
//    if they can't be sent (offline, backend not live yet), they wait in a local queue for next time, at most 500.
// 3. CrashReporter: macOS's built-in MetricKit; the system summarizes this app's
//    crashes and hangs about once a day, and they're reported as events when received.

/// The diagnostic record of one recording
final class RecordingDiag: @unchecked Sendable {
    /// The recording being processed now (only one is processed at a time)
    nonisolated(unsafe) static var current: RecordingDiag?

    private let lock = NSLock()
    private let start = CACurrentMediaTime()
    let startedAt = Date()
    private var stages: [String: Int] = [:]
    private var values: [String: Any] = ["transcriber": "none", "polish": "skipped", "paste": "none", "target": "agent"]

    /// Records the milliseconds from pressing stop until now: stop (screen recording wrap-up), transcribe, shots (screenshots), polish, total
    func mark(_ stage: String) {
        let ms = Int((CACurrentMediaTime() - start) * 1000)
        lock.withLock { stages[stage] = ms }
    }

    func set(_ key: String, _ value: Any) { lock.withLock { values[key] = value } }

    /// Two counts for this recording (just numbers, no text): how many pointing gestures
    /// the result lists (laser pointer wiggles / circles, point in events.jsonl;
    /// ones replaced by a nearby click and not listed, shown == false, don't count; ones from older versions without this flag do),
    /// and how many words the spoken text in the result has (characters for Chinese and Japanese,
    /// words otherwise; the same counting as the trial words and stats: History.item → countWords)
    func setContentCounts(dir: URL) {
        set("points", Self.listedPoints(in: dir))
        set("words", History.item(at: dir)?.words ?? 0)
    }

    static func listedPoints(in dir: URL) -> Int {
        guard let ev = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return 0 }
        let dec = JSONDecoder()
        return ev.split(separator: "\n").filter { line in
            guard let e = try? dec.decode(InputEvent.self, from: Data(line.utf8)) else { return false }
            return e.kind == .point && e.shown != false
        }.count
    }

    /// Error cause: only the type and a short description; user names in paths are replaced with ~
    func error(_ key: String, _ message: String) {
        lock.withLock { values[key] = RecordingDiag.scrub(message) }
    }

    static func scrub(_ s: String) -> String {
        Vendor.scrub(String(s.replacingOccurrences(of: NSHomeDirectory(), with: "~").prefix(300)))
    }

    var props: [String: Any] {
        lock.withLock {
            var p = values
            p["stages_ms"] = stages
            p["elapsed_ms"] = Int((CACurrentMediaTime() - start) * 1000)
            return p
        }
    }

    func write(to dir: URL) {
        var p = props
        p["version"] = Telemetry.version
        p["started_at"] = ISO8601DateFormatter().string(from: startedAt)
        if let data = try? JSONSerialization.data(withJSONObject: p, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent(".diag.json"))
        }
    }
}

enum Telemetry {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }

    /// The law in these regions requires asking for consent first, and on-by-default doesn't count as consent:
    /// the 27 EU countries + Iceland, Liechtenstein, Norway (EEA) + UK, Switzerland,
    /// plus France's overseas departments and Finland's Åland Islands (they have their own region codes,
    /// but EU rules apply to them too). Matches the backend's list for dropping stats
    /// (CONSENT_COUNTRIES). Mainland China isn't included.
    static let optInRegions: Set<String> = [
        "AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR", "DE", "GR", "HU", "IE", "IT", "LV", "LT", "LU", "MT", "NL",
        "PL", "PT", "RO", "SK", "SI", "ES", "SE", "IS", "LI", "NO", "GB", "CH", "RE", "GP", "MQ", "GF", "YT", "MF", "AX",
    ]

    /// The default when the user hasn't touched the switch: by the "Region" in System Settings, off in the regions above, on elsewhere
    static var defaultOn: Bool { !optInRegions.contains(Locale.current.region?.identifier ?? "") }

    /// The user turned the switch on themselves (not the default). From the regions above, the backend only accepts requests carrying this flag
    static var choseOn: Bool { UserDefaults.standard.object(forKey: "shareUsageData") as? Bool == true }

    /// Usage stats on or off
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "shareUsageData") as? Bool ?? defaultOn }
        set {
            // Turned off: what hasn't been sent won't be. From never chosen to on: the queue may hold events saved
            // up earlier (by older versions that were on by default); those weren't recorded after the user agreed,
            // so they mustn't go out with the "agreed" flag; clear them first
            let fresh = newValue && !choseOn
            UserDefaults.standard.set(newValue, forKey: "shareUsageData")
            if !newValue || fresh { queue.sync { pending = []; save() } }
        }
    }

    private static let queue = DispatchQueue(label: "sayhere.telemetry")
    nonisolated(unsafe) private static var pending: [[String: Any]] = load()
    nonisolated(unsafe) private static var flushing = false
    private static let maxQueued = 500

    private static var queueURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SayHere")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Say Here Dev has its own queue, not mixed with the release and test builds'
        return dir.appendingPathComponent(Storage.isDevBuild ? "telemetry-queue.here.say.mac.dev.json" : "telemetry-queue.json")
    }

    /// Records an event, sent in batches later
    static func record(_ type: String, _ props: [String: Any] = [:]) {
        guard enabled else { return }
        let ev: [String: Any] = ["type": type, "ts": ISO8601DateFormatter().string(from: Date()), "props": props]
        guard JSONSerialization.isValidJSONObject(ev) else { return }
        queue.async {
            pending.append(ev)
            if pending.count > maxQueued { pending.removeFirst(pending.count - maxQueued) }
            save()
        }
        flushSoon()
    }

    private static func flushSoon() {
        queue.asyncAfter(deadline: .now() + 2) { Task { await flush() } }
    }

    /// Sends the queued events (at most 50 at a time); on failure they stay for next time
    static func flush() async {
        guard enabled else { return }
        let batch: [[String: Any]] = queue.sync {
            guard !flushing, !pending.isEmpty else { return [] }
            flushing = true
            return Array(pending.prefix(50))
        }
        guard !batch.isEmpty else { return }
        // Success, or the batch itself is invalid (400 bad format, 413 too large):
        // either way remove it from the queue so it doesn't get stuck at the front being resent;
        // offline, 429 rate limited, 5xx (503 backend not configured, 502 database error): keep it for next time
        var ok = false
        var body: [String: Any] = ["events": batch]
        if choseOn { body["consent"] = true }
        do { _ = try await Backend.post("api/events", body, timeout: 10); ok = true }
        catch Backend.Failure.http(let code, _) where code == 400 || code == 413 { ok = true }
        catch {}
        queue.sync {
            flushing = false
            if ok {
                pending.removeFirst(min(batch.count, pending.count))
                save()
            }
        }
        if ok, queue.sync(execute: { !pending.isEmpty }) { await flush() }
    }

    private static func save() {
        if let data = try? JSONSerialization.data(withJSONObject: pending) { try? data.write(to: queueURL, options: .atomic) }
    }

    private static func load() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: queueURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr
    }

    /// At launch: record a launch event and send what didn't get sent last time
    static func appLaunched() {
        var arch = "arm64"
        #if arch(x86_64)
        arch = "x86_64"
        #endif
        // Off by default in this region and the user never turned it on: don't keep the events older versions saved up in the queue
        if !enabled { queue.sync { if !pending.isEmpty { pending = []; save() } } }
        record("app_launch", ["os": ProcessInfo.processInfo.operatingSystemVersionString, "locale": L.code, "arch": arch])
        CrashReporter.shared.start()
    }
}

/// Crashes and hangs: MetricKit summarizes them once a day; report them when received
final class CrashReporter: NSObject, MXMetricManagerSubscriber {
    static let shared = CrashReporter()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            // The backend only takes crash / hang; other diagnostics (CPU, abnormal disk writes) aren't reported
            guard let type = !(p.crashDiagnostics ?? []).isEmpty ? "crash" : !(p.hangDiagnostics ?? []).isEmpty ? "hang" : nil else { continue }
            // File paths in the call stacks may contain the user name: replace it with ~
            let json = String(decoding: p.jsonRepresentation().prefix(50_000), as: UTF8.self)
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
            Telemetry.record(type, ["payload": json])
        }
    }
}

/// "Send Feedback": the message + diagnostic records of the last few recordings;
/// the latest recording's screenshots and screen recording are attached only if the user checks the box
enum Feedback {
    /// The .diag.json of the last few recordings (newest first)
    static func recentDiagnostics(limit: Int = 10) -> [[String: Any]] {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(at: Storage.sessionsRoot, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent(".diag.json").path) }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        return dirs.prefix(limit).compactMap { d in
            guard let data = try? Data(contentsOf: d.appendingPathComponent(".diag.json")),
                  var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            obj["session"] = d.lastPathComponent
            return obj
        }
    }

    /// Sends it. attach: the latest recording's session folder (uploaded only if the user checked
    /// "Attach screenshots and screen recording"), files uploaded one by one directly to storage
    static func send(message: String, contact: String?, attach session: URL? = nil) async throws {
        var attachments: [String] = []
        if let session {
            // The backend takes at most 10 attachments: text and the screen recording first, then screenshots in order (not the -full originals)
            let all = ((try? FileManager.default.contentsOfDirectory(at: session, includingPropertiesForKeys: nil)) ?? [])
            // transcript.json is attached as a copy without "Your own rule" (the user's own words), deleted after uploading
            let transcriptURL = session.appendingPathComponent("transcript.json")
            let transcriptCopy = FileManager.default.fileExists(atPath: transcriptURL.path) ? TranscriptOutput.shareableCopy(of: transcriptURL) : nil
            defer { if let transcriptCopy { TranscriptOutput.removeShareableCopy(transcriptCopy, original: transcriptURL) } }
            let first = [all.first { $0.lastPathComponent == "session.md" }, transcriptCopy, all.first { $0.lastPathComponent == "rec.mp4" }]
                .compactMap { $0 }
            let listedShots = PostProcessor.shownShots(in: session)   // Screenshots of actions filtered out when re-transcribing aren't attached
            let shots = all.filter { f in
                guard f.lastPathComponent.range(of: #"^\d+\.jpg$"#, options: .regularExpression) != nil else { return false }
                guard let listedShots else { return true }
                return Int(f.deletingPathExtension().lastPathComponent).map(listedShots.contains) ?? false
            }
                .sorted { (Int($0.deletingPathExtension().lastPathComponent) ?? 0) < (Int($1.deletingPathExtension().lastPathComponent) ?? 0) }
            let files = Array((first + shots).prefix(10))
            for f in files {
                let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
                guard size > 0, size <= 50_000_000 else { continue }
                let type = f.pathExtension == "mp4" ? "video/mp4" : f.pathExtension == "jpg" ? "image/jpeg" : "text/plain"
                let r = try await Backend.post("api/feedback/upload-url", ["name": f.lastPathComponent, "type": type, "size": size], timeout: 10)
                guard let urlString = r["url"] as? String, let url = URL(string: urlString), let path = r["path"] as? String else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "PUT"
                req.setValue(type, forHTTPHeaderField: "Content-Type")
                let (_, resp) = try await URLSession.shared.upload(for: req, fromFile: f)
                if let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) { attachments.append(path) }
            }
        }
        var body: [String: Any] = ["message": message, "diagnostics": recentDiagnostics(), "attachments": attachments,
                                   "os": ProcessInfo.processInfo.operatingSystemVersionString]
        if let contact, !contact.isEmpty { body["contact"] = contact }
        _ = try await Backend.post("api/feedback", body, timeout: 20)
    }
}
