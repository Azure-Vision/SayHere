import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import ScreenCaptureKit
import SwiftUI

/// First-launch setup wizard:
/// Get started (welcome, sign-in) → Permissions (microphone, screen recording, Accessibility) → Set up (fn key practice, languages) → hands-on → try it once in another app.
/// - Sign-in is step 2 and can't be skipped (see Account). Users who finished the wizard but aren't signed in (upgraded from an older version, signed out, token
///   expired) get only the sign-in step (signInOnly), which closes once they're signed in and click "Continue".
/// - Each permission first explains why it's needed and what the user will see, then takes the user to turn it on; it ticks itself once granted.
///   After screen recording is turned on in System Settings, macOS often asks to reopen the app: we offer a "Reopen Say Here" button and resume this step after the relaunch.
/// - Accessibility: a small window floats next to System Settings; just drag the Say Here icon into the list.
/// - fn practice only watches the key and doesn't really record; the last step records a first take in another app, after which the wizard shows "It worked!".
/// Opens automatically on first launch; later it can be reopened from "Setup Guide…" in the right-click menu.
@MainActor
final class Onboarding {
    static let shared = Onboarding()
    let model = OnboardingModel()
    private var window: NSWindow?
    private var dropPanel: NSPanel?
    private var helperTimer: Timer?
    private var closeObserver: Any?

    static var done: Bool {
        get { UserDefaults.standard.bool(forKey: "onboardingDone") }
        set {
            UserDefaults.standard.set(newValue, forKey: "onboardingDone")
        }
    }

    /// The setup wizard is open and hasn't reached the "Dictate" step yet: pressing fn doesn't really start recording (permissions and languages aren't set up yet).
    /// From "Dictate" on, record as usual: that step is about really saying a line and typing it into the practice box; when the user reopens the wizard on a later
    /// step, fn has to work there too.
    /// A window opened only for sign-in doesn't count (once signed in, fn has to record even before "Continue" is clicked)
    var practiceOnly: Bool {
        window?.isVisible == true && !model.signInOnly && model.step.rawValue < OnboardingModel.Step.dictate.rawValue
    }

    /// Quit while the wizard was open (screen recording needs "Quit & Reopen", and macOS relaunches without our arguments): show it again on next launch, on the same step.
    /// Same for users who finished it before and reopened the wizard from Settings → Permissions
    private static var wasOpen: Bool {
        get { UserDefaults.standard.bool(forKey: "onboardingOpen") }
        set { UserDefaults.standard.set(newValue, forKey: "onboardingOpen") }
    }

    var isShowing: Bool { window?.isVisible == true }
    /// The screen the wizard window is on
    var windowScreen: NSScreen? { window?.isVisible == true ? window?.screen : nil }

    func showIfNeeded() {
        if Account.shared.needsSignIn { showSignIn(); return }
        // Quit last time with the plan comparison open, and the comparison no longer shows (trial over, paid): the wizard is already finished, don't open it
        if Self.done, Self.wasOpen, OnboardingModel.stepDefaults.integer(forKey: "onboardingStep") >= OnboardingModel.Step.plan.rawValue,
           !OnboardingModel.planStepApplies {
            Self.wasOpen = false
            return
        }
        if !Self.done || Self.wasOpen { show() }
    }

    /// Sign-in required: bring up the wizard on the sign-in step. If the wizard was finished before, show only this step; if it was halfway, return to that step once signed in
    func showSignIn() {
        guard Account.shared.needsSignIn else { return }
        model.goToSignIn(opening: !isShowing, onboardingDone: Self.done)
        show()
    }

    /// Back from signing in in the browser: bring the wizard to the front (showing "You're signed in")
    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func show() {
        UserDefaults.standard.set(true, forKey: "askedAccessibility")   // The wizard explains Accessibility, so starting a recording no longer asks separately
        NSApp.activate(ignoringOtherApps: true)
        if let w = window { w.makeKeyAndOrderFront(nil); return }
        doneWhenOpened = Self.done
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        // No dragging the window by its background: on the try-it step a user held a button and dragged it up (to straighten it) and the whole window moved. Drag the top bar to move the window
        w.isMovableByWindowBackground = false
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: OnboardingView(model: model))
        w.centerOnScreenUnderMouse()
        window = w
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didClose() }
        }
        model.begin()
        w.makeKeyAndOrderFront(nil)
        Self.wasOpen = true
    }

    /// Finish the wizard: close it and open Home in the main window.
    /// The first time through, Home has a "You're all set" card at the top (HomeWelcome: the key drawn as a keycap; it also says the app stays in the menu bar when the window is closed).
    /// - openHome false: the checkout page was just opened (don't pull the app in front of the browser; coming back after paying opens the Account page),
    ///   or the wizard was opened only for sign-in (finished long ago; close once signed in and don't jump away: the user may be in Settings)
    /// - Main window already open (going through it again from Settings → Permissions): don't switch pages
    /// - "You're all set" only for those who hadn't finished the wizard before this opening (new users); existing users going through it again don't get it
    func finish(openHome: Bool = true, welcome: Bool = true) {
        Self.done = true
        window?.close()
        let d = UserDefaults.standard
        if welcome, !doneWhenOpened, !d.bool(forKey: HomeWelcome.shownKey) {
            d.set(true, forKey: HomeWelcome.shownKey)
            d.set(true, forKey: HomeWelcome.visibleKey)
            d.set(Date().timeIntervalSince1970, forKey: HomeWelcome.sinceKey)   // Goes away by itself after 3 recordings or 3 days (HomeWelcome.expired)
        }
        guard openHome else { return }
        MainWindow.shared.show(MainWindow.shared.isVisible ? nil : .home)
    }

    /// Whether the wizard had already been finished when it was opened (decides whether finishing shows "You're all set")
    private var doneWhenOpened = true

    private func didClose() {
        Self.wasOpen = false   // Closed by the user, or finished (quitting the app doesn't get here, so the flag stays)
        model.end()
        if model.signInOnly { model.signInOnly = false; model.resume = nil }
        Account.shared.onboardingClosed()   // Just signed in through the wizard and on Free: show the upgrade page now
        hideAccessibilityHelper()
        if let o = closeObserver { NotificationCenter.default.removeObserver(o); closeObserver = nil }
        window = nil
    }

    // MARK: Try it once

    /// Recording starts on the "Try it once" step: tuck the wizard window away first so it doesn't cover the screen

    /// On the "Dictate" step with the wizard window in front: the dictated text goes straight into the wizard's practice box.
    /// The wizard is Say Here itself, and AX doesn't treat our own window as another app's text field (AX.focusedTextInput), so auto-paste would never land here;
    /// so at that point AppDelegate counts it as pasted, doesn't press ⌘V or show the result card, and this fills in the text
    var takesDictation: Bool {
        guard let w = window, w.isVisible, w.isKeyWindow, NSApp.isActive else { return false }
        return model.step == .dictate
    }

    /// Recording started / stopped (AppDelegate calls these when it really starts recording and starts stopping): the "Listening…" state and timer of the Dictate step follow them.
    /// Not driven by key presses: when nothing was recorded or processing failed, recordingFinished never runs, and counting presses would leave stale state
    func recordingStarted() { model.recordingStarted() }
    func recordingStopped() { model.recordingStopped() }

    /// First take done: bring the wizard back and show "It worked!"
    func recordingFinished(pasted: Bool, dir: URL) {
        if model.step == .dictate, window != nil { model.dictationFinished(dir: dir, intoBox: pasted && takesDictation); return }
        guard model.step == .tryIt, let w = window else { return }
        // Show what this recording produced right away: what was said, the actions, and the first screenshot (see TryResultVisual)
        if let text = try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8) {
            model.tryDraft = ResultDraft(session: text, dir: dir)
        }
        model.tryResult = pasted ? .pasted : .copied
        Self.done = true
        // Let the result card and the pasted notice appear first, then bring the wizard forward (without taking input focus: only ordered to the front)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { w.orderFrontRegardless() }
    }

    // MARK: Accessibility: drag the icon into the list

    func showAccessibilityHelper() {
        hideAccessibilityHelper()
        let size = NSSize(width: 340, height: 108)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: AccessibilityDropView { [weak self] in self?.hideAccessibilityHelper() })
        dropPanel = p
        placeHelper()
        p.orderFrontRegardless()
        // The System Settings window shows up a bit later: align again after a moment
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.placeHelper() }
        // The card closes itself: once Accessibility is on, System Settings is closed, or 5 minutes have passed.
        // Home's "Turn On…" shows it too, with no wizard open to close it (a user had the card stay on screen for good)
        let shownAt = Date()
        helperTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                let settingsOpen = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").isEmpty
                let waited = Date().timeIntervalSince(shownAt)
                if AXIsProcessTrusted() || (!settingsOpen && waited > 10) || waited > 300 {   // A cold start of System Settings can take several seconds
                    Onboarding.shared.hideAccessibilityHelper()
                }
            }
        }
    }

    func hideAccessibilityHelper() {
        helperTimer?.invalidate()
        helperTimer = nil
        dropPanel?.orderOut(nil)
        dropPanel = nil
    }

    /// Placed centered below the "System Settings" window (bottom center of the screen if it can't be found)
    private func placeHelper() {
        guard let p = dropPanel, let screen = NSScreen.main else { return }
        let size = p.frame.size
        var origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 80)
        if let f = Self.settingsWindowFrame() {
            // The lower bound comes from the screen System Settings is on (it may be open on another display)
            let s = Self.screen(containing: f) ?? screen
            origin = NSPoint(x: f.midX - size.width / 2, y: max(s.visibleFrame.minY + 8, f.minY - size.height - 12))
        }
        p.setFrameOrigin(origin)
    }

    /// The on-screen frame of the "System Settings" window (AppKit coordinates, bottom-left origin); nil when it isn't open
    static func settingsWindowFrame() -> NSRect? {
        guard let settings = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let info = list.first(where: { ($0[kCGWindowOwnerPID as String] as? pid_t) == settings.processIdentifier
                                             && ($0[kCGWindowLayer as String] as? Int) == 0 }),
              let b = info[kCGWindowBounds as String] as? [String: CGFloat],
              let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"],
              let primaryH = NSScreen.screens.first?.frame.height else { return nil }
        // CG coordinates (top-left origin) → AppKit coordinates (bottom-left origin)
        return NSRect(x: x, y: primaryH - (y + h), width: w, height: h)
    }

    /// The screen containing the window's center
    static func screen(containing r: NSRect) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSPoint(x: r.midX, y: r.midY), $0.frame, false) }
    }
}

// MARK: - State

@MainActor
final class OnboardingModel: ObservableObject {
    enum Step: Int, CaseIterable {
        // Screen recording is the last permission: after granting it macOS asks to "Quit & Reopen"; being last means a single relaunch, straight into the setup part
        // Teach "talking types" first (pure dictation: hold to talk, let go and it's typed into the text field), then "Talk & point".
        // Dictate comes after languages: transcription follows the languages you speak. Sign-in comes after welcome (required, see Account)
        // "Help improve" used to be a step of its own (after languages); since 0.7.0 it's a toggle row under the sign-in step (ImproveRow); for the saved numbers see V6 in savedStep
        case welcome, signIn, microphone, accessibility, screen, languages, dictate, learn, tryIt
        // Last screen: Free vs Pro comparison (only shown during the Pro trial, see OnboardingPlan.swift). Placed last so the earlier numbers don't change
        case plan
        /// The five segments of the progress bar: Get started, Permissions, Set up, Dictate, Talk & point
        var section: Int {
            switch self {
            case .welcome, .signIn: return 0
            case .microphone, .screen, .accessibility: return 1
            case .languages: return 2
            case .dictate: return 3
            case .learn, .tryIt, .plan: return 4
            }
        }
    }
    enum TryResult { case none, pasted, copied }

    @Published var step: Step = OnboardingModel.savedStep() {
        didSet { Self.stepDefaults.set(step.rawValue, forKey: "onboardingStep"); stepChanged() }
    }
    /// The defaults that store "which step we're on" (onboardingStep*): normally the app's own defaults; self-tests swap in their own (real settings untouched, and self-tests running in parallel don't change each other's)
    nonisolated(unsafe) static var stepDefaults: UserDefaults = .standard
    /// Which step we're on. 0.4.3 swapped the screen recording and Accessibility steps: old saved 2 (screen recording) / 3 (Accessibility) map to the new numbers
    private static func savedStep() -> Step {
        let d = stepDefaults
        var raw = d.integer(forKey: "onboardingStep")
        if !d.bool(forKey: "onboardingStepV2") {
            d.set(true, forKey: "onboardingStepV2")
            if raw == 2 { raw = 3 } else if raw == 3 { raw = 2 }
            d.set(raw, forKey: "onboardingStep")
        }
        // 0.4.4 inserted "Help improve" (6) after "Languages": old saved 6 (how to use) / 7 (try it once) move one place later
        if !d.bool(forKey: "onboardingStepV3") {
            d.set(true, forKey: "onboardingStepV3")
            if raw >= 6 { raw += 1 }
            d.set(raw, forKey: "onboardingStep")
        }
        // 0.5.0 inserted "Sign in" (1) after "Welcome": old saved 1 and above move one place later. Must run before V5 (V5 converts using the number of Step.languages)
        if !d.bool(forKey: "onboardingStepV4") {
            d.set(true, forKey: "onboardingStepV4")
            if raw >= 1 { raw += 1 }
            d.set(raw, forKey: "onboardingStep")
        }
        // "Record with fn" (key practice only) was replaced by "Dictate" after languages (V5)
        if !d.bool(forKey: "onboardingStepV5") {
            d.set(true, forKey: "onboardingStepV5")
            raw = migrateV5(raw)
            d.set(raw, forKey: "onboardingStep")
        }
        // 0.7.0 removed the "Help improve" step (V6)
        if !d.bool(forKey: "onboardingStepV6") {
            d.set(true, forKey: "onboardingStepV6")
            raw = migrateV6(raw)
            d.set(raw, forKey: "onboardingStep")
        }
        // Stopped on the plan comparison, which no longer shows (trial over, paid): go back to "Try it once" rather than redo it from Welcome (see showIfNeeded: the wizard is actually finished then)
        return shown(from: raw, by: 1) ?? (raw >= Step.plan.rawValue ? .tryIt : .welcome)
    }

    /// V6 conversion: the "Help improve" step (the number right after languages) is gone. Anyone stopped on it continues from "Dictate" (its new number is exactly the old one),
    /// and the later ones each move one place earlier
    static func migrateV6(_ raw: Int) -> Int { raw > Step.languages.rawValue + 1 ? raw - 1 : raw }

