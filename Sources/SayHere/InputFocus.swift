import AppKit
import Carbon.HIToolbox

/// Where the caret is when a recording ends decides between pasting directly and showing the
/// result card (AppDelegate calls InputFocus.decide when recording ends). Three states:
/// - input: in a place to type (text field, text area, an editable spot on a web page, a terminal) → paste directly
/// - notInput: the focus is visible and definitely not in a text box — a button, a list, static
///   text, read-only text, a web page with no editable spot, a canvas → show the result card
/// - unknown: can't tell — no focused element, the focus is only a "frame" like a
///   window / app / group, the web tree is still empty, the read timed out →
///   first make it readable (turn on the web accessibility tree and wait for it to be built); if it still can't tell, press ⌘V anyway
///   (except in BlindPaste's apps where ⌘V would cause trouble), and if the paste can't be verified, tell the user to press ⌘V.
/// It used to be just yes / no, with "can't tell" treated as no and the card shown:
/// in apps like the new ChatGPT (Electron, ignores AXManualAccessibility)
/// and 微信 (WeChat; its UI exposes nothing), pasting failed even with the caret in the input box, and each new app needed its own fix
enum InputFocusState: String {
    case input
    case notInput = "not_input"
    case unknown
}

/// The facts used to judge the focus. Read on demand from the Accessibility API for real
/// (AX.FocusElement, remembered once read); fakes for the self-check (FakeFocus)
protocol FocusFacts {
    /// Role (AXTextArea, AXButton…); nil: unreadable (element gone, timeout)
    var role: String? { get }
    /// Subrole: password fields (native NSSecureTextField, a web <input type=password>) are AXSecureTextField
    var subrole: String? { get }
    /// Marked as "protected content" (AXProtectedContent, which some apps set on password-like fields)
    var protected: Bool { get }
    /// The value (text content) is settable
    var valueSettable: Bool { get }
    /// Elements inside an editable area (contenteditable) on a web page (browsers, Electron) have AXEditableAncestor
    var editableAncestor: Bool { get }
    /// Has an insertion point / selection
    var selectedRange: Bool { get }
    /// Text can be written into it through the "replace a range of text" interface (AXReplaceRangeWithText),
    /// and it's real text (it also reports the text-reading interfaces, see InputFocus.writableText):
    /// Word's document body is like this: it doesn't say it's a text field, but you can type in it
    var replacesText: Bool { get }
    /// Has a web area (AXWebArea) above it: inside a web page or an Electron UI
    var inWebArea: Bool { get }
    /// Number of children
    var childCount: Int { get }
    /// The element's app is Chromium / Electron-based (AX.isChromiumApp)
    var chromium: Bool { get }
}

/// For the self-check: a "focused element" with every fact filled in
struct FakeFocus: FocusFacts {
    var role: String?
    var subrole: String? = nil
    var valueSettable = false
    var editableAncestor = false
    var selectedRange = false
    var replacesText = false
    var inWebArea = false
    var childCount = 0
    var protected = false
    var chromium = false
}

/// The decision made when a recording ends
struct FocusDecision {
    enum Action: String {
        case paste            // in a text box: press ⌘V
        case blindPaste = "blind"   // can't tell, press ⌘V anyway
        case card             // show the result card
    }
    var action: Action
    var state: InputFocusState            // the last judgment
    var first: InputFocusState            // the first judgment (differs from state after waiting or reading again)
    var reason: String               // why: text / editable / terminal / control / web_page / opaque / no_focus / timeout…
    var role: String? = nil          // role of the focused element (for stats: which kinds of element are most often judged unknown)
    var fallback = "none"            // what was done when the first judgment couldn't tell: none / warm_wait (waited for the web tree) / recheck (read timed out, read again); +switched when judged again after an app switch
    var blind: String? = nil         // when unknown: allowed, or why no blind paste (files / canvas / remote / system / category / timeout);
                                     // with the focus in system UI it's system, whatever the judgment
    var waitMs: Int? = nil
    var appKind: String? = nil       // when unknown: what the app is built with (chromium / qt / flutter / java / uikit / native); the app name isn't recorded
    var category: String? = nil      // when unknown: App Store category (social-networking…); the app name isn't recorded
    /// Verified after pasting by "was the clipboard read": blind pastes, and body text recognized through the
    /// "replace text" interface (Word) — its text can't be read, so reading it back can't verify the paste
    var verifiesByRead: Bool { action == .blindPaste || (action == .paste && reason == "replace_text") }
    var otherApp: String? = nil      // when the focus is in another app's panel (a search field that doesn't activate its app, like Spotlight or Alfred), that app's name (the pill shows "Pasted into …")
    /// Which app was judged: the frontmost one, and the one holding the focus (the panel's app; nil when the focus
    /// can't be read). Before pressing ⌘V, check it's still the same (see PasteController.autoPaste):
    /// if the app changes between the decision and ⌘V, ⌘V goes to an app that was never
    /// judged — and gets pasted even if it's not a text box or pasting is denied there
    var frontPID: pid_t? = nil
    var focusPID: pid_t? = nil
    var moved = false                // the app changed after the decision, before ⌘V: switched to showing the card
    /// When unknown: who holds "secure input" (front / other / none, see InputFocus.secureInputHolder). Only recorded in diagnostics, not used to decide:
    /// 微信's chat input box turns it on (tested); whether it's off when the focus is on the chat history hasn't
    /// been tested — if so, it could tell whether the caret is in 微信's input box (its UI exposes nothing)
    var secureInput: String? = nil
    /// The focus is in a notification banner's "Reply" box (BlindPaste.isNotificationReply)
    var notificationReply = false

    /// Writes into this recording's diagnostics (.diag.json, anonymous stats). Only the decision and element types; no app name, window title or content
    func record(in diag: RecordingDiag) {
        diag.set("focus_state", state.rawValue)
        diag.set("focus_action", action.rawValue)
        diag.set("focus_reason", reason)
        if first != state { diag.set("focus_first", first.rawValue) }
        if let role { diag.set("focus_role", role) }
        if fallback != "none" { diag.set("focus_fallback", fallback) }
        if let blind { diag.set("focus_blind", blind) }
        if let waitMs { diag.set("focus_wait_ms", waitMs) }
        if let appKind { diag.set("focus_app_kind", appKind) }
        if let category { diag.set("focus_app_category", category) }
        if moved { diag.set("focus_moved", true) }
        if let secureInput { diag.set("focus_secure_input", secureInput) }
    }
}

enum InputFocus {
    /// Text input roles: a text box only if its value is settable (or it's inside an
    /// editable area); otherwise it's read-only text (chat history, code blocks, logs…)
    /// The parameterized interface for writing text (see FocusFacts.replacesText)
    static let replaceTextAttribute = Obf.s("Gv5DlBqtXuk85WmzESnFTj/eVYQCpQ==")  // AXReplaceRangeWithText
    /// Parameterized interfaces for reading text: real text elements (text fields, text areas) all
    /// report some of them; windows, apps, buttons and lists report none (tested on macOS 26.3)
    static let textReadAttributes: Set<String> = Set(Obf.list([
        "Gv5ChRioUe0f2HqPFyL1Qg==",  // AXStringForRange
        "Gv5QhR6zVugsw225JTjgTiXRR44Ig070LsI=",  // AXAttributedStringForRange
        "Gv5ChRioUe0f2HqJEzTmairEaoQIg070LsI=",  // AXStringForTextMarkerRange
        "Gv5DkASmWsw2xViyBSXmTiTY",  // AXRangeForPosition
    ]))

