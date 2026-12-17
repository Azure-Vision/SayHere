import AppKit
import Carbon.HIToolbox

/// A shortcut: modifiers only (a single one, left / right distinguished, or several together), or modifiers + a regular key
struct Shortcut: Codable, Equatable {
    /// ⌘⌥⌃⇧fn (bits of NSEvent.ModifierFlags, left / right not distinguished)
    var modifiers: UInt = 0
    /// The regular key's keyCode; nil = modifiers only
    var keyCode: UInt16? = nil
    /// Which modifier when it's a single one (left / right distinguished): 54 right ⌘, 55 left
    /// ⌘, 58 left ⌥, 61 right ⌥, 59 left ⌃, 62 right ⌃, 56 left ⇧, 60 right ⇧, 63 fn
    var side: UInt16? = nil

    static let mask: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers).intersection(Self.mask) }
    var usesFn: Bool { flags.contains(.function) }

    static let fn = Shortcut(modifiers: NSEvent.ModifierFlags.function.rawValue, side: 63)
    static let optionCommandR = Shortcut(modifiers: NSEvent.ModifierFlags([.option, .command]).rawValue, keyCode: UInt16(kVK_ANSI_R))
    static let controlCommandV = Shortcut(modifiers: NSEvent.ModifierFlags([.control, .command]).rawValue, keyCode: UInt16(kVK_ANSI_V))   // Wispr Flow's "paste last"
    /// Default for "Paste Last Result": not ⌃⌘V, which is Wispr Flow's default, so users with both installed would clash right away
    static let controlOptionV = Shortcut(modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue, keyCode: UInt16(kVK_ANSI_V))

    // MARK: Single modifier

    struct SideKey { let flag: NSEvent.ModifierFlags; let bit: UInt; let otherBit: UInt; let symbol: String; let right: Bool? }
    /// Modifier keyCode → which modifier and which side (the device bits in the event's modifierFlags that tell left from right)
    static let sideKeys: [UInt16: SideKey] = [
        55: SideKey(flag: .command, bit: 0x08, otherBit: 0x10, symbol: "⌘", right: false),
        54: SideKey(flag: .command, bit: 0x10, otherBit: 0x08, symbol: "⌘", right: true),
        58: SideKey(flag: .option, bit: 0x20, otherBit: 0x40, symbol: "⌥", right: false),
        61: SideKey(flag: .option, bit: 0x40, otherBit: 0x20, symbol: "⌥", right: true),
        59: SideKey(flag: .control, bit: 0x01, otherBit: 0x2000, symbol: "⌃", right: false),
        62: SideKey(flag: .control, bit: 0x2000, otherBit: 0x01, symbol: "⌃", right: true),
        56: SideKey(flag: .shift, bit: 0x02, otherBit: 0x04, symbol: "⇧", right: false),
        60: SideKey(flag: .shift, bit: 0x04, otherBit: 0x02, symbol: "⇧", right: true),
        63: SideKey(flag: .function, bit: 0, otherBit: 0, symbol: "fn", right: nil),
    ]

    /// Whether the key for keyCode is down in this modifier event
    static func isDown(_ keyCode: UInt16, in flags: NSEvent.ModifierFlags) -> Bool {
        guard let k = sideKeys[keyCode] else { return false }
        return keyCode == 63 ? flags.contains(.function) : flags.rawValue & k.bit != 0
    }

    // MARK: Regular keys

    /// Arrow keys, F keys and the like: the system adds the fn flag to their events automatically; removed when comparing
    static let functionKeys: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟", 117: "⌦",
    ]
    static func isFKey(_ code: UInt16) -> Bool { (functionKeys[code]?.hasPrefix("F")) == true }

    /// An event's modifiers: only ⌘⌥⌃⇧fn kept; the fn that arrow keys and F keys carry is removed
    static func normalized(_ flags: NSEvent.ModifierFlags, keyCode: UInt16?) -> NSEvent.ModifierFlags {
        var f = flags.intersection(mask)
        if let keyCode, functionKeys[keyCode] != nil { f.remove(.function) }
        return f
    }

    static func keyName(_ code: UInt16) -> String {
        if let n = functionKeys[code] { return n }
        switch Int(code) {
        case kVK_Space: return L.t("key.space")
        case kVK_Return: return "↩"
        case kVK_ANSI_KeypadEnter: return "⌤"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        default: break
        }
        return character(code)?.uppercased() ?? "#\(code)"
    }

    /// The character this key types in the current keyboard layout (with a Chinese input method, the English layout underneath it)
    static func character(_ code: UInt16) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0
        let status = data.withUnsafeBytes { raw -> OSStatus in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
        }
        guard status == noErr, len > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: len).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// Which key types ch with ⌘ held (the current English-style keyboard layout: Dvorak, Colemak,
    /// AZERTY…; for Chinese input methods, Russian and the like, the English layout underneath them,
    /// the same one the system uses for ⌘ shortcuts; layouts like "Dvorak - QWERTY ⌘"
    /// that switch to QWERTY with ⌘ held also come out right). nil if not found
    static func keyCode(for ch: Character, command: Bool = true) -> CGKeyCode? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        let target = String(ch).lowercased()
        let modifiers = command ? UInt32((cmdKey >> 8) & 0xFF) : 0
        return data.withUnsafeBytes { raw -> CGKeyCode? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            func types(_ code: UInt16) -> String? {
                var dead: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var len = 0
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
                return status == noErr && len > 0 ? String(utf16CodeUnits: chars, count: len).lowercased() : nil
            }
            // Check the ANSI position first (most people's layout), then search one by one
            if target == "v", types(UInt16(kVK_ANSI_V)) == target { return CGKeyCode(kVK_ANSI_V) }
            return (0..<UInt16(128)).first { types($0) == target }.map { CGKeyCode($0) }
        }
    }

    // MARK: Display

    /// The name shown to people: fn, Right ⌥, ⌃⌥, ⌥⌘R, ⌃ Space
    var display: String {
        if keyCode == nil, let side, let k = Self.sideKeys[side] {
            guard let right = k.right else { return k.symbol }
            return L.t(right ? "key.right" : "key.left", k.symbol)
        }
        var mods = ""
        if flags.contains(.control) { mods += "⌃" }
        if flags.contains(.option) { mods += "⌥" }
        if flags.contains(.shift) { mods += "⇧" }
        if flags.contains(.command) { mods += "⌘" }
        if flags.contains(.function) { mods = mods.isEmpty ? "fn" : "fn " + mods }
        guard let keyCode else { return mods }
        let name = Self.keyName(keyCode)
        return mods.isEmpty ? name : (name.count > 1 ? mods + " " + name : mods + name)
    }

    // MARK: For global system shortcuts (Carbon)

    var carbonModifiers: UInt32 {
        var m = 0
        if flags.contains(.command) { m |= cmdKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.shift) { m |= shiftKey }
        return UInt32(m)
    }

    /// The shortcut shown on menu items (display only; HotKey does the actual handling). Empty for keys that can't be shown
    var menuEquivalent: (key: String, mods: NSEvent.ModifierFlags) {
        guard let keyCode else { return ("", []) }
        let mods = flags.subtracting(.function)
        let special: [Int: Int] = [kVK_LeftArrow: NSLeftArrowFunctionKey, kVK_RightArrow: NSRightArrowFunctionKey,
                                   kVK_UpArrow: NSUpArrowFunctionKey, kVK_DownArrow: NSDownArrowFunctionKey]
        if let u = special[Int(keyCode)], let s = UnicodeScalar(u) { return (String(Character(s)), mods) }
        if let f = Self.functionKeys[keyCode], f.hasPrefix("F"), let n = Int(f.dropFirst()), let s = UnicodeScalar(NSF1FunctionKey + n - 1) {
            return (String(Character(s)), mods)
        }
        switch Int(keyCode) {
        case kVK_Space: return (" ", mods)
        case kVK_Return: return ("\r", mods)
        case kVK_Tab: return ("\t", mods)
        default: break
        }
        guard let c = Self.character(keyCode), c.count == 1 else { return ("", []) }
        return (c.lowercased(), mods)
    }

    // MARK: Validity

    /// Hold to talk: modifiers (a single one or several together); or a combination with ⌘⌥⌃fn; or a single F key
    var validForTalk: Bool {
        guard let keyCode else { return !flags.isEmpty }
        return Self.isFKey(keyCode) || !flags.intersection([.command, .option, .control, .function]).isEmpty
    }

    /// Start / stop: needs a regular key with ⌘⌥⌃ (or a single F key); global system shortcuts don't support fn
    var validForToggle: Bool {
        guard let keyCode, !flags.contains(.function) else { return false }
        return Self.isFKey(keyCode) || !flags.intersection([.command, .option, .control]).isEmpty
    }
}