    /// V5 conversion of old saved steps: the number L of "Languages" in the new order is the number of "Record with fn" in the old order.
    /// Old L+1 (languages) and L+2 (help improve) each move one place earlier; anyone stopped on old L (fn) continues from "Languages"; everything else stays.
    /// Still holds when other steps (sign-in) were inserted before it: only the number of "Languages" matters
    static func migrateV5(_ raw: Int) -> Int {
        let l = Step.languages.rawValue
        return raw == l + 1 || raw == l + 2 ? raw - 1 : raw
    }
    @Published var mic = false
    @Published var micDenied = false
    @Published var screen = false
    @Published var screenAsked = UserDefaults.standard.bool(forKey: "onboardingScreenAsked") {
        didSet { UserDefaults.standard.set(screenAsked, forKey: "onboardingScreenAsked") }
    }
    @Published var ax = false
    @Published var level: Double = 0
    @Published var micName = ""
    @Published var micIsBluetooth = false
    /// Dictate: has typed something by holding to talk / by pressing once to start and again to stop
    @Published var holdDone = false
    @Published var tapDone = false
    @Published var fnHint: String?
    /// Dictate: the text in the practice box (pasted in after the record key is released; filled in here when it wasn't pasted)
    @Published var dictText = ""
    /// Dictate: the lines sent (Send clicked or Return pressed), shown as your own chat bubbles
    @Published var dictSent: [String] = []
    /// Speaking rate of the last line (characters / words per minute); not shown when too short or too slow
    @Published var dictRate: Int?
    /// Dictate: recording now (text field outlined in red, "Listening…" shown)
    @Published var listening = false
    private var dictBase = ""           // Text already in the box when this recording started
    private var talkStart: Date?        // When this recording started and stopped (for the rate)
    private var talkEnd: Date?
    private var lastPressWasTap = false // The press that ended this recording was a tap (press once to start, again to stop)
    @Published var tryResult: TryResult = .none
    /// The result of the try-it recording (split into what was said and the actions), shown right on the success page
    @Published var tryDraft: ResultDraft?
    /// The "Talk & point" step: practice one thing at a time, in order wiggle → select text (previously several were shown at once;
    /// the most prominent on the right was "try selecting a few words of this line" while the left kept saying "no need to hold the mouse, just wiggle", and users
    /// couldn't tell whether to wiggle or select).
    /// There used to be "click once" in between: recordings no longer record clicks, so that one is gone too.
    /// Recognizing the current one ticks it, pauses briefly (learnBeat) and moves to the next; once both are done it's done ("Continue" can be clicked anytime, as before).
    /// How they're recognized hasn't changed (PointerTryArea, the selectable text): it's just that anything other than the current one doesn't count
    enum LearnTask: Int, CaseIterable { case point, select, done }
    @Published var learnTask: LearnTask = .point
    /// The current one was just recognized and ticked, but hasn't moved on to the next yet
    @Published var learnJustDone = false
    static let learnBeat = 0.9
    /// Wiggled while holding the mouse button (PointerTryModel.onPressedDrag): doesn't count as a wiggle; the practice area shows "No need to hold the mouse button.
    /// Just let go and wiggle the pointer." (make it very visible); hidden once a real wiggle happens after letting go (pointing recognized), or the
    /// current one is done right (moving to the next)
    @Published var learnPressedHint = false
    /// Text selected by double- or triple-click (not recorded, and no check mark here): the practice area hints "Only dragging to select gets
    /// recorded. Double-clicking doesn't." (so a double-click selection without a check mark doesn't look broken).
    /// Hidden once text is drag-selected, the pointer wiggles, or the current exercise is done; only one of this and "No need to hold the
    /// mouse button" shows at a time
    @Published var learnDragHint = false

    /// How the selection in the practice line came about (SelectableText reports it when the selection changes). As in recording, it goes by
    /// "did this press drag", not by the click count, and with recording's own rule (InputTracker.isDrag): the pointer got more than 6pt from
    /// where it was pressed at any moment before release, even if it came back to the start. path: the press point first, then where the pointer
    /// was while held and on release. A drag is a drag selection (dragging on after a double-click without letting go, or pressing and dragging
    /// right after a click: click count 2, still counts); no drag with a click count of 2 or more is a double / triple-click word selection
    /// (not recorded); anything else (the moment of pressing, a single click, ⇧-click, keyboard selection, changes made by code) isn't recorded
    /// and doesn't count
    enum SelectGesture: Equatable { case drag, clickSelect, other }
    static func selectGesture(_ type: NSEvent.EventType?, clickCount: Int, path: [CGPoint]) -> SelectGesture {
        guard type == .leftMouseUp else { return .other }
        if let start = path.first, InputTracker.isDrag(from: start, through: path) { return .drag }
        return clickCount >= 2 ? .clickSelect : .other
    }

    /// Text selected by double- or triple-click: during the select-text exercise (and after both are done) hint to press and drag;
    /// ignored during the wiggle exercise (the practice area has no text then)
    func learnClickSelected() {
        guard !learnJustDone, learnTask == .select || learnTask == .done else { return }
        learnPressedHint = false
        learnDragHint = true
    }

    /// Dragged a stretch with the mouse button held: whether to hint "Don't hold the mouse button". Wiggle: hint once the drag is long enough (dragging while held, meaning to wiggle);
    /// select text, and after both are done (the practice area still works then; users who held and wiggled here got no hint): dragging while held to select is right,
    /// so hint only for back-and-forth wiggling where this press selected no text (selected false)
    func learnPressedDrag(wiggle: Bool, selected: Bool) {
        guard !learnJustDone else { return }
        switch learnTask {
        case .point: learnPressedHint = true
        case .select, .done: if wiggle && !selected { learnPressedHint = true }
        }
        if learnPressedHint { learnDragHint = false }
    }

    /// The one the practice area recognized most recently (whether or not it's the current one): the "What gets pasted" demo on the left follows it.
    /// Select: carries the text that was actually selected
    enum LearnSeen: Equatable { case point, select(String) }
    @Published var learnSeen: LearnSeen = .point

    /// Text selected (two or more characters): hide the hint; tick it if the current one is select text (after both are done, selecting again only hides the hint).
    /// Only drag-selecting counts (double- and triple-click word selection are clicks: not recorded, and not counted in the practice area either; see LearnPointVisual.selectableLine)
    func learnTextSelected(_ text: String = "") {
        learnPressedHint = false
        learnDragHint = false
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { learnSeen = .select(t) }
        learnDid(.select)
    }

    /// A wiggle recognized (mouse button not held): hide the hint; tick it if the current one is wiggle
    func learnPointRecognized() {
        learnPressedHint = false
        learnDragHint = false
        learnSeen = .point
        learnDid(.point)
    }

    func learnDid(_ t: LearnTask) {
        guard t == learnTask, t != .done, !learnJustDone else { return }
        learnPressedHint = false
        learnDragHint = false
        learnJustDone = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.learnBeat) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.learnTask == t else { return }
                self.learnJustDone = false
                self.learnTask = LearnTask(rawValue: t.rawValue + 1) ?? .done
            }
        }
    }
    /// Opened only for sign-in (the wizard was finished long ago): closes once signed in and "Continue" is clicked; no progress bar and no "Back"
    @Published var signInOnly = false
    /// Wizard called back to sign-in halfway through: return to this step once signed in (saved: if they quit without signing in, it's remembered next time)
    var resume: Step? {
        get {
            let d = UserDefaults.standard
            // Numbers saved before "Dictate" (V5) and before the "Help improve" step was removed (V6): convert each once (the same mapping as onboardingStep)
            if !d.bool(forKey: "onboardingResumeV5") {
                d.set(true, forKey: "onboardingResumeV5")
                if let r = d.object(forKey: "onboardingResume") as? Int { d.set(Self.migrateV5(r), forKey: "onboardingResume") }
            }
            if !d.bool(forKey: "onboardingResumeV6") {
                d.set(true, forKey: "onboardingResumeV6")
                if let r = d.object(forKey: "onboardingResume") as? Int { d.set(Self.migrateV6(r), forKey: "onboardingResume") }
            }
            return (d.object(forKey: "onboardingResume") as? Int).flatMap(Step.init(rawValue:))
        }
        set {
            UserDefaults.standard.set(true, forKey: "onboardingResumeV5")   // What's written now is already the new numbering; no more conversion
            UserDefaults.standard.set(true, forKey: "onboardingResumeV6")
            UserDefaults.standard.set(newValue?.rawValue, forKey: "onboardingResume")
        }
    }
    /// A permission button was clicked, but the system prompt (or System Settings) shows no result for a while, and several displays are connected: hint "it may be on another screen".
    /// Which screen the system permission prompt appears on is up to macOS; the app can't change it. A tester missed it at first because it showed up on another screen
    @Published var promptElsewhere = false
    private var promptWatch: Timer?
    /// Whether System Settings has appeared since the permission button was clicked (appeared and then gone = the user found and closed it; stop hinting)
    private var promptSettingsSeen = false
    enum PromptKind { case mic, screen, ax }

    private var timer: Timer?
    private var engine: AVAudioEngine?
    private var probedCapture = false

    func begin() {
        refresh()
        stepChanged()
        let t = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func end() {
        timer?.invalidate(); timer = nil
        promptWatch?.invalidate(); promptWatch = nil; promptElsewhere = false   // Wizard closed: stop watching for the system prompt
        stopMeter()
    }

    /// Go to the sign-in step. opening: the wizard wasn't open; onboardingDone: the wizard was finished long ago (opened only for sign-in, closes once signed in).
    /// For those already past sign-in, remember their step and return to it once signed in; new users still on "Welcome" start from Welcome as usual
    func goToSignIn(opening: Bool, onboardingDone: Bool) {
        if opening { signInOnly = onboardingDone }
        guard signInOnly || step.rawValue > Step.signIn.rawValue else { return }
        if step != .signIn { resume = step }
        step = .signIn
    }

    func next() {
        if step == .signIn {
            if signInOnly {
                if let r = resume { step = r }
                resume = nil
                Onboarding.shared.finish(openHome: false, welcome: false)
                return
            }
            if let r = resume { resume = nil; step = r; return }
        }
        if let s = Self.shown(from: step.rawValue + 1, by: 1) { step = s }
    }
    func back() { if let s = Self.shown(from: step.rawValue - 1, by: -1) { step = s } }
    /// After try it once (recorded or skipped): users on the Pro trial see one more screen comparing Free and Pro; everyone else is finished
    func afterTry() {
        // Reaching the comparison counts as finished: if the user closes it right there with ✕, the wizard won't open on next launch either
        if let s = Self.shown(from: Step.tryIt.rawValue + 1, by: 1) { Onboarding.done = true; step = s } else { Onboarding.shared.finish() }
    }

    /// Starting at raw, find the next step to show in one direction (steps for features not launched yet are skipped, see Features)
    private static func shown(from raw: Int, by delta: Int) -> Step? {
        var r = raw
        while let s = Step(rawValue: r) {
            if (s != .signIn || Features.account)
                && (s != .plan || planStepApplies) { return s }
            r += delta
        }
        return nil
    }

    func refresh() {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        mic = micStatus == .authorized
        micDenied = micStatus == .denied || micStatus == .restricted
        screen = CGPreflightScreenCaptureAccess()
        ax = AXIsProcessTrusted()
        if let d = AVCaptureDevice.default(for: .audio) {
            micName = d.localizedName
            let t = d.transportType
            micIsBluetooth = t == Int32(bitPattern: kAudioDeviceTransportTypeBluetooth) || t == Int32(bitPattern: kAudioDeviceTransportTypeBluetoothLE)
                || d.localizedName.localizedCaseInsensitiveContains("AirPods")
        }
        if step == .microphone, mic { startMeter() }
        if step == .accessibility, ax { Onboarding.shared.hideAccessibilityHelper() }
        // Screen recording granted: fetch shareable content once right away so macOS shows its "bypass the window picker" confirmation now (with the explanation right beside it), not on the first recording
        if step == .screen, screen, !probedCapture {
            probedCapture = true
            Task { _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        }
    }

    /// After a permission button is clicked: with more than one display and no result after 2.5 s, check every 0.5 s whether to hint "it may be on another screen"
    /// (if System Settings later opens on the same screen, the hint is withdrawn). Runs until there's a result, the step changes, or the wizard closes:
    /// no time limit, since someone who still hasn't found the prompt after a minute needs this hint most
    private func watchSystemPrompt(_ kind: PromptKind, answered: @escaping () -> Bool) {
        promptWatch?.invalidate()
        promptElsewhere = false
        promptSettingsSeen = false
        let at = step, start = Date()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let waited = Date().timeIntervalSince(start)
                if self.step != at || answered() {
                    self.promptElsewhere = false
                    timer.invalidate()
                    return
                }
                // Track whether System Settings has appeared even with one display (so connecting a second display midway doesn't cause a false hint); listing windows every 0.5 s is cheap
                let settings = Onboarding.settingsWindowFrame()
                if settings != nil { self.promptSettingsSeen = true }
                guard waited >= 2.5, NSScreen.screens.count > 1 else {
                    if self.promptElsewhere { self.promptElsewhere = false }   // Don't assign when unchanged, so the view isn't redrawn every 0.5 s
                    return
                }
                let show = Self.promptMaybeElsewhere(kind, waited: waited, settings: settings, settingsSeen: self.promptSettingsSeen)
                if show != self.promptElsewhere { self.promptElsewhere = show }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        promptWatch = timer
    }

    /// Could the system window for this still-unanswered step be on another screen?
    private static func promptMaybeElsewhere(_ kind: PromptKind, waited: Double, settings: CGRect?, settingsSeen: Bool) -> Bool {
        // Microphone: only the system prompt (answering it counts as a result); hint while unanswered
        if kind == .mic { return true }
        // Screen recording and Accessibility both need a switch turned on in System Settings (takes a while; can't be treated as "not seen"):
        // with System Settings open, hint only when it's open on a screen other than the wizard's
        if let f = settings {
            guard let there = Onboarding.screen(containing: f), let here = Onboarding.shared.windowScreen else { return false }
            return there != here
        }
        // System Settings appeared and is closed now: the user has seen it (denied in the prompt, or turned on the switch and chose "Later").
        // Screen recording permission only shows up after reopening the app, so we can't wait for a "result", or this hint would stay up forever
        if settingsSeen { return false }
        // System Settings hasn't appeared yet: for screen recording the system prompt is still waiting for an answer; Accessibility opens System Settings by itself (a cold start can take several seconds), so hint only after 6 s
        return kind == .screen || waited >= 6
    }

    private func stepChanged() {
        promptWatch?.invalidate()
        promptElsewhere = false
        if step == .microphone, mic { startMeter() } else { stopMeter() }
        if step != .accessibility { Onboarding.shared.hideAccessibilityHelper() }
        if step == .dictate { fnHint = nil }
        if step == .languages { defaultSpokenLanguages() }
    }

    // MARK: Microphone

    func requestMic() {
        if micDenied {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            return
        }
        watchSystemPrompt(.mic) { AVCaptureDevice.authorizationStatus(for: .audio) != .notDetermined }
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            promptElsewhere = false
            refresh()
        }
    }

    private func startMeter() {
        guard engine == nil else { return }
        let e = AVAudioEngine()
        let input = e.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return }
        // The bars stay still when nobody talks: measured against the ambient noise floor (it follows the quietest moments and creeps up slowly), moving only at 8 dB or more above it;
        // it used to be a fixed -55 dB, so a little room noise kept the bars twitching
        var floor: Double?
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            let db = 10 * log10(Double(sum) / Double(max(1, n)) + 1e-12)
            let f = min(db, (floor ?? db) + 0.02)   // Each buffer is about 20 ms; the noise floor rises at most 1 dB per second
            floor = f
            let v = db < -60 ? 0 : min(1, max(0, (db - f - 8) / 26))
            DispatchQueue.main.async { self?.level = (self?.level ?? 0) * 0.5 + v * 0.5 }
        }
        do { try e.start(); engine = e } catch { input.removeTap(onBus: 0) }
    }

    private func stopMeter() {
        guard let e = engine else { return }
        e.inputNode.removeTap(onBus: 0)
        e.stop()
        engine = nil
        level = 0
    }

    // MARK: Screen recording

    func requestScreen() {
        screenAsked = true
        watchSystemPrompt(.screen) { CGPreflightScreenCaptureAccess() }
        // The first time shows the system prompt; once denied it no longer shows, so open Settings directly
        if !CGRequestScreenCaptureAccess() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if !CGPreflightScreenCaptureAccess() { Self.openScreenSettings() }
            }
        }
    }

    static func openScreenSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// Reopen Say Here (screen recording needs a relaunch to take effect); the wizard remembers which step it was on
    func relaunch() {
        if Updater.shared.relaunchInstallingUpdate() { return }   // A new version is downloaded: let Sparkle quit, install and relaunch
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.arguments = [AppInstall.relaunchArgument]   // The old one quits right away; the new one mustn't take it for "one already running"
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: Accessibility

    func requestAX() {
        AX.requestTrust()
        AX.openSettings()
        Onboarding.shared.showAccessibilityHelper()
        watchSystemPrompt(.ax) { AXIsProcessTrusted() }
    }

    // MARK: Dictate

    /// Only notes whether the press that ended this recording was a tap or a hold (which of the two tasks it counts toward)
    func fnPress(down: Bool, held: Double) {
        guard step == .dictate, !down else { return }
        lastPressWasTap = held < 0.5
    }

    /// Every real recording start counts from scratch: note the text in the box right now (the new line goes after it) and the start time
    func recordingStarted() {
        guard step == .dictate else { return }
        dictBase = dictText; talkStart = Date(); talkEnd = nil
        listening = true
    }

    func recordingStopped() {
        guard step == .dictate, listening else { return }
        talkEnd = Date()
        listening = false
    }

    /// One line recorded on the "Dictate" step. intoBox: the wizard window is in front, and the text is written into the practice box here (after the text that was
    /// there when recording started); otherwise the user spoke in another app (the text was pasted there as usual), so just tick the task
    func dictationFinished(dir: URL, intoBox: Bool) {
        let said = (try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8))
            .map { ResultDraft(session: $0, dir: dir).units.filter { $0.kind == .speech }.map(\.text).joined(separator: "\n") } ?? ""
        let seconds = talkStart.map { (talkEnd ?? Date()).timeIntervalSince($0) } ?? 0
        talkStart = nil; listening = false
        guard !said.isEmpty else { return }
        let base = dictBase
        withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
            if intoBox { dictText = base.isEmpty ? said : base + (base.hasSuffix("\n") || base.hasSuffix(" ") ? "" : " ") + said }
            if lastPressWasTap { tapDone = true } else { holdDone = true }
            dictRate = Self.rate(said, seconds: seconds)
        }
    }

    /// Send the practice box's text: it becomes your own chat bubble and the box clears (so you can say another line)
    func sendDictation() {
        let t = dictText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dictSent.append(t); dictText = "" }
    }

    /// Characters (CJK) or words (other languages) per minute. Not shown when too short (under 1.5 s) or slower than typing, to avoid embarrassment
    static func rate(_ text: String, seconds: Double) -> Int? {
        guard seconds >= 1.5 else { return nil }
        var units = 0, inWord = false
        for ch in text {
            let cjk = ch.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) }
            if cjk { units += 1; inWord = false }
            else if ch.isLetter || ch.isNumber { if !inWord { units += 1; inWord = true } }
            else { inWord = false }
        }
        let perMinute = Int(Double(units) / seconds * 60)
        return perMinute >= 80 ? perMinute : nil
    }

    // MARK: Languages

    var uiLanguage: String {
        get { L.setting }
        set { L.setting = newValue; objectWillChange.send() }
    }

    /// Languages step: if none are selected yet, pre-check the system's languages for the user (visibly selected at a glance; at least one has to stay to continue)
    private func defaultSpokenLanguages() {
        guard Transcriber.spokenLanguages.isEmpty else { return }
        Transcriber.spokenLanguages = Self.recommendedLanguages
        objectWillChange.send()
    }

    /// Suggested languages: the system's preferred languages plus those of enabled keyboard input sources (a Chinese input method installed → suggest Chinese).
    /// Only the ones recognition supports (Transcriber.whisperLanguages), preferred languages first; English if none are left
    static let recommendedLanguages: [String] = {
        var codes: [String] = []
        func add(_ id: String) {
            guard var c = Locale.Language(identifier: id).languageCode?.identifier else { return }
            if c == "nb" || c == "nn" { c = "no" }   // Recognition uses "no"
            if Transcriber.whisperLanguages.contains(c), !codes.contains(c) { codes.append(c) }
        }
        Locale.preferredLanguages.forEach(add)
        let props = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                     kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        for src in (TISCreateInputSourceList(props, false)?.takeRetainedValue() as? [TISInputSource]) ?? [] {
            guard let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages) else { continue }
            let langs = Unmanaged<CFArray>.fromOpaque(p).takeUnretainedValue() as? [String] ?? []
            if let first = langs.first { add(first) }   // The first one is this input source's main language
        }
        return codes.isEmpty ? ["en"] : codes
    }()

    func toggleSpoken(_ code: String) {
        var list = Transcriber.spokenLanguages
        if let i = list.firstIndex(of: code) { list.remove(at: i) } else { list.append(code) }
        Transcriber.spokenLanguages = list
        objectWillChange.send()
    }
}

