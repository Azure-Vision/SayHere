import AppKit
import ApplicationServices
import NaturalLanguage
import ScreenCaptureKit

/// At the moment the shortcut is pressed, read the screen text the user is most likely responding to and split it into terms for speech recognition (Soniox `context.terms`).
///
/// Why: common words plainly written on screen get heard as a homophone (内测→那一侧, 问一下→炖一下, 本机→本期, 密钥→迷药).
/// The root cause is that the recognizer doesn't know what the user is replying to; in the eval, putting the terms of the message above the input box into terms fixed all 4 reproducible real errors,
/// and the other recordings had fewer errors too.
///
/// What it reads (only the window with the cursor, only at the moment of the press; never when not recording):
/// - Accessibility: from the focused input box upward, look at preceding siblings level by level, collecting text above the input box's top edge in the same column (in a chat, the conversation being replied to),
///   ≤1,500 characters, ≤0.15 s; the window title; selected text; the text around the caret in the input box (in documents and terminals, the content near the cursor).
/// - When Accessibility gives nothing or under 80 characters (WeChat 4.x exposes nothing, Electron's web tree isn't built yet): capture that column and OCR it (~0.3–0.6 s).
///
/// When nothing is read (exactly as before): no Accessibility permission (can't confirm the focus isn't a password field), the focus is a password field or protected content,
/// a password manager is frontmost, the focus is in a search field, the focus isn't an input box, no usable text. No screenshot when a password field is seen in the window (it would capture the plain text after "Show password").
/// Each term also goes through CorrectionRules.looksLikeSecret (anything like a key, token or ID number is dropped); long digit strings, URLs and emails are dropped too.
///
/// Terms go only to the speech recognition provider (the app connects directly, not through our servers); a copy is saved locally in the recording folder as .screen-context.json (for the pinyin backstop and re-transcribing).
/// .diag.json records only numbers: where it was read from, how many terms, how long the read took, how long the stream waited.
enum ScreenContext {
    /// The stream config waits at most this long after the press (audio is buffered until connected anyway; sending the config later loses no audio and doesn't change how soon results arrive after stop)
    static let configDeadline: Double = 0.7
    /// Overall cap for the screen read (OCR finishing after configDeadline is only used for the pinyin backstop after stop)
    static let readDeadline: Double = 1.6
    /// After stop, the pinyin backstop waits for the screen read up to this long after the press (very short recordings don't wait longer)
    static let stopWait: Double = 1.0
    static let axBudget: Double = 0.15
    static let maxColumnChars = 1_500
    static let minAXChars = 80
    static let caretBefore = 600, caretAfter = 300
    static let maxTerms = 100

    // MARK: - Result

    /// The read result. The raw text read (title, selection, around the caret, the column above, OCR) stays in memory only, for splitting into terms;
    /// only filtered terms are saved into the recording folder (.screen-context.json): the terms sent to the recognizer and the 2–4 character Han words for the pinyin backstop
    struct Read: Codable {
        var source = "none"        // ax / ocr / none (the command line's --screen-text is file)
        var reason: String?        // reason for none: no_ax / secure / password_manager / search / no_input / own_app / remote_screen / busy / timeout / nothing
        var title: String?
        var selected: String?
        var caret: String?
        var column: [String] = []  // nearest to the input box first
        var ocr: [String] = []
        var readMs = 0
        var terms: [String] = []
        var backstopWords: [String] = []

        static let fileName = ".screen-context.json"
        private enum CodingKeys: String, CodingKey { case source, reason, readMs, terms, backstopWords }

        /// Text to split into terms, by importance: selection, around the caret, the column above (nearest first), OCR, window title
        var pieces: [String] {
            guard source != "none" else { return [] }
            return [selected, caret].compactMap { $0 } + column + ocr + [title].compactMap { $0 }
        }

        /// Split into terms (terms, pinyin backstop words); if no terms come out, it counts as none
        func finished() -> Read {
            var r = self
            r.terms = ScreenContext.terms(from: pieces)
            r.backstopWords = ScreenContext.backstopWords(from: pieces)
            if r.terms.isEmpty, r.backstopWords.isEmpty { return .none("nothing", ms: readMs) }
            return r
        }

        static func none(_ reason: String, ms: Int = 0) -> Read { Read(reason: reason, readMs: ms) }

