import AppKit
import ServiceManagement
import SwiftUI

/// 主窗口：首页（历史、统计）、数据、词表、各类设置。
/// - 打开方式：右键菜单“打开 Say Here…”“设置…”；在 Finder / 聚焦搜索里再次打开 Say Here（App 已在运行时）；点程序坞图标。
/// - 程序坞：窗口开着时 App 出现在程序坞、有标准菜单栏（⌘C / ⌘V / ⌘W 直接能用），关掉窗口就回到只有顶栏图标；
///   设置里可以改成始终显示程序坞图标。
/// - 设置项和右键菜单是同一份（UserDefaults 里同样的键）：哪边改了，另一边马上看到。
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    static let shared = MainWindow()
    let nav = MainNav()
    private var window: NSWindow?

    /// 设置项改了（主窗口或右键菜单）：AppDelegate 收到后刷新顶栏图标、底部胶囊、录制中的鼠标提示
    static let settingsChanged = Notification.Name("SayHereSettingsChanged")

    static var dockAlways: Bool {
        get { UserDefaults.standard.bool(forKey: "dockIconAlways") }
        set { UserDefaults.standard.set(newValue, forKey: "dockIconAlways"); shared.applyDockPolicy() }
    }

    /// 外观：system（跟随系统，默认）/ light / dark。只影响主窗口
    static var appearance: String {
        get { UserDefaults.standard.string(forKey: "appearance") ?? "system" }
        set { UserDefaults.standard.set(newValue, forKey: "appearance"); shared.window?.appearance = shared.nsAppearance }
    }

    /// 启动时调用一次：要求始终显示程序坞图标时换成普通 App
    func install() {
        applyDockPolicy()
        Prefs.shared.start()
    }

    func show(_ page: MainPage? = nil) {
        if let page { nav.page = page }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.mainMenu = mainMenu()
        History.shared.reload()
        if window == nil { window = makeWindow() }
        window?.appearance = nsAppearance
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        HealthMonitor.shared.start()   // 权限、快捷键冲突：窗口开着时在后台定时查
        Prefs.refreshLaunchAtLogin()   // 登录项的状态在后台重新问一次（设置页里只读缓存）
        // 打开时不要让搜索框自动拿到输入焦点（不然随手按的键都打进去了）
        DispatchQueue.main.async { [weak self] in
            if let w = self?.window, w.firstResponder is NSTextView { w.makeFirstResponder(nil) }
        }
    }

    var isVisible: Bool { window?.isVisible == true }
    /// 真的看得见：没关、没最小化、没被别的窗口完全挡住、在当前桌面
    var isOnScreen: Bool { window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }

    private var nsAppearance: NSAppearance? {
        switch Self.appearance {
        case "light": return NSAppearance(named: .aqua)
        case "dark": return NSAppearance(named: .darkAqua)
        default: return nil
        }
    }

    private func makeWindow() -> NSWindow {
        let w = MainNSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        w.title = "Say Here"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 980, height: 640)
        w.delegate = self
        let host = NSHostingView(rootView: MainView(nav: nav))
        // 不要标题栏的安全区：根视图本来就铺满（ignoresSafeArea），只是不让里面的滚动区自己往上伸到标题栏底下
        // （伸进去 macOS 26 就套一层滚动边缘效果，滚动时很耗，见 MP.titlebarClearance）
        host.safeAreaRegions = []
        w.contentView = host
        w.centerOnScreenUnderMouse()   // 第一次打开：开在人在的那块屏幕上（记住过位置的，下一行会恢复）
        w.setFrameAutosaveName("SayHereMain")
        return w
    }

    func windowWillClose(_ notification: Notification) {
        HealthMonitor.shared.stop()
        guard !Self.dockAlways else { return }
        // 窗口关了：回到只有顶栏图标（不出现在程序坞和 ⌘Tab 里），把前台还给别的 App
        DispatchQueue.main.async {
            guard !self.isVisible else { return }
            NSApp.setActivationPolicy(.accessory)
            NSApp.deactivate()
        }
    }

    func applyDockPolicy() {
        let want: NSApplication.ActivationPolicy = Self.dockAlways || isVisible ? .regular : .accessory
        guard NSApp.activationPolicy() != want else { return }
        NSApp.setActivationPolicy(want)
        if want == .regular { NSApp.mainMenu = mainMenu() }
    }

    // MARK: 菜单栏（窗口在前台时显示）

    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", mods: NSEvent.ModifierFlags = .command,
                 target: AnyObject? = nil) {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
            it.keyEquivalentModifierMask = mods
            it.target = target
            menu.addItem(it)
        }
        // Say Here
        let app = NSMenu(title: "Say Here")
        add(app, L.t("main.menu.about"), #selector(openAbout), target: self)
        add(app, L.t("menu.checkForUpdates"), #selector(Updater.checkForUpdates(_:)), target: Updater.shared)
        app.addItem(.separator())
        add(app, L.t("main.menu.settings"), #selector(openSettings), ",", target: self)
        app.addItem(.separator())
        // 退出：和右键菜单一样，录制中先停下保存再退出
        add(app, L.t("menu.quit"), Selector(("quit")), "q", target: NSApp.delegate)
        // 编辑
        let edit = NSMenu(title: L.t("main.menu.edit"))
        add(edit, L.t("main.menu.undo"), Selector(("undo:")), "z")
        add(edit, L.t("main.menu.redo"), Selector(("redo:")), "z", mods: [.command, .shift])
        edit.addItem(.separator())
        add(edit, L.t("main.menu.cut"), #selector(NSText.cut(_:)), "x")
        add(edit, L.t("main.menu.copy"), #selector(NSText.copy(_:)), "c")
        add(edit, L.t("main.menu.paste"), #selector(NSText.paste(_:)), "v")
        add(edit, L.t("main.menu.selectAll"), #selector(NSText.selectAll(_:)), "a")
        // 窗口
        let win = NSMenu(title: L.t("main.menu.window"))
        add(win, L.t("main.menu.minimize"), #selector(NSWindow.performMiniaturize(_:)), "m")
        add(win, L.t("main.menu.close"), #selector(NSWindow.performClose(_:)), "w")
        for sub in [app, edit, win] {
            let top = NSMenuItem(title: sub.title, action: nil, keyEquivalent: "")
            top.submenu = sub
            main.addItem(top)
        }
        NSApp.windowsMenu = win
        return main
    }

    /// 换了界面语言：菜单栏重建
    func refreshMenu() {
        if NSApp.activationPolicy() == .regular { NSApp.mainMenu = mainMenu() }
    }

    @objc private func openAbout() { show(.about) }
    @objc private func openSettings() { show(.general) }
}

/// 主窗口：点输入框以外的地方，输入框就失去焦点、光标消失（系统默认不会）；按 Esc 也一样
final class MainNSWindow: NSWindow {
    // 菜单栏里有“编辑”菜单时 ⌘C / ⌘V 本来就能用；以防万一（比如菜单还没建好）也直接转给输入框
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        EditKeys.handle(e, from: self) || super.performKeyEquivalent(with: e)
    }

    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown, firstResponder is NSText, let content = contentView, let frame = content.superview {
            let hit = content.hitTest(frame.convert(e.locationInWindow, from: nil))
            if !Self.isTextInput(hit) { makeFirstResponder(nil) }
        }
        if e.type == .keyDown, e.keyCode == 53, firstResponder is NSText, sheets.isEmpty {   // Esc
            makeFirstResponder(nil)
            return
        }
        super.sendEvent(e)
    }

    private static func isTextInput(_ v: NSView?) -> Bool {
        var v = v
        while let x = v {
            if x is NSText || x is NSTextField || x is FieldClickView { return true }   // FieldClickView：输入框的留白处（Fields.swift）
            v = x.superview
        }
        return false
    }
}

// MARK: - 页面

enum MainPage: String, CaseIterable, Identifiable {
    case home, insights, style, dictionary, upgrade
    case account, general, recording, transcription, pointer, permissions, privacy, about, simulator
    var id: String { rawValue }

    static var settings: [MainPage] {
        // 数据与隐私：隐私相关的设置和以前的“存储”合成一页，放在以前“存储”的位置（倒数第二）
        (Features.account ? [.account] : []) + [.general, .recording, .transcription, .pointer, .permissions, .privacy, .about]
            + (Features.account && Features.planSimulator ? [.simulator] : [])   // 套餐模拟：管理员账户或测试版才有
    }

    var title: String { L.t("main.page." + rawValue) }

    /// 侧边栏和设置分页的图标（Icons.swift，我们自己画的一套）
    var icon: Icon {
        switch self {
        case .home: return .home
        case .insights: return .insights
        case .style: return .style
        case .dictionary: return .dictionary
        case .account, .upgrade: return .account
        case .privacy: return .privacy
        case .general: return .general
        case .recording: return .shortcuts
        case .transcription: return .transcription
        case .pointer: return .pointer
        case .permissions: return .permissions
        case .about: return .about
        case .simulator: return .general
        }
    }
}

@MainActor
final class MainNav: ObservableObject {
    @Published var page: MainPage = .home {
        didSet { if MainPage.settings.contains(page) { lastSettings = page } }
    }
    /// 侧边栏“设置”回到上次看的那一页
    private(set) var lastSettings: MainPage = .general
    /// 去升级页时顺便展开底部哪一项（账户页“重新认证”→ "edu"），升级页打开时取走
    var openDeal: String?
}

// MARK: - 设置的读写

/// 设置都存在 UserDefaults 里（各模块自己的静态属性）。主窗口通过这里读写：
/// 写完通知 AppDelegate 刷新；UserDefaults 有变化（比如在右键菜单里改了）时让主窗口重画
@MainActor
final class Prefs: ObservableObject {
    static let shared = Prefs()
    private var observer: Any?
    private var vocabObserver: Any?
    private var pending = false

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Prefs.shared.refreshSoon() }
        }
        // 词表不在 UserDefaults 里了（加密存放，见 VocabularyStore）：它自己发通知，比如自动学到一个词时词表页跟着变
        vocabObserver = NotificationCenter.default.addObserver(forName: Vocabulary.changed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Prefs.shared.objectWillChange.send() }
        }
        Vocabulary.preload()   // 在后台先读一次（钥匙串、解密），之后主线程上读都是内存里的
    }

    /// UserDefaults 任何一项变了都会发通知（包括拖动、缩放窗口时系统记窗口位置）：
    /// 只有我们自己的设置真的变了才让主窗口重画，否则拖窗口时会一直重画
    private func refreshSoon() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async {
            self.pending = false
            let now = Self.snapshot()
            guard now != self.last else { return }
            self.last = now
            self.objectWillChange.send()
        }
    }

    private lazy var last: NSArray = Self.snapshot()

    /// 主窗口里显示的、右键菜单也可能改的设置
    private static let keys = [
        "uiLanguage", "spokenLanguages", "fnHotkey", "talkShortcut", "toggleShortcut", "pasteLastShortcut",
        "transcriptionMode", "polishTranscript", "dropFinalPeriod", "vocabularyAutoLearn", "pointerSensitivity2", "pointerEffect",
        "pointerColor", "finishSound", "autoPasteIntoInput", "attachVideo", "keepDays",
        "keepVideoDays", "maxTotalGB", "guideReference", "dockIconAlways", "appearance", "shareUsageData", "microphoneID", "contributeConsent", "contributorAccount",
    ] + ToneCategory.allCases.map(\.defaultsKey)

    private static func snapshot() -> NSArray {
        let d = UserDefaults.standard
        return keys.map { d.object(forKey: $0) ?? NSNull() } as NSArray
    }

    /// 生成一个读写某项设置的 Binding；写完通知顶栏图标等刷新
    func binding<T>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> {
        Binding(get: get, set: { v in
            set(v)
            self.objectWillChange.send()
            NotificationCenter.default.post(name: MainWindow.settingsChanged, object: nil)
        })
    }

    func changed() {
        objectWillChange.send()
        NotificationCenter.default.post(name: MainWindow.settingsChanged, object: nil)
    }

    // MARK: 其他设置

    /// 录完时的提示音（默认开）
    static var finishSound: Bool {
        get { UserDefaults.standard.object(forKey: "finishSound") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "finishSound") }
    }

    /// 开机自动启动（系统“登录项”；App 要在 /Applications 里才稳定）。
    /// 读状态要跨进程问系统（SMAppService.status，每次约 26ms）：以前写成每次都问，设置 → 通用 每重画一次就卡一下。
    /// 现在记在内存里：第一次用到时问一次，改开关时问一次，主窗口出现时在后台再问一次（用户可能在系统设置里改过）
    static var launchAtLogin: Bool {
        get {
            if let v = launchAtLoginCache { return v }
            let v = SMAppService.mainApp.status == .enabled
            launchAtLoginCache = v
            return v
        }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Diag.log("SayHere launch at login: \(error)")
            }
            launchAtLoginCache = SMAppService.mainApp.status == .enabled
        }
    }
    private static var launchAtLoginCache: Bool?

    /// 在后台重新问一次登录项的状态，变了就让主窗口重画
    static func refreshLaunchAtLogin() {
        DispatchQueue.global(qos: .utility).async {
            let v = SMAppService.mainApp.status == .enabled
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard launchAtLoginCache != v else { return }
                    launchAtLoginCache = v
                    Prefs.shared.objectWillChange.send()
                }
            }
        }
    }
}

extension NSScreen {
    /// 光标所在的屏幕（多块屏幕时，人在看的多半是这一块）
    static var underMouse: NSScreen? {
        let m = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(m, $0.frame, false) } ?? main
    }
}

extension NSWindow {
    /// 放在光标所在屏幕的中间。`center()` 放在新窗口所在的屏幕上，新窗口从 (0,0) 起算，总是落在主显示器，
    /// 接了两块屏幕时，人可能正看着另一块，第一时间看不到（测试用户反馈过设置向导和随后的系统授权框）
    func centerOnScreenUnderMouse() {
        guard let vf = NSScreen.underMouse?.visibleFrame else { center(); return }
        let s = frame.size
        // 和 center() 一样略偏上：上下的空白按 4:6 分；放不下时贴着顶边
        let y = s.height <= vf.height ? vf.minY + (vf.height - s.height) * 0.6 : vf.maxY - s.height
        setFrameOrigin(NSPoint(x: (vf.midX - s.width / 2).rounded(), y: y.rounded()))
    }
}
