import CoreGraphics

/// Ordinary app windows on screen (CGWindowList, layer 0, front to back).
/// Windows floating above ordinary ones (layer not 0) don't count: the menu bar, the Dock, other apps' floating panels, and our own
/// overlays: the laser pointer and click markers covering the whole screen while recording (.screenSaver), the bottom pill and the
/// result card (one level higher), the share notice (.statusBar), and the small cards of onboarding and the downgrade notice (.floating).
/// Say Here's own main window, settings and onboarding are ordinary windows and do count: the user may be pointing at them while
/// talking. Same rule as screen recording (ScreenRecorder: of our own windows only layer 0 ones are recorded, floating ones aren't, so
/// screenshots show what's beneath them).
/// Reading window titles needs the Screen Recording permission (which the app already has).
enum Windows {
    struct Info {
        var pid: pid_t
        var id: Int                 // window number (kCGWindowNumber): stable until the window closes
        var layer = normalLayer     // window layer (kCGWindowLayer)
        var app: String?
        var title: String?
        var bounds: CGRect
    }

    /// The layer of ordinary windows
    static let normalLayer = 0

    static func onScreen() -> [Info] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == normalLayer,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let bd = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bd as CFDictionary) else { return nil }
            let title = (w[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Info(pid: pid, id: w[kCGWindowNumber as String] as? Int ?? 0, layer: layer,
                        app: (w[kCGWindowOwnerName as String] as? String).map(appName), title: title, bounds: rect)
        }
    }

    /// Helper processes map to their main app: "Lark Helper" → "Lark", "Google Chrome Helper (Renderer)" → "Google Chrome"
    static func appName(_ owner: String) -> String {
        let s = owner.replacingOccurrences(of: #"\s+Helper(\s*\(.*\))?$"#, with: "", options: .regularExpression)
        return s.isEmpty ? owner : s
    }

    /// The frontmost ordinary window at a point, whoever owns it (including Say Here's own main window and settings).
    /// Finding accessibility elements used to skip all of Say Here's windows, so pointing at our own settings page read elements from the
    /// Chrome page behind it (see AX.element(at:))
    static func topmost(at p: CGPoint) -> Info? {
        topmost(at: p, in: onScreen())
    }

    /// Same, with the window list (front to back) passed in: --window-check verifies it with a fake list. Floating windows in the list
    /// (overlays, the pill, the menu bar) are skipped
    static func topmost(at p: CGPoint, in windows: [Info]) -> Info? {
        windows.first { $0.layer == normalLayer && $0.bounds.contains(p) }
    }

    /// Two windows match in position and size (within 2 pt): compares the window frame from accessibility with the one in the window list
    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }

    /// Self-check (--window-check): which window is under the cursor (topmost(at:in:)), and whether a hit on our own element counts
    /// (AX.acceptsOwnHit). Uses a fake window list and touches no app
    static func selfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        let own: pid_t = 100, chrome: pid_t = 200, menuBar: pid_t = 300
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // Front to back: our pill (.screenSaver + 1), the overlay (.screenSaver, covering the whole screen), the menu bar (layer 24),
        // our settings window (an ordinary window), Chrome behind it (filling the screen)
        let pill = Info(pid: own, id: 11, layer: 1001, app: "Say Here", bounds: CGRect(x: 656, y: 900, width: 200, height: 50))
        let overlay = Info(pid: own, id: 10, layer: 1000, app: "Say Here", bounds: screen)
        let bar = Info(pid: menuBar, id: 30, layer: 24, app: "Window Server", bounds: CGRect(x: 0, y: 0, width: 1512, height: 33))
        let settings = Info(pid: own, id: 12, app: "Say Here", title: "Settings", bounds: CGRect(x: 300, y: 200, width: 800, height: 560))
        let browser = Info(pid: chrome, id: 20, app: "Google Chrome", title: "Dashboard", bounds: CGRect(x: 0, y: 33, width: 1512, height: 949))
        let list = [pill, overlay, bar, settings, browser]
        func hit(_ x: CGFloat, _ y: CGFloat, _ l: [Info] = list) -> Int { topmost(at: CGPoint(x: x, y: y), in: l)?.id ?? 0 }

        // User feedback: pointing at Say Here's settings page wrote down the title of the Chrome page behind it
        check("指着自己的设置窗口：是设置窗口，不跳到后面的 Chrome", hit(500, 400), 12)
        check("设置窗口外面：后面的 Chrome", hit(100, 400), 20)
        check("提示层盖着也一样（它不是普通窗口）", hit(700, 300, [overlay, settings, browser]), 12)
        check("胶囊下面是 Chrome：算 Chrome", hit(700, 920), 20)
        check("菜单栏那里（只有浮着的窗口）：没有", hit(500, 10, [pill, overlay, bar]), 0)
        check("菜单栏下面还有普通窗口（全屏的 Chrome）：跳过菜单栏", hit(500, 10, [bar, Info(pid: chrome, id: 21, app: "Google Chrome", bounds: screen)]), 21)
        check("Chrome 盖在设置窗口前面：算 Chrome", hit(500, 400, [overlay, browser, settings]), 20)

        // A hit on our own element: counts only if the frontmost ordinary window under the cursor is ours and the element is in that window
        let top = topmost(at: CGPoint(x: 500, y: 400), in: list)
        check("自己的元素在设置窗口里：算", AX.acceptsOwnHit(elementWindow: settings.bounds.offsetBy(dx: 1, dy: -1), top: top, own: own), true)
        check("读不到元素在哪个窗口：窗口列表说是我们的，算", AX.acceptsOwnHit(elementWindow: nil, top: top, own: own), true)
        check("自己的元素在提示层里（盖住整块屏幕）：不算", AX.acceptsOwnHit(elementWindow: screen, top: top, own: own), false)
        check("自己的元素在胶囊里：不算", AX.acceptsOwnHit(elementWindow: pill.bounds, top: top, own: own), false)
        let behind = topmost(at: CGPoint(x: 100, y: 400), in: list)
        check("这一点上最前面是 Chrome，却命中了我们的（提示层）：不算", AX.acceptsOwnHit(elementWindow: screen, top: behind, own: own), false)
        check("这一点上没有普通窗口（菜单栏、桌面）：不算", AX.acceptsOwnHit(elementWindow: nil, top: nil, own: own), false)
        check("窗口框差 1 pt：对得上", sameFrame(CGRect(x: 300, y: 200, width: 800, height: 560), CGRect(x: 301, y: 199.5, width: 799, height: 561)), true)
        check("窗口框差 5 pt：对不上", sameFrame(CGRect(x: 300, y: 200, width: 800, height: 560), CGRect(x: 305, y: 200, width: 800, height: 560)), false)
        return ok
    }
}