        func save(in dir: URL) {
            if let data = try? JSONEncoder().encode(self) { try? data.write(to: dir.appendingPathComponent(Self.fileName)) }
        }
        static func load(in dir: URL) -> Read? {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)) else { return nil }
            return try? JSONDecoder().decode(Read.self, from: data)
        }
    }

    // MARK: - Where not to read

    /// Password managers (bundle ID prefixes, compared in lowercase): when one is frontmost, neither read nor capture; their windows are excluded from screenshots
    static let passwordManagerPrefixes = [
        "com.1password", "com.agilebits", "com.bitwarden", "com.dashlane", "com.callpod.keeper", "com.keepersecurity",
        "com.lastpass", "in.sinew.enpass", "me.proton.pass", "ch.protonmail.pass", "org.keepassxc", "com.kpassapp",
        "com.nordsec.nordpass", "com.siber.roboform", "com.apple.passwords", "com.apple.keychainaccess", "com.strongbox",
        "com.markmcguill.strongbox", "com.remembear", "com.okta.passwordless",
    ]

    /// Virtual machines, remote desktops, screen sharing (the window shows another computer's screen; Accessibility can't tell whether there's a password field in it)
    static let remoteScreenPrefixes = [
        "com.parallels", "com.vmware", "com.utmapp", "com.microsoft.rdc", "com.apple.screensharing", "com.realvnc", "com.teamviewer",
        "com.anydesk", "com.citrix", "com.oracle.virtualbox", "org.virtualbox", "com.jumpdesktop", "com.parsec", "com.splashtop",
        "com.nomachine", "com.google.chromeremotedesktop", "net.whatsapp.whatsapp-remote",
    ]
    static func isRemoteScreen(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return remoteScreenPrefixes.contains { id.hasPrefix($0) }
    }

    /// Window titles that look like signing in or entering a password
    static func looksLikeSignIn(_ title: String) -> Bool {
        let t = title.lowercased()
        return ["password", "passcode", "sign in", "sign-in", "log in", "login", "密码", "登录", "登入", "パスワード", "ログイン", "비밀번호", "로그인"]
            .contains { t.contains($0) }
    }

    /// Chat apps that expose nothing to Accessibility and can only be captured (with no focused element, only these get captured, guessing the chat column). Chromium / Electron ones don't count:
    /// their web tree also "shows nothing" before it's built, and could be a web password vault or a remote desktop
    static let blindChatApps: Set<String> = ["com.tencent.xinwechat"]
    static func noFocusOCRAllowed(bundleID: String?, chromium: Bool) -> Bool {
        guard let id = bundleID?.lowercased(), !chromium else { return false }
        return blindChatApps.contains(id)
    }

    /// Whether OCR is allowed: the input box position is known, the upward walk completed (not cut off by time or node count), no password field or other input box seen, and the title doesn't look like a sign-in page
    static func ocrAllowed(inputKnown: Bool, walkComplete: Bool, sawSecure: Bool, signInTitle: Bool) -> Bool {
        inputKnown && walkComplete && !sawSecure && !signInTitle
    }

    static func isPasswordManager(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return passwordManagerPrefixes.contains { id.hasPrefix($0) }
    }

    /// Search field: role / subrole is AXSearchField, or the description, placeholder or identifier says "search"
    static func isSearchField(role: String?, subrole: String?, labels: [String]) -> Bool {
        if role == "AXSearchField" || subrole == "AXSearchField" { return true }
        let words = ["search", "搜索", "搜尋", "検索", "검색", "find in", "查找", "rechercher", "suchen", "buscar"]
        return labels.contains { l in let s = l.lowercased(); return words.contains { s.contains($0) } }
    }

    static func isSecure(role: String?, subrole: String?, protected: Bool) -> Bool {
        AX.isSecure(role: role, subrole: subrole) || protected
    }

    // MARK: - Reading (called on a background thread; started by ScreenContextRead when the shortcut is pressed)

    /// The previous read hasn't finished (the other app is hung): skip this one, so each press doesn't pile up another thread
    private static let busyLock = NSLock()
    nonisolated(unsafe) private static var busy = false

    static func read(front: NSRunningApplication?, started t0: CFTimeInterval) -> Read {
        func ms() -> Int { Int((CACurrentMediaTime() - t0) * 1000) }
        guard busyLock.withLock({ () -> Bool in if busy { return false }; busy = true; return true }) else { return .none("busy") }
        defer { busyLock.withLock { busy = false } }
        let deadline = t0 + readDeadline
        func late() -> Bool { CACurrentMediaTime() > deadline }
        guard let front else { return .none("no_app", ms: ms()) }
        let pid = front.processIdentifier
        if pid == ProcessInfo.processInfo.processIdentifier { return .none("own_app", ms: ms()) }
        if isPasswordManager(front.bundleIdentifier) { return .none("password_manager", ms: ms()) }
        // Virtual machines, remote desktops, screen sharing: the window shows another computer's screen; can't tell whether there's a password field in it
        if isRemoteScreen(front.bundleIdentifier) { return .none("remote_screen", ms: ms()) }
        // No Accessibility permission: can't confirm the focus isn't a password field, so not a single character is read
        guard AX.isTrusted else { return .none("no_ax", ms: ms()) }

        var r = Read()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var inputFrame: CGRect?
        var windowFrame: CGRect?
        var mayOCR = false
        if let v = attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() {
            let el = v as! AXUIElement
            let n = node(el, labels: true)
            if n.secure { return .none("secure", ms: ms()) }
            // Couldn't get a clear answer on whether the focus is a password field (timeout): don't read. Errors in the other attributes only mean no screenshot
            if n.failed { return .none(n.reason, ms: ms()) }
            var incomplete = n.partial
            if isSearchField(role: n.role, subrole: n.subrole, labels: n.labels) { return .none("search", ms: ms()) }
            guard AX.isTextInput(el, bundleID: front.bundleIdentifier) else { return .none("no_input", ms: ms()) }
            if late() { return .none("timeout", ms: ms()) }
            inputFrame = n.frame
            // The editable ancestor (an input box in a web page): whether it's a password field must be clear too; a timeout asking it also means no read
            let (rootValue, rootErr) = attrResult(el, AX.editableAncestorAttribute)
            if let rootErr { return .none("timeout:\(rootErr.rawValue)", ms: ms()) }
            if let root = rootValue, CFGetTypeID(root) == AXUIElementGetTypeID() {
                let rn = node(root as! AXUIElement)
                if rn.secure { return .none("secure", ms: ms()) }
                if rn.failed { return .none(rn.reason, ms: ms()) }
                if rn.partial { incomplete = true }
                inputFrame = rn.frame ?? inputFrame
            }
            // Window: if unclear, we just don't know its position and title, and take no screenshot
            let (winValue, winErr) = attrResult(el, kAXWindowAttribute)
            if winErr != nil { incomplete = true }
            if let w = winValue, CFGetTypeID(w) == AXUIElementGetTypeID() {
                let wn = node(w as! AXUIElement)
                if wn.failed || wn.partial { incomplete = true }
                windowFrame = wn.frame
                r.title = clip(attr(w as! AXUIElement, kAXTitleAttribute) as? String, 200)
            }
            r.selected = selectedText(el)
            r.caret = caretText(el)
            var walkComplete = false, sawSecure = false
            if let input = inputFrame, !late() {
                let walk = column(from: el, input: input, window: windowFrame, deadline: min(deadline, CACurrentMediaTime() + axBudget))
                r.column = walk.texts
                sawSecure = walk.sawSecure
                walkComplete = walk.complete
            }
            mayOCR = ocrAllowed(inputKnown: inputFrame != nil, walkComplete: walkComplete && !incomplete, sawSecure: sawSecure,
                                signInTitle: r.title.map(looksLikeSignIn) ?? false)
        } else {
            // No focused element: in apps whose UI is readable, no control is focused (don't read, as before). Only the listed chat apps that expose nothing (WeChat 4.x) get captured
            guard noFocusOCRAllowed(bundleID: front.bundleIdentifier, chromium: AX.isChromiumApp(pid: pid)) else { return .none("no_input", ms: ms()) }
            if AX.exposesContent(pid: pid) { return .none("no_input", ms: ms()) }
            if let w = attr(app, kAXFocusedWindowAttribute) ?? attr(app, kAXMainWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() {
                let wn = node(w as! AXUIElement)
                if wn.failed || wn.partial { return .none(wn.reason, ms: ms()) }   // this branch relies on the screenshot alone: if the window is unclear, don't capture
                windowFrame = wn.frame
                r.title = clip(attr(w as! AXUIElement, kAXTitleAttribute) as? String, 200)
            }
            // Window title looks like signing in or entering a password: don't capture
            if let t = r.title, looksLikeSignIn(t) { return .none("secure", ms: ms()) }
            mayOCR = true
        }

        let axChars = ([r.selected, r.caret].compactMap { $0 } + r.column).reduce(0) { $0 + $1.count }
        if axChars >= minAXChars {
            r.source = "ax"
        } else if mayOCR, !late(), let region = ocrRegion(input: inputFrame, window: windowFrame) {
            r.ocr = ocr(region, exclude: pid, deadline: deadline)
            if r.ocr.joined().count >= 10 { r.source = "ocr" }
        }
        if r.source == "none", axChars + (r.title?.count ?? 0) >= 20 { r.source = "ax" }
        r.readMs = ms()
        guard r.source != "none" else { return .none("nothing", ms: r.readMs) }
        return r.finished()
    }

    // MARK: - Accessibility

    /// Each query to an element waits at most 0.1 s (a hung app mustn't drag the read out to several seconds)
    private static let timeout: Float = 0.1

    /// Like attr, but tells "no such attribute" (nil, nil) apart from "timed out or errored while asking" (nil, error)
    private static func attrResult(_ el: AXUIElement, _ name: String) -> (AnyObject?, AXError?) {
        AXUIElementSetMessagingTimeout(el, timeout)
        var v: AnyObject?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        if err == .success { return (v, nil) }
        return (nil, notSupported.contains(err) ? nil : err)
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        AXUIElementSetMessagingTimeout(el, timeout)
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private static func clip(_ s: String?, _ n: Int) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s.count > n ? String(s.prefix(n)) : s
    }

    struct Node {
        var role = "", subrole: String?
        var texts: [String] = []      // value, title, description (groups: description only); none for password fields and protected content
        var labels: [String] = []     // description, placeholder, identifier (to recognize search fields)
        var frame: CGRect?
        var kids: [AXUIElement] = []
        var secure = false
        /// Role, subrole or protected flag unclear (timeout, error): we don't know whether it's a password field
        var failed = false
        /// Other attributes (children, frame, character count, title…) errored: we know whether it's a password field, but what's below and its position are incomplete — no screenshot, and this branch counts as not fully walked
        var partial = false
        var error: AXError?           // which kind of error it was (the code goes into diagnostics)
        var protectedAnswer: AXError? // the error answered for AXProtectedContent (-25205 unsupported = normal; others make this app unreadable, counted in --survey)
        /// The reason recorded in diagnostics when failed or partial: like timeout:-25204
        var reason: String { "timeout:\(error?.rawValue ?? 0)" }
    }

    /// These errors mean "attribute not supported, no value", not failures (apps answer differently)
    private static let notSupported: Set<AXError> = [.attributeUnsupported, .noValue, .notImplemented, .illegalArgument,
                                                     .parameterizedAttributeUnsupported]

    private static let protectedContent = "AXProtectedContent"
    /// The value (AXValue) isn't in here: values of input boxes, editors and terminals can be several MB, so check the role first and only ask static text for its value
    private static let nodeNames = [kAXRoleAttribute, kAXSubroleAttribute, kAXNumberOfCharactersAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                    kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, protectedContent] as CFArray
    private static let valueRoles: Set<String> = ["AXStaticText", "AXHeading"]

    /// Ask for all of a node's attributes at once (one round trip; static text asks once more for its value)
    static func node(_ el: AXUIElement, labels: Bool = false) -> Node {
        AXUIElementSetMessagingTimeout(el, timeout)
        var raw: CFArray?
        var v: [Any?] = Array(repeating: nil, count: 9)
        var n = Node()
        let r = AXUIElementCopyMultipleAttributeValues(el, nodeNames, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        if r == .success, let list = raw as? [Any], list.count == 9 {
            // An unsupported, valueless or failed attribute comes back as an AXValue of type AXError
            v = list.enumerated().map { i, x -> Any? in
                guard CFGetTypeID(x as CFTypeRef) == AXValueGetTypeID(), AXValueGetType(x as! AXValue) == .axError else { return x }
                var err = AXError.success
                AXValueGetValue(x as! AXValue, .axError, &err)
                if i == 8 { n.protectedAnswer = err }
                // Role, subrole, protected flag (deciding whether it's a password field): only "unsupported" and "no value" are accepted; any other answer (including -25208 not implemented, -25201 illegal argument) counts as unclear;
                // other attributes: apps answer differently, so nothing in notSupported is an error, and anything else only means incomplete
                let secureSlot = [0, 1, 8].contains(i)
                if secureSlot ? (err == .attributeUnsupported || err == .noValue) : notSupported.contains(err) { return nil }
                if secureSlot { n.failed = true } else { n.partial = true }
                n.error = n.error ?? err
                return nil
            }
            // Didn't even answer the role: same as not asking at all
            if v[0] == nil { n.failed = true }
        } else {
            n.failed = true
            n.error = r == .success ? .failure : r
        }
        n.role = v[0] as? String ?? ""
        n.subrole = v[1] as? String
        n.secure = isSecure(role: n.role, subrole: n.subrole, protected: (v[8] as? Bool) == true)
        if !n.secure {
            if valueRoles.contains(n.role), (v[2] as? Int).map({ $0 <= 5_000 }) ?? true, let value = attr(el, kAXValueAttribute) as? String {
                v[2] = value
            } else {
                v[2] = nil
            }
            for i in (n.role == "AXGroup" ? 4...4 : 2...4) {
                if let s = v[i] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { n.texts.append(String(s.prefix(500))) }
            }
        }
        n.frame = frame(v[5], v[6])
        n.kids = v[7] as? [AXUIElement] ?? []
        if labels {
            n.labels = [kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXTitleAttribute, kAXIdentifierAttribute]
                .compactMap { attr(el, $0) as? String }
        }
        return n
    }

    private static func frame(_ p: Any?, _ s: Any?) -> CGRect? {
        guard let p, let s, CFGetTypeID(p as CFTypeRef) == AXValueGetTypeID(), CFGetTypeID(s as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private static let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXLink", "AXGroup"]
    /// Other input boxes (drafts, search fields) aren't collected or looked into
    private static let editableRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField", "AXSecureTextField"]

    /// Whether this frame is in "the column above the input box": above the input box's top edge (up to 900pt above), overlapping it horizontally, inside the window
    static func isAbove(_ f: CGRect?, input: CGRect, window: CGRect?) -> Bool {
        guard let f, f.width > 0, f.height > 0 else { return false }
        if let window, !window.intersects(f) { return false }
        let col = input.insetBy(dx: -40, dy: 0)
        return f.maxY <= input.minY + 6 && f.maxX > col.minX && f.minX < col.maxX && f.minY > input.minY - 900
    }

    /// From the focus upward, look at siblings level by level (preceding ones first, in reverse; then following ones), collecting text in "the column above", nearest to the input box first
    /// sawSecure: saw a password field or protected content, or another input box in the column above (then no screenshot).
    /// complete: walked all the way to the window level without being cut off by time, node count or character count (if cut off, we don't know whether the unvisited part has a password field: no screenshot)
    static func column(from focused: AXUIElement, input: CGRect, window: CGRect?, deadline: CFTimeInterval)
        -> (texts: [String], sawSecure: Bool, complete: Bool) {
        var items: [(text: String, frame: CGRect)] = []
        var visited = 0
        var sawSecure = false
        var cut = false
        var chars = 0
        func walk(_ el: AXUIElement, _ depth: Int) {
            guard depth < 40, visited < 4_000, CACurrentMediaTime() < deadline else { cut = true; return }
            visited += 1
            let n = node(el)
            if n.failed || n.partial { cut = true; if n.failed { return } }   // unclear: counts as not fully walked, no screenshot (don't look further down when it's unclear whether it's a password field)
            if n.secure { sawSecure = true; return }
            if editableRoles.contains(n.role) {
                // Another input box in the column above (in sign-up forms, the password field after "Show password" is an ordinary input box): no screenshot, so the plain text isn't captured
                if isAbove(n.frame, input: input, window: window) { sawSecure = true }
                return
            }
            if textRoles.contains(n.role), let f = n.frame, isAbove(f, input: input, window: window) {
                for t in n.texts { items.append((t, f)); chars += t.count }
            }
            for k in n.kids { walk(k, depth + 1) }
        }
        var cur = focused
        var level = 0
        var reachedWindow = false
        outer: while level < 30 {
            guard CACurrentMediaTime() < deadline else { cut = true; break }
            // Reaching the top only counts when there's no parent left; a timeout or error asking for the parent counts as not fully walked
            var pv: AnyObject?
            AXUIElementSetMessagingTimeout(cur, timeout)
            let err = AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &pv)
            guard err == .success, let p = pv, CFGetTypeID(p) == AXUIElementGetTypeID() else {
                if err == .noValue || err == .attributeUnsupported { reachedWindow = true } else { cut = true }
                break
            }
            let parent = p as! AXUIElement
            let pn = node(parent)
            if pn.failed { cut = true; break }
            if pn.partial { cut = true }
            if pn.role == "AXWindow" || pn.role == "AXApplication" { reachedWindow = true; break }
            let idx = pn.kids.firstIndex { CFEqual($0, cur) } ?? pn.kids.count
            let order = Array(pn.kids[..<idx].reversed()) + Array(pn.kids[min(idx + 1, pn.kids.count)...])
            for k in order {
                walk(k, 0)
                if chars >= maxColumnChars * 2 { cut = true; break outer }
                if CACurrentMediaTime() >= deadline { cut = true; break outer }
            }
            cur = parent
            level += 1
        }
        // Nearest to the input box first; identical text kept once; ≤1,500 characters in total
        let sorted = items.sorted { ($0.frame.maxY, -$0.frame.minX) > ($1.frame.maxY, -$1.frame.minX) }
        var seen = Set<String>(), out: [String] = [], total = 0
        for it in sorted where !seen.contains(it.text) {
            if total + it.text.count > maxColumnChars { break }
            seen.insert(it.text)
            out.append(it.text)
            total += it.text.count
        }
        return (out, sawSecure, reachedWindow && !cut)
    }

    /// Selected text (a big selection isn't read: even looking at only the first 1,000 characters means fetching the whole selection first)
    private static func selectedText(_ el: AXUIElement) -> String? {
        guard let sel = attr(el, kAXSelectedTextRangeAttribute), CFGetTypeID(sel) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(sel as! AXValue, .cfRange, &range), range.length > 0, range.length <= 5_000 else { return nil }
        return clip(attr(el, kAXSelectedTextAttribute) as? String, 1_000)
    }

    /// The text around the caret in the input box (in documents and terminals, near the cursor; in a chat input box, the draft)
    private static func caretText(_ el: AXUIElement) -> String? {
        guard let sel = attr(el, kAXSelectedTextRangeAttribute), CFGetTypeID(sel) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(sel as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        let total = attr(el, kAXNumberOfCharactersAttribute) as? Int
        let lo = max(0, range.location - caretBefore)
        var r = CFRange(location: lo, length: range.location + range.length - lo + caretAfter)
        if let total { r.length = max(0, min(r.length, total - lo)) }
        guard r.length > 0, let v = AXValueCreate(.cfRange, &r) else { return nil }
        var out: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, v, &out) == .success else { return nil }
        return clip(out as? String, caretBefore + caretAfter + 200)
    }

    // MARK: - OCR

    /// Which area to capture (global coordinates, origin at the top left):
    /// - Document-like (very tall input box): the visible part of the input box;
    /// - Chat-like: the column above the input box (40pt extra on each side, up to 600pt high);
    /// - No input box position (WeChat 4.x): guess the chat column: the right 68% of the window, from below the title bar down to 75% of the window height (the input box is below that)
    static func ocrRegion(input: CGRect?, window: CGRect?) -> CGRect? {
        var region: CGRect
        if let input {
            if input.height > 220 {
                region = window.map { input.intersection($0) } ?? input
            } else {
                let top = max(window?.minY ?? -.greatestFiniteMagnitude, input.minY - 600)
                region = CGRect(x: input.minX - 40, y: top, width: input.width + 80, height: input.minY - top)
                if let window { region = region.intersection(window) }
            }
        } else if let w = window {
            region = CGRect(x: w.minX + w.width * 0.32, y: w.minY + 60, width: w.width * 0.68, height: w.height * 0.75 - 60)
        } else {
            return nil
        }
        guard !region.isNull, region.width >= 80, region.height >= 40 else { return nil }
        return region
    }

    /// Capture this area of the screen (excluding our own and password managers' windows), OCR it, and return the lines of text
    private static func ocr(_ region: CGRect, exclude pid: pid_t, deadline: CFTimeInterval) -> [String] {
        // No screen recording permission yet (only asked when the first recording starts): don't capture, so the system's permission prompt doesn't pop up here first
        guard CGPreflightScreenCaptureAccess() else { return [] }
        guard let content: SCShareableContent = wait(deadline, { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }),
              let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: region.midX, y: region.midY)) }) ?? content.displays.first
        else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter { $0.processID == own || isPasswordManager($0.bundleIdentifier) }
        let rect = region.intersection(display.frame)
        guard !rect.isNull, rect.width >= 40, rect.height >= 20 else { return [] }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        // Capture Retina screens at actual pixels (CGDisplayPixelsWide gives points in scaled modes)
        let scale = CGDisplayCopyDisplayMode(display.displayID).map { Double($0.pixelWidth) / max(1, Double($0.width)) } ?? 2
        cfg.sourceRect = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        cfg.width = Int(rect.width * max(1, scale))
        cfg.height = Int(rect.height * max(1, scale))
        cfg.showsCursor = false
        guard let img: CGImage = wait(deadline, { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) }) else { return [] }
        guard CACurrentMediaTime() < deadline else { return [] }
        return PostProcessor.recognizeText(img).map(\.text)
    }

    /// Wait on a background thread for an async call, up to deadline
    private final class Box<T>: @unchecked Sendable {
        var value: T?
        let lock = NSLock()
    }
    private static func wait<T>(_ deadline: CFTimeInterval, _ op: @escaping @Sendable () async throws -> T) -> T? {
        guard CACurrentMediaTime() < deadline else { return nil }
        let box = Box<T>(), sem = DispatchSemaphore(value: 0)
        Task.detached {
            let v = try? await op()
            box.lock.withLock { box.value = v }
            sem.signal()
        }
        let left = deadline - CACurrentMediaTime()
        guard left > 0, sem.wait(timeout: .now() + left) == .success else { return nil }
        return box.lock.withLock { box.value }
    }

    // MARK: - Splitting into terms

    /// The most common function words, pronouns and UI words (Chinese, English, Japanese): they're everywhere, and putting them into terms only pulls other words toward them
    static let stopWords: Set<String> = Set(("""
        的 了 是 在 我 你 他 她 它 我们 你们 他们 咱们 这 那 这个 那个 这里 那里 这儿 那儿 就 都 也 和 跟 与 及 以及 或 或者 有 没 没有 不 不是
        吗 呢 吧 啊 呀 嘛 哦 嗯 呃 一 一个 一些 一下 一样 么 着 过 会 能 要 想 说 到 把 被 让 给 对 还 很 更 最 太 为 为了 上 下 中 里 后 前 来 去 个
        可以 也可以 可能 应该 需要 什么 怎么 怎样 如果 因为 所以 但是 但 然后 还是 就是 这样 那样 现在 已经 自己 时候 直接 这些 那些 先 再 又 才 而
        从 向 比 等 等等 只 只是 每 各 其 其他 之 之后 之前 以后 以前 时 地 得 着呢 一点 有点 比较 非常 其实 而且 并且 然而 另外 不过 只要 只有 还有
        以 用 让我 给我 我的 你的 他的 它的 能不能 是不是 有没有 会不会 要不要 这么 那么 多少 几 次 种 些 将 并 该 很多 一直 一定 一般
        the a an and or of to in on at for with is are was were be been it this that you your we our i my he she they them as by from not no
        yes do does did can will would should could have has had
        file edit view go window help new search select point click scroll type open close save cancel done copy paste undo redo settings
        preferences share reply send more show hide back next previous home menu today yesterday tomorrow what how why when where here there
        but all any its it's use using used add added remove fix update updated run running test tests read write
        mon tue wed thu fri sat sun jan feb mar apr may jun jul aug sep oct nov dec am pm ok
        です ます した して いる ある から まで など この その あの こと もの ため よう ない なる れる られる
        """).split(whereSeparator: \.isWhitespace).map { $0.lowercased() })

    private static func isHan(_ u: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(u.value) || (0x4E00...0x9FFF).contains(u.value) || (0xF900...0xFAFF).contains(u.value)
    }
    private static func isKana(_ u: Unicode.Scalar) -> Bool { (0x3040...0x30FF).contains(u.value) || (0x31F0...0x31FF).contains(u.value) }
    private static func isHangul(_ u: Unicode.Scalar) -> Bool { (0xAC00...0xD7AF).contains(u.value) || (0x1100...0x11FF).contains(u.value) }
    static func allHan(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy(isHan) }
    /// Scripts not split into words by spaces (Han, kana, Hangul)
    private static func compact(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy { isHan($0) || isKana($0) || isHangul($0) || $0 == "ー" } }

    /// Remove whole chunks like URLs, file paths and emails, and whole runs that look like keys, tokens or passwords (removed as whole runs before tokenizing:
    /// tokenizing splits at / + - _, and the fragments don't look like keys on their own)
    static func scrub(_ line: String) -> String {
        let cleaned = line.replacingOccurrences(of: #"https?://\S+|www\.\S+|\S+@\S+\.\S+|(?:~|/Users|/private|/var|/tmp)/\S+"#, with: " ",
                                                options: .regularExpression)
        guard let re = try? NSRegularExpression(pattern: #"[A-Za-z0-9_+/=.:\-]+"#) else { return cleaned }
        var out = cleaned
        let ns = cleaned as NSString
        for m in re.matches(in: cleaned, range: NSRange(location: 0, length: ns.length)).reversed() {
            let run = ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".:-_"))
            if looksLikeKey(run), let r = Range(m.range, in: out) { out.replaceSubrange(r, with: " ") }
        }
        return out
    }

    /// Whether a whole run (no spaces or Han characters inside) looks like a key, token or password:
    /// - CorrectionRules.looksLikeSecret (the kinds with digits);
    /// - 20+ characters, not all lowercase letters (sk-proj-…, long tokens, hashes); 12+ characters with + / = (base64);
    /// - three or more parts of 4+ letters or digits each, joined by - or _ (recovery codes like abcd-efgh-ijkl);
    /// - 8+ letters with erratic case (kXpQrTzW; camel-case words like GitHub, iPhone, OpenAI don't count)
    static func looksLikeKey(_ run: String) -> Bool {
        guard run.count >= 8 else { return false }
        if CorrectionRules.looksLikeSecret(run) { return true }
        if run.count >= 20, !run.allSatisfy({ $0.isLowercase }) { return true }
        if run.count >= 12, run.contains(where: { "+/=".contains($0) }) { return true }
        if run.range(of: #"^[A-Za-z0-9]{4,}(?:[-_][A-Za-z0-9]{4,}){2,}$"#, options: .regularExpression) != nil { return true }
        let letters = run.filter(\.isLetter)
        guard letters.count >= 8, letters.contains(where: \.isUppercase), letters.contains(where: \.isLowercase) else { return false }
        // Split into humps by case (at lowercase→uppercase, and where an uppercase run turns into "uppercase+lowercase"); two or more humps of at most two letters means erratic case
        var humps: [Int] = [], len = 0
        let chars = Array(letters)
        for (i, c) in chars.enumerated() {
            let prev = i > 0 ? chars[i - 1] : nil, next = i + 1 < chars.count ? chars[i + 1] : nil
            let boundary = i > 0 && c.isUppercase && (prev!.isLowercase || (next?.isLowercase ?? false))
            if boundary { humps.append(len); len = 0 }
            len += 1
        }
        humps.append(len)
        return humps.filter { $0 <= 2 }.count >= 2
    }

    /// Split a line into words: the system tokenizer (NLTokenizer), with the language set from the line's script for Chinese/Japanese
    static func tokens(_ line: String) -> [(word: String, range: Range<String.Index>)] {
        let tok = NLTokenizer(unit: .word)
        tok.string = line
        if line.unicodeScalars.contains(where: isKana) { tok.setLanguage(.japanese) } else if line.unicodeScalars.contains(where: isHan) { tok.setLanguage(.simplifiedChinese) }
        var out: [(String, Range<String.Index>)] = []
        tok.enumerateTokens(in: line.startIndex..<line.endIndex) { r, _ in
            let w = String(line[r])
            if w.contains(where: { $0.isLetter }) { out.append((w, r)) }
            return true
        }
        return out
    }

    /// Whether a word can go into terms: not a function word; not all digits, no run of 4+ digits; not like a key, token or ID; no @; reasonable length
    static func acceptable(_ w: String) -> Bool {
        let w = w.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !w.isEmpty, !stopWords.contains(w.lowercased()), !w.contains("@") else { return false }
        var run = 0, longest = 0
        for c in w { run = c.isASCII && c.isNumber ? run + 1 : 0; longest = max(longest, run) }
        if longest >= 4 || w.allSatisfy({ $0.isNumber || $0.isPunctuation || $0.isWhitespace }) { return false }
        if CorrectionRules.looksLikeSecret(w) { return false }
        if allHan(w) { return (2...6).contains(w.count) }
        if compact(w) { return (2...8).contains(w.count) }
        return w.count >= 2 && w.count <= 30 && w.contains(where: { $0.isLetter })
    }

    /// Screen text → terms: system tokenizer, with two-character words that were split into single characters joined back (本|机, 内|测, 问|一下), unwanted ones removed,
    /// most frequent first (ties by first appearance; nearer, more important pieces come first), identical ones (case-insensitive) kept once, ≤limit
    static func terms(from pieces: [String], limit: Int = maxTerms) -> [String] {
        var count: [String: Int] = [:]
        var first: [String: Int] = [:]
        var spelled: [String: String] = [:]
        func add(_ raw: String) {
            let w = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard acceptable(w) else { return }
            let key = w.lowercased()
            count[key, default: 0] += 1
            if first[key] == nil { first[key] = first.count; spelled[key] = w }
        }
        for piece in pieces {
            for line in piece.split(whereSeparator: \.isNewline) { words(String(line)).forEach(add) }
        }
        let keys = count.keys.sorted { (count[$0]!, -first[$0]!) > (count[$1]!, -first[$1]!) }
        var out: [String] = [], chars = 0
        for k in keys.prefix(limit) {
            let w = spelled[k]!
            chars += w.count
            if chars > 2_000 { break }
            out.append(w)
        }
        return out
    }

    /// Screen words for the pinyin backstop: 2–4 Han characters (system tokenizer, split single characters joined back), traditional spellings folded to simplified (simplified ones as is, see PinyinBackstop.spelling); lines with kana (Japanese) are dropped;
    /// common words and words with polyphonic characters are dropped (see PinyinBackstop). At most 300
    static func backstopWords(from pieces: [String]) -> [String] {
        var out: [String] = [], seen = Set<String>()
        for piece in pieces {
            for line in piece.split(whereSeparator: \.isNewline) where !line.unicodeScalars.contains(where: isKana) {
                for w in words(String(line)) where allHan(w) && (2...4).contains(w.count) {
                    let f = PinyinBackstop.fold(w), spelled = PinyinBackstop.spelling(w)
                    guard !seen.contains(f), PinyinBackstop.eligible(spelled) else { continue }
                    seen.insert(f)
                    out.append(spelled)
                    if out.count >= 300 { return out }
                }
            }
        }
        return out
    }

    /// Function characters: when joining two single characters, don't join if either is one of these (when the system tokenizer splits a whole sentence into single characters, cross-word pairs like "里的", "个字", "这句" are everywhere)
    static let functionChars = Set("的了是一不有在和也就都还这那个我你他她它们吗呢吧啊呀把被给让要会能可以后前上下里中多少来去到说好很么着过得地再又才对与及或而")

    /// Words in a line (unfiltered): system tokenizer; it often splits two-character words into single characters (本|机, 密|钥, 问|一下), so a single character is joined with the next one (≤2 characters) or a preceding single character.
    /// A leading single function character isn't joined (了|是否, 在|临时); two single characters aren't joined if either is a function character. URLs, paths and emails are removed
    static func words(_ line: String) -> [String] {
        let segs = tokens(scrub(line)).map(\.word)
        var out: [String] = []
        for (i, w) in segs.enumerated() {
            guard allHan(w) else { out.append(w); continue }
            if w.count >= 2 { out.append(w); continue }
            if i + 1 < segs.count, allHan(segs[i + 1]), segs[i + 1].count <= 2,
               !functionChars.contains(w.first!), segs[i + 1].count == 2 || !functionChars.contains(segs[i + 1].first!) {
                out.append(w + segs[i + 1])
            }
            if i > 0, allHan(segs[i - 1]), segs[i - 1].count == 1, !(functionChars.contains(w.first!) || functionChars.contains(segs[i - 1].first!)) {
                out.append(segs[i - 1] + w)
            }
        }
        return out
    }

    /// The most characters the terms may total: Soniox's context limit is 8,000 tokens (~10,000 characters), and going over errors the whole session. The vocabulary is still sent in full; screen terms are cut at this limit
    static let maxContextChars = 6_000

    /// The user's vocabulary first (as before), screen terms after it (deduplicated case-insensitively; no more screen terms once the total reaches the limit)
    static func merged(vocabulary: [String], screen: [String]) -> [String] {
        var seen = Set(vocabulary.map { $0.lowercased() })
        var out = vocabulary
        var chars = vocabulary.reduce(0) { $0 + $1.count + 3 }
        for w in screen where !seen.contains(w.lowercased()) {
            chars += w.count + 3
            if chars > maxContextChars { break }
            seen.insert(w.lowercased())
            out.append(w)
        }
        return out
    }
}

