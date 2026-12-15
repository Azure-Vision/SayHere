import AppKit

/// 启动时的两件事（来自测试用户的反馈）：
/// 1. 直接在安装盘（DMG）里双击打开：macOS 会把 App 放到一个临时的隔离路径（App Translocation）里运行，
///    录屏权限要求重开 App 时从那里重开不稳定，自动更新也换不了它。所以先提示“移到应用程序文件夹”，
///    点了就拷过去、从那里重新打开、推出安装盘（和 LetsMove 等常见做法一样）。
/// 2. 只允许开一个：盘里的一份和“应用程序”里的一份路径不同，系统会当成两个 App 都开起来，顶栏出现两个图标。
///    已经有一个在运行时，把它的主窗口叫出来，自己退出；例外：自己在“应用程序”里、另一个是从安装盘跑的，就关掉那个。
@MainActor
enum AppInstall {
    /// 设置向导“重新打开”时带上：旧的那个马上会退出，不算重复
    static let relaunchArgument = "--relaunch"
    /// 从安装盘移过来后带上：新的这个打开后把安装盘推出
    static let ejectArgument = "--eject"
    /// 第二个实例让已经在运行的那个把主窗口叫出来（同一路径的两个实例，靠“再打开一次”分不清是谁）
    static let showMainNotification = Notification.Name("here.say.mac.showMain")

    /// 返回 true：这个进程不该继续运行（已经交给别的实例，或者已经移到应用程序文件夹并重新打开）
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

    // MARK: - 在哪里运行

    private static var bundleURL: URL { Bundle.main.bundleURL }

    /// 从安装盘里直接运行（或者被 macOS 放进了隔离路径）
    static var isRunningFromDiskImage: Bool { isDiskImagePath(bundleURL.path) }

    private static func isDiskImagePath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/")
    }

    /// 被隔离运行时，原来在安装盘上的路径（系统私有接口 SecTranslocateCreateOriginalPathForURL，LetsMove 也是这么取的）
    private static var originalBundleURL: URL {
        guard bundleURL.path.contains("/AppTranslocation/"),
              let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let sym = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return bundleURL }
        typealias Fn = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(bundleURL as CFURL, nil)?.takeRetainedValue() as URL? ?? bundleURL
    }

    // MARK: - 移到应用程序文件夹

    /// 问用户要不要移过去；移好并从新位置打开了返回 true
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
            // 应用程序文件夹里已经有一份（旧版本）：在运行就先关掉，再挪进废纸篓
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
            return false   // 移不过去：先在原地用
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        // 推出安装盘：原路径在 /Volumes/<盘名>/ 下时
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

    /// 另一个实例的版本号（CFBundleVersion）比自己的小
    private static func isOlder(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL, let other = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let mine = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let o = Int(other), let m = Int(mine) else { return false }
        return o < m
    }

    // MARK: - 只开一个

    /// 已经有一个在运行：叫出它的主窗口，返回 true（这个退出）。另一个是从安装盘跑的、自己在应用程序文件夹里：关掉那个，返回 false
    private static func handOffToRunningInstance() -> Bool {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0 != .current && $0.bundleURL != nil }
        guard !others.isEmpty else { return false }
        // 关掉另一个、自己留下：自己在应用程序文件夹而另一个是从安装盘跑的，或者另一个是旧版本
        // （旧版本不认得下面那个“叫出主窗口”的通知，交给它的话什么都不会发生）
        if (!isRunningFromDiskImage && others.allSatisfy({ isDiskImagePath($0.bundleURL!.path) }))
            || others.allSatisfy({ isOlder($0) }) {
            others.forEach { $0.terminate() }
            return false
        }
        // 让正在运行的那个把主窗口叫出来（它在 AppDelegate 里监听这个通知），自己退出
        DistributedNotificationCenter.default().postNotificationName(showMainNotification, object: nil, userInfo: nil, deliverImmediately: true)
        (others.first(where: { !isDiskImagePath($0.bundleURL!.path) }) ?? others[0]).activate()
        DispatchQueue.main.async { NSApp.terminate(nil) }
        return true
    }
}
