import AppKit

/// Two things at launch (from test users' feedback):
/// 1. Opened straight from the installer disk (DMG): macOS runs the app from a temporary isolated path (App Translocation),
///    relaunching from there when Screen Recording permission asks for a restart is unreliable, and auto-update can't replace it. So first
///    offer "Move to Applications"; on click, copy it over, reopen from there and eject the disk (the common approach, e.g. LetsMove).
/// 2. Only one instance: the copy on the disk and the one in "Applications" have different paths,
///    so the system opens both as two apps and two icons show in the menu bar.
///    If one is already running, bring up its main window and quit.
///    Exception: if this one is in "Applications" and the other runs from the disk, quit that one.
@MainActor
enum AppInstall {
    /// Passed by the setup assistant's "Reopen": the old instance is about to quit, so it doesn't count as a duplicate
    static let relaunchArgument = "--relaunch"
    /// Passed after moving from the disk image: the new instance ejects the disk once it's open
    static let ejectArgument = "--eject"
    /// A second instance asks the running one to bring up its main window (with two instances at the same path, "open again" can't tell which is which)
    static let showMainNotification = Notification.Name("here.say.mac.showMain")

    /// Returns true: this process shouldn't keep running (handed off to another instance, or moved to Applications and reopened)
    static func handleLaunch() -> Bool {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: ejectArgument), i + 1 < args.count {
            let volume = args[i + 1]
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { eject(volume) }
        }
        if isRunningFromDiskImage, offerMoveToApplications() { return true }
        if !args.contains(relaunchArgument), handOffToRunningInstance() { return true }
        return false
    }

    // MARK: - Where it runs

    private static var bundleURL: URL { Bundle.main.bundleURL }

    /// Running straight from the disk image (or placed in an isolated path by macOS)
    static var isRunningFromDiskImage: Bool { isDiskImagePath(bundleURL.path) }

    private static func isDiskImagePath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/")
    }

    /// When translocated, the original path on the disk image (private API SecTranslocateCreateOriginalPathForURL; LetsMove gets it the same way)
    private static var originalBundleURL: URL {
        guard bundleURL.path.contains("/AppTranslocation/"),
              let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let sym = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return bundleURL }
        typealias Fn = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(bundleURL as CFURL, nil)?.takeRetainedValue() as URL? ?? bundleURL
    }

    // MARK: - Move to Applications

    /// Ask the user whether to move it; returns true once moved and reopened from the new location
    private static func offerMoveToApplications() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = L.t("install.move.title")
        a.informativeText = L.t("install.move.body")
        a.addButton(withTitle: L.t("install.move.button"))
        a.addButton(withTitle: L.t("install.move.quit"))
        guard a.runModal() == .alertFirstButtonReturn else {
            NSApp.terminate(nil)
            return true
        }
        let source = originalBundleURL
        let dest = URL(fileURLWithPath: "/Applications").appendingPathComponent(bundleURL.lastPathComponent)
        do {
            // Applications already has a copy (an older version): quit it if it's running, then move it to the Trash
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            where app != .current && app.bundleURL?.standardizedFileURL == dest.standardizedFileURL {
                app.terminate()
            }
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.trashItem(at: dest, resultingItemURL: nil)
            }
            try FileManager.default.copyItem(at: source, to: dest)
        } catch {
            let e = NSAlert()
            e.messageText = L.t("install.move.failed")
            e.informativeText = error.localizedDescription
            e.runModal()
            return false   // Can't move it: keep using it where it is
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        // Eject the disk image: when the original path is under /Volumes/<disk name>/
        let parts = source.path.split(separator: "/")
        if source.path.hasPrefix("/Volumes/"), parts.count >= 2 {
            cfg.arguments = [relaunchArgument, ejectArgument, "/Volumes/" + parts[1]]
        } else {
            cfg.arguments = [relaunchArgument]
        }
        NSWorkspace.shared.openApplication(at: dest, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        return true
    }

    private static func eject(_ volume: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["detach", volume, "-quiet"]
        try? p.run()
    }

    /// The other instance's version number (CFBundleVersion) is lower than ours
    private static func isOlder(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL, let other = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let mine = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let o = Int(other), let m = Int(mine) else { return false }
        return o < m
    }

    // MARK: - Single instance

    /// One is already running: bring up its main window and return true (this one quits). If the other runs from the disk image and this one is in
    /// Applications: quit that one and return false
    private static func handOffToRunningInstance() -> Bool {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0 != .current && $0.bundleURL != nil }
        guard !others.isEmpty else { return false }
        // Quit the other one and stay: this one is in Applications and the other runs from the disk image, or the other is an older version
        // (an older version doesn't know the "show main window" notification below, so handing off to it would do nothing)
        if (!isRunningFromDiskImage && others.allSatisfy({ isDiskImagePath($0.bundleURL!.path) }))
            || others.allSatisfy({ isOlder($0) }) {
            others.forEach { $0.terminate() }
            return false
        }
        // Ask the running instance to bring up its main window (it listens for this notification in AppDelegate), then quit
        DistributedNotificationCenter.default().postNotificationName(showMainNotification, object: nil, userInfo: nil, deliverImmediately: true)
        (others.first(where: { !isDiskImagePath($0.bundleURL!.path) }) ?? others[0]).activate()
        DispatchQueue.main.async { NSApp.terminate(nil) }
        return true
    }
}