/// One recording's screen read: starts in the background when the shortcut is pressed; the stream config waits for it up to ScreenContext.configDeadline, and the pinyin backstop fetches it again after stop
final class ScreenContextRead: @unchecked Sendable {
    let keyDown: CFTimeInterval
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var value: ScreenContext.Read?

    /// At the moment the shortcut is pressed (main thread): read the frontmost app in the background
    static func start(front: NSRunningApplication?) -> ScreenContextRead {
        let t0 = CACurrentMediaTime()
        return ScreenContextRead(keyDown: t0) { ScreenContext.read(front: front, started: t0) }
    }

    /// Already has a result (command-line --screen-text, self-check)
    init(ready: ScreenContext.Read, keyDown: CFTimeInterval = CACurrentMediaTime()) {
        self.keyDown = keyDown
        value = ready
    }

    /// work runs on a background thread (the self-check uses it to simulate slow reads)
    init(keyDown: CFTimeInterval, work: @escaping () -> ScreenContext.Read) {
        self.keyDown = keyDown
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let r = work()
            lock.withLock { value = r }
            group.leave()
        }
    }

    /// Wait for the result, up to deadline (a CACurrentMediaTime moment); returns nil if it isn't done by then (don't call on the main thread)
    func wait(until deadline: CFTimeInterval) -> ScreenContext.Read? {
        if let v = lock.withLock({ value }) { return v }
        let left = deadline - CACurrentMediaTime()
        guard left > 0, group.wait(timeout: .now() + left) == .success else { return lock.withLock { value } }
        return lock.withLock { value }
    }

    var result: ScreenContext.Read? { lock.withLock { value } }

    /// Same, but waits asynchronously (without tying up a Swift concurrency thread)
    func value(until deadline: CFTimeInterval) async -> ScreenContext.Read? {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: self.wait(until: deadline)) }
        }
    }
}
