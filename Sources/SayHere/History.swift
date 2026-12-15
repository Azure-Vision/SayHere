import AppKit
import AVFoundation

/// 主窗口里的历史记录和使用统计。
/// - 历史：直接读 ~/.sayhere/ 里的录制目录（session.md、截图、transcript.json、events.jsonl），跟着自动清理走（默认留 7 天）。
/// - 统计：每段录制记一条数字（字数、时长、截图数、指了几处、粘贴到哪个 App），存在
///   ~/Library/Application Support/SayHere/usage.json。录制被清理后统计照样保留；这里不存说的话。
///   第一次打开时把已有的录制补记进去（补记的没有“粘贴到哪里”）。
struct HistoryItem: Identifiable, Equatable {
    let id: String              // 目录名@开始时间，和 UsageEntry.key 一样
    let dir: URL
    let date: Date
    var duration: Double        // 秒；0 = 不知道
    var speech: String          // 说的话（整理后），段落之间空一行
    var raw: String             // 整理前的原文（transcript.json 里的 raw），没整理过时和 speech 一样
    var shots: [URL]            // 局部截图 1.jpg 2.jpg …（按编号）
    var actions: Int            // session.md 里列出的操作行数
    var points: Int             // 用鼠标指了几处
    var app: String?            // 新版：粘贴到的 App；补记的：录制时操作最多的 App
    var bundleID: String?
    var pasted: Bool?           // true 已粘贴进输入框 / false 已复制（弹出结果卡片）/ nil 不知道
    var hasVideo: Bool
    var words: Int
    var typingSeconds: Double

    var sessionURL: URL { dir.appendingPathComponent("session.md") }
    var videoURL: URL { Storage.videoURL(in: dir) }
    /// 没说话、也没有截图（只有几个操作）：列表里显示成一行灰字
    var isEmpty: Bool { speech.isEmpty && shots.isEmpty }
}

struct UsageEntry: Codable, Equatable {
    var key: String             // 目录名@开始时间（目录名是 4 位随机编号，清理掉之后可能被新录制重用）
    var date: Date
    var words: Int
    var typingSeconds: Double   // 同样的字打出来大约要多久（秒）
    var duration: Double
    var shots: Int
    var points: Int
    var app: String? = nil
    var bundleID: String? = nil
    var pasted: Bool? = nil
    /// 整理删掉的口头禅、另外改了几处（Cleanup.swift）。2026-11 起才记，之前的没有（数据页就不显示这一块）
    var fillers: Int? = nil
    var fixes: Int? = nil
}

@MainActor
final class History: ObservableObject {
    static let shared = History()

    @Published private(set) var items: [HistoryItem] = []
    @Published private(set) var usage: [UsageEntry] = []
    @Published private(set) var loaded = false
    private var loading = false
    private var again = false

    private init() { usage = Self.loadUsage() }

    /// Say Here Dev 用自己的一份（usage.here.say.mac.dev.json），不和装着的正式版、测试版的统计混在一起
    static var usageURL: URL {
        Storage.modelsRoot.deletingLastPathComponent().appendingPathComponent(Storage.isDevBuild ? "usage.here.say.mac.dev.json" : "usage.json")
    }

    // MARK: 读取

    /// 重新扫一遍录制目录（后台进行）。主窗口打开时、录完一段、删掉一段后调用
    func reload() {
        guard !loading else { again = true; return }
        loading = true
        let counted = Set(usage.filter { $0.fillers != nil }.map(\.key))
        Task.detached(priority: .userInitiated) {
            let scanned = History.scan()
            // 整理改了什么：还没算过的录制在后台算一次（算过的记在 usage.json 里，不再算）
            var found: [String: Cleanup.Count] = [:]
            for i in scanned where !counted.contains(i.id) { found[i.id] = History.cleanup(i) }
            let cleanup = found
            await MainActor.run {
                let h = History.shared
                h.items = h.withUsage(scanned)
                h.backfill(scanned, cleanup: cleanup)
                h.loaded = true
                h.loading = false
                if h.again { h.again = false; h.reload() }
            }
        }
    }

