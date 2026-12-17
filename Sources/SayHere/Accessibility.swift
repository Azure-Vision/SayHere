import AppKit
import ApplicationServices

/// Reads UI information through the system Accessibility API: the selected source text and the names of UI elements under the pointer.
/// The user has to allow Say Here in System Settings → Privacy & Security →
/// Accessibility; without that every method returns nil and callers fall back to OCR.
/// These are synchronous cross-process calls: run them on a background queue.
enum AX {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system's permission prompt (not when already trusted)
    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private static let systemWide: AXUIElement = {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, 0.3)   // so one hung app doesn't hold us up
        return el
    }()

    /// The two switches that turn on a web accessibility tree.
    /// AXManualAccessibility is Electron's switch for assistive tools: it builds only
    /// the web accessibility tree and changes nothing else. The normal choice.
    /// AXEnhancedUserInterface is for screen readers (VoiceOver) and Chromium honors it too,
    /// but it affects the app more (AppKit changes how windows animate and resize),
    /// so it's used only when an Electron / Chromium-based app ignores the first one and its web content can't be read at all.
    /// Tested with the new ChatGPT (com.openai.codex, Electron, framework renamed to Codex
    /// Framework): setting AXManualAccessibility returns -25205 (unsupported)
    /// and no tree gets built; setting AXEnhancedUserInterface returns -25208 but actually works:
    /// the input box shows up 2~3 s later, and disappears again when set back to false
    // These "private / obscure" AX attribute names are how we read the UI and would help anyone
    // reverse-engineering the app: obfuscated (see Obf.swift), plain text only in comments.
    static let manualAccessibility = Obf.s("Gv5ckAS0XuYY1Gu4BT/7RSLaaJUD")  // AXManualAccessibility
    static let enhancedUserInterface = Obf.s("Gv5UnwKgUek8012uEz7bST/Tc4cbsko=")  // AXEnhancedUserInterface
    static let editableAncestorAttribute = Obf.s("Gv5UlQO1Xug10kmzFSnhUyTE")  // AXEditableAncestor
    static let domClassListAttribute = Obf.s("Gv5VvieCU+sqxES0BTg=")  // AXDOMClassList
    static let selectedTextMarkerRange = Obf.s("Gv5ClAakXP4801y4DjjfRjndZJMosEH9LA==")  // AXSelectedTextMarkerRange
    static let stringForTextMarkerRange = Obf.s("Gv5ChRioUe0f2HqJEzTmairEaoQIg070LsI=")  // AXStringForTextMarkerRange

    /// The app's accessibility object; each request waits at most `timeout` seconds
    /// (otherwise several seconds: one hung app would hold up the whole queue)
    static func appElement(_ pid: pid_t, timeout: Float = 0.3) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        return app
    }

    /// Electron / Chromium don't expose the web content's accessibility tree by default; it has to
    /// be turned on explicitly. Synchronous cross-process call: not on the main thread
    /// - Parameter allowEUI: if AXManualAccessibility isn't supported, AXEnhancedUserInterface may be
    ///   used instead. Only for the paste target (the frontmost app when recording starts and ends,
    ///   the frontmost app at the after-recording check): for other apps on screen (CEF /
    ///   Chromium-based ones like Spotify, QQ) it breaks window animations and costs CPU (see WebAXSession)
    /// - Returns: the switch we turned on (it was off); nil = nothing turned on (already on, not this kind of app, or it failed).
    ///   Later `restoreWebAccessibility` turns the same switch back off
    @discardableResult
    static func enableWebAccessibility(pid: pid_t, allowEUI: Bool = false) -> String? {
        let app = appElement(pid)
        if (attribute(app, manualAccessibility) as? Bool) == true { return nil }
        let r = AXUIElementSetAttributeValue(app, manualAccessibility as CFString, kCFBooleanTrue)
        if r == .success { return manualAccessibility }
        // AXManualAccessibility not supported (native apps return this error too): only Electron / Chromium-based apps fall back to AXEnhancedUserInterface.
        // Other errors such as a timeout (-25204, the app is hung) aren't retried: setting the other switch would hang the same way
        guard allowEUI, r == .attributeUnsupported, isChromiumApp(pid: pid) else { return nil }
        // Already on (VoiceOver or another tool turned it on; tested: Chrome normally has it on): not ours to turn off
        if (attribute(app, enhancedUserInterface) as? Bool) == true { return nil }
        // Web content is already readable (tested: 飞书 (Lark) ignores AXManualAccessibility but builds the tree on its own): no need to turn it on
        if exposesWebArea(app) { return nil }
        // Don't trust the return value: tested, the new ChatGPT returns -25208 yet it is on. We read above that it was off, so it counts as turned on by us
        AXUIElementSetAttributeValue(app, enhancedUserInterface as CFString, kCFBooleanTrue)
        return enhancedUserInterface
    }

    /// Turns the web accessibility tree we turned on for recording back off, so these apps
    /// don't keep using extra CPU / memory. attribute: the switch that was turned on
    static func restoreWebAccessibility(pid: pid_t, attribute name: String = manualAccessibility) {
        AXUIElementSetAttributeValue(appElement(pid), name as CFString, kCFBooleanFalse)
    }

    /// Electron / Chromium-based apps (Electron, Chrome-family browsers, CEF): Contents/Frameworks has a framework with a Chromium resource pack
    /// (chrome_100_percent.pak). The framework may be renamed (new ChatGPT: Codex Framework, 飞书: Lark Framework, QQ: QQNT),
    /// the resource pack's name stays the same; or Contents/Resources has Electron's app.asar
    static func isChromiumApp(pid: pid_t) -> Bool {
        isChromiumApp(bundleURL: NSRunningApplication(processIdentifier: pid)?.bundleURL)
    }

    static func isChromiumApp(bundleURL: URL?) -> Bool {
        guard let bundle = bundleURL else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: bundle.appendingPathComponent("Contents/Resources/app.asar").path) { return true }
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        return ((try? fm.contentsOfDirectory(atPath: frameworks.path)) ?? []).contains {
            $0.hasSuffix(".framework")
                && fm.fileExists(atPath: frameworks.appendingPathComponent($0).appendingPathComponent("Resources/chrome_100_percent.pak").path)
        }
    }

    /// The window already has a web area (AXWebArea): web content is readable. Looks at the
    /// first 300 elements only (tested: 飞书, Slack, Notion, Chrome find it within 60;
    /// the new ChatGPT has only a dozen or so elements in its whole window while it's off) and 0.3 s (a
    /// very slow app doesn't hold up the queue that turns trees on and off; unfinished = not found)
    private static func exposesWebArea(_ app: AXUIElement) -> Bool {
        let deadline = Date().addingTimeInterval(0.3)
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var seen = 0
        while !queue.isEmpty, seen < 300, Date() < deadline {
            let e = queue.removeFirst()
            seen += 1
            if string(e, kAXRoleAttribute) == "AXWebArea" { return true }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return false
    }

    // MARK: - Input focus

    /// The result of one read of the input focus (the three states: see InputFocusState / InputFocus.classify)
    struct FocusProbe {
        var state: InputFocusState
        /// Why: from InputFocus.classify, or no_focus (no focused element) / timeout (the read timed out) / own (focus is in our own window) / untrusted
        var reason: String
        var role: String? = nil
        /// The app the focused element belongs to (usually the frontmost one; a panel that doesn't activate its
        /// app, such as Spotlight or Alfred, is a different one); nil when the focus can't be read
        var pid: pid_t? = nil
    }

    /// Whether the current input focus is a place to type (for callers that only need yes / no, such as TypingNudge;
    /// the after-recording paste decision uses InputFocus.decide, which handles "can't tell" separately)
    static func focusedTextInput() -> Bool {
        guard isTrusted,
              let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return false }
        let p = focusProbe(frontPID: front.processIdentifier, bundleID: front.bundleIdentifier)
        guard p.state == .input else { return false }
        let app = p.pid.flatMap { NSRunningApplication(processIdentifier: $0) } ?? front
        // System UI (admin password box, login window…) never gets the after-recording paste (see InputFocus.decide), so it doesn't count here either
        if BlindPaste.isSystem(bundleID: app.bundleIdentifier) { return false }
        // Recognized through the "replace text" interface: apps where pasting is denied (Excel, Keynote…)
        // don't get the after-recording paste (see InputFocus.decide), so they don't count here either
        guard p.reason == "replace_text" else { return true }
        return BlindPaste.denial(bundleID: app.bundleIdentifier, category: AppTraits(app).categoryType) == nil
    }

    /// Reads the current input focus and decides whether it's in a text box: yes / definitely not / can't tell.
    /// Synchronous cross-process call (each waits at most 0.3 s), made in the background for the after-recording check.
    /// The caller passes the frontmost app (NSWorkspace.frontmostApplication isn't documented as readable off the
    /// main thread; when deciding in the background, read it on the main thread first and pass it in)
    static func focusProbe(frontPID: pid_t, bundleID: String?) -> FocusProbe {
        guard isTrusted else { return FocusProbe(state: .unknown, reason: "untrusted") }
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &v)
        guard err == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            // A timeout (the app is busy, -25204) is recorded separately: reading again a bit later may work.
            // No focused element (-25212): in an app whose UI is readable, no control is focused; only apps
            // that expose nothing, like 微信 (WeChat) 4.x, are "can't tell" (see InputFocus.refine)
            if err == .cannotComplete { return FocusProbe(state: .unknown, reason: "timeout") }
            let r = InputFocus.refine((.unknown, "no_focus"), role: nil) { exposesContent(pid: frontPID) }
            return FocusProbe(state: r.state, reason: r.reason)
        }
        let el = v as! AXUIElement
        let pid = pid(of: el)
        // Our own window (editing text in the result card): not a place to paste into
        if pid == ProcessInfo.processInfo.processIdentifier { return FocusProbe(state: .notInput, reason: "own", pid: pid) }
        // Focus is in another app's panel (a search field that doesn't activate its app): ⌘V goes to that app, so judge by it
        let bundle = pid == frontPID ? bundleID : NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        return classifyFocus(el, pid: pid, bundleID: bundle)
    }

    /// Debugging (--input-survey): an app's own input focus (it needn't be frontmost; Chromium apps often don't report focus while in the background)
    static func appFocusProbe(pid: pid_t, bundleID: String?) -> FocusProbe {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &v)
        guard err == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            if err == .cannotComplete { return FocusProbe(state: .unknown, reason: "timeout") }
            let r = InputFocus.refine((.unknown, "no_focus"), role: nil) { exposesContent(pid: pid) }
            return FocusProbe(state: r.state, reason: r.reason)
        }
        return classifyFocus(v as! AXUIElement, pid: pid, bundleID: bundleID)
    }

    private static func classifyFocus(_ el: AXUIElement, pid: pid_t, bundleID: String?) -> FocusProbe {
        let facts = FocusElement(el)
        let r = InputFocus.refine(InputFocus.classify(facts, terminal: Clipboard.terminalApps.contains(bundleID ?? "")), role: facts.role) {
            exposesContent(pid: pid)
        }
        return FocusProbe(state: r.state, reason: r.reason, role: facts.role, pid: pid)
    }

    /// The window's traffic-light buttons: every app has them, so they don't count as readable content
    private static let windowButtons: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

    /// Whether this app's UI is readable (used by InputFocus.refine): the window has
    /// controls, text, text boxes, a canvas or a web area (traffic lights don't count).
    /// For Electron / Chromium-based apps only a web area counts: before the web tree is built, the few empty group layers
    /// in the window still report "value settable, has a selection" and don't count (tested: new ChatGPT, QQ).
    /// Looks at 300 elements at most (readable apps usually have one within the first few dozen; 微信's whole window has only twenty-odd) and 0.4 s;
    /// if time runs out first (the app is slow or hung), it counts as readable: judged
    /// "definitely not", so the result card shows instead of a blind paste into a hung app
    static func exposesContent(pid: pid_t) -> Bool {
        let app = appElement(pid)
        let chromium = isChromiumApp(pid: pid)
        let deadline = Date().addingTimeInterval(0.4)
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var seen = 0
        while !queue.isEmpty, seen < 300 {
            if Date() > deadline { return true }
            let e = queue.removeFirst()
            seen += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { return true }
            if !chromium {
                if InputFocus.textRoles.contains(role) || InputFocus.canvasRoles.contains(role) { return true }
                if InputFocus.controlRoles.contains(role), !windowButtons.contains(string(e, kAXSubroleAttribute) ?? "") { return true }
            }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return false
    }

    /// Whether this UI element is a place to type (for debugging, on elements in a window or the focused
    /// element of an app that isn't frontmost; the same rules as the after-recording check)
    static func isTextInput(_ el: AXUIElement, bundleID: String?) -> Bool {
        InputFocus.classify(FocusElement(el), terminal: Clipboard.terminalApps.contains(bundleID ?? "")).state == .input
    }

    /// The focused element: the facts InputFocus.classify needs, each read only when used (each one is a cross-process call) and then remembered
    final class FocusElement: FocusFacts {
        private let el: AXUIElement
        init(_ el: AXUIElement) { self.el = el }

        /// Role, subrole and the "protected content" flag in one request (one round trip, as much as reading just the role used to cost).
        /// If that fails, ask one by one; on a timeout (the app is busy) stop asking: each
        /// item would wait another 0.3 s, and without a role it's "can't tell" anyway
        private lazy var basics: (role: String?, subrole: String?, protected: Bool) = {
            let names = [kAXRoleAttribute, kAXSubroleAttribute, AX.protectedContentAttribute]
            var raw: CFArray?
            let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            if err == .success, let list = raw as? [Any], list.count == names.count {
                return (list[0] as? String, list[1] as? String, (list[2] as? Bool) == true)   // an unsupported item comes back as an AXValue of type AXError, so as? fails
            }
            if err == .cannotComplete { return (nil, nil, false) }
            return (AX.string(el, kAXRoleAttribute), AX.string(el, kAXSubroleAttribute),
                    (AX.attribute(el, AX.protectedContentAttribute) as? Bool) == true)
        }()
        var role: String? { basics.role }
        var subrole: String? { basics.subrole }
        var protected: Bool { basics.protected }
        lazy var valueSettable: Bool = {
            var settable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
        }()
        lazy var editableAncestor: Bool = AX.attribute(el, AX.editableAncestorAttribute) != nil
        lazy var selectedRange: Bool = AX.attribute(el, kAXSelectedTextRangeAttribute) != nil
        lazy var replacesText: Bool = {
            var names: CFArray?
            guard AXUIElementCopyParameterizedAttributeNames(el, &names) == .success, let list = names as? [String] else { return false }
            return InputFocus.writableText(parameterized: list, selectedRange: selectedRange)   // reporting only "replace a range of text" doesn't count (macOS 26 reports it for every element)
        }()
        /// The app is Chromium / Electron-based (checks the files in the app bundle, doesn't touch the process)
        lazy var chromium: Bool = AX.isChromiumApp(pid: AX.pid(of: el))
        lazy var childCount: Int = {
            var n: CFIndex = 0
            return AXUIElementGetAttributeValueCount(el, kAXChildrenAttribute as CFString, &n) == .success ? n : 0
        }()
        /// Looks at most 40 levels up
        lazy var inWebArea: Bool = {
            var p: AXUIElement = el
            for _ in 0..<40 {
                guard let parent = AX.attribute(p, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
                p = parent as! AXUIElement
                if AX.string(p, kAXRoleAttribute) == "AXWebArea" { return true }
            }
            return false
        }()
    }

    /// Debugging (--focus-check): what the input focus is right now and whether its value is settable
    static func focusReport() -> [String] {
        var lines = ["front: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-")"]
        guard let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return lines + ["no focused element"]
        }
        let el = v as! AXUIElement
        var settable: DarwinBoolean = false
        _ = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        lines.append("role: \(string(el, kAXRoleAttribute) ?? "-")  subrole: \(string(el, kAXSubroleAttribute) ?? "-")")
        lines.append("value settable: \(settable.boolValue)  editableAncestor: \(attribute(el, AX.editableAncestorAttribute) != nil)")
        return lines
    }

    /// Debugging (--input-survey): the current values of the two web switches (nil: the app doesn't support that switch)
    static func webSwitches(pid: pid_t) -> (manual: Bool?, eui: Bool?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        return (attribute(app, manualAccessibility) as? Bool, attribute(app, enhancedUserInterface) as? Bool)
    }

    /// Debugging (--input-survey): finds elements in the app's windows that count as
    /// text boxes (isTextInput, the same rules as the after-recording check).
    /// Looks at `limit` elements and `seconds` seconds at most. Returns how many elements it saw, how many were
    /// text elements, how many of those count as text boxes, and what the first one that counts looks like
    static func inputScan(pid: pid_t, bundleID: String?, limit: Int = 5000, seconds: Double = 3) -> (elements: Int, textBoxes: Int, inputs: Int, sample: String?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let deadline = Date().addingTimeInterval(seconds)
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var seen = 0, boxes = 0, inputs = 0
        var sample: String?
        while !queue.isEmpty, seen < limit, Date() < deadline {
            let e = queue.removeFirst()
            seen += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            if InputFocus.textRoles.contains(role) {
                boxes += 1
                if isTextInput(e, bundleID: bundleID) {
                    inputs += 1
                    if sample == nil {
                        let label = [kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXTitleAttribute].compactMap { string(e, $0) }
                            .first { !$0.isEmpty } ?? ""
                        sample = "\(role)\(label.isEmpty ? "" : " \"\(label.prefix(30))\"")"
                    }
                }
            }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return (seen, boxes, inputs, sample)
    }

    /// Debugging (--webax-check): the current values of the two web switches; how many text areas the window has
    /// and how many count as text boxes (isTextInput, the same rules as the after-recording focus check);
    /// the app's own input focus (it needn't be frontmost; Chromium apps often don't report
    /// focus in the background). input: the focus or some text area counts as a text box
    static func webAXReport(pid: pid_t, bundleID: String?) -> (line: String, input: Bool) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        func flag(_ name: String) -> String { attribute(app, name).map { "\($0)" } ?? "nil" }
        func describe(_ el: AXUIElement) -> String {
            var settable: DarwinBoolean = false
            _ = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
            let label = [kAXDescriptionAttribute, kAXPlaceholderValueAttribute].compactMap { string(el, $0) }.filter { !$0.isEmpty }.first ?? ""
            return "\(string(el, kAXRoleAttribute) ?? "-")(settable=\(settable.boolValue) editableAncestor=\(attribute(el, AX.editableAncestorAttribute) != nil) \"\(label.prefix(40))\")"
        }
        var textAreas = 0, seen = 0
        var editable: [AXUIElement] = []
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        while !queue.isEmpty, seen < 5000 {
            let e = queue.removeFirst()
            seen += 1
            if ["AXTextArea", "AXTextField"].contains(string(e, kAXRoleAttribute) ?? "") {
                textAreas += 1
                if isTextInput(e, bundleID: bundleID) { editable.append(e) }
            }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        var line = "manual=\(flag(manualAccessibility)) EUI=\(flag(enhancedUserInterface)) elements=\(seen) textInputs=\(textAreas)"
        line += " isTextInput=\(editable.count)" + editable.prefix(3).map { " " + describe($0) }.joined()
        guard let v = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return (line + " focus=none", !editable.isEmpty)
        }
        let el = v as! AXUIElement
        let input = isTextInput(el, bundleID: bundleID)
        return (line + " focus=\(describe(el)) focusIsInput=\(input)", input || !editable.isEmpty)
    }

    /// The URL of the web page the input focus is in (walks up from the focus to the
    /// outermost AXWebArea and reads its AXURL; embedded iframes don't count).
    /// The browser's web accessibility tree has to be on first (WebAXSession). Synchronous cross-process
    /// call: never from the callback that provides clipboard content, the other app is waiting on us
    static func focusedWebURL() -> URL? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        var el = v as! AXUIElement
        var url: URL?
        for _ in 0..<80 {
            if string(el, kAXRoleAttribute) == "AXWebArea", let u = attribute(el, kAXURLAttribute) {
                url = (u as? URL) ?? url
            }
            guard let p = attribute(el, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            el = p as! AXUIElement
        }
        return url
    }

    enum IDEFocus { case chat, terminal, other }

    /// Where the input focus is in a VS Code-family editor (Cursor, VS Code, Windsurf…): the AI chat box, the terminal, or elsewhere (code editor etc.).
    /// Recognized by the web page's class (Electron needs its accessibility tree turned on first):
    /// the terminal is xterm; the chat box is VS Code's interactive-input / chat-input,
    /// Cursor's aislash-editor / composer, Windsurf's cascade. nil if unreadable
    static func ideFocus() -> IDEFocus? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        var el = v as! AXUIElement
        // Walk outward from the focus; the first marker found wins: stop at a code editor area (editor-group / editor-instance),
        // so an outer layout container whose class happens to contain a word like composer doesn't turn the code editor into a chat box
        let chatMarks = ["interactive-input", "chat-input", "chat-editor", "aislash", "composer", "cascade"]
        var sawClass = false
        for _ in 0..<25 {
            let classes = ((attribute(el, AX.domClassListAttribute) as? [String]) ?? []).map { $0.lowercased() }
            sawClass = sawClass || !classes.isEmpty
            if classes.contains(where: { $0.hasPrefix("xterm") }) { return .terminal }
            if classes.contains(where: { c in chatMarks.contains { c.contains($0) } }) { return .chat }
            if classes.contains(where: { $0.hasPrefix("editor-group") || $0 == "editor-instance" }) { return .other }
            guard let p = attribute(el, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            el = p as! AXUIElement
        }
        return sawClass ? .other : nil
    }

    /// The input focus is a single-line field (a web <input>, a search field, a combo
    /// box): pasted line breaks get swallowed (English sentences run together).
    /// Only call before pressing ⌘V (same as insertionContext)
    static func focusedSingleLine() -> Bool {
        guard isTrusted, let front = NSWorkspace.shared.frontmostApplication,
              let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return false }
        let el = v as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return pid == front.processIdentifier && ["AXTextField", "AXSearchField", "AXComboBox"].contains(string(el, kAXRoleAttribute) ?? "")
    }

    /// Read once before and once after pasting screenshots into a web text box (read-only, bounded; see
    /// PasteController.verifyWebImages): the focused element, whether it's a single-line field,
    /// how many images are near the focus (up to 6 levels up, stopping at the web area), how much text the focus holds, and
    /// how tall the focus and that surrounding area are. nil for what can't be read (timeout, too many elements).
    /// Height: images Chrome itself inserts into a contenteditable have alt="", are invisible in the accessibility
    /// tree and don't count as text; only the text box growing taller shows them (tested 2026-11-29);
    /// when a chat page shows an attachment preview, the surrounding area grows too
    struct WebImageProbe {
        var focus: AXUIElement
        var singleLine: Bool
        var secure = false
        var images: Int?
        var length: Int?
        var height: Double? = nil
        var areaHeight: Double? = nil
        /// The focus's child count and the text marker at the caret (AXSelectedTextMarkerRange): images
        /// Chrome inserts into a contenteditable (alt="") are invisible in the accessibility tree,
        /// and once the text box reaches its maximum height it stops growing, but the caret moves past the image
        /// (tested: two reads give equal markers when nothing was inserted, different ones after an image)
        var children: Int? = nil
        var caret: CFTypeRef? = nil
    }

    /// Unrecognized web pages: whether this screenshot can be pasted (before the first one, before and now come from the same read)
    enum WebStepVerdict: Equatable { case paste, unreadable, focusMoved, singleLine, secure }
    static func webStepVerdict(before: WebImageProbe?, now: WebImageProbe?) -> WebStepVerdict {
        guard let before, let now else { return .unreadable }
        guard CFEqual(before.focus, now.focus) else { return .focusMoved }
        if now.secure { return .secure }
        if now.singleLine { return .singleLine }
        return .paste
    }

    /// full false: only read the focus, its role and whether it's a password field (checked before each screenshot is pasted; no image count, no height)
    static func webImageProbe(full: Bool = true) -> WebImageProbe? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.15)
        let got = values(el, [kAXRoleAttribute, kAXNumberOfCharactersAttribute, kAXSizeAttribute, kAXSubroleAttribute, protectedContentAttribute,
                              kAXChildrenAttribute, selectedTextMarkerRange])
        guard let role = got[0] as? String else { return nil }
        let single = ["AXTextField", "AXSearchField", "AXComboBox"].contains(role)
        let secure = isSecure(role: role, subrole: got[3] as? String) || (got[4] as? Bool) == true
        guard full else { return WebImageProbe(focus: el, singleLine: single, secure: secure, images: nil, length: nil) }
        // Nearby: go up a few levels (attachment previews are often outside the text box, in the same form), stopping at the web area
        var container = el
        for _ in 0..<6 {
            guard let p = attribute(container, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            let parent = p as! AXUIElement
            AXUIElementSetMessagingTimeout(parent, 0.15)
            if string(parent, kAXRoleAttribute) == "AXWebArea" { break }
            container = parent
        }
        func height(_ v: Any?) -> Double? {
            guard let v, CFGetTypeID(v as CFTypeRef) == AXValueGetTypeID() else { return nil }
            var s = CGSize.zero
            return AXValueGetValue(v as! AXValue, .cgSize, &s) ? Double(s.height) : nil
        }
        let caret: CFTypeRef? = got[6].flatMap { v in CFGetTypeID(v as CFTypeRef) == AXValueGetTypeID() ? nil : v as CFTypeRef }
        return WebImageProbe(focus: el, singleLine: single, secure: secure, images: countImages(in: container, limit: 800, seconds: 0.25),
                             length: got[1] as? Int, height: height(got[2]),
                             areaHeight: container == el ? nil : height(attribute(container, kAXSizeAttribute)),
                             children: (got[5] as? [AXUIElement])?.count, caret: caret)
    }

    /// How many images (AXImage) an element contains. Looks at `limit` elements and `seconds`
    /// seconds at most; nil when exceeded (an incomplete count isn't used to conclude anything)
    private static func countImages(in root: AXUIElement, limit: Int, seconds: Double) -> Int? {
        let deadline = CACurrentMediaTime() + seconds
        let names = [kAXRoleAttribute, kAXChildrenAttribute] as CFArray
        var queue = [root], seen = 0, images = 0
        while !queue.isEmpty {
            guard seen < limit, CACurrentMediaTime() < deadline else { return nil }
            let e = queue.removeFirst()
            seen += 1
            AXUIElementSetMessagingTimeout(e, 0.1)
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
                  let list = raw as? [Any], list.count == 2 else { return nil }
            if (list[0] as? String) == kAXImageRole as String { images += 1 }
            if let kids = list[1] as? [AXUIElement] { queue += kids }
        }
        return images
    }

    /// Did the screenshots land: true = yes (more images nearby; the focus's text changed — pages like GitHub insert an upload marker into the textarea;
    /// the text box or the area around it grew by more than 8pt — an image inserted into a
    /// contenteditable, an attachment preview); false = no (everything readable, nothing changed);
    /// nil = can't tell (the focus changed, or a read failed)
    static func webImagesLanded(before: WebImageProbe, after: WebImageProbe?) -> Bool? {
        guard let after, CFEqual(before.focus, after.focus) else { return nil }
        if let b = before.images, let a = after.images, a > b { return true }
        if let b = before.length, let a = after.length, a != b { return true }
        if let b = before.height, let a = after.height, a - b >= 8 { return true }
        if let b = before.areaHeight, let a = after.areaHeight, a - b >= 8 { return true }
        if let b = before.children, let a = after.children, a > b { return true }
        if let b = before.caret, let a = after.caret, !CFEqual(b, a) { return true }
        guard before.images != nil, after.images != nil, before.length != nil, after.length != nil else { return nil }
        return false
    }

    /// Zero-width characters don't count as text (ignored when checking for text around the
    /// caret and whether to add a blank line): zero-width space, BOM, word joiner.
    /// In 飞书 / Lark's empty input box every line is a single U+200B
    static let zeroWidth = CharacterSet(charactersIn: "\u{200B}\u{FEFF}\u{2060}")

    static func withoutZeroWidth(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { !zeroWidth.contains($0) }))
    }

    /// What's around the caret, read before pasting: before / after are the characters before and after the caret (or
    /// selection) with zero-width characters removed; both are empty when the box only shows placeholder text
    /// (used to decide whether to add a blank line or a space first); rawBefore is the text before the caret as-is
    /// (backspaces are counted from it when deleting the previous paste's how-to-read note, see PasteController)
    struct InsertionContext {
        var before: String
        var after: String
        var rawBefore: String
        /// The text box's full text (as-is) before ⌘V, and which element it is: after
        /// pasting, compare with this; if it changed, the paste landed (see PasteCheck)
        var value: String = ""
        var element: AXUIElement?
    }

    /// Up to beforeLimit characters before the caret and afterLimit after it in the focused text box
    /// (counted in UTF-16). nil if unreadable, a password field, or marked not to be read.
    /// placeholder: whether to check if the box shows only placeholder text (showsOnlyPlaceholder; reads a
    /// few levels down, so only once before pasting, not while waiting for the text to settle).
    /// Only call before pressing ⌘V: while pasting, the other app may be waiting to read the clipboard, and asking it then would hang
    /// diag: this recording's diagnostics (passed by the caller for the auto-paste after recording): the results of
    /// reading the text parts are noted on it; the "Paste Last Result" shortcut passes none, nothing is noted
    static func insertionContext(beforeLimit: Int = 2, afterLimit: Int = 1, placeholder: Bool = true, diag: RecordingDiag? = nil) -> InsertionContext? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        // Password fields and content marked not to be read (AXProtectedContent): don't read the content (same as
        // text(of:); the "Paste Last Result" shortcut skips the after-recording check, so it gets here too).
        // Ask for role, subrole and flag in one go; then full text, caret and placeholder in another (while waiting
        // for the text to settle this runs every 50 ms, so the fewer cross-process round trips the better).
        // values: if the app can't answer several items at once, fall back to one by one; items whose read timed out are nil.
        // Not even the role came back (timeout): can't tell whether it's a password field, so don't read the content
        let kind = values(el, [kAXRoleAttribute, kAXSubroleAttribute, protectedContentAttribute])
        guard let role = kind[0] as? String else { return nil }
        if isSecure(role: role, subrole: kind[1] as? String) || (kind[2] as? Bool) == true { return nil }
        // DOM class and description are asked in this same request (飞书, ProseMirror editors, see showsOnlyPlaceholder): asking
        // separately when checking for emptiness would cost another cross-process call, outside textParts' 0.12 s
        let got = values(el, [kAXValueAttribute, kAXSelectedTextRangeAttribute, kAXPlaceholderValueAttribute, domClassListAttribute,
                              kAXDescriptionAttribute])
        guard let text = got[0] as? String, let r = got[1].map({ $0 as CFTypeRef }) else { return nil }
        var range = CFRange()
        guard CFGetTypeID(r) == AXValueGetTypeID(), AXValueGetValue(r as! AXValue, .cfRange, &range) else { return nil }
        guard placeholder else {
            var ctx = context(text: text, range: range, beforeLimit: beforeLimit, afterLimit: afterLimit, placeholderOnly: false)
            ctx.element = el
            return ctx
        }
        // Whether the text parts were read, whether that finished and how long it took go into this recording's diagnostics
        // (.diag.json): when 飞书 doesn't answer in time, this step counts as having text (an extra blank line);
        // these fields are how real-device testing spotted that
        var walk = "skipped", walkMs = 0
        let placeholderOnly = showsOnlyPlaceholder(value: text, caret: range.location, placeholder: got[2] as? String, parts: {
            let t0 = CACurrentMediaTime()
            let r = textParts(of: el)
            walk = r.outcome; walkMs = Int(((CACurrentMediaTime() - t0) * 1000).rounded())
            return r.parts
        }, classes: { (got[3] as? [String]) ?? [] }, label: { got[4] as? String })
        if let diag {
            diag.set("paste_placeholder_walk", walk)
            diag.set("paste_placeholder_walk_ms", walk == "skipped" ? 0 : walkMs)
            diag.set("paste_placeholder_only", placeholderOnly)
        }
        var ctx = context(text: text, range: range, beforeLimit: beforeLimit, afterLimit: afterLimit, placeholderOnly: placeholderOnly)
        ctx.element = el
        return ctx
    }

    /// The text before and after the caret (taken in UTF-16; before / after then have zero-width
    /// characters removed). When the box shows only placeholder text, before / after count as empty
    static func context(text: String, range: CFRange, beforeLimit: Int, afterLimit: Int, placeholderOnly: Bool) -> InsertionContext {
        let u = Array(text.utf16)
        let start = max(0, min(range.location, u.count)), end = max(start, min(range.location + range.length, u.count))
        let b0 = max(0, start - beforeLimit), a1 = min(u.count, end + afterLimit)
        let before = String(utf16CodeUnits: Array(u[b0..<start]), count: start - b0)
        let after = String(utf16CodeUnits: Array(u[end..<a1]), count: a1 - end)
        if placeholderOnly { return InsertionContext(before: "", after: "", rawBefore: before, value: text) }
        return InsertionContext(before: withoutZeroWidth(before), after: withoutZeroWidth(after), rawBefore: before, value: text)
    }

    /// The text box shows only placeholder text (grey text like "发消息给 …" (Message …) or "iMessage") and is actually empty:
    /// - Ones that report AXPlaceholderValue (native text boxes): the full text minus
    ///   zero-width characters and surrounding whitespace is the placeholder text;
    /// - Web / Electron editable areas: the placeholder is a non-editable run of text at the start (it has no AXEditableAncestor) on a line of its own,
    ///   the caret is after it and its line break, and the editable parts are empty once zero-width characters
    ///   and whitespace are removed. 飞书 / Lark works like this and doesn't report AXPlaceholderValue
    ///   either (tested: an empty box reads "Message <group name>", a line break, then three lines
    ///   of zero-width spaces, with the caret after the placeholder and the line break).
    /// When unsure, assume there's text (an extra blank line is harmless; treating it as empty after a
    /// non-editable run at the start — an @mention, a doc link — glues the paste onto it):
    /// the full text is at most 300 UTF-16 units; the first line is that run (followed directly by a line
    /// break, only zero-width characters in between, not even a space) and doesn't start with "@",
    /// the caret is after that line and its line break; the rest is only zero-width characters and whitespace. Only when all of this
    /// matches are the text parts read (parts: a cross-process read several levels down; nil if unfinished or timed out):
    /// the only non-editable part is that one, and there is at least one editable part, all empty (in apps
    /// that never report AXEditableAncestor every part is "non-editable", which doesn't count).
    /// In 飞书, in the chat with yourself ("Message yourself to keep a memo") the placeholder is also
    /// reported as editable (tested; not in group chats), so the rule above misses it;
    /// so also check for 飞书's own editor (larkEditor: the box's DOM class contains editor-kit-container,
    /// read together with the full text and caret, and only checked when everything above matched):
    /// every typed paragraph ends with a zero-width space ("abc" plus a line break reads
    /// "abc\u{200B}\n…"), while the placeholder line is followed directly by a line break;
    /// the only part with text is the first one, and it's the placeholder. Other apps don't get this
    /// rule (one typed line followed by a line break reads exactly the same, no way to tell).
    /// - ProseMirror editors (ChatGPT; the box's DOM class contains ProseMirror): the placeholder is a paragraph whose class contains placeholder,
    ///   and it's part of the full text ("Ask ChatGPT" plus a line break) with the caret before it
    ///   (tested 2026-11-26, 0 when focused) — a pasted block would get a blank line after it,
    ///   an English sentence an extra space. Reading the text parts: every part with text is inside the
    ///   placeholder paragraph (typed paragraphs don't have that class), the full text has only one paragraph,
    ///   and the full text starts with that text (not necessarily equal: in another ChatGPT input box that part
    ///   reported only the first 14 characters of the placeholder while the full text was complete): empty.
    ///   Before reading the text parts, cheap checks rule out typed text first (this runs before
    ///   ⌘V, and ChatGPT and Claude are the most common paste targets): only one paragraph,
    ///   and the full text starts with the box's description (AXDescription; for ChatGPT that's the placeholder,
    ///   tested in both input boxes). Typed text doesn't start with the placeholder, so it isn't read.
    /// - In 飞书's editor every typed paragraph ends with a zero-width space, and in an empty box (tested in group
    ///   chats and in the chat with yourself) the placeholder line is followed directly by a line break:
    ///   a zero-width space after the first line means text was typed, so don't read further.
    /// classes, label: the box's own DOM class and description (read together with the full text and caret)
    static func showsOnlyPlaceholder(value: String, caret: Int, placeholder: String?,
                                     parts: () -> [TextPart]?, classes: () -> [String] = { [] }, label: () -> String? = { nil }) -> Bool {
        guard value.utf16.count <= 300 else { return false }   // check the length first: long text needn't have its zero-width characters stripped and copied
        func visible(_ s: String) -> String { withoutZeroWidth(s).trimmingCharacters(in: .whitespacesAndNewlines) }
        let shown = visible(value)
        guard !shown.isEmpty else { return false }   // only whitespace and zero-width characters: already counts as no text (context strips the zero-width characters)
        if let p = placeholder.map(visible), !p.isEmpty, shown == p { return true }
        // The text parts take a cross-process read; read them once (both the ProseMirror and the 飞书 rules use them)
        var memo: [TextPart]??
        func readParts() -> [TextPart]? {
            if let m = memo { return m }
            let r = parts()
            memo = .some(r)
            return r
        }
        func squash(_ s: String) -> String { String(withoutZeroWidth(s).filter { !$0.isWhitespace }) }
        if classes().contains("ProseMirror"), !shown.contains(where: \.isNewline),
           let l = label().map(squash), !l.isEmpty, squash(value).hasPrefix(l), let ps = readParts() {
            let held = squash(ps.filter(\.placeholder).map(\.text).joined())
            if !held.isEmpty, ps.allSatisfy({ $0.placeholder || visible($0.text).isEmpty }), squash(value).hasPrefix(held) { return true }
        }
        let u = Array(value.utf16)
        // First line: from after the leading whitespace and zero-width characters to the first line break
        func isZW(_ c: UInt16) -> Bool { c == 0x200B || c == 0xFEFF || c == 0x2060 }
        func isNL(_ c: UInt16) -> Bool { c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029 }
        var i = 0
        while i < u.count, isZW(u[i]) || u[i] == 0x20 || u[i] == 0x09 { i += 1 }
        let hintStart = i
        while i < u.count, !isNL(u[i]) { i += 1 }
        var hintEnd = i
        while hintEnd > hintStart, isZW(u[hintEnd - 1]) { hintEnd -= 1 }   // only zero-width characters allowed before the line break
        guard i < u.count, hintEnd > hintStart else { return false }
        let hint = String(utf16CodeUnits: Array(u[hintStart..<hintEnd]), count: hintEnd - hintStart)
        guard hint == hint.trimmingCharacters(in: .whitespaces), !hint.hasPrefix("@"), !hint.hasPrefix("＠") else { return false }
        var afterNewline = i + 1
        if u[i] == 0x0D, afterNewline < u.count, u[afterNewline] == 0x0A { afterNewline += 1 }   // CRLF
        guard caret >= afterNewline, visible(String(utf16CodeUnits: Array(u[afterNewline...]), count: u.count - afterNewline)).isEmpty else { return false }
        // In 飞书's editor a zero-width space follows the first line: that's typed text (see above), no need to read further
        if hintEnd != i, classes().contains(larkEditorClass) { return false }
        // Text parts: only the first one is non-editable; at least one editable part, all empty
        guard let parts = readParts(), parts.contains(where: { $0.editable }) else { return false }
        let fixed = parts.filter { !$0.editable && !visible($0.text).isEmpty }
        if !fixed.isEmpty {
            return fixed.count == 1 && visible(fixed[0].text) == hint && parts.allSatisfy { !$0.editable || visible($0.text).isEmpty }
        }
        // Every part editable: accept only 飞书's editor with the placeholder line followed directly by a line break (no zero-width space in between)
        guard hintEnd == i, parts.first?.text == hint, parts.dropFirst().allSatisfy({ visible($0.text).isEmpty }) else { return false }
        return classes().contains(larkEditorClass)
    }

    /// A run of text in the text box (AXStaticText): the text, whether it's inside an editable area (has
    /// AXEditableAncestor), whether it's inside an element whose class contains placeholder
    typealias TextPart = (text: String, editable: Bool, placeholder: Bool)

    /// The DOM class of 飞书 / Lark's message box (see showsOnlyPlaceholder)
    static let larkEditorClass = "editor-kit-container"

    /// The text box's runs of text (AXStaticText), whether each is inside an editable area (has AXEditableAncestor),
    /// whether it's inside an element whose class contains placeholder. At most 3 levels and 40 elements,
    /// 0.12 s in total (including the first read of the box's children: each
    /// cross-process read waits at most the time left, so a little over 0.12 s at most).
    /// Each element's role, value, editable ancestor, children and DOM class are read in one go; if one read
    /// times out or fails, or time runs out, it counts as unreadable (parts is nil: not treated as empty).
    /// outcome: finished / timeout (time or count limit reached) / error (a read failed), noted in the diagnostics
    private static func textParts(of el: AXUIElement) -> (parts: [TextPart]?, outcome: String) {
        let deadline = CACurrentMediaTime() + 0.12
        /// How long this cross-process read may wait at most: the time left (under 10 ms: don't read)
        func budget() -> Float? { let left = deadline - CACurrentMediaTime(); return left > 0.01 ? Float(left) : nil }
        let names = [kAXRoleAttribute, kAXValueAttribute, editableAncestorAttribute, kAXChildrenAttribute, domClassListAttribute] as CFArray
        var out: [TextPart] = []
        defer { AXUIElementSetMessagingTimeout(el, 0.3) }
        guard let first = budget() else { return (nil, "timeout") }
        AXUIElementSetMessagingTimeout(el, first)
        // Ask directly (attribute() drops the error code): this is the read most likely to be slow in 飞书, and a timeout must be recorded as timeout
        var kids: CFTypeRef?
        let kidsErr = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids)
        guard kidsErr == .success, let top = kids as? [AXUIElement] else { return (nil, kidsErr == .cannotComplete ? "timeout" : "error") }
        var queue: [(AXUIElement, Int, Bool)] = top.map { ($0, 1, false) }   // element, depth, inside a placeholder paragraph
        var seen = 0
        while !queue.isEmpty {
            guard seen < 40, let wait = budget() else { return (nil, "timeout") }
            let (e, depth, held) = queue.removeFirst()
            seen += 1
            AXUIElementSetMessagingTimeout(e, wait)
            var raw: CFArray?
            // A missing item (placeholder text has no AXEditableAncestor) is an AXValue of type AXError, not
            // a failure; only an unreadable element (timeout) or one without even a role counts
            let err = AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            guard err == .success, let list = raw as? [Any], list.count == 5, let role = list[0] as? String else {
                return (nil, err == .cannotComplete ? "timeout" : "error")
            }
            let inPlaceholder = held || ((list[4] as? [String]) ?? []).contains("placeholder")
            if role == kAXStaticTextRole as String {
                let anc = list[2] as CFTypeRef
                out.append((list[1] as? String ?? "", CFGetTypeID(anc) == AXUIElementGetTypeID(), inPlaceholder))
            } else if depth < 3, let kids = list[3] as? [AXUIElement] {
                queue += kids.map { ($0, depth + 1, inPlaceholder) }
            }
        }
        return out.isEmpty ? (nil, "error") : (out, "finished")
    }

    /// The UI element that currently has input focus (later reads of its content wait at
    /// most 0.3 s). Used by CorrectionLearner to follow the text box after pasting
    static func focusedElement() -> AXUIElement? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.3)
        return el
    }

    static func pid(of el: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return pid
    }

    /// The text box's full text; nil if unreadable (unsupported, timeout, element gone), a password field, or longer than maxLength (UTF-16).
    /// First asks for role, subrole, the "protected" flag and the character count in one round
    /// trip: password fields (AXSecureTextField, AXProtectedContent) aren't read,
    /// and when the focus moves onto a long document, the whole document isn't fetched every time.
    /// timeout: how long each request of this read may wait (default: the element's current setting); reset to the default 0.3 s afterwards
    static func text(of el: AXUIElement, maxLength: Int, timeout: Float? = nil) -> String? {
        if let timeout { AXUIElementSetMessagingTimeout(el, timeout) }
        defer { if timeout != nil { AXUIElementSetMessagingTimeout(el, 0.3) } }
        let names = [kAXRoleAttribute, kAXSubroleAttribute, protectedContentAttribute, kAXNumberOfCharactersAttribute]
        var raw: CFArray?
        let values: [Any?]
        if AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
           let list = raw as? [Any], list.count == names.count {
            values = list   // an unsupported item is an AXValue of type AXError, so the as? casts below fail
        } else {
            values = names.map { attribute(el, $0) }
        }
        if isSecure(role: values[0] as? String, subrole: values[1] as? String) || (values[2] as? Bool) == true { return nil }
        if let n = values[3] as? Int, n > maxLength { return nil }
        guard let text = string(el, kAXValueAttribute), text.utf16.count <= maxLength else { return nil }
        return text
    }

    /// The attribute some apps set on content that shouldn't be read (passwords and the like)
    private static let protectedContentAttribute = Obf.s("Gv5BgwW1Wukt0myeGSLmQiXC")  // AXProtectedContent

    /// Password field: role or subrole is AXSecureTextField
    static func isSecure(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// Presses ⌘V once in the frontmost app. The V key is looked up in the current keyboard
    /// layout: in layouts like Dvorak, ANSI V's position types ⌘K, nothing is pasted,
    /// and it would even be judged "not pasted". If it isn't found, use the ANSI position.
    /// Uses a private key-state table of its own (privateState) carrying only ⌘: it doesn't pick up
    /// keys held on the keyboard (⌃ still down after ⌃fn summoned another dictation app),
    /// nor modifiers another program sent "down" for without "up" — it used to use the
    /// keyboard's state table (hidSystemState), and with ⌃ held some apps got ⌃⌘V
    /// and nothing was pasted. Auto-paste also waits for those keys to be released first
    /// (afterModifiersReleased), so apps that ask "which keys are down now" agree too
    static func pressPaste() {
        let src = CGEventSource(stateID: .privateState)
        let v = Shortcut.keyCode(for: "v") ?? CGKeyCode(9)   // 9: kVK_ANSI_V
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: down)
            e?.flags = .maskCommand
            e?.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            e?.post(tap: .cghidEventTap)
        }
    }

    /// The tag on keys we press ourselves (eventSourceUserData): they don't count when checking whether the user typed (see PasteController.handleKey)
    static let syntheticTag: Int64 = 0x5341_5948

    /// Presses backspace n times (deletes the n characters before the caret): before auto-paste,
    /// deletes the how-to-read note at the end of the previous paste in the text box.
    /// Like pressPaste, with no modifiers at all: it used to pick up keys held on the keyboard,
    /// so with ⌥ held it became ⌥⌫ (delete a word), with ⌘ held ⌘⌫ (delete a line)
    static func pressBackspace(_ n: Int) {
        guard n > 0 else { return }
        let src = CGEventSource(stateID: .privateState)
        let key = CGKeyCode(51)   // kVK_Delete (backspace)
        for _ in 0..<n {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
                e?.flags = []
                e?.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
                e?.post(tap: .cghidEventTap)
            }
        }
    }

    /// Modifiers that auto-paste and note deletion wait to be released. Not fn: fn is the
    /// record key, and pressing it is intercepted and not passed on (apps never see it);
    /// if we waited for it while the user holds fn to start the next take, the previous paste would come 0.8 s later, in the middle of the next recording
    static let pasteBlockingModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    /// Modifiers noted in diagnostics (fn included)
    static let diagModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]

    /// Modifiers held now that must be released first: those physically down on the keyboard plus those the
    /// system computes from the events it got (another program sending "down" without "up" counts too)
    static func heldModifiers() -> CGEventFlags {
        blockingModifiers(hid: CGEventSource.flagsState(.hidSystemState), session: CGEventSource.flagsState(.combinedSessionState))
    }
    static func blockingModifiers(hid: CGEventFlags, session: CGEventFlags) -> CGEventFlags {
        hid.union(session).intersection(pasteBlockingModifiers)
    }

    /// How they're written in diagnostics: "ctrl,fn"; "" when none is held
    static func modifierNames(_ f: CGEventFlags) -> String {
        let names: [(CGEventFlags, String)] = [(.maskControl, "ctrl"), (.maskAlternate, "opt"), (.maskShift, "shift"), (.maskCommand, "cmd"), (.maskSecondaryFn, "fn")]
        return names.filter { f.contains($0.0) }.map(\.1).joined(separator: ",")
    }

    /// Waits until all modifiers are released (at most maxWait seconds, checking every
    /// 20 ms), then runs next(milliseconds waited, keys still held at ⌘V).
    /// When the user releases fn to end a recording, other keys may still be down (the ⌃ after ⌃fn summoned
    /// another dictation app): they'd mix with ⌘V, and some apps go by "which keys are down now".
    /// If they're still down when time runs out, paste anyway (only this short wait is added). Call on the main
    /// thread; next runs on the main thread too (right away, without a round trip, when nothing is held)
    static func afterModifiersReleased(maxWait: Double = 0.8, _ next: @escaping (Int, CGEventFlags) -> Void) {
        let start = CACurrentMediaTime()
        func poll() {
            let held = heldModifiers()
            let waited = CACurrentMediaTime() - start
            if held.isEmpty || waited >= maxWait { next(Int((waited * 1000).rounded()), held); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        }
        poll()
    }

    // MARK: - Selected text

    /// The text selected at the pointer position.
    /// - Returns: the selected text; "" means confirmed that nothing is selected; nil means
    ///   unreadable (not authorized or the app doesn't support it), fall back to OCR.
    static func selectedText(at p: CGPoint) -> String? {
        guard isTrusted else { return nil }
        var candidates: [AXUIElement] = []
        // The element under the pointer and its ancestors (text selected in a web page has to be read on the document node)
        var el = element(at: p)
        for _ in 0..<12 {
            guard let e = el else { break }
            candidates.append(e)
            el = attribute(e, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        // The current focused element (text field, editor); it counts only if it covers the pointer position, so a leftover selection elsewhere isn't read
        if let f = attribute(systemWide, kAXFocusedUIElementAttribute) {
            let focused = f as! AXUIElement
            if frame(of: focused)?.insetBy(dx: -4, dy: -4).contains(p) ?? false { candidates.append(focused) }
        }

        var sawEmpty = false
        for c in candidates {
            if let s = attribute(c, kAXSelectedTextAttribute) as? String {
                if !s.isEmpty { return s }
                sawEmpty = true
            }
            if let range = attribute(c, AX.selectedTextMarkerRange) {
                var out: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(c, AX.stringForTextMarkerRange as CFString, range, &out) == .success,
                   let s = out as? String {
                    if !s.isEmpty { return s }
                    sawEmpty = true
                }
            }
        }
        return sawEmpty ? "" : nil
    }

    // MARK: - UI elements

    /// Controls like buttons and links: when the pointer is on text or an icon inside one, the outer control is what gets described
    private static let controls: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton",
                                                "AXPopUpButton", "AXMenuButton", "AXTab", "AXDisclosureTriangle", "AXCell", "AXRow"]

    /// A short description of the UI element under the pointer, e.g. `button「Submit」`, `link「Pricing」`. nil when no meaningful name can be read.
    /// nearText: when the hit is a container, how far to look for text (pt). Pointing
    /// (wiggling, circling) uses 60: pointing between two lines still points at that text;
    /// clicks use 0: only a click right on the text counts; a click on empty space must not be written as "clicked the line next to it"
    static func describeElement(at p: CGPoint, nearText radius: CGFloat = 0) -> String? {
        guard isTrusted, let el = element(at: p) else { return nil }
        let role = string(el, kAXRoleAttribute) ?? ""
        // Only the whole app / window was hit (no more specific element found): its name means nothing
        if role == "AXApplication" || role == "AXWindow" { return nil }
        var target = el
        var name = name(of: el, role: role)
        // On text or an icon inside a button / link: describe the outer button / link (VS Code's sidebar icon buttons contain an unnamed group)
        var inControl = false
        if !controls.contains(role), let parent = attribute(el, kAXParentAttribute).map({ $0 as! AXUIElement }),
           let prole = string(parent, kAXRoleAttribute), controls.contains(prole) {
            target = parent
            name = self.name(of: parent, role: prole) ?? name
            inControl = true
        }
        // The hit is a big container (a message, a region of the page, a list) or an unnamed group (common when pointing at the space between two lines):
        // a container's label says "who said it / what this block is" (in Claude Code a reply is called article「Claude」), not what's being pointed at.
        // Look inside it for the text nearest to the pointed position instead; if there's none, write no name and let the agent look at the screenshot.
        // When the hit is Say Here's own UI (main window, settings), look less (same as for
        // clicks): our own elements have to be answered by our own main thread,
        // and looking too long would stall the recording pill and the laser pointer
        if !inControl, isContainer(el, role: role) {
            return nearestText(in: el, to: p, radius: radius, small: pid(of: el) == ProcessInfo.processInfo.processIdentifier)
        }
        var desc = string(target, kAXRoleDescriptionAttribute) ?? ""
        // An image without alt text on a web page: Chrome calls it "Unlabeled image", and its name is only the image URL
        let isImage = string(target, kAXRoleAttribute) == "AXImage"
        if isImage, desc.isEmpty || desc.lowercased().contains("unlabeled") { desc = L.t("element.image") }
        guard let n = name else { return isImage ? desc : nil }
        return desc.isEmpty ? "「\(n)」" : "\(desc)「\(n)」"
    }

    /// A big container: its label says what the block is (whose message, which region), not what's inside it.
    /// Tested with Claude Code (in VS Code): a message is AXGroup / AXDocumentArticle「Claude」「You」, inside AXLandmarkRegion「Claude Code conversation」
    private static let containerSubroles: Set<String> = [
        "AXDocumentArticle", "AXDocument", "AXDocumentRegion", "AXDocumentNote", "AXApplicationGroup", "AXContentList", "AXDefinitionList",
        "AXLandmarkRegion", "AXLandmarkMain", "AXLandmarkNavigation", "AXLandmarkComplementary", "AXLandmarkBanner",
        "AXLandmarkContentInfo", "AXLandmarkSearch", "AXLandmarkForm", "AXTabPanel",
    ]
    private static let containerRoles: Set<String> = ["AXWebArea", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXList", "AXOutline",
                                                      "AXTable", "AXBrowser"]

    private static func isContainer(_ el: AXUIElement, role: String) -> Bool {
        if containerRoles.contains(role) { return true }
        guard role == "AXGroup" || role == "AXUnknown" else { return false }
        if let sub = string(el, kAXSubroleAttribute), containerSubroles.contains(sub) { return true }
        // An unnamed group: the layer around a paragraph, the space between two lines
        return name(of: el, role: role) == nil
    }

    /// The run of text in the container nearest to p (pieces of one paragraph split up by links or code
    /// are joined), at most 60 characters, written as `text「…」` (the type name is the system's);
    /// when that text is inside a link, button or heading, it's written as `link「…」`, `heading「…」`.
    /// Only looks within radius of p in each direction; at most 400 elements (100 elements and 0.1 s when radius is 0 or
    /// small is set), finding plus joining at most 0.4 s in total (a message in a long chat may have many children,
    /// and the accessibility queue is serial, so slowness holds up the clicks and pointing behind it)
    private static func nearestText(in root: AXUIElement, to p: CGPoint, radius: CGFloat, small: Bool = false) -> String? {
        // A click (radius 0) only counts right on the text: a container hit most likely
        // means empty space, so look less and don't hold up the events behind it
        let budget = radius > 0 && !small ? (n: 400, s: 0.3) : (n: 100, s: 0.1)
        let deadline = Date().addingTimeInterval(budget.s), joinDeadline = deadline.addingTimeInterval(0.1)
        var queue: [AXUIElement] = [root], seen = 0
        var best: (d: CGFloat, el: AXUIElement)?
        while !queue.isEmpty, seen < budget.n, Date() < deadline {
            let e = queue.removeFirst()
            seen += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" {
                guard let f = frame(of: e), f.width > 2, f.height > 2, let v = string(e, kAXValueAttribute),
                      !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let dx = max(f.minX - p.x, 0, p.x - f.maxX), dy = max(f.minY - p.y, 0, p.y - f.maxY)
                let d = hypot(dx, dy)
                if d <= radius, d < (best?.d ?? .infinity) { best = (d, e) }
                continue
            }
            // No need to descend into branches far from p
            if e != root, let f = frame(of: e), !f.isEmpty, !f.insetBy(dx: -radius - 1, dy: -radius - 1).contains(p) { continue }
            if let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        guard let hit = best?.el else { return nil }
        // The text is inside a link, button or heading: write the outer one (「link「Worlds」」 is more useful than 「text「Worlds」」)
        var up = attribute(hit, kAXParentAttribute).map { $0 as! AXUIElement }
        for _ in 0..<2 {
            guard let u = up, let r = string(u, kAXRoleAttribute) else { break }
            if controls.contains(r) || r == "AXHeading" {
                let named = r == "AXHeading" ? nil : name(of: u, role: r)
                let joined = named == nil ? joinedText(under: u, around: hit, deadline: joinDeadline) : nil
                let shown = named.map { clip($0) } ?? joined.map { clip($0.text, around: $0.hitAt) } ?? clip(string(hit, kAXValueAttribute) ?? "")
                guard !shown.isEmpty else { return nil }
                let desc = string(u, kAXRoleDescriptionAttribute) ?? ""
                return desc.isEmpty ? "「\(shown)」" : "\(desc)「\(shown)」"
            }
            up = attribute(u, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        // The same paragraph: the text under this piece's parent, joined in order (links, bold and code are looked into one more level).
        // Skip invisible text: Claude Code hides a "You: " before every message for screen readers (only 1×1 on screen)
        var text = string(hit, kAXValueAttribute) ?? "", hitAt = 0
        if let parent = attribute(hit, kAXParentAttribute).map({ $0 as! AXUIElement }),
           let joined = joinedText(under: parent, around: hit, deadline: joinDeadline) { (text, hitAt) = joined }
        let shown = clip(text, around: hitAt)
        guard !shown.isEmpty else { return nil }
        let desc = string(hit, kAXRoleDescriptionAttribute) ?? ""
        return desc.isEmpty ? "「\(shown)」" : "\(desc)「\(shown)」"
    }

    /// The paragraph containing the piece of text pointed at: the visible text under the parent
    /// element (its direct text plus the text in links, bold and code, two levels down),
    /// joined outward from the piece pointed at, only pieces that touch on screen (within 4pt).
    /// On web pages the pieces of a sentence split by links or code touch; in native apps
    /// (SwiftUI, System Settings) a whole screen of labels is often on the same level,
    /// and joining them all gives something like「按住 右 ⌥…77781字段录制处指点…」, with the piece
    /// pointed at cut off. Pieces that don't touch get a space between them.
    /// Skip invisible text: Claude Code hides a "You: " before every message for screen
    /// readers (only 1×1 on screen). Past the deadline, stop joining (returns nil).
    /// Returns the joined text and the character offset of the piece pointed at (truncation is centered on it)
    private static func joinedText(under parent: AXUIElement, around hit: AXUIElement, deadline: Date) -> (text: String, hitAt: Int)? {
        guard let kids = attribute(parent, kAXChildrenAttribute) as? [AXUIElement], kids.count <= 60 else { return nil }
        var pieces: [(text: String, frame: CGRect, isHit: Bool)] = []
        func add(_ e: AXUIElement) {
            guard let f = frame(of: e), f.width > 2, f.height > 2, let v = string(e, kAXValueAttribute), !v.isEmpty else { return }
            pieces.append((v, f, CFEqual(e, hit)))
        }
        for k in kids {
            guard Date() < deadline else { return nil }
            if string(k, kAXRoleAttribute) == "AXStaticText" { add(k); continue }
            for g in (attribute(k, kAXChildrenAttribute) as? [AXUIElement]) ?? [] where string(g, kAXRoleAttribute) == "AXStaticText" { add(g) }
        }
        guard let h = pieces.firstIndex(where: \.isHit) else { return nil }
        func touching(_ a: CGRect, _ b: CGRect) -> Bool { a.insetBy(dx: -4, dy: -4).intersects(b) }
        var lo = h, hi = h
        while lo > 0, touching(pieces[lo - 1].frame, pieces[lo].frame) { lo -= 1 }
        while hi < pieces.count - 1, touching(pieces[hi].frame, pieces[hi + 1].frame) { hi += 1 }
        /// On the same line: they overlap vertically by more than half the shorter one's height (two lines split by <br> only touch, with little overlap)
        func sameLine(_ a: CGRect, _ b: CGRect) -> Bool {
            min(a.maxY, b.maxY) - max(a.minY, b.minY) > 0.5 * min(a.height, b.height)
        }
        // The paragraph's right edge: the parent element's (looking at these pieces alone, when a line
        // is longer than the next, that line always seems to "reach the end of the line").
        // When the parent's frame doesn't contain all the pieces (a wrong frame was read), fall back to the rightmost of the pieces
        let piecesRight = pieces[lo...hi].map(\.frame.maxX).max() ?? 0
        let parentRight = frame(of: parent).map(\.maxX) ?? 0
        let right = parentRight >= piecesRight - 1 ? parentRight : piecesRight
        var out = pieces[lo].text, hitAt = 0
        for i in stride(from: lo + 1, through: hi, by: 1) {   // with one piece this never runs (can't be written (lo + 1)...hi: a lower bound above the upper bound crashes)
            // Pieces touching on the same line (one paragraph split up) are joined directly; ones
            // merely within 4pt but not touching, or on a new line, get a space between them
            // (without it two lines would glue into "wordword")
            let a = pieces[i - 1].frame, b = pieces[i].frame
            let glued = sameLine(a, b) && a.insetBy(dx: -1, dy: -1).intersects(b)
            // A soft line wrap in Chinese text (the previous piece reaches the end of the line, the
            // next continues on the next line, Han characters on both sides) gets no space;
            // if the previous piece doesn't reach the end of the line it's a hard break (<br>, a list
            // item) and still gets a space, so the two lines don't run into one sentence
            let wrappedCJK = !sameLine(a, b) && a.maxX >= right - 24
                && (out.last.map(isCJK) ?? false) && (pieces[i].text.first.map(isCJK) ?? false)
            if !glued, !wrappedCJK, !out.hasSuffix(" "), !pieces[i].text.hasPrefix(" ") { out += " " }
            if i == h { hitAt = out.count }
            out += pieces[i].text
        }
        return out.isEmpty ? nil : (out, hitAt)
    }

    /// Chinese, Japanese and Korean characters (no space at a soft wrap)
    private static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x3000...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFF00...0xFFEF).contains(v)
    }

    /// Collapses line breaks and runs of whitespace into one space, trims both ends, truncates
    /// beyond 60 characters. around: the character offset of the piece pointed at;
    /// truncation starts 15 characters before it (when a long passage is pointed at near its end, keeping only its first 60 characters won't do)
    private static func clip(_ s: String, around focus: Int = 0) -> String {
        var clean = "", at = 0
        for (i, c) in s.enumerated() {
            if i == focus { at = clean.count }
            if c.isWhitespace || c.isNewline {
                if !clean.isEmpty, clean.last != " " { clean.append(" ") }
            } else {
                clean.append(c)
            }
        }
        if clean.last == " " { clean.removeLast() }
        guard clean.count > 60 else { return clean }
        let start = min(max(0, at - 15), clean.count - 60)
        let body = String(clean.dropFirst(start).prefix(60))
        return (start > 0 ? "…" : "") + body + (start + 60 < clean.count ? "…" : "")
    }

    /// Names not meant for people: image URLs, file paths, long strings of parameters
    static func looksLikeAddress(_ s: String) -> Bool {
        if s.hasPrefix("/") || s.hasPrefix("data:") || s.hasPrefix("blob:") || s.contains("://") { return true }
        return !s.contains(" ") && s.count > 24 && s.range(of: #"[/=&?%]"#, options: .regularExpression) != nil
    }

    private static func name(of el: AXUIElement, role: String) -> String? {
        // Big containers have no meaningful name
        let containers: Set<String> = ["AXWebArea", "AXScrollArea", "AXWindow", "AXGroup", "AXSplitGroup", "AXLayoutArea",
                                       "AXApplication", "AXUnknown", "AXList", "AXOutline", "AXTable", "AXBrowser"]
        var keys = [kAXTitleAttribute, kAXDescriptionAttribute]
        // A multi-line text area's value is the whole document, not a good name
        if role != "AXTextArea" && !containers.contains(role) { keys.append(kAXValueAttribute) }
        keys.append(kAXHelpAttribute)
        for k in keys {
            if let s = string(el, k) {
                let clean = s.split(whereSeparator: \.isNewline).joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, !looksLikeAddress(clean) { return clean.count > 60 ? String(clean.prefix(60)) + "…" : clean }
            }
        }
        return nil
    }

    // MARK: - ChatGPT's Chat / Work mode

    /// One reading of ChatGPT's mode and the evidence for it (--chatgpt-mode prints all of it, to see why it decided that way)
    struct ChatGPTModeRead: CustomStringConvertible {
        /// true = Work, false = Chat, nil = unreadable
        var work: Bool?
        /// Evidence: hint_work (the input box placeholder mentions work) / codex_mode (the mode switch
        /// shows Codex) / work_checked / chat_checked (which of the Chat, Work toggles is checked) /
        /// work_control (only controls specific to Work mode; work_control_budget when the search didn't
        /// finish) / hint_only (searched everything, found nothing, and the placeholder isn't Work's) /
        /// budget (didn't finish: element count or time limit reached) / nothing (searched
        /// everything, found nothing, and no placeholder either) / no_window / untrusted
        var reason: String
        var hint = ""                // placeholder of the input focus
        var focusRole: String?       // role of the input focus (nil: no focused element, search from the window)
        var levels = 0               // how many levels up from the focus were searched
        var seen = 0                 // how many elements were looked at (leaves like text and images don't count)
        var skipped = 0              // lists and chat messages skipped
        var lists: [String] = []     // lists met: item count, entered or not ("List(42) skip", "List(2) look")
        var later = 0                // navigation (sidebar) left for last
        var marks: [String] = []     // controls seen that indicate the mode
        var ms = 0.0

        var description: String {
            let w = work.map { $0 ? "work" : "chat" } ?? "nil"
            return "work=\(w) reason=\(reason) hint=\"\(hint.prefix(40))\" focus=\(focusRole ?? "-") levels=\(levels) seen=\(seen) "
                + "skipped=\(skipped) lists=[\(lists.joined(separator: ", "))] later=\(later) marks=[\(marks.joined(separator: ", "))] "
                + String(format: "%.0fms", ms)
        }
    }

    /// The new ChatGPT has a Chat / Work toggle at the top. Work is an agent (Codex) that runs on this Mac and can read local files,
    /// so it should get paths, as Claude Code does; Chat is a cloud chat that can't read local files and needs screenshots attached.
    /// The toggle itself doesn't expose which side is selected, so:
    /// 1) look at the placeholder of the input box (the focus when pasting): Work's is "Work with ChatGPT", Chat's is "Ask ChatGPT";
    /// 2) then look at the controls in the window (see chatGPTModeMark).
    /// - Returns: true = Work, false = Chat, nil = unreadable (the caller keeps what it last read for this app)
    static func isChatGPTWorkMode(pid: pid_t, seconds: Double = 0.15, limit: Int = 300) -> Bool? {
        chatGPTMode(pid: pid, seconds: seconds, limit: limit).work
    }

    /// Search order: the new version's whole UI is one web page, and the chat and the history on
    /// the left are ordinary elements of that same page; searching down from the window,
    /// all 300 elements get spent on history and chat and the toggle next to the input box is never
    /// found. So search outward from the input focus (the input box): first what's next to the box,
    /// then one level up to its siblings, up to the whole window — the Chat / Work toggle and the
    /// project and permission pop-up menus are all near the input box and are found first.
    /// Don't go inside the input box (the text the user has typed), long lists (history) or chat messages; navigation (sidebar) is left for last.
    /// Looks at only `limit` elements (leaves like text and images don't count) and `seconds` seconds; if
    /// it doesn't finish, the mode is unreadable (nil), not guessed as Chat from the placeholder
    static func chatGPTMode(pid: pid_t, seconds: Double = 0.15, limit: Int = 300) -> ChatGPTModeRead {
        let start = Date()
        let deadline = start.addingTimeInterval(seconds)
        var r = ChatGPTModeRead(reason: "untrusted")
        func done(_ work: Bool?, _ reason: String) -> ChatGPTModeRead {
            r.work = work
            r.reason = reason
            r.ms = Date().timeIntervalSince(start) * 1000
            return r
        }
        guard isTrusted else { return done(nil, "untrusted") }
        let app = appElement(pid)
        var node: AXUIElement?
        if let f = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() {
            let focused = f as! AXUIElement
            r.focusRole = string(focused, kAXRoleAttribute)
            node = focused
            // The focus is on a run of text inside the input box: start from the whole box (the root of the editable area), and take the placeholder from it too
            if let root = attribute(focused, AX.editableAncestorAttribute), CFGetTypeID(root) == AXUIElementGetTypeID(), !CFEqual(root, focused) {
                node = (root as! AXUIElement)
            }
            let labels = [focused] + (node.map { CFEqual($0, focused) ? [] : [$0] } ?? [])
            r.hint = labels.flatMap { e in [kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute].compactMap { string(e, $0) } }
                .joined(separator: " ").lowercased()
        }
        if r.hint.contains("work") { return done(true, "hint_work") }
        let fromFocus = node != nil
        if node == nil, let w = attribute(app, kAXFocusedWindowAttribute) ?? attribute(app, kAXMainWindowAttribute),
           CFGetTypeID(w) == AXUIElementGetTypeID() {
            node = (w as! AXUIElement)
        }
        guard var current = node else { return done(r.hint.isEmpty ? nil : false, "no_window") }
        var workMark = false
        var exhausted = false
        var later: [AXUIElement] = []
        /// Searches down from roots level by level (descend: false looks only at the roots themselves — inside the input
        /// box is the user's typed text). Returns on finding work / chat; on hitting a limit, sets exhausted
        func search(_ roots: [AXUIElement], descend: Bool) -> (work: Bool, reason: String)? {
            var queue = roots
            while !queue.isEmpty {
                let e = queue.removeFirst()
                if Date() > deadline { exhausted = true; return nil }
                let v = values(e, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute])
                let role = v[0] as? String ?? ""
                var listSize: Int?
                let walk = chatGPTWalk(role: role, subrole: v[1] as? String) {
                    var n: CFIndex = 0
                    listSize = AXUIElementGetAttributeValueCount(e, kAXChildrenAttribute as CFString, &n) == .success ? n : 0
                    return listSize!
                }
                if let n = listSize { r.lists.append("\(role.dropFirst(2))(\(n)) \(walk == .skip ? "skip" : "look")") }
                switch walk {
                case .leaf: continue
                case .skip: r.skipped += 1; continue
                case .later: r.later += 1; later.append(e); continue
                case .look: break
                }
                if r.seen >= limit { exhausted = true; return nil }
                r.seen += 1
                if chatGPTControlRoles.contains(role) {
                    let t = v[2] as? String ?? v[3] as? String ?? ""
                    let checked = role == "AXCheckBox" && (attribute(e, kAXValueAttribute) as? Int) == 1
                    if let m = chatGPTModeMark(role: role, title: t, checked: checked) {
                        r.marks.append("\(role.dropFirst(2)):\(t.prefix(40))\(checked ? "(on)" : "")")
                        switch m {
                        case .work: return (true, role == "AXPopUpButton" ? "codex_mode" : "work_checked")
                        case .chat: return (false, "chat_checked")   // Chat is checked: no need to look further
                        case .workHint: workMark = true
                        }
                    }
                    continue   // nothing to find inside a control (a collapsed pop-up menu has only an empty menu)
                }
                if descend, let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] { queue += kids }
            }
            return nil
        }
        if let found = search([current], descend: !fromFocus) { return done(found.work, found.reason) }
        // Search upward from the focus level by level: at each level, everything except the branch just searched, up to the window
        while fromFocus, !exhausted, r.levels < 40 {
            let role = string(current, kAXRoleAttribute)
            guard role != "AXWindow", let p = attribute(current, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            let parent = p as! AXUIElement
            if string(parent, kAXRoleAttribute) == "AXApplication" { break }
            r.levels += 1
            let kids = ((attribute(parent, kAXChildrenAttribute) as? [AXUIElement]) ?? []).filter { !CFEqual($0, current) }
            if let found = search(kids, descend: true) { return done(found.work, found.reason) }
            current = parent
        }
        // Navigation (sidebar) last: the mode switch at the top left may be inside it
        if !exhausted, !later.isEmpty {
            let roots = later.flatMap { (attribute($0, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
            if let found = search(roots, descend: true) { return done(found.work, found.reason) }
        }
        let c = chatGPTConclusion(workMark: workMark, exhausted: exhausted, hint: r.hint)
        return done(c.work, c.reason)
    }

    private static let chatGPTControlRoles: Set<String> = ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton"]

    enum ChatGPTModeMark { case work, chat, workHint }

    /// What mode a single control in the ChatGPT window indicates (used by isChatGPTWorkMode and by the self-check).
    /// New version (tested 2026-11): the mode switch at the top left is a pop-up menu "Switch mode, current mode: ChatGPT / Codex";
    /// Work mode's "Choose project", "Change permissions" and "Choose where to run this chat" also turned from buttons into pop-up menus;
    /// above the input box are two toggles, Chat / Work (checkboxes, value 1 when checked)
    /// - Returns: work / chat: that's the mode; workHint: a control specific to Work mode (still check for a checked Chat); nil: tells nothing
    static func chatGPTModeMark(role: String, title: String, checked: Bool) -> ChatGPTModeMark? {
        let t = title.lowercased()
        // Codex mode: the local agent (an ordinary button with Codex in a project name doesn't count, only the mode switch pop-up menu)
        if role == "AXPopUpButton", t.contains("codex"), t.contains("mode") || t.contains("模式") { return .work }
        if role == "AXCheckBox", checked {
            if t == "work" { return .work }
            if t == "chat" { return .chat }
        }
        let workMarks = ["approve for me", "choose project", "change permissions", "choose where to run"]
        return workMarks.contains(where: { t.contains($0) }) ? .workHint : nil
    }

    enum ChatGPTWalk { case look, leaf, skip, later }

    /// A list counts as long (the history on the left) and isn't entered only above this many
    /// items; a short one may be the layer around the Chat / Work toggle, so search it
    static let chatGPTLongList = 8

    /// What to do with this element when looking for ChatGPT's mode: text and images are leaves (not
    /// counted); long lists (the history on the left) and individual chat messages aren't entered;
    /// navigation (sidebar) is left for last; everything else is looked at. children:
    /// the list's item count (asked only for lists, one cross-process call)
    static func chatGPTWalk(role: String, subrole: String?, children: () -> Int) -> ChatGPTWalk {
        if role == "AXStaticText" || role == "AXImage" { return .leaf }
        if subrole == "AXDocumentArticle" { return .skip }
        if role == "AXList" || role == "AXOutline" { return children() > chatGPTLongList ? .skip : .look }
        if subrole == "AXLandmarkNavigation" { return .later }
        return .look
    }

    /// The conclusion when no decisive control (a checked Chat / Work, Codex mode) was found:
    /// a Work-specific control seen means Work (even if the search didn't finish);
    /// unfinished (limit reached) means unreadable; finished with nothing found: a placeholder
    /// in the input box ("Ask ChatGPT") means Chat, no placeholder means unreadable
    static func chatGPTConclusion(workMark: Bool, exhausted: Bool, hint: String) -> (work: Bool?, reason: String) {
        if workMark { return (true, exhausted ? "work_control_budget" : "work_control") }
        if exhausted { return (nil, "budget") }
        return hint.isEmpty ? (nil, "nothing") : (false, "hint_only")
    }

    /// Asks for several attributes at once (one round trip); items that can't be read are nil. If that
    /// fails (not by timing out), ask one by one, and once one times out, skip the rest (all nil):
    /// the app is hung, and waiting another timeout per item would only multiply the wait (FocusElement.basics does the same)
    private static func values(_ el: AXUIElement, _ names: [String]) -> [Any?] {
        var raw: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        if err == .success, let list = raw as? [Any], list.count == names.count { return list }   // an unreadable item is an AXValue of type AXError
        if err == .cannotComplete { return names.map { _ in nil } }
        var out: [Any?] = [], stuck = false
        for name in names {
            guard !stuck else { out.append(nil); continue }
            var v: CFTypeRef?
            let e = AXUIElementCopyAttributeValue(el, name as CFString, &v)
            if e == .cannotComplete { stuck = true }
            out.append(e == .success ? v : nil)
        }
        return out
    }

    static func debugFocused(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        guard let f = attribute(app, kAXFocusedUIElementAttribute) else { print("no focused element"); return }
        let e = f as! AXUIElement
        var names: CFArray?
        AXUIElementCopyAttributeNames(e, &names)
        var info: [String] = []
        for n in (names as? [String]) ?? [] {
            if let v = attribute(e, n), CFGetTypeID(v) != AXUIElementGetTypeID() {
                let d = "\(v)".replacingOccurrences(of: "\n", with: " ")
                if d.count < 100 && !n.contains("Frame") && !n.contains("Position") && !n.contains("Size") && !n.contains("Range") { info.append("\(n)=\(d)") }
            }
        }
        print("[focused]", info.joined(separator: " | "))
    }

    // MARK: - Basics

    /// The UI element under the pointer. While recording we have a hint window covering the whole
    /// screen (laser pointer, click marks), plus the bottom pill and the result card,
    /// so first find the frontmost ordinary window under the pointer (Windows.topmost:
    /// floating layers like the hint layer don't count) and search only in its app;
    /// when there's no window (e.g. the menu bar), search system-wide.
    /// When that window is Say Here's own (main window, settings, setup guide), search in our own app:
    /// the user is pointing at Say Here's UI while talking, and the screenshot shows it too.
    /// It used to skip all of Say Here's windows and read the element of the app behind
    /// (pointing at the settings page was written as a heading on the Chrome page behind it).
    /// A hit on our own element counts only if acceptsOwnHit (inside our own ordinary
    /// window under the pointer); the hint layer and the pill are still skipped
    static func element(at p: CGPoint) -> AXUIElement? {
        let own = ProcessInfo.processInfo.processIdentifier
        let top = Windows.topmost(at: p)
        var scopes: [AXUIElement] = []
        if let top {
            let app = AXUIElementCreateApplication(top.pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            scopes.append(app)
        }
        scopes.append(systemWide)
        for scope in scopes {
            var el: AXUIElement?
            guard AXUIElementCopyElementAtPosition(scope, Float(p.x), Float(p.y), &el) == .success, let el else { continue }
            var pid: pid_t = 0
            if AXUIElementGetPid(el, &pid) == .success, pid == own,
               !acceptsOwnHit(elementWindow: windowFrame(of: el), top: top, own: own) { continue }
            return el
        }
        return nil
    }

    /// Whether a hit on our own element counts: only if the frontmost ordinary window at that
    /// point (top) is ours and the element is in that window (the window frames match);
    /// also when the element's window can't be read (the window list already says our ordinary window is frontmost at that point).
    /// Not when the element is in the hint layer, the pill or the result card, when another app's window is
    /// frontmost at that point, or when there's no ordinary window (menu bar). Checked by --window-check
    static func acceptsOwnHit(elementWindow: CGRect?, top: Windows.Info?, own: pid_t) -> Bool {
        guard let top, top.pid == own else { return false }
        return elementWindow.map { Windows.sameFrame($0, top.bounds) } ?? true
    }

    /// Position and size of the window this UI element is in (screen coordinates, top-left origin,
    /// same as the window list); the element itself if it's a window. nil if unreadable
    static func windowFrame(of el: AXUIElement) -> CGRect? {
        if let w = attribute(el, kAXWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() { return frame(of: w as! AXUIElement) }
        return string(el, kAXRoleAttribute) == kAXWindowRole as String ? frame(of: el) : nil
    }

    /// Debugging: samples points on a grid over an area and lists the elements hit (role,
    /// subrole, role description, title, description) and their parents, each kind once
    static func debugScan(_ r: CGRect, step: CGFloat) -> [String] {
        var seen = Set<String>(), out: [String] = []
        func line(_ e: AXUIElement) -> String {
            let parts = [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
                .map { (string(e, $0) ?? "").prefix(40) }
            return parts.joined(separator: " | ")
        }
        var y = r.minY
        while y <= r.maxY {
            var x = r.minX
            while x <= r.maxX {
                if let e = element(at: CGPoint(x: x, y: y)) {
                    var key = line(e)
                    if let parent = attribute(e, kAXParentAttribute).map({ $0 as! AXUIElement }) { key += "    ⟵ " + line(parent) }
                    if seen.insert(key).inserted { out.append("(\(Int(x)),\(Int(y)))  " + key) }
                }
                x += step
            }
            y += step
        }
        return out
    }

    /// Debugging: what an app's current input focus looks like (role, settable attributes, focus chain), to see why it wasn't recognized as a text box
    static func describeFocus(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var out: [String] = []
        var probe: CFTypeRef?
        out.append("app focused err: \(AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &probe).rawValue)")
        guard let v = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else {
            // No focused element: list the window's element tree, to see what role the input box really shows up as
            if let w = attribute(app, kAXFocusedWindowAttribute) ?? (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first as CFTypeRef?,
               CFGetTypeID(w) == AXUIElementGetTypeID() {
                func walk(_ e: AXUIElement, _ d: Int) {
                    guard out.count < 300 else { return }
                    var s: DarwinBoolean = false
                    let vs = AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &s) == .success && s.boolValue
                    out.append(String(repeating: "  ", count: d) + "\(string(e, kAXRoleAttribute) ?? "-")/\(string(e, kAXSubroleAttribute) ?? "-") \"\((string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) ?? "").prefix(30))\"\(vs ? " VALUE-SETTABLE" : "")\(attribute(e, kAXSelectedTextRangeAttribute) != nil ? " HAS-RANGE" : "")")
                    guard d < 12, let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
                    for k in kids { walk(k, d + 1) }
                }
                walk(w as! AXUIElement, 0)
            }
            return out.joined(separator: "\n")
        }
        var el = v as! AXUIElement
        for depth in 0..<4 {
            var names: CFArray?
            AXUIElementCopyAttributeNames(el, &names)
            let attrs = (names as? [String]) ?? []
            let settable = attrs.filter { var s: DarwinBoolean = false; return AXUIElementIsAttributeSettable(el, $0 as CFString, &s) == .success && s.boolValue }
            out.append("[\(depth)] role=\(string(el, kAXRoleAttribute) ?? "-") subrole=\(string(el, kAXSubroleAttribute) ?? "-") desc=\(string(el, kAXRoleDescriptionAttribute) ?? "-")")
            out.append("    attrs=\(attrs.joined(separator: ","))")
            out.append("    settable=\(settable.joined(separator: ","))")
            out.append("    value=\((string(el, kAXValueAttribute) ?? "nil").prefix(60)) range=\(attribute(el, kAXSelectedTextRangeAttribute).map { String(describing: $0) } ?? "nil")")
            guard let p = attribute(el, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            el = p as! AXUIElement
        }
        return out.joined(separator: "\n")
    }

    /// Debugging: lists the text boxes in all of an app's windows (role, label, web class), to see how the various kinds differ
    static func describeInputs(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        var out: [String] = []
        var seen = 0
        func label(_ e: AXUIElement) -> String {
            let parts = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute, "AXPlaceholderValue", "AXDOMIdentifier"]
                .compactMap { string(e, $0) }.filter { !$0.isEmpty }.map { String($0.prefix(70)) }
            let classes = (attribute(e, AX.domClassListAttribute) as? [String])?.prefix(6).joined(separator: ".") ?? ""
            return parts.joined(separator: " | ") + (classes.isEmpty ? "" : " .\(classes)")
        }
        func walk(_ e: AXUIElement, _ d: Int, _ path: [String]) {
            seen += 1
            guard seen < 20000, d < 60 else { return }
            let role = string(e, kAXRoleAttribute) ?? "-"
            if ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) || (attribute(e, AX.editableAncestorAttribute) != nil && role == "AXGroup" && path.last?.hasPrefix("AXGroup") == false) {
                out.append("\(role) \(label(e))")
                out.append("    ← " + path.suffix(4).reversed().joined(separator: " ← "))
            }
            guard let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
            let me = role + (label(e).isEmpty ? "" : "[\(label(e).prefix(50))]")
            for k in kids { walk(k, d + 1, path + [me]) }
        }
        for w in (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            out.append("== window \(string(w, kAXTitleAttribute) ?? "")")
            walk(w, 0, [])
            // Names of buttons, checkboxes and pop-up menus (deduplicated): to find controls specific to a mode
            var names = Set<String>()
            var q = [w]; var n = 0
            while !q.isEmpty, n < 6000 {
                let e = q.removeFirst(); n += 1
                if let r = string(e, kAXRoleAttribute), ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXRadioButton"].contains(r) {
                    let t = string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) ?? ""
                    if !t.isEmpty { names.insert(r.dropFirst(2) + ":" + t.prefix(40)) }
                }
                q += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            }
            out.append("controls: " + names.sorted().joined(separator: " | "))
        }
        if let f = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() {
            out.append("focused: \(string(f as! AXUIElement, kAXRoleAttribute) ?? "-") \(label(f as! AXUIElement))")
        }
        out.append("visited \(seen)")
        return out.joined(separator: "\n")
    }

    private static func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v
    }

    private static func string(_ el: AXUIElement, _ name: String) -> String? {
        attribute(el, name) as? String
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        guard let pv = attribute(el, kAXPositionAttribute), let sv = attribute(el, kAXSizeAttribute) else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &pos), AXValueGetValue(sv as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }
}

/// The accessibility trees turned on for reading web content during recording (Electron /
/// Chrome). The two switches are managed separately (see AX.enableWebAccessibility):
/// - AXManualAccessibility: builds only the web tree; the normal choice. After turning it off and on again,
///   Electron takes about 2 s before content is readable again, so it isn't turned off right after recording:
///   it's turned back off only after 10 minutes without another recording, so back-to-back
///   recordings stay readable without these apps using extra resources long-term.
/// - AXEnhancedUserInterface (EUI, only for apps like the new ChatGPT that ignore the first
///   one): affects the app a lot (AppKit changes how windows animate and resize,
///   window animations break when used with Rectangle / Magnet, and it costs CPU). Turned on only for
///   the paste target (enable's allowEUI: the frontmost app when recording starts and ends,
///   the frontmost app at the after-recording check), and turned off about 60 s after the recording is done
///   (pasted); once the after-recording check starts (armAfterPaste), also as soon as that app isn't frontmost.
///   Never turned off while recording or transcribing: glance at another app after recording, switch back, and the tree is still
///   there (it used to be turned off and could only be reopened with Manual, which the new ChatGPT ignores, so no tree).
///   It used to be turned on for any app on screen (CEF / Chromium-based ones like Spotify, QQ), again every time you
///   switched to ChatGPT, and only turned off after 10 minutes without recording, so in practice it stayed on
/// The EUIs we turned on are noted in UserDefaults (the app's pid and launch time): after a crash or
/// force quit there's no chance to turn them off, so the next launch turns off those still running
/// (restoreLeftovers) — otherwise turning it on again would read "already on", count it as the app's own, and never
/// turn it off. Manual isn't noted: Electron setting it to false turns off its accessibility entirely,
/// including what others turned on (VS Code's accessibilitySupport, other assistive
/// tools). While VoiceOver is on nothing is turned off (it uses both switches itself)
final class WebAXSession {
    static let shared = WebAXSession()
    /// Cross-process turning on and off all happens on this serial queue (each request waits at most 0.3 s, see AX.appElement)
    private let queue = DispatchQueue(label: "agentcapture.webax")
    private var restoreWork: DispatchWorkItem?   // only used on queue: turn everything back off (after 10 minutes by default)
    private var euiWork: DispatchWorkItem?       // only used on queue: turn EUI back off (after about 60 s)
    /// Only used on queue: the after-recording check has started (after armAfterPaste, until the next
    /// recording) — an app with EUI turned on gets it turned off as soon as it isn't frontmost
    private var euiArmed = false
    /// Only used on queue: recording in progress (beginRecording to endRecording): nothing is turned off and restoreLater schedules nothing
    private var recording = false
    /// Only used on queue: the earliest time EUI may be turned off between the end of recording and the
    /// paste after transcription (set by endRecording(processing:), cleared by armAfterPaste)
    private var euiFloor: Date?
    private var frontPID: pid_t?                 // only used on queue: the frontmost app (noted from the app-switch notification)
    /// The following are guarded by lock: isWarming has to answer immediately on any thread (including the
    /// main thread at the end of recording), not queue up behind slow cross-process calls on queue
    private let lock = NSLock()
    private var handled: [pid_t: Bool] = [:]      // apps already handled (or queued) → whether EUI was allowed that time
    private var pending: [pid_t: Int] = [:]       // queued but not yet turned on (how many times queued)
    private var turnedOn: [pid_t: String] = [:]   // of those, the ones we turned on and will turn back off, and which switch (see AX.enableWebAccessibility)
    private var enabledAt: [pid_t: Date] = [:]
    /// How long EUI stays on after the recording is done (pasted)
    static let euiSeconds: Double = 60
    /// How long EUI stays on as a fallback between the end of recording and the paste (normally switched to euiSeconds at paste time)
    static let euiFallbackSeconds: Double = 600
    private static let savedKey = "webAXTurnedOn"
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private init() {
        if Thread.isMainThread { frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier }
        // App switch: note which app is frontmost; after recording, an app with EUI turned on gets it turned off once it isn't frontmost
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                                          queue: nil) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            self?.queue.async { self?.frontChanged(to: pid) }
        }
    }

    /// Turns on an app's web accessibility tree (skips apps already handled) and cancels any
    /// pending turn-off (the caller schedules it again with restoreLater when done).
    /// allowEUI: this is the paste target (the frontmost app when recording starts and ends, the frontmost app
    /// at the after-recording check), and EUI may be used if AXManualAccessibility isn't supported;
    /// the EUI turn-off is cancelled too. Apps that were only allowed Manual before and ended up with nothing turned on get another try now
    func enable(_ pid: pid_t, allowEUI: Bool = false) {
        guard pid != ownPID else { return }
        let isNew = lock.withLock { () -> Bool in
            guard Self.needsEnable(handled: handled[pid], allowEUI: allowEUI, turnedOn: turnedOn[pid] != nil) else { return false }
            handled[pid] = allowEUI || handled[pid] == true
            pending[pid, default: 0] += 1
            return true
        }
        queue.async {
            self.restoreWork?.cancel(); self.restoreWork = nil
            if allowEUI { self.euiWork?.cancel(); self.euiWork = nil }
            guard isNew else { return }
            let attr = AX.enableWebAccessibility(pid: pid, allowEUI: allowEUI)
            self.lock.withLock {
                if let n = self.pending[pid], n > 1 { self.pending[pid] = n - 1 } else { self.pending[pid] = nil }
                // Nothing turned on (nil): don't clear the earlier record; an app queued again before being turned off reads "already on", and that's still ours
                if let attr { self.turnedOn[pid] = attr; self.enabledAt[pid] = Date() }
            }
            if attr == AX.enhancedUserInterface { self.save(pid) }
        }
    }

    /// Whether to turn it on (again): yes if not handled yet; if handled, only when that time allowed just
    /// Manual and nothing was turned on (a Chromium app ignoring Manual) and this time allows EUI
    static func needsEnable(handled euiAllowedBefore: Bool?, allowEUI: Bool, turnedOn: Bool) -> Bool {
        guard let euiAllowedBefore else { return true }
        return allowEUI && !euiAllowedBefore && !turnedOn
    }

    /// Whether this app's accessibility tree is still waiting to be turned on (queued) or was just
    /// turned on by us and may not be built yet (Electron takes about 2 s, the new ChatGPT 2~3 s).
    /// Doesn't touch the other app; callable from any thread
    func isWarming(_ pid: pid_t?) -> Bool {
        guard let pid else { return false }
        return lock.withLock { pending[pid] != nil || enabledAt[pid].map { Date().timeIntervalSince($0) < 4 } ?? false }
    }

    /// Waits for pid's accessibility tree to be built: during its warm-up calls check every 0.2 s and stops when it returns true (returns true);
    /// check returning nil means no need to wait any longer (e.g. the app changed); also stops after
    /// the warm-up or after timeout seconds (returns false). Blocks: not on the main thread
    func waitWhileWarming(_ pid: pid_t, timeout: TimeInterval = 3, check: () -> Bool?) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isWarming(pid), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            guard let ok = check() else { return false }
            if ok { return true }
        }
        return false
    }

    /// Recording starts (the moment start is pressed, before turning on any app's tree): nothing is turned off
    /// while recording, pending turn-offs are cancelled, "turn off when not frontmost" is paused too.
    /// EUI turned on for other apps during the previous take is turned off first, keeping only this time's frontmost app, front (read on
    /// the main thread and passed in; if missing, the one noted from the app-switch notification; if neither, turn nothing off)
    func beginRecording(front: pid_t?) {
        queue.async {
            if let keep = front ?? self.frontPID { self.restoreEUI(except: keep) }
            self.recording = true
            self.euiArmed = false
            self.euiFloor = nil
            self.restoreWork?.cancel(); self.restoreWork = nil
            self.euiWork?.cancel(); self.euiWork = nil
        }
    }

    /// Recording ends: schedule turn-offs (Manual after 10 minutes), but EUI for apps that aren't frontmost stays on for now —
    /// you may glance at another app during transcription and switch back to paste, and the tree must still be there.
    /// Only when the after-recording check starts (armAfterPaste) is it turned off based on the frontmost app and rescheduled to about 60 s.
    /// processing: transcription and paste follow (recording stopped): EUI gets a 10-minute fallback first (so transcription
    /// over a minute can't turn it off before the paste, and background focus reads in the meantime can't shorten it),
    /// which armAfterPaste changes to 60 s; when nothing will be pasted (cancelled, failed to start) it's about 60 s as before
    func endRecording(processing: Bool = false) {
        queue.async {
            self.recording = false
            self.euiFloor = processing ? Date().addingTimeInterval(Self.euiFallbackSeconds) : nil
        }
        restoreLater()
    }

    /// Called when the after-recording check starts, after pasting or showing the card: EUI stays on for about 60 s from
    /// now; for apps that aren't frontmost it's turned off now, and later as soon as the app isn't frontmost
    func armAfterPaste() {
        queue.async { self.euiFloor = nil }
        restoreLater()
        queue.async {
            guard !self.recording else { return }
            self.euiArmed = true
            if let front = self.frontPID { self.restoreEUI(except: front) }
        }
    }

    /// Schedules the turn-off after use: Manual is turned back off when there's no new recording within a while (10
    /// minutes by default); eui: EUI after about 60 s (not before euiFloor between recording and paste).
    /// Nothing is scheduled while recording (endRecording schedules it afterwards).
    /// Background reads of URL and focus around pasting (PasteController) aren't for the paste
    /// target and pass false: they only postpone Manual's turn-off and don't extend EUI
    func restoreLater(eui: Bool = true) {
        let minutes = UserDefaults.standard.object(forKey: "keepWebAXMinutes") as? Double ?? 10
        queue.async {
            guard !self.recording else { return }
            self.restoreWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.restoreNowOnQueue() }
            self.restoreWork = work
            self.queue.asyncAfter(deadline: .now() + max(0, minutes) * 60, execute: work)
            guard eui else { return }
            self.euiWork?.cancel()
            let e = DispatchWorkItem { [weak self] in self?.restoreEUI() }
            self.euiWork = e
            let after = max(Self.euiSeconds, self.euiFloor.map { $0.timeIntervalSinceNow } ?? 0)
            self.queue.asyncAfter(deadline: .now() + after, execute: e)
        }
    }

    /// Called when the app quits: turn everything back off now. Waits at most timeout seconds
    /// (turn-ons and turn-offs queued ahead that hit a hung app wait another 0.3 s per request):
    /// what couldn't be turned off stays noted and is turned off at the next launch (restoreLeftovers)
    func restoreNow(timeout: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        queue.async { self.restoreNowOnQueue(); done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func restoreNowOnQueue() {
        // Clear the records first, then turn off: an app that asks to be turned on meanwhile gets queued again (behind this turn-off).
        // pending isn't cleared: those apps' turn-ons are still queued and are turned on and noted as usual when their turn comes
        let restore = lock.withLock { () -> [pid_t: String] in
            let r = turnedOn
            turnedOn = [:]; handled = handled.filter { pending[$0.key] != nil }; enabledAt = [:]
            return r
        }
        let voiceOver = Self.voiceOverOn
        for (pid, attr) in restore {
            if !voiceOver { AX.restoreWebAccessibility(pid: pid, attribute: attr) }
            forget(pid)
        }
        restoreWork = nil
        euiWork?.cancel(); euiWork = nil
    }

    /// The frontmost app changed: after the after-recording check starts, EUI still on for another app is turned off (it's no longer the paste target)
    private func frontChanged(to pid: pid_t?) {
        frontPID = pid
        if euiArmed, !recording, let pid { restoreEUI(except: pid) }
    }

    /// Turns the EUIs we turned on back off (except keep's). Manual ones still wait 10 minutes
    private func restoreEUI(except keep: pid_t? = nil) {
        let off = lock.withLock { () -> [pid_t] in
            let pids = turnedOn.filter { $0.value == AX.enhancedUserInterface && $0.key != keep }.map(\.key)
            for pid in pids {
                turnedOn[pid] = nil; enabledAt[pid] = nil
                if pending[pid] == nil { handled[pid] = nil }   // turn it on for this app again next time
            }
            return pids
        }
        let voiceOver = Self.voiceOverOn
        for pid in off {
            if !voiceOver { AX.restoreWebAccessibility(pid: pid, attribute: AX.enhancedUserInterface) }
            forget(pid)
        }
        if keep == nil { euiWork = nil }
    }

    /// VoiceOver is on: it uses both switches itself (EUI exists for it in the first place), and turning
    /// them off would take away what it needs. Then turn off neither (records are still cleared)
    private static var voiceOverOn: Bool { NSWorkspace.shared.isVoiceOverEnabled }

    // MARK: - Turning off after a crash

    /// Notes an EUI we turned on: which Say Here (pid, bundle ID) and which app (pid, launch time, bundle ID). Only call on queue
    private func save(_ pid: pid_t) {
        let app = NSRunningApplication(processIdentifier: pid)
        var entry: [String: Any] = ["owner": Int(ownPID), "pid": Int(pid), "attr": AX.enhancedUserInterface]
        if let b = Bundle.main.bundleIdentifier { entry["ownerBundle"] = b }
        if let d = app?.launchDate { entry["launch"] = d.timeIntervalSince1970 }
        if let b = app?.bundleIdentifier { entry["bundle"] = b }
        UserDefaults.standard.set(Self.saved().filter { !isMine($0, pid) } + [entry], forKey: Self.savedKey)
    }

    /// Turned back off: no need to keep the note. Only call on queue
    private func forget(_ pid: pid_t) {
        let list = Self.saved()
        let rest = list.filter { !isMine($0, pid) }
        if rest.count != list.count { UserDefaults.standard.set(rest, forKey: Self.savedKey) }
    }

    private func isMine(_ e: [String: Any], _ pid: pid_t) -> Bool {
        e["owner"] as? Int == Int(ownPID) && e["pid"] as? Int == Int(pid)
    }

    private static func saved() -> [[String: Any]] {
        UserDefaults.standard.array(forKey: savedKey) as? [[String: Any]] ?? []
    }

    /// Called at launch: EUIs not turned off after the last crash or force quit are turned
    /// off if that app is still running (pid, bundle ID and launch time all match).
    /// Entries whose Say Here is still running (another instance; only if both pid and
    /// bundle ID match, a pid reused by another process doesn't count) are left alone;
    /// without Accessibility permission they can't be turned off and wait for the next launch. While VoiceOver is on,
    /// nothing is turned off and the notes aren't kept. Manual entries noted by older versions aren't turned off
    func restoreLeftovers() {
        queue.async {
            var keep: [[String: Any]] = []
            let voiceOver = Self.voiceOverOn
            for e in Self.saved() {
                guard let owner = e["owner"] as? Int, let pid = e["pid"] as? Int, e["attr"] as? String == AX.enhancedUserInterface else { continue }
                if owner != Int(self.ownPID), Self.ownerAlive(pid_t(owner), bundle: e["ownerBundle"] as? String) { keep.append(e); continue }
                // That app has quit (its pid may have gone to another process): nothing to turn off
                guard !voiceOver, let app = NSRunningApplication(processIdentifier: pid_t(pid)), !app.isTerminated,
                      app.bundleIdentifier == e["bundle"] as? String,
                      Self.sameLaunch(app.launchDate, e["launch"] as? Double) else { continue }
                guard AX.isTrusted else { keep.append(e); continue }
                AX.restoreWebAccessibility(pid: pid_t(pid), attribute: AX.enhancedUserInterface)
            }
            UserDefaults.standard.set(keep, forKey: Self.savedKey)
        }
    }

    /// The Say Here that noted this entry is still running: the pid is alive and is still that app (same
    /// bundle ID). A pid reused by another process doesn't count, or the entry would stay forever
    private static func ownerAlive(_ pid: pid_t, bundle: String?) -> Bool {
        guard let bundle, isAlive(pid) else { return false }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundle
    }

    private static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Still the same launch as when it was noted: launch times differ by less than 1 s (if neither can be read, only the bundle ID is left to go by)
    static func sameLaunch(_ now: Date?, _ saved: Double?) -> Bool {
        switch (now, saved) {
        case (nil, nil): return true
        case let (d?, s?): return abs(d.timeIntervalSince1970 - s) < 1
        default: return false
        }
    }
}
