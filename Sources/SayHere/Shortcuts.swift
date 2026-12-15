import AppKit
import Carbon.HIToolbox

/// 一个快捷键：只有修饰键（单个，分左右；或几个一起），或者修饰键 + 普通键
struct Shortcut: Codable, Equatable {
    /// ⌘⌥⌃⇧fn（NSEvent.ModifierFlags 的位，不分左右）
    var modifiers: UInt = 0
    /// 普通键的 keyCode；nil = 只有修饰键
    var keyCode: UInt16? = nil
    /// 只按一个修饰键时是哪一个（分左右）：54 右⌘、55 左⌘、58 左⌥、61 右⌥、59 左⌃、62 右⌃、56 左⇧、60 右⇧、63 fn
    var side: UInt16? = nil

    static let mask: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers).intersection(Self.mask) }
    var usesFn: Bool { flags.contains(.function) }

    static let fn = Shortcut(modifiers: NSEvent.ModifierFlags.function.rawValue, side: 63)
    static let optionCommandR = Shortcut(modifiers: NSEvent.ModifierFlags([.option, .command]).rawValue, keyCode: UInt16(kVK_ANSI_R))
    static let controlCommandV = Shortcut(modifiers: NSEvent.ModifierFlags([.control, .command]).rawValue, keyCode: UInt16(kVK_ANSI_V))   // Wispr Flow 的“粘贴上一条”
    /// “粘贴上一次的结果”的默认：不用 ⌃⌘V，那是 Wispr Flow 的默认，两个都装着的用户一上来就撞
    static let controlOptionV = Shortcut(modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue, keyCode: UInt16(kVK_ANSI_V))

    // MARK: 单个修饰键

    struct SideKey { let flag: NSEvent.ModifierFlags; let bit: UInt; let otherBit: UInt; let symbol: String; let right: Bool? }
    /// 修饰键的 keyCode → 哪个修饰键、左右（事件 modifierFlags 里分左右的设备位）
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

    /// 这个修饰键事件里，keyCode 对应的那个键是不是按着
    static func isDown(_ keyCode: UInt16, in flags: NSEvent.ModifierFlags) -> Bool {
        guard let k = sideKeys[keyCode] else { return false }
        return keyCode == 63 ? flags.contains(.function) : flags.rawValue & k.bit != 0
    }

    // MARK: 普通键

    /// 方向键、F 键这类：系统发事件时自动带上 fn 标记，比较时去掉
    static let functionKeys: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟", 117: "⌦",
    ]
    static func isFKey(_ code: UInt16) -> Bool { (functionKeys[code]?.hasPrefix("F")) == true }

    /// 事件的修饰键：只留 ⌘⌥⌃⇧fn；方向键、F 键自带的 fn 去掉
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

    /// 当前键盘布局下这个键打出来的字（中文输入法时用它底下的英文布局）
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

    /// 按住 ⌘ 时打出 ch 的是哪个键（当前的英文类键盘布局：Dvorak、Colemak、AZERTY……；中文输入法、俄文这类看它底下的英文布局，
    /// 和系统认 ⌘ 快捷键用的是同一个；“Dvorak - QWERTY ⌘”这种按住 ⌘ 换成 QWERTY 的也算对）。找不到 nil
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
            // 先看 ANSI 的位置（绝大多数人的布局），再挨个找
            if target == "v", types(UInt16(kVK_ANSI_V)) == target { return CGKeyCode(kVK_ANSI_V) }
            return (0..<UInt16(128)).first { types($0) == target }.map { CGKeyCode($0) }
        }
    }

    // MARK: 显示

    /// 给人看的名字：fn、右 ⌥、⌃⌥、⌥⌘R、⌃ Space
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

    // MARK: 系统全局快捷键（Carbon）用

    var carbonModifiers: UInt32 {
        var m = 0
        if flags.contains(.command) { m |= cmdKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.shift) { m |= shiftKey }
        return UInt32(m)
    }

    /// 菜单项上显示的快捷键（只是显示；真正响应的是 HotKey）。显示不了的键返回空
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

    // MARK: 能不能用

    /// 按住说话：修饰键（单个或几个一起）；或者带 ⌘⌥⌃fn 的组合键；或者单个 F 键
    var validForTalk: Bool {
        guard let keyCode else { return !flags.isEmpty }
        return Self.isFKey(keyCode) || !flags.intersection([.command, .option, .control, .function]).isEmpty
    }

    /// 开始 / 结束：要有一个普通键，带 ⌘⌥⌃（或者单个 F 键）；系统全局快捷键不支持 fn
    var validForToggle: Bool {
        guard let keyCode, !flags.contains(.function) else { return false }
        return Self.isFKey(keyCode) || !flags.intersection([.command, .option, .control]).isEmpty
    }
}