/// The two recording shortcuts (changed in the main window → Recording by clicking and pressing keys):
/// - talk: hold to talk, release to finish; or press once to start, again to finish (default fn)
/// - toggle: press once to start, again to finish (default ⌥⌘R, a global system shortcut, needs no permissions)
// MARK: - Conflict warnings

extension Shortcut {
    static let optionSpace = Shortcut(modifiers: NSEvent.ModifierFlags.option.rawValue, keyCode: UInt16(kVK_Space))

    /// Default shortcuts of common apps (only warned about while they're running; the user may have changed them, so it only says "may conflict")
    static let knownAppShortcuts: [(bundleIDs: Set<String>, name: String, shortcut: Shortcut)] = [
        (["com.electron.wispr-flow"], "Wispr Flow", .fn),
        (["com.electron.wispr-flow"], "Wispr Flow", .controlCommandV),     // Paste last transcript
        (["com.typeless.app", "ai.typeless.desktop", "now.typeless.desktop"], "Typeless", .fn),   // installed now as now.typeless.desktop
        (["com.seewillow.WillowMac"], "Willow Voice", .fn),
        (["com.openai.chat", "com.openai.codex"], "ChatGPT", .optionSpace),  // quick chat window
        (["com.raycast.macos"], "Raycast", .optionSpace),
        (["com.runningwithcrayons.Alfred"], "Alfred", .optionSpace),
    ]

