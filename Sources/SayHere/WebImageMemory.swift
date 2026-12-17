import Foundation

/// Whether unrecognized web pages take pasted screenshots, remembered locally per site (how
/// Clipboard.webTargetName / webTryTargetName / webTextTargetName are picked: see PasteController.matches).
/// It can't be told in advance (textarea and contenteditable are both AXTextArea to
/// Accessibility), only by pasting and looking (PasteController.verifyWebImages):
/// - First paste on a site (nothing recorded): paste the text without "image N" (and without
///   a closing line about attached screenshots), then the screenshots one by one, then check;
/// - Seen going in → record "yes": from then on the text is labelled "image N", still pasted one by one;
/// - Not seen in all three looks → record "no": from then on text only, no more image attempts;
///   the pill says the screenshots weren't pasted, with a button that selects them in Finder;
/// - Unreliable reads (focus changed, read timeout, voided midway) aren't recorded.
/// Only the domain, the result and when it was recorded (no URL paths or content, no network),
/// at most 300 sites. "Yes" is forgotten after 60 days, "no" after 7, then tried again:
/// a site recorded as "no" no longer gets images and so is never checked again; a wrong record
/// (preview very slow to appear, too far from the field to be seen) has to wait to expire.
/// Stored in ~/Library/Application Support/SayHere/web-images.json
enum WebImageMemory {
    struct Entry: Codable, Equatable {
        var ok: Bool
        var at: Date
    }

    static let maxEntries = 300
    static let maxAge: TimeInterval = 60 * 86_400
    static let maxAgeNo: TimeInterval = 7 * 86_400
    static func age(_ e: Entry) -> TimeInterval { e.ok ? maxAge : maxAgeNo }

    /// Where it's stored (self-checks swap in a temp file)
    nonisolated(unsafe) static var fileURL = Storage.modelsRoot.deletingLastPathComponent().appendingPathComponent("web-images.json")
    /// What's loaded in memory (read from the file on first use; read and written on the main thread only)
    nonisolated(unsafe) private static var cache: [String: Entry]?
    private static let writeQueue = DispatchQueue(label: "sayhere.webimages", qos: .utility)

    /// The name it's recorded under: the domain lowercased with a leading www. removed (www.example.com and example.com are the same site)
    static func key(_ host: String) -> String {
        let h = host.lowercased()
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    /// This site's last screenshot paste result: yes true, no false, not recorded (or recorded too long ago) nil
    static func lookup(_ host: String) -> Bool? {
        guard let e = entries()[key(host)], Date().timeIntervalSince(e.at) < age(e) else { return nil }
        return e.ok
    }

    /// Records this result (the latest wins). Clears out entries that are too old or
    /// over the limit (least recently recorded first), writes the file in the background
    static func record(_ host: String, ok: Bool, now: Date = Date()) {
        // Read the file once more before merging (when the test and release builds are both running, both record; don't overwrite what the other just recorded)
        var all = load().merging(entries()) { disk, mine in disk.at > mine.at ? disk : mine }
        all[key(host)] = Entry(ok: ok, at: now)
        all = pruned(all, now: now)
        cache = all
        let url = fileURL
        writeQueue.async {
            guard let data = try? JSONEncoder.webImages.encode(all) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Drops entries that are too old (recorded before maxAge); if still more than maxEntries, drops the least recently recorded
    static func pruned(_ all: [String: Entry], now: Date) -> [String: Entry] {
        var fresh = all.filter { now.timeIntervalSince($0.value.at) < age($0.value) }
        if fresh.count > maxEntries {
            for (k, _) in fresh.sorted(by: { $0.value.at < $1.value.at }).prefix(fresh.count - maxEntries) { fresh[k] = nil }
        }
        return fresh
    }

    private static func entries() -> [String: Entry] {
        if let cache { return cache }
        let loaded = load()
        cache = loaded
        return loaded
    }

    private static func load() -> [String: Entry] {
        (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder.webImages.decode([String: Entry].self, from: $0) } ?? [:]
    }

    /// Loads into memory when new content with screenshots is set (on the main thread, it's
    /// small): at paste time the other app is waiting for content, so no file reads then
    static func preload() { _ = entries() }

    /// For self-checks: switch to another file and clear memory (read from the file next time)
    static func testUse(_ url: URL) {
        writeQueue.sync {}   // wait for the previous write to finish
        fileURL = url
        cache = nil
    }
    /// For self-checks: wait for background writes to finish
    static func testFlush() { writeQueue.sync {} }
}

private extension JSONEncoder {
    static var webImages: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
}

private extension JSONDecoder {
    static var webImages: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
