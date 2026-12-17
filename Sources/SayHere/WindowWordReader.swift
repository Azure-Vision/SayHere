import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Reads the words off another app's open dictionary page (for apps whose dictionary lives only online and can't be copied, such as Willow Voice).
/// Read-only: the user opens that page themselves and we read the text in the
/// accessibility tree; we don't click any of its buttons or change its data.
enum WindowWordReader {
    // MARK: - Accessibility tree helpers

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

    // MARK: - Reading words

    /// Each app's dictionary page: text that's always on the page (to confirm the user opened the dictionary
    /// page, not the history on the home page), the sidebar's navigation names (that column isn't read),
    /// and this page's UI text (tabs, captions next to buttons), all lowercase
    struct PageSpec {
        var markers: [String]
        var nav: Set<String>
        var ignore: Set<String>
        var listStart: [String] = []   // for OCR: the dictionary starts at the line with these words and goes down
    }

    static func spec(_ app: VocabImport.App) -> PageSpec? {
        switch app {
        case .willowVoice:
            // Willow 2.6.17: left sidebar Home / Knowledge / Dictionary / Shortcuts / Team Members; the dictionary page has Personal Terms and Shared Terms
            return PageSpec(markers: ["personal terms", "shared terms", "add term", "add a term"],
                            nav: ["home", "knowledge", "dictionary", "shortcuts", "team members", "settings"],
                            ignore: ["personal terms", "shared terms", "add term", "add a term", "auto learning", "auto-learned", "free plan",
                                     "upgrade", "get one month free", "search", "search terms", "edit", "delete", "cancel", "save",
                                     // The empty-state text of Shared Terms when it has no words (tested)
                                     "shared term function", "to add your first term, invite teammates."],
                            listStart: ["add term", "personal terms", "shared terms"])
        case .typeless:
            // Typeless (Electron): a web UI, so its web accessibility tree has to be turned on before reading. Its
            // dictionary page hasn't been checked on a real machine yet, so no markers are required for now
            return PageSpec(markers: [], nav: ["home", "history", "dictionary", "settings", "account", "help"],
                            ignore: ["add", "add word", "add new word", "search", "edit", "delete", "cancel", "save"])
        default:
            return nil
        }
    }

    enum Failure: Error {
        case notRunning     // app not running
        case noWindow       // its window can't be found (minimized or on another desktop still counts as found, it's readable)
        case notOnPage      // the open page isn't the dictionary page
        case unreadable     // neither accessibility nor OCR could read anything
    }

    struct Read {
        var words: [String]
        var byOCR = false   // read by OCR (may contain typos)
        var scrolled = false
    }

