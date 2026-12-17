import AppKit
import ServiceManagement
import SwiftUI

/// Main window: Home (history, stats), Insights, Dictionary, the various settings.
/// - How it opens: "Open Say Here…" or "Settings…" in the right-click menu; opening Say Here again
///   from Finder / Spotlight (while the app is running); clicking the Dock icon.
/// - Dock: while the window is open, the app shows in the Dock with a standard menu bar (⌘C /
///   ⌘V / ⌘W just work); closing the window goes back to just the menu bar icon;
///   Settings can switch this to always showing the Dock icon.
/// - Settings and the right-click menu share the same values (the same keys in
///   UserDefaults): a change on either side shows up on the other right away.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    static let shared = MainWindow()
    let nav = MainNav()
    private var window: NSWindow?

    /// A setting changed (in the main window or the right-click menu): AppDelegate then
    /// refreshes the menu bar icon, the bottom pill and the mouse hints during recording
    static let settingsChanged = Notification.Name("SayHereSettingsChanged")

    static var dockAlways: Bool {
        get { UserDefaults.standard.bool(forKey: "dockIconAlways") }
        set { UserDefaults.standard.set(newValue, forKey: "dockIconAlways"); shared.applyDockPolicy() }
    }

    /// Appearance: system (follow the system, default) / light / dark. Affects only the main window
    static var appearance: String {
        get { UserDefaults.standard.string(forKey: "appearance") ?? "system" }
        set { UserDefaults.standard.set(newValue, forKey: "appearance"); shared.window?.appearance = shared.nsAppearance }
    }

    /// Called once at launch: switch to a regular app when the Dock icon should always show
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
        HealthMonitor.shared.start()   // Permissions, shortcut conflicts: checked periodically in the background while the window is open
        Prefs.refreshLaunchAtLogin()   // Ask for the login item status again in the background (the settings page only reads the cache)
        // Don't let the search field grab input focus on open (otherwise stray keystrokes end up in it)
        DispatchQueue.main.async { [weak self] in
            if let w = self?.window, w.firstResponder is NSTextView { w.makeFirstResponder(nil) }
        }
    }

    var isVisible: Bool { window?.isVisible == true }
    /// Actually visible: not closed, not minimized, not fully covered by other windows, on the current desktop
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
        // No title bar safe area: the root view fills everything anyway (ignoresSafeArea); this just
        // keeps the scroll views inside from extending up under the title bar on their own
        // (if they do, macOS 26 adds a scroll edge effect, which is expensive while scrolling; see MP.titlebarClearance)
        host.safeAreaRegions = []
        w.contentView = host
        w.centerOnScreenUnderMouse()   // First open: open on the screen the user is on (a remembered position is restored by the next line)
        w.setFrameAutosaveName("SayHereMain")
        return w
    }

    func windowWillClose(_ notification: Notification) {
        HealthMonitor.shared.stop()
        guard !Self.dockAlways else { return }
        // Window closed: back to just the menu bar icon (not in the Dock or ⌘Tab), and hand the foreground back to other apps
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

    // MARK: Menu bar (shown while the window is in front)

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
        // Quit: same as the right-click menu; a running recording is stopped and saved first, then the app quits
        add(app, L.t("menu.quit"), Selector(("quit")), "q", target: NSApp.delegate)
        // Edit
        let edit = NSMenu(title: L.t("main.menu.edit"))
        add(edit, L.t("main.menu.undo"), Selector(("undo:")), "z")
        add(edit, L.t("main.menu.redo"), Selector(("redo:")), "z", mods: [.command, .shift])
        edit.addItem(.separator())
        add(edit, L.t("main.menu.cut"), #selector(NSText.cut(_:)), "x")
        add(edit, L.t("main.menu.copy"), #selector(NSText.copy(_:)), "c")
        add(edit, L.t("main.menu.paste"), #selector(NSText.paste(_:)), "v")
        add(edit, L.t("main.menu.selectAll"), #selector(NSText.selectAll(_:)), "a")
        // Window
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

    /// UI language changed: rebuild the menu bar
    func refreshMenu() {
        if NSApp.activationPolicy() == .regular { NSApp.mainMenu = mainMenu() }
    }

    @objc private func openAbout() { show(.about) }
    @objc private func openSettings() { show(.general) }
}

/// Main window: clicking anywhere outside a text field takes focus away from it and
/// hides the cursor (the system doesn't by default); Esc does the same
final class MainNSWindow: NSWindow {
    // With an "Edit" menu in the menu bar, ⌘C / ⌘V already work; just in case (e.g. the
    // menu isn't built yet), also forward them to the text field directly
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
            if x is NSText || x is NSTextField || x is FieldClickView { return true }   // FieldClickView: the padding area of a text field (Fields.swift)
            v = x.superview
        }
        return false
    }
}

// MARK: - Pages

enum MainPage: String, CaseIterable, Identifiable {
    case home, insights, style, dictionary, upgrade
    case account, general, recording, transcription, pointer, permissions, privacy, about, simulator
    var id: String { rawValue }

    static var settings: [MainPage] {
        // Data and Privacy: the privacy settings and the former
        // "Storage" merged into one page, in the former "Storage" spot (second to last)
        (Features.account ? [.account] : []) + [.general, .recording, .transcription, .pointer, .permissions, .privacy, .about]
            + (Features.account && Features.planSimulator ? [.simulator] : [])   // Plan simulation: only for admin accounts or the test build
    }

    var title: String { L.t("main.page." + rawValue) }

    /// Icons for the sidebar and the settings pages (Icons.swift, our own set)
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
    /// "Settings" in the sidebar returns to the page viewed last
    private(set) var lastSettings: MainPage = .general
    /// Which item at the bottom to expand when going to the upgrade page (Account
    /// page "Verify Again" → "edu"); taken when the upgrade page opens
    var openDeal: String?
}

// MARK: - Reading and writing settings

/// Settings all live in UserDefaults (static properties in each module). The main window reads and writes them through here:
/// after a write, AppDelegate is notified to refresh; when UserDefaults changes
/// (e.g. changed in the right-click menu), the main window redraws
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
        // The dictionary isn't in UserDefaults anymore (stored encrypted, see VocabularyStore): it posts its own
        // notifications, e.g. so the dictionary page updates when a word is learned automatically
        vocabObserver = NotificationCenter.default.addObserver(forName: Vocabulary.changed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Prefs.shared.objectWillChange.send() }
        }
        Vocabulary.preload()   // Read once in the background first (keychain, decryption); after that, reads on the main thread all come from memory
    }

    /// UserDefaults posts a notification when anything changes (including the system saving the window position while it's dragged or resized):
    /// only redraw the main window when one of our own settings really changed, otherwise it would keep redrawing while the window is dragged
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

    /// Settings shown in the main window that the right-click menu may also change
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

    /// Make a Binding that reads and writes a setting; after a write, notify the menu bar icon etc. to refresh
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

    // MARK: Other settings

    /// The sound when a recording finishes (on by default)
    static var finishSound: Bool {
        get { UserDefaults.standard.object(forKey: "finishSound") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "finishSound") }
    }

    /// Launch at login (the system's "Login Items"; only reliable when the app is in /Applications).
    /// Reading the status means asking the system across processes (SMAppService.status, about 26ms each
    /// time): it used to ask every time, and Settings → General stuttered on every redraw.
    /// Now it's kept in memory: asked once on first use, once when the switch changes, and once more in the
    /// background when the main window appears (the user may have changed it in System Settings)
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

    /// Ask for the login item status again in the background, and redraw the main window if it changed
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
    /// The screen the cursor is on (with several screens, most likely the one being looked at)
    static var underMouse: NSScreen? {
        let m = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(m, $0.frame, false) } ?? main
    }
}

extension NSWindow {
    /// Put it in the middle of the screen the cursor is on. `center()` uses the screen the new window
    /// is on; a new window starts at (0,0), so it always lands on the main display,
    /// and with two screens connected the user may be looking at the other one and not see it at first (test
    /// users reported this for the setup guide and the system permission prompts after it)
    func centerOnScreenUnderMouse() {
        guard let vf = NSScreen.underMouse?.visibleFrame else { center(); return }
        let s = frame.size
        // Slightly above center, like center(): the space above and below is split 4:6; if it doesn't fit, align with the top edge
        let y = s.height <= vf.height ? vf.minY + (vf.height - s.height) * 0.6 : vf.maxY - s.height
        setFrameOrigin(NSPoint(x: (vf.midX - s.width / 2).rounded(), y: y.rounded()))
    }
}
