import AppKit
import SwiftUI

/// The small pill at the bottom of the screen:
/// - Idle: a small gray bar at the bottom center of the screen the cursor is on; hovering
///   expands it into a "Start Recording" button, with the shortcut shown above.
/// - Recording: a dark pill with a red dot, a waveform that moves with your voice, the duration and a stop
///   button. When an action that will be listed and screenshotted (point, click, select) is captured,
///   a camera and a count appear after the timer (it "bounces" with each new one), and a line [camera]
///   Pointing at "…" fades in above the pill and out after about 1.5 s (see captured).
/// - Processing: a spinner + the current step (Transcribing…, Cleaning up text…).
/// - Done: Pasted / Copied. Without auto-paste, a result card (text + screenshots) pops up
///   above the pill, telling the user it's copied and can be pasted elsewhere;
///   in the card you can edit the text, delete screenshots and drag to reorder;
///   changes update the clipboard automatically (ResultEditor.swift).
/// The window never takes focus; it only takes the mouse while the mouse is over the pill, and clicks elsewhere reach the
/// windows below as usual. The whole app is excluded from screen recordings, so it never shows up in them.
@MainActor
final class PillController {
    /// The level of the pill, the result card and the dock hints while dragging: one above the screen saver (1000).
    /// Other dictation apps' floating windows sit at 1000 too (measured: Wispr Flow's pill
    /// is at 1000); the old status bar level (25) ends up underneath them
    static let windowLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)

    static let shared = PillController()
    let model = PillModel()

    private var panel: NSPanel!
    private var screen: NSScreen?
    /// Where it docks: bottom center of the screen (default), left middle, right middle. Drag
    /// the pill to move it (it snaps to the nearest one on release); remembered
    private var dock: PillDock = PillDock(rawValue: UserDefaults.standard.string(forKey: "pillDock") ?? "") ?? .bottom
    private var dragging = false
    private var grabOffset = CGPoint.zero
    private let snap = SnapOverlay()
    private var timer: Timer?
    private var unhoverAt: Double?
    private var doneWork: DispatchWorkItem?
    private let size = CGSize(width: 600, height: 100)   // Bottom: wide enough for longer processing steps (German etc.); transparent areas don't take the mouse
    private let sideSize = CGSize(width: 380, height: 320)   // Sides: a vertical pill + text popping out next to it
    /// A notice on the pill, optionally with a button: text, source, button label (empty = no
    /// button), what clicking does (returns the line shown after the click),
    /// the leading icon (SF Symbols name), how long to show it. ask: asks the user
    /// whether to do something ("Add GLM to your dictionary?" + "Add"):
    /// the button is white and the line after the click stays a little longer. hold: not dismissed while the mouse
    /// is on it (questions, and done-but-undoable ones like "Added to dictionary: GLM" + "Undo")
    /// onShow: called when actually shown on the pill (not for ones withdrawn while
    /// still queued; called again when shown again after being bumped).
    /// dropOnRecording: void as soon as recording starts (a just-cancelled recording can be restored: popping up again after a new recording
    /// has started would be stale, and the menu can still restore it); not put back in the queue, not shown after recording
    private typealias Notice = (text: String, tag: Int?, action: String, perform: () -> String, icon: String, seconds: Double, ask: Bool, hold: Bool,
                                onShow: (() -> Void)?, dropOnRecording: Bool, wrap: Bool)
    private var pendingNotices: [Notice] = []   // Notices waiting for the pill to return to idle, in order
    private var shownNotice: Notice?            // The one being shown
    private var noticeWidth: CGFloat = 0
    private let askLife = 8.0    // An unanswered question dismisses itself after this long (it only counts if clicked, so it stays longer than "Pasted" and the like)
    /// How much longer at most a question (or undoable) notice stays while the mouse rests on it: docked at
    /// the bottom, the notice sits right above the Dock, where the mouse often happens to rest;
    /// without a cap the notice would hang there forever and the queued ones would never get out
    private let noticeHoverExtra = 10.0
    private var noticeHardEnd = 0.0
    /// Running a notice button's action (perform): if this notice gets dismissed meanwhile (e.g. "Restore"
    /// dismissing itself), don't show the next queued one yet; show it after the click and its line are done
    private var actionInProgress = false

    private var result: NSPanel?
    private var draft: ResultDraft?
    /// Which recording the shown result card belongs to (after re-transcription, the new content replaces it only if the card is still open)
    var shownResultDir: URL? { result == nil ? nil : draft?.dir }
    private var resultShownAt = 0.0
    private var resultMonitor: Any?
    private let resultLife = 5.0    // A result card the mouse hasn't touched and that hasn't been edited closes by itself after this long

    func install(onRecord: @escaping () -> Void, onStop: @escaping () -> Void, onCancel: @escaping () -> Void = {}) {
        model.onRecord = onRecord
        model.onStop = onStop
        model.onCancel = onCancel
        model.dock = dock
        model.onDragChanged = { [weak self] in self?.dragChanged() }
        model.onDragEnded = { [weak self] in self?.dragEnded() }
        let p = FloatingPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = PillController.windowLevel
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.contentView = FirstMouseHostingView(rootView: PillView(model: model))
        panel = p
        follow(force: true)
        p.orderFrontRegardless()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // Don't float above the screen saver while it's running (the pill's level is one above the screen saver's, see windowLevel)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screensaver.didstart"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.orderOut(nil) }
        }
        dnc.addObserver(forName: .init("com.apple.screensaver.didstop"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.orderFrontRegardless() }
        }
        // Resolution, Dock position or menu bar auto-hide changed: reposition even on the
        // same screen (otherwise it may cover the Dock or end up off screen)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow(force: true) }
        }
    }

    // MARK: State

    func set(_ phase: PillModel.Phase) {
        // Already recording: no need to set it again (setting changes also land here, e.g. a learned word;
        // the waveform and countdown must not be cleared, or it would flicker mid-recording)
        if phase == .recording, model.phase == .recording { return }
        // Close the card first: words edited in the card may bring up a notice. Word learning is deferred
        // until after recording starts, so it doesn't hold up the key handling at the start
        if phase == .starting || phase == .recording {
            closeResult(learnAfter: CorrectionLearner.deferAtRecordingStart)
            // Notices void on recording start: drop the queued ones; the one showing isn't put back in the queue (see Notice.dropOnRecording)
            pendingNotices.removeAll { $0.dropOnRecording }
            if case .notice = model.phase, shownNotice?.dropOnRecording == true { shownNotice = nil }
        }
        if phase == .idle {
            if case .notice = model.phase { return }   // Showing a notice ("Added to dictionary"): it dismisses itself when its time is up
            if !pendingNotices.isEmpty, !actionInProgress { showNotice(pendingNotices.removeFirst()); return }
        } else if case .notice = model.phase, let n = shownNotice {
            // A notice bumped by another state before it finished showing (right after recording it
            // briefly goes idle, then shows "Pasted" right away): show it again later
            pendingNotices.insert(n, at: 0)
        }
        shownNotice = nil
        doneWork?.cancel(); doneWork = nil
        // A new recording: captured actions count from zero; not recording anymore: dismiss the line above
        if phase == .starting || (phase == .recording && model.phase != .recording) { resetCaptures() }
        else if phase != .recording { hideCaption() }
        if model.phase != phase { model.phase = phase }
        if phase == .recording { model.levels = Array(repeating: 0, count: model.levels.count); model.remaining = nil }
    }

    // MARK: Actions captured while recording (camera + count, a line above)

    /// Actions already counted and announced (event IDs from InputTracker)
    private var capturedIDs: Set<Int> = []
    /// Which one the line above is currently about (event ID): when its name / selected text is read, it's filled in in place
    private var captionID: Int?
    private var captionHideWork: DispatchWorkItem?
    /// When to dismiss it (systemUptime)
    private var captionHideAt = 0.0
    /// How long the line above stays (from the moment of capture)
    private let captionLife = 1.5
    /// A name filled in later: stays at least this much longer after that, so it can be read
    private let captionNameLinger = 1.0

    /// InputTracker only passes actions captured within the last this-many seconds (see InputTracker.recentActions):
    /// whether one is listed depends on clicks and selections starting within the next 5 s,
    /// and reading the selected text can take up to about 4 s more (Electron retries)
    nonisolated static let captureWindow = 10.0   // InputTracker also reads it from outside the main actor
    /// How many actions have left that window and are settled as listed
    private var settledCaptures = 0
    /// Already settled (not recomputed or recounted if passed again)
    private var settledIDs: Set<Int> = []
    /// The actions passed last time: event ID → listed or not, and when captured (end time, or start time if none)
    private var windowListed: [Int: (listed: Bool, at: Double)] = [:]

    /// The actions captured while recording changed (InputTracker calls this for each capture and each
    /// name read, passing only the last captureWindow seconds; only matters while recording).
    /// Counted with the same filter used after recording (PostProcessor.importantEvents): the
    /// count on the pill is the number of actions the result will list and screenshot;
    /// pointing then clicking nearby right away, or a click followed immediately by a selection: the first isn't listed after
    /// recording, so it isn't counted here either; the new one replaces it, still "bounces" and gets a line.
    /// display: the screen being recorded (CG coordinates): distances are in screen recording pixels (same as after recording)
    func captured(_ events: [InputEvent], since: Double, display: CGRect) {
        guard model.phase == .recording, display.width > 0, display.height > 0 else { return }
        let video = Self.videoSize(display)
        // Settled ones still go into the filter (they affect whether later ones are listed), they just aren't counted again
        let listed = PostProcessor.importantEvents(events, W: video.width, H: video.height)
            .filter { events[$0].id.map { !settledIDs.contains($0) } ?? true }
        // Not passed this time: those earlier than since have left the window and are settled by the last result; later ones were
        // removed (in versions that recorded clicks: a double-click replaced the preceding single click): not counted
        let ids = Set(events.compactMap(\.id))
        for (id, rec) in windowListed where !ids.contains(id) {
            if rec.at < since {
                if rec.listed { settledCaptures += 1 }
                settledIDs.insert(id)
            }
            windowListed[id] = nil
        }
        for e in events { if let id = e.id, !settledIDs.contains(id) { windowListed[id] = (false, e.endT ?? e.t) } }
        for i in listed { if let id = events[i].id { windowListed[id]?.listed = true } }
        let count = settledCaptures + listed.count
        if model.captures != count { model.captures = count }
        // The newest capture (by capture order, not start time: a selection's start time is when the mouse went down)
        guard let newest = listed.max(), let id = events[newest].id else { return }
        // Announce as soon as captured:
        // first icon + action word ("Pointing here", "Click"),
        // the name or selected text is filled in place once read; pointing followed right away by a selection nearby (only the
        // selection is listed after recording) also swaps the text in place: one line at a time, no stacking, no new fade-in
        let text = Self.captionText(events[newest])
        if !capturedIDs.contains(id) {
            capturedIDs.insert(id)
            model.capturePulse += 1
            captionID = id
            model.captureCaption = text
            scheduleCaptionHide(after: captionLife)
        } else if captionID == id, let shown = model.captureCaption, shown != text {
            model.captureCaption = text
            let left = captionHideAt - ProcessInfo.processInfo.systemUptime
            if left < captionNameLinger { scheduleCaptionHide(after: captionNameLinger) }
        }
    }

    /// The screen recording's pixel size (distances use it, same as after recording): the
    /// recorded screen in pixels, long edge at most 1920 (ScreenRecorder.maxLongEdge)
    static func videoSize(_ display: CGRect) -> CGSize {
        let scale = min(PointerOverlay.screen(for: display)?.backingScaleFactor ?? 2, 1920 / max(display.width, display.height))
        return CGSize(width: display.width * scale, height: display.height * scale)
    }

    /// Dismiss the line above after seconds (names read after that aren't filled in: captionID is cleared)
    private func scheduleCaptionHide(after seconds: Double) {
        captionHideWork?.cancel()
        captionHideAt = ProcessInfo.processInfo.systemUptime + seconds
        let work = DispatchWorkItem { [weak self] in self?.model.captureCaption = nil; self?.captionID = nil }
        captionHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func hideCaption() {
        captionID = nil
        captionHideWork?.cancel(); captionHideWork = nil
        if model.captureCaption != nil { model.captureCaption = nil }
    }

    private func resetCaptures() {
        hideCaption()
        capturedIDs = []
        settledCaptures = 0
        settledIDs = []
        windowListed = [:]
        if model.captures != 0 { model.captures = 0 }
    }

    /// Pointing at "Invalid email" (the camera icon in front is drawn by captionBubble;
    /// no "Captured" text):
    /// the action is worded as in the result (act.*), with the name pointed at / clicked or the selected
    /// text when known (one line, truncated if too long); otherwise just the action word
    static func captionText(_ ev: InputEvent) -> String {
        func clip(_ s: String?) -> String? {
            guard let s else { return nil }
            let one = s.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            guard !one.isEmpty else { return nil }
            let short = one.count > 24 ? String(one.prefix(24)).trimmingCharacters(in: .whitespaces) + "…" : one
            return L.t("capture.quote", short)
        }
        let name = clip(PostProcessor.elementName(ev.element))
        let action: String
        switch ev.kind {
        case .point, .hover:
            action = name.map { L.t("act.point", $0) } ?? L.t("act.pointPlain")
        case .drag:
            action = clip(ev.selectedText).map { L.t("act.select", $0) } ?? L.t("act.drag")
        case .click:
            let count = ev.clickCount ?? 1
            let verb: String
            switch ev.button ?? "left" {
            case "right": verb = L.t("act.rightClick")
            case "middle": verb = L.t("act.middleClick")
            default: verb = L.t(count >= 3 ? "act.tripleClick" : (count == 2 ? "act.doubleClick" : "act.click"))
            }
            if count >= 2, let sel = clip(ev.selectedText) { action = L.t("act.clickSelect", verb, sel) }
            else { action = name.map { verb + " " + $0 } ?? verb }
        case .scroll, .move:
            action = ""
        }
        // No spaces around the Chinese / Japanese quotes 「」 (the space in "Pointing at %@" is for languages that use spaces)
        let tight = action.replacingOccurrences(of: " 「", with: "「").replacingOccurrences(of: "」 ", with: "」")
        return tight
    }

    /// On finish, briefly show a line (Pasted / Copied / Slack: press ⌘V again…), then return to idle
    func finish(_ text: String, seconds: Double = 2.5) {
        set(.done(text))
        let work = DispatchWorkItem { [weak self] in
            guard let self, case .done = self.model.phase else { return }
            self.model.phase = .idle
            self.set(.idle)   // Show the next waiting notice, if any
        }
        doneWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Show a notice on the pill, optionally with a button, dismissed after seconds. While recording /
    /// processing / showing "Pasted", it waits and shows once the pill is idle again
    /// tag: only the latest notice from the same source is kept; if the content changes it's swapped in place, not queued
    /// action / done: the button label and the line shown after clicking; empty action: just a line, no button. perform: what the button does
    /// icon / seconds: the leading icon and how long to show it
    /// urgent: must be seen right away and is useless a bit later (didn't paste, a just-cancelled recording can be restored):
    /// goes to the front; the notice being shown (e.g. "Add to dictionary?") goes back in the queue and shows later.
    /// Never stacked on top of each other: there's only one pill, and two lines at once are both hard to read
    /// hold: not dismissed while the mouse is on it (up to noticeHoverExtra seconds more, like
    /// undoable); dropOnRecording: void as soon as recording starts (needs a tag)
    func notice(_ text: String, tag: Int? = nil, action: String, done: String = "",
                icon: String = "text.book.closed.fill", seconds: Double = 6, urgent: Bool = false, hold: Bool = false,
                dropOnRecording: Bool = false, undo perform: @escaping () -> Void = {}) {
        post((text, tag, action, { perform(); return done }, icon, seconds, false, hold, nil, dropOnRecording, false), urgent: urgent)
    }

    /// Like notice (not the question style), but what to say after the click is up to perform: say it
    /// only if it worked ("Closed X"); return empty if it didn't, and nothing is said
    func offer(_ text: String, tag: Int? = nil, action: String, icon: String, seconds: Double, perform: @escaping () -> String) {
        post((text, tag, action, perform, icon, seconds, false, false, nil, false, false))
    }

    /// Already done, offer an undo ("Added to dictionary: GLM" + "Undo"): styled like notice, but
    /// not dismissed while the mouse is on it (up to noticeHoverExtra seconds more),
    /// so the notice doesn't vanish just as you go to click Undo. perform returns the line
    /// shown after the click (empty if the undo didn't work, and nothing is said).
    /// tag: only the latest notice from the same text box tracking is kept; if the added
    /// words change (one more, one different), it's swapped in place, not queued
    /// wrap: a long line that must be seen in full (a one-time explanation,
    /// ActionLineTip): wraps to at most two lines (width wrapWidth), not truncated
    func undoable(_ text: String, tag: Int? = nil, action: String, icon: String = "text.book.closed.fill", seconds: Double,
                  onShow: (() -> Void)? = nil, wrap: Bool = false, perform: @escaping () -> String) {
        post((text, tag, action, perform, icon, seconds, false, true, onShow, false, wrap))
    }

    /// Ask on the pill and act only on a click ("Add GLM to your dictionary?" + "Add"); if nobody
    /// clicks, dismissed after askLife seconds (not while the mouse is on it, see endNotice).
    /// perform returns the line shown after the click ("Added to dictionary: GLM": which
    /// words actually made it into the dictionary is known only after adding).
    /// tag: only the latest notice from the same text box tracking is kept; if the content
    /// changes (one more word, one different), it's swapped in place, not queued
    func ask(_ text: String, tag: Int? = nil, action: String, icon: String = "text.book.closed.fill", perform: @escaping () -> String) {
        post((text, tag, action, perform, icon, askLife, true, true, nil, false, false))
    }

    private func post(_ n: Notice, urgent: Bool = false) {
        let tag = n.tag
        if let tag {
            pendingNotices.removeAll { $0.tag == tag }
            if case .notice = model.phase, shownNotice?.tag == tag { showNotice(n); return }
        }
        if urgent {
            if case .notice = model.phase, let shown = shownNotice {
                pendingNotices.insert(shown, at: 0)   // The one being shown goes back to the front of the queue; this one shows first
                showNotice(n)
                return
            }
            guard model.phase == .idle else { pendingNotices.insert(n, at: 0); return }
            showNotice(n)
            return
        }
        guard model.phase == .idle else { pendingNotices.append(n); return }
        showNotice(n)
    }

    /// Drop all notices (the debug commands use this between two tests)
    func dismissNotices() {
        pendingNotices = []
        shownNotice = nil
        doneWork?.cancel(); doneWork = nil
        model.phase = .idle
    }

    /// Debug (`--learn-test`): what the pill looks like now, and whether the window is really showing
    var debugState: String {
        let visible = panel?.isVisible ?? false, clear = panel?.occlusionState.contains(.visible) ?? false
        return "胶囊: \(model.phase)  窗口显示着: \(visible)  没被挡住: \(clear)  位置: \(panel?.frame ?? .zero)"
    }

    /// Debug (`--learn-test`): the center of the notice's button (screen coordinates, origin at
    /// bottom left). nil when no notice is showing or the pill is docked at a side
    var noticeButtonCenter: CGPoint? {
        guard case .notice = model.phase, dock == .bottom, let frame = panel?.frame else { return nil }
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let button = (model.noticeAction as NSString).size(withAttributes: [.font: font]).width + 20
        let capsule = min(noticeWidth, size.width) - 20   // The pill is a bit narrower than the clickable area (noticeWidth)
        return CGPoint(x: frame.midX + capsule / 2 - 12 - button / 2, y: frame.minY + 3 + 17)
    }

    /// Whether this source's notice is still around: showing, or queued until the pill is idle again
    func hasNotice(tag: Int) -> Bool {
        shownNotice?.tag == tag || pendingNotices.contains { $0.tag == tag }
    }

    /// This source's notice is showing on the pill (not queued): the user can see it
    func isShowing(tag: Int) -> Bool {
        guard case .notice = model.phase else { return false }
        return shownNotice?.tag == tag
    }

    /// Void this source's notice (the word in it has been removed): don't show it if not shown yet, dismiss it if showing
    func cancelNotice(tag: Int) {
        pendingNotices.removeAll { $0.tag == tag }
        guard case .notice = model.phase, shownNotice?.tag == tag else { return }
        shownNotice = nil
        doneWork?.cancel(); doneWork = nil
        model.phase = .idle
        set(.idle)
    }

    private func showNotice(_ n: Notice) {
        let text = n.text, perform = n.perform
        defer { n.onShow?() }   // Tell the source only once it's shown (it may come right back to ask isShowing)
        model.noticeAction = n.action
        model.noticeIcon = n.icon
        model.noticeWrap = n.wrap
        model.noticeProminent = n.ask
        doneWork?.cancel(); doneWork = nil
        shownNotice = n
        let doneSeconds = n.ask ? 1.8 : 1.5
        model.onNoticeAction = { [weak self] in
            guard let self, case .notice = self.model.phase else { return }
            // perform may dismiss this very notice ("Restore": restoreCancelled → cancelNotice): then don't show the next queued one yet,
            // or clearing shownNotice and showing "Restoring…" below would cover the one just
            // shown and lose it. Show it after the click and its line are done
            self.actionInProgress = true
            let done = perform()
            self.actionInProgress = false
            self.shownNotice = nil
            // Nothing to say after the click (e.g. the app to quit didn't quit): go straight back to idle instead of showing an empty "done"
            if done.isEmpty { self.model.phase = .idle; self.set(.idle) } else { self.finish(done, seconds: doneSeconds) }
        }
        // How wide the pill is (the button must be clickable, and transparent areas must
        // not block the windows below): icon + text + button + padding
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
            + KeyText.extraWidth(text, size: 13, keys: KeyText.currentKeys)   // Key names drawn as keycaps are a bit wider
        let actionWidth = n.action.isEmpty ? -24 : (n.action as NSString).size(withAttributes: [.font: font]).width
        // No wider than the window (see hitRect); longer text is truncated in the pill. Wrappable ones: text at most wrapWidth wide, in two lines
        noticeWidth = ceil((n.wrap ? min(textWidth, Self.wrapWidth) : textWidth) + actionWidth) + 96
        model.phase = .notice(text)
        noticeHardEnd = ProcessInfo.processInfo.systemUptime + n.seconds + (n.hold ? noticeHoverExtra : 0)
        endNotice(after: n.seconds)
    }

    /// Dismiss the notice after a while. Question and undoable notices with the mouse resting on them
    /// (most likely about to click) wait a bit longer; at most noticeHoverExtra seconds more
    private func endNotice(after seconds: Double) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, case .notice = self.model.phase else { return }
            let left = self.noticeHardEnd - ProcessInfo.processInfo.systemUptime
            if self.model.hovering, left > 0.05 { self.endNotice(after: min(1.5, left)); return }
            self.shownNotice = nil
            self.model.phase = .idle
            self.set(.idle)   // Show the next notice, if any
        }
        doneWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Maximum text width of a wrappable notice (wrap)
    static let wrapWidth: CGFloat = 340
    /// Self-test: how wide the pill is for the current notice (the clickable area)
    var noticeWidthForTesting: CGFloat { noticeWidth }

    func push(level: Double) {
        guard model.phase == .recording else { return }
        var l = model.levels
        l.removeFirst()
        l.append(level)
        model.levels = l
    }

    // MARK: Follow the cursor across screens, hover

    private func tick() {
        if !dragging { follow(force: false) }
        let m = NSEvent.mouseLocation
        let inside = hitRect().contains(m)
        panel.ignoresMouseEvents = !inside
        let now = ProcessInfo.processInfo.systemUptime
        if inside {
            unhoverAt = nil
            if !model.hovering { model.hovering = true }
        } else if model.hovering {
            if let t = unhoverAt { if now - t > 0.25 { model.hovering = false; unhoverAt = nil } } else { unhoverAt = now }
        }
        if let r = result {
            // The mouse is on the card, or editing text inside it (the card became the key window): don't
            // close it automatically; close it resultLife seconds after the mouse leaves.
            // An edited card doesn't close automatically (only a click outside closes it)
            if r.frame.insetBy(dx: -8, dy: -8).contains(m) || r.isKeyWindow { resultShownAt = now }
            else if now - resultShownAt > resultLife, draft?.touched != true { closeResult() }
        }
    }

    /// When the cursor moves to another screen, the pill follows. Not while the cursor is still near the pill
    /// (resting on the edge between two screens, overshooting while moving toward the pill):
    /// otherwise, with two screens side by side, a pill at their shared edge would
    /// jump to the far side of the other screen at the slightest touch
    private func follow(force: Bool) {
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.underMouse else { return }
        guard force || s != screen else { return }
        if !force, model.hovering || panel.frame.insetBy(dx: -80, dy: -80).contains(m) { return }
        screen = s
        panel.setFrame(frame(on: s, dock: dock), display: true)
        if let r = result { position(r) }
    }

    /// The pill window's frame on a given screen and dock position
    private func frame(on s: NSScreen, dock: PillDock) -> NSRect {
        let vf = s.visibleFrame
        switch dock {
        // The pill is 3 points in total from the screen edge (or Dock): the window touches the edge, the pill leaves 3
        // points inside the window (asked to sit a bit closer to the edge; it used to be 2 + 6 = 8 points)
        case .bottom: return NSRect(x: (vf.midX - size.width / 2).rounded(), y: vf.minY, width: size.width, height: size.height)
        case .left: return NSRect(x: vf.minX, y: (vf.midY - sideSize.height / 2).rounded(), width: sideSize.width, height: sideSize.height)
        case .right: return NSRect(x: vf.maxX - sideSize.width, y: (vf.midY - sideSize.height / 2).rounded(),
                                   width: sideSize.width, height: sideSize.height)
        }
    }

    // MARK: Drag to move

    /// The three dock positions (the pill's center in screen coordinates)
    private func anchors(_ s: NSScreen) -> [(PillDock, CGPoint)] {
        let vf = s.visibleFrame
        return [(.bottom, CGPoint(x: vf.midX, y: vf.minY + 23)), (.left, CGPoint(x: vf.minX + 25, y: vf.midY)),
                (.right, CGPoint(x: vf.maxX - 25, y: vf.midY))]
    }

    private func nearest(to m: CGPoint, on s: NSScreen) -> PillDock {
        anchors(s).min { hypot($0.1.x - m.x, $0.1.y - m.y) < hypot($1.1.x - m.x, $1.1.y - m.y) }!.0
    }

    private func dragChanged() {
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? screen else { return }
        if !dragging {
            dragging = true
            // Block taps as soon as dragging starts (not on release): in SwiftUI there's no
            // guarantee whether the button's tap or the drag end arrives first on release;
            // if the tap came first, the release would start / stop recording, and releasing a drag over × would even throw away the recording
            model.suppressTap = true
            grabOffset = CGPoint(x: m.x - panel.frame.minX, y: m.y - panel.frame.minY)
            closeResult()
        }
        panel.setFrameOrigin(NSPoint(x: m.x - grabOffset.x, y: m.y - grabOffset.y))
        snap.show(on: s, highlight: nearest(to: m, on: s))
    }

    private func dragEnded() {
        guard dragging else { return }
        dragging = false
        snap.hide()
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? screen else { return }
        dock = nearest(to: m, on: s)
        UserDefaults.standard.set(dock.rawValue, forKey: "pillDock")
        screen = s
        model.dock = dock
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            panel.animator().setFrame(frame(on: s, dock: dock), display: true)
        }
        // The mouse is still over a button on release: don't treat it as a click (start / stop recording)
        model.suppressTap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.model.suppressTap = false }
    }

    /// The area where the pill takes the mouse (screen coordinates): when collapsed, a bit larger than the visible bar, so it's easy to hover
    private func hitRect() -> CGRect {
        let f = panel.frame
        if dragging { return f }
        if dock != .bottom {
            // Sides: the vertical pill hugs the screen edge, vertically centered
            let s: CGSize
            switch model.phase {
            case .idle: s = model.hovering ? CGSize(width: 50, height: 70) : CGSize(width: 26, height: 80)
            case .recording: s = CGSize(width: 50, height: 236 + (model.captures > 0 ? 34 : 0))   // Plus the camera + count below
            case .notice: s = CGSize(width: min(noticeWidth, sideSize.width), height: model.noticeWrap ? 80 : 44)   // Vertical pill + text with a button next to it (wrappable ones up to three lines)
            default: s = .zero
            }
            let x = dock == .left ? f.minX : f.maxX - s.width
            return CGRect(x: x, y: f.midY - s.height / 2, width: s.width, height: s.height)
        }
        let s: CGSize
        switch model.phase {
        case .idle: s = model.hovering ? CGSize(width: 150, height: 44) : CGSize(width: 76, height: 22)
        case .recording: s = CGSize(width: 220 + (model.captures > 0 ? 36 : 0), height: 44)   // Plus the camera + count after the timer
        case .notice: s = CGSize(width: min(noticeWidth, size.width), height: model.noticeWrap ? 64 : 44)
        default: s = .zero   // Processing, done: nothing to click
        }
        return CGRect(x: f.midX - s.width / 2, y: f.minY, width: s.width, height: s.height)
    }

    // MARK: Result card

    /// Pop up the result above the pill: text + screenshots, saying it's been copied
    /// to the clipboard; the content can be edited right in the card
    func showResult(session text: String, dir: URL) {
        closeResult()
        let draft = ResultDraft(session: text, dir: dir)
        guard !draft.units.isEmpty else { return }
        self.draft = draft
        let view = ResultEditor(draft: draft, onClose: { [weak self] in self?.closeResult() },
                                onSize: { [weak self] size in self?.resizeResult(size) })
            .fixedSize()
        let host = FirstMouseHostingView(rootView: view)
        let p = EditablePanel(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false   // SwiftUI draws the shadow
        p.level = PillController.windowLevel
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = true   // Clicking screenshots or dragging doesn't take the keyboard; it becomes the key window only when editing text starts
        p.contentView = host
        result = p
        position(p)
        p.orderFrontRegardless()
        resultShownAt = ProcessInfo.processInfo.systemUptime
        // A click anywhere outside the card: close it (changes are already saved and copied automatically)
        resultMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let r = self.result, !r.frame.contains(NSEvent.mouseLocation) else { return }
                self.closeResult()
            }
        }
    }

    /// The content changed (something deleted, text edited): the card grows or shrinks with it, its bottom edge staying put against the pill
    private func resizeResult(_ size: CGSize) {
        guard let r = result, abs(r.frame.height - size.height) > 0.5 || abs(r.frame.width - size.width) > 0.5 else { return }
        r.setContentSize(size)
        position(r)
    }

    /// learnAfter: learn the words edited in the card after this long (used when closing the card at recording start:
    /// learning checks the spelling dictionary and runs word segmentation, and mustn't hold up key handling)
    func closeResult(learnAfter: Double = 0) {
        if let m = resultMonitor { NSEvent.removeMonitor(m); resultMonitor = nil }
        // Take the draft first, then do the rest: adding words posts a "settings changed" notification,
        // which comes back to close the card again, and the same edits must not be learned twice
        let closing = draft
        draft = nil
        closing?.flush()
        // A misheard word fixed in the card: add the corrected word to the dictionary and offer an undo. Edits
        // across several passages count as one (a card learns at most two words, announced once)
        if let edits = closing?.speechEdits(), !edits.isEmpty {
            let original = edits.map(\.original).joined(separator: "\n\n")
            let edited = edits.map(\.edited).joined(separator: "\n\n")
            let learn = { CorrectionLearner.learn(baseline: original, final: edited, speech: original.components(separatedBy: "\n")) }
            if learnAfter > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + learnAfter, execute: learn) } else { learn() }
        }
        guard let r = result else { return }
        result = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            r.animator().alphaValue = 0
        }, completionHandler: { r.orderOut(nil) })
    }

    /// Result card: docked at the bottom, above the pill; docked left, to the right of the
    /// pill; docked right, to its left (vertically centered, kept on screen)
    private func position(_ r: NSPanel) {
        let f = panel.frame
        let s = r.frame.size
        switch dock {
        case .bottom:
            r.setFrameOrigin(NSPoint(x: (f.midX - s.width / 2).rounded(), y: f.minY + 46))
        case .left, .right:
            let vf = (screen ?? NSScreen.main)?.visibleFrame ?? f
            let x = dock == .left ? f.minX + 44 : f.maxX - 44 - s.width
            let y = min(max(vf.minY, (f.midY - s.height / 2).rounded()), vf.maxY - s.height)
            r.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }
}

