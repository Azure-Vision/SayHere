import Foundation

/// Storage locations and automatic cleanup.
/// - Recordings: ~/.sayhere/<4-character random ID>/   path kept as short as possible: session.md writes the absolute path of every screenshot so it
///   can be opened directly
///   (excluded from Time Machine backups). Say Here Dev uses ~/.sayhere-dev (see isDevBuild)
/// - Models: ~/Library/Application Support/SayHere/models/  (not cleaned up)
enum Storage {
    static let appName = "SayHere"

    /// Say Here Dev (built from source, bundle id here.say.mac.dev, see build.sh): recordings go in its own ~/.sayhere-dev,
    /// and automatic cleanup only cleans there, never touching the installed release / test build's ~/.sayhere or older versions' folders
    static let isDevBuild = Bundle.main.bundleIdentifier == "here.say.mac.dev"

    static var sessionsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(isDevBuild ? ".sayhere-dev" : ".sayhere")
    }

    /// Recording location shown in Settings
    static var sessionsRootDisplay: String { isDevBuild ? "~/.sayhere-dev" : "~/.sayhere" }

    /// session.md of the latest recording (for "Paste Last Result"; by modification time, so it's found after the app reopens too)
    static func latestSessionMD() -> URL? {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .map { $0.appendingPathComponent("session.md") }
            // Ones where nothing was recorded (only the line "Nothing recorded") don't count
            .filter { fm.fileExists(atPath: $0.path) && !PostProcessor.capturedNothing(dir: $0.deletingLastPathComponent()) }
            .max {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
    }

    /// Storage locations of older versions; recordings already there are still cleaned up by the same rules
    static var legacySessionsRoots: [URL] {
        guard !isDevBuild else { return [] }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".AICap"), home.appendingPathComponent(".agentcapture"),
                caches.appendingPathComponent("AgentCapture").appendingPathComponent("sessions")]
    }

    /// Transcription models downloaded before the rename (AgentCapture → Say Here) (about 0.6GB): rename the folder and keep using it,
    /// no re-download. Runs synchronously at launch (just a rename, fast)
    static func migrateLegacyModels() {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = support.appendingPathComponent("AgentCapture"), new = support.appendingPathComponent(appName)
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { return }
        try? fm.moveItem(at: old, to: new)
    }

    static var modelsRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent(appName).appendingPathComponent("models")
    }

    /// Bundle ID changed (com.agentcapture.app → here.say.mac): move the settings over from the old ID, only once.
    /// Things tied to the install location, like the menu bar icon position and model warm-up records, aren't moved
    static func migrateLegacyDefaults() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "migratedLegacyDefaults") else { return }
        d.set(true, forKey: "migratedLegacyDefaults")
        guard let old = d.persistentDomain(forName: "com.agentcapture.app") else { return }
        for (k, v) in old where d.object(forKey: k) == nil
            && !k.hasPrefix("NS") && !k.hasPrefix("Apple") && !["placedStatusItem", "prewarmedModel", "askedAccessibility"].contains(k) {
            d.set(v, forKey: k)
        }
    }

    /// Reading guide for agents: a local copy at ~/.sayhere/GUIDE.md (bundled with the app, fixed content, only copied over when missing or updated)
    static var agentGuideURL: URL { sessionsRoot.appendingPathComponent("GUIDE.md") }

    /// The reading guide referenced on the last line of every result: by default the address on the website (shorter than a local absolute path).
    /// For agents that can't read web pages it can be switched back to the local path: defaults write here.say.mac guideReference local
    static var guideReference: String {
        UserDefaults.standard.string(forKey: "guideReference") == "local" ? agentGuideURL.path : "https://say.here/agent.md"
    }

    static func installGuideIfNeeded() {
        let src = Bundle.main.url(forResource: "AGENT_GUIDE", withExtension: "md")
            ?? URL(fileURLWithPath: "/Applications/Say Here.app/Contents/Resources/AGENT_GUIDE.md")
        guard let data = try? Data(contentsOf: src) else { return }
        if (try? Data(contentsOf: agentGuideURL)) == data { return }
        try? FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
        try? data.write(to: agentGuideURL, options: .atomic)
    }

    /// The full screen recording in the session folder (called recording.mp4 in older versions)
    static func videoURL(in dir: URL) -> URL {
        let rec = dir.appendingPathComponent("rec.mp4"), old = dir.appendingPathComponent("recording.mp4")
        return !FileManager.default.fileExists(atPath: rec.path) && FileManager.default.fileExists(atPath: old.path) ? old : rec
    }

    static func newSessionDir() throws -> URL {
        let fm = FileManager.default
        var root = sessionsRoot
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        if (try? root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) != true {
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true   // screen recordings aren't backed up by Time Machine
            try? root.setResourceValues(rv)
        }
        // 4-character ID: lowercase letters + digits, without the easily confused 0/o/1/l (the disk is case-insensitive, so no uppercase)
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        var dir: URL
        repeat {
            dir = root.appendingPathComponent(String((0..<4).map { _ in alphabet.randomElement()! }))
        } while fm.fileExists(atPath: dir.path)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Cleanup policy (adjustable with `defaults write here.say.mac <key> <value>`)

    static var keepDays: Double { UserDefaults.standard.object(forKey: "keepDays") as? Double ?? 7 }
    static var keepVideoDays: Double { UserDefaults.standard.object(forKey: "keepVideoDays") as? Double ?? 1 }
    static var maxTotalBytes: Int64 {
        let gb = UserDefaults.standard.object(forKey: "maxTotalGB") as? Double ?? 2
        return Int64(gb * 1_073_741_824)
    }

    /// 1) Screen recording videos older than keepVideoDays are deleted (other files kept)
    /// 2) Whole sessions older than keepDays are deleted
    /// 3) When the total exceeds maxTotalBytes, delete starting from the oldest
    static func cleanup(excluding active: URL? = nil) {
        let fm = FileManager.default
        let now = Date()
        var alive: [(url: URL, date: Date, size: Int64)] = []
        for root in [sessionsRoot] + legacySessionsRoots {
            guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey],
                                                         options: [.skipsHiddenFiles]) else { continue }
            for d in dirs where d.standardizedFileURL != active?.standardizedFileURL {
                guard (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let date = (try? d.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
                let age = now.timeIntervalSince(date) / 86_400
                if age > keepDays {
                    try? fm.removeItem(at: d)
                    continue
                }
                if age > keepVideoDays {
                    try? fm.removeItem(at: d.appendingPathComponent("rec.mp4"))
                    try? fm.removeItem(at: d.appendingPathComponent("recording.mp4"))   // older versions' file name
                }
                alive.append((d, date, directorySize(d)))
            }
        }
        var total = alive.reduce(0) { $0 + $1.size }
        for item in alive.sorted(by: { $0.date < $1.date }) where total > maxTotalBytes {
            try? fm.removeItem(at: item.url)
            total -= item.size
        }
    }

    static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var sum: Int64 = 0
        for case let f as URL in e {
            sum += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return sum
    }
}

extension Storage {
    /// The reading note at the end of results ("(Above: what the user said while operating the screen. How to read it:
    /// https://say.here/agent.md)"). video: screen recording path, only written when there are no screenshots.
    /// When the URL is directly followed by a bracket or full-width punctuation, many link detectors include the ")" / "）" in the URL
    /// (users have run into this), so add a space after the URL;
    /// not needed before a period, comma or whitespace (link detection drops those)
    static func footer(video: String? = nil) -> String {
        let s = video.map { L.t("out.footer", guideReference, $0) } ?? L.t("out.footerShort", guideReference)
        guard let r = s.range(of: guideReference), r.upperBound < s.endIndex else { return s }
        let next = s[r.upperBound]
        if next.isWhitespace || next == "." || next == "," { return s }
        return s.replacingCharacters(in: r, with: guideReference + " ")
    }
}