// MARK: - Colors (match the say.here website)

enum Palette {   // Also used by OnboardingPlan.swift
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    static let bg = dyn(0xFAF9F7, 0x0D0D0F)
    static let ink = dyn(0x16161A, 0xF2F2F4)
    static let muted = dyn(0x74747D, 0x8D8D97)
    static let soft = dyn(0xF2F0EC, 0x1C1C20)
    static let line = dyn(0xE6E3DE, 0x27272D)
    static let surface = dyn(0xFFFFFF, 0x161619)
    static let red = dyn(0xEE4136, 0xFF5449)
    static let green = Color(red: 0.2, green: 0.72, blue: 0.4)
    static let blue = dyn(0x4F74E3, 0x7B98F5)   // Only in sample illustrations (same family as the chat avatars)
    // The check / cross in the plan comparison and "Upgrade Now": a bit darker in light mode (readable on white, enough contrast), brighter in dark mode
    static let check = dyn(0x1F8A4C, 0x4CC97F)
    static let cross = dyn(0xCC3326, 0xFF6B5E)
}

// MARK: - Views

/// For screenshot previews (--onboarding-preview): the "Try it once" sample page drawn as if the mouse was just pressed; animations stop at a fixed moment (mid-wiggle)
@MainActor enum OnboardingPreview {
    static var pressed = false
    /// Which tab the "Talk & point" paste demo starts on (--demo-tab ai|chat|doc)
    static var demoTab: PasteLineDemoTab?
    static var frozenTime: Double?
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared

    var body: some View {
        VStack(spacing: 0) {
            ProgressHeader(section: model.step.section)
                .padding(.top, 34).padding(.horizontal, 40)
                .opacity(model.signInOnly ? 0 : 1)   // Opened only for sign-in: no progress to speak of
            Group {
                if model.step == .tryIt, model.tryResult != .none, let draft = model.tryDraft {
                    // Try it once succeeded: one line on the left, and on the right the very result card that pops up above the pill when recording ends (text and images mixed, exactly as in real use)
                    HStack(alignment: .center, spacing: 24) {
                        VStack(alignment: .leading, spacing: 12) {
                            StepText(title: L.t("onb.try.success"), body: "")
                            Text(model.tryResult == .pasted ? L.t("onb.try.successPasted") : L.t("onb.try.successCopied"))
                                .font(.system(size: 14)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(width: 236, alignment: .leading)
                        ResultEditor(draft: draft, onClose: { model.afterTry() }, maxBodyHeight: 250)
                    }
                } else if model.step == .plan {
                    OnboardingPlanView()   // Last screen: Free vs Pro comparison (full width)
                } else {
                    HStack(alignment: .center, spacing: 36) {
                        VStack(alignment: .leading, spacing: 0) { content }
                            .frame(width: 350, alignment: .leading)
                        Stage { visual }
                            .frame(width: 330, height: 300)
                            .overlay(alignment: .top) { if tryHere { TryHereTag().offset(y: -12) } }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 40)
            .id(model.step)   // The whole page fades in when the step changes
            .transition(.opacity)
            // Sign-in step, signed in: the "Help improve" row (full width, above "Back / Continue", so it's a single, unobtrusive line)
            if model.step == .signIn, account.signedIn, Features.contribute, Contribute.signedIn {
                ImproveRow(model: model).padding(.horizontal, 40).padding(.bottom, 18)
            }
            Footer(model: model).padding(.horizontal, 40).padding(.bottom, 26)
        }
        .frame(width: 800, height: 560)
        .background(Palette.bg)
        .foregroundStyle(Palette.ink)
        .animation(.easeInOut(duration: 0.25), value: model.step)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .welcome:
            StepText(title: L.t("onb.welcome.title"), body: L.t("onb.welcome.body"), kicker: L.t("onb.welcome.tagline"))
        case .signIn:
            SignInStep(model: model)
        case .microphone:
            StepText(title: L.t("onb.mic.title"), body: L.t("onb.mic.body"))
            if model.mic {
                Granted()
                Text(L.t("onb.mic.meter")).font(.system(size: 13)).foregroundStyle(Palette.muted).padding(.top, 14)
                if !model.micName.isEmpty {
                    Text(L.t("onb.mic.device", model.micName)).font(.system(size: 12)).foregroundStyle(Palette.muted).padding(.top, 4)
                }
                if model.micIsBluetooth {
                    Note(text: L.t("onb.mic.bluetooth"))
                    LinkButton(title: L.t("onb.mic.soundSettings")) {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
                    }
                }
            } else {
                Primary(title: model.micDenied ? L.t("onb.openSettings") : L.t("onb.mic.button")) { model.requestMic() }
                if model.micDenied { Note(text: L.t("onb.mic.denied")) }
                if model.promptElsewhere { ElsewhereHint() }
            }
        case .screen:
            // Like the other permission pages: below the explanation comes the permission button / "Allowed" first (the same distance from the text), extra notes go below the button
            // (the Accessibility page had a gap between button and text, while the screen recording page's button sat right against the note above; didn't look good)
            // "Recordings stay on your Mac": from the version where "Help improve" is on, it becomes "Recordings are saved on your Mac" (with the feature on, the old line is no longer true)
            StepText(title: L.t("onb.screen.title"), body: L.t(Features.contribute ? "onb.screen.bodySaved" : "onb.screen.body"))
            if model.screen {
                Granted()
            } else {
                Primary(title: L.t("onb.screen.button")) { model.requestScreen() }
                if model.promptElsewhere { ElsewhereHint() }
                // After turning it on, the system asks to "Quit & Reopen". Once the permission button has been clicked, this switches to the line below ("Turned it on but it still isn't detected? Reopen"),
                // rather than showing both (in long languages like German it doesn't fit on one screen and the title runs into the progress bar)
                if !model.screenAsked { Note(text: L.t("onb.screen.restart")) }
                if model.screenAsked {
                    Text(L.t("onb.screen.reopen")).font(.system(size: 12)).foregroundStyle(Palette.muted).padding(.top, 12)
                    HStack(spacing: 14) {
                        LinkButton(title: L.t("onb.reopen")) { model.relaunch() }
                        LinkButton(title: L.t("onb.openSettings")) { OnboardingModel.openScreenSettings() }
                    }
                }
            }
            // The "bypass the private window picker" confirmation only exists on macOS 15; macOS 14 doesn't ask, so don't make the user wait for a prompt that never comes
            if #available(macOS 15, *) { Note(text: L.t("onb.screen.warning")) }
        case .accessibility:
            StepText(title: L.t("onb.ax.title"), body: L.t("onb.ax.body"))
            if model.ax {
                Granted()
            } else {
                Primary(title: L.t("onb.ax.button")) { model.requestAX() }
                if model.promptElsewhere { ElsewhereHint() }
                Text(L.t("onb.ax.hint")).font(.system(size: 12)).foregroundStyle(Palette.muted).padding(.top, 12)
            }
        case .languages:
            LanguageStep(model: model)
        case .dictate:
            // Pure dictation, with one action highlighted: hold the record key to talk, let go.
            // On the right is a chat window with a real text field; "press once to start, again to stop" is just a small line, and the key can be changed right there (the same control as in Settings → Recording)
            // Basic / Advanced: the progress bar at the top already says "Dictate · Basic" and "Talk & point · Advanced", so it isn't repeated above the title
            // (one title, at most one line of explanation, the try-it on the right does the teaching)
            StepText(title: L.t("onb.dict.title2", Shortcuts.talk.display), body: L.t("onb.dict.body2"))
            if !model.ax {
                // Without Accessibility permission the record key doesn't work: offer a direct way to turn it on, not just a line of explanation
                VStack(alignment: .leading, spacing: 6) {
                    KeyText(text: L.t("onb.dict.needAX", Shortcuts.talk.display), size: 13).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    LinkButton(title: L.t("onb.dict.openAX") + " ›") { model.requestAX() }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.soft))
            } else {
                // The "Try it here" tag above the right panel already says where to try; "press once to start, again to stop" is covered in Settings and on the pill, so not repeated here
                TaskRow(done: model.holdDone, title: model.holdDone ? L.t("onb.dict.holdDone") : L.t("onb.dict.holdTask", Shortcuts.talk.display),
                        active: !model.holdDone)
                if let r = model.dictRate {
                    // The rate just now: how many times faster than typing (taken as 40 characters / words per minute)
                    HStack(spacing: 7) {
                        Image(systemName: "bolt.fill").font(.system(size: 11)).foregroundStyle(Palette.green)
                        Text(L.t("onb.dict.rate", r, max(2, Int((Double(r) / 40).rounded()))))
                            .font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.green.opacity(0.1)))
                    .padding(.top, 14)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            if Shortcuts.talk.usesFn, let other = FnKey.conflictingApp { Note(text: L.t("onb.fn.conflict", other)) }
            // "Change record key" on top, the key below: in some languages the label is long, and on one line the key box widening while recording a new key wouldn't fit.
            // No ViewThatFits switching between two layouts: switching rebuilds the key box, which cancels the new key being recorded
            VStack(alignment: .leading, spacing: 6) {
                // One size larger than in Settings
                Text(L.t("onb.fn.keyLabel")).font(.system(size: 13)).foregroundStyle(Palette.muted)
                ShortcutField(kind: .talk, large: true)
            }
            .padding(.top, 20)
            if let e = ShortcutCapture.shared.error, e.kind == .talk {
                Text(e.text).font(.system(size: 12)).foregroundStyle(Palette.red).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
            // The typing reminder (TypingNudge) isn't asked about in the wizard:
            // on by default; the reminder itself has "Don't Remind Me", and it can also be turned off in Settings → Shortcuts & Recording
        case .learn:
            // Dictate already covered "the result is pasted into the text field", so this only teaches Talk & point. The title has two lines:
            // "Talk & point" on the first, the two ways in a smaller size on the second, matching the two small tags in the practice area on the right (the title used to
            // mention only wiggling while the right had several, which didn't match); it fits on one line, not broken in the middle.
            // The block below follows whichever one the right side is practicing (LearnTip): for wiggle it's the most common mistake, "Don't hold the mouse button" (a held drag is recorded as a drag,
            // and in other apps it also selects or drags things away), very visible, with a small animation; for select it's "Just … as usual"
            VStack(alignment: .leading, spacing: 6) {
                Text(L.t("onb.point.title")).font(.system(size: 28, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text(L.t("onb.point.ways")).font(.system(size: 19, weight: .medium)).foregroundStyle(Palette.ink.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 18)
            LearnTip(task: model.learnTask)
                .id(model.learnTask == .done ? .point : model.learnTask)   // Fade between tasks (when done, back to "Don't hold the mouse button" without a flash)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.25), value: model.learnTask)
            // Once a wiggle is recognized: show beside it "what it looks like pasted into Claude" (users who saw "> Pointing at …" in an agent didn't know what it was),
            // then follow whichever one the practice area recognized most recently (pointing / selection).
            // Takes up its space from the start, just invisible: the two columns are center-aligned, so the left column growing when it appears would make the title jump up
            let pointed = model.learnTask != .point || model.learnJustDone
            PasteLineDemo(seen: model.learnSeen).padding(.top, 16)
                .opacity(pointed ? 1 : 0).offset(y: pointed ? 0 : 6)
                .accessibilityHidden(!pointed)
                .animation(.easeOut(duration: 0.3), value: pointed)
        case .tryIt:
            StepText(title: model.tryResult == .none ? L.t("onb.try.title") : L.t("onb.try.success"), body: "")
            if model.tryResult == .none {
                // No need to click into a text field first: you can record anywhere (web pages, designs, docs…). The text field only decides where the result goes:
                // in a text field it's pasted right away; otherwise a result card pops up above the pill. On the right is a sample web page to try it right here
                VStack(alignment: .leading, spacing: 12) {
                    NumberRow(n: 1, text: L.t("onb.try.step2", Shortcuts.talk.display))
                    NumberRow(n: 2, text: L.t("onb.try.pointAt"), quote: L.t("onb.try.say"))
                    // Part of step 2 (aligned with step 2's text): real users in the QQ group held the mouse button while wiggling on this step
                    NoHoldCallout().padding(.leading, 30)
                    NumberRow(n: 3, text: L.t("onb.try.step3"))
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L.t("onb.try.waiting")).font(.system(size: 13)).foregroundStyle(Palette.muted)
                }
                .padding(.top, 16)
            } else {
                Text(model.tryResult == .pasted ? L.t("onb.try.successPasted") : L.t("onb.try.successCopied"))
                    .font(.system(size: 14)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
            }
        case .plan: EmptyView()   // Drawn as a whole page (OnboardingPlanView)
        }
    }

    /// The right side can be tried directly (Dictate's chat box, Talk & point's practice area, Try it once's sample page)
    private var tryHere: Bool {
        switch model.step {
        case .dictate: return model.ax   // Without Accessibility the record key doesn't work, so don't say "try it here" yet
        case .learn: return true
        case .tryIt: return model.ax && model.tryResult == .none
        default: return false
        }
    }

    @ViewBuilder private var visual: some View {
        switch model.step {
        case .welcome: WelcomeVisual()
        case .signIn: SignInVisual()
        case .microphone: MeterVisual(level: model.mic ? model.level : 0, active: model.mic)
        case .screen: DialogVisual(granted: model.screen)
        case .accessibility: SwitchVisual(on: model.ax)
        case .languages: GlobeVisual()
        case .dictate: DictateVisual(model: model)
        case .learn: LearnPointVisual(model: model)   // Practice here that "wiggling is pointing" (no mouse button needed), and tune the sensitivity along the way
        case .tryIt: model.tryResult == .none ? AnyView(TryPageVisual()) : AnyView(SuccessVisual())
        case .plan: EmptyView()   // Drawn as a whole page (OnboardingPlanView)
        }
    }
}

private struct ProgressHeader: View {
    var section: Int
    var body: some View {
        let titles = [L.t("onb.section.start"), L.t("onb.section.permissions"), L.t("onb.section.setup"),
                      L.t("onb.section.dictate"), L.t("onb.section.point")]
        // The Dictate and Talk & point segments get "Basic / Advanced"; if it doesn't fit (long labels in some languages), just the plain name
        let levels: [Int: String] = [3: L.t("onb.level.basicShort"), 4: L.t("onb.level.advancedShort")]
        HStack(spacing: 8) {
            ForEach(titles.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 7) {
                    Capsule().fill(i <= section ? Palette.ink : Palette.line).frame(height: 3)
                    let title = { (t: String) in
                        Text(t).font(.system(size: 11, weight: i == section ? .semibold : .regular))
                            .foregroundStyle(i == section ? Palette.ink : Palette.muted)
                    }
                    if let level = levels[i] {
                        // The "Basic / Advanced" version only when it fits on one line; otherwise the plain name as before (long ones still wrap)
                        ViewThatFits(in: .horizontal) { title(titles[i] + " · " + level).lineLimit(1).fixedSize(); title(titles[i]) }
                    } else {
                        title(titles[i])
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct Footer: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared
    var body: some View {
        HStack {
            if model.step != .welcome, !(model.step == .signIn && model.signInOnly) {
                Button(L.t("onb.back")) { model.back() }.buttonStyle(QuietButton())
            }
            Spacer()
            if canSkip, !ready {
                Button(L.t("onb.skip")) { model.next() }.buttonStyle(QuietButton())
            }
            switch model.step {
            // Only one solid ink button per page at a time: the one to click now. While a permission button on the page still needs clicking, "Continue" is gray at first;
            // before the try-it recording, the bottom right is just an unobtrusive "Skip for Now" (the task is to hold fn and point at that button).
            // Bright red (the brand gradient) is reserved for occasional spots like upgrade entry points; on every wizard step it would be too loud
            case .welcome: Button(L.t("onb.start")) { model.next() }.buttonStyle(InkButton())
            case .tryIt:
                if model.tryResult == .none {
                    Button(L.t("onb.skip")) { model.afterTry() }.buttonStyle(QuietButton())
                } else {
                    Button(L.t(OnboardingModel.planStepApplies ? "onb.continue" : "onb.done")) { model.afterTry() }.buttonStyle(InkButton())
                }
            case .plan: Button(L.t("onb.plan.start")) { Onboarding.shared.finish() }.buttonStyle(InkButton())
            default: Button(L.t("onb.continue")) { model.next() }.buttonStyle(InkButton()).disabled(!ready)
            }
        }
    }
    private var ready: Bool {
        switch model.step {
        case .microphone: return model.mic
        case .screen: return model.screen
        case .accessibility: return model.ax
        case .signIn: return account.signedIn || account.signInServiceDown   // Sign-in can't be skipped (when the sign-in service is unreachable you can go on for now)
        case .languages: return !Transcriber.spokenLanguages.isEmpty   // At least one language you speak
        // Share / don't share: pick one (a preselected choice is recorded on "Continue"). Not signed in (signed out while the wizard sat on this step): can't choose, may go straight on
        default: return true
        }
    }
    /// Microphone and Accessibility can be skipped for now (the app works without them, with fewer features); screen recording is required
    private var canSkip: Bool { model.step == .microphone || model.step == .accessibility }
}

// MARK: Small components

private struct StepText: View {
    var title: String
    var text: String
    var kicker: String? = nil

    init(title: String, body: String, kicker: String? = nil) { self.title = title; self.text = body; self.kicker = kicker }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let kicker { Text(kicker).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.red) }
            KeyText(text: title, size: 28, accent: true).font(.system(size: 28, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            if !text.isEmpty {
                Text(text).font(.system(size: 15)).foregroundStyle(Palette.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 18)
    }
}

private struct Granted: View {
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.green)
            Text(L.t("onb.granted")).font(.system(size: 14, weight: .medium))
        }
        .padding(.top, 14)   // The same distance from the explanation above as the permission button (the same on every permission page)
    }
}

/// "Don't see the macOS prompt? … it may have opened on another screen" (several displays, permission button clicked but no result for a while)
private struct ElsewhereHint: View {
    var body: some View {
        Label(L.t("onb.promptElsewhere"), systemImage: "rectangle.on.rectangle")
            .font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.red)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 12)
    }
}

private struct Note: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Palette.muted).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.soft))
            .padding(.top, 14)
    }
}

private struct Primary: View {
    var title: String
    var action: () -> Void
    var body: some View { Button(title, action: action).buttonStyle(InkButton()).padding(.top, 14) }
}

private struct LinkButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) { Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.red) }
            .buttonStyle(.plain).padding(.top, 8)
    }
}

private struct TaskRow: View {
    var done: Bool
    var title: String
    var active: Bool
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Palette.green : (active ? Palette.ink : Palette.line))
            KeyText(text: title, size: 14).font(.system(size: 14, weight: active ? .semibold : .regular))
                .foregroundStyle(done || active ? Palette.ink : Palette.muted)
        }
    }
}

private struct NumberRow: View {
    var n: Int
    var text: String
    var quote: String? = nil   // The line to say: a block of its own with a red bar on the left (like "Try saying" on the right of the Dictate page)
    var body: some View {
        // The text has a line break: the first line is what to do on this step, the rest is extra explanation (spaced a little apart, lighter color).
        // The number is red on a light-red background (the left side being all pure black was a bit irritating)
        let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.red)
                .frame(width: 20, height: 20).background(Circle().fill(Palette.red.opacity(0.12)))
            VStack(alignment: .leading, spacing: 5) {
                KeyText(text: parts.first ?? text, size: 14).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                if let quote {
                    Text(quote).font(.system(size: 14, weight: .semibold)).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 11).padding(.vertical, 2)
                        .overlay(alignment: .leading) { Capsule().fill(Palette.red).frame(width: 3) }
                        .padding(.top, 2)
                }
                if parts.count > 1 {
                    Text(parts[1]).font(.system(size: 13)).foregroundStyle(Palette.muted).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The block on the right you can try directly: a small "Try it here" tag on its top edge
private struct TryHereTag: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "hand.point.down.fill").font(.system(size: 10))
            Text(L.t("onb.tryHere")).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(Palette.red)
        .padding(.horizontal, 11).frame(height: 24)
        .background(Capsule().fill(Palette.red.opacity(0.1)))
        .background(Capsule().fill(Palette.bg))   // Opaque: covers the stage border beneath it
        .overlay(Capsule().strokeBorder(Palette.red.opacity(0.35), lineWidth: 1))
        .fixedSize()
    }
}

private struct LanguageStep: View {
    @ObservedObject var model: OnboardingModel
    private let common = ["en", "zh", "ja", "ko", "es", "fr", "de", "pt", "it", "ru", "ar", "hi", "id", "vi", "th", "tr"]
    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: Transcriber.languageChoices().map { ($0.code, $0.name) })
        let chosen = Set(Transcriber.spokenLanguages)
        let name = { (c: String) in (names[c] ?? c).components(separatedBy: " (").first ?? c }
        // The suggested group goes on top (from the system languages and input sources, already checked for the user on entering this step); below are other common ones,
        // plus any that are selected but in neither group (e.g. Dutch chosen earlier in Settings): selected ones are always visible
        let recommended = OnboardingModel.recommendedLanguages
        let others = common.filter { !recommended.contains($0) }
            + Transcriber.spokenLanguages.filter { !common.contains($0) && !recommended.contains($0) }
        VStack(alignment: .leading, spacing: 0) {
            Text(L.t("onb.lang.title")).font(.system(size: 28, weight: .semibold)).padding(.bottom, 16)
            Text(L.t("onb.lang.app")).font(.system(size: 13, weight: .semibold))
            Picker("", selection: Binding(get: { model.uiLanguage }, set: { model.uiLanguage = $0 })) {
                Text(L.t("menu.uiLanguageAuto")).tag("auto")
                ForEach(L.languages, id: \.code) { Text($0.name).tag($0.code) }
            }
            .labelsHidden().fixedSize().padding(.top, 6)   // Left edge aligned with "App language" above (in a fixed-width frame the system centers the pop-up)
            Text(L.t("onb.lang.spoken")).font(.system(size: 13, weight: .semibold)).padding(.top, 18)
            Text(L.t("onb.lang.spokenPick")).font(.system(size: 12)).foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            groupLabel(L.t("onb.lang.recommended")).padding(.top, 12)
            FlowChips(items: recommended.map { ($0, name($0)) }, chosen: chosen) { model.toggleSpoken($0) }
                .padding(.top, 6)
            groupLabel(L.t("onb.lang.more")).padding(.top, 12)
            FlowChips(items: others.map { ($0, name($0)) }, chosen: chosen) { model.toggleSpoken($0) }
                .padding(.top, 6)
        }
    }

    private func groupLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.muted)
    }
}

