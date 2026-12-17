import AppKit
import Foundation
import SQLite3

/// One-click dictionary import: bring words over from other dictation apps on this Mac, the system's "Text Replacements",
/// a file or pasted text (UI in VocabularyImportSheet).
/// Other apps' data is only read, never written: databases are first copied whole to a temp folder and opened there
/// (even a read-only SQLite open creates / modifies -shm), then deleted.
///
/// Each app's local format (checked 2026-11, may change in new versions; if it can't be read, the UI suggests a file or pasting instead):
/// - Wispr Flow: ~/Library/Application Support/Wispr Flow/flow.sqlite, table Dictionary (phrase, replacement, isSnippet, isDeleted).
///   A phrase alone is a word; phrase + replacement is a replacement rule (hear phrase, write replacement);
///   isSnippet = 1 is a text snippet. Verified on this Mac.
/// - Typeless: the dictionary is only stored on its servers (/user/dictionary/list); the local typeless.db only has encrypted history,
///   no copy to read. Verified on this Mac.
/// - Superwhisper: under appFolderDirectory in the preferences com.superduper.superwhisper (~/Documents if unset, ~/superwhisper by default in newer versions),
///   superwhisper/settings/settings.json: vocabulary (strings, or objects with text), replacements ({original, with}). Per public documentation.
/// - VoiceInk: ~/Library/Application Support/com.prakashjoshipax.VoiceInk/dictionary.store (2.x) and default.store (earlier),
///   SwiftData SQLite: ZVOCABULARYWORD.ZWORD, ZWORDREPLACEMENT.ZORIGINALTEXT (several spellings separated by commas) → ZREPLACEMENTTEXT;
///   even earlier versions keep it in the preferences com.prakashjoshipax.VoiceInk: CustomDictionaryItems / CustomVocabularyItems (JSON, [{word}]),
///   wordReplacements (dictionary). Per its open-source code.
/// - Aqua Voice: ~/Library/Application Support/Aqua Voice/settings.json: dictionary (strings), replacements ({from, to}). Per public documentation.
/// - Willow Voice (com.seewillow.WillowMac): the dictionary (Glossary, personal + team) and text shortcuts are all on the server;
///   the app fetches them periodically and keeps them in memory,
///   the JSON it saves locally (preferences.json etc.) has no dictionary, and its UI also says "the dictionary doesn't work offline". Confirmed from
///   the program in the official 2.6.17 installer, not installed.
///   No official export (the help center only has the Dictionary page in the app: no web version, no CSV, no link that opens the dictionary page).
/// Apps whose dictionary is only online (Typeless, Willow Voice): listed only when installed (like the other apps);
/// clicking one leads through a guide: open its Dictionary page, copy, paste
/// (parsePasted removes the UI text copied along with it).
/// - Voice Cursor: ~/Library/Application Support/VoiceCursor/voicecursor*.sqlite, table dictionary_items (word, replacement,
///   type). Verified on this Mac (empty table).
/// - System text replacements: NSSpellChecker.shared.userReplacementsDictionary (input → replace with). Verified on this Mac.
///
/// The dictionary only takes "words": from replacement rules only the corrected spelling is taken (transcription leans toward it),
/// text snippets aren't taken; long phrases and whole sentences start unchecked.
enum VocabImport {

    // MARK: - What was read

    /// One entry: term goes into the dictionary; original is the spelling from a replacement rule (only used to show "replaces xxx")
    struct Entry: Hashable, Sendable {
        var term: String
        var original: String? = nil
    }

    /// Everything read from one source
    struct Scan: Sendable {
        var entries: [Entry] = []
        var snippets = 0   // text snippets (say a phrase, insert a long passage); the dictionary doesn't take them
    }

    enum Failure: Error, Sendable {
        case notFound              // none of its saved words found
        case cloudOnly             // the dictionary is only on its servers
        case unreadable(String)    // can't be read / format changed (with technical details)
        case noAccess              // the system won't allow reading (Documents etc. not authorized)
        case tooBig                // file too big to be a dictionary (see maxFileSize)
    }

