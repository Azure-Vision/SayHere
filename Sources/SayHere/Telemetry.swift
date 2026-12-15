import AppKit
import MetricKit

// 使用情况和出错的收集（测试用户反馈“第一次用卡在转写中一直转圈”，我们之前完全看不到发生了什么）。
// 三层，都不含任何内容（不记转写文字、截图、窗口标题、App 名）：
// 1. RecordingDiag：每次录制的诊断记录（各步耗时、用了哪种转写、整理用的模型、怎么粘贴的、出错原因），写进会话目录的 .diag.json。
//    “发送反馈”时附上最近几次的。
// 2. Telemetry：匿名统计（设置里可开关；欧盟 / 欧洲经济区、英国、瑞士默认关，其他地区默认开）。每次录制、启动、出错、处理超过 30 秒还没完，各发一条事件到 say.here/api/events；
//    发不出去（断网、后台还没上线）就先存在本机队列里，下次再发，最多存 500 条。
// 3. CrashReporter：macOS 自带的 MetricKit，系统大约每天汇总一次本 App 的闪退、卡死，收到后作为事件上报。

/// 一次录制的诊断记录
final class RecordingDiag: @unchecked Sendable {
    /// 正在处理的这次录制（同一时间只处理一段）
    nonisolated(unsafe) static var current: RecordingDiag?

    private let lock = NSLock()
    private let start = CACurrentMediaTime()
    let startedAt = Date()
    private var stages: [String: Int] = [:]
    private var values: [String: Any] = ["transcriber": "none", "polish": "skipped", "paste": "none", "target": "agent"]

    /// 记下从按下结束到现在的毫秒数：stop（录屏收尾）、transcribe、shots（截图）、polish、total
    func mark(_ stage: String) {
        let ms = Int((CACurrentMediaTime() - start) * 1000)
        lock.withLock { stages[stage] = ms }
    }

    func set(_ key: String, _ value: Any) { lock.withLock { values[key] = value } }

    /// 这段录制的两个数（只是数，不带字）：结果里列出了几处指向（激光笔晃 / 绕圈，events.jsonl 里的 point；
    /// 被旁边的点击顶替、没列出来的 shown == false 不算，旧版本没有这个标记的算），
    /// 结果里说的话有几个字（中日文按字、其他按词，和试用字数、统计用的同一套：History.item → countWords）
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

    /// 出错原因：只留类型和简短说明，路径里的用户名换成 ~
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

    /// 这些地区的法律要求先征得同意，默认开不算同意：欧盟 27 国 + 冰岛、列支敦士登、挪威（欧洲经济区）+ 英国、瑞士，
    /// 外加法国的海外省和芬兰的奥兰群岛（它们有自己的地区代码，但同样适用欧盟的规定）。和后台丢弃统计的名单一致
    /// （CONSENT_COUNTRIES）。不含中国大陆。
    static let optInRegions: Set<String> = [
        "AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR", "DE", "GR", "HU", "IE", "IT", "LV", "LT", "LU", "MT", "NL",
        "PL", "PT", "RO", "SK", "SI", "ES", "SE", "IS", "LI", "NO", "GB", "CH", "RE", "GP", "MQ", "GF", "YT", "MF", "AX",
    ]

    /// 用户没动过开关时的默认值：按系统设置里的“地区”，上面这些地区默认关，其他默认开
    static var defaultOn: Bool { !optInRegions.contains(Locale.current.region?.identifier ?? "") }

    /// 用户自己把开关打开过（不是默认值）。后台对来自上面这些地区的请求只收带这个标记的
    static var choseOn: Bool { UserDefaults.standard.object(forKey: "shareUsageData") as? Bool == true }

    /// 匿名统计
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "shareUsageData") as? Bool ?? defaultOn }
        set {
            // 关掉：还没发的不发了。从没选过到打开：队列里可能有以前（默认开的老版本）攒下的事件，那些不是用户同意后记的，
            // 不能带着“已同意”的标记发出去，先清掉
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
        // Say Here Dev 的队列单独一份，不和正式版、测试版的混在一起
        return dir.appendingPathComponent(Storage.isDevBuild ? "telemetry-queue.here.say.mac.dev.json" : "telemetry-queue.json")
    }

    /// 记一条事件，稍后批量发出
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

    /// 把队列里的事件发出去（一次最多 50 条）；失败就留着下次再发
    static func flush() async {
        guard enabled else { return }
        let batch: [[String: Any]] = queue.sync {
            guard !flushing, !pending.isEmpty else { return [] }
            flushing = true
            return Array(pending.prefix(50))
        }
        guard !batch.isEmpty else { return }
        // 成功，或者这一批本身就不合格（400 格式不对、413 太大）：都从队列里拿掉，免得一直卡在队首重发；
        // 断网、429 限流、5xx（503 后台没配好、502 数据库出错）：留着下次再发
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

    /// 启动时：记一条启动事件，发出上次没发完的
    static func appLaunched() {
        var arch = "arm64"
        #if arch(x86_64)
        arch = "x86_64"
        #endif
        // 这个地区默认关、用户也没打开过：老版本攒在队列里的事件不留
        if !enabled { queue.sync { if !pending.isEmpty { pending = []; save() } } }
        record("app_launch", ["os": ProcessInfo.processInfo.operatingSystemVersionString, "locale": L.code, "arch": arch])
        CrashReporter.shared.start()
    }
}

/// 闪退、卡死：MetricKit 每天汇总一次，收到就上报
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
            // 后台只收 crash / hang；其他诊断（CPU、磁盘写入异常）不报
            guard let type = !(p.crashDiagnostics ?? []).isEmpty ? "crash" : !(p.hangDiagnostics ?? []).isEmpty ? "hang" : nil else { continue }
            // 调用栈里的文件路径可能带用户名：换成 ~
            let json = String(decoding: p.jsonRepresentation().prefix(50_000), as: UTF8.self)
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
            Telemetry.record(type, ["payload": json])
        }
    }
}

/// “发送反馈”：留言 + 最近几次录制的诊断记录；用户勾选了才附上最近一次录制的截图和录屏
enum Feedback {
    /// 最近几次录制的 .diag.json（新的在前）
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

    /// 发送。attach：最近一次录制的会话目录（用户勾选了“附上截图和录屏”才传），文件逐个直传到存储
    static func send(message: String, contact: String?, attach session: URL? = nil) async throws {
        var attachments: [String] = []
        if let session {
            // 后台最多收 10 个附件：先放文字和录屏，再按顺序放截图（不放 -full 原图）
            let all = ((try? FileManager.default.contentsOfDirectory(at: session, includingPropertiesForKeys: nil)) ?? [])
            // transcript.json 附去掉“我的要求”（用户自己写的话）的副本，传完删掉
            let transcriptURL = session.appendingPathComponent("transcript.json")
            let transcriptCopy = FileManager.default.fileExists(atPath: transcriptURL.path) ? TranscriptOutput.shareableCopy(of: transcriptURL) : nil
            defer { if let transcriptCopy { TranscriptOutput.removeShareableCopy(transcriptCopy, original: transcriptURL) } }
            let first = [all.first { $0.lastPathComponent == "session.md" }, transcriptCopy, all.first { $0.lastPathComponent == "rec.mp4" }]
                .compactMap { $0 }
            let listedShots = PostProcessor.shownShots(in: session)   // 重新转写时筛掉的操作的截图不附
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
