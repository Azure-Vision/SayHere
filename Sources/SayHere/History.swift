import AppKit
import AVFoundation

/// History and usage stats in the main window.
/// - History: read the recording folders in ~/.sayhere/ directly (session.md, screenshots, transcript.json, events.jsonl);
///   follows automatic cleanup (kept 7 days by default).
/// - Stats: one entry of numbers per recording (word count, duration, screenshot count, how many points, which app it was pasted into), stored in
///   ~/Library/Application Support/SayHere/usage.json. Stats stay after recordings are cleaned up; nothing said is stored here.
///   On first open, existing recordings are backfilled (backfilled ones have no "pasted into").
struct HistoryItem: Identifiable, Equatable {
    let id: String              // folder name@start time, same as UsageEntry.key
    let dir: URL
    let date: Date
    var duration: Double        // seconds; 0 = unknown
    var speech: String          // what was said (after cleanup), a blank line between paragraphs
    var raw: String             // original text before cleanup (raw in transcript.json); same as speech if not cleaned up
    var shots: [URL]            // partial screenshots 1.jpg 2.jpg … (by number)
    var actions: Int            // number of action lines listed in session.md
    var points: Int             // how many places were pointed at with the mouse
    var app: String?            // new: the app it was pasted into; backfilled: the app with the most actions during recording
    var bundleID: String?
    var pasted: Bool?           // true pasted into the field / false copied (result card shown) / nil unknown
    var hasVideo: Bool
    var words: Int
    var typingSeconds: Double

    var sessionURL: URL { dir.appendingPathComponent("session.md") }
    var videoURL: URL { Storage.videoURL(in: dir) }
    /// No speech and no screenshots (only a few actions): shown as one gray line in the list
    var isEmpty: Bool { speech.isEmpty && shots.isEmpty }
}

struct UsageEntry: Codable, Equatable {
    var key: String             // folder name@start time (folder names are 4-digit random IDs, may be reused by new recordings after cleanup)
    var date: Date
    var words: Int
    var typingSeconds: Double   // about how long typing the same words would take (seconds)
    var duration: Double
    var shots: Int
    var points: Int
    var app: String? = nil
    var bundleID: String? = nil
    var pasted: Bool? = nil
    /// Filler words removed by cleanup and other edits (Cleanup.swift). Only recorded since 2026-11, none before (the stats page then hides this section)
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

    /// Say Here Dev uses its own copy (usage.here.say.mac.dev.json), so it doesn't mix with the stats of the installed release and test builds
    static var usageURL: URL {
        Storage.modelsRoot.deletingLastPathComponent().appendingPathComponent(Storage.isDevBuild ? "usage.here.say.mac.dev.json" : "usage.json")
    }

    // MARK: Loading

    /// Rescan the recording folders (in the background). Called when the main window opens, after a recording, after deleting one
    func reload() {
        guard !loading else { again = true; return }
        loading = true
        let counted = Set(usage.filter { $0.fillers != nil }.map(\.key))
        Task.detached(priority: .userInitiated) {
            let scanned = History.scan()
            // What cleanup changed: compute once in the background for recordings not yet computed (computed ones are stored in usage.json and not recomputed)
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

    /// Fill history entries with "pasted into" and duration from the stats (recorded by newer versions when the recording finished,
    /// more accurate than inferring from files)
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

    /// Existing recordings missing from the stats: backfill them (numbers only); for entries without "what cleanup changed",
    /// fill it in if the recording is still there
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

    /// The difference before and after cleanup for this recording (nil if nothing was said)
    /// If the user edited the text in the result card, session.md has the edits and cleanup's result at the time is in session.orig.md:
    /// use that, so the user's own edits don't count as cleanup's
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

    /// One recording folder → one history entry. Folders without session.md (still processing, or failed) don't count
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
        // With no speech, session.md has a notice ("No speech was recorded…"); don't treat it as speech
        if transcript?.segments.isEmpty == true { speech = "" }
        let raw = transcript.map { joinSentences($0.segments.map { $0.raw ?? $0.text }) } ?? ""
        // Screenshots: N.jpg (not N-full.jpg, cover.jpg)
        let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var shots = files.compactMap { f -> (Int, URL)? in
            guard f.hasSuffix(".jpg"), let n = Int(f.dropLast(4)) else { return nil }
            return (n, dir.appendingPathComponent(f))
        }.sorted { $0.0 < $1.0 }.map(\.1)
        // Actions: count how many places were "pointed at" and the app with the most actions; duration estimated from the last sentence / last action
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
        // With screenshot numbers recorded (newer versions): actions removed on retranscription (scrolls and pauses recorded by older versions) don't count,
        // even though the screenshot files remain
        if numbered { shots = shots.filter { listedShots.contains($0.lastPathComponent) } }
        let words = countWords(speech)
        let video = Storage.videoURL(in: dir)
        return HistoryItem(id: dir.lastPathComponent + "@" + String(Int(date.timeIntervalSince1970)), dir: dir, date: date,
                           duration: last > 0 ? last + 0.5 : 0, speech: speech, raw: raw.isEmpty ? speech : raw, shots: shots,
                           actions: actions, points: points, app: apps.max { $0.value < $1.value }?.key, bundleID: nil, pasted: nil,
                           hasVideo: fm.fileExists(atPath: video.path), words: words.total, typingSeconds: words.typingSeconds)
    }

    /// session.md → what was said (without action lines and the reading note at the end), number of action lines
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

    /// Join original sentences: no space between CJK characters, one space otherwise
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

    /// Word count: by character for Chinese and Japanese, by word for other languages. Typing time estimated at 40 words or 60 Chinese characters per minute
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

    // MARK: After a recording

    /// Called after recording and copying (or pasting): record this recording's stats and refresh the list. The paste target is the frontmost app right now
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
            // The trial's 5,000 words: report recordings that used cloud transcription to the backend (word count from the cleaned-up text, same as the stats)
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

    // MARK: Deleting

    /// Delete one recording: move it to the Trash (still recoverable). Stats unchanged
    func delete(_ item: HistoryItem) {
        do {
            try FileManager.default.trashItem(at: item.dir, resultingItemURL: nil)
        } catch {
            try? FileManager.default.removeItem(at: item.dir)
        }
        items.removeAll { $0.id == item.id }
    }

    /// Delete all recordings (move to the Trash). GUIDE.md is kept
    func deleteAll() {
        for i in items { try? FileManager.default.trashItem(at: i.dir, resultingItemURL: nil) }
        items = []
        reload()
    }

    // MARK: Stats

    struct Totals {
        var words = 0, recordings = 0, shots = 0, points = 0
        var savedMinutes = 0.0
        var weekWords = 0
        /// Words spoken per day over the last 7 days (oldest first)
        var days: [(date: Date, words: Int)] = []
        /// Where it was pasted: app name, bundle ID, count (most first)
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

    // MARK: Storage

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

    /// Clear the stats (recordings untouched)
    func resetUsage() {
        usage = []
        saveUsage()
    }
}
