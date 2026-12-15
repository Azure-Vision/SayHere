import AppKit
import Foundation
import SQLite3

/// 一键导入词表：从这台 Mac 上别的听写软件、系统“文本替换”、文件或一段粘贴的文字里把词带过来（界面见 VocabularyImportSheet）。
/// 别的软件的数据只读不写：数据库先整个复制到临时文件夹再打开（只读打开 SQLite 也会建 / 改 -shm），用完删掉。
///
/// 各软件的本地格式（2026-11 查的，版本变了可能会变；读不出来时界面上会提示改用文件或粘贴）：
/// - Wispr Flow：~/Library/Application Support/Wispr Flow/flow.sqlite，表 Dictionary（phrase、replacement、isSnippet、isDeleted）。
///   只有 phrase 是一个词；phrase + replacement 是替换规则（听到 phrase 写成 replacement）；isSnippet = 1 是文本片段。本机实测。
/// - Typeless：词表只存在它的服务器上（/user/dictionary/list），本机 typeless.db 只有加密的历史记录，没有副本可读。本机实测。
/// - Superwhisper：偏好 com.superduper.superwhisper 的 appFolderDirectory（没设时 ~/Documents，新版默认 ~/superwhisper）下
///   superwhisper/settings/settings.json：vocabulary（字符串，或带 text 的对象）、replacements（{original, with}）。按公开资料。
/// - VoiceInk：~/Library/Application Support/com.prakashjoshipax.VoiceInk/dictionary.store（2.x）和 default.store（更早），
///   SwiftData 的 SQLite：ZVOCABULARYWORD.ZWORD、ZWORDREPLACEMENT.ZORIGINALTEXT（逗号隔开的几种写法）→ ZREPLACEMENTTEXT；
///   再早的版本在偏好 com.prakashjoshipax.VoiceInk 里：CustomDictionaryItems / CustomVocabularyItems（JSON，[{word}]）、wordReplacements（字典）。按开源代码。
/// - Aqua Voice：~/Library/Application Support/Aqua Voice/settings.json：dictionary（字符串）、replacements（{from, to}）。按公开资料。
/// - Willow Voice（com.seewillow.WillowMac）：词表（Glossary，个人 + 团队）和快捷短语都在服务器上，App 定时取回放在内存里，
///   本机保存的 JSON（preferences.json 等）里没有词表，界面也写着“离线时词表不起作用”。按 2.6.17 官方安装包里的程序确认，未装。
///   官方没有导出（帮助中心只有 App 里的 Dictionary 页面，没有网页版、没有 CSV、没有打开词表页的链接）。
/// 词表只在网上的（Typeless、Willow Voice）：装了才列出来（和别的软件一样），点了走引导：打开它的 Dictionary 页面，复制，粘贴
/// （parsePasted 去掉一起复制进来的界面文字）。
/// - Voice Cursor：~/Library/Application Support/VoiceCursor/voicecursor*.sqlite，表 dictionary_items（word、replacement、type）。本机实测（空表）。
/// - 系统文本替换：NSSpellChecker.shared.userReplacementsDictionary（输入 → 替换成）。本机实测。
///
/// 词表只收“词”：替换规则只带走改成的写法（转写时往这个写法上靠），文本片段不收；长短语、整句默认不勾。
enum VocabImport {

    // MARK: - 读出来的东西

    /// 一条：term 进词表；original 是替换规则里原来的写法（只用来显示“替换 xxx”）
    struct Entry: Hashable, Sendable {
        var term: String
        var original: String? = nil
    }

    /// 一个来源里读出来的全部
    struct Scan: Sendable {
        var entries: [Entry] = []
        var snippets = 0   // 文本片段（说一个短语插入一大段），词表不收
    }

    enum Failure: Error, Sendable {
        case notFound              // 没找到它存的词
        case cloudOnly             // 词表只在它的服务器上
        case unreadable(String)    // 读不出来 / 格式变了（附技术细节）
        case noAccess              // 系统不让读（文稿等文件夹没授权）
        case tooBig                // 文件太大，不像词表（见 maxFileSize）
    }

    /// 导入的文件、别的软件的 JSON 设置最大多少：词表文件一般只有几 KB，再大多半选错了文件（日志、整个导出）
    static let maxFileSize = 2 * 1024 * 1024
    /// 预览里最多列多少条（词表本来最多 maxTerms 个，列太多界面会卡）
    static let maxCandidates = 1000

    // MARK: - 来源

    enum App: String, CaseIterable, Identifiable, Sendable {
        case wisprFlow, typeless, superwhisper, voiceInk, aquaVoice, willowVoice, voiceCursor

        var id: String { rawValue }

        /// 词表只存在它的服务器上（本机没有副本）：导入走“打开它的词表页面 → 复制 → 粘贴”
        var keepsWordsOnline: Bool { self == .typeless || self == .willowVoice }
        /// 词表页不让全选复制（Willow 实测：Edit → Select All 是灰的，⌘A ⌘C 剪贴板不变）：引导用户打开词表页，
        /// 我们用辅助功能读页面上的词（WindowWordReader），读不到时截图识别
        var readsWindow: Bool { self == .typeless || self == .willowVoice }

        /// 软件名（导入来源列表里要显示，这是唯一写竞品名字的地方）
        var name: String {
            switch self {
            case .wisprFlow: return "Wispr Flow"
            case .typeless: return "Typeless"
            case .superwhisper: return "Superwhisper"
            case .voiceInk: return "VoiceInk"
            case .aquaVoice: return "Aqua Voice"
            case .willowVoice: return "Willow Voice"
            case .voiceCursor: return "Voice Cursor"
            }
        }

        var bundleIDs: [String] {
            switch self {
            case .wisprFlow: return ["com.electron.wispr-flow"]
            case .typeless: return ["now.typeless.desktop"]
            case .superwhisper: return ["com.superduper.superwhisper", "com.superduper.superwhisper-setapp"]
            case .voiceInk: return ["com.prakashjoshipax.VoiceInk"]
            case .aquaVoice: return ["com.electron.aqua-voice"]
            case .willowVoice: return ["com.seewillow.WillowMac"]
            case .voiceCursor: return ["com.signalratio.voicecursor.app.osx"]
            }
        }