    /// The element is a run of writable text: its parameterized interfaces include "replace a range of text", and
    /// it also reports text-reading interfaces or has an insertion point / selection (selectedRange).
    /// "Replace a range of text" alone isn't enough: macOS 26 reports it for almost every element —
    /// the whole app, every window, a window's close button, Finder's lists all report it,
    /// and windows and apps report only that one (tested on 26.3). It used to be the only check, so a
    /// focus resting on a window or group counted as body text: ⌘V was pressed and "Pasted" shown
    /// (0.6.1 user report: the system alert window UserNotificationCenter held the focus, and the pill said "Pasted into UserNotificationCenter").
    /// Word's body text (AXLayoutArea in both print layout and draft) reports only "replace a range of text" and
    /// no text-reading interface, but it has a selection (tested on 26.3), so a selection counts too
    static func writableText(parameterized names: [String], selectedRange: Bool) -> Bool {
        names.contains(replaceTextAttribute) && (selectedRange || names.contains { textReadAttributes.contains($0) })
    }
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    /// Controls and content that are definitely not places to type (no need to look further up
    /// for a web page). Finder's file lists (list, column, icon views) are here too
    static let controlRoles: Set<String> = [
        "AXStaticText", "AXButton", "AXLink", "AXImage", "AXMenuItem", "AXMenuBarItem", "AXMenu", "AXMenuBar", "AXMenuButton",
        "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXRadioGroup", "AXTabGroup", "AXSlider", "AXIncrementor", "AXScrollBar",
        "AXDisclosureTriangle", "AXRow", "AXCell", "AXColumn", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXToolbar",
        "AXHeading", "AXProgressIndicator", "AXBusyIndicator", "AXValueIndicator", "AXLevelIndicator", "AXColorWell", "AXSplitter",
        "AXDockItem", "AXRuler", "AXHandle",
    ]
    /// Canvas: the layout of Keynote / Pages / Freeform and the shapes selected on it. ⌘V pastes text as a new text box
    static let canvasRoles: Set<String> = ["AXLayoutArea", "AXLayoutItem"]
    /// Just a "frame" that can't tell by itself whether the caret is in a text box: in apps that draw
    /// their own UI and expose no content, the focus often rests on a window, the app or a group
    static let opaqueRoles: Set<String> = [
        "AXWindow", "AXApplication", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXUnknown", "AXSheet", "AXDrawer", "AXPopover",
        "AXMatte", "AXGrowArea",
    ]
    /// The whole window, the whole app, forms, drawers, popovers: whatever they report ("value settable, has
    /// insertion point", "can replace text"), they're not body text (the two lenient rules below skip them).
    /// A second safeguard: "can replace text" already requires readable text (writableText); this excludes even windows like that
    static let frameRoles: Set<String> = ["AXWindow", "AXApplication", "AXSheet", "AXDrawer", "AXPopover", "AXMatte", "AXGrowArea"]

    /// One of three. terminal: the focus is in a terminal app (the whole screen of text is reported
    /// as one text area with a non-settable value, but pasting into it works, tested).
    /// Checked in order, each fact read only when needed (every read is a cross-process call)
    static func classify(_ f: FocusFacts, terminal: Bool) -> (state: InputFocusState, reason: String) {
        // Password fields (native NSSecureTextField, a web <input type=password>: both have the AXSecureTextField subrole; or marked "protected content"):
        // don't paste. They used to count as text boxes and got ⌘V, admin password boxes (SecurityAgent) included. Checked first, terminals included
        if AX.isSecure(role: f.role, subrole: f.subrole) || f.protected { return (.notInput, "secure") }
        if terminal { return (.input, "terminal") }
        guard let role = f.role, !role.isEmpty else { return (.unknown, "no_role") }
        if textRoles.contains(role) {
            // Read-only text areas don't count: it used to check only the type, so a focus resting on a read-only area of the
            // Claude desktop app counted as a text box, got ⌘V and "Pasted", but nothing was pasted (user report)
            if f.valueSettable || f.editableAncestor { return (.input, "text") }
            return (.notInput, "read_only")
        }
        if f.editableAncestor { return (.input, "editable") }
        if controlRoles.contains(role) { return (.notInput, "control") }
        // The focus is the web page itself: with content, it's a page where no text box was clicked; empty,
        // the web accessibility tree isn't built yet (the new ChatGPT before its switch is on)
        if role == "AXWebArea" { return f.childCount > 0 ? (.notInput, "web_page") : (.unknown, "web_empty") }
        // Other elements on a web page never count: Chrome reports "value settable, has selection" for almost every element (tested: even toolbar buttons),
        // and the lenient rule below would count the whole page as a text box — a test user
        // recorded on a page with no text box and got "Pasted" with nothing pasted.
        // These elements only exist once the web tree is built, so without an editable ancestor it really isn't in a text box
        if f.inWebArea { return (.notInput, "web_page") }
        // "Frames" like windows and apps: the next two rules don't apply (can't tell; refined by whether the UI is readable, see refine)
        if frameRoles.contains(role) { return (.unknown, "opaque") }
        // Text controls a native app draws itself: a settable text value and an insertion point count too.
        // Not outside a Chromium / Electron web area (this rule and the next skip them): the outermost group
        // of the window reports "value settable, has selection" and the text-reading interfaces too
        // (tested: Chrome, Claude, Slack, QQ); a focus resting there means the web tree isn't built yet and
        // nothing was clicked; their own UI's text boxes have text field roles and were recognized above
        if f.valueSettable, f.selectedRange, !f.chromium { return (.input, "custom_text") }
        // Text can be written through the "replace a range of text" interface and read too (Word's
        // document body: roles like group or layout area, once judged "can't tell" / canvas).
        // Web pages were excluded above (Chrome reports this kind of interface for almost
        // every element). Willow recognizes the Word / OneNote body this way too.
        // Reporting only "replace a range of text" doesn't count (writableText): macOS 26 reports it for
        // windows, apps and buttons, and a focus resting on a window used to end up here and get ⌘V
        if f.replacesText, !f.chromium { return (.input, "replace_text") }
        if canvasRoles.contains(role) { return (.notInput, "canvas") }
        if opaqueRoles.contains(role) { return (.unknown, "opaque") }
        // Other controls with a clear role (date, color, ones added later): visible, and not a place to type
        return (.notInput, "other")
    }

    /// The focus is only a window / the app, or there's no focused element: check
    /// whether this app's UI is readable (exposesContent, read only when needed).
    /// In readable apps (controls and text in the window; web content in Electron) the
    /// focus is the text box when the caret is in one, so here no control is focused
    /// (in System Settings the focus is the window when the search field isn't clicked) → definitely not; only unreadable apps (微信,
    /// Electron / QQ whose web tree didn't get built: just traffic lights and a few empty group layers) are truly "can't tell".
    /// A focus resting on a particular group / split group (Word's document area is like that)
    /// doesn't fall under this: a specific view holds the focus, it just doesn't say what it is
    static func refine(_ r: (state: InputFocusState, reason: String), role: String?,
                       exposesContent: () -> Bool) -> (state: InputFocusState, reason: String) {
        guard r.state == .unknown, r.reason == "no_focus" || (r.reason == "opaque" && (role == "AXWindow" || role == "AXApplication")) else { return r }
        return exposesContent() ? (.notInput, "nothing_focused") : r
    }

    /// Decision → action. denial: when unknown, why this app doesn't get a blind paste (BlindPaste.denial), nil = it may.
    /// system: the focus is in system UI (login window, admin password box…, BlindPaste.isSystem) — no paste even into a visible text box; show the card
    static func action(for state: InputFocusState, denial: String?, system: Bool = false) -> FocusDecision.Action {
        if system { return .card }
        switch state {
        case .input: return .paste
        case .notInput: return .card
        case .unknown: return denial == nil ? .blindPaste : .card
        }
    }

    /// The decision at the end of recording: cross-process reads all happen in the background (the main thread
    /// only reads the frontmost app), and a first judgment of input returns right away without waiting.
    /// retry: if the user switched apps meanwhile, judge once more by the app now frontmost (only once)
    @MainActor
    static func decide(retry: Bool = true) async -> FocusDecision {
        let own = ProcessInfo.processInfo.processIdentifier
        // No Accessibility permission: can't read the focus or press ⌘V
        guard AX.isTrusted else { return FocusDecision(action: .card, state: .unknown, first: .unknown, reason: "untrusted") }
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own else {
            return FocusDecision(action: .card, state: .notInput, first: .notInput, reason: "own")
        }
        var d = await Task.detached(priority: .userInitiated) { decide(front: front) }.value
        // The user switched apps while we were judging (most common while waiting for the web tree or
        // reading again; possible even when judged instantly): judge again by the app now frontmost.
        // It used to check only after waiting or reading again, so an instant judgment
        // still pressed ⌘V based on the old app's result, sending it to the new app
        if retry, let now = NSWorkspace.shared.frontmostApplication, now.processIdentifier != front.processIdentifier {
            d = await decide(retry: false)
            d.fallback += "+switched"
        }
        // "Secure input" isn't considered: 微信's own chat input box turns it on (tested), so blocking on it would mean never pasting into 微信 again.
        // Readable password fields are recognized by subrole (classify's secure); system authorization dialogs show the card through BlindPaste.system
        return d
    }