    /// 历史条目补上统计里记着的“粘贴到哪里”、时长（新版录完时记下的，比从文件里推算的准）
    private func withUsage(_ scanned: [HistoryItem]) -> [HistoryItem] {
        let byKey = Dictionary(usage.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return scanned.map { item in
            guard let u = byKey[item.id] else { return item }
            var i = item
            if u.pasted != nil { i.app = u.app; i.bundleID = u.bundleID; i.pasted = u.pasted }
            if u.duration > 0 { i.duration = u.duration }
            return i
        }
    }

    /// 已有的录制里统计还没记的：补记（只有数字）；已记的还没有“整理改了什么”的，录制还在就补上
    private func backfill(_ scanned: [HistoryItem], cleanup: [String: Cleanup.Count]) {
        var changed = false
        for n in usage.indices where usage[n].fillers == nil {
            guard let c = cleanup[usage[n].key] else { continue }
            usage[n].fillers = c.fillers
            usage[n].fixes = c.fixes
            changed = true
        }
        let known = Set(usage.map(\.key))
        let missing = scanned.filter { !known.contains($0.id) && !$0.isEmpty }
        if !missing.isEmpty {
            usage += missing.map { i in
                var e = Self.entry(i)
                e.fillers = cleanup[i.id]?.fillers
                e.fixes = cleanup[i.id]?.fixes
                return e
            }
            usage.sort { $0.date < $1.date }
            changed = true
        }
        if changed { saveUsage() }
    }

    /// 这段录制整理前后的差别（没说话的返回 nil）
    /// 用户在结果卡片里改过字时，session.md 是改过的，整理当时的结果在 session.orig.md：用它，免得把用户自己的改动算成整理的
    nonisolated static func cleanup(_ i: HistoryItem) -> Cleanup.Count? {
        guard !i.speech.isEmpty else { return nil }
        let orig = (try? String(contentsOf: i.dir.appendingPathComponent("session.orig.md"), encoding: .utf8)).map { parseSession($0).0 }
        return Cleanup.count(raw: i.raw, polished: orig.flatMap { $0.isEmpty ? nil : $0 } ?? i.speech)
    }

    nonisolated static func entry(_ i: HistoryItem) -> UsageEntry {
        UsageEntry(key: i.id, date: i.date, words: i.words, typingSeconds: i.typingSeconds, duration: i.duration,
                   shots: i.shots.count, points: i.points, app: i.pasted == nil ? nil : i.app,
                   bundleID: i.pasted == nil ? nil : i.bundleID, pasted: i.pasted)
    }

    nonisolated static func scan() -> [HistoryItem] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Storage.sessionsRoot, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        return dirs.compactMap { item(at: $0) }.sorted { $0.date > $1.date }
    }