        /// ~/Library/Application Support 下它的数据文件夹（有这个文件夹就算用过，哪怕软件已经删了）
        var supportFolder: String {
            switch self {
            case .wisprFlow: return "Wispr Flow"
            case .typeless: return "Typeless"
            case .superwhisper: return "superwhisper"
            case .voiceInk: return "com.prakashjoshipax.VoiceInk"
            case .aquaVoice: return "Aqua Voice"
            case .willowVoice: return "com.seewillow.WillowMac"
            case .voiceCursor: return "VoiceCursor"
            }
        }
    }

    /// 读数据的地方：平时是当前用户；测试时换成一个假的 home（偏好直接读 <home>/Library/Preferences/<域>.plist）
    struct Env: @unchecked Sendable {
        var home: URL
        var isReal: Bool

        static var real: Env { Env(home: FileManager.default.homeDirectoryForCurrentUser, isReal: true) }
        static func fake(_ home: URL) -> Env { Env(home: home, isReal: false) }

        var support: URL { home.appendingPathComponent("Library/Application Support", isDirectory: true) }

        /// 别的软件的偏好（只读）
        func defaults(_ domain: String) -> [String: Any]? {
            if isReal { return UserDefaults.standard.persistentDomain(forName: domain) }
            return NSDictionary(contentsOf: home.appendingPathComponent("Library/Preferences/\(domain).plist")) as? [String: Any]
        }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        /// 系统要用户授权才能读的地方：文稿、桌面、下载、iCloud 云盘、Dropbox / Google Drive 这类（Library/CloudStorage）、
        /// 别的 App 的容器、外接和网络磁盘。一碰系统就会弹授权框，只在用户点了这个来源以后才读。
        /// 路径里的符号链接一级一级解析（~/superwhisper 可能链到 Dropbox 里），解析时不进受保护的地方
        func isProtected(_ url: URL) -> Bool {
            // home 本身不受保护，可以整个解析。用 realpath：URL.resolvingSymlinksInPath 会把 /private 去掉，和下面一级级解析的对不上
            let homePath = realpath(home.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? home.standardizedFileURL.path
            let inHome = ["Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music", "Library/Mobile Documents",
                          "Library/CloudStorage", "Library/Containers", "Library/Group Containers"].map { homePath + "/" + $0 }
            func protected(_ p: String) -> Bool {
                (inHome + ["/Volumes", "/Network", "/net"]).contains { p == $0 || p.hasPrefix($0 + "/") }
            }
            // 不用 standardizedFileURL / resolvingSymlinksInPath：它们会把 /private 去掉（/private/tmp 变成 /tmp，又是个链接）
            func parts(_ p: String) -> [String] { p.split(separator: "/").map(String.init) }
            var resolved: [String] = []        // 已经走过、解析好的各级
            var rest = parts(url.path)         // 还没走的
            var hops = 0
            while !rest.isEmpty {
                let c = rest.removeFirst()
                if c == "." { continue }
                if c == ".." { _ = resolved.popLast(); continue }
                let next = "/" + (resolved + [c]).joined(separator: "/")
                if protected(next) { return true }
                if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                    hops += 1
                    if hops > 32 { return true }   // 链接绕圈：当成要授权的，不碰
                    if dest.hasPrefix("/") { resolved = [] }   // 相对链接从链接所在的文件夹算
                    rest = parts(dest) + rest
                    continue
                }
                resolved.append(c)
            }
            return false
        }
    }

    /// 导入面板里列哪些软件：这台 Mac 上装着的（按实际装了的 App 来，每行用它自己的图标）。
    /// 卸载了、只留着数据的不列。测试用的假 home 没法看装没装，按有没有它的数据算
    static func detect(_ env: Env) -> [App] {
        App.allCases.filter { app in
            if env.isReal { return installedURL(app) != nil }
            if env.exists(env.support.appendingPathComponent(app.supportFolder)) { return true }
            // ~/superwhisper 只看链接本身，不跟进去（可能链到要授权的地方）
            if app == .superwhisper, (try? FileManager.default.attributesOfItem(atPath: env.home.appendingPathComponent("superwhisper").path)) != nil { return true }
            return app.bundleIDs.contains(where: { !(env.defaults($0) ?? [:]).isEmpty })
        }
    }

    /// 装在这台 Mac 上的位置（没装返回 nil）。系统记着的位置可能已经删了、在废纸篓里，或是卸下的安装盘，这些不算
    static func installedURL(_ app: App) -> URL? {
        let fm = FileManager.default
        for id in app.bundleIDs {
            for url in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
            where fm.fileExists(atPath: url.path) && !url.path.contains("/.Trash/") {
                return url
            }
        }
        return nil
    }

