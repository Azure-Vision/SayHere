import AppKit

/// 打字提醒：在别的 App 的输入框里连续打了一段字，就在小胶囊上轻轻提示一句“试试按住 fn 说”，带“不再提醒”。
/// - 只数按键次数，不记按了什么键、打了什么字
/// - 密码框里不数：开了“安全输入”的密码框系统根本不把按键发给我们；没开的（有些网页、Electron、Java 的密码框）
///   靠辅助功能认出来（角色或子角色是 AXSecureTextField，或者带 AXProtectedContent）。这个查询要跨进程，
///   放在后台做：每一段打字开始时查一次，之后每数 10 下复查一次，真要提示前再查一次；按 Tab、回车（焦点会换）就重新算一段
/// - 关掉开关时把全局按键监听也撤掉，重新打开再装上
/// - 频率很克制：连续打够 40 下（中间停顿不超过 3 秒）才算“在打字”；最多每 3 小时一次、每天两次；
///   刚说过话（20 分钟内）、正在录、向导开着时不提示；终端、写代码的编辑器、密码管理器里不提示
/// - 设置 → 快捷键与录制 里可以关；提示上点“不再提醒”也是关掉这个开关
/// 需要辅助功能权限（全局按键监听）；没有权限时什么也收不到，也就不会提示
@MainActor
final class TypingNudge {
    static let shared = TypingNudge()

