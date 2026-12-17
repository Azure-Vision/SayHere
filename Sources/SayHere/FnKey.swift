import AppKit
import Carbon
import Darwin

/// The "hold to talk" shortcut (default fn; in the main window → Recording it
/// can be changed to a single modifier like Right ⌥, several modifiers together like ⌃⌥,
/// or a combination like ⌥Space, see Shortcuts.talk):
/// - hold to talk, release to finish;
/// - press once to start, it keeps recording, press again to finish.
/// A modifier pressed together with other keys (fn+arrow keys, Right ⌥+letter…) doesn't count. Watching keys needs Accessibility
/// permission; only this key's down / up and "was another key pressed" are looked at, which keys were pressed isn't recorded.
final class FnKey {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "fnHotkey") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "fnHotkey") }
    }

    /// Apps that also record with the fn key (running ones): holding fn records in both. We can't change other apps' settings, only tell the user
    /// There's a single list: the entries in Shortcut.knownAppShortcuts whose default shortcut is fn
    /// (there used to be a separate list here, with an extra superwhisper, whose default isn't fn)
    static var conflictingApp: String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return Shortcut.knownAppShortcuts.first { $0.shortcut == Shortcut.fn && !$0.bundleIDs.isDisjoint(with: running) }?.name
    }

    /// The "Press 🌐 key to" action in System Settings: unless it's "Do Nothing",
    /// pressing fn also switches the input source / shows emoji / starts dictation.
    /// If it was never changed, the setting doesn't exist and the system default applies: switch input source with two or
    /// more input sources, otherwise show emoji (never-changed used to count as fine, and the warning was missed).
    /// Our fn tap doesn't stop it either: a user tested on macOS 26 and the input source
    /// still switched despite the tap, so warn even with Accessibility permission
    static var systemFnAction: String? {
        let d = UserDefaults(suiteName: "com.apple.HIToolbox")
        let v = d?.object(forKey: "AppleFnUsageType") as? Int ?? (keyboardInputSourceCount > 1 ? 1 : 2)
        switch v {
        case 1: return L.t("fn.action.inputSource")
        case 2: return L.t("fn.action.emoji")
        case 3: return L.t("fn.action.dictation")
        default: return nil
        }
    }

    /// The user clicked "Change it for me": sets "Press 🌐 key to" to "Do Nothing" (the same setting as choosing
    /// it in System Settings › Keyboard, stored in the user's own preferences, no admin rights needed).
    /// We click it for the
    /// user. Changed only when the user clicks the button, never automatically
    static func setSystemFnDoNothing() {
        let domain = "com.apple.HIToolbox" as CFString
        CFPreferencesSetValue("AppleFnUsageType" as CFString, 0 as CFNumber, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesAppSynchronize(domain)
        DistributedNotificationCenter.default().postNotificationName(.init("com.apple.HIToolbox.AppleFnUsageTypeChanged"), object: nil,
                                                                      userInfo: nil, deliverImmediately: true)
    }

    /// How many keyboard input sources can be selected (the system's default 🌐 key action depends on it)
    private static var keyboardInputSourceCount: Int {
        let props = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                     kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        return (TISCreateInputSourceList(props, false)?.takeRetainedValue() as? [TISInputSource])?.count ?? 0
    }

    var onStart: () -> Void = {}
    var onStop: () -> Void = {}
    /// Each time fn is pressed on its own (not in a combination): (true, 0) on press, (false,
    /// how long it was held) on release. Used by the fn practice in the setup guide
    var onPress: ((_ down: Bool, _ held: Double) -> Void)?
    /// When true, only report key presses and don't start / stop recording (while practicing fn in the setup guide)
    var practiceOnly: () -> Bool = { false }
    /// Whether recording is already on (including starting up)
    var isRecording: () -> Bool = { false }

    /// Held longer than this before release = hold to talk (release ends it); shorter = a tap (keeps recording, tap again to finish)
    let holdThreshold = 0.5
    /// After the press, wait this long for another key before recording starts: in
    /// combinations like fn+arrow keys the other key goes down within this time
    let startDelay = 0.15

    private var monitors: [Any] = []
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var retryTimer: Timer?
    /// Checks now and then whether another app's fn tap got ahead of ours (see reassertIfOvertaken)
    private var priorityTimer: Timer?
    /// How many times in the last minute the tap was rebuilt to get back in front (we don't keep going back and forth with an app that's also competing)
    private var reasserts: [Double] = []
    private var wakeObserver: Any?
    /// Our tap got the fn press and fn hasn't been released yet (if an app ahead of us swallows it, we don't get it, see checkMissedFn)
    private var fnSeenDown = false
    /// After losing the fight for fn, checks whether we missed the user's fn presses (see checkMissedFn)
    private var missTimer: Timer?
    /// How many checks in a row saw "fn down, we didn't get it" (once may just mean our tap hasn't processed it yet; it takes two in a row)
    private var missStreak = 0
    private var fnUp = FnUpRule()
    private var downAt: Double?
    private var combo = false
    private var wasRecording = false
    private var startedByThisPress = false
    private var startWork: DispatchWorkItem?

    /// fn belongs to Say Here: an "event tap" catches fn's down and up before the system handles them and doesn't pass them on,
    /// so the system doesn't treat a lone fn as "pressing the 🌐 key" to switch input source / show
    /// emoji / start dictation, and other apps further down the line don't get it either.
    /// fn combined with arrow keys, F1 and the like is turned into Home, brightness etc.
    /// directly by the keyboard driver; that doesn't go through here and isn't affected.
    /// The tap needs Accessibility permission; until it's granted we only listen (recording still works, but the
    /// system also switches input source as usual), and switch to tapping automatically once granted.
    ///
    /// Taps at the same level (HID) are queued one after another, newest first; if one
    /// in front swallows an event (returns nil), the ones behind never get it.
    /// So when an app that also taps fn, such as Willow Voice, starts after us (or rebuilds its tap), it takes all of fn.
    /// It competes this way itself: it checks the system's tap list and, if the first one isn't its own,
    /// tears its tap down and rebuilds it (in Willow it's called reassertFnTapIfOvertaken).
    /// We do the same: while recording with fn, check every second, and if another app got ahead, rebuild to get back in front (reassertIfOvertaken)
    var intercepting: Bool { tap != nil }

    func install() {
        if installTap() { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] in _ = self?.handle($0) }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] in _ = self?.handle($0); return $0 }) { monitors.append(m) }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, AX.isTrusted, self.installTap() else { return }
            self.monitors.forEach { NSEvent.removeMonitor($0) }
            self.monitors = []
            self.retryTimer?.invalidate(); self.retryTimer = nil
        }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    private func installTap() -> Bool {
        guard tap == nil, AX.isTrusted else { return tap != nil }
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue) | CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                        callback: { _, type, event, refcon in
                                            guard let refcon else { return Unmanaged.passUnretained(event) }
                                            return Unmanaged<FnKey>.fromOpaque(refcon).takeUnretainedValue().handleTap(type, event)
                                        },
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        tapSource = source
        fnUp = FnUpRule()
        startPriorityWatch()
        return true
    }

    private func removeTap() {
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        if let s = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        CFMachPortInvalidate(t)
        tap = nil
        tapSource = nil
    }

    // MARK: Staying in front

    private func startPriorityWatch() {
        guard priorityTimer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.reassertIfOvertaken() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        priorityTimer = t
        // The systemUptime used for counting stops during sleep: rebuilds before and after sleep shouldn't be added together
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                         queue: .main) { [weak self] _ in self?.reasserts.removeAll() }
    }

    /// Another app's fn tap got ahead of ours: tear ours down and rebuild it right away (a new tap goes in front), so fn reaches us first again.
    /// Only while recording with fn and fn isn't held (rebuilding while it's held, we'd
    /// swallow the release and the other app would think fn is still down);
    /// other copies of Say Here (release / test / dev build) don't count: they yield to each other by their own arrangement and don't compete.
    /// If the other app also keeps grabbing the front, rebuild at most 10 times a minute
    /// instead of going back and forth with it forever: then note who it is (taker)
    private func reassertIfOvertaken() {
        // No longer recording with fn (key changed, turned off) or no tap (Accessibility permission was turned off): stop naming anyone as taking fn
        guard tap != nil, Self.enabled, Shortcuts.talk.usesFn else { Self.setTaker(nil); return }
        guard !Shortcuts.capturing else { return }
        let other = Self.overtakingTap(in: Self.eventTaps(), me: getpid(), isSayHere: Self.isSayHere)
        let now = ProcessInfo.processInfo.systemUptime
        // The noted app quit, or hasn't been ahead of us for 90 s: stop naming it. After
        // hitting the limit we still rebuild now and then and are briefly in front again,
        // so it mustn't be cleared as soon as we're in front (or the notice in Settings would keep appearing and disappearing)
        if let t = Self.taker {
            if other.flatMap({ Self.quitTarget(pid: $0.tappingProcess) })?.processIdentifier == t.processIdentifier { Self.takerSeenAt = now }
            if t.isTerminated || now - Self.takerSeenAt > 90 { Self.setTaker(nil) }
        }
        guard downAt == nil, !fnUp.swallowedDown, !CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn), let other else { return }
        reasserts.removeAll { now - $0 > 60 }
        guard reasserts.count < 10 else {
            // Can't win: note which app it is (the conflict notice in Settings uses it). Only say so on the pill
            // when it really affects the user (fn pressed and we didn't get it), see checkMissedFn
            if Self.taker == nil, let app = Self.quitTarget(pid: other.tappingProcess) {
                Self.setTaker(app)
                Self.takerSeenAt = now
                startMissWatch()
            }
            return
        }
        reasserts.append(now)
        let name = NSRunningApplication(processIdentifier: other.tappingProcess)?.localizedName ?? "pid \(other.tappingProcess)"
        Diag.log("SayHere fn: \(name)'s key tap was ahead of ours, moving ours back to the front")
        removeTap()
        if !installTap() { install() }   // can't rebuild (e.g. Accessibility permission was just turned off): only listen for now, back to tapping once permission is granted
    }

    // MARK: When we can't win fn

    /// The app we can't win fn from (still ahead of us after 10 rebuilds in a minute; already resolved to the outermost app that can be quit).
    /// Cleared once it's no longer ahead of us or has quit; when it changes, HealthMonitor
    /// rechecks and the Settings page follows. Read and written on the main thread only
    nonisolated(unsafe) private(set) static var taker: NSRunningApplication?
    nonisolated(unsafe) private static var takerSeenAt: Double = 0   // when it was last seen ahead of us (systemUptime)
    nonisolated(unsafe) private static var takerPrompted = false
    nonisolated(unsafe) private static var quitObserver: Any?

    private static func setTaker(_ app: NSRunningApplication?) {
        guard app?.processIdentifier != taker?.processIdentifier else { return }
        taker = app
        if let app { Diag.log("SayHere fn: \(app.localizedName ?? "?") keeps taking fn back") }
        DispatchQueue.main.async { MainActor.assumeIsolated { HealthMonitor.shared.refresh() } }
    }

    /// After losing fn, checks every 0.25 s: fn is down on the hardware but our tap didn't get that press (an app ahead of us swallowed it) —
    /// only that shows the app really uses fn and the user is affected, and that the user is
    /// at the computer right then. Then say so on the small pill (once per launch)
    private func startMissWatch() {
        guard missTimer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.checkMissedFn() }
        RunLoop.main.add(t, forMode: .common)
        missTimer = t
    }

    private func checkMissedFn() {
        guard let app = Self.taker, !Self.takerPrompted else { missTimer?.invalidate(); missTimer = nil; missStreak = 0; return }
        let hidFnDown = CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn)
        if !hidFnDown { fnSeenDown = false }   // fn released: even if we missed the release, we won't keep thinking we "got it"
        // Doesn't count while the system has temporarily disabled our tap, or while "secure input" is on (a password field; keys don't reach us anyway)
        guard let tap, CGEvent.tapIsEnabled(tap: tap), !IsSecureEventInputEnabled(),
              Self.enabled, Shortcuts.talk.usesFn, !Shortcuts.capturing, !TestBuild.yieldKeys,
              Self.missedFn(hidFnDown: hidFnDown, tapSawFn: fnSeenDown) else { missStreak = 0; return }
        // The hardware fn changes before our tap sees it: one sighting may just mean we
        // haven't processed it yet; two in a row (0.25 s apart) mean it was swallowed
        missStreak += 1
        guard missStreak >= 2 else { return }
        missStreak = 0
        Self.takerPrompted = true
        MainActor.assumeIsolated { Self.promptQuit(app) }
    }

    /// fn is down on the hardware but we didn't get it: swallowed by a tap ahead of ours
    nonisolated static func missedFn(hidFnDown: Bool, tapSawFn: Bool) -> Bool { hidFnDown && !tapSawFn }

    /// "X is also using the fn key" + "Quit X": asks it to quit only when clicked. terminate()
    /// only sends a request (the app may cancel or ask "Are you sure you want to quit?"),
    /// so "Closed X" is shown only once it has really quit (within 5 s); if it hasn't, nothing is said
    @MainActor private static func promptQuit(_ app: NSRunningApplication) {
        let name = app.localizedName ?? app.bundleIdentifier ?? "?"
        Diag.log("SayHere fn: an fn press went to \(name) instead of us, telling the user")
        PillController.shared.offer(L.t("fn.taken", name), tag: 0xF7A4, action: L.t("fn.quitApp", name), icon: "keyboard", seconds: 12) {
            if app.terminate() { confirmQuit(app, name: name) }
            return ""
        }
    }

    @MainActor private static func confirmQuit(_ app: NSRunningApplication, name: String) {
        let ws = NSWorkspace.shared.notificationCenter
        if let o = quitObserver { ws.removeObserver(o) }
        let pid = app.processIdentifier
        quitObserver = ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
            guard (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier == pid else { return }
            MainActor.assumeIsolated {
                if let o = quitObserver { ws.removeObserver(o); quitObserver = nil }
                // A notice without a button: while recording or processing it waits (finish would
                // simply replace the recording pill) and shows once the pill is back to normal
                PillController.shared.notice(L.t("fn.quitDone", name), action: "", icon: "keyboard", seconds: 2.5)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated { if let o = quitObserver { ws.removeObserver(o); quitObserver = nil } }
        }
    }

    /// The running known app whose default is also the "hold to talk" key (found again by
    /// name, the same one the conflict notice names); only one that can be quit
    @MainActor static func runningKnownApp(named name: String) -> NSRunningApplication? {
        guard let ids = Shortcut.knownAppShortcuts.first(where: { $0.name == name && $0.shortcut == Shortcuts.talk })?.bundleIDs else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier.map(ids.contains) == true && quittable($0) }
    }

    /// The app a process belongs to that the user can quit: follow its path to the
    /// outermost .app (the small helper app inside Wispr Flow maps to Wispr Flow),
    /// then find that app among the running ones. System processes, background programs not
    /// inside a .app, and processes without UI (no outer app found) return nil
    /// Helper processes that aren't apps registered with LaunchServices (e.g. "X Helper
    /// (Renderer)", which NSRunningApplication can't find): get the path with proc_pidpath.
    /// Never ourselves or another Say Here (release / test / dev build)
    static func quitTarget(pid: pid_t) -> NSRunningApplication? {
        guard pid != getpid(), !isSayHere(pid) else { return nil }
        let proc = NSRunningApplication(processIdentifier: pid)
        guard let path = (proc?.bundleURL ?? proc?.executableURL)?.standardizedFileURL.path ?? executablePath(pid: pid),
              let outer = outermostApp(path) else { return nil }
        let main = proc?.bundleURL?.standardizedFileURL.path == outer ? proc
            : NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL.path == outer }
        guard let main, !main.isTerminated, main.processIdentifier != getpid(), !(main.bundleIdentifier?.hasPrefix("here.say.mac") ?? false),
              quittable(main) else { return nil }
        return main
    }

    /// A process's executable path (also works for processes that aren't apps)
    static func executablePath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)   // PROC_PIDPATHINFO_MAXSIZE
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buf)).standardizedFileURL.path
    }

    /// The outermost .app in a path: "/Applications/Wispr Flow.app/Contents/Frameworks/X Helper.app/Contents/MacOS/X" → "/Applications/Wispr Flow.app"
    nonisolated static func outermostApp(_ path: String) -> String? {
        var out = ""
        for c in path.split(separator: "/") {
            out += "/" + c
            if c.hasSuffix(".app") { return out }
        }
        return nil
    }

    /// Where an app the user may quit can live: /Applications, ~/Applications, anywhere the
    /// user put it (also opened from a downloaded dmg or a translocated path);
    /// not allowed: system ones, ones under /Library or ~/Library (input methods, peripheral
    /// driver helpers, privileged helpers, agents of security / management software,
    /// things like "X Update Service"), ones hidden in dot folders (agents bundled with tools, like ~/.codex/…); it must be a .app
    nonisolated static func quittablePath(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard path.hasSuffix(".app") else { return false }
        if ["/System/", "/usr/", "/Library/", "/bin/", "/sbin/", home + "/Library/"].contains(where: { path.hasPrefix($0) }) { return false }
        return !path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// An app the user may quit: in a suitable place, and a regular app with windows; menu bar apps (.accessory) only if they're known to also use fn
    /// (dictation apps mostly live only in the menu bar; Willow Voice, Wispr Flow and the like still qualify)
    static func quittable(_ app: NSRunningApplication) -> Bool {
        guard let path = app.bundleURL?.standardizedFileURL.path, quittablePath(path) else { return false }
        if app.activationPolicy == .regular { return true }
        guard app.activationPolicy == .accessory, let id = app.bundleIdentifier else { return false }
        return Shortcut.knownAppShortcuts.contains { $0.shortcut == Shortcut.fn && $0.bundleIDs.contains(id) }
    }

    /// All event taps in the system right now; the ones in front get events first
    static func eventTaps() -> [CGEventTapInformation] {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
        var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &list, &count) == .success else { return [] }
        return Array(list.prefix(Int(count)))
    }

    /// Another app's tap ahead of ours that taps flagsChanged at the HID level (so it can swallow fn); nil when we're already in front.
    /// Only taps at the HID level that can modify events (not listen-only), are enabled and watch all apps; other copies of Say Here are skipped
    static func overtakingTap(in taps: [CGEventTapInformation], me: pid_t, isSayHere: (pid_t) -> Bool) -> CGEventTapInformation? {
        for t in taps {
            guard t.tapPoint == .cghidEventTap, t.options == .defaultTap, t.processBeingTapped == 0,
                  t.eventsOfInterest & CGEventMask(1 << CGEventType.flagsChanged.rawValue) != 0 else { continue }
            // Recognize ourselves first: even while the system has temporarily disabled our tap (we
            // were slow), stop here, so others behind us don't count as "ahead of us"
            if t.tappingProcess == me { return nil }
            guard t.enabled else { continue }
            if isSayHere(t.tappingProcess) { continue }
            return t
        }
        return nil
    }

    /// Whether this process is Say Here (release here.say.mac, test here.say.mac.test, or a dev build from swift build without a bundle ID)
    static func isSayHere(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        if let id = app.bundleIdentifier { return id.hasPrefix("here.say.mac") }
        return app.executableURL?.lastPathComponent == "SayHere"
    }

    /// Whether to swallow fn's release: only if we swallowed this press too.
    /// If the press went to another app (e.g. we only got in front while fn was held), the release has to go to it too, or it thinks fn is still down
    struct FnUpRule {
        private(set) var swallowedDown = false
        /// down: whether fn went down or up; ours: this is our own shortcut's key. Returns true = swallow
        mutating func swallow(down: Bool, ours: Bool) -> Bool {
            if down { swallowedDown = ours; return ours }
            defer { swallowedDown = false }
            return ours && swallowedDown
        }
        /// We didn't look at this fn (turned off, recording a new shortcut): the press was let through, so let the release through too
        mutating func passed() { swallowedDown = false }
    }

    private func handleTap(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {   // the system pauses the tap when it thinks we're too slow: turn it back on
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let fnEvent = type == .flagsChanged && event.getIntegerValueField(.keyboardEventKeycode) == 63
        if fnEvent { fnSeenDown = event.flags.contains(.maskSecondaryFn) }
        // Just auto-pasted and watching which words the user changes: before Return reaches the app,
        // dispatch one read of the input box's final version (it's cleared once sent).
        // returnKeyDown only dispatches the work and returns at once: blocking here would stall keyboard input for the whole system
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            PasteCheck.noteKeyDown(code, flags: event.flags)   // paste check: Return was pressed (the message may have been sent), so no "Didn't paste?" hint
            if CorrectionLearner.shared.isTracking, code == 36 || code == 76 { CorrectionLearner.shared.returnKeyDown() }
        }
        // Test build: while the release build is running, fn is left to it (passed through as-is) so both don't record (TestBuild)
        guard Self.enabled, !Shortcuts.capturing, !TestBuild.yieldKeys, let e = NSEvent(cgEvent: event) else {
            if fnEvent { fnUp.passed() }
            return Unmanaged.passUnretained(event)
        }
        // This shortcut's own keys (fn's down and up, combinations like ⌥Space): stop here and don't pass them on;
        // plain modifiers like Right ⌥ pass through as usual (other apps still need them for special characters and together with other keys)
        var ours = handle(e)
        if fnEvent { ours = fnUp.swallow(down: event.flags.contains(.maskSecondaryFn), ours: ours) }
        return ours ? nil : Unmanaged.passUnretained(event)
    }

    /// Handles one key event; returns true = it's the record shortcut's own key (not passed on when tapping)
    private func handle(_ e: NSEvent) -> Bool {
        guard Self.enabled, !Shortcuts.capturing, !TestBuild.yieldKeys else { return false }
        let key = Shortcuts.talk
        if let code = key.keyCode { return handleCombo(e, key: key, code: code) }
        switch e.type {
        case .keyDown: markCombo(); return false   // another key pressed while the modifier is held: a combination
        case .flagsChanged: break
        default: return false
        }
        let flags = e.modifierFlags.intersection(Shortcut.mask)
        if let side = key.side, let info = Shortcut.sideKeys[side] {
            // A single modifier (left / right distinguished)
            guard e.keyCode == side else {
                if downAt != nil, Shortcut.sideKeys[e.keyCode] != nil, Shortcut.isDown(e.keyCode, in: e.modifierFlags) { markCombo() }
                return false
            }
            if Shortcut.isDown(side, in: e.modifierFlags) {
                // Other modifiers (including the same key on the other side) already down: a combination is in use, doesn't count
                let others = !flags.subtracting(info.flag).isEmpty || e.modifierFlags.rawValue & info.otherBit != 0
                if !others { press(delay: startDelay) }
            } else {
                release()
            }
            return side == 63
        }
        // Several modifiers together (⌃⌥): pressed when exactly these are down; releasing any one of them counts as release
        let want = key.flags
        if downAt == nil {
            if flags == want { press(delay: startDelay) }
        } else if !flags.isSuperset(of: want) {
            release()
        } else if flags != want {
            markCombo()
        }
        return e.keyCode == 63 && want.contains(.function)
    }

    /// Modifier + regular key (⌥Space): press starts, release ends; auto-repeat while held doesn't count
    private func handleCombo(_ e: NSEvent, key: Shortcut, code: UInt16) -> Bool {
        guard e.keyCode == code else { return false }
        switch e.type {
        case .keyDown:
            guard Shortcut.normalized(e.modifierFlags, keyCode: code) == key.flags else { return false }
            if !e.isARepeat, downAt == nil { press(delay: 0) }
            return true
        case .keyUp:
            guard downAt != nil else { return false }
            release()
            return true
        default:
            return false
        }
    }

    private func press(delay: Double) {
        guard downAt == nil else { return }
        downAt = ProcessInfo.processInfo.systemUptime
        combo = false
        startedByThisPress = false
        onPress?(true, 0)
        wasRecording = isRecording()
        guard !wasRecording, !practiceOnly() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.downAt != nil, !self.combo else { return }
            self.startedByThisPress = true
            self.onStart()
        }
        startWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func release() {
        guard let t0 = downAt else { return }
        downAt = nil
        startWork?.cancel()
        startWork = nil
        let held = ProcessInfo.processInfo.systemUptime - t0
        if combo { return }                            // a combination: not being used to record
        onPress?(false, held)
        if practiceOnly(), !wasRecording, !startedByThisPress { return }
        if wasRecording { onStop(); return }           // pressed again while recording (tap or hold): finish
        if startedByThisPress {
            if held >= holdThreshold { onStop() }      // hold to talk: release ends it
            // A tap: already started, keep recording until the next press
        } else {
            onStart()                                  // a very quick press (before the start delay): start now and keep recording
        }
    }

    /// Another key pressed while the shortcut is held: a combination (no effect if recording already started from this press)
    private func markCombo() {
        guard downAt != nil, !startedByThisPress else { return }
        combo = true
        startWork?.cancel()
    }
}