    /// 打开它（引导导入的第一步）。没有打开词表页面的公开链接，只能打开 App，词表页面由用户自己点进去
    static func openApp(_ app: App) {
        guard let url = installedURL(app) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// 它自己的图标（从装着的 .app 里取）
    static func icon(_ app: App) -> NSImage? {
        installedURL(app).map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    /// 读一个软件的词表。allowProtected = false 时不碰文稿等受保护的文件夹（打开导入面板时先数一遍用），
    /// 那样的来源抛 NeedsAccess，由用户点了再读
    static func read(_ app: App, env: Env, allowProtected: Bool = true) throws -> Scan {
        switch app {
        case .wisprFlow: return try wisprFlow(env)
        case .typeless: throw Failure.cloudOnly
        case .superwhisper: return try superwhisper(env, allowProtected: allowProtected)
        case .voiceInk: return try voiceInk(env)
        case .aquaVoice: return try aquaVoice(env)
        case .willowVoice: return try willowVoice(env)
        case .voiceCursor: return try voiceCursor(env)
        }
    }

    /// 读 superwhisper 要碰文稿文件夹：先不读，等用户点
    struct NeedsAccess: Error {}

    // MARK: - 各软件

    private static func wisprFlow(_ env: Env) throws -> Scan {
        let db = env.support.appendingPathComponent("Wispr Flow/flow.sqlite")
        guard env.exists(db) else { throw Failure.notFound }
        guard let rows = try SQLiteRead.rows(db, table: "Dictionary", columns: ["phrase", "replacement", "isSnippet", "isDeleted"], required: ["phrase"]) else {
            throw Failure.unreadable("no Dictionary table")
        }
        var scan = Scan()
        for r in rows where !r.bool("isDeleted") {
            guard let phrase = r.string("phrase") else { continue }
            if r.bool("isSnippet") { scan.snippets += 1; continue }
            if let to = r.string("replacement") {
                scan.entries.append(Entry(term: to, original: phrase))
            } else {
                scan.entries.append(Entry(term: phrase))
            }
        }
        return scan
    }

    private static func superwhisper(_ env: Env, allowProtected: Bool) throws -> Scan {
        let prefs = App.superwhisper.bundleIDs.lazy.compactMap { env.defaults($0) }.first ?? [:]
        var roots: [URL] = []
        if let dir = prefs["appFolderDirectory"] as? String, !dir.isEmpty {
            let base = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
            roots += [base.appendingPathComponent("superwhisper"), base]
        }
        roots += [env.home.appendingPathComponent("superwhisper"), env.home.appendingPathComponent("Documents/superwhisper")]
        var skipped = false
        for root in roots {
            let file = root.appendingPathComponent("settings/settings.json")
            if !allowProtected, env.isProtected(file) { skipped = true; continue }
            guard env.exists(file) else { continue }
            let obj = try readJSONObject(file)
            var scan = Scan()
            for v in obj["vocabulary"] as? [Any] ?? [] {
                if let t = v as? String ?? (v as? [String: Any]).flatMap({ str($0, ["text", "word", "term", "value"]) }) {
                    scan.entries.append(Entry(term: t))
                }
            }
            for case let d as [String: Any] in obj["replacements"] as? [Any] ?? [] {
                guard let to = str(d, ["with", "replacement", "to"]) else { continue }
                scan.entries.append(Entry(term: to, original: str(d, ["original", "from"])))
            }
            return scan
        }
        if skipped { throw NeedsAccess() }
        throw Failure.notFound
    }

    private static func voiceInk(_ env: Env) throws -> Scan {
        let folder = env.support.appendingPathComponent("com.prakashjoshipax.VoiceInk")
        var scan = Scan()
        var found = false
        var lastError: Error?
        for name in ["dictionary.store", "default.store"] {
            let db = folder.appendingPathComponent(name)
            guard env.exists(db) else { continue }
            do {
                if let rows = try SQLiteRead.rows(db, table: "ZVOCABULARYWORD", columns: ["ZWORD"], required: ["ZWORD"]) {
                    found = true
                    scan.entries += rows.compactMap { $0.string("ZWORD").map { Entry(term: $0) } }
                }
                if let rows = try SQLiteRead.rows(db, table: "ZWORDREPLACEMENT", columns: ["ZORIGINALTEXT", "ZREPLACEMENTTEXT"], required: ["ZREPLACEMENTTEXT"]) {
                    found = true
                    scan.entries += rows.compactMap { r in r.string("ZREPLACEMENTTEXT").map { Entry(term: $0, original: r.string("ZORIGINALTEXT")) } }
                }
            } catch { lastError = error }
        }
        // 更早的版本存在偏好里
        let prefs = env.defaults("com.prakashjoshipax.VoiceInk") ?? [:]
        for key in ["CustomVocabularyItems", "CustomDictionaryItems"] {
            guard let items = jsonValue(prefs[key]) as? [Any] else { continue }
            found = true
            for v in items {
                if let t = v as? String ?? (v as? [String: Any]).flatMap({ str($0, ["word", "term", "text"]) }) { scan.entries.append(Entry(term: t)) }
            }
        }
        if let map = jsonValue(prefs["wordReplacements"]) as? [String: Any] {
            found = true
            for (from, to) in map.sorted(by: { $0.key < $1.key }) {
                if let to = to as? String { scan.entries.append(Entry(term: to, original: from)) }
            }
        }
        if !found, let lastError { throw lastError }
        guard found else { throw Failure.notFound }
        return scan
    }

    private static func aquaVoice(_ env: Env) throws -> Scan {
        let file = env.support.appendingPathComponent("Aqua Voice/settings.json")
        guard env.exists(file) else { throw Failure.notFound }
        let obj = try readJSONObject(file)
        var scan = Scan()
        for v in obj["dictionary"] as? [Any] ?? [] {
            if let t = v as? String ?? (v as? [String: Any]).flatMap({ str($0, ["text", "word", "term"]) }) { scan.entries.append(Entry(term: t)) }
        }
        for case let d as [String: Any] in obj["replacements"] as? [Any] ?? [] {
            guard let to = str(d, ["to", "with", "replacement"]) else { continue }
            scan.entries.append(Entry(term: to, original: str(d, ["from", "original"])))
        }
        return scan
    }

    /// 读别人的一个文件（只读）：太大抛 tooBig，没权限（文稿等文件夹没授权）抛 noAccess
    static func readData(_ url: URL) throws -> Data {
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxFileSize { throw Failure.tooBig }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw isPermission(error) ? Failure.noAccess : Failure.unreadable("can't open \(url.lastPathComponent)")
        }
    }

    private static func readJSONObject(_ url: URL) throws -> [String: Any] {
        let data = try readData(url)   // 没权限、太大的错误要原样抛出去，不能被下面的 try? 吞掉
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.unreadable("\(url.lastPathComponent) is not a JSON object")
        }
        return obj
    }