    /// 开关（默认开）。关掉时连全局按键监听一起撤掉
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "typingNudge") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "typingNudge")
            shared.updateMonitor()
        }
    }

    /// 正在录 / 处理（AppDelegate 设）：这时不提示
    var isBusy: () -> Bool = { false }

    static let burstKeys = 40           // 连续打多少下算“在打字”
    static let maxGap: Double = 3       // 两下之间停顿超过这么久，重新数
    static let minInterval: Double = 3 * 3600
    static let maxPerDay = 2
    static let quietAfterDictation: Double = 20 * 60

    /// 不提示的 App：终端、写代码的编辑器（打的是代码）、密码管理器
    static let skipApps: Set<String> = Clipboard.terminalApps.union([
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",   // Cursor
        "com.exafunction.windsurf", "dev.zed.Zed", "com.sublimetext.4", "com.panic.Nova", "com.vscodium",
        "com.1password.1password", "com.agilebits.onepassword7", "com.apple.Passwords", "com.bitwarden.desktop",
    ])

    private var monitor: Any?
    private var started = false
    private var burstApp: pid_t = 0
    private var lastKey = Date.distantPast
    private var count = 0
    private var burst = 0               // 第几段打字（后台查回来时用来对上是哪一段）
    private var burstSecure = false     // 这一段是在密码框里打的：不数

    /// AppDelegate 启动时叫一次；开关开着才装上监听
    func start() {
        started = true
        updateMonitor()
    }

    /// 开关开着就装上全局按键监听，关着就撤掉
    func updateMonitor() {
        guard started else { return }
        if Self.enabled, monitor == nil {
            // 全局按键监听只在别的 App 在前面时收到事件（我们自己的窗口里打字不会进来）
            monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
                let typed = Self.isTyping(e), switchesFocus = Self.switchesFocus(e)
                MainActor.assumeIsolated {
                    if switchesFocus { self?.newBurst() } else if typed { self?.keyTyped() }
                }
            }
        } else if !Self.enabled, let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
            count = 0
        }
    }

    /// Tab、回车：焦点多半会换（比如从用户名跳到密码），下一下重新算一段（重新查是不是密码框）
    nonisolated private static func switchesFocus(_ e: NSEvent) -> Bool {
        e.keyCode == 48 || e.keyCode == 36 || e.keyCode == 76   // Tab、回车、小键盘回车
    }

    /// 能打出字的键才算：字母、数字、标点、空格；带 ⌘ ⌃ ⌥ 的是快捷键，删除、回车、方向键这些不算
    nonisolated private static func isTyping(_ e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let s = e.charactersIgnoringModifiers?.unicodeScalars.first else { return false }
        if CharacterSet.controlCharacters.contains(s) { return false }        // 回车、Tab、删除、Esc
        if (0xF700...0xF8FF).contains(s.value) { return false }               // 方向键、功能键
        return true
    }

    private func newBurst() {
        burstApp = 0
        count = 0
    }

    private func keyTyped() {
        guard Self.enabled else { count = 0; return }
        let now = Date()
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if pid != burstApp || now.timeIntervalSince(lastKey) > Self.maxGap {
            burstApp = pid; count = 0; burst += 1; burstSecure = false
            checkSecure()   // 新的一段：后台查焦点是不是密码框
        }
        lastKey = now
        guard !burstSecure else { return }   // 密码框里不数
        count += 1
        if count % 10 == 0 { checkSecure() }   // 每 10 下复查一次（焦点可能已经挪进密码框）
        guard count >= Self.burstKeys else { return }
        count = 0   // 这一段数完了，不管提不提示都重新数
        guard shouldShow(now: now) else { return }
        // 最后两项要跨进程问辅助功能：放后台问，问完回主线程再提示
        let id = burst
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = !Self.focusIsSecure() && AX.focusedTextInput()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if ok, id == self.burst, self.shouldShow(now: now) { self.show(now: now) } }
            }
        }
    }

    /// 后台查焦点是不是密码框；查回来时还是同一段，就把这一段标成“在密码框里”、不再数
    private func checkSecure() {
        let id = burst
        DispatchQueue.global(qos: .userInitiated).async {
            let secure = Self.focusIsSecure()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard secure, id == self.burst else { return }
                    self.burstSecure = true
                    self.count = 0
                }
            }
        }
    }

    /// 焦点是不是密码框：角色或子角色是 AXSecureTextField，或者带 AXProtectedContent。
    /// 跨进程的查询（最多等 0.25 秒），只在后台线程调用
    nonisolated static func focusIsSecure() -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return false }
        let el = v as! AXUIElement
        func value(_ name: String) -> CFTypeRef? {
            var r: CFTypeRef?
            return AXUIElementCopyAttributeValue(el, name as CFString, &r) == .success ? r : nil
        }
        let secure = kAXSecureTextFieldSubrole as String
        if value(kAXRoleAttribute) as? String == secure || value(kAXSubroleAttribute) as? String == secure { return true }
        return (value(Obf.s("Gv5BgwW1Wukt0myeGSLmQiXC")) as? Bool) == true  // AXProtectedContent
    }

    /// 便宜的条件（不跨进程）：都满足了才去后台问辅助功能
    private func shouldShow(now: Date) -> Bool {
        let d = UserDefaults.standard
        guard Onboarding.done, !Onboarding.shared.isShowing, !isBusy() else { return false }
        guard !TestBuild.yieldKeys else { return false }   // 测试版：正式版开着时 fn 归它，不在这里提示按 fn
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !Self.skipApps.contains(front.bundleIdentifier ?? "") else { return false }
        if let last = d.object(forKey: "typingNudgeLast") as? Date, now.timeIntervalSince(last) < Self.minInterval { return false }
        if d.string(forKey: "typingNudgeDay") == Self.day(now), d.integer(forKey: "typingNudgeCount") >= Self.maxPerDay { return false }
        if let said = History.shared.usage.map(\.date).max(), now.timeIntervalSince(said) < Self.quietAfterDictation { return false }
        return true
    }

    private func show(now: Date) {
        let d = UserDefaults.standard
        d.set(now, forKey: "typingNudgeLast")
        let day = Self.day(now)
        d.set(d.string(forKey: "typingNudgeDay") == day ? d.integer(forKey: "typingNudgeCount") + 1 : 1, forKey: "typingNudgeCount")
        d.set(day, forKey: "typingNudgeDay")
        PillController.shared.notice(L.t("nudge.typing", Shortcuts.talk.display), tag: Self.noticeTag,
                                     action: L.t("nudge.never"), done: L.t("nudge.off"), icon: "mic.fill", seconds: 7) {
            Self.enabled = false
        }
    }

    private static let noticeTag = 0x7E1D
    private static func day(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }
}