    /// Reads the dictionary page the user has open (call on a background thread: each accessibility request may wait a few tenths of a second)
    static func read(_ app: VocabImport.App) async -> Result<Read, Failure> {
        guard let spec = spec(app) else { return .failure(.unreadable) }
        guard let running = app.bundleIDs.lazy.compactMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }).first else {
            return .failure(.notRunning)
        }
        let pid = running.processIdentifier
        // Electron doesn't provide the web content's accessibility tree by default: turn it
        // on, and back off after reading (leave it alone if it was already on)
        let turnedOn = app == .typeless ? AX.enableWebAccessibility(pid: pid, allowEUI: true) : nil
        defer { if let turnedOn { AX.restoreWebAccessibility(pid: pid, attribute: turnedOn) } }
        if turnedOn != nil { try? await Task.sleep(nanoseconds: 600_000_000) }   // the web tree takes a moment to build

        if AX.isTrusted, let window = mainWindow(pid: pid) {
            var scan = collect(window, spec: spec)
            if !spec.markers.isEmpty, !scan.onPage { return .failure(.notOnPage) }
            var words = scan.words
            // With many words, the list only draws the visible part: scroll down page by page while reading, then scroll back to where it was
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
            // Recognized the dictionary page and could read text: this page simply has no words (e.g. a Shared Terms nobody has added to yet), so no OCR
            if !words.isEmpty || (!spec.markers.isEmpty && scan.readable) { return .success(Read(words: words, scrolled: scrolled)) }
        }
        // Accessibility can't read it: capture its window and recognize the text on it (we already
        // have screen recording permission). Again, confirm it's the dictionary page first
        if let o = await ocrWords(pid: pid, spec: spec) {
            if !spec.markers.isEmpty, !o.onPage { return .failure(.notOnPage) }
            if !o.words.isEmpty { return .success(Read(words: o.words, byOCR: true)) }
        }
        return .failure(mainWindow(pid: pid) == nil ? .noWindow : .unreadable)
    }

    /// Main window: the largest ordinary window (Willow also has a small pill window at the bottom)
    static func mainWindow(pid: pid_t) -> AXUIElement? {
        // Split up: as one expression, Xcode 16.2's compiler reports that type-checking it takes too long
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
        var readable = false   // accessibility can read the text in this window
        var onPage = false
        var scrollBars: [AXUIElement] = []
    }

    /// Walks the window's accessibility tree once: the text on the page (not in buttons, text fields or menus, not in the sidebar column),
    /// whether it's recognizably the dictionary page, and a vertical scroll bar that can be moved
    private static func collect(_ window: AXUIElement, spec: PageSpec) -> Scan {
        var scan = Scan()
        var texts: [(String, CGRect?, Bool)] = []   // text, position, whether it's inside a scroll area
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
        // Words are usually in a scrolling list (Willow: page title, description and "5 personal terms" at the top, the word cards in the scroll area below):
        // if words can be read in the scroll area, take only those
        var page: [String] = [], scrolled: [String] = []
        let listed = texts.contains { $0.2 }   // text in the scroll area (even if it's all hints that get filtered out): the dictionary is there, so don't fill in with other text on the page
        for (t, f, inScroll) in texts {
            if let f, navRight > 0, f.maxX <= navRight + 4 { continue }   // the sidebar column
            guard let w = cleanWord(t, spec: spec) else { continue }
            if inScroll { if !scrolled.contains(w) { scrolled.append(w) } } else if !page.contains(w) { page.append(w) }
        }
        scan.words = listed ? scrolled : page
        scan.readable = !texts.isEmpty
        return scan
    }

    /// Whether a piece of UI text looks like a dictionary entry: drops whitespace, UI text and numbers-only text
    static func cleanWord(_ raw: String, spec: PageSpec) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 80 else { return nil }
        let k = t.lowercased()
        if spec.ignore.contains(k) || spec.nav.contains(k) { return nil }
        if VocabImport.isInterfaceText(t, strict: true) { return nil }
        if t.allSatisfy({ $0.isNumber || $0.isWhitespace || $0.isPunctuation }) { return nil }
        // Counts: "5 personal terms", "12 words"
        if k.range(of: #"^\d+\s+(\w+\s+)?(terms?|words?|items?|entries|shortcuts?)$"#, options: .regularExpression) != nil { return nil }
        return t
    }

    /// Debugging: OCR only (--read-window … ocr)
    static func ocrDebug(pid: pid_t, app: VocabImport.App) async -> [String] {
        guard let spec = spec(app) else { return [] }
        return await ocrWords(pid: pid, spec: spec)?.words ?? []
    }

    /// OCR: captures its largest window and recognizes every line of text on it (only what's shown on screen)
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
        // Sidebar: drop everything left of the rightmost recognized navigation name. Icons are often
        // recognized as a character or two ("& Knowledge"), so match on "ends with a navigation name"
        func isNav(_ t: String) -> Bool {
            let k = t.lowercased().trimmingCharacters(in: .whitespaces)
            return spec.nav.contains { k == $0 || k.hasSuffix(" " + $0) }
        }
        // Count only navigation names in the leftmost column (the page title may also be Dictionary, which mustn't be taken for the sidebar)
        let navLines = lines.filter { isNav($0.text) }
        let navLeft = navLines.map(\.rect.minX).min() ?? 0
        let navRight = navLines.filter { $0.rect.minX <= navLeft + Double(img.width) * 0.03 }.map(\.rect.maxX).max()
        // The dictionary starts at the line of the "Add Term" button and goes down (above it are the
        // title and a description card, and text in the card's example image gets recognized too)
        let starts = lines.filter { l in spec.listStart.contains { l.text.lowercased().contains($0) } }
        let listTop = starts.map(\.rect.maxY).max()
        let listLeft = starts.map(\.rect.minX).min()   // left edge of the dictionary (further left is the sidebar)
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

    // MARK: - Debugging: the whole tree as text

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