    /// 一个录制目录 → 一条历史。没有 session.md 的（还没处理完、处理失败的）不算
    nonisolated static func item(at dir: URL) -> HistoryItem? {
        guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              let md = try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8) else { return nil }
        let fm = FileManager.default
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let meta = (try? Data(contentsOf: dir.appendingPathComponent(".meta.json"))).flatMap { try? dec.decode(SessionMeta.self, from: $0) }
        let date = meta?.startedAt ?? (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let transcript = (try? Data(contentsOf: dir.appendingPathComponent("transcript.json"))).flatMap { try? dec.decode(TranscriptOutput.self, from: $0) }
        var (speech, actions) = parseSession(md)
        // 没说话时 session.md 里是一句提示（“没有录到说话……”），不当成说的话
        if transcript?.segments.isEmpty == true { speech = "" }
        let raw = transcript.map { joinSentences($0.segments.map { $0.raw ?? $0.text }) } ?? ""
        // 截图：N.jpg（不要 N-full.jpg、cover.jpg）
        let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var shots = files.compactMap { f -> (Int, URL)? in
            guard f.hasSuffix(".jpg"), let n = Int(f.dropLast(4)) else { return nil }
            return (n, dir.appendingPathComponent(f))
        }.sorted { $0.0 < $1.0 }.map(\.1)
        // 操作：数“指”了几处、操作最多的 App；时长按最后一句话 / 最后一个操作的时间估
        var points = 0, last = transcript?.segments.map(\.end).max() ?? 0
        var apps: [String: Int] = [:]
        var numbered = false, listedShots: Set<String> = []
        if let ev = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) {
            for line in ev.split(separator: "\n") {
                guard let e = try? dec.decode(InputEvent.self, from: Data(line.utf8)) else { continue }
                if e.kind == .point { points += 1 }
                if let a = e.app, !a.isEmpty { apps[a, default: 0] += 1 }
                last = max(last, e.endT ?? e.t)
                if let n = e.shot { numbered = true; if e.shown == true { listedShots.insert("\(n).jpg") } }
            }
        }
        // 记着截图编号的（新版）：重新转写时去掉的操作（以前的版本录的滚动、停住），截图文件还在，不算
        if numbered { shots = shots.filter { listedShots.contains($0.lastPathComponent) } }
        let words = countWords(speech)
        let video = Storage.videoURL(in: dir)
        return HistoryItem(id: dir.lastPathComponent + "@" + String(Int(date.timeIntervalSince1970)), dir: dir, date: date,
                           duration: last > 0 ? last + 0.5 : 0, speech: speech, raw: raw.isEmpty ? speech : raw, shots: shots,
                           actions: actions, points: points, app: apps.max { $0.value < $1.value }?.key, bundleID: nil, pasted: nil,
                           hasVideo: fm.fileExists(atPath: video.path), words: words.total, typingSeconds: words.typingSeconds)
    }

    /// session.md → 说的话（去掉操作行和最后那句读法说明）、操作行数
    nonisolated static func parseSession(_ md: String) -> (String, Int) {
        var paras: [String] = [], actions = 0
        for para in md.components(separatedBy: "\n\n") {
            let p = para.trimmingCharacters(in: .whitespacesAndNewlines)
            if p.isEmpty || p.contains("say.here/agent.md") || p.contains("/.sayhere/GUIDE.md") || p.contains("/.sayhere-dev/GUIDE.md") { continue }
            var lines: [String] = []
            for line in p.components(separatedBy: "\n") {
                if line.hasPrefix("> ") || line.hasPrefix("- ") { actions += 1 } else { lines.append(line) }
            }
            if !lines.isEmpty { paras.append(lines.joined(separator: "\n")) }
        }
        return (paras.joined(separator: "\n\n"), actions)
    }

    /// 把几句原文接起来：中日韩文字之间不加空格，其他加一个
    nonisolated static func joinSentences(_ parts: [String]) -> String {
        var out = ""
        for p in parts.map({ $0.trimmingCharacters(in: .whitespaces) }) where !p.isEmpty {
            if let a = out.unicodeScalars.last, let b = p.unicodeScalars.first, !(isCJK(a) && isCJK(b)) { out += " " }
            out += p
        }
        return out
    }

    nonisolated static func isCJK(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x3000...0x303F, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF: return true
        default: return false
        }
    }

    /// 字数：中日文按字数，其他语言按词数。打字时间按每分钟 40 个词、60 个汉字估算
    nonisolated static func countWords(_ s: String) -> (total: Int, typingSeconds: Double) {
        var cjk = 0, latin = 0, inWord = false
        for ch in s.unicodeScalars {
            if isCJK(ch) {
                if CharacterSet.letters.contains(ch) { cjk += 1 }
                inWord = false
            } else if CharacterSet.alphanumerics.contains(ch) {
                if !inWord { latin += 1; inWord = true }
            } else if ch != "'" && ch != "’" {
                inWord = false
            }
        }
        return (cjk + latin, Double(latin) / 40 * 60 + Double(cjk) / 60 * 60)
    }

    // MARK: 录完一段

    /// 录完、复制（或粘贴）之后调用：记下这段的统计，刷新列表。粘贴目标就是此刻在最前面的 App
    func recorded(dir: URL, pasted: Bool) {
        let front = NSWorkspace.shared.frontmostApplication
        let app = front?.localizedName, bundle = front?.bundleIdentifier
        Task.detached(priority: .utility) {
            guard var item = History.item(at: dir) else { return }
            if let d = try? await AVURLAsset(url: item.videoURL).load(.duration), d.seconds.isFinite, d.seconds > 0 { item.duration = d.seconds }
            item.pasted = pasted
            item.app = pasted ? app : nil
            item.bundleID = pasted ? bundle : nil
            var e = History.entry(item)
            let empty = item.isEmpty, cleanup = History.cleanup(item)
            // 试用的 5,000 字：用云端转写的录制报给后台（字数按整理后的文字数，和统计一样）
            let transcript = (try? Data(contentsOf: dir.appendingPathComponent("transcript.json")))
                .flatMap { try? JSONDecoder().decode(TranscriptOutput.self, from: $0) }
            if let t = transcript, t.model.hasPrefix("cloud-"), let id = PostProcessor.recordingID(in: dir), item.words > 0 {
                let words = item.words, seconds = item.duration, polished = t.polishModel != nil
                await MainActor.run { Account.shared.reportUsage(recording: id, words: words, seconds: seconds, polished: polished) }
            }
            e.fillers = cleanup?.fillers
            e.fixes = cleanup?.fixes
            let entry = e
            await MainActor.run {
                let h = History.shared
                h.usage.removeAll { $0.key == entry.key }
                if !empty { h.usage.append(entry) }
                h.saveUsage()
                h.reload()
            }
        }
    }

    // MARK: 删除

    /// 删掉一段录制：移到废纸篓（还能找回）。统计不变
    func delete(_ item: HistoryItem) {
        do {
            try FileManager.default.trashItem(at: item.dir, resultingItemURL: nil)
        } catch {
            try? FileManager.default.removeItem(at: item.dir)
        }
        items.removeAll { $0.id == item.id }
    }

    /// 删掉全部录制（移到废纸篓）。GUIDE.md 留着
    func deleteAll() {
        for i in items { try? FileManager.default.trashItem(at: i.dir, resultingItemURL: nil) }
        items = []
        reload()
    }

    // MARK: 统计

    struct Totals {
        var words = 0, recordings = 0, shots = 0, points = 0
        var savedMinutes = 0.0
        var weekWords = 0
        /// 最近 7 天每天说的字数（最早的在前）
        var days: [(date: Date, words: Int)] = []
        /// 粘贴到哪里：App 名、bundle ID、次数（多的在前）
        var apps: [(name: String, bundleID: String?, count: Int)] = []
        var pastedCount = 0
    }

    var totals: Totals {
        var t = Totals()
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var perDay: [Date: Int] = [:]
        var apps: [String: (String?, Int)] = [:]
        for u in usage {
            t.words += u.words
            t.recordings += 1
            t.shots += u.shots
            t.points += u.points
            t.savedMinutes += max(0, u.typingSeconds - u.duration) / 60
            let day = cal.startOfDay(for: u.date)
            perDay[day, default: 0] += u.words
            if let a = u.app, u.pasted == true {
                apps[a] = (u.bundleID ?? apps[a]?.0, (apps[a]?.1 ?? 0) + 1)
                t.pastedCount += 1
            }
        }
        t.days = (0..<7).reversed().compactMap { cal.date(byAdding: .day, value: -$0, to: today) }.map { ($0, perDay[$0] ?? 0) }
        t.weekWords = t.days.reduce(0) { $0 + $1.words }
        t.apps = apps.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.2 > $1.2 }
        return t
    }

    // MARK: 存取

    private static func loadUsage() -> [UsageEntry] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: usageURL), let list = try? dec.decode([UsageEntry].self, from: data) else { return [] }
        return list
    }

    private func saveUsage() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(usage) else { return }
        try? FileManager.default.createDirectory(at: Self.usageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.usageURL, options: .atomic)
    }

    /// 清空统计（不动录制）
    func resetUsage() {
        usage = []
        saveUsage()
    }
}
