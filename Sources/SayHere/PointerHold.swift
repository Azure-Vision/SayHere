import AppKit

/// 录制时怎么记“指向”（设置 → 鼠标指示，三选一）：
/// - 自动（默认）：一边说一边晃、绕圈，激光笔亮起就记（PointingTracker）；
/// - 按住键时才记：按住选的键（默认 ⌃）激光笔马上亮，不用晃，画什么都算（勾、叉、箭头照样认），松手记下一条指向和截图；
///   点击、划选也只在按住时记（没按住时随便点、随便选都不记）；
/// - 关：不记指向、不亮激光笔；点击、划选照记（它们是明确的操作，录制时也有标记）。
/// 只在设置里，不进新手引导
enum PointerMode: String, CaseIterable, Identifiable {
    case auto, hold, off
    var id: String { rawValue }

    static var current: PointerMode {
        get { UserDefaults.standard.string(forKey: "pointerMode").flatMap(PointerMode.init(rawValue:)) ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pointerMode") }
    }

    var title: String { L.t("ptrmode." + rawValue) }
}

/// “按住键时才记”用哪个键。默认 ⌥（任意一边）：
/// - 按住时点击要是被记成右键，用户的意思就变味了——⌃ 点击在 macOS 里就是右键，所以默认不用 ⌃；
/// - MacBook 键盘左右都有 ⌥：右手在鼠标、触控板上时左手按得到；单独按住 ⌥ 在 macOS 里什么都不做；
/// - 说话快捷键用着 ⌥（右 ⌥、⌥Space……）时默认改成右 ⌘（撞了的话按住它会开始 / 结束录制）。
/// 也能选 ⌃、右 ⌥、右 ⌘；fn 是说话键，不能选。按住哪个键点击、拖动的意思都会变（⌃ 点击 = 右键；⌥ 点链接 = 下载、⌥ 拖 = 复制；
/// ⌘ 点链接 = 新标签页），设置里每个键都有一句对应的提示（clickHint）：这个模式下指着说就好，要点击时先松开键
enum PointerHoldKey: String, CaseIterable, Identifiable {
    case option, control, rightOption, rightCommand
    var id: String { rawValue }