final class PillModel: ObservableObject {
    enum Phase: Equatable { case idle, starting, recording, processing(String), done(String), notice(String) }
    @Published var phase: Phase = .idle
    @Published var hovering = false
    @Published var levels: [Double] = Array(repeating: 0, count: 15)
    @Published var elapsed = 0
    /// Near the per-recording limit (30 s left on Free, 1 minute on Pro, see
    /// RecordingLimit): the timer switches to a countdown, seconds remaining
    @Published var remaining: Int?
    /// The timer on the pill: counts up normally, counts down near the limit
    var clockText: String {
        let t = remaining ?? elapsed
        return String(format: "%d:%02d", t / 60, t % 60)
    }
    /// How many actions captured while recording will be listed and screenshotted (point, click, select):
    /// the count next to the camera after the timer, hidden at 0 (see PillController.captured)
    @Published var captures = 0
    /// +1 for each new capture: the camera and count "bounce" (no bounce with Reduce Motion)
    @Published var capturePulse = 0
    /// The line Pointing at "…" above the pill while recording (with a camera icon in front),
    /// shown about 1.5 s; nil = hidden. A new one replaces the old one, no stacking
    @Published var captureCaption: String?
    /// The hint when hovering while idle, e.g. "Hold fn to talk · press to start recording"
    @Published var hint = ""
    @Published var dock: PillDock = .bottom
    /// Just finished a drag: the release doesn't count as a click
    var suppressTap = false
    var onRecord: () -> Void = {}
    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}
    var onDragChanged: () -> Void = {}
    var onDragEnded: () -> Void = {}
    /// The notice's button was clicked ("Add")
    var onNoticeAction: () -> Void = {}
    /// The notice button's label
    @Published var noticeAction = ""
    @Published var noticeIcon = "text.book.closed.fill"
    /// This notice may wrap to two lines (see wrap in PillController.undoable)
    @Published var noticeWrap = false
    /// Whether the notice button is white (when asking the user whether to do something: it's the only thing this notice asks the user to do)
    @Published var noticeProminent = false
}