/// Command-line self-test: SayHere --fn-priority-check
/// First tests the rules for "who's ahead of us" and "swallow fn's release or not" on made-up tap
/// lists, then lists the taps in the system right now that tap flagsChanged at the HID level
/// (the one in front gets fn first). Read-only: changes no settings, creates no taps
enum FnKeyDebug {
    static func run(_ args: [String]) {
        guard args.count >= 2, args[1] == "--fn-priority-check" else { return }
        let me: pid_t = 100, willow: pid_t = 200, sibling: pid_t = 300
        let flags = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let keys = flags | CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let mouse = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
        func tap(_ pid: pid_t, _ mask: CGEventMask, at: CGEventTapLocation = .cghidEventTap, listen: Bool = false,
                 enabled: Bool = true, only: pid_t = 0) -> CGEventTapInformation {
            CGEventTapInformation(eventTapID: UInt32(pid), tapPoint: at, options: listen ? .listenOnly : .defaultTap, eventsOfInterest: mask,
                                  tappingProcess: pid, processBeingTapped: only, enabled: enabled,
                                  minUsecLatency: 0, avgUsecLatency: 0, maxUsecLatency: 0)
        }
        let isSibling: (pid_t) -> Bool = { $0 == sibling }
        let cases: [(String, [CGEventTapInformation], pid_t?)] = [
            ("Willow 在前", [tap(willow, flags), tap(willow, keys, at: .cgSessionEventTap), tap(me, keys)], willow),
            ("我们在前", [tap(me, keys), tap(willow, flags)], nil),
            ("另一份 Say Here 在前、Willow 在中间", [tap(sibling, keys), tap(willow, flags), tap(me, keys)], willow),
            ("另一份 Say Here 在前、Willow 在后", [tap(sibling, keys), tap(me, keys), tap(willow, flags)], nil),
            ("前面的只听不拦", [tap(willow, flags, listen: true), tap(me, keys)], nil),
            ("前面的在 Session 层", [tap(willow, keys, at: .cgSessionEventTap), tap(me, keys)], nil),
            ("前面的关着", [tap(willow, flags, enabled: false), tap(me, keys)], nil),
            ("前面的只拦鼠标", [tap(willow, mouse), tap(me, keys)], nil),
            ("前面的只拦某一个 App", [tap(willow, flags, only: 42), tap(me, keys)], nil),
            ("我们自己的鼠标拦截在前", [tap(me, mouse), tap(willow, flags), tap(me, keys)], willow),
            // While the system has temporarily disabled our tap (we were slow): others behind us don't count as "ahead of us"
            ("我们在前但暂时被关掉、Willow 在后", [tap(me, keys, enabled: false), tap(willow, flags)], nil),
        ]
        var failed = 0
        for (name, list, want) in cases {
            let got = FnKey.overtakingTap(in: list, me: me, isSayHere: isSibling)?.tappingProcess
            let ok = got == want
            if !ok { failed += 1 }
            print(ok ? "ok  " : "FAIL", name, "→", got.map(String.init) ?? "nil")
        }
        // fn release: swallowed only if we swallowed the press
        var r = FnKey.FnUpRule()
        let upRules: [(String, Bool)] = [
            ("按下拦", r.swallow(down: true, ours: true)), ("松开拦", r.swallow(down: false, ours: true)),
            ("没看到按下时松开不拦", !r.swallow(down: false, ours: true)),
        ]
        var r2 = FnKey.FnUpRule()
        _ = r2.swallow(down: true, ours: true); r2.passed()
        var r3 = FnKey.FnUpRule()
        _ = r3.swallow(down: true, ours: false)
        // Whether "Quit" is offered when we can't win fn: not for the system's own
        // processes (Finder is under /System), yes for apps installed in /Applications;
        // known apps that also use fn are matched by their current bundle ID (Typeless is now now.typeless.desktop; Willow Voice too)
        let fnApps = Set(Shortcut.knownAppShortcuts.filter { $0.shortcut == Shortcut.fn }.flatMap { $0.bundleIDs })
        let finder = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
        // Finding the outermost .app (the tap is created by a small helper app inside the app, and the one to
        // quit is the outer one), which app locations the user may quit, whether fn was swallowed
        let paths: [(String, Bool)] = [
            ("辅助小 App → 外面那个", FnKey.outermostApp("/Applications/Wispr Flow.app/Contents/Frameworks/Wispr Flow Helper.app/Contents/MacOS/Helper")
                == "/Applications/Wispr Flow.app"),
            ("App 本身 → 它自己", FnKey.outermostApp("/Applications/Willow Voice.app") == "/Applications/Willow Voice.app"),
            ("不在 .app 里的后台程序 → 没有", FnKey.outermostApp("/usr/libexec/someagent") == nil),
            ("/Applications 里的 App 能退出", FnKey.quittablePath("/Applications/Willow Voice.app")),
            ("~/Applications 里的 App 能退出", FnKey.quittablePath("/Users/someone/Applications/Typeless.app", home: "/Users/someone")),
            ("~/Library 下的（更新服务这类）不行",
             !FnKey.quittablePath("/Users/someone/Library/Application Support/Grammarly/Grammarly Desktop Update Service.app", home: "/Users/someone")),
            ("点开头的文件夹里的（工具自带的代理）不行",
             !FnKey.quittablePath("/Users/someone/.codex/computer-use/ChatGPT Computer Use.app", home: "/Users/someone")),
            ("自己不给“退出”", FnKey.quitTarget(pid: getpid()) == nil),
            ("从下载的 dmg 打开的（隔离路径）能退出", FnKey.quittablePath("/private/var/folders/x/AppTranslocation/y/d/X.app")),
            ("/System 下的不行", !FnKey.quittablePath("/System/Applications/Utilities/Terminal.app")),
            ("/Library 下的（输入法、外设助手）不行", !FnKey.quittablePath("/Library/Input Methods/SomeIME.app")),
            ("不是 .app 的不行", !FnKey.quittablePath("/Applications/SomeTool")),
            ("fn 按着、我们没收到 → 被吞了", FnKey.missedFn(hidFnDown: true, tapSawFn: false)),
            ("fn 按着、我们收到了 → 没事", !FnKey.missedFn(hidFnDown: true, tapSawFn: true)),
            ("fn 没按 → 没事", !FnKey.missedFn(hidFnDown: false, tapSawFn: false)),
        ]
        for (name, ok) in paths {
            if !ok { failed += 1 }
            print(ok ? "ok  " : "FAIL", name)
        }
        let more: [(String, Bool)] = [("按下放过去了松开也放", !r2.swallow(down: false, ours: true)),
                                      ("按下不是我们的、松开也不拦", !r3.swallow(down: false, ours: true)),
                                      ("系统进程（Finder）不给“退出”", finder.map { !FnKey.quittable($0) } ?? true),
                                      ("装在 /Applications、有窗口的 App 给“退出”",
                                       NSWorkspace.shared.runningApplications
                                           .first { $0.bundleURL?.path.hasPrefix("/Applications/") == true && $0.activationPolicy == .regular }
                                           .map(FnKey.quittable) ?? true),
                                      ("已知也用 fn 的：Wispr Flow、Typeless（新旧 ID）、Willow Voice",
                                       fnApps.isSuperset(of: ["com.electron.wispr-flow", "now.typeless.desktop", "ai.typeless.desktop",
                                                              "com.seewillow.WillowMac"]))]
        for (name, ok) in upRules + more {
            if !ok { failed += 1 }
            print(ok ? "ok  " : "FAIL", name)
        }
        print("\n现在在 HID 层拦 flagsChanged 的（排前面的先拿到 fn）：")
        let live = FnKey.eventTaps().filter {
            $0.tapPoint == .cghidEventTap && $0.eventsOfInterest & flags != 0 && $0.processBeingTapped == 0
        }
        for t in live {
            let app = NSRunningApplication(processIdentifier: t.tappingProcess)
            print(" ", app?.localizedName ?? "pid \(t.tappingProcess)", app?.bundleIdentifier ?? "-", "pid \(t.tappingProcess)",
                  t.options == .defaultTap ? "拦" : "只听", t.enabled ? "开着" : "关着", FnKey.isSayHere(t.tappingProcess) ? "(Say Here)" : "",
                  "→ 退出：" + (FnKey.quitTarget(pid: t.tappingProcess)?.localizedName ?? "不给"))
        }
        print(failed == 0 ? "\nall ok" : "\n\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