    /// Judges the focus in front (the frontmost app when recording ended) in the background. Blocks (up to about 3 s): not on the main thread
    static func decide(front: NSRunningApplication) -> FocusDecision {
        let pid = front.processIdentifier, bundleID = front.bundleIdentifier
        let t0 = CACurrentMediaTime()
        // About to paste: the AXEnhancedUserInterface turned on for the paste target stays on for about 60 s from
        // now (with slow transcription, the one scheduled at the end of recording may be nearly due);
        // other apps' is turned off now, and later as soon as the app isn't frontmost (not while recording or transcribing, see WebAXSession)
        WebAXSession.shared.armAfterPaste()
        var probe = AX.focusProbe(frontPID: pid, bundleID: bundleID)
        let first = probe.state
        var fallback = "none"
        if probe.state != .input {
            // Can't tell: first try to make it readable — turn on the web accessibility tree (two switches, see
            // AX.enableWebAccessibility; most likely already on since recording started, and what's on isn't turned on again).
            // It's the paste target: AXEnhancedUserInterface may be used if AXManualAccessibility isn't
            // supported (while recording only the first was allowed, so this is another try).
            // enable cancels the pending "turn back off in a while", so schedule it again right away
            if probe.state == .unknown, probe.pid == nil || probe.pid == pid {
                WebAXSession.shared.enable(pid, allowEUI: true)
                WebAXSession.shared.restoreLater()
            }
            if WebAXSession.shared.isWarming(pid) {
                // The web tree was turned on only for this recording and isn't built yet (with very
                // short recordings; the new ChatGPT takes 2~3 s): what's read now doesn't count,
                // so read again every 0.2 s and paste as soon as a text box shows up; after the warm-up (at most 3 more seconds) go with the last read
                fallback = "warm_wait"
                _ = WebAXSession.shared.waitWhileWarming(pid) {
                    guard front.isActive else { return nil }   // stop waiting if the app changed (NSRunningApplication may be read off the main thread)
                    probe = AX.focusProbe(frontPID: pid, bundleID: bundleID)
                    return probe.state == .input
                }
            } else if probe.reason == "timeout" {
                // Read timed out (the app is busy): read once more a bit later. Other kinds of "can't tell" (UI
                // exposes nothing, focus is only a window) won't change on a reread, so don't wait for nothing
                fallback = "recheck"
                Thread.sleep(forTimeInterval: 0.15)
                if front.isActive { probe = AX.focusProbe(frontPID: pid, bundleID: bundleID) }
            }
        }
        var d = FocusDecision(action: .card, state: probe.state, first: first, reason: probe.reason, role: probe.role, fallback: fallback)
        d.frontPID = pid
        d.focusPID = probe.pid
        if fallback != "none" { d.waitMs = Int((CACurrentMediaTime() - t0) * 1000) }
        // The focus is in another app's panel: ⌘V goes to that app, so judge by it and write its name.
        // A web app installed by Chrome (com.google.Chrome.app.<id>) has its windows owned
        // by the Chrome process, but the name written is still the web app's own
        let owner = probe.pid.flatMap { $0 == pid ? nil : NSRunningApplication(processIdentifier: $0) }
        if let owner, let ownerID = owner.bundleIdentifier, !(bundleID ?? "").hasPrefix(ownerID + ".app.") { d.otherApp = owner.localizedName }
        // The focus is in system UI (admin password box SecurityAgent, login window…): show the card whatever the judgment.
        // This list used to be checked only for "can't tell", so with the focus in
        // SecurityAgent's input box (a panel, see AX.focusProbe) ⌘V was pressed anyway.
        // Exception: the small input box that a notification banner's "Reply" opens (Notification Center process, a
        // readable, editable text field) gets pasted into as usual
        // (a 微信 (WeChat) message came in, "Reply" was clicked, and after talking the card showed;
        // the whole Notification Center used to be in this list). A focus resting on the notification or alert window itself still gets the card.
        // Doesn't apply while the notification process holds secure input (a password field or the like)
        let focusApp = owner ?? front
        let reply = BlindPaste.isNotificationReply(bundleID: focusApp.bundleIdentifier, state: probe.state, reason: probe.reason,
                                                   secureHeld: secureInputHolder(front: focusApp.processIdentifier) == "front")
        if reply {
            // The pill first says "Pasted into notification reply" (not "Notification Center"); which app the banner belongs
            // to is read after ⌘V, and if found it becomes "Pasted into 微信 notification reply" (see AppDelegate)
            d.otherApp = L.t("paste.notifReply")
            d.notificationReply = true
        }
        if BlindPaste.isSystem(bundleID: focusApp.bundleIdentifier), !reply {
            d.blind = "system"
            d.action = action(for: probe.state, denial: "system", system: true)
            return d
        }
        if probe.state == .unknown {
            let app = owner ?? front
            let traits = AppTraits(app)
            d.appKind = traits.kind
            d.category = traits.category
            // No blind paste either when the reread still timed out: the app is hung, ⌘V would queue
            // up, and there's no telling when it recovers or where the text would land
            let denial = probe.reason == "timeout" ? "timeout" : BlindPaste.denial(bundleID: app.bundleIdentifier, category: traits.categoryType)
            d.blind = denial ?? "allowed"
            d.action = action(for: .unknown, denial: denial)
            d.secureInput = secureInputHolder(front: app.processIdentifier)
        } else if probe.reason == "replace_text" {
            // Text can be written through the "replace a range of text" interface, but it may not be body
            // text: Excel's cells and Keynote's text box shapes may report this interface too,
            // and ⌘V would overwrite the cell or paste a new text box — these apps don't get a
            // paste when it can't tell (BlindPaste), and don't get one here either
            let app = owner ?? front
            let denial = BlindPaste.denial(bundleID: app.bundleIdentifier, category: AppTraits(app).categoryType)
            d.blind = denial ?? "allowed"
            d.action = denial == nil ? .paste : .card
        } else {
            d.action = action(for: probe.state, denial: nil)
        }
        return d
    }