enum PillDock: String { case bottom, left, right }

/// A floating panel that doesn't take focus: clicking its buttons doesn't take input focus away from the app you're typing in
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// When the window isn't in front, the first click works (no need to click once to "activate" it first)
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Pill

struct PillView: View {
    @ObservedObject var model: PillModel
    private let red = Color(red: 1, green: 0.27, blue: 0.3)

    var body: some View {
        Group {
            if model.dock == .bottom { bottom } else { side }
        }
        // Press and drag: change the dock position (snaps to bottom center, left middle or right middle on release)
        .simultaneousGesture(DragGesture(minimumDistance: 4)
            .onChanged { _ in model.onDragChanged() }
            .onEnded { _ in model.onDragEnded() })
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: model.phase)
        .animation(.spring(response: 0.26, dampingFraction: 0.9), value: model.hovering)
        // The pill widens when the camera appears (Reduce Motion: fade only); the line above fades in and out
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.82), value: model.captures)
        // The line fades only when it appears or goes away; text changes (a name filled
        // in, a click replacing a point) happen in place without flicker
        .animation(.easeInOut(duration: 0.2), value: model.captureCaption == nil)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The line above the pill while recording (at the sides: next to it): camera icon (the
    /// same one as the count, meaning "this took a screenshot") + Pointing at "…",
    /// styled like the idle hover hint
    private func captionBubble(_ text: String) -> some View {
        // No fixedSize: takes the width it's given; if it doesn't fit (a very long line in the
        // 380-wide side window), it ends in "…" instead of being cut off by the window edge
        HStack(spacing: 5) {
            Image(systemName: "camera.fill").font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.75))
            Text(text).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.tail)
        }
            .foregroundStyle(.white)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.86)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
    }

    /// The camera + capture count next to the timer: appears on the first capture, then
    /// "bounces" with each new one. vertical: stacked vertically in the side pill
    @ViewBuilder private func captureBadge(vertical: Bool) -> some View {
        let parts = Group {
            Image(systemName: "camera.fill").font(.system(size: vertical ? 9 : 10, weight: .medium))
            Text("\(model.captures)")
                .font(.system(size: vertical ? 10 : 12, weight: .medium).monospacedDigit())
                .contentTransition(reduceMotion ? .identity : .numericText())
        }
        Group {
            if vertical { VStack(spacing: 2) { parts } } else { HStack(spacing: 3) { parts } }
        }
        .foregroundStyle(.white.opacity(0.75))
        .fixedSize()
        .keyframeAnimator(initialValue: 1.0, trigger: reduceMotion ? 0 : model.capturePulse) { content, scale in
            content.scaleEffect(scale)
        } keyframes: { _ in
            CubicKeyframe(1.28, duration: 0.09)
            SpringKeyframe(1.0, duration: 0.32, spring: .init(response: 0.3, dampingRatio: 0.55))
        }
        .help(L.t("capture.help"))
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.4)))
    }

    private func tap(_ f: @escaping () -> Void) -> () -> Void { { if !model.suppressTap { f() } } }

    /// Screen bottom: a horizontal pill, with notices above it
    private var bottom: some View {
        VStack(spacing: 7) {
            Spacer(minLength: 0)
            if model.phase == .idle, model.hovering, !model.hint.isEmpty {
                KeyText(text: model.hint, size: 12)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(Capsule().fill(Color.black.opacity(0.86)))
                    .transition(.opacity.combined(with: .offset(y: 4)))
            }
            if model.phase == .recording, let caption = model.captureCaption {
                captionBubble(caption)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 4)))
            }
            capsule
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 3)
    }

    /// Screen left / right: a vertical pill hugging the screen edge; text (notices,
    /// processing steps, Pasted) pops out next to it toward the screen
    private var side: some View {
        let left = model.dock == .left
        let text: String? = {
            switch model.phase {
            case .idle: return model.hovering && !model.hint.isEmpty ? model.hint : nil
            case .starting: return L.t("pill.preparing")
            case .processing(let m), .done(let m), .notice(let m): return m
            case .recording: return model.captureCaption   // Recording: [camera] Pointing at "…"
            }
        }()
        var action = false
        if case .notice = model.phase { action = true }
        // The line while recording (element name, selected text) uses plain text: fn and ⌘ inside it aren't drawn as keycaps
        let plain = model.phase == .recording
        return HStack(spacing: 8) {
            if !left, let text { if plain { captionBubble(text).transition(.opacity) } else { bubble(text, action: action) } }
            vertical
            if left, let text { if plain { captionBubble(text).transition(.opacity) } else { bubble(text, action: action) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: left ? .leading : .trailing)
        .padding(.horizontal, 3)
    }

    private func bubble(_ text: String, action: Bool = false) -> some View {
        // Wrappable notices (one-time explanations): up to three lines, taking the width they're given,
        // on a rounded rectangle (a pill several lines tall is too round at the ends)
        let wrap = action && model.noticeWrap
        return HStack(spacing: 8) {
            // The side window is narrow (380): wrap to three lines (two at the bottom)
            KeyText(text: text, size: 12).font(.system(size: 12, weight: .medium)).lineLimit(wrap ? 3 : 1)
                .fixedSize(horizontal: false, vertical: wrap)
            if action, !model.noticeAction.isEmpty { noticeButton }
        }
        .foregroundStyle(.white)
        .padding(.leading, 11).padding(.trailing, action && !model.noticeAction.isEmpty ? 6 : 11)
        .padding(.vertical, wrap ? 7 : (action && !model.noticeAction.isEmpty ? 4 : 6))
        .background(RoundedRectangle(cornerRadius: wrap ? 16 : 100, style: .continuous).fill(Color.black.opacity(0.86)))
        .transition(.opacity)
    }

    /// The button after the notice. The "Add" after "Add GLM to your dictionary?" is black on
    /// white: the only thing this notice asks the user to do, so it must stand out;
    /// other notices' buttons ("Restore", "View", "Don't Remind Me") are translucent
    @ViewBuilder private var noticeButton: some View {
        if model.noticeProminent {
            Button(action: tap(model.onNoticeAction)) {
                Text(model.noticeAction).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.88))
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(Capsule().fill(Color.white.opacity(0.94)))
            }
            .buttonStyle(.plain)
        } else {
            Button(action: tap(model.onNoticeAction)) {
                Text(model.noticeAction).font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 9).frame(height: 22)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
            }
            .buttonStyle(.plain)
        }
    }

    /// The vertical pill (sides)
    @ViewBuilder private var vertical: some View {
        switch model.phase {
        case .idle where !model.hovering:
            Capsule()
                .fill(Color(white: 0.45, opacity: 0.6))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.3), lineWidth: 0.5))
                .frame(width: 7, height: 40)
                .padding(.horizontal, 4)
        case .idle:
            Button(action: tap(model.onRecord)) {
                Circle().fill(red).frame(width: 10, height: 10).darkVertical(height: 44)
            }
            .buttonStyle(.plain)
            .help(L.t("pill.start"))
        case .starting, .processing:
            Spinner().darkVertical(height: 34)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green).darkVertical(height: 34)
        case .notice:
            Image(systemName: model.noticeIcon).font(.system(size: 12)).darkVertical(height: 34)
        case .recording:
            VStack(spacing: 9) {
                Button(action: tap(model.onCancel)) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.cancel"))
                PulsingDot(color: red)
                VerticalWaveform(levels: model.levels)
                Text(model.clockText)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(model.remaining == nil ? 0.75 : 1))
                    .fixedSize()
                if model.captures > 0 { captureBadge(vertical: true) }
                Button(action: tap(model.onStop)) {
                    RoundedRectangle(cornerRadius: 2.5).fill(Color.white).frame(width: 9, height: 9)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.stop"))
            }
            // The two round buttons at top and bottom (22pt) sit 6pt from the edge: concentric with the semicircular ends of the pill (34pt wide)
            .padding(.vertical, (34 - 22) / 2)
            .darkVertical(height: nil)
        }
    }

    @ViewBuilder private var capsule: some View {
        switch model.phase {
        case .idle where !model.hovering:
            Capsule()
                .fill(Color(white: 0.45, opacity: 0.6))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.3), lineWidth: 0.5))
                .frame(width: 40, height: 7)
                .padding(.bottom, 4)
        case .idle:
            Button(action: tap(model.onRecord)) {
                HStack(spacing: 7) {
                    Circle().fill(red).frame(width: 9, height: 9)
                    Text(L.t("pill.start")).font(.system(size: 13, weight: .medium))
                }
                .dark()
            }
            .buttonStyle(.plain)
        case .starting:
            HStack(spacing: 8) {
                Spinner()
                Text(L.t("pill.preparing")).font(.system(size: 13, weight: .medium))
            }
            .dark()
        case .recording:
            HStack(spacing: 10) {
                // The × on the left: discard this recording (no transcription, no paste, recorded files deleted); the ■ on the right stops normally
                Button(action: tap(model.onCancel)) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.cancel"))
                PulsingDot(color: red)
                Waveform(levels: model.levels)
                // Near the limit: a countdown, same font size, no color change, no blinking; only the opacity goes from 0.75 to 1
                Text(model.clockText)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(model.remaining == nil ? 0.75 : 1))
                if model.captures > 0 { captureBadge(vertical: false) }
                Button(action: tap(model.onStop)) {
                    RoundedRectangle(cornerRadius: 2.5).fill(Color.white).frame(width: 9, height: 9)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.stop"))
            }
            // The round buttons at both ends (22pt) sit 6pt from the edge: exactly concentric with the semicircular ends of the pill (34pt tall)
            .dark(horizontal: (34 - 22) / 2)
        case .processing(let message):
            HStack(spacing: 8) {
                Spinner()
                Text(message).font(.system(size: 13, weight: .medium)).lineLimit(1)
            }
            .dark()
        case .done(let message):
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                Text(message).font(.system(size: 13, weight: .medium)).lineLimit(1)
            }
            .dark()
        case .notice(let message) where model.noticeWrap:
            // Wrappable notices (one-time explanations): text at most wrapWidth wide, up to two lines;
            // on a rounded rectangle (a pill two lines tall is too round at the ends)
            HStack(spacing: 8) {
                Image(systemName: model.noticeIcon).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                KeyText(text: message, size: 13).font(.system(size: 13, weight: .medium)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: PillController.wrapWidth, alignment: .leading)
                if !model.noticeAction.isEmpty { noticeButton }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: 34)
            .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Color.black.opacity(0.84)))
            .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 7, y: 2)
            .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottom)))
        case .notice(let message):
            HStack(spacing: 8) {
                Image(systemName: model.noticeIcon).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                KeyText(text: message, size: 13).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if !model.noticeAction.isEmpty { noticeButton }
            }
            .dark(horizontal: 12)
        }
    }
}