/// Rows of tappable language chips
private struct FlowChips: View {
    var items: [(String, String)]
    var chosen: Set<String>
    var toggle: (String) -> Void
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.0) { code, name in
                let on = chosen.contains(code)
                Button { toggle(code) } label: {
                    // Selected: ink background + check mark, so it's obvious at a glance which are selected
                    HStack(spacing: 4) {
                        if on { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                        Text(name).font(.system(size: 12, weight: on ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.75)
                    }
                        .padding(.horizontal, 9).padding(.vertical, 5).frame(maxWidth: .infinity)
                        .background(Capsule().fill(on ? Palette.ink : Palette.soft))
                        .foregroundStyle(on ? Palette.bg : Palette.ink)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Step 2: sign in (can't be skipped). In the browser, pick a Google account or get a code by email; when done the browser jumps back automatically (see Account).
/// Once signed in, the "Help improve" row (ImproveRow) sits below
private struct SignInStep: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared

    var body: some View {
        StepText(title: L.t(account.signedIn ? "onb.signin.done" : "onb.signin.title"), body: L.t("onb.signin.body"))
        if account.signedIn {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.green).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.user?.email ?? account.user?.name ?? L.t("account.signedIn")).font(.system(size: 14, weight: .medium))
                    if let line = PlanText.short(account.plan) {
                        Text(line).font(.system(size: 12.5)).foregroundStyle(Palette.muted)
                    }
                }
            }
        } else if account.exchanging {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L.t("onb.signin.finishing")).font(.system(size: 13)).foregroundStyle(Palette.muted)
            }
        } else if account.waiting {
            Note(text: L.t("account.waiting"))
            HStack(spacing: 16) {
                LinkButton(title: L.t("onb.signin.reopen")) { account.signIn() }
                LinkButton(title: L.t("account.cancel")) { account.cancelSignIn() }
            }
        } else {
            SignInButtons(width: 250, height: 38, google: { account.signIn(method: "google") }, email: { account.signIn(method: "email") })
        }
        if account.signInServiceDown, !account.signedIn, !account.exchanging {
            // Sign-in service unreachable (not live yet, offline): say plainly that it can't be reached and offer "Retry" (probe again). The sign-in buttons stay: this step can't be skipped,
            // and hiding them after one offline moment or one timeout would leave the user unable to sign in once the network is back (review); use on-device transcription for now, sign in later in Settings → Account
            Note(text: L.t("onb.signin.serviceDown2"))
            HStack(spacing: 8) {
                LinkButton(title: L.t("plan.retry")) { Task { await account.probeSignInService() } }.disabled(account.probingSignIn)
                if account.probingSignIn { ProgressView().controlSize(.small).padding(.top, 8) }
            }
        }
        // The message for failing to connect during sign-in (token exchange 404, offline) says the same as the note above: don't repeat it while the note is shown
        if let e = account.error, !account.signedIn, !(account.signInServiceDown && !account.exchanging && e == L.t("account.serviceDown2")) {
            Text(e).font(.system(size: 12.5)).foregroundStyle(Palette.red).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
    }
}

/// Right side of the sign-in step: an account card. Before sign-in an empty avatar and placeholder lines; after, the avatar initial, the email and the trial days
private struct SignInVisual: View {
    @ObservedObject private var account = Account.shared

    var body: some View {
        let signedIn = account.signedIn
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(Palette.soft).frame(width: 64, height: 64)
                if signedIn {
                    Text(String((account.user?.name ?? account.user?.email ?? "?").prefix(1)).uppercased())
                        .font(.system(size: 26, weight: .semibold))
                } else {
                    Image(systemName: "person.fill").font(.system(size: 26)).foregroundStyle(Palette.line)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if signedIn {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(Palette.green)
                        .background(Circle().fill(Palette.surface)).offset(x: 2, y: 2)
                }
            }
            if signedIn {
                Text(account.user?.email ?? "").font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
            } else {
                VStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 140, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 96, height: 8)
                }
                .frame(height: 16)
            }
            HStack(spacing: 6) {
                Circle().fill(Palette.red).frame(width: 6, height: 6)
                Text(signedIn ? PlanText.short(account.plan) ?? L.t("account.signedIn") : L.t("onb.signin.badge"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Palette.soft))
        }
        .padding(.vertical, 28).frame(width: 240)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.line))
        .animation(.easeInOut(duration: 0.25), value: signedIn)
    }
}

// MARK: Button styles

/// Primary button: solid ink with light text. Disabled: gray background, gray text (it used to be translucent ink, hard to tell apart from the permission button to click on the page).
/// Buttons and pills in illustrations are drawn as light outlined sketches, so they don't get mixed up with it
private struct InkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(label: configuration.label, pressed: configuration.isPressed) }

    private struct Face<L: View>: View {
        var label: L
        var pressed: Bool
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            label.font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 20).padding(.vertical, 9)
                .foregroundStyle(enabled ? Palette.bg : Palette.muted)
                .background {
                    if enabled {
                        Capsule().fill(Palette.ink)
                    } else {
                        Capsule().fill(Palette.soft).overlay(Capsule().strokeBorder(Palette.line))
                    }
                }
                .opacity(pressed ? 0.8 : 1)
                .contentShape(Capsule())
        }
    }
}

private struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.muted)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: Small animations on the right (all drawn in code, animated)

private struct Stage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ZStack { content }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Palette.soft))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// A small window where the pointer draws a red trail around a button, with the recording pill below
private struct WelcomeVisual: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Palette.surface).frame(width: 250, height: 170)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.line))
                    .offset(y: -22)
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 150, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 190, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 120, height: 8)
                    // Buttons in illustrations are drawn as light outlined sketches: they mustn't compete with the real button to click at the bottom right. The text follows the app language (the Chinese UI used to show the English "Submit" here too)
                    Text(L.t("onb.learn.sampleButton")).font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.muted)
                        .padding(.horizontal, 11).padding(.vertical, 4)
                        .overlay(Capsule().strokeBorder(Palette.line, lineWidth: 1.2)).padding(.top, 6)
                }
                .frame(width: 210, alignment: .leading).offset(y: -28)
                LaserTrail(t: t, center: CGPoint(x: 135, y: 145))
                MiniPill(t: t).offset(y: 112)
            }
        }
    }
}

/// Red comet tail: the trail of the last 0.35 s, thicker where newer
private struct LaserTrail: View {
    var t: Double
    var center: CGPoint
    var body: some View {
        Canvas { ctx, size in
            func p(_ s: Double) -> CGPoint {
                CGPoint(x: size.width / 2 - 165 + center.x + 26 * sin(s * 7.3) + 10 * sin(s * 13),
                        y: size.height / 2 - 150 + center.y + 9 * cos(s * 9.1))
            }
            let n = 24
            for i in 0..<n {
                let a = t - 0.35 * Double(n - i) / Double(n), b = t - 0.35 * Double(n - i - 1) / Double(n)
                var path = Path(); path.move(to: p(a)); path.addLine(to: p(b))
                let w = 0.6 + 3.2 * Double(i) / Double(n)
                ctx.stroke(path, with: .color(Palette.red.opacity(0.25 + 0.75 * Double(i) / Double(n))),
                           style: StrokeStyle(lineWidth: w, lineCap: .round))
            }
            let head = p(t)
            ctx.fill(Path(ellipseIn: CGRect(x: head.x - 3, y: head.y - 3, width: 6, height: 6)), with: .color(Palette.red))
        }
    }
}

/// The recording pill in illustrations: drawn as a light outlined sketch (the real pill is black, but in the wizard solid black things get taken for buttons to click)
private struct MiniPill: View {
    var t: Double
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Palette.red).frame(width: 6, height: 6).opacity(0.6 + 0.4 * sin(t * 4))
            HStack(spacing: 2) {
                ForEach(0..<11, id: \.self) { i in
                    Capsule().fill(Palette.muted)
                        .frame(width: 2, height: Self.barHeight(t, i) * 0.8)
                }
            }
            .frame(height: 13)
        }
        .padding(.horizontal, 10).frame(height: 24)
        .background(Capsule().fill(Palette.surface))
        .overlay(Capsule().strokeBorder(Palette.line, lineWidth: 1.2))
    }

    /// Height of the i-th wave bar (a separate function with explicit types: inside .frame, Xcode 16's compiler couldn't infer it and reported "unable to type-check this expression in reasonable time")
    static func barHeight(_ t: Double, _ i: Int) -> CGFloat {
        let k = Double(i)
        let wave: Double = abs(sin(t * 5 + k * 0.8))
        let envelope: Double = 0.5 + 0.5 * sin(k / 10 * Double.pi)
        return CGFloat(3 + 12 * wave * envelope)
    }
}

/// Microphone: a fixed microphone on top, and below it a row of level bars growing and shrinking inside a fixed-height frame (the mic used to hang below the bars,
/// so whenever the level changed, the row's height changed and the mic jumped up and down)
private struct MeterVisual: View {
    var level: Double
    var active: Bool
    var body: some View {
        VStack(spacing: 26) {
            ZStack {
                Circle().fill(active ? Palette.red.opacity(0.1) : Palette.surface)
                Circle().strokeBorder(active ? Palette.red.opacity(0.25) : Palette.line, lineWidth: 1)
                Image(systemName: "mic.fill").font(.system(size: 26)).foregroundStyle(active ? Palette.red : Palette.muted)
            }
            .frame(width: 72, height: 72)
            TimelineView(.animation) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                HStack(spacing: 4) {
                    ForEach(0..<19, id: \.self) { i in
                        let edge = sin(Double(i + 1) / 20 * .pi)
                        let wobble = 0.65 + 0.35 * abs(sin(t * 6 + Double(i) * 0.9))
                        Capsule().fill(active ? Palette.red : Palette.line)
                            .frame(width: 5, height: 5 + 59 * CGFloat(level * edge * wobble))
                    }
                }
                .animation(.easeOut(duration: 0.1), value: level)
                .frame(height: 64)   // Fixed height: the bars grow and shrink symmetrically inside, and the mic above stays put
            }
        }
    }
}

/// Draws what a macOS permission prompt looks like, highlighting "Allow"
private struct DialogVisual: View {
    var granted: Bool
    var body: some View {
        TimelineView(.animation) { tl in
            let pulse = 0.5 + 0.5 * sin(tl.date.timeIntervalSinceReferenceDate * 3)
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 9).fill(Color.blue.opacity(0.85)).frame(width: 40, height: 40)
                    .overlay(Image(systemName: "hand.raised.fill").foregroundStyle(.white))
                RoundedRectangle(cornerRadius: 3).fill(Palette.ink.opacity(0.75)).frame(width: 190, height: 9)
                RoundedRectangle(cornerRadius: 3).fill(Palette.ink.opacity(0.75)).frame(width: 150, height: 9)
                RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 180, height: 7).padding(.top, 4)
                RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 160, height: 7)
                Text(granted ? "✓" : L.t("onb.visual.allow")).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 200, height: 26).background(Capsule().fill(granted ? Palette.green : Color.blue))
                    .overlay(Capsule().strokeBorder(Palette.red.opacity(granted ? 0 : pulse), lineWidth: 3).padding(-5))
                    .padding(.top, 6)
                Capsule().fill(Palette.line).frame(width: 200, height: 26)
            }
            .padding(18)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.line))
            .overlay(alignment: .bottomTrailing) {
                if !granted {
                    Text(L.t("onb.screen.dialogHint")).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 5).background(Capsule().fill(Palette.red)).offset(x: 24, y: -42)
                }
            }
        }
    }
}

/// What the Accessibility list in System Settings looks like: a Say Here row with its switch on. Other app names follow the app language (as System Settings shows them)
private struct SwitchVisual: View {
    var on: Bool
    var body: some View {
        VStack(spacing: 0) {
            row(name: L.t("onb.visual.scriptEditor"), on: true, highlight: false)
            Divider()
            row(name: "Say Here", on: on, highlight: true)
            Divider()
            row(name: L.t("onb.visual.terminal"), on: true, highlight: false)
        }
        .frame(width: 250)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.line))
    }
    private func row(name: String, on: Bool, highlight: Bool) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6).fill(highlight ? Palette.red : Palette.line).frame(width: 24, height: 24)
                .overlay(Image(systemName: highlight ? "waveform" : "app").font(.system(size: 11)).foregroundStyle(highlight ? Color.white : Palette.muted))
            Text(name).font(.system(size: 13, weight: highlight ? .semibold : .regular))
            Spacer()
            Capsule().fill(on ? Color.blue : Palette.line).frame(width: 34, height: 20)
                .overlay(Circle().fill(.white).padding(2).offset(x: on ? 7 : -7))
                .animation(.spring(response: 0.3), value: on)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(highlight && !on ? Palette.red.opacity(0.08) : Color.clear)
    }
}

/// The record shortcut's keycap (fn by default): sinks and turns red when pressed
private struct KeyVisual: View {
    var down: Bool
    var body: some View {
        let key = Shortcuts.talk
        VStack(alignment: .leading, spacing: 4) {
            if key == .fn { Image(systemName: "globe").font(.system(size: 22)) }
            Text(key.display).font(.system(size: 30, weight: .medium)).lineLimit(1).minimumScaleFactor(0.4)
        }
        .foregroundStyle(down ? Color.white : Palette.ink)
        .frame(width: 118, height: 118, alignment: .bottomLeading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 22).fill(down ? Palette.red : Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Palette.line, lineWidth: 1))
        .shadow(color: .black.opacity(down ? 0.05 : 0.18), radius: down ? 2 : 10, y: down ? 1 : 7)
        .scaleEffect(down ? 0.94 : 1)
        .animation(.spring(response: 0.2, dampingFraction: 0.7), value: down)
    }
}