    /// Maximum size for imported files and other apps' JSON settings: dictionary files are usually only a few KB;
    /// anything bigger is most likely the wrong file (logs, a full export)
    static let maxFileSize = 2 * 1024 * 1024
    /// Maximum entries listed in the preview (the dictionary holds at most maxTerms anyway; listing too many makes the UI sluggish)
    static let maxCandidates = 1000

    // MARK: - Sources

    enum App: String, CaseIterable, Identifiable, Sendable {
        case wisprFlow, typeless, superwhisper, voiceInk, aquaVoice, willowVoice, voiceCursor

        var id: String { rawValue }

        /// The dictionary is only stored on its servers (no copy on this Mac): import goes "open its dictionary page → copy → paste"
        var keepsWordsOnline: Bool { self == .typeless || self == .willowVoice }
        /// The dictionary page doesn't allow select-all and copy (tested with Willow: Edit → Select All is grayed out,
        /// ⌘A ⌘C leaves the clipboard unchanged): guide the user to open the dictionary page,
        /// and we read the words on the page through Accessibility (WindowWordReader), falling back to screenshot recognition when that fails
        var readsWindow: Bool { self == .typeless || self == .willowVoice }

        /// App name (shown in the import source list; this is the only place competitors' names are written)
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

        /// Its data folder under ~/Library/Application Support (if the folder exists it counts as used, even if the app has been deleted)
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

    /// Where data is read from: normally the current user; tests swap in a fake home (preferences are read directly from <home>/Library/Preferences/<domain>.plist)
    struct Env: @unchecked Sendable {
        var home: URL
        var isReal: Bool

        static var real: Env { Env(home: FileManager.default.homeDirectoryForCurrentUser, isReal: true) }
        static func fake(_ home: URL) -> Env { Env(home: home, isReal: false) }

        var support: URL { home.appendingPathComponent("Library/Application Support", isDirectory: true) }

        /// Another app's preferences (read-only)
        func defaults(_ domain: String) -> [String: Any]? {
            if isReal { return UserDefaults.standard.persistentDomain(forName: domain) }
            return NSDictionary(contentsOf: home.appendingPathComponent("Library/Preferences/\(domain).plist")) as? [String: Any]
        }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        /// Places the system only lets you read with the user's authorization: Documents, Desktop, Downloads, iCloud Drive,
        /// Dropbox / Google Drive and the like (Library/CloudStorage),
        /// other apps' containers, external and network volumes. Touching them makes the system show a permission prompt,
        /// so they're only read after the user clicks that source.
        /// Symlinks in the path are resolved level by level (~/superwhisper may link into Dropbox), never stepping into protected places while resolving
        func isProtected(_ url: URL) -> Bool {
            // home itself isn't protected and can be resolved whole. Use realpath: URL.resolvingSymlinksInPath strips /private,
            // which wouldn't match the level-by-level resolution below
            let homePath = realpath(home.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? home.standardizedFileURL.path
            let inHome = ["Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music", "Library/Mobile Documents",
                          "Library/CloudStorage", "Library/Containers", "Library/Group Containers"].map { homePath + "/" + $0 }
            func protected(_ p: String) -> Bool {
                (inHome + ["/Volumes", "/Network", "/net"]).contains { p == $0 || p.hasPrefix($0 + "/") }
            }
            // Don't use standardizedFileURL / resolvingSymlinksInPath: they strip /private (/private/tmp becomes /tmp, which is a link again)
            func parts(_ p: String) -> [String] { p.split(separator: "/").map(String.init) }
            var resolved: [String] = []        // levels already walked and resolved
            var rest = parts(url.path)         // still to walk
            var hops = 0
            while !rest.isEmpty {
                let c = rest.removeFirst()
                if c == "." { continue }
                if c == ".." { _ = resolved.popLast(); continue }
                let next = "/" + (resolved + [c]).joined(separator: "/")
                if protected(next) { return true }
                if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                    hops += 1
                    if hops > 32 { return true }   // link loop: treat it as needing authorization and don't touch it
                    if dest.hasPrefix("/") { resolved = [] }   // relative links are resolved from the link's own folder
                    rest = parts(dest) + rest
                    continue
                }
                resolved.append(c)
            }
            return false
        }
    }

