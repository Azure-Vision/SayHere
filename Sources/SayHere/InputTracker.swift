import AppKit
import QuartzCore

/// One mouse event. Coordinates are normalized relative to the recorded display (0–1, origin top left).
struct InputEvent: Codable {
    /// point: wiggling / circling somewhere while talking (see PointingTracker).
    /// hover (cursor resting) only exists in recordings from older versions: a resting cursor is just parked there, so it's
    /// no longer recorded, listed or screenshotted (only wiggling, clicking and dragging take screenshots).
    /// scroll also only exists in recordings from older versions: no longer recorded, listed,
    /// screenshotted or uploaded
    /// click (including double / triple click to select words, right and middle click) also only exists in recordings from older versions: no longer recorded
    /// or screenshotted.
    /// Old recordings can still list them and be retranscribed
    enum Kind: String, Codable { case click, drag, scroll, hover, point, move }

    var kind: Kind
    var t: Double                       // start time (seconds, relative to recording start)
    var x: Double
    var y: Double
    var button: String? = nil           // left / right / middle
    var clickCount: Int? = nil          // 1 single click, 2 double click (word), 3 triple click (line)
    var endT: Double? = nil             // end time of drag / scroll / point
    var endX: Double? = nil
    var endY: Double? = nil
    var path: [[Double]]? = nil         // drag / point path [[t,x,y], ...]
    var scrollDX: Double? = nil         // total scroll amount (scrolls recorded by older versions; positive = content scrolled up / left)
    var scrollDY: Double? = nil
    var app: String? = nil
    var bundle: String? = nil           // the app's bundle id (app names follow the system language; "Help improve" uses it to recognize password managers)
    var window: String? = nil
    var windowID: Int? = nil            // window number (Windows.Info.id)
    var id: Int? = nil                  // sequence number of non-move events, used to fill in what Accessibility reads later
    var selectedText: String? = nil     // selected text as read by Accessibility; "" = confirmed nothing selected; nil = unreadable
    var selectionStale: Bool? = nil     // true: re-reads still match the previous selection exactly, probably the app still reporting the old one (only then is it read from the screenshot)
    var element: String? = nil          // UI element under the cursor, e.g. button "Submit"
    var shown: Bool? = nil              // in events.jsonl: whether it appears in session.md (false = judged unimportant)
    var shot: Int? = nil                // in events.jsonl: the screenshot number (N.jpg). Retranscribing re-filters scrolls and finds the screenshots by it (see Retranscribe)
    var shape: String? = nil            // point: shape drawn while the laser pointer was on, check / cross / arrow (GestureShape; absent if unrecognized). For arrows x, y are the tip
    /// Done on another screen (not the recorded one): that screen's name; x, y and path are
    /// relative to that screen (0–1), and its screenshot is taken separately (ScreenShots).
    /// nil = the recorded screen (always so in recordings from older versions)
    var screen: String? = nil
    var screenSize: [Double]? = nil     // pixel size of that screen's screenshot [width, height] (events.jsonl converts coordinates to pixels with it)
}

/// Captures mouse selections (press and drag), wiggle-pointing and paths. Clicks aren't recorded (only selections and wiggles, see InputEvent.Kind);
/// a resting cursor isn't recorded: resting is just parking the cursor, not pointing (to point, wiggle).
/// Uses an NSEvent global monitor + polling the cursor position (10 Hz for paths,
/// 60 Hz for wiggle detection); this part doesn't need Accessibility permission.
/// With Accessibility permission, the selected text and the name of the UI element under the cursor are also read in the background (see AX).
final class InputTracker {
    private(set) var events: [InputEvent] = []
    private var monitors: [Any] = []
    private var timer: Timer?
    private var ticker: FrameTicker?

    private var t0: CFTimeInterval = 0
    private var bounds: CGRect = .zero