/// How to use: the practice area. Two small tasks on top (wiggle, select text), each ticked when done;
/// in the area a selectable line of text; wiggling uses the same detection as recording and draws the same trail, and selecting shows what was selected. Clicks aren't recorded, so they aren't practiced here.
/// Below is the sensitivity slider (the same setting as Settings → Pointing), to tune while trying. No recording, no screenshots
private struct LearnPointVisual: View {
    @ObservedObject var model: OnboardingModel
    @State private var sensitivity = PointerSensitivity.value
    @State private var selectionNote: (text: String, t: Double)?   // Top-right note "Got it: selected “…”"
    @State private var lastSelectAt = -Double.infinity   // When text was last selected: dragging to select while held doesn't count as "wiggling with the mouse button held"

    var body: some View {
        let task = model.learnTask
        VStack(alignment: .leading, spacing: 0) {
            // The two small tags show progress: the current one stands out, done ones get a check, later ones are faded
            HStack(spacing: 6) {
                chip(L.t("onb.learn.chipPoint"), .point)
                chip(L.t("onb.learn.chipSelect"), .select)
            }
            .padding(.bottom, 8)
            // Only the current one goes in the area: the blank area to wiggle in (dot grid) / the line to select, with a line above saying what to do
            PointerTryArea(height: 172, practice: true, dots: task == .point,
                           onPoint: { model.learnPointRecognized() },
                           onPressedDrag: { wiggle, pressStart in model.learnPressedDrag(wiggle: wiggle, selected: lastSelectAt >= pressStart) },
                           note: selectionNote) {
                target(task)
                    .id(task)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 8) {
                Text(L.t("sensitivity.low")).font(.system(size: 11.5)).foregroundStyle(Palette.muted)
                Slider(value: Binding(get: { sensitivity }, set: { sensitivity = $0; PointerSensitivity.value = $0 }), in: 0...1)
                    .controlSize(.small).tint(Palette.ink)
                Text(L.t("sensitivity.high")).font(.system(size: 11.5)).foregroundStyle(Palette.muted)
            }
            .padding(.top, 10)
            Text(L.t("sensitivity.title") + " · " + PointerSensitivity.label(sensitivity))
                .font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1).truncationMode(.tail)
                .padding(.top, 4)
        }
        .padding(14)
        .animation(.easeOut(duration: 0.25), value: model.learnTask)
        .animation(.easeOut(duration: 0.2), value: model.learnJustDone)
        .animation(.easeOut(duration: 0.2), value: model.learnPressedHint)
        .animation(.easeOut(duration: 0.2), value: model.learnDragHint)
    }

    @ViewBuilder private func target(_ task: OnboardingModel.LearnTask) -> some View {
        VStack(spacing: 12) {
            switch task {
            case .point:
                IconView(icon: .pointer, size: 22, color: model.learnPressedHint ? Palette.red : MP.faint)
                // Wiggled with the mouse button held: that line becomes the prominent hint (the same text as the try area in Settings → Pointing)
                if model.learnPressedHint { pressedHint } else { instruction(L.t("onb.learn.doPoint")) }
            case .select:
                // Held and wiggled while selecting, or selected by double-click: the hint goes above the instruction
                if model.learnPressedHint { pressedHint } else if model.learnDragHint { dragHint }
                // Just one line (two lines is too many): the instruction itself is the line to select
                selectableLine(L.t("onb.learn.doSelect")) { model.learnTextSelected($0) }
            case .done:
                // After both are done the practice area still works: holding the mouse button and wiggling back and forth, or selecting
                // by double-click, shows the hint too (at the very top, with the checks hidden first so it fits)
                if model.learnPressedHint {
                    pressedHint
                } else if model.learnDragHint {
                    dragHint
                } else {
                    ZStack {
                        Circle().fill(Palette.green)
                        IconView(icon: .check, size: 11, color: .white, weight: 1.8)
                    }
                    .frame(width: 24, height: 24)
                }
                selectableLine(L.t("onb.learn.allDone")) { model.learnTextSelected($0) }   // After finishing, this line can be selected too (the user may want to play some more)
            }
        }
        // Leave room at the top for the top-right "Got it: …" line, so it doesn't sit on the text
        .padding(.horizontal, 18).padding(.top, 22).padding(.bottom, 8)
    }

    /// "No need to hold the mouse button. Just let go and wiggle the pointer.": red with a light-red background, very visible
    private var pressedHint: some View { hint(L.t("main.ptr.tryPressed")) }
    /// "Only dragging to select gets recorded. Double-clicking doesn't.": as visible as the one above
    private var dragHint: some View { hint(L.t("onb.learn.dragHint")) }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.red)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.red.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.red.opacity(0.3), lineWidth: 1))
            .transition(.opacity)
    }

    /// A selectable line (same size and color as the instruction, centered): drag-selecting two or more characters shows "Got it: selected “…”"
    /// at the top right, then calls selected. Only drag selection counts (OnboardingModel.selectGesture: like recording, it looks at whether the
    /// press dragged). Double- and triple-click word selection are clicks, which recording doesn't record, so the practice area doesn't tick them
    /// either (what's taught must match real recording); it hints "Only dragging to select gets recorded. Double-clicking doesn't." instead
    /// (OnboardingModel.learnClickSelected). Keyboard selection and ⇧-click aren't recorded either: they don't count and get no hint
    private func selectableLine(_ text: String, selected: @escaping (String) -> Void) -> some View {
        SelectableText(text: text, size: 13.5, weight: .medium, center: true) { s, gesture in
            if !s.isEmpty { lastSelectAt = Date().timeIntervalSinceReferenceDate }   // Text selected by dragging while held: no hint for this press
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            switch gesture {
            case .clickSelect:
                if !t.isEmpty { model.learnClickSelected() }
            case .drag:
                guard s.count >= 2, !t.isEmpty else { return }
                showNote(t)
                selected(t)
            case .other:
                break
            }
        }
        .frame(height: 22)
    }

    /// The top-right "Got it: …" is written as in a real recording: Select “…”
    private func showNote(_ t: String) {
        func short(_ t: String) -> String { (t.count > 10 ? String(t.prefix(10)) + "…" : t).replacingOccurrences(of: "\n", with: " ") }
        selectionNote = (L.t("main.ptr.trySelected", short(t)), Date().timeIntervalSinceReferenceDate)
    }

    private func instruction(_ text: String) -> some View {
        Text(text).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Palette.ink)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    private func chip(_ title: String, _ task: OnboardingModel.LearnTask) -> some View {
        let done = task.rawValue < model.learnTask.rawValue || (task == model.learnTask && model.learnJustDone)
        let current = task == model.learnTask && !done
        // Current one: solid ink (like the selected chips in the Languages step); done ones: green check; later ones: faded
        return HStack(spacing: 5) {
            ZStack {
                Circle().strokeBorder(done ? Color.clear : (current ? Palette.bg.opacity(0.8) : Palette.line), lineWidth: 1.2)
                if done {
                    Circle().fill(Palette.green)
                    IconView(icon: .check, size: 8, color: .white, weight: 1.6)
                }
            }
            .frame(width: 14, height: 14)
            Text(title).font(.system(size: 11.5, weight: done || current ? .semibold : .regular))
                .foregroundStyle(current ? Palette.bg : done ? Palette.ink : Palette.muted).lineLimit(1)
        }
        .padding(.horizontal, 9).frame(height: 24)
        .background(Capsule().fill(current ? Palette.ink : Palette.surface))
        .overlay(Capsule().strokeBorder(current ? Color.clear : Palette.line, lineWidth: 1))
        .opacity(done || current ? 1 : 0.55)
    }
}

/// The left block of "Talk & point": follows whichever one is being practiced on the right. Wiggle (and after both are done) is "Don't hold the mouse button"
/// (the most common mistake, with a small animation); select is "Just … as usual" (not a warning, so a neutral look)
private struct LearnTip: View {
    var task: OnboardingModel.LearnTask
    var body: some View {
        switch task {
        case .point, .done: NoHoldCallout()
        case .select: plain("character.cursor.ibeam", L.t("onb.learn.tipSelect"))
        }
    }

    private func plain(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 20)).foregroundStyle(Palette.ink.opacity(0.7))
                .frame(width: 56, height: 40)
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.soft))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// Demo tab (for wizard preview images)
enum PasteLineDemoTab: Int { case ai, chat, doc }

/// "Talk & point": once the practice area recognizes something, show what it looks like pasted, following whatever the right side recognized most recently
/// (wiggle is "Pointing at …", select is "Select “…”" with the text actually selected). Several tabs: AI (with the "> Pointing at … (… screenshot: path)" line),
/// chat apps (Slack, 飞书 (Lark) and the like: just what was said, marked "(image 1)", screenshots attached after), docs (Notes, Word, 微信 (WeChat) and the like: speech and screenshots in order).
/// All built with the real generators (SessionWriter.markdown, Clipboard.readableText, Clipboard.Rich), not hand-written: when the format changes, the demo follows
private struct PasteLineDemo: View {
    enum Tab: Int, CaseIterable { case ai, chat, doc }
    typealias Seen = OnboardingModel.LearnSeen
    typealias Sample = (md: String, blocks: [[Clipboard.Line]])
    var seen: Seen
    @State private var tab: Tab = OnboardingPreview.demoTab.flatMap { Tab(rawValue: $0.rawValue) } ?? .ai

    /// Computed samples (by recognized action + app language): not recomputed on redraw, only once when the recognized action (or the language) changes
    @MainActor private static var cache: [String: Sample] = [:]

    @MainActor static func sample(_ seen: Seen) -> Sample {
        let key = L.code + "\u{1}" + "\(seen)"
        if let s = cache[key] { return s }
        if cache.count > 16 { cache.removeAll() }   // The selected text differs every time: don't let the cache keep growing
        let s = make(seen)
        cache[key] = s
        return s
    }

    /// Sample recording: this action done in the practice area with nothing said (in this step the user only moves the mouse,
    /// so the demo doesn't make up a sentence); the transcript is empty, as in a real recording with no speech. Events are built the way InputTracker fills them in a real recording:
    /// wiggle is point (no name can be read where it points); select is drag (the selected text is in the screenshot entry, as in PostProcessor)
    @MainActor private static func make(_ seen: Seen) -> Sample {
        let dir = Storage.sessionsRoot.appendingPathComponent("…")
        var frame = KeyFrame(eventIndex: 0, file: dir.appendingPathComponent("1.jpg"))
        var ev: InputEvent
        switch seen {
        case .point:
            ev = InputEvent(kind: .point, t: 3, x: 0.5, y: 0.5)
            ev.endT = 4
        case .select(let text):
            ev = InputEvent(kind: .drag, t: 3, x: 0.4, y: 0.5, button: "left")
            ev.endT = 4; ev.endX = 0.6; ev.endY = 0.5
            frame.selectedText = text
        }
        ev.app = "Say Here"
        let md = SessionWriter.markdown(dir: dir, events: [ev], keep: [0], frames: [0: frame],
                                        transcript: TranscriptOutput(language: nil, model: "demo", prompt: nil, segments: []),
                                        transcriptError: nil)
        // Home directory written as ~ (the demo doesn't show the user name; a real paste still has the full path)
        let shown = PasteController.withoutFooter(md.trimmingCharacters(in: .whitespacesAndNewlines))
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return (shown, Clipboard.parse(md))
    }

    /// Placeholders: height taken from the tallest of all possibilities, so switching to another one doesn't make the text below or the left column's title jump
    /// (a selection is at most the whole line in the practice area: two whole lines as placeholders)
    @MainActor private static var reserve: [Seen] {
        let lines = [L.t("onb.learn.doSelect"), L.t("onb.learn.allDone")]
        return [.point] + lines.map { .select($0) }
    }

    var body: some View {
        let sample = Self.sample(seen)
        VStack(alignment: .leading, spacing: 7) {
            // Title on one line, the three tabs on another: in some languages the title and tab names are both long and don't fit on one line
            Text(L.t("onb.learn.demoTitle")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.muted)
            HStack(spacing: 6) { ForEach(Tab.allCases, id: \.self) { t in chip(t) } }
            // The three tabs and all the actions have the same height (the tallest; the invisible ones only hold space): switching tabs or actions doesn't make the text below jump
            ZStack(alignment: .topLeading) {
                ForEach(Tab.allCases, id: \.self) { t in
                    ForEach(Array(Self.reserve.enumerated()), id: \.offset) { _, s in
                        preview(t, Self.sample(s), kind: s).hidden().accessibilityHidden(true)
                    }
                    preview(t, sample, kind: seen).opacity(t == tab ? 1 : 0).accessibilityHidden(t != tab)
                }
            }
            // The demo has just that one action and no speech (in this step the user only moves the mouse): a slightly smaller box with slightly less padding
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
            ZStack(alignment: .topLeading) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Text(note(t)).font(.system(size: 12.5)).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(t == tab ? 1 : 0).accessibilityHidden(t != tab)
                }
            }
        }
    }

    private func label(_ t: Tab) -> String {
        switch t {
        case .ai: return L.t("onb.learn.demoTabAI")
        case .chat: return L.t("onb.learn.demoTabChat")
        case .doc: return L.t("onb.learn.demoTabDoc")
        }
    }

    private func note(_ t: Tab) -> String {
        switch t {
        case .ai: return L.t("onb.learn.demoNoteAI")
        case .chat: return L.t("onb.learn.demoNoteChat")
        case .doc: return L.t("onb.learn.demoNoteDoc")
        }
    }

    private func chip(_ t: Tab) -> some View {
        let on = t == tab
        return Button { tab = t } label: {
            Text(label(t)).font(.system(size: 11.5, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(on ? Palette.bg : Palette.ink.opacity(0.75))
                .padding(.horizontal, 9).frame(height: 22)
                .background(Capsule().fill(on ? Palette.ink : Color.clear))
                .overlay(Capsule().strokeBorder(on ? Color.clear : Palette.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func preview(_ t: Tab, _ sample: Sample, kind: Seen) -> some View {
        switch t {
        case .ai:
            // The agent version is the session.md text as is (without the reading note at the end: it's always the same and not what this is about)
            Text(sample.md).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
        case .chat:
            // Chat apps: text for people (the sentence marked "(image 1)"), screenshots attached after
            VStack(alignment: .leading, spacing: 6) {
                Text(Clipboard.readableText(sample.blocks)).font(.system(size: 12.5)).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ForEach(Array(sample.blocks.flatMap { $0.compactMap(\.image) }.enumerated()), id: \.offset) { _ in
                        DemoShot(kind: kind).frame(width: 50, height: 36)
                    }
                }
            }
        case .doc:
            // Docs: speech and screenshots interleaved in the original order (no action descriptions like "Pointing at" or "Click")
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Clipboard.Rich(blocks: sample.blocks).pieces.enumerated()), id: \.offset) { _, piece in
                    switch piece {
                    case .text(let s): Text(s).font(.system(size: 12.5)).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                    case .image: DemoShot(kind: kind).frame(width: 80, height: 50)
                    }
                }
            }
        }
    }
}

/// The small screenshot in the demo, drawn for whatever was recognized (the same as what's drawn in screenshots when recording):
/// wiggle is a laser-pointer trail on the dot grid (thicker where newer, a bright dot where it stopped); select is a highlighted stretch of a line of text
private struct DemoShot: View {
    var kind: OnboardingModel.LearnSeen = .point
    var body: some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size)
            ctx.fill(Path(roundedRect: r, cornerRadius: 6), with: .color(Palette.soft))
            switch kind {
            case .point:
                for x in stride(from: 6.0, to: size.width, by: 7) {
                    for y in stride(from: 6.0, to: size.height, by: 7) {
                        ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.2, height: 1.2)), with: .color(Palette.muted.opacity(0.35)))
                    }
                }
                func p(_ s: Double) -> CGPoint {
                    CGPoint(x: size.width * 0.5 + 13 * sin(s * 7.3) + 5 * sin(s * 13), y: size.height * 0.5 + 6 * cos(s * 9.1))
                }
                let n = 24, t = 1.0
                for i in 0..<n {
                    let a = t - 0.6 * Double(n - i) / Double(n), b = t - 0.6 * Double(n - i - 1) / Double(n)
                    var path = Path(); path.move(to: p(a)); path.addLine(to: p(b))
                    ctx.stroke(path, with: .color(Palette.red.opacity(0.25 + 0.75 * Double(i) / Double(n))),
                               style: StrokeStyle(lineWidth: 0.5 + 2 * Double(i) / Double(n), lineCap: .round))
                }
                let head = p(t)
                ctx.fill(Path(ellipseIn: CGRect(x: head.x - 2, y: head.y - 2, width: 4, height: 4)), with: .color(Palette.red))
            case .select:
                // A line of text (gray bar) with a selected stretch in the middle: the selection color lies over the text (translucent, text showing through), not the bar running through the middle of a color block
                let lh = max(3, size.height * 0.09), x0 = size.width * 0.14, x1 = size.width * 0.86
                let y = size.height * 0.5 - lh / 2
                ctx.fill(Path(roundedRect: CGRect(x: x0, y: y, width: x1 - x0, height: lh), cornerRadius: lh / 2),
                         with: .color(Palette.muted.opacity(0.55)))
                for (dy, w) in [(-2.6, 0.8), (2.6, 0.6)] {
                    ctx.fill(Path(roundedRect: CGRect(x: x0, y: y + lh * dy, width: (x1 - x0) * w, height: lh), cornerRadius: lh / 2),
                             with: .color(Palette.muted.opacity(0.25)))
                }
                let sel = CGRect(x: x0 + (x1 - x0) * 0.3, y: y - lh * 0.7, width: (x1 - x0) * 0.42, height: lh * 2.4)
                ctx.fill(Path(roundedRect: sel, cornerRadius: 1.5), with: .color(Color(nsColor: .selectedTextBackgroundColor).opacity(0.75)))
            }
            ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 6), with: .color(Palette.line), lineWidth: 1)
        }
    }
}

