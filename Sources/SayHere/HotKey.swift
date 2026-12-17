import Carbon.HIToolbox
import Foundation

/// Global shortcuts (Carbon RegisterEventHotKey, no Accessibility permission needed):
/// "Start / stop" (Shortcuts.toggle, default ⌥⌘R) and "Paste Last Result" (Shortcuts.pasteLast, default ⌃⌥V), both changeable in the main window;
/// re-registered when changed, unregistered while a new shortcut is being recorded. Each instance handles only the shortcut with its own ID
final class HotKey {
    nonisolated(unsafe) static weak var current: HotKey?     // start / stop
    nonisolated(unsafe) static weak var pasteLast: HotKey?   // paste last result
    private var ref: EventHotKeyRef?
    /// Registered successfully (false when another app has taken it; the menu then doesn't show this shortcut)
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
            // Both shortcuts share the app's event handler: if it's not our ID, pass it on to the next handler
            guard hk.id == me.hotKeyID else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { me.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        if id == 1 { Self.current = self } else { Self.pasteLast = self }
        sync()
        observer = NotificationCenter.default.addObserver(forName: Shortcuts.changed, object: nil, queue: .main) { [weak self] _ in self?.sync() }
    }

    /// Registers per the current settings (not while a new shortcut is being recorded, so pressing it doesn't start recording)
    func sync() {
        if Shortcuts.capturing { unregister() } else { register(shortcut()) }
    }

    /// Registers this shortcut (replacing the old one); returns false if it can't be registered, e.g. because another app has taken it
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
