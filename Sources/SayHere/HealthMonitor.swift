import AppKit
import AVFoundation

/// Data for "issues to fix" in the main window: permissions, whether the three shortcuts clash with the system / other apps, whether ⌃⌥V registered.
/// Some of these checks ask the system across processes (about 10ms per permission check, about 13ms for system shortcuts); they used to be computed
/// synchronously in the UI every 2 seconds, making the main thread stutter (Home felt "laggy"). Now:
/// - computed on a background queue, results sent back to the main thread; the UI only reads the results;
/// - checked every 5 seconds only while the main window is visible; checked right away on switching back to the app, an app launching / quitting,
///   or shortcuts or settings changing.
@MainActor
final class HealthMonitor: ObservableObject {
    static let shared = HealthMonitor()

    struct Report: Equatable {
        var mic = true
        var screen = true
        var ax = true
        var talkConflict: String?
        var talkConflictApp: String?   // the known app talkConflict refers to (Shortcut.conflictingAppName); nil for system shortcut conflicts
        var fnTaker: String?           // name of the app that wins fn over us (FnKey.taker)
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
    private var appsDirty = false   // an app launched / quit: don't use the running-apps cache on the next check

    /// Called when the main window opens
    func start() {
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated {
                // Don't check while the window is covered, minimized, or on another desktop
                guard MainWindow.shared.isOnScreen else { return }
                HealthMonitor.shared.refresh()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let ws = NSWorkspace.shared.notificationCenter, nc = NotificationCenter.default
        let refresh: (Notification) -> Void = { _ in MainActor.assumeIsolated { HealthMonitor.shared.refresh() } }
        // An app launched / quit: look at running apps again (skip the 5-second cache: right after clicking "Quit X" on a conflict notice,
        // the notice should disappear at once)
        let appsChanged: (Notification) -> Void = { _ in MainActor.assumeIsolated { HealthMonitor.shared.refresh(appsChanged: true) } }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append((ws, ws.addObserver(forName: name, object: nil, queue: .main, using: appsChanged)))
        }
        for name in [NSApplication.didBecomeActiveNotification, Shortcuts.changed, MainWindow.settingsChanged] {
            observers.append((nc, nc.addObserver(forName: name, object: nil, queue: .main, using: refresh)))
        }
    }

    /// Called when the main window closes
    func stop() {
        timer?.invalidate()
        timer = nil
        for (center, o) in observers { center.removeObserver(o) }
        observers = []
    }

    /// Check everything again (computed in the background, results on the main thread); if asked again while computing, run once more when done
    func refresh(appsChanged: Bool = false) {
        if appsChanged { appsDirty = true }
        guard !inFlight else { again = true; return }
        inFlight = true
        // Read settings on the main thread before handing off to the background (their caches are only changed on the main thread)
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
                // conflictDescription is only called on this queue (its own cache isn't locked)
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

/// Microphone list (about 28ms to fetch): fetched and cached in the background, refreshed when devices are plugged or unplugged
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
