import AppKit
import Carbon
import Darwin

/// “按住说话”快捷键（默认 fn；主窗口 → 录制里可以换成右 ⌥ 这样的单个修饰键、⌃⌥ 这样几个修饰键一起，
/// 或者 ⌥Space 这样的组合键，见 Shortcuts.talk）：
/// - 按住说话，松开就结束；
/// - 按一下开始，一直录，再按一下结束。
/// 修饰键和别的键一起按（fn+方向键、右⌥+字母…）不算。看按键需要“辅助功能”权限；只看这个键的按下松开和“有没有别的键”，不记录按了什么键。
final class FnKey {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "fnHotkey") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "fnHotkey") }
    }

    /// 也用 fn 键录音的 App（正在运行的）：同时按住会两边一起录。别的 App 的设置我们改不了，只能提示用户
    /// 名单只有一份：Shortcut.knownAppShortcuts 里默认快捷键是 fn 的（以前这里另有一份，多一个默认并不用 fn 的 superwhisper）
    static var conflictingApp: String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return Shortcut.knownAppShortcuts.first { $0.shortcut == Shortcut.fn && !$0.bundleIDs.isDisjoint(with: running) }?.name
    }

    /// 系统设置里“按下 🌐 键时”的动作：不是“不执行任何操作”的话，按 fn 同时会切输入法 / 打开表情 / 开听写。
    /// 从没改过时系统里没有这一项，用的是系统默认：有两种以上输入法时切输入法，否则显示表情（以前没改过就当成没问题，漏提醒了）。
    /// 我们拦截 fn 也挡不住：用户在 macOS 26 上实测，拦着照样切输入法，所以有辅助功能权限时也要提醒
    static var systemFnAction: String? {
        let d = UserDefaults(suiteName: "com.apple.HIToolbox")
        let v = d?.object(forKey: "AppleFnUsageType") as? Int ?? (keyboardInputSourceCount > 1 ? 1 : 2)
        switch v {
        case 1: return L.t("fn.action.inputSource")
        case 2: return L.t("fn.action.emoji")
        case 3: return L.t("fn.action.dictation")
        default: return nil
        }
    }

    /// 用户点了“帮我改”：把“按下 🌐 键时”改成“不执行任何操作”（和在系统设置 › 键盘里选是同一项，存在用户自己的偏好里，不用管理员权限）。
    /// 我们替用户点一下。只在用户点按钮时改，不自动改
    static func setSystemFnDoNothing() {
        let domain = "com.apple.HIToolbox" as CFString
        CFPreferencesSetValue("AppleFnUsageType" as CFString, 0 as CFNumber, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesAppSynchronize(domain)
        DistributedNotificationCenter.default().postNotificationName(.init("com.apple.HIToolbox.AppleFnUsageTypeChanged"), object: nil,
                                                                      userInfo: nil, deliverImmediately: true)
    }

    /// 能选的键盘输入法有几种（系统默认的 🌐 键动作按这个定）
    private static var keyboardInputSourceCount: Int {
        let props = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                     kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        return (TISCreateInputSourceList(props, false)?.takeRetainedValue() as? [TISInputSource])?.count ?? 0
    }

    var onStart: () -> Void = {}
    var onStop: () -> Void = {}
    /// 每次单独按 fn（不是组合键）：按下时 (true, 0)，松开时 (false, 按了多久)。设置向导的 fn 练习用
    var onPress: ((_ down: Bool, _ held: Double) -> Void)?
    /// 为 true 时只报告按键、不开始 / 结束录制（设置向导里练习 fn 时）
    var practiceOnly: () -> Bool = { false }
    /// 是否已经在录制（包括正在启动）
    var isRecording: () -> Bool = { false }

    /// 按住超过这么久再松开 = 按住说话（松开结束）；更短 = 按一下（继续录，再按一下结束）
    let holdThreshold = 0.5
    /// 按下后等这么久没有别的键才开始录：fn+方向键这类组合键会在这段时间里先按下那个键
    let startDelay = 0.15

    private var monitors: [Any] = []
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var retryTimer: Timer?
    /// 隔一会儿看一眼有没有别的 App 的 fn 拦截排到我们前面（见 reassertIfOvertaken）
    private var priorityTimer: Timer?
    /// 最近一分钟里为了回到最前面重装了几次（对方也在抢时不陪它一直来回）
    private var reasserts: [Double] = []
    private var wakeObserver: Any?
    /// 我们的拦截收到了 fn 按下、还没松开（被排在前面的 App 吞掉的话我们收不到，见 checkMissedFn）
    private var fnSeenDown = false
    /// 抢不过 fn 之后，看用户按 fn 时我们是不是没收到（见 checkMissedFn）
    private var missTimer: Timer?
    /// 连着几次看到“fn 按着、我们没收到”（一次可能只是我们的拦截还没来得及处理，要连着两次才算）
    private var missStreak = 0
    private var fnUp = FnUpRule()
    private var downAt: Double?
    private var combo = false
    private var wasRecording = false
    private var startedByThisPress = false
    private var startWork: DispatchWorkItem?

    /// fn 归 Say Here 用：用“事件拦截”在系统处理之前接住 fn 的按下和松开、不再往下传，
    /// 系统就不会把单按 fn 当成“按下 🌐 键”去切输入法 / 显示表情 / 开听写，排在后面的其他 App 也收不到。
    /// fn 和方向键、F1 这类组合由键盘驱动直接换成 Home、调亮度等，不经过这里，不受影响。
    /// 拦截要“辅助功能”权限；还没授权时先只监听（照样能录，但系统也会照常切输入法），授权后自动换成拦截。
    ///
    /// 同一层（HID）的拦截一个接一个排队，新建的插在最前面；前面的拦下了（返回 nil），后面的就根本收不到。
    /// 所以 Willow Voice 这类也拦 fn 的 App 比我们晚开（或者它重建了拦截），fn 就全被它拿走。
    /// 它自己也是这么抢的：看系统的拦截列表，排在最前面的不是自己就拆掉重建（Willow 里叫 reassertFnTapIfOvertaken）。
    /// 我们也一样：用 fn 录的时候每秒看一眼，被别的 App 排到前面就重建，回到最前面（reassertIfOvertaken）
    var intercepting: Bool { tap != nil }

    func install() {
        if installTap() { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] in _ = self?.handle($0) }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] in _ = self?.handle($0); return $0 }) { monitors.append(m) }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, AX.isTrusted, self.installTap() else { return }
            self.monitors.forEach { NSEvent.removeMonitor($0) }
            self.monitors = []
            self.retryTimer?.invalidate(); self.retryTimer = nil
        }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    private func installTap() -> Bool {
        guard tap == nil, AX.isTrusted else { return tap != nil }
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue) | CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                        callback: { _, type, event, refcon in
                                            guard let refcon else { return Unmanaged.passUnretained(event) }
                                            return Unmanaged<FnKey>.fromOpaque(refcon).takeUnretainedValue().handleTap(type, event)
                                        },
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        tapSource = source
        fnUp = FnUpRule()
        startPriorityWatch()
        return true
    }

    private func removeTap() {
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        if let s = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        CFMachPortInvalidate(t)
        tap = nil
        tapSource = nil
    }

    // MARK: 排在最前面

    private func startPriorityWatch() {
        guard priorityTimer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.reassertIfOvertaken() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        priorityTimer = t
        // 计次用的 systemUptime 睡眠时停着：睡前和醒后的重建不该加在一起
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                         queue: .main) { [weak self] _ in self?.reasserts.removeAll() }
    }

    /// 别的 App 的 fn 拦截排到了我们前面：拆掉自己的、马上重建（新建的插在最前面），fn 就又先到我们这里。
    /// 只在用 fn 录、fn 没按着的时候做（按着时重建，松开会被我们拦下、对方以为 fn 一直按着）；
    /// 另一份 Say Here（正式版 / 测试版 / 开发版）不算，它们之间按自己的约定让，不互相抢。
    /// 对方也在不停抢最前面的话，一分钟最多重建 10 次，不陪它一直来回：这时记下是谁（taker）
    private func reassertIfOvertaken() {
        // 不用 fn 录了（换了键、关了）、没有拦截（辅助功能权限被关了）：不再说谁在抢 fn
        guard tap != nil, Self.enabled, Shortcuts.talk.usesFn else { Self.setTaker(nil); return }
        guard !Shortcuts.capturing else { return }
        let other = Self.overtakingTap(in: Self.eventTaps(), me: getpid(), isSayHere: Self.isSayHere)
        let now = ProcessInfo.processInfo.systemUptime
        // 记下的那个退出了、或者已经 90 秒没排到我们前面：不再说它。到了上限后我们还会隔一阵重建一次、短暂回到最前面，
        // 不能一回到最前面就清掉（不然设置里那条提示一会儿出现一会儿消失）
        if let t = Self.taker {
            if other.flatMap({ Self.quitTarget(pid: $0.tappingProcess) })?.processIdentifier == t.processIdentifier { Self.takerSeenAt = now }
            if t.isTerminated || now - Self.takerSeenAt > 90 { Self.setTaker(nil) }
        }
        guard downAt == nil, !fnUp.swallowedDown, !CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn), let other else { return }
        reasserts.removeAll { now - $0 > 60 }
        guard reasserts.count < 10 else {
            // 抢不过：记下是哪个 App（设置里的冲突提示认它）。真的影响到用户（按了 fn 我们没收到）时才在胶囊上说，见 checkMissedFn
            if Self.taker == nil, let app = Self.quitTarget(pid: other.tappingProcess) {
                Self.setTaker(app)
                Self.takerSeenAt = now
                startMissWatch()
            }
            return
        }
        reasserts.append(now)
        let name = NSRunningApplication(processIdentifier: other.tappingProcess)?.localizedName ?? "pid \(other.tappingProcess)"
        Diag.log("SayHere fn: \(name)'s key tap was ahead of ours, moving ours back to the front")
        removeTap()
        if !installTap() { install() }   // 重建不了（比如辅助功能权限刚被关掉）：先只监听，授权后再换回拦截
    }

    // MARK: 抢不过 fn 的时候

    /// 抢 fn 抢不过的那个 App（一分钟里重建了 10 次还被它排到前面；已经找到了最外层那个能退出的 App）。
    /// 它不在我们前面了、退出了就清掉；变了就让 HealthMonitor 重查，设置页跟着变。只在主线程读写
    nonisolated(unsafe) private(set) static var taker: NSRunningApplication?
    nonisolated(unsafe) private static var takerSeenAt: Double = 0   // 最后一次看到它排在我们前面（systemUptime）
    nonisolated(unsafe) private static var takerPrompted = false
    nonisolated(unsafe) private static var quitObserver: Any?

    private static func setTaker(_ app: NSRunningApplication?) {
        guard app?.processIdentifier != taker?.processIdentifier else { return }
        taker = app
        if let app { Diag.log("SayHere fn: \(app.localizedName ?? "?") keeps taking fn back") }
        DispatchQueue.main.async { MainActor.assumeIsolated { HealthMonitor.shared.refresh() } }
    }

    /// 抢不过 fn 之后每 0.25 秒看一眼：fn 在硬件上按着、我们的拦截却没收到这一下（被排在前面的 App 吞了）——
    /// 这才说明它真的在用 fn、用户也受影响了，而且用户这时就在电脑前。这时在小胶囊上说一句（这次启动只说一次）
    private func startMissWatch() {
        guard missTimer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.checkMissedFn() }
        RunLoop.main.add(t, forMode: .common)
        missTimer = t
    }

    private func checkMissedFn() {
        guard let app = Self.taker, !Self.takerPrompted else { missTimer?.invalidate(); missTimer = nil; missStreak = 0; return }
        let hidFnDown = CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn)
        if !hidFnDown { fnSeenDown = false }   // fn 已经松开：我们漏掉了松开也不会一直以为“收到了”
        // 我们的拦截被系统暂时关掉、开着“安全输入”（密码框，按键本来就不给我们）时不算
        guard let tap, CGEvent.tapIsEnabled(tap: tap), !IsSecureEventInputEnabled(),
              Self.enabled, Shortcuts.talk.usesFn, !Shortcuts.capturing, !TestBuild.yieldKeys,
              Self.missedFn(hidFnDown: hidFnDown, tapSawFn: fnSeenDown) else { missStreak = 0; return }
        // 硬件上的 fn 比我们的拦截先变：只看到一次可能只是我们还没处理到，连着两次（隔 0.25 秒）才算被吞了
        missStreak += 1
        guard missStreak >= 2 else { return }
        missStreak = 0
        Self.takerPrompted = true
        MainActor.assumeIsolated { Self.promptQuit(app) }
    }

    /// fn 在硬件上按着、我们却没收到：被前面的拦截吞了
    nonisolated static func missedFn(hidFnDown: Bool, tapSawFn: Bool) -> Bool { hidFnDown && !tapSawFn }

    /// “X 也在用 fn 键” + “退出 X”：点了才请它退出。terminate() 只是发了请求（对方可能取消、弹“确定退出吗”），
    /// 所以等它真的退出了（5 秒内）才说“已退出 X”；没退出就什么都不说
    @MainActor private static func promptQuit(_ app: NSRunningApplication) {
        let name = app.localizedName ?? app.bundleIdentifier ?? "?"
        Diag.log("SayHere fn: an fn press went to \(name) instead of us, telling the user")
        PillController.shared.offer(L.t("fn.taken", name), tag: 0xF7A4, action: L.t("fn.quitApp", name), icon: "keyboard", seconds: 12) {
            if app.terminate() { confirmQuit(app, name: name) }
            return ""
        }
    }

    @MainActor private static func confirmQuit(_ app: NSRunningApplication, name: String) {
        let ws = NSWorkspace.shared.notificationCenter
        if let o = quitObserver { ws.removeObserver(o) }
        let pid = app.processIdentifier
        quitObserver = ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
            guard (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier == pid else { return }
            MainActor.assumeIsolated {
                if let o = quitObserver { ws.removeObserver(o); quitObserver = nil }
                // 一句不带按钮的提示：正在录制、处理时先排着（finish 会直接盖掉录制中的胶囊），回到平时的样子再显示
                PillController.shared.notice(L.t("fn.quitDone", name), action: "", icon: "keyboard", seconds: 2.5)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated { if let o = quitObserver { ws.removeObserver(o); quitObserver = nil } }
        }
    }

    /// 正在运行的、默认也用“按住说话”这个键的已知 App（按名字找回它，和冲突提示里说的是同一个）；只给能退出的
    @MainActor static func runningKnownApp(named name: String) -> NSRunningApplication? {
        guard let ids = Shortcut.knownAppShortcuts.first(where: { $0.name == name && $0.shortcut == Shortcuts.talk })?.bundleIDs else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier.map(ids.contains) == true && quittable($0) }
    }

    /// 一个进程对应的、可以让用户退出的 App：顺着它的路径找最外层的 .app（Wispr Flow 里面那个辅助小 App 也算 Wispr Flow），
    /// 再找正在运行的那个 App。系统的进程、不在 .app 里的后台程序、没有界面的进程（找不到外面的 App）都返回 nil
    /// 不是 LaunchServices 登记过的 App 的辅助进程（比如“X Helper (Renderer)”，NSRunningApplication 找不到）：用 proc_pidpath 拿路径。
    /// 自己、别的 Say Here（正式版 / 测试版 / 开发版）一律不给
    static func quitTarget(pid: pid_t) -> NSRunningApplication? {
        guard pid != getpid(), !isSayHere(pid) else { return nil }
        let proc = NSRunningApplication(processIdentifier: pid)
        guard let path = (proc?.bundleURL ?? proc?.executableURL)?.standardizedFileURL.path ?? executablePath(pid: pid),
              let outer = outermostApp(path) else { return nil }
        let main = proc?.bundleURL?.standardizedFileURL.path == outer ? proc
            : NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL.path == outer }
        guard let main, !main.isTerminated, main.processIdentifier != getpid(), !(main.bundleIdentifier?.hasPrefix("here.say.mac") ?? false),
              quittable(main) else { return nil }
        return main
    }

    /// 进程的可执行文件路径（不是 App 的进程也拿得到）
    static func executablePath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)   // PROC_PIDPATHINFO_MAXSIZE
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buf)).standardizedFileURL.path
    }

    /// 路径里最外层的 .app：“/Applications/Wispr Flow.app/Contents/Frameworks/X Helper.app/Contents/MacOS/X” → “/Applications/Wispr Flow.app”
    nonisolated static func outermostApp(_ path: String) -> String? {
        var out = ""
        for c in path.split(separator: "/") {
            out += "/" + c
            if c.hasSuffix(".app") { return out }
        }
        return nil
    }

    /// 能让用户退出的 App 在哪：/Applications、~/Applications、用户自己放的地方都行（从下载的 dmg、隔离路径打开的也行）；
    /// 不行的：系统的、装在 /Library 或 ~/Library 下的（输入法、外设驱动的小助手、特权助手、安全 / 管理软件的代理、
    /// “X Update Service”这类），藏在点开头的文件夹里的（~/.codex/… 这类工具自带的代理）；必须是一个 .app
    nonisolated static func quittablePath(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard path.hasSuffix(".app") else { return false }
        if ["/System/", "/usr/", "/Library/", "/bin/", "/sbin/", home + "/Library/"].contains(where: { path.hasPrefix($0) }) { return false }
        return !path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// 能让用户退出的 App：位置合适，而且是普通的、有窗口的 App；顶栏 App（.accessory）只认已知也用 fn 的
    /// （听写 App 多半只在顶栏，Willow Voice、Wispr Flow 这些照样给）
    static func quittable(_ app: NSRunningApplication) -> Bool {
        guard let path = app.bundleURL?.standardizedFileURL.path, quittablePath(path) else { return false }
        if app.activationPolicy == .regular { return true }
        guard app.activationPolicy == .accessory, let id = app.bundleIdentifier else { return false }
        return Shortcut.knownAppShortcuts.contains { $0.shortcut == Shortcut.fn && $0.bundleIDs.contains(id) }
    }

    /// 系统里现在所有的事件拦截，排在前面的先收到事件
    static func eventTaps() -> [CGEventTapInformation] {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
        var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &list, &count) == .success else { return [] }
        return Array(list.prefix(Int(count)))
    }

    /// 排在我们前面、在 HID 这一层拦（能把 fn 吞掉的）flagsChanged 的别的 App 的拦截；我们已经在最前面时返回 nil。
    /// 只看在 HID 层、能改事件（不是只听）、开着、看全部 App 的；另一份 Say Here 跳过
    static func overtakingTap(in taps: [CGEventTapInformation], me: pid_t, isSayHere: (pid_t) -> Bool) -> CGEventTapInformation? {
        for t in taps {
            guard t.tapPoint == .cghidEventTap, t.options == .defaultTap, t.processBeingTapped == 0,
                  t.eventsOfInterest & CGEventMask(1 << CGEventType.flagsChanged.rawValue) != 0 else { continue }
            // 先认自己：我们的拦截被系统暂时关掉（处理慢了）时也到此为止，不把排在后面的别人算成“排到我们前面”
            if t.tappingProcess == me { return nil }
            guard t.enabled else { continue }
            if isSayHere(t.tappingProcess) { continue }
            return t
        }
        return nil
    }

    /// 这个进程是不是 Say Here（正式版 here.say.mac、测试版 here.say.mac.test，或者 swift build 出来没有 Bundle ID 的开发版）
    static func isSayHere(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        if let id = app.bundleIdentifier { return id.hasPrefix("here.say.mac") }
        return app.executableURL?.lastPathComponent == "SayHere"
    }

    /// fn 的松开拦不拦：只在这次按下也是我们拦下的时候才拦。
    /// 按下给了别的 App 的话（比如按着 fn 时才轮到我们排最前面），松开也得给它，不然它以为 fn 一直按着
    struct FnUpRule {
        private(set) var swallowedDown = false
        /// down：fn 是按下还是松开；ours：这是我们快捷键自己的按键。返回 true = 拦下
        mutating func swallow(down: Bool, ours: Bool) -> Bool {
            if down { swallowedDown = ours; return ours }
            defer { swallowedDown = false }
            return ours && swallowedDown
        }
        /// 这次 fn 我们没看（关着、正在录新快捷键）：按下放过去了，松开也放过去
        mutating func passed() { swallowedDown = false }
    }

    private func handleTap(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {   // 系统觉得我们处理慢了会暂停拦截：重新打开
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let fnEvent = type == .flagsChanged && event.getIntegerValueField(.keyboardEventKeycode) == 63
        if fnEvent { fnSeenDown = event.flags.contains(.maskSecondaryFn) }
        // 刚自动粘贴过、正在看用户改了哪些词：回车传给对方 App 之前，派一次读取去读输入框里的最后一版（发出去就清空了）。
        // returnKeyDown 只派活、马上返回：这里卡住的话整个系统的键盘输入都跟着卡
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            PasteCheck.noteKeyDown(code, flags: event.flags)   // 贴完核对：按了回车（可能发出去了）就不提示“没贴进去”
            if CorrectionLearner.shared.isTracking, code == 36 || code == 76 { CorrectionLearner.shared.returnKeyDown() }
        }
        // 测试版：正式版开着时 fn 让给它（原样往下传），不两边一起录（TestBuild）
        guard Self.enabled, !Shortcuts.capturing, !TestBuild.yieldKeys, let e = NSEvent(cgEvent: event) else {
            if fnEvent { fnUp.passed() }
            return Unmanaged.passUnretained(event)
        }
        // 这个快捷键自己的按键（fn 的按下松开、⌥Space 这类组合键）：到此为止，不再往下传；
        // 右 ⌥ 这类普通修饰键照常往下传（别的 App 还要用它打特殊字符、配合别的键）
        var ours = handle(e)
        if fnEvent { ours = fnUp.swallow(down: event.flags.contains(.maskSecondaryFn), ours: ours) }
        return ours ? nil : Unmanaged.passUnretained(event)
    }

    /// 处理一个按键事件；返回 true = 这是录制快捷键自己的按键（拦截时不往下传）
    private func handle(_ e: NSEvent) -> Bool {
        guard Self.enabled, !Shortcuts.capturing, !TestBuild.yieldKeys else { return false }
        let key = Shortcuts.talk
        if let code = key.keyCode { return handleCombo(e, key: key, code: code) }
        switch e.type {
        case .keyDown: markCombo(); return false   // 修饰键按着时又按了别的键：组合键
        case .flagsChanged: break
        default: return false
        }
        let flags = e.modifierFlags.intersection(Shortcut.mask)
        if let side = key.side, let info = Shortcut.sideKeys[side] {
            // 单个修饰键（分左右）
            guard e.keyCode == side else {
                if downAt != nil, Shortcut.sideKeys[e.keyCode] != nil, Shortcut.isDown(e.keyCode, in: e.modifierFlags) { markCombo() }
                return false
            }
            if Shortcut.isDown(side, in: e.modifierFlags) {
                // 别的修饰键（包括另一边的同一个键）已经按着：是在用组合键，不算
                let others = !flags.subtracting(info.flag).isEmpty || e.modifierFlags.rawValue & info.otherBit != 0
                if !others { press(delay: startDelay) }
            } else {
                release()
            }
            return side == 63
        }
        // 几个修饰键一起（⌃⌥）：正好是这几个时按下，松开其中任何一个就算松开
        let want = key.flags
        if downAt == nil {
            if flags == want { press(delay: startDelay) }
        } else if !flags.isSuperset(of: want) {
            release()
        } else if flags != want {
            markCombo()
        }
        return e.keyCode == 63 && want.contains(.function)
    }

    /// 修饰键 + 普通键（⌥Space）：按下开始、松开结束；按着时的自动重复不算
    private func handleCombo(_ e: NSEvent, key: Shortcut, code: UInt16) -> Bool {
        guard e.keyCode == code else { return false }
        switch e.type {
        case .keyDown:
            guard Shortcut.normalized(e.modifierFlags, keyCode: code) == key.flags else { return false }
            if !e.isARepeat, downAt == nil { press(delay: 0) }
            return true
        case .keyUp:
            guard downAt != nil else { return false }
            release()
            return true
        default:
            return false
        }
    }

    private func press(delay: Double) {
        guard downAt == nil else { return }
        downAt = ProcessInfo.processInfo.systemUptime
        combo = false
        startedByThisPress = false
        onPress?(true, 0)
        wasRecording = isRecording()
        guard !wasRecording, !practiceOnly() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.downAt != nil, !self.combo else { return }
            self.startedByThisPress = true
            self.onStart()
        }
        startWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func release() {
        guard let t0 = downAt else { return }
        downAt = nil
        startWork?.cancel()
        startWork = nil
        let held = ProcessInfo.processInfo.systemUptime - t0
        if combo { return }                            // 组合键：不是在用它录制
        onPress?(false, held)
        if practiceOnly(), !wasRecording, !startedByThisPress { return }
        if wasRecording { onStop(); return }           // 录制中再按（按一下或按住）：结束
        if startedByThisPress {
            if held >= holdThreshold { onStop() }      // 按住说话：松开就结束
            // 按一下：已经开始了，一直录，等下一次按
        } else {
            onStart()                                  // 按得很快（还没到开始的时间）：现在开始，一直录
        }
    }

    /// 快捷键按着的时候又按了别的键：是组合键（录制已经由这次按下开始的话不受影响）
    private func markCombo() {
        guard downAt != nil, !startedByThisPress else { return }
        combo = true
        startWork?.cancel()
    }
}