    /// 系统不让读（没授权）：Cocoa 的 NoPermission，或底层的 EPERM / EACCES
    static func isPermission(_ error: Error) -> Bool {
        var e: NSError? = error as NSError
        while let ns = e {
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoPermissionError { return true }
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EPERM) || ns.code == Int(EACCES) { return true }
            e = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Willow Voice：词表（它叫 Glossary）在服务器上，2.6.17 只在内存里定时刷新，本机没有副本 → 只存在云端。
    /// 以后的版本要是存到本机，先按名字找：偏好 com.seewillow.WillowMac 里像词表的键，
    /// ~/Library/Application Support/com.seewillow.WillowMac 里像词表的 JSON 文件和 SQLite 表
    private static func willowVoice(_ env: Env) throws -> Scan {
        var scan = Scan()
        var found = false
        for (key, value) in (env.defaults("com.seewillow.WillowMac") ?? [:]).sorted(by: { $0.key < $1.key }) where isDictionaryName(key) {
            guard let obj = jsonValue(value), obj is [Any] || obj is [String: Any] else { continue }
            found = true
            let s = parseObject(obj)
            scan.entries += s.entries; scan.snippets += s.snippets
        }
        let s = try probeFolder(env.support.appendingPathComponent("com.seewillow.WillowMac"))
        if let s { found = true; scan.entries += s.entries; scan.snippets += s.snippets }
        guard found else { throw Failure.cloudOnly }
        return scan
    }

    /// 名字像词表的键、文件、表（dictionary、vocabulary、glossary、custom words……），排除历史、缓存
    static func isDictionaryName(_ name: String) -> Bool {
        let n = name.lowercased()
        guard !["history", "cache", "log", "transcript", "recording"].contains(where: { n.contains($0) }) else { return false }
        return ["dictionar", "vocab", "glossar", "customword", "custom_word", "userword", "user_word", "replacement"].contains { n.contains($0) }
    }

    /// 在一个软件的数据文件夹里找词表：名字像词表的 JSON / plist 文件，和 SQLite 里名字像词表的表（列名按常见的认）。
    /// 什么都没找到返回 nil；找到了像词表的表却读不出来才抛错。不是 SQLite 的 .db / .store（加密的、别的格式）直接跳过
    static func probeFolder(_ folder: URL) throws -> Scan? {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var scan = Scan()
        var found = false
        var lastError: Error?
        for case let url as URL in walker {
            if walker.level > 3 { walker.skipDescendants(); continue }
            let name = url.lastPathComponent, ext = url.pathExtension.lowercased()
            // 浏览器内核的缓存、日志这类文件夹不进去
            if ["Cache", "Code Cache", "GPUCache", "Crashpad", "blob_storage", "Logs", "sentry", "Partitions"].contains(name) { walker.skipDescendants(); continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            if ["json", "plist"].contains(ext), isDictionaryName(name) {
                guard let s = try? readFile(url) else { continue }
                found = true
                scan.entries += s.entries; scan.snippets += s.snippets
            } else if ["sqlite", "sqlite3", "db", "store"].contains(ext) {
                guard SQLiteRead.isSQLite(url), let schema = try? SQLiteRead.schema(url) else { continue }
                for (table, cols) in schema.sorted(by: { $0.key < $1.key }) where isDictionaryName(table) {
                    do {
                        guard let s = try probeTable(url, table: table, columns: cols) else { continue }
                        found = true
                        scan.entries += s.entries; scan.snippets += s.snippets
                    } catch { lastError = error }
                }
            }
        }
        if !found, let lastError { throw lastError }
        return found ? scan : nil
    }

    /// 读一张名字像词表的表：列名按常见的认（不管下划线，Core Data 的 Z 前缀也认）。认不出哪一列是词返回 nil
    private static func probeTable(_ db: URL, table: String, columns cols: [String]) throws -> Scan? {
        guard let rows = try SQLiteRead.rows(db, table: table, columns: cols, required: []) else { return nil }
        func col(_ names: [String]) -> String? {
            cols.first { c in
                let k = c.lowercased().replacingOccurrences(of: "_", with: "")
                return names.contains(k) || (k.hasPrefix("z") && names.contains(String(k.dropFirst())))
            }
        }
        guard let termCol = col(["word", "term", "phrase", "text", "value", "name", "spoken", "original", "originaltext", "source"]) else { return nil }
        let toCol = col(["replacement", "replacementtext", "replacewith", "written", "to", "with", "target"])
        let deletedCol = col(["isdeleted", "deleted", "removed"])
        let snippetCol = col(["issnippet", "snippet", "type", "kind"])
        var scan = Scan()
        for r in rows {
            if let d = deletedCol, r.bool(d) { continue }
            if let k = snippetCol, r.bool(k) || (r.string(k)?.lowercased().contains("snippet") ?? false) { scan.snippets += 1; continue }
            guard let t = r.string(termCol) else { continue }
            if let c = toCol, let to = r.string(c), to.lowercased() != t.lowercased() {
                scan.entries.append(Entry(term: to, original: t))
            } else {
                scan.entries.append(Entry(term: t))
            }
        }
        return scan
    }

    private static func voiceCursor(_ env: Env) throws -> Scan {
        let folder = env.support.appendingPathComponent("VoiceCursor")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix("voicecursor") && $0.hasSuffix(".sqlite") }.sorted()
        guard !names.isEmpty else { throw Failure.notFound }
        var scan = Scan()
        var found = false
        for name in names {
            guard let rows = try SQLiteRead.rows(folder.appendingPathComponent(name), table: "dictionary_items",
                                                 columns: ["word", "replacement", "type"], required: ["word"]) else { continue }
            found = true
            for r in rows {
                guard let word = r.string("word") else { continue }
                if (r.string("type") ?? "").lowercased().contains("snippet") { scan.snippets += 1; continue }
                if let to = r.string("replacement"), to.lowercased() != word.lowercased() {
                    scan.entries.append(Entry(term: to, original: word))
                } else {
                    scan.entries.append(Entry(term: word))
                }
            }
        }
        guard found else { throw Failure.unreadable("no dictionary_items table") }
        return scan
    }

    /// 系统“文本替换”（系统设置 → 键盘 → 文本替换）：输入 → 替换成
    @MainActor static func textReplacements(_ env: Env) -> Scan {
        var map: [String: String] = [:]
        if env.isReal {
            map = NSSpellChecker.shared.userReplacementsDictionary
        } else if let items = env.defaults(".GlobalPreferences")?["NSUserDictionaryReplacementItems"] as? [[String: Any]] {
            for d in items where (d["on"] as? Int ?? 1) != 0 {
                if let from = d["replace"] as? String, let to = d["with"] as? String { map[from] = to }
            }
        }
        return Scan(entries: map.sorted { $0.key < $1.key }.map { Entry(term: $0.value, original: $0.key) })
    }

    // MARK: - 文件和粘贴的文字

    /// json / csv / tsv / txt / plist。认得出各软件自己导出的格式（VoiceInk 的 voiceink.dictionary、
    /// Superwhisper 的 settings.json、系统文本替换拖出来的 plist……），认不出的按“每行一个词”读
    static func readFile(_ url: URL) throws -> Scan {
        let data = try readData(url)
        let ext = url.pathExtension.lowercased()
        if ext == "plist" || data.starts(with: Array("bplist".utf8)) {
            guard let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) else { throw Failure.unreadable("not a property list") }
            return parseObject(obj)
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? String(data: data, encoding: .isoLatin1) else {
            throw Failure.unreadable("not text")
        }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if ext == "json" || body.hasPrefix("{") || body.hasPrefix("[") {
            if let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) { return parseObject(obj) }
            if ext == "json" { throw Failure.unreadable("invalid JSON") }
        }
        if body.hasPrefix("<?xml"), let obj = try? PropertyListSerialization.propertyList(from: Data(body.utf8), format: nil) {
            return parseObject(obj)
        }
        if ext == "csv" || ext == "tsv" { return parseCSV(body, separator: ext == "tsv" ? "\t" : ",") }
        return parseText(body)
    }

