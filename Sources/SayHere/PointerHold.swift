import AppKit

/// How "pointing" is recorded (Settings → Pointing, one of three):
/// - Automatic (default): wiggle or circle while talking, and it's recorded when the laser lights up (PointingTracker);
/// - While holding a key: hold the chosen key (⌃ by default) and the laser lights up at once, no wiggle needed, anything drawn counts (checks, crosses and arrows
///   are still recognized), and releasing records one point and a screenshot;
///   clicks and selections are also recorded only while it's held (clicking and selecting freely without it records nothing);
/// - Off: no pointing and no laser; clicks and selections are still recorded (they're explicit actions, and they're marked while recording).
/// Settings only, not part of onboarding
enum PointerMode: String, CaseIterable, Identifiable {
    case auto, hold, off
    var id: String { rawValue }

    static var current: PointerMode {
        get { UserDefaults.standard.string(forKey: "pointerMode").flatMap(PointerMode.init(rawValue:)) ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pointerMode") }
    }

    var title: String { L.t("ptrmode." + rawValue) }
}

/// Which key "While holding a key" uses. Default ⌥ (either side):
/// - If a click while holding got recorded as a right-click, the user's meaning would change — ⌃-click is a right-click in macOS, so ⌃ isn't the default;
/// - MacBook keyboards have ⌥ on both sides: the left hand can reach it while the right is on the mouse or trackpad; holding ⌥ alone does nothing in macOS;
/// - When the talk shortcut uses ⌥ (right ⌥, ⌥Space…) the default becomes right ⌘ (on a clash, holding it would start / stop recording).
/// ⌃, right ⌥ and right ⌘ can be chosen too; fn is the talk key and can't be. Whichever key is held changes what clicks and drags mean (⌃-click = right-click;
/// ⌥-click on a link = download, ⌥-drag = copy; ⌘-click on a link = new tab), so Settings has a matching hint for each key (clickHint): in this mode just point
/// while talking, and let go of the key before clicking
enum PointerHoldKey: String, CaseIterable, Identifiable {
    case option, control, rightOption, rightCommand
    var id: String { rawValue }

    static var current: PointerHoldKey {
        get { UserDefaults.standard.string(forKey: "pointerHoldKey").flatMap(PointerHoldKey.init(rawValue:)) ?? defaultKey(talk: Shortcuts.talk) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pointerHoldKey") }
    }

    /// Which one to use when none has been chosen: ⌥; right ⌘ when the talk key uses ⌥
    static func defaultKey(talk: Shortcut) -> PointerHoldKey { option.conflicts(with: talk) ? .rightCommand : .option }

    /// This key's modifier flag (either side)
    var flag: NSEvent.ModifierFlags {
        switch self {
        case .option, .rightOption: return .option
        case .control: return .control
        case .rightCommand: return .command
        }
    }

    /// The side-specific device bits in an event's modifierFlags: which bits mean "this key is held", and which are the other side of the same kind
    var bits: UInt {
        switch self {
        case .option: return 0x20 | 0x40      // Left or right ⌥
        case .control: return 0x01 | 0x2000   // Left or right ⌃
        case .rightOption: return 0x40
        case .rightCommand: return 0x10
        }
    }
    var otherSideBits: UInt {
        switch self {
        case .option, .control: return 0
        case .rightOption: return 0x20
        case .rightCommand: return 0x08
        }
    }

    /// Name shown to people: ⌥, ⌃, right ⌥, right ⌘
    var display: String {
        switch self {
        case .option: return "⌥"
        case .control: return "⌃"
        case .rightOption: return L.t("key.right", "⌥")
        case .rightCommand: return L.t("key.right", "⌘")
        }
    }

    /// What clicks and drags turn into while this key is held (the hint line in Settings)
    var clickHint: String {
        switch self {
        case .control: return L.t("ptrmode.controlClick")
        case .option, .rightOption: return L.t("ptrmode.optionClick", display)
        case .rightCommand: return L.t("ptrmode.commandClick", display)
        }
    }

    /// Clashes with the talk shortcut: the talk key is this modifier (on its own), or uses it (several together like ⌃⌥, or with a regular key like ⌥Space).
    /// On a clash, holding it would start / stop recording, or count as pointing while holding to talk, so it can't be used for pointing
    func conflicts(with talk: Shortcut) -> Bool {
        if talk.keyCode == nil, let side = talk.side, let k = Shortcut.sideKeys[side] { return k.flag == flag && (k.bit & bits) != 0 }
        return talk.flags.contains(flag)
    }
}

/// Recognizes "that key held on its own": it only starts if no other key and no other modifier is pressed within startDelay seconds of pressing (combos like ⌃C don't trigger);
/// pressing another key after it started (making it a combo again) cancels it (nothing recorded this time); releasing ends it.
/// Only looks at press, release and "any other key", never at which key was pressed. Used by recording (InputTracker) and the try area in Settings; the caller feeds the events
final class HoldKeyDetector {
    var key: PointerHoldKey
    /// Modifiers used by the talk shortcut: holding this key to point while holding fn (or right ⌥, ⌥Space) to talk, the talk key doesn't count as "another key"
    var talkFlags: NSEvent.ModifierFlags
    /// The regular key in the talk shortcut (the Space of ⌥Space): its key presses (including auto-repeat) while holding to talk don't count as "another key"
    var talkKeyCode: UInt16?
    static let startDelay = 0.2
    /// Modifiers actually held right now (with the side-specific device bits): each frame checks whether the chosen key is still held, so if the release event got lost
    /// (swallowed by another app, focus change), the laser doesn't stay lit. nil = no check (self-tests with synthetic key presses)
    var physicalFlags: (() -> UInt)? = { UInt(CGEventSource.flagsState(.combinedSessionState).rawValue) }