private extension View {
    /// Dark pill look
    func dark(horizontal: CGFloat = 15) -> some View {
        self.foregroundStyle(.white)
            .padding(.horizontal, horizontal)
            .frame(height: 34)
            .background(Capsule().fill(Color.black.opacity(0.84)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 7, y: 2)
            .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottom)))
    }
}

private extension View {
    /// The vertical dark pill (sides): 34pt wide; with height nil, as tall as its content
    func darkVertical(height: CGFloat?) -> some View {
        self.foregroundStyle(.white)
            .frame(width: 34, height: height)
            .background(Capsule().fill(Color.black.opacity(0.84)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 7, y: 2)
            .transition(.opacity.combined(with: .scale(scale: 0.85)))
    }
}

/// Vertical waveform (sides, while recording): horizontal bars scrolling from bottom to top
struct VerticalWaveform: View {
    var levels: [Double]
    var body: some View {
        VStack(alignment: .center, spacing: 2.5) {
            ForEach(levels.indices.reversed(), id: \.self) { i in
                let edge = sin(Double(i + 1) / Double(levels.count + 1) * .pi)
                Capsule()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 3 + 15 * CGFloat(levels[i] * (0.55 + 0.45 * edge)), height: 3)
            }
        }
        .frame(width: 22)
        .animation(.easeOut(duration: 0.1), value: levels)
    }
}