    /// 粘贴的文字、txt：每行一个词；“a → b”“a -> b”“a => b”、Tab 隔开的两列算替换规则；
    /// 只有一行时也按逗号、顿号、分号拆开（“Kubernetes, PostgreSQL, Figma”）
    static func parseText(_ text: String) -> Scan {
        var lines = text.components(separatedBy: .newlines)
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if nonEmpty.count == 1, let only = nonEmpty.first, !only.contains("\t") {
            let parts = only.components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
            if parts.count > 1 { lines = parts }
        }
        var scan = Scan()
        for raw in lines {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // 列表符号：- • * · 和 “1.” “2)”
            if let r = line.range(of: #"^(?:[-•*·–]\s+|\d{1,3}[.)]\s+)"#, options: .regularExpression) { line.removeSubrange(r) }
            guard !line.isEmpty else { continue }
            if let pair = splitPair(line) {
                scan.entries.append(Entry(term: pair.to, original: pair.from))
            } else {
                scan.entries.append(Entry(term: line))
            }
        }
        return scan
    }

    /// 从别的软件的词表页面复制过来的文字（引导导入）：按 parseText 读，再去掉一起复制进来的界面文字：
    /// 标题、页签、按钮（All Terms、Add Term……）、“12 terms”这类计数、只有符号的行。from 为 nil（普通粘贴）时只去掉只有符号的行
    static func parsePasted(_ text: String, from app: App?) -> Scan {
        var scan = parseText(text)
        scan.entries.removeAll { $0.original == nil && isInterfaceText($0.term, strict: app != nil) }
        return scan
    }

    /// 词表页面上常见的界面文字（小写）。Willow 的词表页面分 All Terms / My Terms / Team Terms / Auto Learning（帮助中心）
    private static let interfaceLabels: Set<String> = [
        "dictionary", "my dictionary", "personal dictionary", "team dictionary", "terms", "words", "vocabulary",
        "all terms", "my terms", "team terms", "personal terms", "auto learning", "auto-learning", "auto learned", "auto-learned",
        "personal", "team", "shortcuts", "snippets", "replacements", "add", "add term", "add word", "add new", "new term", "new word",
        "search", "search terms", "search dictionary", "search words", "edit", "delete", "remove", "cancel", "save", "done",
        "replace with", "replacement", "sounds like", "import", "export",
    ]

    static func isInterfaceText(_ s: String, strict: Bool) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        if !t.contains(where: { $0.isLetter || $0.isNumber }) { return true }
        guard strict else { return false }
        let k = t.lowercased()
        if interfaceLabels.contains(k) { return true }
        return k.range(of: #"^\d+\s+(terms?|words?|items?|entries|results?)$"#, options: .regularExpression) != nil
    }

    private static func splitPair(_ line: String) -> (from: String, to: String)? {
        for sep in ["\t", " → ", "→", " -> ", "->", " => ", "=>"] {
            let parts = line.components(separatedBy: sep)
            guard parts.count == 2 else { continue }
            let from = parts[0].trimmingCharacters(in: .whitespaces), to = parts[1].trimmingCharacters(in: .whitespaces)
            if !from.isEmpty, !to.isEmpty { return (from, to) }
        }
        return nil
    }

    /// CSV：有表头时按列名找（word / term / phrase …，replacement / to / with …）；
    /// 没表头时每行正好两列算“原来的写法, 改成”，否则每格一个词
    static func parseCSV(_ text: String, separator: Character = ",") -> Scan {
        let rows = csvRows(text, separator: separator).map { $0.map { $0.trimmingCharacters(in: .whitespaces) } }.filter { $0.contains { !$0.isEmpty } }
        guard let first = rows.first else { return Scan() }
        let header = first.map { $0.lowercased().replacingOccurrences(of: " ", with: "_") }
        let targetNames = ["replacement", "replacement_text", "to", "with", "correct", "correct_spelling", "spelling"]
        let termNames = ["word", "term", "phrase", "vocabulary", "text", "name", "value", "words", "terms", "keyword", "entry"]
        let originalNames = ["original", "from", "original_text", "shortcut", "replace", "heard", "misspelling", "sounds_like", "phrase", "word"]
        var target = header.firstIndex { targetNames.contains($0) }
        var termCol = header.firstIndex { termNames.contains($0) }
        // 只有一列时，第一格是 Text、Name、Value 这类也可能就是一个词：只有明确是表头的名字才当表头
        if rows.allSatisfy({ $0.count == 1 }), !["word", "words", "term", "terms", "vocabulary", "keyword", "keywords"].contains(header[0]) {
            target = nil; termCol = nil
        }
        var scan = Scan()
        if target != nil || termCol != nil {
            let original = target != nil ? header.firstIndex { originalNames.contains($0) && header.firstIndex(of: $0) != target } : nil
            let snippetCol = header.firstIndex { $0 == "is_snippet" || $0 == "issnippet" || $0 == "type" }
            for row in rows.dropFirst() {
                func cell(_ i: Int?) -> String? { i.flatMap { $0 < row.count ? row[$0] : nil }.flatMap { $0.isEmpty ? nil : $0 } }
                if let s = cell(snippetCol)?.lowercased(), s == "1" || s == "true" || s.contains("snippet") { scan.snippets += 1; continue }
                if let to = cell(target) {
                    scan.entries.append(Entry(term: to, original: cell(original)))
                } else if let t = cell(termCol) ?? cell(original) {
                    scan.entries.append(Entry(term: t))
                }
            }
            return scan
        }
        if rows.allSatisfy({ $0.count == 2 }) {
            for row in rows where !row[0].isEmpty || !row[1].isEmpty {
                if row[1].isEmpty { scan.entries.append(Entry(term: row[0])) }
                else { scan.entries.append(Entry(term: row[1], original: row[0].isEmpty ? nil : row[0])) }
            }
            return scan
        }
        for row in rows { scan.entries += row.filter { !$0.isEmpty }.map { Entry(term: $0) } }
        return scan
    }

    /// 带引号的 CSV（"a, b" 当一格，"" 是一个引号）
    static func csvRows(_ text: String, separator: Character) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], cell = ""
        var quoted = false
        var it = Array(text).makeIterator()
        var pending: Character? = nil
        while let c = pending ?? it.next() {
            pending = nil
            if quoted {
                if c == "\"" {
                    if let n = it.next() { if n == "\"" { cell.append("\"") } else { quoted = false; pending = n } } else { quoted = false }
                } else { cell.append(c) }
            } else if c == "\"" && cell.isEmpty {
                quoted = true
            } else if c == separator {
                row.append(cell); cell = ""
            } else if c == "\n" || c == "\r" || c == "\r\n" {
                row.append(cell); cell = ""
                rows.append(row); row = []
            } else {
                cell.append(c)
            }
        }
        if !cell.isEmpty || !row.isEmpty { row.append(cell); rows.append(row) }
        return rows
    }

    /// JSON / plist 里的结构：认识的几种直接按格式读，其他的找常见的键
    static func parseObject(_ obj: Any) -> Scan {
        var scan = Scan()
        collect(obj, into: &scan, depth: 0)
        return scan
    }

    private static let listKeys = ["vocabulary", "dictionary", "dictionaryItems", "customVocabulary", "customWords", "words", "terms",
                                   "CustomVocabularyItems", "CustomDictionaryItems", "items", "entries", "data", "replacements",
                                   "wordReplacements", "NSUserDictionaryReplacementItems", "snippets"]

    private static func collect(_ obj: Any, into scan: inout Scan, depth: Int, snippetList: Bool = false) {
        guard depth < 4 else { return }
        if let list = obj as? [Any] {
            for v in list {
                if let s = v as? String {
                    if snippetList { scan.snippets += 1 } else { scan.entries.append(Entry(term: s)) }
                } else if let d = v as? [String: Any] {
                    entry(from: d, into: &scan, snippet: snippetList)
                }
            }
            return
        }
        guard let dict = obj as? [String: Any] else { return }
        var used = false
        for key in listKeys {
            guard let v = dict.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value else { continue }
            if let map = v as? [String: String], key.lowercased().contains("replacement") {
                used = true
                for (from, to) in map.sorted(by: { $0.key < $1.key }) { scan.entries.append(Entry(term: to, original: from)) }
            } else if v is [Any] || v is [String: Any] {
                used = true
                collect(jsonValue(v) ?? v, into: &scan, depth: depth + 1, snippetList: key == "snippets")
            } else if let data = v as? Data, let inner = jsonValue(data) {
                used = true
                collect(inner, into: &scan, depth: depth + 1)
            }
        }
        if used { return }
        // 单独一条
        if str(dict, ["word", "term", "text", "phrase", "replacement", "with", "to"]) != nil {
            entry(from: dict, into: &scan, snippet: false)
            return
        }
        // 整个对象是 { 原来的写法: 改成 }
        if depth == 0, !dict.isEmpty, dict.values.allSatisfy({ $0 is String }) {
            for (from, to) in dict.sorted(by: { $0.key < $1.key }) {
                if let to = to as? String { scan.entries.append(Entry(term: to, original: from)) }
            }
        }
    }

    private static func entry(from d: [String: Any], into scan: inout Scan, snippet: Bool) {
        if (d["isDeleted"] as? Bool) == true || (d["isDeleted"] as? Int) == 1 || (d["on"] as? Int) == 0 { return }
        if snippet || (d["isSnippet"] as? Bool) == true || (d["isSnippet"] as? Int) == 1
            || ((d["type"] as? String)?.lowercased().contains("snippet") ?? false) { scan.snippets += 1; return }
        // 系统文本替换拖出来的 plist：{shortcut: 输入, phrase: 替换成}
        if let phrase = str(d, ["phrase"]), let shortcut = str(d, ["shortcut"]) {
            scan.entries.append(Entry(term: phrase, original: shortcut)); return
        }
        // VoiceInk 导出：{sources: [..], replacement}
        let sources = (d["sources"] as? [String])?.filter { !$0.isEmpty }.joined(separator: ", ")
        if let to = str(d, ["replacement", "with", "to", "replacementText", "replace_with"]) {
            let from = str(d, ["original", "from", "originalText", "replace", "phrase", "word", "text", "term"]) ?? sources.flatMap { $0.isEmpty ? nil : $0 }
            scan.entries.append(Entry(term: to, original: from == to ? nil : from)); return
        }
        if let t = str(d, ["word", "term", "text", "phrase", "value", "name", "original"]) { scan.entries.append(Entry(term: t)) }
    }

    private static func str(_ d: [String: Any], _ keys: [String]) -> String? {
        for k in keys {
            if let s = d[k] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return s }
        }
        return nil
    }

    /// 偏好里存成 Data / 字符串的 JSON
    private static func jsonValue(_ v: Any?) -> Any? {
        if let d = v as? Data { return try? JSONSerialization.jsonObject(with: d) }
        if let s = v as? String, s.hasPrefix("[") || s.hasPrefix("{") { return try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
        return v
    }

    // MARK: - 预览：整理成可以勾选的一条条

    struct Candidate: Identifiable, Hashable, Sendable {
        let id: Int
        let term: String
        let original: String?
        let suggested: Bool   // 默认勾上
    }

    struct Prepared: Sendable {
        var candidates: [Candidate] = []
        var already = 0       // 已经在词表里
        var tooLong = 0       // 太长，不像一个词
        var snippets = 0
        var more = 0          // 超出 maxCandidates，没列出来的
        var total = 0         // 读到的条数（片段也算）
        var hasReplacements: Bool { candidates.contains { $0.original != nil } }
        var hasUnchecked: Bool { candidates.contains { !$0.suggested } }
    }

    /// 清理、去重（不分大小写），去掉已经在词表里的；来源软件自己内置的名字（如它的品牌名）不带过来。
    /// 像一个词的默认勾上；长短语、整句（不管是替换规则、粘贴的还是别的软件词表里的）默认不勾：进了词表会被当成转写的上下文词
    static func prepare(_ scan: Scan, existing: [String], sourceName: String? = nil) -> Prepared {
        var p = Prepared(snippets: scan.snippets, total: scan.entries.count + scan.snippets)
        let have = Set(existing.map { $0.lowercased() })
        var seen = Set<String>()
        let own = sourceName?.lowercased()
        for e in scan.entries {
            let term = clean(e.term)
            guard !term.isEmpty else { continue }
            let key = term.lowercased()
            if key == own { continue }
            guard term.count <= Vocabulary.maxTermLength else { p.tooLong += 1; continue }
            guard seen.insert(key).inserted else { continue }
            if have.contains(key) { p.already += 1; continue }
            guard p.candidates.count < maxCandidates else { p.more += 1; continue }
            let original = e.original.map(clean).flatMap { $0.isEmpty || $0.lowercased() == key ? nil : $0 }
            p.candidates.append(Candidate(id: p.candidates.count, term: term, original: original, suggested: looksLikeTerm(term)))
        }
        return p
    }

    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "[\\r\\n\\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\u{200B}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
    }

    /// 像不像一个词（名字、术语），而不是短语、句子：短（≤ 40 个字符、≤ 4 个词），不以句号、感叹号、问号结尾，
    /// 中间没有逗号、分号这类断句的标点；中日韩文字不用空格隔词，超过 12 个字多半是一句话
    static func looksLikeTerm(_ t: String) -> Bool {
        guard t.count <= 40, t.split(whereSeparator: \.isWhitespace).count <= 4 else { return false }
        guard let last = t.last, !".!?。！？…".contains(last) else { return false }
        guard !t.contains(where: { ",;，；。！？、：".contains($0) }) else { return false }
        let cjk = t.unicodeScalars.filter { u in
            u.properties.isIdeographic || (0x3040...0x30FF).contains(u.value) || (0xAC00...0xD7AF).contains(u.value)
        }.count
        return cjk <= 12
    }

    /// 还能导入几个：和手动添加一样，只算手动的词（最多 maxTerms 个）；自动学到的词放不下时会被挤掉，不占位置
    static var room: Int {
        let auto = Set(Vocabulary.autoTerms)
        return max(0, Vocabulary.maxTerms - Vocabulary.terms.filter { !auto.contains($0) }.count)
    }

    /// 并入词表，和手动添加同一套规则（Vocabulary.addManual）：满了先挤掉最旧的自动学到的词，
    /// 以前删掉 / 撤销过的词不再算删过；放不下的（超出 room）不加。返回真正加进去的个数
    @discardableResult
    static func merge(_ terms: [String]) -> Int {
        var seen = Set(Vocabulary.terms.map { $0.lowercased() })
        var take: [String] = []
        for t in terms {
            let term = String(clean(t).prefix(Vocabulary.maxTermLength))
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { continue }
            take.append(term)
        }
        take = Array(take.prefix(room))
        guard !take.isEmpty else { return 0 }
        Vocabulary.addManual(take)
        let now = Set(Vocabulary.terms.map { $0.lowercased() })
        return take.filter { now.contains($0.lowercased()) }.count
    }
}