    /// What it may conflict with: system shortcuts (enabled in Keyboard settings) or default shortcuts of common apps that are running. nil if none.
    /// When a global shortcut is registered the system only rejects "ones another app registered through the same
    /// API"; apps that watch keys directly, such as Wispr Flow, don't block it, so they're checked separately
    var conflictDescription: String? {
        if keyCode != nil, Self.isSystemShortcut(self) { return L.t("shortcut.conflictSystem") }
        return conflictingAppName.map { L.t("shortcut.conflictApp", $0, $0) }
    }

    /// Which running known app it clashes with (the name from knownAppShortcuts); nil when
    /// it's a system shortcut (the warning then talks about the system shortcut).
    /// The "Quit X" on the Settings conflict warning appears only when the warning is about this app
    var conflictingAppName: String? {
        if keyCode != nil, Self.isSystemShortcut(self) { return nil }
        let running = Self.runningBundleIDs()
        return Self.knownAppShortcuts.first(where: { $0.shortcut == self && !$0.bundleIDs.isDisjoint(with: running) })?.name
    }

    /// An app just quit: the next conflict check looks at running apps afresh (skipping the 5 s
    /// cache, so the warning doesn't linger after it quit). Only call on HealthMonitor's queue
    static func forgetRunningApps() { runningCache = nil }

    /// Shortcuts enabled in System Settings → Keyboard → Keyboard Shortcuts (switch input source, screenshots, Mission Control, Spotlight…).
    /// A read takes about 13ms, and with Home checking every 2 s the UI would stutter: reuse the last read for 1 minute
    static func isSystemShortcut(_ s: Shortcut) -> Bool {
        guard let code = s.keyCode else { return false }
        let relevant = UInt32(cmdKey | optionKey | controlKey | shiftKey)
        return systemShortcuts().contains(SystemKey(code: code, mods: s.carbonModifiers & relevant))
    }