    /// Which apps the import panel lists: the ones installed on this Mac (go by the apps actually installed, each row with its own icon).
    /// Uninstalled ones with only data left aren't listed. The fake home used in tests can't tell what's installed, so it goes by whether its data exists
    static func detect(_ env: Env) -> [App] {
        App.allCases.filter { app in
            if env.isReal { return installedURL(app) != nil }
            if env.exists(env.support.appendingPathComponent(app.supportFolder)) { return true }
            // For ~/superwhisper only look at the link itself, don't follow it (it may link into a place that needs authorization)
            if app == .superwhisper, (try? FileManager.default.attributesOfItem(atPath: env.home.appendingPathComponent("superwhisper").path)) != nil { return true }
            return app.bundleIDs.contains(where: { !(env.defaults($0) ?? [:]).isEmpty })
        }
    }

    /// Where it's installed on this Mac (nil if not installed). The location the system remembers may have been deleted, be in the Trash,
    /// or be on an ejected disk image; those don't count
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

    /// Open it (the first step of guided import). There's no public link to the dictionary page, so only the app can be opened;
    /// the user clicks into the dictionary page themselves
    static func openApp(_ app: App) {
        guard let url = installedURL(app) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Its own icon (taken from the installed .app)
    static func icon(_ app: App) -> NSImage? {
        installedURL(app).map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    /// Read one app's dictionary. With allowProtected = false, protected folders like Documents aren't touched
    /// (used for the first count when the import panel opens);
    /// such sources throw NeedsAccess and are read once the user clicks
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

    /// Reading superwhisper touches the Documents folder: don't read yet, wait for the user to click
    struct NeedsAccess: Error {}

    // MARK: - Each app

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
        // Earlier versions store it in preferences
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

    /// Read one of another app's files (read-only): throws tooBig if too big, noAccess without permission (Documents etc. not authorized)
    static func readData(_ url: URL) throws -> Data {
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxFileSize { throw Failure.tooBig }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw isPermission(error) ? Failure.noAccess : Failure.unreadable("can't open \(url.lastPathComponent)")
        }
    }

    private static func readJSONObject(_ url: URL) throws -> [String: Any] {
        let data = try readData(url)   // permission and too-big errors must be thrown as is, not swallowed by the try? below
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.unreadable("\(url.lastPathComponent) is not a JSON object")
        }
        return obj
    }