/// A selectable piece of text (a system text view: selecting feels the same as in other apps); calls back with the selection when it changes,
/// and how it was made (OnboardingModel.selectGesture)
private struct SelectableText: NSViewRepresentable {
    var text: String
    var size: CGFloat = 12.5
    var weight: NSFont.Weight = .regular
    var color: NSColor = .labelColor
    var center = false
    var onSelect: (String, OnboardingModel.SelectGesture) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    /// Remembers where this press started and where the pointer went while held, to tell on release whether it dragged (when the selection
    /// changes, NSApp.currentEvent is that release). Like recording, the farthest point counts, not just the release point. The text view
    /// tracks the drag in its own loop and passes no drag events on (event monitors don't see them either), so the pointer is sampled at
    /// 120 Hz while the button is held (a timer in the common modes keeps firing in that loop's event-tracking mode). The timer stops itself once
    /// the left button is physically up or the press is over: a quick flick after letting go (before the loop sees the release) doesn't count,
    /// and it can't keep running if super.mouseDown never returns normally
    final class PressTrackingTextView: NSTextView {
        /// The press point, then the sampled pointer positions (window coordinates); nil outside a press
        var pressPath: [NSPoint]?
        override func mouseDown(with event: NSEvent) {
            pressPath = [event.locationInWindow]
            let sampler = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self, self.pressPath != nil, NSEvent.pressedMouseButtons & 1 != 0 else { timer.invalidate(); return }
                    guard let p = self.window?.mouseLocationOutsideOfEventStream, p != self.pressPath?.last else { return }
                    self.pressPath?.append(p)
                }
            }
            RunLoop.current.add(sampler, forMode: .common)
            super.mouseDown(with: event)   // tracks until release before returning: the selection-change callbacks all happen in here
            sampler.invalidate()
            pressPath = nil                 // a selection change outside a press (made by code) won't count as dragged using an old press
        }
    }

    func makeNSView(context: Context) -> NSTextView {
        let tv = PressTrackingTextView(frame: .zero)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        if center { para.alignment = .center }
        tv.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: para,
        ]))
        tv.delegate = context.coordinator
        return tv
    }

    func updateNSView(_ tv: NSTextView, context: Context) { context.coordinator.onSelect = onSelect }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onSelect: (String, OnboardingModel.SelectGesture) -> Void
        init(onSelect: @escaping (String, OnboardingModel.SelectGesture) -> Void) { self.onSelect = onSelect }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let r = tv.selectedRange()
            let e = NSApp.currentEvent
            var path: [CGPoint] = []
            if let e, e.type == .leftMouseUp, let p = (tv as? PressTrackingTextView)?.pressPath {
                path = p + [e.locationInWindow]
            }
            let gesture = OnboardingModel.selectGesture(e?.type, clickCount: e.map { $0.type == .leftMouseUp || $0.type == .leftMouseDown ? $0.clickCount : 0 } ?? 0,
                                                        path: path)
            onSelect(r.length > 0 ? (tv.string as NSString).substring(with: r) : "", gesture)
        }
    }
}

/// The "Help improve" row on the sign-in step (not a step of its own, no pop-up card):
/// full width, above "Back / Continue", a small switch plus one sentence ending in "Learn more ›" (opens the full text). No background card; text size and color match this page's explanation
/// (compliance: unobtrusive, but not fainter or smaller than the other explanation text), and the switch is visible without scrolling.
/// Initial switch state: on only if the backend says this account may default to on and this Mac's system region is one where it defaults on (US, Japan, Hong Kong, New Zealand; Contribute.defaultOn),
/// off elsewhere.
/// While on and the window is visible on screen, record that the user was informed (Contribute.rowShown; counts whether or not "Continue" is clicked afterwards); unless turned off, it uploads as default-on;
/// turned on by the user: recorded as consent (copy version, time, source row);
/// off: nothing uploaded. On Free, transcription runs on this Mac and recordings aren't uploaded anyway: say so plainly (the switch can still be turned on; uploads start after upgrading)
private struct ImproveRow: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared
    @State private var details = false
    @State private var window = WindowBox()   // The window this row is in: it only counts as seen once it's visible

    var body: some View {
        let on = Contribute.switchOn
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { on }, set: { v in
                Contribute.choose(v, source: "row")
                model.objectWillChange.send()
                Prefs.shared.changed()   // The switch in Settings follows along
            }))
            .toggleStyle(.switch).labelsHidden().controlSize(.mini).tint(Palette.ink)
            .accessibilityLabel(L.t("onb.improve.title"))
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                // Same as StepText's explanation: size 15, muted
                Text(ImproveText.withMore(L.t("onb.improve.row"))).font(.system(size: 15)).foregroundStyle(Palette.muted).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .tint(Palette.red)
                    .environment(\.openURL, OpenURLAction { _ in details = true; return .handled })
                    .popover(isPresented: $details, arrowEdge: .top) { ImproveDetails().frame(width: 400, height: 440) }
                if account.plan?.isFree == true {
                    Text(L.t("contribute.free")).font(.system(size: 15)).foregroundStyle(Palette.muted).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // On (default-on, never chosen) and the window visible on screen: record that the user was informed (Contribute.rowShown), whether they then click "Continue" or just close the window.
        // If it appeared while the window was behind or covered: record once it's visible. If the backend's contrib_default arrives late and the row turns from off to on, count from then; after an account switch, record again for the new account
        .background(WindowReader(box: window) { recordIfSeen() })
        .task(id: "\(on) \(account.user?.id ?? "")") { recordIfSeen() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in recordIfSeen() }
    }

    private func recordIfSeen() {
        guard Contribute.switchOn, Contribute.onScreen(window.view) else { return }
        Contribute.rowShown(source: "row")
    }
}

/// The "Help improve" sentence, ending in a "Learn more ›" link (clicking shows the full text, see ImproveDetails). openURL catches the link (no URL is actually opened)
enum ImproveText {
    static let detailsURL = URL(string: "sayhere-help-improve:details")!
    static func withMore(_ sentence: String) -> AttributedString {
        var a = AttributedString(sentence + " ")
        // The link itself doesn't wrap (Japanese and others break mid-word: "詳しく見 / る"): WORD JOINER between characters, a no-break space before "›"
        let label = L.t("onb.improve.more").map(String.init).joined(separator: "\u{2060}") + "\u{00A0}→"   // Trailing arrow
        var more = AttributedString(label)
        more.link = detailsURL
        a.append(more)
        return a
    }
}

/// "Learn more" on the "Help improve" row (a popover): what it's for, what's uploaded, before you turn it on, how it's kept, turn it off anytime
/// (the approved full text; previously in the consent window).
/// onb.improve.body has two sentences: the first says what it's for, the second "Only we and our service providers use them, and only for this."
/// Last comes a link to that section of the site's privacy policy.
/// If it doesn't fit, it scrolls inside the box (scroll bar always shown, so it's clear there's more below); scroll false: the whole text drawn for screenshot previews
struct ImproveDetails: View {
    var scroll = true
    var body: some View {
        if scroll { ScrollView { rows }.scrollIndicators(.visible) } else { rows }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.t("onb.improve.title")).font(.system(size: 14, weight: .semibold))
            Text(L.t("onb.improve.body")).font(.system(size: 12)).foregroundStyle(Palette.muted).lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
            row("waveform", L.t("onb.improve.whatTitle"), L.t("onb.improve.what"))
            row("hand.raised", L.t("onb.improve.beforeTitle"), L.t("onb.improve.before"))
            row("lock.shield", L.t("onb.improve.privacyTitle"), L.t("onb.improve.privacy"))
            row("slider.horizontal.3", L.t("onb.improve.changeTitle"), L.t("onb.improve.change"))
            // The last visible link: the "Help improve" section of the site's privacy policy (in the app language)
            Link(destination: Backend.sitePage("privacy/", anchor: "privacy.improve")) {
                Text(L.t("onb.improve.policyLink") + " →").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.red)
            }
            .buttonStyle(.plain).padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Palette.red).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 12)).foregroundStyle(Palette.muted).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct GlobeVisual: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            let words = ["Hello", "你好", "こんにちは", "Hola", "Bonjour", "안녕하세요", "Hallo", "Olá"]
            ZStack {
                Image(systemName: "globe").font(.system(size: 64, weight: .light)).foregroundStyle(Palette.muted)
                ForEach(words.indices, id: \.self) { i in
                    let a = t * 0.35 + Double(i) / Double(words.count) * 2 * .pi
                    Text(words[i]).font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Palette.surface))
                        .overlay(Capsule().strokeBorder(Palette.line))
                        .offset(x: 112 * cos(a), y: 92 * sin(a))
                }
            }
        }
    }
}

/// Try it once: a sample web page (a pricing page where the middle of three plans has its "Choose" button sitting lower, the same example as the site's demo),
/// so the user can point at it and say "this button is lower than the other two, line it up"
private struct TryPageVisual: View {
    // Browser title bar with red, yellow and green dots; each of the three cards has a touch of color: Basic plain, Pro signal red (recommended, solid button), Team blue, all very light
    /// Mouse pressed on the sample page: most likely thinking "pointing" means holding the button (real users in the QQ group held the mouse button while wiggling), or wanting to drag the button straight
    /// (feedback: "moving that button up drags the window"). Show the no-need-to-hold hint as soon as it's pressed (it used to need a 6 pt drag, so presses on text never showed it); hide it 3.5 s after release
    @StateObject private var press = PagePress()

    var body: some View {
        page
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { press.frame = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in press.frame = f }
            })
            .onAppear { press.start() }
            .onDisappear { press.stop() }
            .overlay(alignment: .top) {
                // Laid over the browser title bar, not covering the buttons to point at; says the same two lines as the block on the left
                if press.shown {
                    HStack(spacing: 9) {
                        Image(systemName: "hand.raised.fill").font(.system(size: 14))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L.t("onb.noHold.title")).font(.system(size: 13, weight: .semibold))
                            Text(L.t("onb.noHold.sub")).font(.system(size: 12)).opacity(0.9)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.red))
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                    .padding(.horizontal, 20).padding(.top, 8)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
    }

    private var page: some View {
        VStack(spacing: 0) {
            // Browser title bar
            HStack(spacing: 6) {
                ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.78, blue: 0.25)],
                        id: \.self) { c in Circle().fill(c.opacity(0.9)).frame(width: 8, height: 8) }
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill").font(.system(size: 7.5))
                    Text("/pricing").font(.system(size: 11, design: .monospaced))
                }
                .foregroundStyle(Palette.muted)
                .padding(.horizontal, 10).frame(height: 20).background(Capsule().fill(Palette.soft)).padding(.leading, 8)
                Spacer()
            }
            .padding(.horizontal, 12).frame(height: 34)
            Rectangle().fill(Palette.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 12) {
                Text(L.t("onb.try.pageTitle")).font(.system(size: 13, weight: .semibold)).padding(.leading, 2)
                HStack(alignment: .top, spacing: 6) {
                    plan(L.t("onb.try.planA"), "$9", L.t("onb.try.planADesc"), tint: nil, lower: false)
                    plan(L.t("onb.try.planB"), "$19", L.t("onb.try.planBDesc"), tint: Palette.red, lower: true)
                        .overlay(alignment: .top) {
                            Text(L.t("onb.try.popular")).font(.system(size: 9.5, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                                .padding(.horizontal, 7).frame(height: 16).background(Capsule().fill(Palette.red)).fixedSize()
                                .offset(y: -8)
                        }
                    plan(L.t("onb.try.planC"), "$49", L.t("onb.try.planCDesc"), tint: Palette.blue, lower: false)
                }
            }
            .padding(10)
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.line))
        .padding(12)   // Fills this right-hand block (it used to be only 270 wide, with the recording pill always below)
    }

    /// tint: this card's color (background, price and button follow it); nil is plain. lower: the button sits lower (the one to point at and talk about; solid button)
    private func plan(_ name: String, _ price: String, _ desc: String, tint: Color?, lower: Bool) -> some View {
        let accent = tint ?? Palette.ink
        return VStack(alignment: .leading, spacing: 6) {
            // Real text (system text view), selectable while recording, as in other apps
            SelectableText(text: name, size: 12, color: .secondaryLabelColor) { _, _ in }.frame(height: 18)   // Hindi needs 18
            Text(price).font(.system(size: 22, weight: .semibold)).foregroundStyle(accent)
            // Description up to three lines (German, Russian, French and others don't fit in two)
            SelectableText(text: desc, size: 11.5, color: .secondaryLabelColor) { _, _ in }.frame(height: 48)
            // The button on the sample page: the task is to point at it while talking, not click it (on this step the bottom right only has an unobtrusive "Skip for Now", so nothing competes)
            Text(L.t("onb.try.planButton")).font(.system(size: 12, weight: .semibold)).foregroundStyle(lower ? .white : accent)
                .frame(maxWidth: .infinity).frame(height: 28)
                .background(Capsule().fill(lower ? accent : Palette.surface))
                .overlay(Capsule().strokeBorder(lower ? Color.clear : accent.opacity(tint == nil ? 0.35 : 0.5), lineWidth: 1.2))
                .padding(.top, lower ? 22 : 6)   // This one sits lower: point at it and talk
        }
        .padding(8)   // Narrow card: needed so long words like German "Zum Ausprobieren" fit on one line
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.map { $0.opacity(0.08) } ?? Palette.soft.opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(tint.map { $0.opacity(lower ? 0.45 : 0.2) } ?? Color.clear, lineWidth: 1))
    }
}

