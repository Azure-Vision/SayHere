import AppKit

/// Hold a mouse button to talk (chosen in Settings → Recording: middle button, side button "Back" or "Forward"; off by default). Same as fn:
/// - hold to talk, release to finish;
/// - press once to start, it keeps recording, press again to finish.
/// The chosen button belongs to Say Here: an "event tap" catches its down and up before the system handles them and doesn't pass them on,
/// so the browser doesn't treat it as "Back / Forward" and other apps don't get it (and while recording, InputTracker doesn't record it as a click).
/// The tap needs Accessibility permission: no effect until granted (listening only won't do: one
/// press would still make the browser go back); installed automatically once granted
final class MouseTalkKey {
    /// The number is the button number in mouse events (CGEvent's mouseEventButtonNumber / NSEvent.buttonNumber)
    enum Button: Int, CaseIterable, Identifiable {
        case off = 0, middle = 2, back = 3, forward = 4
        var id: Int { rawValue }
    }

    static let changed = Notification.Name("SayHereMouseTalkKeyChanged")

    static var button: Button {
        get { Button(rawValue: UserDefaults.standard.integer(forKey: "mouseTalkButton")) ?? .off }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "mouseTalkButton")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// Whether this mouse event is from the button chosen as the talk key (InputTracker skips it while recording and doesn't record it as a click)
    static func isTalkButton(_ number: Int) -> Bool {
        let b = button
        return b != .off && number == b.rawValue
    }

    var onStart: () -> Void = {}
    var onStop: () -> Void = {}
    /// Whether recording is already on (including starting up)
    var isRecording: () -> Bool = { false }

    /// Held longer than this before release = hold to talk (release ends it); shorter = a tap (keeps recording, press again to finish). Same as fn
    let holdThreshold = 0.5

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retryTimer: Timer?
    private var observer: Any?
    private var downAt: Double?
    private var wasRecording = false
    private var startedByThisPress = false

    /// Installs the tap only when turned on (with no button chosen, mouse events are left alone); button
    /// chosen but no Accessibility permission yet: check every 3 s and install once granted
    func install() {
        observer = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        refresh()
    }

    private func refresh() {
        if Self.button == .off {
            removeTap()
            retryTimer?.invalidate(); retryTimer = nil
            return
        }
        if installTap() { retryTimer?.invalidate(); retryTimer = nil; return }
        guard retryTimer == nil else { return }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, Self.button != .off, self.installTap() else { return }
            self.retryTimer?.invalidate(); self.retryTimer = nil
        }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    private func installTap() -> Bool {
        guard tap == nil else { return true }
        guard AX.isTrusted else { return false }
        let mask = CGEventMask(1 << CGEventType.otherMouseDown.rawValue) | CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseDragged.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                        callback: { _, type, event, refcon in
                                            guard let refcon else { return Unmanaged.passUnretained(event) }
                                            return Unmanaged<MouseTalkKey>.fromOpaque(refcon).takeUnretainedValue().handleTap(type, event)
                                        },
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let s = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        source = s
        return true
    }

    private func removeTap() {
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        CFMachPortInvalidate(t)
        tap = nil
        source = nil
        downAt = nil
    }

    /// Called from the event tap on the main thread: must return quickly (blocking would stall the
    /// mouse for the whole system); starting / stopping recording is dispatched for later
    private func handleTap(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {   // the system pauses the tap when it thinks we're too slow: turn it back on
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        // Test build: while the release build is running, the mouse button is left to it too (passed through as-is) so both don't record (TestBuild)
        guard !TestBuild.yieldKeys, Self.isTalkButton(Int(event.getIntegerValueField(.mouseEventButtonNumber))) else {
            return Unmanaged.passUnretained(event)
        }
        switch type {
        case .otherMouseDown: press()
        case .otherMouseUp: release()
        default: break   // dragging while held: not passed on either
        }
        return nil
    }

    private func press() {
        guard downAt == nil else { return }
        downAt = ProcessInfo.processInfo.systemUptime
        wasRecording = isRecording()
        startedByThisPress = !wasRecording
        if startedByThisPress { DispatchQueue.main.async { [weak self] in self?.onStart() } }
    }

    private func release() {
        guard let t0 = downAt else { return }
        downAt = nil
        let held = ProcessInfo.processInfo.systemUptime - t0
        if wasRecording { DispatchQueue.main.async { [weak self] in self?.onStop() }; return }   // pressed again while recording: finish
        if startedByThisPress, held >= holdThreshold {                                         // hold to talk: release ends it
            DispatchQueue.main.async { [weak self] in self?.onStop() }
        }
        // A tap: already started, keep recording until the next press
    }
}
