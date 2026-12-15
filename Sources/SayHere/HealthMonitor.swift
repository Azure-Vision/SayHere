import AppKit
import AVFoundation

/// 主窗口里“需要处理的问题”的数据：权限、三个快捷键有没有撞上系统 / 别的 App、⌃⌥V 注册得上没有。
/// 这些检查有的要跨进程问系统（查一次权限约 10ms、查系统快捷键约 13ms），以前在界面里每 2 秒同步算一遍，
/// 主线程一顿一顿（首页“卡卡的”）。现在：
/// - 在后台队列里算，算好了回主线程更新，界面只读结果；
/// - 只在主窗口看得见时每 5 秒查一次；切回 App、有 App 启动 / 退出、快捷键或设置改了时马上查一次。
@MainActor
final class HealthMonitor: ObservableObject {
    static let shared = HealthMonitor()

    struct Report: Equatable {
        var mic = true
        var screen = true
        var ax = true
        var talkConflict: String?
        var talkConflictApp: String?   // talkConflict 说的是哪个已知 App（Shortcut.conflictingAppName）；系统快捷键冲突时 nil
        var fnTaker: String?           // 抢 fn 抢不过的那个 App 的名字（FnKey.taker）
        var toggleConflict: String?
        var pasteLastConflict: String?
        var pasteLastTaken = false
    }

    @Published private(set) var report = Report()
    private let queue = DispatchQueue(label: "sayhere.health", qos: .utility)
    private var timer: Timer?
    private var observers: [(NotificationCenter, Any)] = []
    private var inFlight = false
    private var again = false
    private var appsDirty = false   // 有 App 启动 / 退出过：下次查的时候不用正在运行的 App 的缓存

    /// 主窗口打开时调用
    func start() {
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated {
                // 窗口被挡住、最小化、在别的桌面时不查
                guard MainWindow.shared.isOnScreen else { return }
                HealthMonitor.shared.refresh()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let ws = NSWorkspace.shared.notificationCenter, nc = NotificationCenter.default
        let refresh: (Notification) -> Void = { _ in MainActor.assumeIsolated { HealthMonitor.shared.refresh() } }
        // 有 App 启动 / 退出：正在运行的 App 重新看（不用 5 秒的缓存：刚在冲突提示上点了“退出 X”，提示要马上消失）
        let appsChanged: (Notification) -> Void = { _ in MainActor.assumeIsolated { HealthMonitor.shared.refresh(appsChanged: true) } }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append((ws, ws.addObserver(forName: name, object: nil, queue: .main, using: appsChanged)))
        }
        for name in [NSApplication.didBecomeActiveNotification, Shortcuts.changed, MainWindow.settingsChanged] {
            observers.append((nc, nc.addObserver(forName: name, object: nil, queue: .main, using: refresh)))
        }
    }

    /// 主窗口关掉时调用
    func stop() {
        timer?.invalidate()
        timer = nil
        for (center, o) in observers { center.removeObserver(o) }
        observers = []
    }

    /// 重新查一遍（后台算，结果回主线程）；正在算的时候再要求，就算完再来一次
    func refresh(appsChanged: Bool = false) {
        if appsChanged { appsDirty = true }
        guard !inFlight else { again = true; return }
        inFlight = true
        // 设置值在主线程取好再交给后台（它们的缓存只在主线程改）
        let talk = Shortcuts.talk, toggle = Shortcuts.toggle, paste = Shortcuts.pasteLast
        let talkOn = FnKey.enabled, capturing = Shortcuts.capturing
        let taken = HotKey.pasteLast.map { !$0.isRegistered } ?? false
        let taker = FnKey.taker.flatMap { $0.isTerminated ? nil : $0.localizedName }
        let forget = appsDirty
        appsDirty = false
        queue.async {
            if forget { Shortcut.forgetRunningApps() }
            var r = Report()
            r.fnTaker = taker
            r.mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            r.screen = CGPreflightScreenCaptureAccess()
            r.ax = AXIsProcessTrusted()
            if !capturing {
                // conflictDescription 只在这个队列里调用（它自己的缓存不加锁）
                if talkOn { r.talkConflict = talk.conflictDescription; r.talkConflictApp = talk.conflictingAppName }
                r.toggleConflict = toggle.conflictDescription
                r.pasteLastConflict = paste.conflictDescription
                r.pasteLastTaken = taken
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let m = HealthMonitor.shared
                    if m.report != r { m.report = r }
                    m.inFlight = false
                    if m.again { m.again = false; m.refresh() }
                }
            }
        }
    }
}

/// 麦克风列表（获取一次约 28ms）：后台取好缓存起来，插拔设备时再更新
@MainActor
final class MicDevices: ObservableObject {
    static let shared = MicDevices()
    struct Device: Equatable { var id: String; var name: String }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var defaultName = "—"
    private var observers: [Any] = []
    private var loaded = false

    func load() {
        if !loaded {
            loaded = true
            let nc = NotificationCenter.default
            for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
                observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { MicDevices.shared.reload() }
                })
            }
        }
        reload()
    }

    private func reload() {
        DispatchQueue.global(qos: .userInitiated).async {
            let list = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
                .devices.map { Device(id: $0.uniqueID, name: $0.localizedName) }
            let def = AVCaptureDevice.default(for: .audio)?.localizedName ?? "—"
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let m = MicDevices.shared
                    if m.devices != list { m.devices = list }
                    if m.defaultName != def { m.defaultName = def }
                }
            }
        }
    }
}
