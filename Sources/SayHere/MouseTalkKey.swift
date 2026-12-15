import AppKit

/// 鼠标键按住说话（设置 → 录制里选：中键、侧键“后退”或“前进”，默认关）。和 fn 一样：
/// - 按住说话，松开就结束；
/// - 按一下开始，一直录，再按一下结束。
/// 选中的这个键归 Say Here 用：用“事件拦截”在系统处理之前接住它的按下和松开、不再往下传，
/// 浏览器就不会当成“后退 / 前进”，别的 App 也收不到（录制时也就不会被 InputTracker 记成一次点击）。
/// 拦截要“辅助功能”权限：还没授权时不生效（不能只监听：那样按一下浏览器照样会后退），授权后自动装上
final class MouseTalkKey {
    /// 数字是鼠标事件里的按键号（CGEvent 的 mouseEventButtonNumber / NSEvent.buttonNumber）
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

    /// 这个鼠标事件是不是选作说话键的那个键（InputTracker 录制时跳过它，不记成点击）
    static func isTalkButton(_ number: Int) -> Bool {
        let b = button
        return b != .off && number == b.rawValue
    }

    var onStart: () -> Void = {}
    var onStop: () -> Void = {}
    /// 是否已经在录制（包括正在启动）
    var isRecording: () -> Bool = { false }

    /// 按住超过这么久再松开 = 按住说话（松开结束）；更短 = 按一下（继续录，再按一下结束）。和 fn 一样
    let holdThreshold = 0.5

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retryTimer: Timer?
    private var observer: Any?
    private var downAt: Double?
    private var wasRecording = false
    private var startedByThisPress = false

    /// 开着才装拦截（没选键时不碰鼠标事件）；选了键但还没有辅助功能权限：每 3 秒看一次，授权后装上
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

    /// 在主线程的事件拦截里调用：要很快返回（卡住的话整个系统的鼠标都跟着卡），开始 / 结束录制都派到之后去做
    private func handleTap(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {   // 系统觉得我们处理慢了会暂停拦截：重新打开
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        // 测试版：正式版开着时鼠标键也让给它（原样往下传），不两边一起录（TestBuild）
        guard !TestBuild.yieldKeys, Self.isTalkButton(Int(event.getIntegerValueField(.mouseEventButtonNumber))) else {
            return Unmanaged.passUnretained(event)
        }
        switch type {
        case .otherMouseDown: press()
        case .otherMouseUp: release()
        default: break   // 按着拖动：也不往下传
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
        if wasRecording { DispatchQueue.main.async { [weak self] in self?.onStop() }; return }   // 录制中再按：结束
        if startedByThisPress, held >= holdThreshold {                                         // 按住说话：松开就结束
            DispatchQueue.main.async { [weak self] in self?.onStop() }
        }
        // 按一下：已经开始了，一直录，等下一次按
    }
}