// MARK: - SQLite（只读别人的数据库）

enum SQLiteRead {
    struct Row {
        var values: [String: Any]
        func string(_ k: String) -> String? {
            guard let s = values[k] as? String else { return nil }
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : s
        }
        func bool(_ k: String) -> Bool {
            switch values[k] {
            case let i as Int64: return i != 0
            case let s as String: return s == "1" || s.lowercased() == "true"
            default: return false
            }
        }
    }

    /// 所有表和它们的列（同样先复制再读）
    static func schema(_ db: URL) throws -> [String: [String]] {
        try withCopy(db) { h in
            var out: [String: [String]] = [:]
            for t in try query(h, "SELECT name FROM sqlite_master WHERE type = 'table'").compactMap({ $0.values["name"] as? String }) {
                out[t] = try query(h, "PRAGMA table_info(\"\(t)\")").compactMap { $0.values["name"] as? String }
            }
            return out
        }
    }

    /// 把数据库连同 -wal 复制到临时文件夹（APFS 上是克隆，很快），读一张表，删掉副本。
    /// 表不存在返回 nil；少了必需的列、打不开时抛 Failure.unreadable
    static func rows(_ db: URL, table: String, columns: [String], required: [String]) throws -> [Row]? {
        try withCopy(db) { h in
            let tables = try query(h, "SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.values["name"] as? String }
            guard let realTable = tables.first(where: { $0.caseInsensitiveCompare(table) == .orderedSame }) else { return nil }
            let have = try query(h, "PRAGMA table_info(\"\(realTable)\")").compactMap { $0.values["name"] as? String }
            func actual(_ c: String) -> String? { have.first { $0.caseInsensitiveCompare(c) == .orderedSame } }
            for c in required where actual(c) == nil { throw VocabImport.Failure.unreadable("\(table) has no \(c) column") }
            let cols = columns.compactMap { c in actual(c).map { "\"\($0)\" AS \"\(c)\"" } }
            guard !cols.isEmpty else { return [] }
            return try query(h, "SELECT \(cols.joined(separator: ", ")) FROM \"\(realTable)\"")
        }
    }

    /// 文件开头是不是 SQLite 的标记（加密的库、别的格式起名叫 .db / .store 的不算）
    static func isSQLite(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
    }

    /// 复制到临时文件夹、打开副本、交给 body，最后关掉并删掉副本。
    /// 不直接打开对方的库：哪怕只读打开，WAL 模式的库也会在对方文件夹里建 / 改 -shm（实测），违反“只读不写”。
    /// 复制的时候对方可能正在写（主库和 -wal 是先后复制的），所以复制前后对一下大小和修改时间，变了就重来；
    /// 读副本时报“损坏”而对方的库刚好又变了，也重来。最多 3 次，第 3 次照读
    private static func withCopy<T>(_ db: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        _ = leftoversRemoved
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try copyOnce(db, last: attempt >= 3, body)
            } catch Race.changed {
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }

    private enum Race: Error { case changed }

    private static func copyOnce<T>(_ db: URL, last: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(tempPrefix + UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let copy = tmp.appendingPathComponent(db.lastPathComponent)
        let before = stamp(db)
        do {
            try fm.copyItem(at: db, to: copy)
            // -wal：还没合并进主库的改动；-journal：上次写到一半留下的回滚日志（打开副本时 SQLite 会用它回滚）。
            // -shm 不复制：它只是 -wal 的索引，副本上 SQLite 会按 -wal 重建，免得用上一份和 -wal 对不上的旧索引
            for suffix in ["-wal", "-journal"] {
                let side = URL(fileURLWithPath: db.path + suffix)
                if fm.fileExists(atPath: side.path) { try? fm.copyItem(at: side, to: URL(fileURLWithPath: copy.path + suffix)) }
            }
        } catch {
            if VocabImport.isPermission(error) { throw VocabImport.Failure.noAccess }
            throw VocabImport.Failure.unreadable("copy failed: \(error.localizedDescription)")
        }
        if !last, stamp(db) != before { throw Race.changed }
        var h: OpaquePointer?
        // 打开的是自己的副本：可写，好让 SQLite 把 -wal 里还没合并的内容读进来
        guard sqlite3_open_v2(copy.path, &h, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let h else {
            sqlite3_close(h)
            throw VocabImport.Failure.unreadable("can't open database")
        }
        defer { sqlite3_close(h) }
        do {
            return try body(h)
        } catch {
            let code = sqlite3_errcode(h) & 0xFF
            if !last, code == SQLITE_CORRUPT || code == SQLITE_NOTADB, stamp(db) != before { throw Race.changed }
            throw error
        }
    }

    /// 主库、-wal、-journal 的大小和修改时间（只看属性，不打开）
    private static func stamp(_ db: URL) -> [String] {
        ["", "-wal", "-journal"].map { suffix in
            guard let a = try? FileManager.default.attributesOfItem(atPath: db.path + suffix) else { return "-" }
            let t = (a[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            return "\((a[.size] as? NSNumber)?.int64Value ?? -1) \(t)"
        }
    }

    private static let tempPrefix = "SayHere-import-"

    /// 读到一半崩溃会把临时副本留在 $TMPDIR：第一次复制前清掉以前留下的（10 分钟以前的，免得删了另一个进程正在用的）
    private static let leftoversRemoved: Void = removeLeftovers()

    static func removeLeftovers() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.hasPrefix(tempPrefix) {
            let url = dir.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
            if Date().timeIntervalSince(modified) > 600 { try? fm.removeItem(at: url) }
        }
    }

    private static func query(_ h: OpaquePointer, _ sql: String) throws -> [Row] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK, let st else {
            throw VocabImport.Failure.unreadable(String(cString: sqlite3_errmsg(h)))
        }
        defer { sqlite3_finalize(st) }
        var out: [Row] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw VocabImport.Failure.unreadable(String(cString: sqlite3_errmsg(h))) }
            var values: [String: Any] = [:]
            for i in 0..<sqlite3_column_count(st) {
                let name = String(cString: sqlite3_column_name(st, i))
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: values[name] = sqlite3_column_int64(st, i)
                case SQLITE_FLOAT: values[name] = sqlite3_column_double(st, i)
                case SQLITE_TEXT: if let p = sqlite3_column_text(st, i) { values[name] = String(cString: p) }
                default: break
                }
            }
            out.append(Row(values: values))
        }
        return out
    }
}