    private(set) var holding = false
    private(set) var holdStart: Double?
    private var downAt: Double?

    /// Start (laser lights up), end (release: record it), cancel (turned into a combo)
    var onStart: ((Double) -> Void)?
    var onEnd: ((Double) -> Void)?
    var onCancel: ((Double) -> Void)?

    init(key: PointerHoldKey = .current, talk: Shortcut = Shortcuts.talk) {
        self.key = key
        talkFlags = talk.flags
        talkKeyCode = talk.keyCode
    }

    /// Modifiers changed (NSEvent.flagsChanged): raw is modifierFlags.rawValue (with the side-specific device bits)
    func flagsChanged(raw: UInt, t: Double) {
        let flags = NSEvent.ModifierFlags(rawValue: raw)
        let down = raw & key.bits != 0
        // Other modifiers: among ⇧⌃⌥⌘, all except this key's kind and those the talk key uses; the other side of the same kind (left ⌥) counts as other too. fn doesn't count (the talk key and arrow keys both carry it)
        let others = !flags.intersection([.shift, .control, .option, .command]).subtracting(key.flag).subtracting(talkFlags).isEmpty
            || raw & key.otherSideBits != 0
        if down, !others {
            if downAt == nil, !holding { downAt = t }
        } else if down, others {
            combo(t)
        } else {
            release(t)
        }
    }

    /// A regular key was pressed (keyDown): a combo. The talk shortcut's own key doesn't count
    func keyDown(keyCode: UInt16? = nil, t: Double) {
        if let keyCode, keyCode == talkKeyCode { return }
        combo(t)
    }

    /// Called every frame: starts once held alone for startDelay seconds; while held, checks whether the chosen key is actually still down, and treats it as released if not
    func tick(t: Double) {
        // Look at the side-independent bit (device bits aren't always set): if right ⌥ was released but left ⌥ is still held, let it pass here and wait for its own release event
        if downAt != nil || holding, let physical = physicalFlags, physical() & key.flag.rawValue == 0 {
            release(t)
            return
        }
        guard let d = downAt, !holding, t - d >= Self.startDelay else { return }
        holding = true
        holdStart = t
        onStart?(t)
    }

    /// Clear (recording ended, mode changed): a hold in progress isn't recorded
    func reset() {
        downAt = nil
        holdStart = nil
        holding = false
    }

    private func combo(_ t: Double) {
        downAt = nil
        if holding {
            holding = false
            holdStart = nil
            onCancel?(t)
        }
    }

    private func release(_ t: Double) {
        downAt = nil
        guard holding else { return }
        holding = false
        holdStart = nil
        onEnd?(t)
    }
}

/// The pointer's path while the key is held → one "pointing": from the start of the hold (laser lights up) to the release (when the screenshot is taken).
/// The center is weighted by distance moved (where it moved most is where it points; if it barely moved, that position); recognized checks, crosses and arrows carry their shape, and an arrow records its tip
enum HoldPointer {
    static func gesture(_ samples: [(t: Double, p: CGPoint)], start: Double, end: Double) -> PointingTracker.Gesture? {
        let s = samples.filter { $0.t >= start - 1e-9 && $0.t <= end + 1e-9 }
        guard !s.isEmpty else { return nil }
        var wsum = 0.0, cx = 0.0, cy = 0.0
        for (a, b) in zip(s, s.dropFirst()) {
            let w = Double(hypot(b.p.x - a.p.x, b.p.y - a.p.y))
            wsum += w; cx += w * Double(a.p.x + b.p.x) / 2; cy += w * Double(a.p.y + b.p.y) / 2
        }
        let c = wsum > 1 ? CGPoint(x: cx / wsum, y: cy / wsum) : s.last!.p
        let shape = GestureShape.classify(s.map(\.p))
        var path: [[Double]] = []
        var last = -Double.infinity
        for (i, q) in s.enumerated() where q.t - last >= 0.05 || i == s.count - 1 {
            path.append([q.t, Double(q.p.x), Double(q.p.y)])
            last = q.t
        }
        return PointingTracker.Gesture(start: start, end: max(start, end), center: c, path: path, shape: shape?.shape, at: shape?.anchor ?? c)
    }
}