/// 录制用的两个快捷键（主窗口 → 录制里点一下再按键就能改）：
/// - talk：按住说话、松开结束；或者按一下开始、再按一下结束（默认 fn）
/// - toggle：按一下开始，再按一下结束（默认 ⌥⌘R，系统全局快捷键，不需要任何权限）
// MARK: - 冲突提示

extension Shortcut {
    static let optionSpace = Shortcut(modifiers: NSEvent.ModifierFlags.option.rawValue, keyCode: UInt16(kVK_Space))

    /// 常见 App 的默认快捷键（它们正在运行时才提示；用户可能改过，所以只说“可能冲突”）
    static let knownAppShortcuts: [(bundleIDs: Set<String>, name: String, shortcut: Shortcut)] = [
        (["com.electron.wispr-flow"], "Wispr Flow", .fn),
        (["com.electron.wispr-flow"], "Wispr Flow", .controlCommandV),     // Paste last transcript
        (["com.typeless.app", "ai.typeless.desktop", "now.typeless.desktop"], "Typeless", .fn),   // 现在装的是 now.typeless.desktop
        (["com.seewillow.WillowMac"], "Willow Voice", .fn),
        (["com.openai.chat", "com.openai.codex"], "ChatGPT", .optionSpace),  // 快捷对话框
        (["com.raycast.macos"], "Raycast", .optionSpace),
        (["com.runningwithcrayons.Alfred"], "Alfred", .optionSpace),
    ]

    /// 可能和它冲突的：系统快捷键（键盘设置里开着的）或正在运行的常见 App 的默认快捷键。没有返回 nil。
    /// 注册全局快捷键时系统只会拒绝“别的 App 用同一套接口注册过的”，像 Wispr Flow 这样直接监听按键的 App 撞了也注册得上，所以要另外查
    var conflictDescription: String? {
        if keyCode != nil, Self.isSystemShortcut(self) { return L.t("shortcut.conflictSystem") }
        return conflictingAppName.map { L.t("shortcut.conflictApp", $0, $0) }
    }

    /// 撞上的是哪个正在运行的已知 App（knownAppShortcuts 里的名字）；撞的是系统快捷键时 nil（那时提示说的是系统快捷键）。
    /// 设置页冲突提示上的“退出 X”只在提示说的就是这个 App 时出现
    var conflictingAppName: String? {
        if keyCode != nil, Self.isSystemShortcut(self) { return nil }
        let running = Self.runningBundleIDs()
        return Self.knownAppShortcuts.first(where: { $0.shortcut == self && !$0.bundleIDs.isDisjoint(with: running) })?.name
    }

    /// 有 App 刚退出：下次查冲突时重新看正在运行的（不用 5 秒的缓存，免得退出了提示还留着）。只在 HealthMonitor 的队列里调
    static func forgetRunningApps() { runningCache = nil }

    /// 系统设置 → 键盘 → 键盘快捷键里开着的快捷键（切换输入法、截图、调度中心、聚焦……）。
    /// 读一次约 13ms，首页每 2 秒检查一次会让界面一顿一顿：1 分钟内用上次读到的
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

    /// 正在运行的 App（5 秒内用上次的）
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

    /// “粘贴上一次的结果”（默认 ⌃⌥V）：在任何 App 里把最近一次的结果再贴一次
    static var pasteLast: Shortcut {
        get {
            if let c = cachedPasteLast { return c }
            let v = load("pasteLastShortcut") ?? .controlOptionV
            cachedPasteLast = v
            return v
        }
        set { cachedPasteLast = newValue; save(newValue, "pasteLastShortcut") }
    }

    /// 换“粘贴上一次的结果”快捷键：注册不上（被别的 App 占用）就保持原样，返回 false
    @MainActor static func setPasteLast(_ s: Shortcut) -> Bool {
        if let hk = HotKey.pasteLast, !hk.register(s) {
            hk.register(pasteLast)
            return false
        }
        pasteLast = s
        return true
    }

    /// 正在主窗口里录新的快捷键：两个快捷键都先停用，按下的键原样交给录制框
    nonisolated(unsafe) static var capturing = false {
        didSet { if capturing != oldValue { NotificationCenter.default.post(name: changed, object: nil) } }
    }

    /// 换“开始 / 结束”快捷键：先试着向系统注册，注册不上（被别的 App 占用）就保持原样，返回 false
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
