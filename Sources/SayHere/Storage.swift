import Foundation

/// 存储位置与自动清理。
/// - 录制：~/.sayhere/<4 位随机编号>/   路径尽量短：session.md 里每张截图都写绝对路径，方便直接点开
///   （不进 Time Machine 备份）。Say Here Dev 放在 ~/.sayhere-dev（见 isDevBuild）
/// - 模型：~/Library/Application Support/SayHere/models/  （不参与清理）
enum Storage {
    static let appName = "SayHere"

    /// Say Here Dev（从源码编的，bundle id here.say.mac.dev，见 build.sh）：录制放在自己的 ~/.sayhere-dev，
    /// 自动清理只清这里，不碰装着的正式版 / 测试版的 ~/.sayhere，也不碰旧版本的目录
    static let isDevBuild = Bundle.main.bundleIdentifier == "here.say.mac.dev"

    static var sessionsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(isDevBuild ? ".sayhere-dev" : ".sayhere")
    }

    /// 设置里显示的录制位置
    static var sessionsRootDisplay: String { isDevBuild ? "~/.sayhere-dev" : "~/.sayhere" }

    /// 最近一次录制的 session.md（“粘贴上一次的结果”用；按修改时间，App 重开后也找得到）
    static func latestSessionMD() -> URL? {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .map { $0.appendingPathComponent("session.md") }
            // 什么都没录到的（只写了一句“没有录到内容”）不算
            .filter { fm.fileExists(atPath: $0.path) && !PostProcessor.capturedNothing(dir: $0.deletingLastPathComponent()) }
            .max {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
    }

    /// 旧版本的存放位置，里面已有的录制仍按同样规则清理
    static var legacySessionsRoots: [URL] {
        guard !isDevBuild else { return [] }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".AICap"), home.appendingPathComponent(".agentcapture"),
                caches.appendingPathComponent("AgentCapture").appendingPathComponent("sessions")]
    }

    /// 改名（AgentCapture → Say Here）前下载的转写模型（约 0.6GB）：把目录改名沿用，不重新下载。启动时同步执行（只是改名，很快）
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

    /// 改了 Bundle ID（com.agentcapture.app → here.say.mac）：把旧 ID 下的设置搬过来，只做一次。
    /// 顶栏图标位置、模型预热记录这类和安装位置有关的不搬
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

    /// 给 Agent 的读法说明：本地一份 ~/.sayhere/GUIDE.md（随 App 打包，内容固定，只在缺失或更新时复制过去）
    static var agentGuideURL: URL { sessionsRoot.appendingPathComponent("GUIDE.md") }

    /// 每次结果最后一行引用的读法说明：默认是官网上的地址（比本地绝对路径短）。
    /// 给读不了网页的 Agent 用，可以改回本地路径：defaults write here.say.mac guideReference local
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

    /// 会话目录里的完整录屏（旧版本叫 recording.mp4）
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
            rv.isExcludedFromBackup = true   // 录屏不进 Time Machine
            try? root.setResourceValues(rv)
        }
        // 4 位编号：小写字母 + 数字，去掉容易看混的 0/o/1/l（磁盘不区分大小写，所以不用大写）
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        var dir: URL
        repeat {
            dir = root.appendingPathComponent(String((0..<4).map { _ in alphabet.randomElement()! }))
        } while fm.fileExists(atPath: dir.path)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 清理策略（可用 `defaults write here.say.mac <key> <value>` 调整）

    static var keepDays: Double { UserDefaults.standard.object(forKey: "keepDays") as? Double ?? 7 }
    static var keepVideoDays: Double { UserDefaults.standard.object(forKey: "keepVideoDays") as? Double ?? 1 }
    static var maxTotalBytes: Int64 {
        let gb = UserDefaults.standard.object(forKey: "maxTotalGB") as? Double ?? 2
        return Int64(gb * 1_073_741_824)
    }

    /// 1) 超过 keepVideoDays 的录屏视频删除（其余文件保留）
    /// 2) 超过 keepDays 的整个会话删除
    /// 3) 总量超过 maxTotalBytes 时从最旧开始删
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
                    try? fm.removeItem(at: d.appendingPathComponent("recording.mp4"))   // 旧版本的文件名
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
    /// 结果末尾那句读法说明（“（以上用户一边操作一边口述，读法见 https://say.here/agent.md ）”）。video：录屏路径，没有截图时才写。
    /// 网址后面紧跟着括号或全角标点时，很多地方识别链接会把“）”也算进网址（用户遇到过），所以在网址后面补一个空格；
    /// 后面是句号、逗号、空白的不用补（识别链接时会去掉）
    static func footer(video: String? = nil) -> String {
        let s = video.map { L.t("out.footer", guideReference, $0) } ?? L.t("out.footerShort", guideReference)
        guard let r = s.range(of: guideReference), r.upperBound < s.endIndex else { return s }
        let next = s[r.upperBound]
        if next.isWhitespace || next == "." || next == "," { return s }
        return s.replacingCharacters(in: r, with: guideReference + " ")
    }
}
