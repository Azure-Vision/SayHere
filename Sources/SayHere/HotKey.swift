import Carbon.HIToolbox
import Foundation

/// 全局快捷键（Carbon RegisterEventHotKey，不需要“辅助功能”权限）：
/// “开始 / 结束”（Shortcuts.toggle，默认 ⌥⌘R）和“粘贴上一次的结果”（Shortcuts.pasteLast，默认 ⌃⌥V），主窗口里都能改；
/// 改了就重新注册，正在录新快捷键时先注销。每个实例只管自己那个编号的快捷键
final class HotKey {
    nonisolated(unsafe) static weak var current: HotKey?     // 开始 / 结束
    nonisolated(unsafe) static weak var pasteLast: HotKey?   // 粘贴上一次的结果
    private var ref: EventHotKeyRef?
    /// 注册成功了（被别的 App 占用时为 false，菜单里就不显示这个快捷键）
    private(set) var isRegistered = false
    private var handlerRef: EventHandlerRef?
    private var observer: Any?
    private let action: () -> Void
    private let hotKeyID: UInt32
    private let shortcut: () -> Shortcut

    init(id: UInt32 = 1, shortcut: @escaping () -> Shortcut = { Shortcuts.toggle }, action: @escaping () -> Void) {
        self.action = action
        self.hotKeyID = id
        self.shortcut = shortcut
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            let me = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            // 两个快捷键共用应用的事件入口：不是自己的编号就交给下一个处理
            guard hk.id == me.hotKeyID else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { me.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        if id == 1 { Self.current = self } else { Self.pasteLast = self }
        sync()
        observer = NotificationCenter.default.addObserver(forName: Shortcuts.changed, object: nil, queue: .main) { [weak self] _ in self?.sync() }
    }

    /// 按现在的设置注册（录新快捷键时先不注册，免得按下去就开始录制）
    func sync() {
        if Shortcuts.capturing { unregister() } else { register(shortcut()) }
    }

    /// 注册这个快捷键（替换原来的）；被别的 App 占用等原因注册不上时返回 false
    @discardableResult
    func register(_ s: Shortcut) -> Bool {
        unregister()
        guard let code = s.keyCode else { return false }
        let id = EventHotKeyID(signature: OSType(0x4147_4350), id: hotKeyID) // 'AGCP'
        isRegistered = RegisterEventHotKey(UInt32(code), s.carbonModifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr
        return isRegistered
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        isRegistered = false
    }

    deinit {
        unregister()
        if let handlerRef { RemoveEventHandler(handlerRef) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
