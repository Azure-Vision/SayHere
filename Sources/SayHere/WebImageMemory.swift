import Foundation

/// 认不出的网页能不能贴截图，按网站记在本机（Clipboard.webTargetName / webTryTargetName / webTextTargetName 怎么挑，见 PasteController.matches）。
/// 能不能贴事先看不出来（textarea 和 contenteditable 在辅助功能里都是 AXTextArea），只能贴了再看（PasteController.verifyWebImages）：
/// - 第一次在这个网站贴（没记过）：先贴不标“图N”的文字（结尾也不说附了截图），再一张张贴截图，贴完核对；
/// - 看出贴进去了 → 记“能”：以后文字里标“图N”，照样一张张贴；
/// - 三次都没看到 → 记“不能”：以后只贴文字，不再试着贴图，胶囊上说截图没贴、按钮在访达里选中截图；
/// - 读不准的（焦点换了、读超时、中途作废）不记。
/// 只记域名、结果、什么时候记的（不记网址路径、内容，不联网），最多 300 个网站。“能”60 天、“不能”7 天后忘掉，到时再试一次：
/// 记了“不能”的网站不再贴图，也就不会再核对，记错了（预览出来得特别慢、离输入框太远没看到）只能等它过期。
/// 存在 ~/Library/Application Support/SayHere/web-images.json
enum WebImageMemory {
    struct Entry: Codable, Equatable {
        var ok: Bool
        var at: Date
    }

    static let maxEntries = 300
    static let maxAge: TimeInterval = 60 * 86_400
    static let maxAgeNo: TimeInterval = 7 * 86_400
    static func age(_ e: Entry) -> TimeInterval { e.ok ? maxAge : maxAgeNo }

    /// 存哪（自检换成临时文件）
    nonisolated(unsafe) static var fileURL = Storage.modelsRoot.deletingLastPathComponent().appendingPathComponent("web-images.json")
    /// 读进内存的（第一次用时从文件读；只在主线程读写）
    nonisolated(unsafe) private static var cache: [String: Entry]?
    private static let writeQueue = DispatchQueue(label: "sayhere.webimages", qos: .utility)

    /// 记的是哪个名字：域名小写、去掉开头的 www.（www.example.com 和 example.com 是同一个网站）
    static func key(_ host: String) -> String {
        let h = host.lowercased()
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    /// 这个网站上次贴截图的结果：能 true、不能 false、没记过（或者太久以前记的）nil
    static func lookup(_ host: String) -> Bool? {
        guard let e = entries()[key(host)], Date().timeIntervalSince(e.at) < age(e) else { return nil }
        return e.ok
    }

    /// 记下这次的结果（以最近一次为准）。太旧的、超出条数的（最久没记的先去掉）一起清掉，在后台写文件
    static func record(_ host: String, ok: Bool, now: Date = Date()) {
        // 先读一次文件再合并（测试版和正式版同时开着时，两边都在记，不把对方刚记的覆盖掉）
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

    /// 去掉太旧的（maxAge 以前记的）；还多于 maxEntries 就去掉最久没记的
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

    /// 放进有截图的新内容时先读进内存（主线程上，很小）：粘贴时对方等着要内容，那时不读文件
    static func preload() { _ = entries() }

    /// 自检用：换一个文件、清掉内存里的（下次从文件读）
    static func testUse(_ url: URL) {
        writeQueue.sync {}   // 等上一次的写完
        fileURL = url
        cache = nil
    }
    /// 自检用：等后台写完
    static func testFlush() { writeQueue.sync {} }
}

private extension JSONEncoder {
    static var webImages: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
}

private extension JSONDecoder {
    static var webImages: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