    // Press state
    private var downT: Double = 0
    private var downPoint: CGPoint = .zero
    private var dragPath: [[Double]] = []
    private var isDragging = false
    private var lastDragSampleT: Double = 0
    private var mouseIsDown = false
    /// This press happened in one of Say Here's own windows (received by the in-app monitor):
    /// text fields take the following drag and mouse-up events themselves during a drag-select,
    /// so the monitor never sees them; tick fills in the drag path from the cursor position instead and treats the mouse as released once it sees the button up
    private var ownWindowPress = false

    private var lastMove: (x: Double, y: Double)?

    /// Other screens (no video recorded, pointing and selections still recorded, screenshots taken separately, see MultiScreen.swift) and their overlays
    private var others: [(screen: OtherScreen, overlay: PointerOverlay?)] = []
    /// Screenshots of actions on other screens (built by AppDelegate and passed in; nil = none taken)
    var screenShots: ScreenShots?
    /// Which other screen this mouse press is on (nil = the recorded one): the whole drag path is computed relative to it
    private var downScreen: Int?
    /// Which screen the cursor was on last frame (screen changed: wiggle detection starts over)
    private var lastScreenKey: Int?
    /// When a backup screenshot was last taken on another screen
    private var lastLitShot = -Double.infinity

    // Wiggle-pointing
    private let pointing = PointingTracker()
    private var overlay: PointerOverlay?
    /// How pointing is recorded (auto / only while a key is held / off, see PointerMode):
    /// fixed when recording starts; changing the setting mid-recording takes effect next time
    private var mode: PointerMode = .auto
    /// Hold-key mode: detects "that key alone held down"; the path the cursor travels while it's held
    private var hold: HoldKeyDetector?
    private var holdSamples: [(t: Double, p: CGPoint)] = []
    /// Don't record this mouse press (hold-key mode, key not held when pressed): the following drag and release aren't recorded either
    private var ignorePress = false

    // Parameters
    /// A press becomes a drag (a selection, which gets recorded) once the pointer gets more than this far from where it was pressed, at any moment
    /// before release: dragging out and back to the start still counts. The setup assistant's practice line uses the same rule (isDrag, see
    /// OnboardingModel.selectGesture)
    static let dragThreshold: CGFloat = 6        // point
    /// Whether a press at start whose pointer has since been at each of points is a drag (dragThreshold)
    static func isDrag(from start: CGPoint, through points: [CGPoint]) -> Bool {
        points.contains { hypot($0.x - start.x, $0.y - start.y) > dragThreshold }
    }


    // Accessibility reads (background serial queue, results back on the main thread)
    private let axQueue = DispatchQueue(label: "agentcapture.ax")
    private let axGroup = DispatchGroup()
    private var axResults: [Int: (text: String?, element: String?, stale: Bool)] = [:]
    private var lastSelection: (text: String, at: CGPoint)?   // text and position read for the previous selection (read and written on axQueue only)
    private var nextID = 0