    /// The system won't allow reading (not authorized): Cocoa's NoPermission, or the underlying EPERM / EACCES
    static func isPermission(_ error: Error) -> Bool {
        var e: NSError? = error as NSError
        while let ns = e {
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoPermissionError { return true }
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EPERM) || ns.code == Int(EACCES) { return true }
            e = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Willow Voice: the dictionary (which it calls Glossary) is on the server; 2.6.17 only refreshes it periodically in memory,
    /// with no copy on this Mac → cloud only.
    /// In case a later version stores it locally, look by name first: dictionary-like keys in the preferences com.seewillow.WillowMac,
    /// dictionary-like JSON files and SQLite tables in ~/Library/Application Support/com.seewillow.WillowMac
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

    /// Keys, files and tables whose names look like a dictionary (dictionary, vocabulary, glossary, custom words…), excluding history and caches
    static func isDictionaryName(_ name: String) -> Bool {
        let n = name.lowercased()
        guard !["history", "cache", "log", "transcript", "recording"].contains(where: { n.contains($0) }) else { return false }
        return ["dictionar", "vocab", "glossar", "customword", "custom_word", "userword", "user_word", "replacement"].contains { n.contains($0) }
    }

    /// Look for a dictionary in an app's data folder: dictionary-like JSON / plist files, and SQLite tables with dictionary-like names
    /// (columns recognized by common names).
    /// Returns nil if nothing is found; throws only if a dictionary-like table is found but can't be read. .db / .store files that aren't SQLite
    /// (encrypted, other formats) are skipped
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
            // Don't descend into browser-engine folders like caches and logs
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

    /// Read a table with a dictionary-like name: columns recognized by common names (ignoring underscores,
    /// Core Data's Z prefix recognized too). Returns nil if no column can be identified as the word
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

    /// System "Text Replacements" (System Settings → Keyboard → Text Replacements): input → replace with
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

    // MARK: - Files and pasted text

    /// json / csv / tsv / txt / plist. Recognizes the formats each app exports (VoiceInk's voiceink.dictionary,
    /// Superwhisper's settings.json, the plist dragged out of system text replacements…); anything unrecognized is read as "one word per line"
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

    /// Pasted text, txt: one word per line; "a → b", "a -> b", "a => b" and two tab-separated columns count as replacement rules;
    /// with only one line, also split on commas, enumeration commas and semicolons ("Kubernetes, PostgreSQL, Figma")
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
            // List markers: - • * · and "1." "2)"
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

    /// Text copied from another app's dictionary page (guided import): read with parseText, then remove UI text copied along with it:
    /// titles, tabs, buttons (All Terms, Add Term…), counts like "12 terms", lines with only symbols. With from = nil
    /// (plain paste) only lines with only symbols are removed
    static func parsePasted(_ text: String, from app: App?) -> Scan {
        var scan = parseText(text)
        scan.entries.removeAll { $0.original == nil && isInterfaceText($0.term, strict: app != nil) }
        return scan
    }

    /// Common UI text on dictionary pages (lowercased). Willow's dictionary page has All Terms / My Terms / Team Terms / Auto Learning (help center)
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

    /// CSV: with a header, find columns by name (word / term / phrase …, replacement / to / with …);
    /// without a header, rows of exactly two columns count as "original spelling, corrected", otherwise each cell is one word
    static func parseCSV(_ text: String, separator: Character = ",") -> Scan {
        let rows = csvRows(text, separator: separator).map { $0.map { $0.trimmingCharacters(in: .whitespaces) } }.filter { $0.contains { !$0.isEmpty } }
        guard let first = rows.first else { return Scan() }
        let header = first.map { $0.lowercased().replacingOccurrences(of: " ", with: "_") }
        let targetNames = ["replacement", "replacement_text", "to", "with", "correct", "correct_spelling", "spelling"]
        let termNames = ["word", "term", "phrase", "vocabulary", "text", "name", "value", "words", "terms", "keyword", "entry"]
        let originalNames = ["original", "from", "original_text", "shortcut", "replace", "heard", "misspelling", "sounds_like", "phrase", "word"]
        var target = header.firstIndex { targetNames.contains($0) }
        var termCol = header.firstIndex { termNames.contains($0) }
        // With only one column, a first cell like Text, Name or Value may just be a word: only clearly header names are treated as a header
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

    /// CSV with quotes ("a, b" is one cell, "" is one quote)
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

    /// Structures in JSON / plist: known formats are read directly, others are searched for common keys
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
        // A single entry
        if str(dict, ["word", "term", "text", "phrase", "replacement", "with", "to"]) != nil {
            entry(from: dict, into: &scan, snippet: false)
            return
        }
        // The whole object is { original spelling: corrected }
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
        // The plist dragged out of system text replacements: {shortcut: input, phrase: replace with}
        if let phrase = str(d, ["phrase"]), let shortcut = str(d, ["shortcut"]) {
            scan.entries.append(Entry(term: phrase, original: shortcut)); return
        }
        // VoiceInk export: {sources: [..], replacement}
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

    /// JSON stored as Data / a string in preferences
    private static func jsonValue(_ v: Any?) -> Any? {
        if let d = v as? Data { return try? JSONSerialization.jsonObject(with: d) }
        if let s = v as? String, s.hasPrefix("[") || s.hasPrefix("{") { return try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
        return v
    }

    // MARK: - Preview: turn it into checkable entries

    struct Candidate: Identifiable, Hashable, Sendable {
        let id: Int
        let term: String
        let original: String?
        let suggested: Bool   // checked by default
    }

    struct Prepared: Sendable {
        var candidates: [Candidate] = []
        var already = 0       // already in the dictionary
        var tooLong = 0       // too long to be a word
        var snippets = 0
        var more = 0          // beyond maxCandidates, not listed
        var total = 0         // number of entries read (snippets included)
        var hasReplacements: Bool { candidates.contains { $0.original != nil } }
        var hasUnchecked: Bool { candidates.contains { !$0.suggested } }
    }

    /// Clean up, dedupe (case-insensitive), drop ones already in the dictionary; names built into the source app (like its brand name) aren't brought over.
    /// Word-like ones start checked; long phrases and whole sentences (whether replacement rules, pasted,
    /// or from another app's dictionary) start unchecked: in the dictionary they'd become context words for transcription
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

    /// Whether it looks like a word (a name, a term) rather than a phrase or sentence: short (≤ 40 characters, ≤ 4 words), not ending in a period,
    /// exclamation or question mark,
    /// no sentence-breaking punctuation like commas or semicolons inside; CJK text doesn't separate words with spaces,
    /// so more than 12 characters is most likely a sentence
    static func looksLikeTerm(_ t: String) -> Bool {
        guard t.count <= 40, t.split(whereSeparator: \.isWhitespace).count <= 4 else { return false }
        guard let last = t.last, !".!?。！？…".contains(last) else { return false }
        guard !t.contains(where: { ",;，；。！？、：".contains($0) }) else { return false }
        let cjk = t.unicodeScalars.filter { u in
            u.properties.isIdeographic || (0x3040...0x30FF).contains(u.value) || (0xAC00...0xD7AF).contains(u.value)
        }.count
        return cjk <= 12
    }

    /// How many more can be imported: same as adding by hand, only manual words count (at most maxTerms);
    /// auto-learned words get pushed out when there's no room and don't take a spot
    static var room: Int {
        let auto = Set(Vocabulary.autoTerms)
        return max(0, Vocabulary.maxTerms - Vocabulary.terms.filter { !auto.contains($0) }.count)
    }

    /// Merge into the dictionary with the same rules as adding by hand (Vocabulary.addManual): when full, push out the oldest auto-learned word first,
    /// words deleted / undone before are no longer counted as deleted; ones that don't fit (beyond room) aren't added. Returns how many were actually added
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

// MARK: - SQLite (reading other apps' databases only)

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

    /// All tables and their columns (also copied first, then read)
    static func schema(_ db: URL) throws -> [String: [String]] {
        try withCopy(db) { h in
            var out: [String: [String]] = [:]
            for t in try query(h, "SELECT name FROM sqlite_master WHERE type = 'table'").compactMap({ $0.values["name"] as? String }) {
                out[t] = try query(h, "PRAGMA table_info(\"\(t)\")").compactMap { $0.values["name"] as? String }
            }
            return out
        }
    }

    /// Copy the database along with -wal to a temp folder (a clone on APFS, fast), read one table, delete the copy.
    /// Returns nil if the table doesn't exist; throws Failure.unreadable if a required column is missing or it can't be opened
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

    /// Whether the file starts with the SQLite header (encrypted databases and other formats named .db / .store don't count)
    static func isSQLite(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
    }

    /// Copy to a temp folder, open the copy, hand it to body, then close and delete the copy.
    /// Never open the other app's database directly: even opened read-only, a WAL-mode database creates / modifies -shm in the other app's folder
    /// (tested), which breaks "read only, never write".
    /// The other app may be writing while we copy (the main database and -wal are copied one after the other),
    /// so compare size and modification time before and after copying and retry if they changed;
    /// also retry if reading the copy reports "corrupt" and the other app's database has just changed again. At most 3 tries; the 3rd is read regardless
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
            // -wal: changes not yet merged into the main database; -journal: a rollback journal left by an interrupted write
            // (SQLite uses it to roll back when opening the copy).
            // -shm isn't copied: it's only an index for -wal, and SQLite rebuilds it from -wal on the copy, so a stale index that doesn't match -wal isn't used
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
        // It's our own copy that's opened: writable, so SQLite can read in what's not yet merged from -wal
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

    /// Size and modification time of the main database, -wal and -journal (attributes only, not opened)
    private static func stamp(_ db: URL) -> [String] {
        ["", "-wal", "-journal"].map { suffix in
            guard let a = try? FileManager.default.attributesOfItem(atPath: db.path + suffix) else { return "-" }
            let t = (a[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            return "\((a[.size] as? NSNumber)?.int64Value ?? -1) \(t)"
        }
    }

    private static let tempPrefix = "SayHere-import-"

    /// A crash mid-read leaves temp copies in $TMPDIR: before the first copy, clear old leftovers (older than 10 minutes,
    /// so one another process is using isn't deleted)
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