/// The three dock positions shown while dragging the pill: bottom center (horizontal), left
/// middle, right middle (vertical); the one closest to the cursor lights up
@MainActor
final class SnapOverlay {
    private var panel: NSPanel?
    private let model = SnapModel()

    func show(on s: NSScreen, highlight: PillDock) {
        if panel == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = PillController.windowLevel
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: SnapView(model: model))
            panel = p
        }
        guard let p = panel else { return }
        if p.frame != s.visibleFrame { p.setFrame(s.visibleFrame, display: true) }
        if model.highlight != highlight { model.highlight = highlight }
        if !p.isVisible { p.alphaValue = 1; p.orderFrontRegardless() }
    }

    func hide() { panel?.orderOut(nil) }
}

final class SnapModel: ObservableObject {
    @Published var highlight: PillDock = .bottom
}

private struct SnapView: View {
    @ObservedObject var model: SnapModel
    var body: some View {
        GeometryReader { g in
            ZStack {
                slot(.bottom, size: CGSize(width: 120, height: 34)).position(x: g.size.width / 2, y: g.size.height - 6 - 17)
                slot(.left, size: CGSize(width: 34, height: 120)).position(x: 6 + 17, y: g.size.height / 2)
                slot(.right, size: CGSize(width: 34, height: 120)).position(x: g.size.width - 6 - 17, y: g.size.height / 2)
                // Next to the lit one, the line "Release to dock here"
                let (x, y): (CGFloat, CGFloat) = {
                    switch model.highlight {
                    case .bottom: return (g.size.width / 2, g.size.height - 6 - 34 - 22)
                    case .left: return (6 + 34 + 70, g.size.height / 2)
                    case .right: return (g.size.width - 6 - 34 - 70, g.size.height / 2)
                    }
                }()
                Text(L.t("pill.dropHere")).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.black.opacity(0.8)))
                    .fixedSize()
                    .position(x: x, y: y)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.highlight)
    }

    private func slot(_ d: PillDock, size: CGSize) -> some View {
        let on = model.highlight == d
        return Capsule()
            .fill(Color.black.opacity(on ? 0.35 : 0.12))
            .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.9 : 0.5), style: StrokeStyle(lineWidth: 1.5, dash: on ? [] : [5, 4])))
            .frame(width: size.width, height: size.height)
    }
}

/// Waveform: recent audio levels scrolling from right to left; taller in the middle and a bit lower at the ends, for a softer look
struct Waveform: View {
    var levels: [Double]
    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(levels.indices, id: \.self) { i in
                let edge = sin(Double(i + 1) / Double(levels.count + 1) * .pi)   // Taper the ends a bit
                Capsule()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 3, height: 3 + 17 * CGFloat(levels[i] * (0.55 + 0.45 * edge)))
            }
        }
        .frame(height: 22)
        .animation(.easeOut(duration: 0.1), value: levels)
    }
}

/// Spinner: a white arc rotating at a steady speed
struct Spinner: View {
    @State private var spinning = false
    var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: 13, height: 13)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .onAppear { withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { spinning = true } }
    }
}

struct PulsingDot: View {
    var color: Color
    @State private var dim = false
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .opacity(dim ? 0.35 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true } }
    }
}