    /// - Parameter overlay: the overlay built before recording starts (laser pointer, selection marks); nil means none shown
    /// - Parameter others: other screens and their overlays (built before recording; empty = only the recorded screen)
    func start(t0: CFTimeInterval, displayBounds: CGRect, overlay: PointerOverlay? = nil,
               others: [(screen: OtherScreen, overlay: PointerOverlay?)] = []) {
        self.t0 = t0
        self.bounds = displayBounds
        self.others = others
        for o in others { o.overlay?.isActive = PointerOverlay.enabled }
        events = []
        axResults = [:]
        nextID = 0
        lastMove = nil
        if AX.isTrusted {
            // Turn on the web Accessibility trees of on-screen apps (especially Electron / Chrome) in advance. Only AXManualAccessibility:
            // apps that ignore it (the new ChatGPT) need AXEnhancedUserInterface, which has bigger side effects, so that's only for paste targets (see WebAXSession)
            for pid in onScreenPIDs() { enableWeb(pid) }
        }
        mode = PointerMode.current
        var mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        // Hold-key mode: watch modifier keys too (only presses, releases and whether other keys are involved, not which keys)
        if mode == .hold {
            mask.formUnion([.flagsChanged, .keyDown])
            let h = HoldKeyDetector()
            h.onStart = { [weak self] _ in self?.holdSamples = [] }
            h.onEnd = { [weak self] t in self?.holdEnded(at: t) }
            h.onCancel = { [weak self] _ in self?.holdSamples = [] }
            hold = h
        } else {
            hold = nil
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e) }) {
            monitors.append(m)
        }
        // The global monitor doesn't receive events sent to this app: selections in Say Here's own normal
        // windows (the onboarding "Try it once" sample page, the main window) must be recorded too.
        // Floating windows like the small pill at the bottom and the result card don't count (pressing and dragging on the pill shouldn't be recorded as a selection)
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            // Keys: in any window (the hold key also counts when pressed in Say Here's own windows)
            if e.type == .flagsChanged || e.type == .keyDown { self?.handle(e); return e }
            if e.window?.level == .normal {
                if e.type == .leftMouseDown { self?.ownWindowPress = true }
                self?.handle(e)
            }
            return e
        }) {
            monitors.append(m)
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        self.overlay = overlay
        overlay?.isActive = PointerOverlay.enabled
        pointing.sensitivity = PointerSensitivity.value
        pointing.reset(hard: true)
        pointing.onPoint = { [weak self] g in self?.addPoint(g) }
        ticker = FrameTicker(screen: PointerOverlay.screen(for: displayBounds)) { [weak self] in self?.frameTick() }
    }

    /// Called when sensitivity / effects are changed from the menu during a recording
    func applyPointerSettings() {
        pointing.sensitivity = PointerSensitivity.value
        for o in [overlay] + others.map(\.overlay) {
            o?.isActive = PointerOverlay.enabled
            o?.applyColors()
        }
    }

    /// Must run on the main thread: it closes overlay windows and stops main-thread timers (without the
    /// annotation the async function would run on a background thread and crash when closing windows)
    @MainActor
    func stop() async -> [InputEvent] {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        timer?.invalidate()
        timer = nil
        ticker?.stop()
        ticker = nil
        pointing.reset(final: true)   // still wiggling with the laser pointer on long enough: record this one
        for o in others { o.overlay?.close() }
        // Hold-key mode: still held when recording ends, record the stretch up to now (the laser pointer is already on; once seen, it should be screenshotted)
        if let h = hold, h.holding, let s = h.holdStart { holdEnded(at: now(), start: s) }
        hold?.reset(); hold = nil
        overlay?.close()
        overlay = nil
        // Wait for the background Accessibility reads to finish (empty selection reads are retried, up to about 3.5 s)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            let finish = { if !done { done = true; c.resume() } }
            axGroup.notify(queue: .main, execute: finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: finish)
        }
        for i in events.indices {
            guard let id = events[i].id, let r = axResults[id] else { continue }
            events[i].selectedText = r.text
            events[i].element = r.element
            if r.stale { events[i].selectionStale = true }
        }
        return events.sorted { $0.t < $1.t }
    }

    // MARK: - Accessibility

    /// Assigns the event a sequence number and reads the selected text / UI element in the background
    private func assignID(_ ev: inout InputEvent) -> Int {
        nextID += 1
        ev.id = nextID
        return nextID
    }

    private func requestAX(id: Int, at p: CGPoint, selection: Bool, element: Bool, nearText: CGFloat = 0, pid: pid_t? = nil, delay: Double = 0) {
        guard AX.isTrusted else { return }
        let group = axGroup
        group.enter()
        // The selection only updates after the target app handles the mouse-up (read after 0.2 s).
        // Electron's Accessibility tree returns no content for about 2 s after it's turned on: only while the target app is in that warm-up
        // is an empty selection read retried at 1, 2 and 3 s (actions with no selected text, like dragging a window, don't wait for nothing).
        let queue = axQueue
        // Claude and other Electron / Chrome-based apps sometimes still report the previous selection right after the mouse-up:
        // if the read matches the previous selection exactly, read again every 0.3 s up to 3 more times; if still identical, mark it as a "stale selection"
        func attempt(_ delays: [Double], staleTries: Int, element el: String?) {
            queue.asyncAfter(deadline: .now() + delays[0]) { [weak self] in
                let text = selection ? AX.selectedText(at: p) : nil
                let el = el ?? (element ? AX.describeElement(at: p, nearText: nearText) : nil)
                if selection, (text ?? "").isEmpty, delays.count > 1, WebAXSession.shared.isWarming(pid) {
                    attempt(Array(delays.dropFirst()), staleTries: staleTries, element: el)
                    return
                }
                // The same text selected again at about the same spot: really a second selection, not a stale one
                let last = self?.lastSelection
                let sameAsLast = selection && !(text ?? "").isEmpty && text == last?.text
                    && last.map { hypot($0.at.x - p.x, $0.at.y - p.y) > 40 } ?? false
                if sameAsLast, staleTries > 0 {
                    attempt([0.3], staleTries: staleTries - 1, element: el)
                    return
                }
                if selection, let t = text, !t.isEmpty { self?.lastSelection = (t, p) }
                DispatchQueue.main.async {
                    self?.axResults[id] = (text, el, sameAsLast)
                    self?.notifyPill(id)
                    group.leave()
                }
            }
        }
        attempt(selection ? [0.2, 0.8, 1.0, 1.0] : [delay], staleTries: 3, element: nil)
    }

    private func enableWeb(_ pid: pid_t) { WebAXSession.shared.enable(pid) }

    private func onScreenPIDs() -> Set<pid_t> { Set(Windows.onScreen().map(\.pid)) }

    // MARK: - Handling

    private func now() -> Double { CACurrentMediaTime() - t0 }

    private func currentLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func norm(_ p: CGPoint) -> (Double, Double) {
        (Double((p.x - bounds.minX) / bounds.width), Double((p.y - bounds.minY) / bounds.height))
    }

    private func onScreen(_ p: CGPoint) -> Bool { bounds.contains(p) }

    /// Which other screen p is on (index into others); nil on the recorded screen or on none
    private func other(at p: CGPoint) -> Int? { onScreen(p) ? nil : others.firstIndex { $0.screen.bounds.contains(p) } }
    /// On some screen (the recorded one or another)
    private func anyScreen(_ p: CGPoint) -> Bool { onScreen(p) || other(at: p) != nil }
    /// A screen's overlay (k = nil: the recorded screen)
    private func overlay(_ k: Int?) -> PointerOverlay? { k.map { others[$0].overlay } ?? overlay }
    /// 0–1 coordinates relative to a screen (k = nil: the recorded screen)
    private func norm(_ p: CGPoint, in k: Int?) -> (Double, Double) {
        let b = k.map { others[$0].screen.bounds } ?? bounds
        return (Double((p.x - b.minX) / b.width), Double((p.y - b.minY) / b.height))
    }
    /// Event on another screen: record which one (name, screenshot size)
    private func tag(_ ev: inout InputEvent, _ k: Int?) {
        guard let k else { return }
        ev.screen = others[k].screen.name
        ev.screenSize = [Double(others[k].screen.pixelSize.width), Double(others[k].screen.pixelSize.height)]
    }

    private func leftDragged(_ p: CGPoint, _ t: Double) {
        guard mouseIsDown, !ignorePress else { return }
        if !isDragging, Self.isDrag(from: downPoint, through: [p]) {
            isDragging = true
            overlay(downScreen)?.dragBegan(at: downPoint)
        }
        if isDragging { overlay(downScreen)?.dragMoved(to: p) }
        if t - lastDragSampleT >= 0.05 {
            let (x, y) = norm(p, in: downScreen)
            dragPath.append([t, x, y])
            lastDragSampleT = t
        }
    }

    private func leftUp(_ p: CGPoint, _ t: Double) {
        guard mouseIsDown else { return }
        mouseIsDown = false
        ownWindowPress = false
        if ignorePress {   // hold-key mode, key not held at press: don't record this selection
            ignorePress = false
            isDragging = false
            overlay(downScreen)?.dragCancelled()
            return
        }
        if isDragging {
            // Coordinates and screenshot are relative to the screen where the press happened (the part
            // dragged onto another screen still goes into the path, with coordinates outside 0–1)
            let (x, y) = norm(downPoint, in: downScreen), (ex, ey) = norm(p, in: downScreen)
            dragPath.append([t, ex, ey])
            var ev = InputEvent(kind: .drag, t: downT, x: x, y: y, button: "left")
            ev.endT = t; ev.endX = ex; ev.endY = ey; ev.path = dragPath
            tag(&ev, downScreen)
            let pid = fillWindowInfo(&ev, at: downPoint)
            if anyScreen(downPoint) {
                let id = assignID(&ev)
                events.append(ev)
                notifyPill(id)
                requestAX(id: id, at: p, selection: true, element: false, pid: pid)
                overlay(downScreen)?.dragEnded(at: p)
                // A selection on another screen: a separate screenshot 0.15 s after release (the selection highlight is visible, same as PostProcessor.captureTime)
                if let k = downScreen { screenShots?.capture(ScreenShots.name(ev), screen: others[k].screen, delay: 0.15) }
            } else {
                overlay(downScreen)?.dragCancelled()
            }
        } else {
            // Released without dragging: a click, not recorded (only selections and wiggles)
            overlay(downScreen)?.dragCancelled()
        }
        isDragging = false
    }

    private func handle(_ e: NSEvent) {
        let p = e.cgEvent?.location ?? currentLocation()
        let t = now()
        switch e.type {
        case .flagsChanged:
            hold?.flagsChanged(raw: e.modifierFlags.rawValue, t: t)
            return
        case .keyDown:
            hold?.keyDown(keyCode: e.keyCode, t: t)
            return
        case .leftMouseDown:
            mouseIsDown = true
            downT = t; downPoint = p
            ignorePress = !Self.recordsPress(mode: mode, holding: hold?.holding ?? false)
            downScreen = other(at: p)
            isDragging = false
            let (x, y) = norm(p, in: downScreen)
            dragPath = [[t, x, y]]
            lastDragSampleT = t
        case .leftMouseDragged:
            leftDragged(p, t)
        case .leftMouseUp:
            leftUp(p, t)
        case .rightMouseDown:
            // Right clicks aren't recorded (only selections and wiggles); the ongoing wiggle-point still ends below
            break
        case .otherMouseDown:
            // The mouse button chosen for "hold to talk" (MouseTalkKey) is controlling the recording: don't interrupt an ongoing wiggle-point
            // (normally interception takes it and it never arrives here; a fallback for when
            // that fails). Other middle clicks aren't recorded and still end the wiggle-point
            if MouseTalkKey.isTalkButton(e.buttonNumber) { return }
        case .scrollWheel:
            // Scrolling isn't recorded as an action or screenshotted (actions
            // with no on-screen cue during recording shouldn't end up in screenshots);
            // below, an ongoing wiggle-point still ends (the laser pointer finishes its glow)
            break
        default:
            break
        }
        // Any key / scroll ends the ongoing wiggle-point; on a mouse press the laser pointer goes out at once (on scroll it finishes its minShown glow)
        if e.type != .leftMouseDragged { pointing.reset(final: e.type != .scrollWheel) }
    }

    /// Whether to record this mouse press: in hold-key mode only selections made while holding are recorded (auto, off: always)
    static func recordsPress(mode: PointerMode, holding: Bool) -> Bool { mode != .hold || holding }

    /// 10 Hz: record the path
    private func tick() {
        let p = currentLocation()
        let t = now()
        // Pressed in one of Say Here's own windows: the monitor doesn't get drags and the release, so fill them in from the cursor position here
        if ownWindowPress, mouseIsDown {
            leftDragged(p, t)   // first add a drag segment at the current position (a very fast drag may end between two ticks)
            if NSEvent.pressedMouseButtons & 1 == 0 { leftUp(p, t) }
        }
        if onScreen(p) {
            let (x, y) = norm(p)
            // Don't record again if it hasn't moved
            if lastMove == nil || abs(lastMove!.x - x) >= 0.0005 || abs(lastMove!.y - y) >= 0.0005 {
                events.append(InputEvent(kind: .move, t: t, x: x, y: y))
                lastMove = (x, y)
            }
        }
    }

    /// Every frame (at the display refresh rate): detect wiggle-pointing, draw the laser pointer
    private func frameTick() {
        let t = now()
        let p = currentLocation()
        // Holding the mouse button (dragging, selecting) isn't wiggling; no indicator either when
        // the cursor is on a screen not being recorded (it would show but never take a screenshot).
        // Coming back to this screen from another, start over; the corrective moves after
        // flinging the cursor over and overshooting don't count (PointingTracker.Approach)
        // Which screen the cursor is on (-1: the recorded one; nil: none). Every screen shows the laser pointer; on a screen change, wiggle detection starts over
        // (flinging from one screen to another, the corrective moves after arriving don't count, see PointingTracker.Approach)
        let k = other(at: p)
        let key: Int? = onScreen(p) ? -1 : k
        let changed = lastScreenKey != nil && key != lastScreenKey
        lastScreenKey = key
        var active = false
        switch mode {
        case .auto:
            if mouseIsDown { pointing.reset(final: true) }
            pointing.step(p, t: t, onDisplay: key != nil && !changed)
            // The laser pointer is drawn only per laserOn: "pointing" is also only recorded from wiggles where it
            // lit up (PointingTracker.laserOn), so seeing the laser means a screenshot, not seeing it means none.
            // With "Show laser pointer and selection marks" off it still detects and records (Settings says "pointing is still recorded when this is off"), just doesn't draw
            active = pointing.laserOn
        case .hold:
            // Hold key: the laser pointer lights up at once, no wiggling; everything the cursor passes while held is recorded (one point on release, see holdEnded)
            hold?.tick(t: t)
            let on = hold?.holding ?? false
            if on { holdSamples.append((t, p)) }
            active = on && key != nil
        case .off:
            break
        }
        overlay?.updateLaser(cursor: p, active: active && key == -1, now: t)
        for (i, o) in others.enumerated() { o.overlay?.updateLaser(cursor: p, active: active && key == i, now: t) }
        // Laser pointer lit on another screen: take a backup screenshot every 0.2 s; when pointing ends, use the latest one before the end time (ScreenShots)
        if active, let k, key == k, t - lastLitShot >= 0.2 {
            lastLitShot = t
            screenShots?.captureLit(screen: others[k].screen, t: t)
        }
    }

    /// Hold-key mode: released, record the path while held as one point (not when the cursor isn't on a recorded screen)
    private func holdEnded(at t: Double, start: Double? = nil) {
        let samples = holdSamples
        holdSamples = []
        guard let s0 = start ?? samples.first?.t, let g = HoldPointer.gesture(samples, start: s0, end: t) else { return }
        addPoint(g)
    }

    /// One wiggle-point ends (only ones where the laser pointer lit up get here): recorded as a
    /// "point" event, start is when the laser lit, and it's still lit at end (the screenshot time);
    /// the screenshot draws the laser's path
    /// For arrows, the position (screenshot center, where the UI element is read) is the arrow tip, not the path center
    private func addPoint(_ g: PointingTracker.Gesture) {
        let center = anyScreen(g.at) ? g.at : g.center
        guard anyScreen(center) else { return }
        let k = other(at: center)
        let (x, y) = norm(center, in: k)
        var ev = InputEvent(kind: .point, t: g.start, x: x, y: y)
        ev.endT = g.end
        ev.shape = g.shape?.rawValue
        ev.path = g.path.map { p in
            let (px, py) = norm(CGPoint(x: p[1], y: p[2]), in: k)
            return [p[0], px, py]
        }
        tag(&ev, k)
        // Pointed on another screen: use the shot taken while the laser was lit, the latest before the end time; if none, take one now
        if let k, let shots = screenShots, !shots.adoptLit(ScreenShots.name(ev), screen: others[k].screen, end: g.end) {
            shots.capture(ScreenShots.name(ev), screen: others[k].screen)
        }
        let pid = fillWindowInfo(&ev, at: center)
        let id = assignID(&ev)
        events.append(ev)
        notifyPill(id)
        requestAX(id: id, at: center, selection: false, element: true, nearText: 60, pid: pid)   // pointing between two lines of text still counts as pointing at that text
    }

    /// The actions noted on the pill during recording (camera + count, a line above): tells the
    /// pill when an action is recorded and its name / selected text is read (main thread only).
    /// Passes only recent ones (see recentActions): earlier ones are settled (the pill keeps
    /// the count), so however long the recording, only a few events are looked at each time —
    /// it can't go through the whole recording each time (10 Hz cursor moves, tens of thousands an hour), as the laser pointer is drawn every frame
    /// id: the action just recorded / whose name was just read
    private func notifyPill(_ id: Int) {
        let touched = events.last { $0.id == id }?.t   // search from the end, the one just recorded is near it
        let r = Self.recentActions(events, ax: axResults, now: now(), pressedAt: mouseIsDown ? downT : nil, touched: touched,
                                   axTrusted: AX.isTrusted)
        let display = bounds
        MainActor.assumeIsolated { PillController.shared.captured(r.events, since: r.since, display: display) }
    }

    /// Recently recorded actions (moves excluded), with names and selected text read via Accessibility; since: everything earlier is settled.
    /// Whether something is listed (importantEvents) depends only on selections starting within 5 s after it starts (older versions had clicks too),
    /// so keep PillController.captureWindow seconds before "the moment that can still change earlier ones":
    /// counting from the press while the mouse is held (selection not released yet), from the start of an action whose selected text / name is still being read,
    /// from the start of the latest one recorded, and from the start of the one just recorded / read (touched: its text may make earlier ones unlisted).
    /// Taken from the end backwards, stopping at a cursor move earlier than since (moves are recorded in real
    /// time, so everything before is older; a selection held long before release that started early is included)
    static func recentActions(_ events: [InputEvent], ax: [Int: (text: String?, element: String?, stale: Bool)], now: Double,
                              pressedAt: Double?, touched: Double? = nil, axTrusted: Bool) -> (events: [InputEvent], since: Double) {
        var anchor = min(now, pressedAt ?? now, touched ?? now)
        if let newest = events.last(where: { $0.kind != .move }) { anchor = min(anchor, newest.t) }
        var out: [InputEvent] = []
        var since = anchor - PillController.captureWindow
        for _ in 0..<4 {
            since = anchor - PillController.captureWindow
            out = []
            for e in events.reversed() {
                if e.kind == .move { if e.t < since { break } else { continue } }
                var a = e
                if let id = a.id, let r = ax[id] { a.selectedText = r.text; a.element = r.element }
                out.append(a)
            }
            out.reverse()
            // Ones whose Accessibility read hasn't finished (the text may make earlier single clicks unlisted): keep more time before their start
            let waiting = axTrusted ? out.filter { $0.id.map { ax[$0] == nil } ?? false }.map(\.t).min() : nil
            guard let w = waiting, w < anchor else { return (out, since) }
            anchor = w
        }
        // Still unfinished after pushing back several times: return the since actually used for
        // out (the earlier stretch wasn't taken, so the pill mustn't think those were removed)
        return (out, since)
    }

    /// Process ID → bundle id (remembered within one recording, not asked every time)
    private var bundles: [pid_t: String] = [:]
    private func bundleID(_ pid: pid_t) -> String? {
        if let b = bundles[pid] { return b }
        guard let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        bundles[pid] = b
        return b
    }

    /// Gets the app name and window title of the topmost window under the cursor (the title needs Screen Recording permission, which we already have).
    @discardableResult
    private func fillWindowInfo(_ ev: inout InputEvent, at p: CGPoint) -> pid_t? {
        // Don't skip Say Here itself: the overlay isn't a normal window (layer 0) and isn't in the list anyway; the main window and onboarding should count
        guard let w = Windows.topmost(at: p) else { return nil }
        ev.app = w.app
        ev.bundle = bundleID(w.pid)
        ev.window = w.title
        ev.windowID = w.id
        if AX.isTrusted { enableWeb(w.pid) }   // an app that appeared during recording (only AXManualAccessibility, as above)
        return w.pid
    }
}