    /// Which app the notification banner belongs to (only to write "Pasted into 微信 notification reply" on the
    /// pill): read after ⌘V, in parallel with the paste (AppDelegate), so it doesn't hold the paste up.
    /// Looks only at the first segment or two of the banner: the first segment of the descriptions / titles a few levels
    /// up ("微信" in "微信, 张三, …"), the banner's first two lines of static text (the app name, the title line);
    /// words like "信息" (Messages) or "邮件" (Mail) mentioned in the body are ignored. At most budget seconds in total, at most
    /// 0.05 s per read, and it stops at the first failed or timed-out read (no waiting when Notification Center hangs).
    /// Read only to compare names on this Mac; not recorded, not sent
    static func notificationSourceApp(_ focus: AXUIElement, budget: Double = 0.1) -> String? {
        let deadline = CFAbsoluteTimeGetCurrent() + budget
        var stopped = false
        func attr(_ e: AXUIElement, _ n: String) -> CFTypeRef? {
            guard !stopped else { return nil }
            guard CFAbsoluteTimeGetCurrent() < deadline else { stopped = true; return nil }
            AXUIElementSetMessagingTimeout(e, 0.05)
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(e, n as CFString, &v)
            if err == .success { return v }
            if err != .noValue && err != .attributeUnsupported { stopped = true }   // timed out or failed: stop reading
            return nil
        }
        var heads: [String] = []
        var top = focus
        var node: AXUIElement? = focus
        for _ in 0..<6 {
            guard let e = node, !stopped else { break }
            if !CFEqual(e, focus) {
                for n in [kAXDescriptionAttribute, kAXTitleAttribute] { if let s = attr(e, n as String) as? String { heads.append(headSegment(s)) } }
                top = e
            }
            if (attr(e, kAXRoleAttribute) as? String) == "AXWindow" { break }
            node = attr(e, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        // The banner's first two lines of static text, looking at 30 elements at most
        var lines: [String] = []
        var queue = [top], seen = 0
        while !queue.isEmpty, seen < 30, lines.count < 2, !stopped {
            let e = queue.removeFirst(); seen += 1
            if CFEqual(e, focus) { continue }   // the reply box holds the user's own text
            if (attr(e, kAXRoleAttribute) as? String) == "AXStaticText", let s = attr(e, kAXValueAttribute) as? String { lines.append(headSegment(s)) }
            queue += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != own }.compactMap(\.localizedName)
        return matchSourceApp(texts: (heads + lines).filter { !$0.isEmpty }, apps: apps)
    }

    /// The head of a text: up to the first comma or line break ("WeChat, 张三, 晚上吃饭吗" → "WeChat")
    static func headSegment(_ s: String) -> String {
        String(s.split(whereSeparator: { ",，、\n".contains($0) }).first ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// Same (for the self-check): in the order read, the first segment that contains some app's name; within one
    /// segment the earliest match wins, and if equally early the longer name ("QQ音乐" isn't taken as "QQ").
    /// Single-character names don't count
    static func matchSourceApp(texts: [String], apps: [String]) -> String? {
        let names = Set(apps.filter { $0.count >= 2 })
        for t in texts {
            let hits = names.compactMap { n in t.range(of: n).map { (n, t.distance(from: t.startIndex, to: $0.lowerBound)) } }
            if let best = hits.min(by: { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.count > $1.0.count }) { return best.0 }
        }
        return nil
    }

    /// Who holds "secure input" (Secure Event Input: while a password field or 微信's chat input box has it on, other programs don't get keystrokes):
    /// "front" (the app being judged), "other" (another process), "none". Reads the
    /// current login session's info (doesn't ask the app, fast); for diagnostics
    static func secureInputHolder(front: pid_t) -> String {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return secureInputHolder(pid: (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, front: front)
    }
    static func secureInputHolder(pid: pid_t?, front: pid_t) -> String {
        guard let pid, pid > 0 else { return "none" }
        return pid == front ? "front" : "other"
    }

    // MARK: - Self-check

    /// Self-check (--focus-decision-check): fake focused elements in, one of the three states out;
    /// the blind-paste rules; the ChatGPT recognition rules. Returns true if all pass
    static func selfCheck() -> Bool {
        var failed = false
        func check(_ what: String, _ f: FakeFocus, terminal: Bool = false, _ want: InputFocusState, _ reason: String? = nil) {
            let got = classify(f, terminal: terminal)
            let ok = got.state == want && (reason == nil || got.reason == reason)
            print(ok ? "✓" : "✗", what, "→", got.state.rawValue, got.reason)
            if !ok { failed = true }
        }
        // In a text box
        check("文本编辑的正文（AXTextArea，值能改）", FakeFocus(role: "AXTextArea", valueSettable: true, selectedRange: true), .input, "text")
        check("搜索框", FakeFocus(role: "AXSearchField", valueSettable: true), .input, "text")
        check("网页里的输入框（值不能改，但在可编辑区域里）", FakeFocus(role: "AXTextArea", editableAncestor: true, inWebArea: true), .input, "text")
        check("ChatGPT 网页版 / 新版的输入框里的一段字（contenteditable 里的文字）",
              FakeFocus(role: "AXStaticText", editableAncestor: true, inWebArea: true), .input, "editable")
        check("可编辑区域里的分组", FakeFocus(role: "AXGroup", editableAncestor: true, inWebArea: true, childCount: 3), .input, "editable")
        check("终端（整屏文字，值不能改）", FakeFocus(role: "AXTextArea"), terminal: true, .input, "terminal")
        check("原生 App 自己画的文字控件（值能改、有插入点）", FakeFocus(role: "AXGroup", valueSettable: true, selectedRange: true, childCount: 2),
              .input, "custom_text")
        check("Word 的文档正文（分组，能用“替换一段文字”的接口写字）", FakeFocus(role: "AXSplitGroup", replacesText: true, childCount: 3), .input, "replace_text")
        check("能写字的版面区域（以前当成画布）", FakeFocus(role: "AXLayoutArea", replacesText: true), .input, "replace_text")
        check("网页里报能替换文字的按钮（Chrome）：还是不算", FakeFocus(role: "AXButton", replacesText: true, inWebArea: true), .notInput, "control")
        check("网页里报能替换文字的普通元素：还是不算", FakeFocus(role: "AXGroup", replacesText: true, inWebArea: true, childCount: 2), .notInput, "web_page")
        // Definitely not
        check("Claude 桌面版的只读区域（AXTextArea，值不能改）", FakeFocus(role: "AXTextArea", inWebArea: true), .notInput, "read_only")
        check("原生只读文本框", FakeFocus(role: "AXTextField"), .notInput, "read_only")
        check("按钮", FakeFocus(role: "AXButton"), .notInput, "control")
        check("网页里的按钮（Chrome 报值能改、有选区）", FakeFocus(role: "AXButton", valueSettable: true, selectedRange: true, inWebArea: true),
              .notInput, "control")
        check("静态文字", FakeFocus(role: "AXStaticText"), .notInput, "control")
        check("Finder 列表视图（AXOutline）", FakeFocus(role: "AXOutline", childCount: 20), .notInput, "control")
        check("Finder 分栏视图（AXBrowser）", FakeFocus(role: "AXBrowser", childCount: 3), .notInput, "control")
        check("Finder 图标视图（AXList）", FakeFocus(role: "AXList", childCount: 30), .notInput, "control")
        check("表格里选中的格子", FakeFocus(role: "AXCell", valueSettable: true), .notInput, "control")
        check("一张网页（焦点在网页本身，有内容）", FakeFocus(role: "AXWebArea", childCount: 12), .notInput, "web_page")
        check("网页里可聚焦的 div（Chrome 报值能改、有选区）",
              FakeFocus(role: "AXGroup", valueSettable: true, selectedRange: true, inWebArea: true, childCount: 4), .notInput, "web_page")
        check("Keynote 的版面（画布）", FakeFocus(role: "AXLayoutArea", childCount: 5), .notInput, "canvas")
        check("画布上选中的图形", FakeFocus(role: "AXLayoutItem"), .notInput, "canvas")
        check("没见过的角色（日期选择器之类）", FakeFocus(role: "AXDateField"), .notInput, "other")
        // Password fields: no paste
        check("密码框（NSSecureTextField：文本框，子角色 AXSecureTextField，值能改）",
              FakeFocus(role: "AXTextField", subrole: "AXSecureTextField", valueSettable: true, selectedRange: true), .notInput, "secure")
        check("网页里的 <input type=password>（在可编辑区域里也不算）",
              FakeFocus(role: "AXTextField", subrole: "AXSecureTextField", editableAncestor: true, inWebArea: true), .notInput, "secure")
        check("角色就是 AXSecureTextField", FakeFocus(role: "AXSecureTextField", valueSettable: true), .notInput, "secure")
        check("标了“受保护内容”的文本区", FakeFocus(role: "AXTextArea", valueSettable: true, protected: true), .notInput, "secure")
        check("终端里的密码框：先看密码框", FakeFocus(role: "AXTextField", subrole: "AXSecureTextField"), terminal: true, .notInput, "secure")
        check("搜索框（子角色不是密码框）：照样是输入框", FakeFocus(role: "AXTextField", subrole: "AXSearchField", valueSettable: true), .input, "text")
        // Can't tell
        check("读不到角色（元素没了、超时）", FakeFocus(role: nil), .unknown, "no_role")
        check("焦点只是窗口（自己画界面的 App）", FakeFocus(role: "AXWindow", childCount: 3), .unknown, "opaque")
        check("焦点是整个 App", FakeFocus(role: "AXApplication"), .unknown, "opaque")
        check("空分组（Flutter / 游戏这类自己画的视图）", FakeFocus(role: "AXGroup"), .unknown, "opaque")
        check("原生 App 里的分组（不在网页里）", FakeFocus(role: "AXGroup", childCount: 4), .unknown, "opaque")
        check("滚动区（不在网页里）", FakeFocus(role: "AXScrollArea", childCount: 1), .unknown, "opaque")
        check("空的网页区域（网页辅助功能树还没建好，新版 ChatGPT 没打开开关时）", FakeFocus(role: "AXWebArea"), .unknown, "web_empty")
        // Windows and apps reporting "can replace text" / "value settable, has insertion point": not body
        // text (0.6.1 user report: a system alert window was taken for a text box and pasted into).
        // First the "can replace text" as read: the parameterized interfaces various elements actually report on macOS 26.3
        let r = "AXReplaceRangeWithText"
        let lists: [(String, [String], Bool, Bool)] = [
            ("整个 App（只报替换）", [r], false, false),
            ("窗口、提醒窗口、对话框（只报替换，没有选区）", [r], false, false),
            ("Finder 的列表（替换 + 按行列取格子）", ["AXCellForColumnAndRow", r], false, false),
            ("什么都不报", [], false, false),
            ("只能读、不能替换的静态文字", ["AXStringForRange", "AXBoundsForRange"], false, false),
            ("信息的输入框（文本框）", ["AXAttributedStringForRange", "AXBoundsForRange", "AXRangeForLine", r, "AXStringForRange"], true, true),
            ("便笺的正文（文本区）", ["AXAttributedStringForRange", "AXRangeForPosition", r, "AXStringForRange"], true, true),
            ("飞书的输入框（还带文字标记）", ["AXStringForTextMarkerRange", "AXTextMarkerForPosition", r, "AXStringForRange"], true, true),
            ("只有文字标记的正文", ["AXStringForTextMarkerRange", r], false, true),
            // Word (tested on 26.3, Word 16.x): the body is a layout area in both print layout and draft, reports only replace, has a selection
            ("Word 正文（打印版式、草稿：只报替换，有选区）", [r], true, true),
            // Pages body: the focus is a scroll area reporting only replace and "scroll to show
            // descendant", no selection (the body isn't exposed as a text element)
            ("Pages 正文（焦点是滚动区）", [r, "AXScrollToShowDescendant"], false, false),
            // OneNote: the focus is on the section list (outline); the page itself is AXUnknown and reports only replace
            ("OneNote 的分区列表", ["AXCellForColumnAndRow", r], false, false),
            ("OneNote 的页面（AXUnknown，只报替换）", [r], false, false),
            // The outermost group of a Chromium / Electron window: has both replace and text-reading interfaces (chromium is checked separately, see classify)
            ("Chrome / Claude / Slack / QQ 窗口最外层的分组",
             ["AXAttributedStringForRange", "AXAttributedStringForTextMarkerRange", "AXLineForIndex", r, "AXStringForRange", "AXStyleRangeForIndex"], true, true),
        ]
        for (what, names, selected, want) in lists {
            let got = writableText(parameterized: names, selectedRange: selected)
            print(got == want ? "✓" : "✗", "能写的文字：\(what)", "→", got)
            if got != want { failed = true }
        }
        // Various foci that aren't body text (on macOS 26 they all report replace; replacesText reads as false):
        check("提醒窗口 / 对话框（焦点是窗口）", FakeFocus(role: "AXWindow", childCount: 3), .unknown, "opaque")
        check("表单（AXSheet）", FakeFocus(role: "AXSheet", childCount: 4), .unknown, "opaque")
        check("菜单", FakeFocus(role: "AXMenu", childCount: 8), .notInput, "control")
        check("菜单项", FakeFocus(role: "AXMenuItem"), .notInput, "control")
        check("程序坞的图标", FakeFocus(role: "AXDockItem"), .notInput, "control")
        check("程序坞（列表）", FakeFocus(role: "AXList", childCount: 20), .notInput, "control")
        check("Spotlight 的搜索框：照样是输入框", FakeFocus(role: "AXTextField", valueSettable: true, selectedRange: true, replacesText: true), .input, "text")
        check("全屏视频（焦点是窗口）", FakeFocus(role: "AXWindow", childCount: 1), .unknown, "opaque")
        check("全屏视频的播放区域（空分组）", FakeFocus(role: "AXGroup"), .unknown, "opaque")
        check("游戏（自己画的视图，角色 AXUnknown）", FakeFocus(role: "AXUnknown"), .unknown, "opaque")
        check("画布（Keynote 的版面）：还是画布，不是正文", FakeFocus(role: "AXLayoutArea", childCount: 5), .notInput, "canvas")
        check("没见过的角色（日期选择器）：还是“别的控件”", FakeFocus(role: "AXDateField"), .notInput, "other")
        // The bodies and pages tested (26.3): Word gets pasted into as before; for Pages and OneNote body text it can't
        // tell (they're not on the no-blind-paste list, so ⌘V is pressed as usual and checked after pasting)
        check("Word 正文（版面区域，只报替换、有选区）", FakeFocus(role: "AXLayoutArea", selectedRange: true, replacesText: true, childCount: 3), .input, "replace_text")
        check("Pages 正文（焦点是滚动区）", FakeFocus(role: "AXScrollArea", childCount: 1), .unknown, "opaque")
        check("OneNote 的页面（AXUnknown）", FakeFocus(role: "AXUnknown"), .unknown, "opaque")
        check("OneNote 的分区列表（大纲）", FakeFocus(role: "AXOutline", childCount: 6), .notInput, "control")
        // Outside a Chromium / Electron web area: the window's outermost group isn't a text box (web tree not built yet, nothing clicked)
        check("Chrome / Electron 窗口最外层的分组（值能改、有选区、能替换文字）",
              FakeFocus(role: "AXGroup", valueSettable: true, selectedRange: true, replacesText: true, childCount: 1, chromium: true), .unknown, "opaque")
        check("Chromium App 里的输入框（文本框角色）：照样是输入框",
              FakeFocus(role: "AXTextField", valueSettable: true, selectedRange: true, replacesText: true, chromium: true), .input, "text")
        check("Chromium 网页里的输入框：照样是输入框",
              FakeFocus(role: "AXTextArea", editableAncestor: true, replacesText: true, inWebArea: true, chromium: true), .input, "text")
        // Second safeguard: even when it reads as "can replace text", "frames" like windows and apps don't count
        check("系统提醒窗口（焦点是窗口，报能替换文字）：不算输入框", FakeFocus(role: "AXWindow", replacesText: true, childCount: 3), .unknown, "opaque")
        check("窗口报值能改、有插入点：不算输入框", FakeFocus(role: "AXWindow", valueSettable: true, selectedRange: true, childCount: 2), .unknown, "opaque")
        check("整个 App 报能替换文字：不算输入框", FakeFocus(role: "AXApplication", replacesText: true), .unknown, "opaque")
        check("表单（AXSheet）报能替换文字：不算输入框", FakeFocus(role: "AXSheet", replacesText: true, childCount: 4), .unknown, "opaque")
        check("弹出框报值能改、有插入点：不算输入框", FakeFocus(role: "AXPopover", valueSettable: true, selectedRange: true), .unknown, "opaque")

        // Focus is only a window / no focused element: whether the app's UI is readable
        let refines: [(String, (state: InputFocusState, reason: String), String?, Bool, InputFocusState, String)] = [
            ("系统设置没点中任何控件（焦点是窗口，界面读得到）", (.unknown, "opaque"), "AXWindow", true, .notInput, "nothing_focused"),
            ("微信（没有焦点元素，窗口里只有红绿灯）", (.unknown, "no_focus"), nil, false, .unknown, "no_focus"),
            ("网页树没建起来的 Electron（焦点是窗口，没有网页内容）", (.unknown, "opaque"), "AXWindow", false, .unknown, "opaque"),
            ("界面读得到的 App 没有焦点元素", (.unknown, "no_focus"), nil, true, .notInput, "nothing_focused"),
            ("Word 的文档区（焦点是分栏，界面别处读得到）：不看界面，照样看不出来", (.unknown, "opaque"), "AXSplitGroup", true, .unknown, "opaque"),
            ("读超时：不看界面", (.unknown, "timeout"), nil, true, .unknown, "timeout"),
            ("已经判成输入框的：不看界面", (.input, "text"), "AXTextArea", true, .input, "text"),
        ]
        for (what, r, role, content, want, reason) in refines {
            var asked = false
            let got = refine(r, role: role) { asked = true; return content }
            let ok = got.state == want && got.reason == reason && (asked == (r.reason == "no_focus" || role == "AXWindow"))
            print(ok ? "✓" : "✗", what, "→", got.state.rawValue, got.reason, asked ? "（看了界面）" : "")
            if !ok { failed = true }
        }

        // What to do
        let actions: [(InputFocusState, String?, Bool, FocusDecision.Action)] = [
            (.input, nil, false, .paste), (.input, "files", false, .paste),          // paste when in a text box, the rename field in Finder too
            (.notInput, nil, false, .card), (.unknown, nil, false, .blindPaste), (.unknown, "files", false, .card), (.unknown, "canvas", false, .card),
            (.input, "system", true, .card), (.unknown, "system", true, .card),   // system UI (admin password box): no paste even into a visible text box
        ]
        for (state, denial, system, want) in actions {
            let got = action(for: state, denial: denial, system: system)
            let ok = got == want
            print(ok ? "✓" : "✗", "动作：\(state.rawValue) + \(denial ?? "可以闭眼贴")\(system ? "（系统界面）" : "")", "→", got.rawValue)
            if !ok { failed = true }
        }

        // Blind paste: which apps can't have it
        let apps: [(String?, String?, String?, String)] = [
            ("com.tencent.xinWeChat", "public.app-category.social-networking", nil, "微信（界面不暴露，以前单独写死“总是粘贴”，现在按通用规则）"),
            ("com.openai.codex", "public.app-category.developer-tools", nil, "新版 ChatGPT"),
            ("com.openai.chatgpt.next", nil, nil, "以后改了 bundle ID 的 ChatGPT"),
            ("com.example.SomeChat", "public.app-category.productivity", nil, "没见过的 App"),
            (nil, nil, nil, "没有 bundle ID 的 App"),
            ("com.apple.finder", nil, "files", "Finder（剪贴板里可能带截图文件，⌘V 会放进文件夹）"),
            ("com.binarynights.ForkLift", "public.app-category.utilities", "files", "ForkLift"),
            ("com.panic.Transmit", nil, "files", "Transmit（传文件）"),
            ("com.figma.Desktop", "public.app-category.graphics-design", "canvas", "Figma"),
            ("com.adobe.Photoshop", nil, "canvas", "Photoshop（com.adobe. 开头的都算）"),
            ("com.bohemiancoding.sketch3", nil, "canvas", "Sketch"),
            ("com.apple.iWork.Keynote", "public.app-category.productivity", "canvas", "Keynote（大小写不同也认）"),
            ("com.microsoft.Excel", "public.app-category.productivity", "canvas", "Excel（⌘V 会盖掉选中的格子）"),
            ("com.apple.Preview", nil, "canvas", "预览"),
            ("com.example.PaintPro", "public.app-category.graphics-design", "category", "没列出来的设计类 App（按分类）"),
            ("com.example.Cutter", "public.app-category.video", "category", "没列出来的剪辑类 App（按分类）"),
            ("com.microsoft.rdc.macos", nil, "remote", "远程桌面（字会原样打进另一台电脑）"),
            ("com.parallels.desktop.console", nil, "remote", "Parallels 虚拟机"),
            ("com.apple.loginwindow", nil, "system", "登录窗口"),
            ("org.virtualbox.app.VirtualBoxVM", nil, "remote", "VirtualBox 虚拟机窗口"),
            ("com.carriez.rustdesk", nil, "remote", "RustDesk"),
            ("tv.parsec.www", nil, "remote", "Parsec"),
            ("com.splashtop.business", nil, "remote", "Splashtop"),
            ("com.edovia.screens.mac", nil, "remote", "Screens"),
            ("com.lemonmojo.RoyalTSX.App", nil, "remote", "Royal TSX"),
            ("com.devolutions.remotedesktopmanager", nil, "remote", "Devolutions Remote Desktop Manager"),
            ("com.moonlight-stream.Moonlight", nil, "remote", "Moonlight"),
            ("com.example.SomeGame", "public.app-category.games", "games", "游戏（全屏时焦点常是窗口、看不出来）"),
            ("com.example.Racer", "public.app-category.racing-games", "games", "游戏的子分类（赛车）"),
            ("com.example.Words", "public.app-category.word-games", "games", "游戏的子分类（文字游戏）"),
            ("com.example.Studio", "public.app-category.developer-tools", nil, "开发工具：照样可以"),
        ]
        for (id, category, want, what) in apps {
            let got = BlindPaste.denial(bundleID: id, category: category)
            let ok = got == want
            print(ok ? "✓" : "✗", "闭眼粘贴：\(what)", "→", got ?? "可以")
            if !ok { failed = true }
        }

        // System UI: with the focus here, no paste even into a visible text box
        let systemUI: [(String?, Bool, String)] = [
            ("com.apple.SecurityAgent", true, "管理员密码框（SecurityAgent，大小写不同也认）"), ("com.apple.loginwindow", true, "登录窗口"),
            ("com.apple.Spotlight", false, "Spotlight（照样贴）"), ("com.apple.finder", false, "Finder"), (nil, false, "没有 bundle ID 的 App"),
            ("com.apple.UserNotificationCenter", true, "系统提醒窗口（UserNotificationCenter，0.6.1 用户反馈“已粘贴到”它）"),
            ("com.apple.notificationcenterui", true, "通知中心、通知横幅"), ("com.apple.controlcenter", true, "控制中心"),
            ("com.apple.dock", true, "程序坞"), ("com.apple.systemuiserver", true, "菜单栏右边的系统图标"),
            ("com.apple.WindowManager", true, "台前调度、桌面小组件"),
        ]
        for (id, want, what) in systemUI {
            let got = BlindPaste.isSystem(bundleID: id)
            let ok = got == want
            print(ok ? "✓" : "✗", "系统界面：\(what)", "→", got)
            if !ok { failed = true }
        }

        // A notification banner's "Reply" box (local diagnostics 7shz, 2026-12-01: the focus was an editable
        // AXTextArea in the Notification Center process, judged input, yet the card showed because it's system UI)
        let replies: [(String?, InputFocusState, String, Bool, Bool, String)] = [
            ("com.apple.notificationcenterui", .input, "text", false, true, "通知横幅里点“回复”出来的输入框：照常贴"),
            ("com.apple.NotificationCenterUI", .input, "text", false, true, "大小写不同也认"),
            ("com.apple.notificationcenterui", .input, "text", true, false, "安全输入正被通知进程开着：不贴"),
            ("com.apple.UserNotificationCenter", .input, "text", false, false, "旧式提醒窗口（CFUserNotification）：照旧弹卡片"),
            ("com.apple.UserNotificationCenter", .input, "replace_text", false, false, "提醒窗口报“能替换文字”（0.6.1 那次）：照旧弹卡片"),
            ("com.apple.notificationcenterui", .unknown, "opaque", false, false, "焦点停在通知窗口本身：照旧弹卡片"),
            ("com.apple.notificationcenterui", .notInput, "secure", false, false, "通知里的密码框：不贴"),
            ("com.apple.SecurityAgent", .input, "text", false, false, "管理员密码框所在的系统界面：照旧不贴"),
            ("com.apple.controlcenter", .input, "text", false, false, "控制中心：照旧不贴"),
        ]
        for (id, state, reason, secure, want, what) in replies {
            let got = BlindPaste.isNotificationReply(bundleID: id, state: state, reason: reason, secureHeld: secure)
            let ok = got == want
            print(ok ? "✓" : "✗", "通知回复：\(what)", "→", got)
            if !ok { failed = true }
        }
        // Which app the banner belongs to: the pill says "Pasted into 微信 notification reply"
        let sources: [([String], [String], String?, String)] = [
            (["微信", "张三", "晚上一起吃饭吗"], ["微信", "QQ", "Safari浏览器"], "微信", "横幅里第一行是 App 名"),
            ([headSegment("WeChat, 张三, 晚上一起吃饭吗")], ["WeChat", "Notes"], "WeChat", "说明里写着“App 名, 发件人, 内容”：只看第一段"),
            ([headSegment("张三, 用信息发我")], ["信息", "微信"], nil, "第一段之后（正文）提到的“信息”不算"),
            (["QQ音乐", "正在播放"], ["QQ", "QQ音乐"], "QQ音乐", "名字一个包含另一个：取长的"),
            (["Slack", "用 Notes 记一下"], ["Notes", "Slack"], "Slack", "按读到的先后：消息内容里提到的别的 App 不算"),
            (["某某", "一条消息"], ["微信"], nil, "认不出：写“已粘贴到 通知回复”"),
            (["X 说：好"], ["X"], nil, "一个字的名字不算"),
        ]
        for (texts, apps, want, what) in sources {
            let got = matchSourceApp(texts: texts, apps: apps)
            let ok = got == want
            print(ok ? "✓" : "✗", "通知来自哪个 App：\(what)", "→", got ?? "nil")
            if !ok { failed = true }
        }

        // Recognizing the ChatGPT desktop app: also when its bundle ID changed; the browser (ChatGPT Atlas) doesn't count
        let chatGPT: [(String, Bool)] = [
            ("com.openai.chat", true), ("com.openai.codex", true), ("com.openai.chatgpt", true), ("com.openai.chat.beta", true),
            ("com.openai.atlas", false), ("com.openai", false), (ToneTarget.claudeDesktop, false), ("com.google.Chrome", false),
        ]
        for (id, want) in chatGPT {
            let got = Clipboard.chatGPTApps.contains(id)
            let ok = got == want
            print(ok ? "✓" : "✗", "ChatGPT 桌面版：\(id)", "→", got)
            if !ok { failed = true }
        }

        // ChatGPT's Chat / Work mode: what a single control in the window indicates (a checked Chat stops the search right away)
        let marks: [(String, String, Bool, AX.ChatGPTModeMark?, String)] = [
            ("AXPopUpButton", "Switch mode, current mode: Codex", false, .work, "模式切换显示 Codex"),
            ("AXPopUpButton", "Switch mode, current mode: ChatGPT", false, nil, "模式切换显示 ChatGPT"),
            ("AXButton", "Codex project", false, nil, "项目名里带 Codex 的普通按钮"),
            ("AXCheckBox", "Work", true, .work, "选中的 Work"),
            ("AXCheckBox", "Chat", true, .chat, "选中的 Chat"),
            ("AXCheckBox", "Chat", false, nil, "没选中的 Chat"),
            ("AXPopUpButton", "Choose project", false, .workHint, "Work 模式专属的下拉菜单"),
        ]
        for (role, title, checked, want, what) in marks {
            let got = AX.chatGPTModeMark(role: role, title: title, checked: checked)
            let ok = got == want
            print(ok ? "✓" : "✗", "ChatGPT 模式：\(what)", "→", got.map { "\($0)" } ?? "说明不了")
            if !ok { failed = true }
        }
        // Elements not entered when looking for ChatGPT's mode: text and images are leaves (not counted), long lists (the
        // history on the left) and chat messages aren't entered, short lists are searched, the sidebar goes last
        let walks: [(String, String?, Int, AX.ChatGPTWalk, String)] = [
            ("AXStaticText", nil, 0, .leaf, "文字（叶子，不算数）"), ("AXImage", nil, 0, .leaf, "图片（叶子，不算数）"),
            ("AXList", nil, 40, .skip, "长列表（左边的历史）"), ("AXOutline", nil, 25, .skip, "长的大纲列表"),
            ("AXList", nil, 2, .look, "短列表（可能就是 Chat / Work 切换外面那一层）：照样找"),
            ("AXGroup", "AXDocumentArticle", 0, .skip, "对话里的一条消息"), ("AXGroup", "AXLandmarkNavigation", 0, .later, "侧边栏（导航）：最后找"),
            ("AXGroup", nil, 0, .look, "普通分组"), ("AXWebArea", nil, 0, .look, "新版整个界面的网页：往里找"), ("AXCheckBox", "AXSwitch", 0, .look, "开关"),
        ]
        for (role, subrole, children, want, what) in walks {
            var asked = false
            let got = AX.chatGPTWalk(role: role, subrole: subrole) { asked = true; return children }
            let ok = got == want && asked == (role == "AXList" || role == "AXOutline")   // only lists get asked for their item count
            print(ok ? "✓" : "✗", "ChatGPT 模式：\(what)", "→", got, asked ? "（问了几项）" : "")
            if !ok { failed = true }
        }
        // When no decisive control was found: a Work-specific control seen means Work; unfinished means unreadable
        // (not guessed as Chat from the placeholder); only after finishing does the placeholder decide
        let conclusions: [(Bool, Bool, String, Bool?, String)] = [
            (false, true, "ask chatgpt", nil, "没找完（到了上限），输入框是 Ask ChatGPT：读不出来"),
            (true, true, "", true, "没找完，但已经看到 Work 专属控件：Work"),
            (true, false, "ask chatgpt", true, "找完了，有 Work 专属控件、没有选中的 Chat：Work"),
            (false, false, "ask chatgpt", false, "找完了什么都没有，输入框是 Ask ChatGPT：Chat"),
            (false, false, "", nil, "找完了什么都没有，也没有提示文字：读不出来"),
        ]
        for (workMark, exhausted, hint, want, what) in conclusions {
            let got = AX.chatGPTConclusion(workMark: workMark, exhausted: exhausted, hint: hint)
            let ok = got.work == want
            print(ok ? "✓" : "✗", "ChatGPT 模式：\(what)", "→", got.work.map { "\($0)" } ?? "nil", got.reason)
            if !ok { failed = true }
        }

        // Web accessibility tree: whether to turn it on (again). EUI only for the paste target; apps only
        // allowed Manual before, with nothing turned on, get another try once they're the paste target
        let enables: [(Bool?, Bool, Bool, Bool, String)] = [
            (nil, false, false, true, "没处理过：打开"),
            (false, false, false, false, "只许 Manual 处理过：不重复"),
            (false, true, false, true, "只许 Manual、什么都没打开，成了粘贴目标：许用 EUI 再试一次"),
            (false, true, true, false, "只许 Manual、已经打开了 Manual：不用 EUI"),
            (true, true, false, false, "许用 EUI 处理过：不重复"),
            (true, false, false, false, "许用 EUI 处理过，这次只许 Manual：不动"),
        ]
        for (before, allowEUI, on, want, what) in enables {
            let got = WebAXSession.needsEnable(handled: before, allowEUI: allowEUI, turnedOn: on)
            let ok = got == want
            print(ok ? "✓" : "✗", "网页树：\(what)", "→", got)
            if !ok { failed = true }
        }
        // Turning off after a crash: still the same launch as when noted
        let t = Date().timeIntervalSince1970
        let launches: [(Date?, Double?, Bool, String)] = [
            (Date(timeIntervalSince1970: t), t + 0.2, true, "启动时间对得上"), (Date(timeIntervalSince1970: t + 30), t, false, "重新启动过（pid 一样也不关）"),
            (nil, nil, true, "两边都读不到启动时间（只看 bundle ID）"), (Date(timeIntervalSince1970: t), nil, false, "只有一边读得到"),
        ]
        for (now, saved, want, what) in launches {
            let got = WebAXSession.sameLaunch(now, saved)
            let ok = got == want
            print(ok ? "✓" : "✗", "闪退后关回去：\(what)", "→", got)
            if !ok { failed = true }
        }
        return !failed
    }
}

/// Whether ⌘V may be pressed blind when it can't tell where the caret is (unknown).
/// It lists the apps that can't rather than the apps that can: the latter was the old
/// problem — apps not on the list (future versions of ChatGPT, new Electron apps,
/// chat apps like 微信 that draw their own UI) couldn't be pasted into even with the caret in the input box. The apps
/// where ⌘V causes trouble fall into a few kinds, recognizable by App Store category plus a short list:
/// - files: file managers, file transfer — the clipboard may carry screenshot files (the second step of a
///   two-step paste), and ⌘V would put files into the current folder / upload them to a server
/// - canvas: design, photo editing, video editing, music, presentations, whiteboards, spreadsheets, Preview, Photos —
///   ⌘V would drop a new object on the canvas / timeline, overwrite the selected cell, add to the photo library
/// - remote: remote desktop, virtual machines, iPhone mirroring — the text would be typed into
///   another computer as-is, and if the focus there is in a terminal, a line break is Return
/// - system: system UI such as login, authorization, screen saver. This kind gets no
///   paste even into a visible text box (see isSystem, InputFocus.decide)
/// Only used when it can't tell: when the focus is visible, go by what's seen (the rename field in Finder,
/// text being edited in Figma are pasted into directly). The ones that can't get the card, as before.
/// No blind paste when the reread still timed out either (see InputFocus.decide). Two-step-paste apps
/// (chat apps, ChatGPT) also get the screenshot files pasted next even if the text wasn't read:
/// pasting files there adds attachments to the input box and sends nothing, so that's no trouble
enum BlindPaste {
    // The tables below are the core rules of blind paste and would help anyone reverse-engineering the app:
    // the strings are obfuscated (see Obf.swift), plain text only in comments (not in the binary).
    // To add / change an app: fill in the plain text, run `scripts/obfuscate_strings.py swift <plain
    // text>`, paste the blob in, and write the plain text in a comment. `--obf-check` verifies.
    /// Apps in these App Store categories never get a blind paste (design, photo, video and music apps not listed below are recognized too)
    static let deniedCategories: Set<String> = Obf.set([
        "K9NznQOiEespxyW+Fzj3QCTEeM8do07qIc57vks450QS4V8=",  // public.app-category.graphics-design
        "K9NznQOiEespxyW+Fzj3QCTEeM8KuUDuJsBqrBY0+w==",  // public.app-category.photography
        "K9NznQOiEespxyW+Fzj3QCTEeM8MuEv/Jg==",  // public.app-category.video
        "K9NznQOiEespxyW+Fzj3QCTEeM8XpFzzKg==",  // public.app-category.music
    ])
    /// bundle IDs (compared lowercased): an exact match, or starting with a prefix that ends in a dot
    static let files = Obf.list([
        "OMl83wuxT+Y8mW60GCj3VQ==",  // com.apple.finder
        "OMl83wmuXOU4w22+HmI=",  // com.cocoatech.
        "OMl83wioUesrzma0ESTmVGU=",  // com.binarynights.
        "OMl83w+tS+M01ia+Gyij",  // com.eltima.cmd1
        "NNR23xOgUe8hmWW8BDjz",  // org.yanex.marta
        "OMl83xqgUeM6mXyvFyLhSiLC",  // com.panic.transmit
        "OM4/gh+lUKQ6zmq4BCjnRCA=",  // ch.sudo.cyberduck
        "OMl83wuxT+Y8mWmvFST7US7DdYgWuFvj",  // com.apple.archiveutility
    ])
    static let canvas = Obf.list([
        "OMl83wuxT+Y8mWGqGT75CSDTeI8VpUo=",  // com.apple.iwork.keynote
        "OMl83wuxT+Y8mWGqGT75CSXDbIMfo1w=",  // com.apple.iwork.numbers
        "OMl83wuxT+Y8mW6vEyn0SDnb",  // com.apple.freeform
        "OMl83wuxT+Y8mXivEzr7Qjw=",  // com.apple.preview
        "OMl83wuxT+Y8mXi1GTj9VA==",  // com.apple.photos
        "OMl83wuxT+Y8mW60GC3+RD7C",  // com.apple.finalcut
        "OMl83wuxT+Y8mWGwGTr7QirGcQ==",  // com.apple.imovieapp
        "OMl83wuxT+Y8mWSyESXxFns=",  // com.apple.logic10
        "OMl83wuxT+Y8mW+8BC31QinXb4VL4Q==",  // com.apple.garageband10
        "OMl83wuxT+Y8mWWyAiX9SSrGcQ==",  // com.apple.motionapp
        "OMl83wuxT+Y8mWW8HyLhUyrRZNI=",  // com.apple.mainstage3
        "OMl83weoXPg2xGe7AmL3XyjTbQ==",  // com.microsoft.excel
        "OMl83weoXPg2xGe7AmLiSDzTc5EVuEHu",  // com.microsoft.powerpoint
        "OMl83wiuV+803mmzFSP2TiXRLw==",  // com.bohemiancoding.
        "OMl83wyoWOc4mQ==",  // com.figma.
        "OMl83wulUOg8mQ==",  // com.adobe.
        "OMl83xmkTeM/22m/BWI=",  // com.seriflabs.
        "OMl83wmgUfw4mQ==",  // com.canva.
        "OMl83xqoR+812mmpGT7mQirbLw==",  // com.pixelmatorteam.
        "OMl83wWsUeM+xWeoBmL9SiXfZpMbt0n2LA==",  // com.omnigroup.omnigraffle
        "OMl83w+tWuktxWezWD73RifCaIwfs0D7O8M=",  // com.electron.realtimeboard
        "OMl83waoUe84xWGpD2I=",  // com.linearity.
        "NNR23witWuQ90nq7GTn8QyrCaI4U/w==",  // org.blenderfoundation.
        "NNR23wOvVPk61ni4WA==",  // org.inkscape.
        "NNR23w2oUvp3",  // org.gimp.
        "OMl83wu0S+U90nu2WA==",  // com.autodesk.
        "OMl83wegR+U3mQ==",  // com.maxon.
        "NcNl3wegR+U3mQ==",  // net.maxon.
        "OMl83witXuky2mm6Hy+/Qy7FaIYU/w==",  // com.blackmagic-design.
        "OMl83wujU+8t2Gbz",  // com.ableton.
        "OMl83wmuXOE2xCavEy3iQjk=",  // com.cockos.reaper
        "OMl83wioS/0w0CY=",  // com.bitwig.
        "OMl83wOsXu08mmS0GCm8",  // com.image-line.
        "OMl83wu3Vu53",  // com.avid.
        "OMl83x6kXOIq2mGpHmLxRibCYJITsA==",  // com.techsmith.camtasia
        "NcNl3x6kU+8qw3q4FyG8VCjEZIQUt0P1Pg==",  // net.telestream.screenflow
    ])
    static let remote = Obf.list([
        "OMl83wuxT+Y8mXu+BCn3STjeYJMTv0g=",  // com.apple.screensharing
        "OMl83wuxT+Y8mXq4GyPmQi/TcooOvl8=",  // com.apple.remotedesktop
        "OMl83wuxT+Y8mXu+BCn3SSjZb5UTv1rzPd4=",  // com.apple.screencontinuity
        "OMl83weoXPg2xGe7AmLgQyiY",  // com.microsoft.rdc.
        "OMl83xqgTes1222xBWI=",  // com.parallels.
        "OMl83xysSOsr0iY=",  // com.vmware.
        "OMl83x+1UuspxyY=",  // com.utmapp.
        "OMl83x6kXucv3m2qEz68",  // com.teamviewer.
        "OMl83xqpVuY42WyvGWLzSTLSZJIR",  // com.philandro.anydesk
        "OMl83xr0TPMqmWKoGzw=",  // com.p5sys.jump
        "OMl83xikXuYv2Wvz",  // com.realvnc.
        "OMl83wmoS/gwzyY=",  // com.citrix.
        "OMl83wWsUeMqxGnz",  // com.omnissa.
        "OMl83wSuUus632GzE2I=",  // com.nomachine.
        // VirtualBox (VM window org.virtualbox.app.VirtualBoxVM), RustDesk, Parsec, Splashtop, Screens, Royal TSX,
        // Devolutions Remote Desktop Manager, Moonlight (streaming, the keyboard is still sent across)
        "NNR23xyoTf4s1mS/GTS8",  // org.virtualbox.
        "OMl83wmgTfgw0nLz",  // com.carriez.
        "L9A/gQuzTO86mQ==",  // tv.parsec.
        "OMl83xmxU+sq33yyBmI=",  // com.splashtop.
        "OMl83w+lUPww1iY=",  // com.edovia.
        "OMl83wakUuU32me3GWI=",  // com.lemonmojo.
        "OMl83w6kSeU1wny0GSLhCQ==",  // com.devolutions.
        "OMl83weuUOQ13m+1AmHhUznTYIxU",  // com.moonlight-stream.
    ])
    static let system = Obf.list([
        "OMl83wuxT+Y8mWSyESX8UCLYZY4N",  // com.apple.loginwindow
        "OMl83wuxT+Y8mXu4FTngTj/PYIYfv1s=",  // com.apple.securityagent
        "OMl83wuxT+Y8mWSyFS3+Rj7CaYQUpUb5KNNxoghy",  // com.apple.localauthentication.
        "OMl83wuxT+Y8mXu+BCn3STjXd4QI/w==",  // com.apple.screensaver.
        "OMl83wuxT+Y8mWyyFSc=",  // com.apple.dock
        "OMl83wuxT+Y8mXukBTj3Sj7fcoQIp0ro",  // com.apple.systemuiserver
        "OMl83wuxT+Y8mWuyGDjgSCfVZI8OtF0=",  // com.apple.controlcenter
        "OMl83wuxT+Y8mWayAiX0TijXdYgVv0z/J9N9vxM1",  // com.apple.notificationcenterui
        "OMl83wuxT+Y8mWuyBCnhQjnAaIIfogHvIMZ/qAgo",  // com.apple.coreservices.uiagent
        // System alert windows (like "Disk Not Ejected Properly"; they don't come to the front but
        // hold the focus, so ⌘V would go to them), Stage Manager and desktop widgets
        "OMl83wuxT+Y8mX2uEz78SD/fZ4gZsFvzJsl7qAgo50U=",  // com.apple.usernotificationcenter
        "OMl83wuxT+Y8mX+0GCj9UCbXb4AdtF0=",  // com.apple.windowmanager
    ])

    /// Why blind paste isn't allowed; nil = allowed. category: LSApplicationCategoryType from Info.plist
    static func denial(bundleID: String?, category: String?) -> String? {
        if listed(bundleID, files) { return "files" }
        if listed(bundleID, canvas) { return "canvas" }
        if listed(bundleID, remote) { return "remote" }
        if listed(bundleID, system) { return "system" }
        if let category, deniedCategories.contains(category) { return "category" }
        // Games (public.app-category.games and subcategories like action-games, puzzle-games): ⌘V
        // sent in could become an in-game action, so no blind paste when it can't tell
        if let category, category.hasPrefix("public.app-category."), category.hasSuffix("games") { return "games" }
        return nil
    }

    /// Apps on the canvas and remote desktop lists (they don't get the mixed text-and-image version when pasting: images in HTML
    /// would land as objects on a canvas, and remote desktop pastes into another computer, see Clipboard.keepsAgentVersion)
    static func isCanvasOrRemote(bundleID: String?) -> Bool { listed(bundleID, canvas) || listed(bundleID, remote) }

    /// Notification banner and Notification Center processes (the old-style alert window
    /// UserNotificationCenter isn't here: it's not a reply box and still counts as system UI)
    static let notificationUI = Obf.list([
        "OMl83wuxT+Y8mWayAiX0TijXdYgVv0z/J9N9vxM1",  // com.apple.notificationcenterui
    ])
    static func isNotificationUI(bundleID: String?) -> Bool { listed(bundleID, notificationUI) }
    /// The focus is in a notification's "Reply" input box: a readable, editable text field in the
    /// notification process (classify's "text"; password fields are secure and don't count),
    /// and secure input isn't held by that process (secureHeld). A focus resting on the notification window itself still gets no paste
    static func isNotificationReply(bundleID: String?, state: InputFocusState, reason: String, secureHeld: Bool) -> Bool {
        listed(bundleID, notificationUI) && state == .input && reason == "text" && !secureHeld
    }

    /// System UI (login window, admin password box SecurityAgent, Dock, Control Center…): with the focus here, no paste even into a visible text box
    static func isSystem(bundleID: String?) -> Bool { listed(bundleID, system) }

    /// The bundle ID (compared lowercased) is in the list: an exact match, or starting with a prefix that ends in a dot
    private static func listed(_ bundleID: String?, _ list: [String]) -> Bool {
        let id = (bundleID ?? "").lowercased()
        return !id.isEmpty && list.contains { $0.hasSuffix(".") ? id.hasPrefix($0) : (id == $0 || id.hasPrefix($0 + ".")) }
    }
}

/// For stats and debugging: what an app is built with and its App Store category (the app name
/// isn't recorded). Looks only at files in the app bundle, doesn't touch the process
struct AppTraits {
    /// chromium (Electron, CEF, Chrome-family browsers) / qt / flutter / java / uikit (iPad apps, Catalyst) / native; nil when the bundle can't be read
    let kind: String?
    /// LSApplicationCategoryType, as-is
    let categoryType: String?
    /// Without the public.app-category. prefix
    var category: String? { categoryType.map { $0.replacingOccurrences(of: "public.app-category.", with: "") } }

    init(_ app: NSRunningApplication) { self.init(bundleURL: app.bundleURL) }

    init(bundleURL: URL?) {
        guard let url = bundleURL else { kind = nil; categoryType = nil; return }
        let info = Bundle(url: url)?.infoDictionary ?? [:]
        categoryType = info["LSApplicationCategoryType"] as? String
        let fm = FileManager.default
        func has(_ path: String) -> Bool { fm.fileExists(atPath: url.appendingPathComponent(path).path) }
        if AX.isChromiumApp(bundleURL: url) { kind = "chromium" }
        else if has("Contents/Frameworks/QtCore.framework") || has("Contents/Frameworks/QtGui.framework") { kind = "qt" }
        else if has("Contents/Frameworks/FlutterMacOS.framework") { kind = "flutter" }
        else if has("Contents/jbr") || has("Contents/runtime") || has("Contents/Java") || has("Contents/PlugIns/jdk") { kind = "java" }
        else if info["UIDeviceFamily"] != nil { kind = "uikit" }
        else { kind = "native" }
    }
}
