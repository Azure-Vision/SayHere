import CoreGraphics

/// 屏幕上的普通应用窗口（CGWindowList，layer 0，从前到后）。
/// 浮在普通窗口之上的（layer 不是 0）不算：菜单栏、Dock、别的 App 的浮窗，还有我们自己的提示层——录制时盖住整块屏幕的
/// 激光笔、点击标记（.screenSaver）、底部胶囊和结果卡片（再高一层）、分享提示（.statusBar）、向导和降级提示的小卡片（.floating）。
/// Say Here 自己的主窗口、设置、向导是普通窗口，照算：用户可能正指着它说话。和录屏的规则一样（ScreenRecorder：自己的窗口只录 layer 0 的，
/// 浮在上面的不录，截图里看到的是它下面的东西）。
/// 读窗口标题需要“屏幕录制”权限（本来就有）。
enum Windows {
    struct Info {
        var pid: pid_t
        var id: Int                 // 窗口编号（kCGWindowNumber）：窗口关掉之前不变
        var layer = normalLayer     // 窗口层级（kCGWindowLayer）
        var app: String?
        var title: String?
        var bounds: CGRect
    }

    /// 普通窗口的层级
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

    /// 辅助进程归到主 App：“Lark Helper” → “Lark”，“Google Chrome Helper (Renderer)” → “Google Chrome”
    static func appName(_ owner: String) -> String {
        let s = owner.replacingOccurrences(of: #"\s+Helper(\s*\(.*\))?$"#, with: "", options: .regularExpression)
        return s.isEmpty ? owner : s
    }

    /// 某一点上最前面的普通窗口，谁的都算（包括 Say Here 自己的主窗口、设置）。
    /// 以前给辅助功能找元素时跳过了 Say Here 的所有窗口，指着自己的设置页，读到的是后面 Chrome 网页里的元素（见 AX.element(at:)）
    static func topmost(at p: CGPoint) -> Info? {
        topmost(at: p, in: onScreen())
    }

    /// 同上，窗口列表（从前到后）传进来：--window-check 用假的列表核对。列表里浮在上面的窗口（提示层、胶囊、菜单栏）跳过
    static func topmost(at p: CGPoint, in windows: [Info]) -> Info? {
        windows.first { $0.layer == normalLayer && $0.bounds.contains(p) }
    }

    /// 两个窗口位置、大小对得上（差不到 2 pt）：辅助功能读到的窗口框和窗口列表里的比
    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }

    /// 自检（--window-check）：光标下算哪个窗口（topmost(at:in:)），命中了我们自己的元素算不算（AX.acceptsOwnHit）。
    /// 假的窗口列表，不碰任何 App
    static func selfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        let own: pid_t = 100, chrome: pid_t = 200, menuBar: pid_t = 300
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // 从前到后：我们的胶囊（.screenSaver + 1）、提示层（.screenSaver，盖住整块屏幕）、菜单栏（layer 24）、
        // 我们的设置窗口（普通窗口）、后面的 Chrome（铺满屏幕）
        let pill = Info(pid: own, id: 11, layer: 1001, app: "Say Here", bounds: CGRect(x: 656, y: 900, width: 200, height: 50))
        let overlay = Info(pid: own, id: 10, layer: 1000, app: "Say Here", bounds: screen)
        let bar = Info(pid: menuBar, id: 30, layer: 24, app: "Window Server", bounds: CGRect(x: 0, y: 0, width: 1512, height: 33))
        let settings = Info(pid: own, id: 12, app: "Say Here", title: "Settings", bounds: CGRect(x: 300, y: 200, width: 800, height: 560))
        let browser = Info(pid: chrome, id: 20, app: "Google Chrome", title: "Dashboard", bounds: CGRect(x: 0, y: 33, width: 1512, height: 949))
        let list = [pill, overlay, bar, settings, browser]
        func hit(_ x: CGFloat, _ y: CGFloat, _ l: [Info] = list) -> Int { topmost(at: CGPoint(x: x, y: y), in: l)?.id ?? 0 }

        // 用户反馈：指着 Say Here 的设置页，写成了后面 Chrome 网页里的标题
        check("指着自己的设置窗口：是设置窗口，不跳到后面的 Chrome", hit(500, 400), 12)
        check("设置窗口外面：后面的 Chrome", hit(100, 400), 20)
        check("提示层盖着也一样（它不是普通窗口）", hit(700, 300, [overlay, settings, browser]), 12)
        check("胶囊下面是 Chrome：算 Chrome", hit(700, 920), 20)
        check("菜单栏那里（只有浮着的窗口）：没有", hit(500, 10, [pill, overlay, bar]), 0)
        check("菜单栏下面还有普通窗口（全屏的 Chrome）：跳过菜单栏", hit(500, 10, [bar, Info(pid: chrome, id: 21, app: "Google Chrome", bounds: screen)]), 21)
        check("Chrome 盖在设置窗口前面：算 Chrome", hit(500, 400, [overlay, browser, settings]), 20)

        // 命中了我们自己的元素：光标下最前面的普通窗口是我们的、元素也在那个窗口里才算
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