/// Whether the mouse was pressed on the sample page: watched via the app's own mouse events (on text inside a card the system text view gets the event first, and SwiftUI gestures don't).
/// frame is the sample page's position in the window (SwiftUI global coordinates, top-left origin)
@MainActor private final class PagePress: ObservableObject {
    @Published var shown = OnboardingPreview.pressed
    var frame = CGRect.zero
    nonisolated(unsafe) private var monitor: Any?   // Also removed in deinit (deinit isn't main-actor isolated)
    private var hideToken = 0

    deinit { if let m = monitor { NSEvent.removeMonitor(m) } }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
            return e
        }
    }

    func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }

    private func handle(_ e: NSEvent) {
        if e.type == .leftMouseDown {
            // Only clicks in the wizard window: clicks at the same coordinates in other Say Here windows (result card, main window) don't count
            guard let content = e.window?.contentView, content is NSHostingView<OnboardingView> else { return }
            var p = content.convert(e.locationInWindow, from: nil)
            if !content.isFlipped { p.y = content.bounds.height - p.y }
            guard frame.contains(p) else { return }
            hideToken += 1   // Pressed again: cancel the "hide" scheduled at the last release
            if !shown { withAnimation(.easeOut(duration: 0.15)) { shown = true } }
        } else if shown {
            hideToken += 1
            let token = hideToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, token == self.hideToken else { return }
                    withAnimation(.easeOut(duration: 0.3)) { self.shown = false }
                }
            }
        }
    }
}

/// "Don't hold the mouse button": the easiest mistake in both the Talk & point and Try it once steps (testers and real users in the QQ group all held the button while wiggling).
/// Not a line of gray text: a light-red block with a small animation on the left
/// (only the pointer wiggling, with a trail in the same color as when recording, no pressing), and on the right a bold "Don't hold the mouse button" with "Just wiggle the pointer" below it
private struct NoHoldCallout: View {
    var body: some View {
        HStack(spacing: 12) {
            WiggleDemo().frame(width: 56, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.t("onb.noHold.title")).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.red)
                Text(L.t("onb.noHold.sub")).font(.system(size: 12.5)).foregroundStyle(Palette.ink.opacity(0.75))
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.red.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.red.opacity(0.28), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// A pointer wiggling back and forth a few times, then pausing, in a loop (2 s per cycle: wiggle 1.3 s, pause 0.7 s); a short trail follows it while it wiggles
private struct WiggleDemo: View {
    static let period = 2.0, moving = 1.3

    /// The pointer's offset from the center at second u of a cycle: side to side with a little up and down, easing in and out at the start and end
    static func offset(_ u: Double) -> CGPoint {
        guard u >= 0, u < moving else { return .zero }
        let e = sin(Double.pi * u / moving)
        return CGPoint(x: 11 * e * sin(2 * .pi * 2.4 * u), y: 3 * e * sin(2 * .pi * 4.8 * u + 0.6))
    }

    var body: some View {
        TimelineView(.animation) { tl in
            let t = OnboardingPreview.frozenTime ?? tl.date.timeIntervalSinceReferenceDate
            let u = t.truncatingRemainder(dividingBy: Self.period)
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2 - 3, y: size.height / 2 - 6)
                let color = Color(nsColor: PointerColor.current.color)
                // Trail: the positions of the last 0.22 s, thinner and fainter the older they are
                let steps = 12
                for k in stride(from: steps, to: 0, by: -1) {
                    let a = u - Double(k) * 0.018, b = u - Double(k - 1) * 0.018
                    guard a >= 0, b < Self.moving else { continue }
                    let p = Self.offset(a), q = Self.offset(b)
                    var seg = Path()
                    seg.move(to: CGPoint(x: c.x + p.x, y: c.y + p.y))
                    seg.addLine(to: CGPoint(x: c.x + q.x, y: c.y + q.y))
                    let w = 1 - Double(k) / Double(steps + 1)
                    ctx.stroke(seg, with: .color(color.opacity(0.85 * w)), style: StrokeStyle(lineWidth: 1 + 2.5 * w, lineCap: .round))
                }
                // Pointer: shaped like the system arrow (black with a white outline), tip at the current position
                let o = Self.offset(u)
                let tip = CGPoint(x: c.x + o.x, y: c.y + o.y)
                var arrow = Path()
                for (i, v) in [(0.0, 0.0), (0, 13), (3.3, 10), (5.6, 15), (7.7, 14.1), (5.4, 9.3), (9.6, 9.3)].enumerated() {
                    let pt = CGPoint(x: tip.x + v.0, y: tip.y + v.1)
                    if i == 0 { arrow.move(to: pt) } else { arrow.addLine(to: pt) }
                }
                arrow.closeSubpath()
                ctx.stroke(arrow, with: .color(.white), style: StrokeStyle(lineWidth: 2.2, lineJoin: .round))
                ctx.fill(arrow, with: .color(.black))
            }
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
        .accessibilityHidden(true)
    }
}

/// Right side of "Dictate": a chat window. The other person asked something; the text field below is real (system text view, cursor already in it).
/// While recording the field is outlined in red and shows "Listening…"; on release the text goes into the field with a "Typed!" sticker on it. Click Send or press Return and it becomes your own bubble
private struct DictateVisual: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        let typed = (model.holdDone || model.tapDone) && !model.dictText.isEmpty
        VStack(spacing: 0) {
            header
            Rectangle().fill(Palette.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 8) {
                bubble(L.t("onb.dict.chatAsk"), mine: false)
                if let last = model.dictSent.last {
                    bubble(last, mine: true).transition(.scale(scale: 0.9, anchor: .bottomTrailing).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                if !model.holdDone && !model.tapDone && model.dictSent.isEmpty { hint.transition(.opacity) }
            }
            .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            composer(typed: typed).padding(.horizontal, 12).padding(.bottom, 12)
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(12)
        .animation(.easeOut(duration: 0.15), value: model.listening)
    }

    private var header: some View {
        let name = L.t("onb.dict.chatName")
        return HStack(spacing: 9) {
            Text(String(name.prefix(1))).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(LinearGradient(colors: [Color(red: 0.42, green: 0.62, blue: 0.98), Color(red: 0.32, green: 0.47, blue: 0.9)],
                                                         startPoint: .top, endPoint: .bottom)))
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(Palette.green).frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(Palette.surface, lineWidth: 1.5)).offset(x: 1, y: 1)
                }
            Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14).frame(height: 46)
    }

    private func bubble(_ text: String, mine: Bool) -> some View {
        HStack {
            if mine { Spacer(minLength: 40) }
            Text(text).font(.system(size: 13)).lineSpacing(1.5).lineLimit(3)
                .foregroundStyle(mine ? Palette.bg : Palette.ink)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(mine ? Palette.ink : Palette.soft))
                .fixedSize(horizontal: false, vertical: true)
            if !mine { Spacer(minLength: 40) }
        }
    }

    /// Which line to read: deliberately includes a self-correction, and what gets typed is the corrected version (clearly not a word-for-word copy)
    private var hint: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L.t("onb.dict.sayLabel")).font(.system(size: 11.5)).foregroundStyle(Palette.muted)
            Text(L.t("onb.dict.say")).font(.system(size: 13, weight: .medium)).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 11).padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) { Capsule().fill(Palette.red).frame(width: 3) }
        .padding(.horizontal, 2)
    }

    private func composer(typed: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            ZStack(alignment: .topLeading) {
                PracticeField(text: $model.dictText) { model.sendDictation() }
                if model.dictText.isEmpty {
                    Group {
                        if model.listening {
                            HStack(spacing: 7) {
                                ListeningBars()
                                Text(L.t("onb.dict.listening")).foregroundStyle(Palette.red)
                            }
                        } else {
                            KeyText(text: L.t("onb.dict.placeholder", Shortcuts.talk.display), size: 13).foregroundStyle(Palette.muted)
                        }
                    }
                    .font(.system(size: 13)).padding(.top, 4).allowsHitTesting(false)
                }
            }
            Button { model.sendDictation() } label: {
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.bg)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(model.dictText.isEmpty ? Palette.line : Palette.ink))
            }
            .buttonStyle(.plain).disabled(model.dictText.isEmpty)
        }
        .padding(.leading, 12).padding(.trailing, 7).padding(.vertical, 7)
        .frame(height: 64)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.bg))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(model.listening ? Palette.red : Palette.line, lineWidth: model.listening ? 1.5 : 1))
        .overlay(alignment: .topTrailing) {
            if typed {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy))
                    Text(L.t("onb.dict.sticker")).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                }
                .foregroundStyle(.white).padding(.horizontal, 10).frame(height: 24)
                .background(Capsule().fill(Palette.green))
                .rotationEffect(.degrees(-4)).offset(x: -10, y: -13)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
    }
}

/// The small wave bars before "Listening…" in the text field
private struct ListeningBars: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(Palette.red).frame(width: 2.5, height: 4 + 8 * abs(sin(t * 6 + Double(i) * 0.9)))
                }
            }
            .frame(height: 13)
        }
    }
}

/// Practice text field (system text view: pastes and edits like a text field in any other app): puts the cursor in it when it appears,
/// and the text pasted after releasing the record key lands here. Return = send (Shift+Return for a new line)
private struct PracticeField: NSViewRepresentable {
    @Binding var text: String
    var onSend: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onSend: onSend) }
    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSTextView.scrollableTextView()
        sv.drawsBackground = false; sv.hasVerticalScroller = false; sv.borderType = .noBorder
        let tv = sv.documentView as! NSTextView
        tv.font = .systemFont(ofSize: 13); tv.textColor = .labelColor
        tv.drawsBackground = false; tv.isRichText = false; tv.allowsUndo = true
        tv.textContainerInset = NSSize(width: 0, height: 4); tv.textContainer?.lineFragmentPadding = 0
        tv.string = text; tv.delegate = context.coordinator
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        return sv
    }
    func updateNSView(_ sv: NSScrollView, context: Context) {
        context.coordinator.onSend = onSend
        guard let tv = sv.documentView as? NSTextView, tv.string != text else { return }
        tv.string = text
        tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        tv.scrollToEndOfDocument(nil)
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var onSend: () -> Void
        init(text: Binding<String>, onSend: @escaping () -> Void) { self.text = text; self.onSend = onSend }
        func textDidChange(_ n: Notification) { if let tv = n.object as? NSTextView { text.wrappedValue = tv.string } }
        func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
            guard sel == #selector(NSResponder.insertNewline(_:)), !(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false) else { return false }
            onSend()
            return true
        }
    }
}

private struct PillVisual: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            VStack(spacing: 18) {
                RoundedRectangle(cornerRadius: 10).fill(Palette.surface).frame(width: 240, height: 46)
                    .overlay(alignment: .leading) {
                        HStack(spacing: 2) {
                            Text("|").font(.system(size: 16)).opacity(sin(t * 6) > 0 ? 1 : 0)
                        }.padding(.leading, 14)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.red.opacity(0.6), lineWidth: 1.5))
                KeyVisual(down: sin(t * 1.6) > 0).scaleEffect(0.55).frame(height: 90)
                MiniPill(t: t)
            }
        }
    }
}

private struct SuccessVisual: View {
    @State private var shown = false
    var body: some View {
        Image(systemName: "checkmark.circle.fill").font(.system(size: 86)).foregroundStyle(Palette.green)
            .scaleEffect(shown ? 1 : 0.5).opacity(shown ? 1 : 0)
            .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.6)) { shown = true } }
    }
}

// MARK: - Accessibility: the drag-the-icon window

private struct AccessibilityDropView: View {
    var close: () -> Void
    var body: some View {
        HStack(spacing: 14) {
            DragIcon().frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(L.t("onb.ax.dragTitle")).font(.system(size: 13, weight: .semibold))
                Text(L.t("onb.ax.dragBody")).font(.system(size: 11)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
            }
            Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold)).foregroundStyle(Palette.red)
        }
        .padding(16)
        .frame(width: 340, height: 108)
        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.bg))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.line))
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.muted)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(6).help(L.t("main.banner.close")).accessibilityLabel(L.t("main.banner.close"))
        }
        .foregroundStyle(Palette.ink)
    }
}

/// The draggable app icon: dragging it into the Accessibility list in System Settings adds Say Here
private struct DragIcon: NSViewRepresentable {
    func makeNSView(context: Context) -> DragIconView { DragIconView() }
    func updateNSView(_ nsView: DragIconView, context: Context) {}
}

final class DragIconView: NSView, NSDraggingSource {
    private let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    override func draw(_ dirtyRect: NSRect) { icon.draw(in: bounds) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