    static var current: PointerHoldKey {
        get { UserDefaults.standard.string(forKey: "pointerHoldKey").flatMap(PointerHoldKey.init(rawValue:)) ?? defaultKey(talk: Shortcuts.talk) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pointerHoldKey") }
    }

    /// 没选过时用哪个：⌥；说话键用着 ⌥ 时右 ⌘
    static func defaultKey(talk: Shortcut) -> PointerHoldKey { option.conflicts(with: talk) ? .rightCommand : .option }

    /// 这个键的修饰键标记（不分左右）
    var flag: NSEvent.ModifierFlags {
        switch self {
        case .option, .rightOption: return .option
        case .control: return .control
        case .rightCommand: return .command
        }
    }

    /// 事件 modifierFlags 里分左右的设备位：哪几位算“按着这个键”，同一类另一边的是哪几位
    var bits: UInt {
        switch self {
        case .option: return 0x20 | 0x40      // 左右 ⌥ 都算
        case .control: return 0x01 | 0x2000   // 左右 ⌃ 都算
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

    /// 给人看的名字：⌥、⌃、右 ⌥、右 ⌘
    var display: String {
        switch self {
        case .option: return "⌥"
        case .control: return "⌃"
        case .rightOption: return L.t("key.right", "⌥")
        case .rightCommand: return L.t("key.right", "⌘")
        }
    }

    /// 按住这个键时点击、拖动会变成什么（设置里那一句提示）
    var clickHint: String {
        switch self {
        case .control: return L.t("ptrmode.controlClick")
        case .option, .rightOption: return L.t("ptrmode.optionClick", display)
        case .rightCommand: return L.t("ptrmode.commandClick", display)
        }
    }

    /// 和说话快捷键撞了：说话键就是这个修饰键（单独一个），或者用到了它（⌃⌥ 这样几个一起、⌥Space 这样带普通键）。
    /// 撞了的话按住它会开始 / 结束录制，或者按住说话时就被当成在指，不能拿来指
    func conflicts(with talk: Shortcut) -> Bool {
        if talk.keyCode == nil, let side = talk.side, let k = Shortcut.sideKeys[side] { return k.flag == flag && (k.bit & bits) != 0 }
        return talk.flags.contains(flag)
    }
}

/// 认“单独按住了那个键”：按下后 startDelay 秒内没有按别的键、没有别的修饰键才算开始（⌃C 这类组合键不触发）；
/// 开始以后按了别的键（又变成组合键）就作废（这次不记）；松开就结束。
/// 只看按下、松开和“有没有别的键”，不记按了什么键。录制时（InputTracker）和设置里的试验区都用它；喂事件的是外面
final class HoldKeyDetector {
    var key: PointerHoldKey
    /// 说话快捷键用到的修饰键：按住 fn（或右 ⌥、⌥Space）说话的同时按住这个键指，说话键不算“别的键”
    var talkFlags: NSEvent.ModifierFlags
    /// 说话快捷键里的普通键（⌥Space 的 Space）：按住说话时它的按键（含自动重复）不算“别的键”
    var talkKeyCode: UInt16?
    static let startDelay = 0.2
    /// 现在实际按着的修饰键（带左右的设备位）：每帧核对选的键还按没按着——松手的事件丢了（被别的 App 拦掉、焦点切换）时，
    /// 激光笔不会一直亮着。nil = 不核对（自检用编出来的按键）
    var physicalFlags: (() -> UInt)? = { UInt(CGEventSource.flagsState(.combinedSessionState).rawValue) }

    private(set) var holding = false
    private(set) var holdStart: Double?
    private var downAt: Double?

    /// 开始（激光笔亮起）、结束（松手：记下）、作废（按成了组合键）
    var onStart: ((Double) -> Void)?
    var onEnd: ((Double) -> Void)?
    var onCancel: ((Double) -> Void)?

    init(key: PointerHoldKey = .current, talk: Shortcut = Shortcuts.talk) {
        self.key = key
        talkFlags = talk.flags
        talkKeyCode = talk.keyCode
    }

    /// 修饰键变了（NSEvent.flagsChanged）：raw 是 modifierFlags.rawValue（带左右的设备位）
    func flagsChanged(raw: UInt, t: Double) {
        let flags = NSEvent.ModifierFlags(rawValue: raw)
        let down = raw & key.bits != 0
        // 别的修饰键：⇧⌃⌥⌘ 里除了这个键的那一类、也除了说话键用的；同一类的另一边（左 ⌥）也算别的。fn 不算（说话键、方向键都带它）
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

    /// 按了一个普通键（keyDown）：组合键。说话快捷键自己的那个键不算
    func keyDown(keyCode: UInt16? = nil, t: Double) {
        if let keyCode, keyCode == talkKeyCode { return }
        combo(t)
    }

    /// 每帧调用：单独按够 startDelay 秒就开始；按着时核对一下选的键实际还按着没有，没按着就当松手了
    func tick(t: Double) {
        // 看不分左右的那一位（设备位不一定都有）：右 ⌥ 松了但左 ⌥ 还按着的，这里放过，等它自己的松开事件
        if downAt != nil || holding, let physical = physicalFlags, physical() & key.flag.rawValue == 0 {
            release(t)
            return
        }
        guard let d = downAt, !holding, t - d >= Self.startDelay else { return }
        holding = true
        holdStart = t
        onStart?(t)
    }

    /// 清掉（录制结束、换了模式）：正按着的不记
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

/// 按住键时光标走过的轨迹 → 一条“指向”：从按住开始（激光笔亮起）到松手（截图的时刻）。
/// 中心按移动的路程加权（在哪里动得多就是在指哪里；几乎没动时就是那个位置），认得出勾、叉、箭头的带上形状，箭头记箭尖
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