    private struct SystemKey: Hashable { var code: UInt16; var mods: UInt32 }
    nonisolated(unsafe) private static var systemCache: (at: Date, keys: Set<SystemKey>)?
    nonisolated(unsafe) private static var runningCache: (at: Date, ids: Set<String>)?

    private static func systemShortcuts() -> Set<SystemKey> {
        if let c = systemCache, Date().timeIntervalSince(c.at) < 60 { return c.keys }
        var keys = Set<SystemKey>()
        var ref: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&ref) == noErr, let arr = ref?.takeRetainedValue() as? [[String: Any]] {
            let relevant = UInt32(cmdKey | optionKey | controlKey | shiftKey)
            for d in arr where (d[kHISymbolicHotKeyEnabled as String] as? Bool) == true {
                guard let c = d[kHISymbolicHotKeyCode as String] as? Int, let m = d[kHISymbolicHotKeyModifiers as String] as? Int else { continue }
                keys.insert(SystemKey(code: UInt16(truncatingIfNeeded: c), mods: UInt32(truncatingIfNeeded: m) & relevant))
            }
        }
        systemCache = (Date(), keys)
        return keys
    }

    /// Running apps (reuses the last list within 5 s)
    private static func runningBundleIDs() -> Set<String> {
        if let c = runningCache, Date().timeIntervalSince(c.at) < 5 { return c.ids }
        let ids = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        runningCache = (Date(), ids)
        return ids
    }
}

enum Shortcuts {
    static let changed = Notification.Name("SayHereShortcutsChanged")

    nonisolated(unsafe) private static var cachedTalk: Shortcut?
    nonisolated(unsafe) private static var cachedToggle: Shortcut?
    nonisolated(unsafe) private static var cachedPasteLast: Shortcut?

    static var talk: Shortcut {
        get {
            if let c = cachedTalk { return c }
            let v = load("talkShortcut") ?? .fn
            cachedTalk = v
            return v
        }
        set { cachedTalk = newValue; save(newValue, "talkShortcut") }
    }

    static var toggle: Shortcut {
        get {
            if let c = cachedToggle { return c }
            let v = load("toggleShortcut") ?? .optionCommandR
            cachedToggle = v
            return v
        }
        set { cachedToggle = newValue; save(newValue, "toggleShortcut") }
    }

    /// "Paste Last Result" (default ⌃⌥V): pastes the most recent result again, in any app
    static var pasteLast: Shortcut {
        get {
            if let c = cachedPasteLast { return c }
            let v = load("pasteLastShortcut") ?? .controlOptionV
            cachedPasteLast = v
            return v
        }
        set { cachedPasteLast = newValue; save(newValue, "pasteLastShortcut") }
    }

    /// Changes the "Paste Last Result" shortcut: if it can't be registered (another app has it), keeps the old one and returns false
    @MainActor static func setPasteLast(_ s: Shortcut) -> Bool {
        if let hk = HotKey.pasteLast, !hk.register(s) {
            hk.register(pasteLast)
            return false
        }
        pasteLast = s
        return true
    }

    /// A new shortcut is being recorded in the main window: both shortcuts are paused and pressed keys go to the recorder field as-is
    nonisolated(unsafe) static var capturing = false {
        didSet { if capturing != oldValue { NotificationCenter.default.post(name: changed, object: nil) } }
    }

    /// Changes the "Start / stop" shortcut: first tries to register it with the system;
    /// if it can't (another app has it), keeps the old one and returns false
    @MainActor static func setToggle(_ s: Shortcut) -> Bool {
        if let hk = HotKey.current, !hk.register(s) {
            hk.register(toggle)
            return false
        }
        toggle = s
        return true
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: "talkShortcut")
        UserDefaults.standard.removeObject(forKey: "toggleShortcut")
        UserDefaults.standard.removeObject(forKey: "pasteLastShortcut")
        cachedTalk = nil
        cachedToggle = nil
        cachedPasteLast = nil
        NotificationCenter.default.post(name: changed, object: nil)
    }

    private static func load(_ key: String) -> Shortcut? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
    }

    private static func save(_ s: Shortcut, _ key: String) {
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: key) }
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