/// 命令行自测：SayHere --fn-priority-check
/// 先用编出来的拦截列表测“谁排在我们前面”和“fn 松开拦不拦”的规则，再列出系统里现在在 HID 层拦 flagsChanged 的拦截
/// （排在最前面的那个先拿到 fn）。只读，不改任何设置、不建拦截
enum FnKeyDebug {
    static func run(_ args: [String]) {
        guard args.count >= 2, args[1] == "--fn-priority-check" else { return }
        let me: pid_t = 100, willow: pid_t = 200, sibling: pid_t = 300
        let flags = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let keys = flags | CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let mouse = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
        func tap(_ pid: pid_t, _ mask: CGEventMask, at: CGEventTapLocation = .cghidEventTap, listen: Bool = false,
                 enabled: Bool = true, only: pid_t = 0) -> CGEventTapInformation {
            CGEventTapInformation(eventTapID: UInt32(pid), tapPoint: at, options: listen ? .listenOnly : .defaultTap, eventsOfInterest: mask,
                                  tappingProcess: pid, processBeingTapped: only, enabled: enabled,
                                  minUsecLatency: 0, avgUsecLatency: 0, maxUsecLatency: 0)
        }
        let isSibling: (pid_t) -> Bool = { $0 == sibling }
        let cases: [(String, [CGEventTapInformation], pid_t?)] = [
            ("Willow 在前", [tap(willow, flags), tap(willow, keys, at: .cgSessionEventTap), tap(me, keys)], willow),
            ("我们在前", [tap(me, keys), tap(willow, flags)], nil),
            ("另一份 Say Here 在前、Willow 在中间", [tap(sibling, keys), tap(willow, flags), tap(me, keys)], willow),
            ("另一份 Say Here 在前、Willow 在后", [tap(sibling, keys), tap(me, keys), tap(willow, flags)], nil),
            ("前面的只听不拦", [tap(willow, flags, listen: true), tap(me, keys)], nil),
            ("前面的在 Session 层", [tap(willow, keys, at: .cgSessionEventTap), tap(me, keys)], nil),
            ("前面的关着", [tap(willow, flags, enabled: false), tap(me, keys)], nil),
            ("前面的只拦鼠标", [tap(willow, mouse), tap(me, keys)], nil),
            ("前面的只拦某一个 App", [tap(willow, flags, only: 42), tap(me, keys)], nil),
            ("我们自己的鼠标拦截在前", [tap(me, mouse), tap(willow, flags), tap(me, keys)], willow),
            // 我们的拦截被系统暂时关掉（处理慢了）时：排在后面的别人不算“排到我们前面”
            ("我们在前但暂时被关掉、Willow 在后", [tap(me, keys, enabled: false), tap(willow, flags)], nil),
        ]
        var failed = 0
        for (name, list, want) in cases {
            let got = FnKey.overtakingTap(in: list, me: me, isSayHere: isSibling)?.tappingProcess
            let ok = got == want
            if !ok { failed += 1 }
            print(ok ? "ok  " : "FAIL", name, "→", got.map(String.init) ?? "nil")
        }
        // fn 松开：按下是我们拦的才拦
        var r = FnKey.FnUpRule()
        let upRules: [(String, Bool)] = [
            ("按下拦", r.swallow(down: true, ours: true)), ("松开拦", r.swallow(down: false, ours: true)),
            ("没看到按下时松开不拦", !r.swallow(down: false, ours: true)),
        ]
        var r2 = FnKey.FnUpRule()
        _ = r2.swallow(down: true, ours: true); r2.passed()
        var r3 = FnKey.FnUpRule()
        _ = r3.swallow(down: true, ours: false)
        // 抢不过 fn 时给不给“退出”：系统自己的进程不给（Finder 在 /System 下），装在 /Applications 的给；
        // 已知也用 fn 的 App 认现在的 Bundle ID（Typeless 现在是 now.typeless.desktop，还有 Willow Voice）
        let fnApps = Set(Shortcut.knownAppShortcuts.filter { $0.shortcut == Shortcut.fn }.flatMap { $0.bundleIDs })
        let finder = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
        // 找最外层的 .app（拦截是 App 里面的辅助小 App 建的，退出的要是外面那个）、哪些位置的 App 能让用户退出、fn 被吞了没有
        let paths: [(String, Bool)] = [
            ("辅助小 App → 外面那个", FnKey.outermostApp("/Applications/Wispr Flow.app/Contents/Frameworks/Wispr Flow Helper.app/Contents/MacOS/Helper")
                == "/Applications/Wispr Flow.app"),
            ("App 本身 → 它自己", FnKey.outermostApp("/Applications/Willow Voice.app") == "/Applications/Willow Voice.app"),
            ("不在 .app 里的后台程序 → 没有", FnKey.outermostApp("/usr/libexec/someagent") == nil),
            ("/Applications 里的 App 能退出", FnKey.quittablePath("/Applications/Willow Voice.app")),
            ("~/Applications 里的 App 能退出", FnKey.quittablePath("/Users/someone/Applications/Typeless.app", home: "/Users/someone")),
            ("~/Library 下的（更新服务这类）不行",
             !FnKey.quittablePath("/Users/someone/Library/Application Support/Grammarly/Grammarly Desktop Update Service.app", home: "/Users/someone")),
            ("点开头的文件夹里的（工具自带的代理）不行",
             !FnKey.quittablePath("/Users/someone/.codex/computer-use/ChatGPT Computer Use.app", home: "/Users/someone")),
            ("自己不给“退出”", FnKey.quitTarget(pid: getpid()) == nil),
            ("从下载的 dmg 打开的（隔离路径）能退出", FnKey.quittablePath("/private/var/folders/x/AppTranslocation/y/d/X.app")),
            ("/System 下的不行", !FnKey.quittablePath("/System/Applications/Utilities/Terminal.app")),
            ("/Library 下的（输入法、外设助手）不行", !FnKey.quittablePath("/Library/Input Methods/SomeIME.app")),
            ("不是 .app 的不行", !FnKey.quittablePath("/Applications/SomeTool")),
            ("fn 按着、我们没收到 → 被吞了", FnKey.missedFn(hidFnDown: true, tapSawFn: false)),
            ("fn 按着、我们收到了 → 没事", !FnKey.missedFn(hidFnDown: true, tapSawFn: true)),
            ("fn 没按 → 没事", !FnKey.missedFn(hidFnDown: false, tapSawFn: false)),
        ]
        for (name, ok) in paths {
            if !ok { failed += 1 }
            print(ok ? "ok  " : "FAIL", name)
        }
        let more: [(String, Bool)] = [("按下放过去了松开也放", !r2.swallow(down: false, ours: true)),
                                      ("按下不是我们的、松开也不拦", !r3.swallow(down: false, ours: true)),
                                      ("系统进程（Finder）不给“退出”", finder.map { !FnKey.quittable($0) } ?? true),
                                      ("装在 /Applications、有窗口的 App 给“退出”",
                                       NSWorkspace.shared.runningApplications
                                           .first { $0.bundleURL?.path.hasPrefix("/Applications/") == true && $0.activationPolicy == .regular }
                                           .map(FnKey.quittable) ?? true),
                                      ("已知也用 fn 的：Wispr Flow、Typeless（新旧 ID）、Willow Voice",
                                       fnApps.isSuperset(of: ["com.electron.wispr-flow", "now.typeless.desktop", "ai.typeless.desktop",
                                                              "com.seewillow.WillowMac"]))]
        for (name, ok) in upRules + more {
            if !ok { failed += 1 }
            print(ok ? "ok  " : "FAIL", name)
        }
        print("\n现在在 HID 层拦 flagsChanged 的（排前面的先拿到 fn）：")
        let live = FnKey.eventTaps().filter {
            $0.tapPoint == .cghidEventTap && $0.eventsOfInterest & flags != 0 && $0.processBeingTapped == 0
        }
        for t in live {
            let app = NSRunningApplication(processIdentifier: t.tappingProcess)
            print(" ", app?.localizedName ?? "pid \(t.tappingProcess)", app?.bundleIdentifier ?? "-", "pid \(t.tappingProcess)",
                  t.options == .defaultTap ? "拦" : "只听", t.enabled ? "开着" : "关着", FnKey.isSayHere(t.tappingProcess) ? "(Say Here)" : "",
                  "→ 退出：" + (FnKey.quitTarget(pid: t.tappingProcess)?.localizedName ?? "不给"))
        }
        print(failed == 0 ? "\nall ok" : "\n\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
