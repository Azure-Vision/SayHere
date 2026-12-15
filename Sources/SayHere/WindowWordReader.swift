import AppKit
import ApplicationServices
import ScreenCaptureKit

/// 从别的软件打开着的词表页面上把词读出来（词表只在网上、又不让复制的软件，比如 Willow Voice）。
/// 只读：用户自己打开那个页面，我们读辅助功能树里的文字；不点它的任何按钮、不改它的数据。
enum WindowWordReader {
    // MARK: - 辅助功能树的小工具

    static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? {
        (attr(el, name) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = attr(el, kAXPositionAttribute), let s = attr(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    static func windows(pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    }

    // MARK: - 读词

    /// 每个软件的词表页：页面上一定有的字（确认用户打开的是词表页，不是首页的历史记录）、侧栏导航的名字（这一栏不读）、
    /// 这个页面上的界面文字（标签页、按钮旁的说明），都是小写
    struct PageSpec {
        var markers: [String]
        var nav: Set<String>
        var ignore: Set<String>
        var listStart: [String] = []   // 截图识别时：词表从写着这些字的那一行往下
    }

    static func spec(_ app: VocabImport.App) -> PageSpec? {
        switch app {
        case .willowVoice:
            // Willow 2.6.17：左边侧栏 Home / Knowledge / Dictionary / Shortcuts / Team Members；词表页分 Personal Terms 和 Shared Terms
            return PageSpec(markers: ["personal terms", "shared terms", "add term", "add a term"],
                            nav: ["home", "knowledge", "dictionary", "shortcuts", "team members", "settings"],
                            ignore: ["personal terms", "shared terms", "add term", "add a term", "auto learning", "auto-learned", "free plan",
                                     "upgrade", "get one month free", "search", "search terms", "edit", "delete", "cancel", "save",
                                     // Shared Terms 没有词时的空白页提示（实测）
                                     "shared term function", "to add your first term, invite teammates."],
                            listStart: ["add term", "personal terms", "shared terms"])
        case .typeless:
            // Typeless（Electron）：网页做的界面，读之前要让它打开网页的辅助功能树。词表页的样子还没在真机上确认过，先不要求标记
            return PageSpec(markers: [], nav: ["home", "history", "dictionary", "settings", "account", "help"],
                            ignore: ["add", "add word", "add new word", "search", "edit", "delete", "cancel", "save"])
        default:
            return nil
        }
    }

    enum Failure: Error {
        case notRunning     // 软件没开
        case noWindow       // 找不到它的窗口（最小化了、在别的桌面也算有，读得到）
        case notOnPage      // 打开的不是词表页
        case unreadable     // 辅助功能、截图识别都读不出东西
    }

    struct Read {
        var words: [String]
        var byOCR = false   // 用截图识别读的（可能有错字）
        var scrolled = false
    }

    /// 读用户打开着的词表页（在后台线程调用：辅助功能每次问答都可能等上零点几秒）
    static func read(_ app: VocabImport.App) async -> Result<Read, Failure> {
        guard let spec = spec(app) else { return .failure(.unreadable) }
        guard let running = app.bundleIDs.lazy.compactMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }).first else {
            return .failure(.notRunning)
        }
        let pid = running.processIdentifier
        // Electron 默认不给网页内容的辅助功能树：打开，读完关回去（原来就开着的不动）
        let turnedOn = app == .typeless ? AX.enableWebAccessibility(pid: pid, allowEUI: true) : nil
        defer { if let turnedOn { AX.restoreWebAccessibility(pid: pid, attribute: turnedOn) } }
        if turnedOn != nil { try? await Task.sleep(nanoseconds: 600_000_000) }   // 网页的树要一会儿才建好

        if AX.isTrusted, let window = mainWindow(pid: pid) {
            var scan = collect(window, spec: spec)
            if !spec.markers.isEmpty, !scan.onPage { return .failure(.notOnPage) }
            var words = scan.words
            // 词多的时候列表只画出看得见的那部分：把滚动条一页一页往下拉着读，读完拉回原来的位置
            var scrolled = false
            for bar in scan.scrollBars {
                guard let start = (attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue else { continue }
                var v = 0.0
                var moved = false
                while v <= 1.0 {
                    guard AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: v)) == .success else { break }
                    moved = true
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    scan = collect(window, spec: spec)
                    for w in scan.words where !words.contains(w) { words.append(w) }
                    if v >= 1.0 { break }
                    v = min(1.0, v + 0.2)
                }
                if moved {
                    scrolled = true
                    AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: start))
                }
            }
            // 认出了词表页、读得到字：这一页就是没有词（比如还没人加的 Shared Terms），不去截图识别
            if !words.isEmpty || (!spec.markers.isEmpty && scan.readable) { return .success(Read(words: words, scrolled: scrolled)) }
        }
        // 辅助功能读不出来：截下它的窗口，识别上面的字（录屏权限我们本来就有）。同样先认出是词表页
        if let o = await ocrWords(pid: pid, spec: spec) {
            if !spec.markers.isEmpty, !o.onPage { return .failure(.notOnPage) }
            if !o.words.isEmpty { return .success(Read(words: o.words, byOCR: true)) }
        }
        return .failure(mainWindow(pid: pid) == nil ? .noWindow : .unreadable)
    }

    /// 主窗口：最大的那个普通窗口（Willow 还有一个底部的小胶囊窗口）
    static func mainWindow(pid: pid_t) -> AXUIElement? {
        // 拆开写：Xcode 16.2 的编译器对一整条表达式报“类型检查太慢”
        func area(_ w: AXUIElement) -> CGFloat {
            guard let f = frame(w) else { return 0 }
            return f.width * f.height
        }
        let standard = kAXStandardWindowSubrole as String
        let normal = windows(pid: pid).filter { w in
            let role = string(w, kAXSubroleAttribute)
            return role == nil || role == standard
        }
        return normal.max { area($0) < area($1) }
    }

    private struct Scan {
        var words: [String] = []
        var readable = false   // 辅助功能读得到这个窗口里的字
        var onPage = false
        var scrollBars: [AXUIElement] = []
    }

    /// 走一遍窗口里的辅助功能树：页面上的文字（按钮、输入框、菜单里的不算，侧栏那一列不算），
    /// 认不认得出是词表页，能拉动的竖直滚动条
    private static func collect(_ window: AXUIElement, spec: PageSpec) -> Scan {
        var scan = Scan()
        var texts: [(String, CGRect?, Bool)] = []   // 字、位置、是不是在滚动区里
        var navRight: CGFloat = -.greatestFiniteMagnitude
        var count = 0
        let skip: Set<String> = [kAXButtonRole, kAXRadioButtonRole, kAXTextFieldRole, kAXTextAreaRole, kAXMenuRole, kAXMenuBarRole,
                                 kAXMenuButtonRole, kAXPopUpButtonRole, kAXCheckBoxRole, kAXToolbarRole, "AXSearchField", kAXComboBoxRole]
        func walk(_ el: AXUIElement, _ depth: Int, inScroll: Bool = false) {
            guard count < 8000, depth < 45 else { return }
            count += 1
            let role = string(el, kAXRoleAttribute) ?? ""
            let labels = [string(el, kAXValueAttribute), string(el, kAXTitleAttribute), string(el, kAXDescriptionAttribute)].compactMap { $0 }
            let lower = labels.map { $0.lowercased() }
            if !scan.onPage, lower.contains(where: { l in spec.markers.contains { l.contains($0) } }) { scan.onPage = true }
            if role == kAXButtonRole || role == kAXRadioButtonRole || role == "AXLink",
               lower.contains(where: { spec.nav.contains($0) }), let f = frame(el) {
                navRight = max(navRight, f.maxX)
            }
            if role == kAXScrollAreaRole, let bar = attr(el, kAXVerticalScrollBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() {
                scan.scrollBars.append(bar as! AXUIElement)
            }
            if skip.contains(role) { return }
            if role == kAXStaticTextRole, let v = string(el, kAXValueAttribute) { texts.append((v, frame(el), inScroll)) }
            for c in children(el) { walk(c, depth + 1, inScroll: inScroll || role == kAXScrollAreaRole) }
        }
        walk(window, 0)
        // 词一般在滚动的列表里（Willow：页面标题、说明、“5 personal terms”在上面，词卡片在下面的滚动区里）：
        // 滚动区里读得到词，就只要滚动区里的
        var page: [String] = [], scrolled: [String] = []
        let listed = texts.contains { $0.2 }   // 滚动区里有字（哪怕都是提示、被筛掉了）：词表就在那里，不再拿页面上别的字凑
        for (t, f, inScroll) in texts {
            if let f, navRight > 0, f.maxX <= navRight + 4 { continue }   // 侧栏那一列
            guard let w = cleanWord(t, spec: spec) else { continue }
            if inScroll { if !scrolled.contains(w) { scrolled.append(w) } } else if !page.contains(w) { page.append(w) }
        }
        scan.words = listed ? scrolled : page
        scan.readable = !texts.isEmpty
        return scan
    }

    /// 一段界面上的字像不像词表里的一条：去掉空白、界面文字、只有数字的
    static func cleanWord(_ raw: String, spec: PageSpec) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 80 else { return nil }
        let k = t.lowercased()
        if spec.ignore.contains(k) || spec.nav.contains(k) { return nil }
        if VocabImport.isInterfaceText(t, strict: true) { return nil }
        if t.allSatisfy({ $0.isNumber || $0.isWhitespace || $0.isPunctuation }) { return nil }
        // 计数：“5 personal terms”“12 words”
        if k.range(of: #"^\d+\s+(\w+\s+)?(terms?|words?|items?|entries|shortcuts?)$"#, options: .regularExpression) != nil { return nil }
        return t
    }

    /// 调试：只走截图识别（--read-window … ocr）
    static func ocrDebug(pid: pid_t, app: VocabImport.App) async -> [String] {
        guard let spec = spec(app) else { return [] }
        return await ocrWords(pid: pid, spec: spec)?.words ?? []
    }

    /// 截图识别：截下它最大的那个窗口，认出上面的每一行字（只看得到屏幕上显示的部分）
    private static func ocrWords(pid: pid_t, spec: PageSpec) async -> (words: [String], onPage: Bool)? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.filter({ $0.owningApplication?.processID == pid && $0.frame.width > 300 && $0.frame.height > 200 })
                .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let k = CGFloat(filter.pointPixelScale)
        cfg.width = Int(window.frame.width * k); cfg.height = Int(window.frame.height * k)
        cfg.showsCursor = false
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }
        let lines = PostProcessor.recognizeText(img)
        // 侧栏：认出来的导航名字最靠右的那一行以左都不要。图标常被认成一两个字符（“& Knowledge”），按“结尾是导航名字”认
        func isNav(_ t: String) -> Bool {
            let k = t.lowercased().trimmingCharacters(in: .whitespaces)
            return spec.nav.contains { k == $0 || k.hasSuffix(" " + $0) }
        }
        // 只算最左边那一列里的导航名字（页面标题也可能叫 Dictionary，不能把它当成侧栏）
        let navLines = lines.filter { isNav($0.text) }
        let navLeft = navLines.map(\.rect.minX).min() ?? 0
        let navRight = navLines.filter { $0.rect.minX <= navLeft + Double(img.width) * 0.03 }.map(\.rect.maxX).max()
        // 词表从“Add Term”按钮那一行往下（上面是标题和说明卡片，卡片里示例图上的字也会被认出来）
        let starts = lines.filter { l in spec.listStart.contains { l.text.lowercased().contains($0) } }
        let listTop = starts.map(\.rect.maxY).max()
        let listLeft = starts.map(\.rect.minX).min()   // 词表的左边（再往左是侧栏）
        let onPage = lines.contains { l in spec.markers.contains { l.text.lowercased().contains($0) } }
        var out: [String] = []
        for l in lines {
            if let navRight, l.rect.maxX <= navRight + 8 { continue }
            if let listTop, l.rect.minY < listTop { continue }
            if let listLeft, l.rect.minX < listLeft - Double(img.width) * 0.02 { continue }
            if isNav(l.text) { continue }
            if let w = cleanWord(l.text, spec: spec), !out.contains(w) { out.append(w) }
        }
        return (out, onPage)
    }

    // MARK: - 调试：整棵树写成文字

    static func dump(pid: pid_t, maxNodes: Int = 4000) -> String {
        var out = ""
        var count = 0
        func walk(_ el: AXUIElement, _ depth: Int) {
            guard count < maxNodes, depth < 40 else { return }
            count += 1
            let role = string(el, kAXRoleAttribute) ?? "?"
            var line = String(repeating: "  ", count: depth) + role
            if let s = string(el, kAXSubroleAttribute) { line += "/" + s }
            for (k, name) in [("title", kAXTitleAttribute), ("desc", kAXDescriptionAttribute), ("id", kAXIdentifierAttribute)] {
                if let v = string(el, name) { line += " \(k)=\"\(v.prefix(80))\"" }
            }
            if let v = attr(el, kAXValueAttribute) {
                if let s = v as? String { if !s.isEmpty { line += " value=\"\(s.prefix(80))\"" } } else if let n = v as? NSNumber { line += " value=\(n)" }
            }
            if let f = frame(el) { line += String(format: " [%.0f,%.0f %.0fx%.0f]", f.minX, f.minY, f.width, f.height) }
            out += line + "\n"
            for c in children(el) { walk(c, depth + 1) }
        }
        for w in windows(pid: pid) { walk(w, 0) }
        return out + "nodes: \(count)\n"
    }
}
