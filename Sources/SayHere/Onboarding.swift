import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import ScreenCaptureKit
import SwiftUI

/// 首次启动的设置向导：
/// 开始（欢迎、登录）→ 权限（麦克风、录屏、辅助功能）→ 设置（fn 键练习、语言）→ 上手 → 去别的 App 里试一次。
/// - 登录是第 2 步、不能跳过（见 Account）。已经走完向导、但没登录的（老用户升级上来、退出了登录、令牌失效），
///   只弹出登录这一步（signInOnly），登录好了点“继续”就关掉。
/// - 每个权限先讲清楚为什么要、会看到什么，再带用户去开，开好了自动打勾；
///   录屏在系统设置里打开后 macOS 常要求重开 App：给“重新打开”按钮，重开后接着这一步。
/// - 辅助功能：在系统设置旁边浮出一个小窗，把 Say Here 的图标拖进列表就行。
/// - fn 练习时只看按键，不真的录；最后一步在别的 App 里录第一段，录完向导显示“成功了”。
/// 第一次启动自动打开；之后可以从右键菜单“设置向导…”再打开。
@MainActor
final class Onboarding {
    static let shared = Onboarding()
    let model = OnboardingModel()
    private var window: NSWindow?
    private var dropPanel: NSPanel?
    private var helperTimer: Timer?
    private var closeObserver: Any?

    static var done: Bool {
        get { UserDefaults.standard.bool(forKey: "onboardingDone") }
        set {
            UserDefaults.standard.set(newValue, forKey: "onboardingDone")
        }
    }

    /// 设置向导开着、还没到“说话打字”那一步：按 fn 不真的开始录制（权限、语言还没弄好）。
    /// 从“说话打字”起照常录：那一步就是真的说一句、打进练习框；用户重新打开向导停在后面几步时，fn 也不能没反应。
    /// 只为登录打开的窗口不算（登录好了，在点“继续”之前 fn 也要能录）
    var practiceOnly: Bool {
        window?.isVisible == true && !model.signInOnly && model.step.rawValue < OnboardingModel.Step.dictate.rawValue
    }

    /// 向导开着的时候退出了（录屏权限要“退出并重新打开”，macOS 重开时不带我们的参数）：下次启动接着显示，停在原来那一步。
    /// 用户之前走完过、又从 设置 → 权限 重新打开向导的，也一样
    private static var wasOpen: Bool {
        get { UserDefaults.standard.bool(forKey: "onboardingOpen") }
        set { UserDefaults.standard.set(newValue, forKey: "onboardingOpen") }
    }

    var isShowing: Bool { window?.isVisible == true }
    /// 向导窗口所在的屏幕
    var windowScreen: NSScreen? { window?.isVisible == true ? window?.screen : nil }

    func showIfNeeded() {
        if Account.shared.needsSignIn { showSignIn(); return }
        // 上次开着对比页退出的、对比页现在又不出现了（试用结束、付了款）：向导已经走完，不再打开
        if Self.done, Self.wasOpen, OnboardingModel.stepDefaults.integer(forKey: "onboardingStep") >= OnboardingModel.Step.plan.rawValue,
           !OnboardingModel.planStepApplies {
            Self.wasOpen = false
            return
        }
        if !Self.done || Self.wasOpen { show() }
    }

    /// 必须登录：把向导叫出来、停在登录这一步。向导走完过的只显示这一步；向导走到一半的，登录好了回到原来那步
    func showSignIn() {
        guard Account.shared.needsSignIn else { return }
        model.goToSignIn(opening: !isShowing, onboardingDone: Self.done)
        show()
    }

    /// 从浏览器登录完回来：把向导放到最前面（显示“已登录”）
    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func show() {
        UserDefaults.standard.set(true, forKey: "askedAccessibility")   // 向导里会讲辅助功能，开始录制时不再单独弹框问
        NSApp.activate(ignoringOtherApps: true)
        if let w = window { w.makeKeyAndOrderFront(nil); return }
        doneWhenOpened = Self.done
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        // 不能按住空白处拖窗口：试一次那一步用户按住按钮往上拖（想把它挪正），整个窗口跟着走了。要挪窗口拖顶上那一条
        w.isMovableByWindowBackground = false
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: OnboardingView(model: model))
        w.centerOnScreenUnderMouse()
        window = w
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didClose() }
        }
        model.begin()
        w.makeKeyAndOrderFront(nil)
        Self.wasOpen = true
    }

    /// 走完向导：关掉向导，打开主窗口的首页。
    /// 第一次走完时首页顶上有一张“准备好了”（HomeWelcome：按键画成键帽，也说清楚关掉窗口 App 还在顶栏）。
    /// - openHome false：刚打开了结账页（不把 App 拉到浏览器前面；付完款回来会打开账户页）、
    ///   只为登录打开的向导（早就走完了，登录好了就关，不跳走：用户可能正在设置里）
    /// - 主窗口本来就开着（从 设置 → 权限 重新走一遍）：不换页
    /// - “准备好了”只给这次打开向导之前还没走完过的（新用户）；老用户重新走一遍不出现
    func finish(openHome: Bool = true, welcome: Bool = true) {
        Self.done = true
        window?.close()
        let d = UserDefaults.standard
        if welcome, !doneWhenOpened, !d.bool(forKey: HomeWelcome.shownKey) {
            d.set(true, forKey: HomeWelcome.shownKey)
            d.set(true, forKey: HomeWelcome.visibleKey)
            d.set(Date().timeIntervalSince1970, forKey: HomeWelcome.sinceKey)   // 说成 3 段或者过 3 天自己收起（HomeWelcome.expired）
        }
        guard openHome else { return }
        MainWindow.shared.show(MainWindow.shared.isVisible ? nil : .home)
    }

    /// 打开向导那一刻是不是已经走完过（决定走完时给不给“准备好了”）
    private var doneWhenOpened = true

    private func didClose() {
        Self.wasOpen = false   // 用户自己关掉、或者走完了（退出 App 时窗口不会走到这里，标记留着）
        model.end()
        if model.signInOnly { model.signInOnly = false; model.resume = nil }
        Account.shared.onboardingClosed()   // 刚在向导里登录、是 Free 的：现在弹升级页
        hideAccessibilityHelper()
        if let o = closeObserver { NotificationCenter.default.removeObserver(o); closeObserver = nil }
        window = nil
    }

    // MARK: 试一次

    /// 在“试一次”这一步开始录制：先把向导窗口收起来，别挡着屏幕

    /// “说话打字”这一步、向导窗口在最前：录完的字直接写进向导里的练习框。
    /// 向导本身就是 Say Here，AX 不把自己的窗口当成别的 App 的输入框（AX.focusedTextInput），自动粘贴永远不会贴进来；
    /// 所以这时 AppDelegate 算作已粘贴、不按 ⌘V、不弹结果卡片，由这里把字填进去
    var takesDictation: Bool {
        guard let w = window, w.isVisible, w.isKeyWindow, NSApp.isActive else { return false }
        return model.step == .dictate
    }

    /// 开始 / 停止录制（AppDelegate 在真正开始录、开始停的时候叫）：说话打字那一步的“正在听”和计时跟着它走。
    /// 不跟着按键数：没录到内容、处理出错时不会走到 recordingFinished，靠按键数会留下旧状态
    func recordingStarted() { model.recordingStarted() }
    func recordingStopped() { model.recordingStopped() }

    /// 第一段录完：向导回来，显示“成功了”
    func recordingFinished(pasted: Bool, dir: URL) {
        if model.step == .dictate, window != nil { model.dictationFinished(dir: dir, intoBox: pasted && takesDictation); return }
        guard model.step == .tryIt, let w = window else { return }
        // 把这次录出来的东西直接摆出来：说的话、操作，以及第一张截图（见 TryResultVisual）
        if let text = try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8) {
            model.tryDraft = ResultDraft(session: text, dir: dir)
        }
        model.tryResult = pasted ? .pasted : .copied
        Self.done = true
        // 等结果卡片、已粘贴提示先出现，再把向导放到前面（不抢输入焦点：只是排到最前）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { w.orderFrontRegardless() }
    }

    // MARK: 辅助功能：把图标拖进列表

    func showAccessibilityHelper() {
        hideAccessibilityHelper()
        let size = NSSize(width: 340, height: 108)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: AccessibilityDropView { [weak self] in self?.hideAccessibilityHelper() })
        dropPanel = p
        placeHelper()
        p.orderFrontRegardless()
        // 系统设置窗口晚一点才出来：过一会儿再对齐一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.placeHelper() }
        // 卡片自己收起：辅助功能开好了、系统设置关掉了、或者已经过了 5 分钟。
        // 首页“去开启…”也会弹它，那时向导没开，没人替它收（用户遇到过卡片一直留在屏幕上）
        let shownAt = Date()
        helperTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                let settingsOpen = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").isEmpty
                let waited = Date().timeIntervalSince(shownAt)
                if AXIsProcessTrusted() || (!settingsOpen && waited > 10) || waited > 300 {   // 系统设置冷启动可能要好几秒
                    Onboarding.shared.hideAccessibilityHelper()
                }
            }
        }
    }

    func hideAccessibilityHelper() {
        helperTimer?.invalidate()
        helperTimer = nil
        dropPanel?.orderOut(nil)
        dropPanel = nil
    }

    /// 放在“系统设置”窗口下方居中（找不到就放在屏幕底部中间）
    private func placeHelper() {
        guard let p = dropPanel, let screen = NSScreen.main else { return }
        let size = p.frame.size
        var origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 80)
        if let f = Self.settingsWindowFrame() {
            // 下限按系统设置所在的那块屏幕算（它可能开在另一块屏幕上）
            let s = Self.screen(containing: f) ?? screen
            origin = NSPoint(x: f.midX - size.width / 2, y: max(s.visibleFrame.minY + 8, f.minY - size.height - 12))
        }
        p.setFrameOrigin(origin)
    }

    /// “系统设置”在屏幕上的窗口（AppKit 坐标，左下原点）；没开着时返回 nil
    static func settingsWindowFrame() -> NSRect? {
        guard let settings = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let info = list.first(where: { ($0[kCGWindowOwnerPID as String] as? pid_t) == settings.processIdentifier
                                             && ($0[kCGWindowLayer as String] as? Int) == 0 }),
              let b = info[kCGWindowBounds as String] as? [String: CGFloat],
              let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"],
              let primaryH = NSScreen.screens.first?.frame.height else { return nil }
        // CG 坐标（左上原点）→ AppKit 坐标（左下原点）
        return NSRect(x: x, y: primaryH - (y + h), width: w, height: h)
    }

    /// 窗口中心所在的屏幕
    static func screen(containing r: NSRect) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSPoint(x: r.midX, y: r.midY), $0.frame, false) }
    }
}

// MARK: - 状态

@MainActor
final class OnboardingModel: ObservableObject {
    enum Step: Int, CaseIterable {
        // 录屏放在权限的最后：macOS 给了录屏权限后要“退出并重新打开”，放最后只重开这一次，重开后直接进入设置部分
        // 先教“说话就能打字”（纯听写，按住说、松开就打进输入框），再教“边说边指”。
        // 说话打字放在语言后面：转写按你说的语言来。登录在欢迎后面（必须登录，见 Account）
        // “帮助改进”以前单独一步（语言后面），0.7.0 起是登录这一步底下的一行开关（ImproveRow），存的编号见 savedStep 的 V6
        case welcome, signIn, microphone, accessibility, screen, languages, dictate, learn, tryIt
        // 最后一屏：免费版和 Pro 的对比（只在 Pro 试用中出现，见 OnboardingPlan.swift）。放在最后，前面的编号都不变
        case plan
        /// 进度条上的五段：开始、权限、设置、说话打字、边说边指
        var section: Int {
            switch self {
            case .welcome, .signIn: return 0
            case .microphone, .screen, .accessibility: return 1
            case .languages: return 2
            case .dictate: return 3
            case .learn, .tryIt, .plan: return 4
            }
        }
    }
    enum TryResult { case none, pasted, copied }

    @Published var step: Step = OnboardingModel.savedStep() {
        didSet { Self.stepDefaults.set(step.rawValue, forKey: "onboardingStep"); stepChanged() }
    }
    /// 记“走到哪一步了”（onboardingStep*）的那份设置：平时是本机设置，自检换成自己的一份（不碰真实设置，几个自检同时跑也不互相改）
    nonisolated(unsafe) static var stepDefaults: UserDefaults = .standard
    /// 走到哪一步了。0.4.3 起把录屏和辅助功能两步对调了：旧版存的 2（录屏）/ 3（辅助功能）换成新的编号
    private static func savedStep() -> Step {
        let d = stepDefaults
        var raw = d.integer(forKey: "onboardingStep")
        if !d.bool(forKey: "onboardingStepV2") {
            d.set(true, forKey: "onboardingStepV2")
            if raw == 2 { raw = 3 } else if raw == 3 { raw = 2 }
            d.set(raw, forKey: "onboardingStep")
        }
        // 0.4.4 起在“语言”后面插了“帮助改进”（6）：旧版存的 6（怎么用）/ 7（试一次）往后挪一位
        if !d.bool(forKey: "onboardingStepV3") {
            d.set(true, forKey: "onboardingStepV3")
            if raw >= 6 { raw += 1 }
            d.set(raw, forKey: "onboardingStep")
        }
        // 0.5.0 起在“欢迎”后面插了“登录”（1）：旧版存的 1 及以后都往后挪一位。要在 V5 之前跑（V5 按 Step.languages 的编号换算）
        if !d.bool(forKey: "onboardingStepV4") {
            d.set(true, forKey: "onboardingStepV4")
            if raw >= 1 { raw += 1 }
            d.set(raw, forKey: "onboardingStep")
        }
        // “用 fn 录制”（只练按键）换成了语言之后的“说话打字”（V5）
        if !d.bool(forKey: "onboardingStepV5") {
            d.set(true, forKey: "onboardingStepV5")
            raw = migrateV5(raw)
            d.set(raw, forKey: "onboardingStep")
        }
        // 0.7.0 起去掉了“帮助改进”那一步（V6）
        if !d.bool(forKey: "onboardingStepV6") {
            d.set(true, forKey: "onboardingStepV6")
            raw = migrateV6(raw)
            d.set(raw, forKey: "onboardingStep")
        }
        // 停在对比页、而它现在不出现了（试用结束、付了款）：回到“试一次”，不从欢迎页重走（见 showIfNeeded：这时向导其实已经走完）
        return shown(from: raw, by: 1) ?? (raw >= Step.plan.rawValue ? .tryIt : .welcome)
    }

    /// V6 换算：“帮助改进”那一步（语言的下一个编号）去掉了。停在它上面的从“说话打字”接着走（新编号正好是它原来的编号），
    /// 后面的各往前挪一位
    static func migrateV6(_ raw: Int) -> Int { raw > Step.languages.rawValue + 1 ? raw - 1 : raw }

    /// V5 换算旧版存的步骤：新顺序里“语言”的编号 L，就是旧顺序里“用 fn 录制”的编号。
    /// 旧的 L+1（语言）、L+2（帮助改进）各往前挪一位；停在旧的 L（fn）的，从“语言”接着走；其余不变。
    /// 前面插了别的步骤（登录）也照样成立：只看“语言”的编号
    static func migrateV5(_ raw: Int) -> Int {
        let l = Step.languages.rawValue
        return raw == l + 1 || raw == l + 2 ? raw - 1 : raw
    }
    @Published var mic = false
    @Published var micDenied = false
    @Published var screen = false
    @Published var screenAsked = UserDefaults.standard.bool(forKey: "onboardingScreenAsked") {
        didSet { UserDefaults.standard.set(screenAsked, forKey: "onboardingScreenAsked") }
    }
    @Published var ax = false
    @Published var level: Double = 0
    @Published var micName = ""
    @Published var micIsBluetooth = false
    /// 说话打字：按住说话打出来过 / 按一下开始、再按一下停止打出来过
    @Published var holdDone = false
    @Published var tapDone = false
    @Published var fnHint: String?
    /// 说话打字：练习框里的字（松开录制键后粘贴进来；没粘贴进来就替它填上）
    @Published var dictText = ""
    /// 说话打字：发出去的几句（点发送或按回车），显示成聊天里自己的气泡
    @Published var dictSent: [String] = []
    /// 刚才那句的语速（每分钟多少字 / 词）；太短、太慢不显示
    @Published var dictRate: Int?
    /// 说话打字：正在录（输入框描红、显示“正在听”）
    @Published var listening = false
    private var dictBase = ""           // 这次开始录时框里已经有的字
    private var talkStart: Date?        // 这次开始录、停止录的时刻（算语速）
    private var talkEnd: Date?
    private var lastPressWasTap = false // 结束这次录制的那一下是点按（按一下开始、再按一下停止）
    @Published var tryResult: TryResult = .none
    /// 试一次录出来的结果（拆好的说的话和操作），成功页上直接展示
    @Published var tryDraft: ResultDraft?
    /// “边说边指”那一步：一次只练一样，按顺序 晃一晃 → 点一下 → 划选文字（以前三样同时摆着，右边最显眼的是
    /// “试着划选这句话里的几个字”，左边却一直写“不用按住鼠标，晃一晃就行”，用户分不清该晃还是该划选）。
    /// 认出当前这一样就打勾，停一下（learnBeat）换下一样；三样都做过了是 done（“继续”和以前一样随时能点）。
    /// 怎么认出来没变（PointerTryArea、可划选的文字）：只是不是当前这一样的不算
    enum LearnTask: Int, CaseIterable { case point, click, select, done }
    @Published var learnTask: LearnTask = .point
    /// 当前这一样刚认出来、勾已经打上，还没换到下一样
    @Published var learnJustDone = false
    static let learnBeat = 0.9
    /// 按住鼠标晃了（PointerTryModel.onPressedDrag）——不算晃过，练习区里提示“不用按住鼠标，松开后晃一晃光标就行”（要很显眼）；
    /// 松开真的晃了一下（认出在指）、或者当前这一样做对了（换到下一样）就收起
    @Published var learnPressedHint = false

    /// 按住鼠标拖了一段：要不要提示“不用按住鼠标”。晃一晃：拖够了就提示（按住拖着画，本来想晃）；点一下：按住来回晃（wiggle）才提示；
    /// 划选文字、三样都做完以后（练习区照样能玩，用户在这里按住晃了也没提示）：按住拖着划选是对的，
    /// 只有来回晃、而且这次按住没划选出文字（selected false）才提示（用户）
    func learnPressedDrag(wiggle: Bool, selected: Bool) {
        guard !learnJustDone else { return }
        switch learnTask {
        case .point: learnPressedHint = true
        case .click: if wiggle { learnPressedHint = true }
        case .select, .done: if wiggle && !selected { learnPressedHint = true }
        }
    }

    /// 练习区最近认出的那一样（不管是不是当前要练的）：左边“粘贴出来是这样”的演示跟着它变。
    /// 点一下：点在“提交”按钮上（button）时演示写成点击那个按钮；划选：带上真的选中的那段字；
    /// 双击 / 三击选中（clickSelect）：真的录制里记成连击数 2 / 3 的点击、带选中的原文（“双击选中 …”），不是划选
    enum LearnSeen: Equatable { case point, click(button: Bool), select(String), clickSelect(count: Int, text: String) }
    @Published var learnSeen: LearnSeen = .point
    /// 最近一次点在“提交”按钮上的时刻：练习区的点击检测（任何地方的点击）和按钮自己的动作都会报这一下，先后不定
    private var learnButtonClickAt = -Double.infinity
    /// 最近一次选出文字的时刻和那段字：双击、三击时文字框在按下的那一刻就选中了，松开后练习区才报“点了一下”
    private var learnSelectAt = -Double.infinity
    private var learnSelectText = ""
    /// 选出文字以后这么久之内报来的点击是同一下（双击、三击）：不当成另一下点击
    static let learnClickSelectWindow = 0.8

    /// 划选出了文字（两个字以上）：提示收起；当前是划选文字那一样就打勾（做完以后再划选只收起提示）。
    /// clickCount：选出这段字的那一下按下是双击、三击（2、3）；拖着划选是 1
    func learnTextSelected(_ text: String = "", clickCount: Int = 1) {
        learnPressedHint = false
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            learnSelectAt = CACurrentMediaTime(); learnSelectText = t
            learnSeen = clickCount >= 2 ? .clickSelect(count: min(clickCount, 3), text: t) : .select(t)
        }
        learnDid(.select)
    }

    /// 认出（没按着鼠标）晃了一下：提示收起；当前是晃一晃那一样就打勾
    func learnPointRecognized() {
        learnPressedHint = false
        learnSeen = .point
        learnDid(.point)
    }

    /// 认出点了一下。button：是“提交”按钮自己报的。同一下点击练习区也会报一次（button false，可能在前也可能在后）：
    /// 半秒内按钮报过就不改成“点在空白处”。count：连击数。刚选出文字（双击、三击选词）以后报来的这一下是同一下：
    /// 连击数 2 以上就是“双击 / 三击选中 …”，不改成“点击”
    func learnClicked(button: Bool, count: Int = 1) {
        let now = CACurrentMediaTime()
        if button { learnButtonClickAt = now }
        if !button, now - learnSelectAt < Self.learnClickSelectWindow {
            if count >= 2 { learnSeen = .clickSelect(count: min(count, 3), text: learnSelectText) }
        } else if button || now - learnButtonClickAt > 0.5 {
            learnSeen = .click(button: button)
        }
        learnDid(.click)
    }

    func learnDid(_ t: LearnTask) {
        guard t == learnTask, t != .done, !learnJustDone else { return }
        learnPressedHint = false
        learnJustDone = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.learnBeat) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.learnTask == t else { return }
                self.learnJustDone = false
                self.learnTask = LearnTask(rawValue: t.rawValue + 1) ?? .done
            }
        }
    }
    /// 只为登录打开的（向导早就走完了）：登录好了点“继续”就关掉，不显示进度条和“返回”
    @Published var signInOnly = false
    /// 向导走到一半被叫回登录这一步：登录好了回到这一步（存起来：没登录就退出了，下次还记得）
    var resume: Step? {
        get {
            let d = UserDefaults.standard
            // “说话打字”（V5）、去掉“帮助改进”那一步（V6）之前存的编号：各换算一次（和 onboardingStep 同一张对照表）
            if !d.bool(forKey: "onboardingResumeV5") {
                d.set(true, forKey: "onboardingResumeV5")
                if let r = d.object(forKey: "onboardingResume") as? Int { d.set(Self.migrateV5(r), forKey: "onboardingResume") }
            }
            if !d.bool(forKey: "onboardingResumeV6") {
                d.set(true, forKey: "onboardingResumeV6")
                if let r = d.object(forKey: "onboardingResume") as? Int { d.set(Self.migrateV6(r), forKey: "onboardingResume") }
            }
            return (d.object(forKey: "onboardingResume") as? Int).flatMap(Step.init(rawValue:))
        }
        set {
            UserDefaults.standard.set(true, forKey: "onboardingResumeV5")   // 现在写的已经是新编号，不用再换算
            UserDefaults.standard.set(true, forKey: "onboardingResumeV6")
            UserDefaults.standard.set(newValue?.rawValue, forKey: "onboardingResume")
        }
    }
    /// 点了授权按钮、系统的弹窗（或系统设置）却迟迟没有结果，而且接了多块屏幕：提示“可能在另一块屏幕上”。
    /// 系统授权框弹在哪块屏幕由 macOS 决定，App 改不了；测试用户就因为它弹在另一块屏幕上，第一时间没注意到
    @Published var promptElsewhere = false
    private var promptWatch: Timer?
    /// 这次点了授权按钮之后，系统设置出现过没有（出现过、后来又没了 = 用户找到并关掉了，不再提示）
    private var promptSettingsSeen = false
    enum PromptKind { case mic, screen, ax }

    private var timer: Timer?
    private var engine: AVAudioEngine?
    private var probedCapture = false

    func begin() {
        refresh()
        stepChanged()
        let t = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func end() {
        timer?.invalidate(); timer = nil
        promptWatch?.invalidate(); promptWatch = nil; promptElsewhere = false   // 向导关了：不再盯着系统弹窗
        stopMeter()
    }

    /// 停到登录这一步。opening：向导本来没开着；onboardingDone：向导早就走完了（只为登录打开，登录好了就关）。
    /// 已经过了登录这一步的，记下原来那步，登录好了回去；还在“欢迎”的新用户照常从欢迎开始
    func goToSignIn(opening: Bool, onboardingDone: Bool) {
        if opening { signInOnly = onboardingDone }
        guard signInOnly || step.rawValue > Step.signIn.rawValue else { return }
        if step != .signIn { resume = step }
        step = .signIn
    }

    func next() {
        if step == .signIn {
            if signInOnly {
                if let r = resume { step = r }
                resume = nil
                Onboarding.shared.finish(openHome: false, welcome: false)
                return
            }
            if let r = resume { resume = nil; step = r; return }
        }
        if let s = Self.shown(from: step.rawValue + 1, by: 1) { step = s }
    }
    func back() { if let s = Self.shown(from: step.rawValue - 1, by: -1) { step = s } }
    /// 试一次之后（录完了或者跳过）：Pro 试用中的再看一屏免费版和 Pro 的对比，其他的直接走完
    func afterTry() {
        // 进对比页就算走完了：用户在对比页直接 ✕ 关掉，下次启动也不再打开向导
        if let s = Self.shown(from: Step.tryIt.rawValue + 1, by: 1) { Onboarding.done = true; step = s } else { Onboarding.shared.finish() }
    }

    /// 从 raw 开始往一个方向找下一个要显示的步骤（还没上线的功能那一步跳过，见 Features）
    private static func shown(from raw: Int, by delta: Int) -> Step? {
        var r = raw
        while let s = Step(rawValue: r) {
            if (s != .signIn || Features.account)
                && (s != .plan || planStepApplies) { return s }
            r += delta
        }
        return nil
    }

    func refresh() {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        mic = micStatus == .authorized
        micDenied = micStatus == .denied || micStatus == .restricted
        screen = CGPreflightScreenCaptureAccess()
        ax = AXIsProcessTrusted()
        if let d = AVCaptureDevice.default(for: .audio) {
            micName = d.localizedName
            let t = d.transportType
            micIsBluetooth = t == Int32(bitPattern: kAudioDeviceTransportTypeBluetooth) || t == Int32(bitPattern: kAudioDeviceTransportTypeBluetoothLE)
                || d.localizedName.localizedCaseInsensitiveContains("AirPods")
        }
        if step == .microphone, mic { startMeter() }
        if step == .accessibility, ax { Onboarding.shared.hideAccessibilityHelper() }
        // 录屏权限有了：马上取一次可录制内容，让 macOS 现在就弹那个“绕过窗口选择器”的确认（说明文字就在旁边），而不是第一次录制时才弹
        if step == .screen, screen, !probedCapture {
            probedCapture = true
            Task { _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        }
    }

    /// 点了授权按钮之后：接了不止一块屏幕、2.5 秒还没有结果时，每 0.5 秒判断一次要不要提示“可能在另一块屏幕上”
    /// （系统设置后来开在了同一块屏幕上，提示会收回去）。一直到有结果、换了步骤或者关掉向导才停：
    /// 不设时限，过了一分钟还没找到弹窗的人正需要这句提示
    private func watchSystemPrompt(_ kind: PromptKind, answered: @escaping () -> Bool) {
        promptWatch?.invalidate()
        promptElsewhere = false
        promptSettingsSeen = false
        let at = step, start = Date()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let waited = Date().timeIntervalSince(start)
                if self.step != at || answered() {
                    self.promptElsewhere = false
                    timer.invalidate()
                    return
                }
                // 系统设置出现过没有，单屏时也要记（中途接上第二块屏时才不会误报）；列窗口每 0.5 秒一次，代价很小
                let settings = Onboarding.settingsWindowFrame()
                if settings != nil { self.promptSettingsSeen = true }
                guard waited >= 2.5, NSScreen.screens.count > 1 else {
                    if self.promptElsewhere { self.promptElsewhere = false }   // 没变就不赋值，免得界面每 0.5 秒重画一次
                    return
                }
                let show = Self.promptMaybeElsewhere(kind, waited: waited, settings: settings, settingsSeen: self.promptSettingsSeen)
                if show != self.promptElsewhere { self.promptElsewhere = show }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        promptWatch = timer
    }

    /// 还没有结果的这一步，系统的窗口可能在另一块屏幕上吗
    private static func promptMaybeElsewhere(_ kind: PromptKind, waited: Double, settings: CGRect?, settingsSeen: Bool) -> Bool {
        // 麦克风：只有系统授权框（用户一回答就算有结果），还没回答就提示
        if kind == .mic { return true }
        // 录屏、辅助功能都要去系统设置里打开开关（要好一会儿，不能当成“没看到”）：
        // 系统设置开着时，只在它开在了向导之外的另一块屏幕上时提示
        if let f = settings {
            guard let there = Onboarding.screen(containing: f), let here = Onboarding.shared.windowScreen else { return false }
            return there != here
        }
        // 系统设置出现过、现在关掉了：用户已经看到了（在授权框点了拒绝，或者开完开关选了“稍后”）。
        // 录屏权限要重开 App 才查得到，不能等“有结果”，否则这句提示会一直挂着
        if settingsSeen { return false }
        // 系统设置还没出来：录屏是系统授权框还在等回答；辅助功能会自动打开系统设置（冷启动可能要好几秒），6 秒还没出来才提示
        return kind == .screen || waited >= 6
    }

    private func stepChanged() {
        promptWatch?.invalidate()
        promptElsewhere = false
        if step == .microphone, mic { startMeter() } else { stopMeter() }
        if step != .accessibility { Onboarding.shared.hideAccessibilityHelper() }
        if step == .dictate { fnHint = nil }
        if step == .languages { defaultSpokenLanguages() }
    }

    // MARK: 麦克风

    func requestMic() {
        if micDenied {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            return
        }
        watchSystemPrompt(.mic) { AVCaptureDevice.authorizationStatus(for: .audio) != .notDetermined }
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            promptElsewhere = false
            refresh()
        }
    }

    private func startMeter() {
        guard engine == nil else { return }
        let e = AVAudioEngine()
        let input = e.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return }
        // 不说话时条要静止：按环境底噪算（底噪跟着最安静的时候走，慢慢往上爬），比底噪高 8 dB 以上才动；
        // 以前按固定的 -55 dB 算，房间里一点杂音条就一直在晃
        var floor: Double?
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            let db = 10 * log10(Double(sum) / Double(max(1, n)) + 1e-12)
            let f = min(db, (floor ?? db) + 0.02)   // 每块约 20 毫秒，底噪最多每秒升 1 dB
            floor = f
            let v = db < -60 ? 0 : min(1, max(0, (db - f - 8) / 26))
            DispatchQueue.main.async { self?.level = (self?.level ?? 0) * 0.5 + v * 0.5 }
        }
        do { try e.start(); engine = e } catch { input.removeTap(onBus: 0) }
    }

    private func stopMeter() {
        guard let e = engine else { return }
        e.inputNode.removeTap(onBus: 0)
        e.stop()
        engine = nil
        level = 0
    }

    // MARK: 录屏

    func requestScreen() {
        screenAsked = true
        watchSystemPrompt(.screen) { CGPreflightScreenCaptureAccess() }
        // 第一次会弹系统提示；以前拒绝过就不弹了，直接打开设置
        if !CGRequestScreenCaptureAccess() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if !CGPreflightScreenCaptureAccess() { Self.openScreenSettings() }
            }
        }
    }

    static func openScreenSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// 重新打开 Say Here（录屏权限要重开才生效）；向导记得走到哪一步
    func relaunch() {
        if Updater.shared.relaunchInstallingUpdate() { return }   // 有下好的新版：让 Sparkle 退出、装上、重开
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.arguments = [AppInstall.relaunchArgument]   // 旧的马上退出，新的别把它当成“已经开着一个”
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: 辅助功能

    func requestAX() {
        AX.requestTrust()
        AX.openSettings()
        Onboarding.shared.showAccessibilityHelper()
        watchSystemPrompt(.ax) { AXIsProcessTrusted() }
    }

    // MARK: 说话打字

    /// 只记下结束这次录制的那一下是点按还是按住（分别算两项任务里的哪一项）
    func fnPress(down: Bool, held: Double) {
        guard step == .dictate, !down else { return }
        lastPressWasTap = held < 0.5
    }

    /// 每次真的开始录都从头算：记下此刻框里的字（新的一句接在后面）和开始时刻
    func recordingStarted() {
        guard step == .dictate else { return }
        dictBase = dictText; talkStart = Date(); talkEnd = nil
        listening = true
    }

    func recordingStopped() {
        guard step == .dictate, listening else { return }
        talkEnd = Date()
        listening = false
    }

    /// 在“说话打字”这一步录完一句。intoBox：向导窗口在最前，字由这里写进练习框（接在开始录时框里已有的字后面）；
    /// 否则用户是在别的 App 里说的（字已经照常贴到那里），只给任务打勾
    func dictationFinished(dir: URL, intoBox: Bool) {
        let said = (try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8))
            .map { ResultDraft(session: $0, dir: dir).units.filter { $0.kind == .speech }.map(\.text).joined(separator: "\n") } ?? ""
        let seconds = talkStart.map { (talkEnd ?? Date()).timeIntervalSince($0) } ?? 0
        talkStart = nil; listening = false
        guard !said.isEmpty else { return }
        let base = dictBase
        withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
            if intoBox { dictText = base.isEmpty ? said : base + (base.hasSuffix("\n") || base.hasSuffix(" ") ? "" : " ") + said }
            if lastPressWasTap { tapDone = true } else { holdDone = true }
            dictRate = Self.rate(said, seconds: seconds)
        }
    }

    /// 发送练习框里的字：变成聊天里自己的一条气泡，框清空（可以再说一句）
    func sendDictation() {
        let t = dictText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dictSent.append(t); dictText = "" }
    }

    /// 每分钟多少字（中日韩按字、其他按词）。说得太短（不到 1.5 秒）或者比打字还慢就不显示，免得尴尬
    static func rate(_ text: String, seconds: Double) -> Int? {
        guard seconds >= 1.5 else { return nil }
        var units = 0, inWord = false
        for ch in text {
            let cjk = ch.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) }
            if cjk { units += 1; inWord = false }
            else if ch.isLetter || ch.isNumber { if !inWord { units += 1; inWord = true } }
            else { inWord = false }
        }
        let perMinute = Int(Double(units) / seconds * 60)
        return perMinute >= 80 ? perMinute : nil
    }

    // MARK: 语言

    var uiLanguage: String {
        get { L.setting }
        set { L.setting = newValue; objectWillChange.send() }
    }

    /// 语言这一步：还一种都没选时，先替用户勾上系统里设的语言（一眼看得出已经选了；至少要留一种才能继续）
    private func defaultSpokenLanguages() {
        guard Transcriber.spokenLanguages.isEmpty else { return }
        Transcriber.spokenLanguages = Self.recommendedLanguages
        objectWillChange.send()
    }

    /// 推荐的语言：系统的首选语言，加上已启用的键盘输入法的语言（装了中文输入法就推荐中文）。
    /// 只留识别支持的（Transcriber.whisperLanguages），顺序：首选语言在前；一个都没有就是英语
    static let recommendedLanguages: [String] = {
        var codes: [String] = []
        func add(_ id: String) {
            guard var c = Locale.Language(identifier: id).languageCode?.identifier else { return }
            if c == "nb" || c == "nn" { c = "no" }   // 识别用的是 no
            if Transcriber.whisperLanguages.contains(c), !codes.contains(c) { codes.append(c) }
        }
        Locale.preferredLanguages.forEach(add)
        let props = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                     kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        for src in (TISCreateInputSourceList(props, false)?.takeRetainedValue() as? [TISInputSource]) ?? [] {
            guard let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages) else { continue }
            let langs = Unmanaged<CFArray>.fromOpaque(p).takeUnretainedValue() as? [String] ?? []
            if let first = langs.first { add(first) }   // 第一个是这个输入法主要的语言
        }
        return codes.isEmpty ? ["en"] : codes
    }()

    func toggleSpoken(_ code: String) {
        var list = Transcriber.spokenLanguages
        if let i = list.firstIndex(of: code) { list.remove(at: i) } else { list.append(code) }
        Transcriber.spokenLanguages = list
        objectWillChange.send()
    }
}

// MARK: - 配色（和官网 say.here 一致）

enum Palette {   // OnboardingPlan.swift 也用
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    static let bg = dyn(0xFAF9F7, 0x0D0D0F)
    static let ink = dyn(0x16161A, 0xF2F2F4)
    static let muted = dyn(0x74747D, 0x8D8D97)
    static let soft = dyn(0xF2F0EC, 0x1C1C20)
    static let line = dyn(0xE6E3DE, 0x27272D)
    static let surface = dyn(0xFFFFFF, 0x161619)
    static let red = dyn(0xEE4136, 0xFF5449)
    static let green = Color(red: 0.2, green: 0.72, blue: 0.4)
    static let blue = dyn(0x4F74E3, 0x7B98F5)   // 只用在示例插图里（和聊天头像同一系）
    // 套餐对比的勾 / 叉和“现在升级”：浅色时深一点（白底上看得清，对比度够），深色时亮一点
    static let check = dyn(0x1F8A4C, 0x4CC97F)
    static let cross = dyn(0xCC3326, 0xFF6B5E)
}

// MARK: - 视图

/// 截图预览（--onboarding-preview）用：“试一次”的示例网页画成刚按下鼠标的样子；动画停在固定的一刻（晃动的中间）
@MainActor enum OnboardingPreview {
    static var pressed = false
    /// “边说边指”的粘贴演示一开始选哪个 Tab（--demo-tab ai|chat|doc）
    static var demoTab: PasteLineDemoTab?
    static var frozenTime: Double?
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared

    var body: some View {
        VStack(spacing: 0) {
            ProgressHeader(section: model.step.section)
                .padding(.top, 34).padding(.horizontal, 40)
                .opacity(model.signInOnly ? 0 : 1)   // 只为登录打开的：没有进度可言
            Group {
                if model.step == .tryIt, model.tryResult != .none, let draft = model.tryDraft {
                    // 试一次成功：左边一句话，右边就是录完时胶囊上方弹出的那张结果卡片（图文混排，和真实用的时候一模一样）
                    HStack(alignment: .center, spacing: 24) {
                        VStack(alignment: .leading, spacing: 12) {
                            StepText(title: L.t("onb.try.success"), body: "")
                            Text(model.tryResult == .pasted ? L.t("onb.try.successPasted") : L.t("onb.try.successCopied"))
                                .font(.system(size: 14)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(width: 236, alignment: .leading)
                        ResultEditor(draft: draft, onClose: { model.afterTry() }, maxBodyHeight: 250)
                    }
                } else if model.step == .plan {
                    OnboardingPlanView()   // 最后一屏：免费版和 Pro 对比（整页宽）
                } else {
                    HStack(alignment: .center, spacing: 36) {
                        VStack(alignment: .leading, spacing: 0) { content }
                            .frame(width: 350, alignment: .leading)
                        Stage { visual }
                            .frame(width: 330, height: 300)
                            .overlay(alignment: .top) { if tryHere { TryHereTag().offset(y: -12) } }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 40)
            .id(model.step)   // 换步骤时整页淡入
            .transition(.opacity)
            // 登录这一步、登录好了：“帮助改进”那一行（整页宽，在“返回 / 继续”上面，所以只一行、不显眼）
            if model.step == .signIn, account.signedIn, Features.contribute, Contribute.signedIn {
                ImproveRow(model: model).padding(.horizontal, 40).padding(.bottom, 18)
            }
            Footer(model: model).padding(.horizontal, 40).padding(.bottom, 26)
        }
        .frame(width: 800, height: 560)
        .background(Palette.bg)
        .foregroundStyle(Palette.ink)
        .animation(.easeInOut(duration: 0.25), value: model.step)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .welcome:
            StepText(title: L.t("onb.welcome.title"), body: L.t("onb.welcome.body"), kicker: L.t("onb.welcome.tagline"))
        case .signIn:
            SignInStep(model: model)
        case .microphone:
            StepText(title: L.t("onb.mic.title"), body: L.t("onb.mic.body"))
            if model.mic {
                Granted()
                Text(L.t("onb.mic.meter")).font(.system(size: 13)).foregroundStyle(Palette.muted).padding(.top, 14)
                if !model.micName.isEmpty {
                    Text(L.t("onb.mic.device", model.micName)).font(.system(size: 12)).foregroundStyle(Palette.muted).padding(.top, 4)
                }
                if model.micIsBluetooth {
                    Note(text: L.t("onb.mic.bluetooth"))
                    LinkButton(title: L.t("onb.mic.soundSettings")) {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
                    }
                }
            } else {
                Primary(title: model.micDenied ? L.t("onb.openSettings") : L.t("onb.mic.button")) { model.requestMic() }
                if model.micDenied { Note(text: L.t("onb.mic.denied")) }
                if model.promptElsewhere { ElsewhereHint() }
            }
        case .screen:
            // 和其他权限页一样：说明下面先是授权按钮 / “已允许”（离说明一样远），补充的提示放在按钮下面
            // （辅助功能页按钮和文字之间有留白，录屏页按钮紧贴着上面的提示框，不好看）
            // “录屏只保存在你的 Mac 上”：“帮助改进”打开的那一版起改成“保存在你的 Mac 上”（功能开了，原来那句就不对了）
            StepText(title: L.t("onb.screen.title"), body: L.t(Features.contribute ? "onb.screen.bodySaved" : "onb.screen.body"))
            if model.screen {
                Granted()
            } else {
                Primary(title: L.t("onb.screen.button")) { model.requestScreen() }
                if model.promptElsewhere { ElsewhereHint() }
                // 打开后系统会要求“退出并重新打开”。点过授权以后换成下面那句“打开了还是没认出来？重新打开”，
                // 不两段都放（德语等长的语言一屏放不下，标题会顶到进度条）
                if !model.screenAsked { Note(text: L.t("onb.screen.restart")) }
                if model.screenAsked {
                    Text(L.t("onb.screen.reopen")).font(.system(size: 12)).foregroundStyle(Palette.muted).padding(.top, 12)
                    HStack(spacing: 14) {
                        LinkButton(title: L.t("onb.reopen")) { model.relaunch() }
                        LinkButton(title: L.t("onb.openSettings")) { OnboardingModel.openScreenSettings() }
                    }
                }
            }
            // “绕过私密窗口选择器”的确认是 macOS 15 才有的；macOS 14 不会问，别让用户等一个不会出现的弹窗
            if #available(macOS 15, *) { Note(text: L.t("onb.screen.warning")) }
        case .accessibility:
            StepText(title: L.t("onb.ax.title"), body: L.t("onb.ax.body"))
            if model.ax {
                Granted()
            } else {
                Primary(title: L.t("onb.ax.button")) { model.requestAX() }
                if model.promptElsewhere { ElsewhereHint() }
                Text(L.t("onb.ax.hint")).font(.system(size: 12)).foregroundStyle(Palette.muted).padding(.top, 12)
            }
        case .languages:
            LanguageStep(model: model)
        case .dictate:
            // 纯听写，只突出一个动作：按住录制键说话、松开。
            // 右边是个聊天窗口，输入框是真的；“按一下开始、再按一下停止”只是一行小字，键位可以当场换（和 设置 → 录制 里是同一个控件）
            // 基础 / 进阶：顶上的进度条已经写着“说话打字 · 基础”“边说边指 · 进阶”，标题上方不再重复
            // （一个标题、最多一行说明，右边的试一试来教）
            StepText(title: L.t("onb.dict.title2", Shortcuts.talk.display), body: L.t("onb.dict.body2"))
            if !model.ax {
                // 没有辅助功能权限，录制键用不了：直接给一个打开的入口，不只是一句说明
                VStack(alignment: .leading, spacing: 6) {
                    KeyText(text: L.t("onb.dict.needAX", Shortcuts.talk.display), size: 13).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    LinkButton(title: L.t("onb.dict.openAX") + " ›") { model.requestAX() }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.soft))
            } else {
                // 右边面板上方的“在这里试试”已经说了在哪儿试；“按一下开始、再按一下停止”在设置和胶囊上讲，这里不再写
                TaskRow(done: model.holdDone, title: model.holdDone ? L.t("onb.dict.holdDone") : L.t("onb.dict.holdTask", Shortcuts.talk.display),
                        active: !model.holdDone)
                if let r = model.dictRate {
                    // 刚才的语速：比打字（按每分钟 40 字 / 词算）快几倍
                    HStack(spacing: 7) {
                        Image(systemName: "bolt.fill").font(.system(size: 11)).foregroundStyle(Palette.green)
                        Text(L.t("onb.dict.rate", r, max(2, Int((Double(r) / 40).rounded()))))
                            .font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.green.opacity(0.1)))
                    .padding(.top, 14)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            if Shortcuts.talk.usesFn, let other = FnKey.conflictingApp { Note(text: L.t("onb.fn.conflict", other)) }
            // “更换录制键”在上、键在下：有的语言说明很长，放一行时按键框在录新键时变宽会挤不下。
            // 不用 ViewThatFits 两种排法来回换：换的时候按键框会被重建，正在录的新键就被取消了
            VStack(alignment: .leading, spacing: 6) {
                // 比设置页里的大一号
                Text(L.t("onb.fn.keyLabel")).font(.system(size: 13)).foregroundStyle(Palette.muted)
                ShortcutField(kind: .talk, large: true)
            }
            .padding(.top, 20)
            if let e = ShortcutCapture.shared.error, e.kind == .talk {
                Text(e.text).font(.system(size: 12)).foregroundStyle(Palette.red).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
            // 打字提醒（TypingNudge）不在向导里问：
            // 默认开，提示上就有“不再提醒”，设置 → 快捷键与录制 里也能关
        case .learn:
            // 说话打字已经讲过“结果贴进输入框”，这里只讲边说边指。标题分两行（用户挑的方案二）：第一行“边说边指”，
            // 第二行小一号写三种玩法，和右边练习区的三个小标签对应（以前标题只说晃一晃，右边却有三种：用户觉得对不上），一行放下、不在中间折开。
            // 下面那一块跟着右边当前要练的那一样讲（LearnTip）：晃一晃时是最容易做错的“不用按住鼠标”（按住拖会被记成拖动，
            // 在别的 App 里还会选中、拖走东西），要很显眼，带小动画；点一下、划选时是“照常…”
            VStack(alignment: .leading, spacing: 6) {
                Text(L.t("onb.point.title")).font(.system(size: 28, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text(L.t("onb.point.ways")).font(.system(size: 19, weight: .medium)).foregroundStyle(Palette.ink.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 18)
            LearnTip(task: model.learnTask)
                .id(model.learnTask == .done ? .point : model.learnTask)   // 换一样时淡入淡出（做完了回到“不用按住鼠标”，不再闪一下）
                .transition(.opacity)
                .animation(.easeOut(duration: 0.25), value: model.learnTask)
            // 晃一晃被认出来以后：旁边给看“粘进 Claude 里是什么样”（用户看到 Agent 里的“> 指向 …”不知道是什么），
            // 之后跟着练习区最近认出的那一样换（指着 / 点击 / 划选）。
            // 一开始就占着位置、只是看不见：左右两栏是居中对齐的，出现时左栏变高会让标题整体往上跳
            let pointed = model.learnTask != .point || model.learnJustDone
            PasteLineDemo(seen: model.learnSeen).padding(.top, 16)
                .opacity(pointed ? 1 : 0).offset(y: pointed ? 0 : 6)
                .accessibilityHidden(!pointed)
                .animation(.easeOut(duration: 0.3), value: pointed)
        case .tryIt:
            StepText(title: model.tryResult == .none ? L.t("onb.try.title") : L.t("onb.try.success"), body: "")
            if model.tryResult == .none {
                // 不要求先点进输入框：在哪儿都能录（网页、设计稿、文档……）。输入框只决定结果去哪：
                // 在输入框里就直接粘贴，不在就从小胶囊上方弹出结果卡片。右边放一张示例网页，可以就在这里试
                VStack(alignment: .leading, spacing: 12) {
                    NumberRow(n: 1, text: L.t("onb.try.step2", Shortcuts.talk.display))
                    NumberRow(n: 2, text: L.t("onb.try.pointAt"), quote: L.t("onb.try.say"))
                    // 第 2 步的一部分（和第 2 步的文字对齐）：QQ 群里的真实用户在这一步按住鼠标晃
                    NoHoldCallout().padding(.leading, 30)
                    NumberRow(n: 3, text: L.t("onb.try.step3"))
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L.t("onb.try.waiting")).font(.system(size: 13)).foregroundStyle(Palette.muted)
                }
                .padding(.top, 16)
            } else {
                Text(model.tryResult == .pasted ? L.t("onb.try.successPasted") : L.t("onb.try.successCopied"))
                    .font(.system(size: 14)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
            }
        case .plan: EmptyView()   // 整页另画（OnboardingPlanView）
        }
    }

    /// 右边是能直接试的（说话打字的聊天框、边说边指的练习区、试一次的示例网页）
    private var tryHere: Bool {
        switch model.step {
        case .dictate: return model.ax   // 没有辅助功能权限时录制键用不了，先不说“在这里试”
        case .learn: return true
        case .tryIt: return model.ax && model.tryResult == .none
        default: return false
        }
    }

    @ViewBuilder private var visual: some View {
        switch model.step {
        case .welcome: WelcomeVisual()
        case .signIn: SignInVisual()
        case .microphone: MeterVisual(level: model.mic ? model.level : 0, active: model.mic)
        case .screen: DialogVisual(granted: model.screen)
        case .accessibility: SwitchVisual(on: model.ax)
        case .languages: GlobeVisual()
        case .dictate: DictateVisual(model: model)
        case .learn: LearnPointVisual(model: model)   // 在这里练一下“晃一晃就是在指”（不用按鼠标），顺手调灵敏度
        case .tryIt: model.tryResult == .none ? AnyView(TryPageVisual()) : AnyView(SuccessVisual())
        case .plan: EmptyView()   // 整页另画（OnboardingPlanView）
        }
    }
}

private struct ProgressHeader: View {
    var section: Int
    var body: some View {
        let titles = [L.t("onb.section.start"), L.t("onb.section.permissions"), L.t("onb.section.setup"),
                      L.t("onb.section.dictate"), L.t("onb.section.point")]
        // 说话打字、边说边指两段后面带上“基础 / 进阶”，放不下（有的语言说明长）就只写原来的名字
        let levels: [Int: String] = [3: L.t("onb.level.basicShort"), 4: L.t("onb.level.advancedShort")]
        HStack(spacing: 8) {
            ForEach(titles.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 7) {
                    Capsule().fill(i <= section ? Palette.ink : Palette.line).frame(height: 3)
                    let title = { (t: String) in
                        Text(t).font(.system(size: 11, weight: i == section ? .semibold : .regular))
                            .foregroundStyle(i == section ? Palette.ink : Palette.muted)
                    }
                    if let level = levels[i] {
                        // 带“基础 / 进阶”的只在一行放得下时用；放不下照旧是原来的名字（长的照旧折行）
                        ViewThatFits(in: .horizontal) { title(titles[i] + " · " + level).lineLimit(1).fixedSize(); title(titles[i]) }
                    } else {
                        title(titles[i])
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct Footer: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared
    var body: some View {
        HStack {
            if model.step != .welcome, !(model.step == .signIn && model.signInOnly) {
                Button(L.t("onb.back")) { model.back() }.buttonStyle(QuietButton())
            }
            Spacer()
            if canSkip, !ready {
                Button(L.t("onb.skip")) { model.next() }.buttonStyle(QuietButton())
            }
            switch model.step {
            // 每页同一时间只有一个实心墨色按钮：当下该点的那个。页面里还有授权按钮要点时，“继续”先是灰的；
            // “试一次”还没录时，右下角只是“暂时跳过”，不抢眼（要做的是按住 fn 去指那个按钮）。
            // 亮红（品牌渐变）只留给升级入口这种偶尔出现的地方，向导里每一步都用太跳
            case .welcome: Button(L.t("onb.start")) { model.next() }.buttonStyle(InkButton())
            case .tryIt:
                if model.tryResult == .none {
                    Button(L.t("onb.skip")) { model.afterTry() }.buttonStyle(QuietButton())
                } else {
                    Button(L.t(OnboardingModel.planStepApplies ? "onb.continue" : "onb.done")) { model.afterTry() }.buttonStyle(InkButton())
                }
            case .plan: Button(L.t("onb.plan.start")) { Onboarding.shared.finish() }.buttonStyle(InkButton())
            default: Button(L.t("onb.continue")) { model.next() }.buttonStyle(InkButton()).disabled(!ready)
            }
        }
    }
    private var ready: Bool {
        switch model.step {
        case .microphone: return model.mic
        case .screen: return model.screen
        case .accessibility: return model.ax
        case .signIn: return account.signedIn || account.signInServiceDown   // 登录不能跳过（登录服务连不上时可以先往下走）
        case .languages: return !Transcriber.spokenLanguages.isEmpty   // 至少选一种你说的语言
        // 分享 / 不分享，选一个（预先选了的点“继续”就记下）。没登录（向导停在这一步时退出了登录）：选不了，可以直接往下走
        default: return true
        }
    }
    /// 麦克风、辅助功能可以先跳过（不开也能用，只是少功能）；录屏是必须的
    private var canSkip: Bool { model.step == .microphone || model.step == .accessibility }
}

// MARK: 小部件

private struct StepText: View {
    var title: String
    var text: String
    var kicker: String? = nil

    init(title: String, body: String, kicker: String? = nil) { self.title = title; self.text = body; self.kicker = kicker }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let kicker { Text(kicker).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.red) }
            KeyText(text: title, size: 28, accent: true).font(.system(size: 28, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            if !text.isEmpty {
                Text(text).font(.system(size: 15)).foregroundStyle(Palette.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 18)
    }
}

private struct Granted: View {
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.green)
            Text(L.t("onb.granted")).font(.system(size: 14, weight: .medium))
        }
        .padding(.top, 14)   // 和授权按钮一样，离上面的说明一样远（每个权限页都一样）
    }
}

/// “没看到系统弹窗？可能在另一块屏幕上”（接了多块屏幕、点了授权按钮却迟迟没有结果时）
private struct ElsewhereHint: View {
    var body: some View {
        Label(L.t("onb.promptElsewhere"), systemImage: "rectangle.on.rectangle")
            .font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.red)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 12)
    }
}

private struct Note: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Palette.muted).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.soft))
            .padding(.top, 14)
    }
}

private struct Primary: View {
    var title: String
    var action: () -> Void
    var body: some View { Button(title, action: action).buttonStyle(InkButton()).padding(.top, 14) }
}

private struct LinkButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) { Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.red) }
            .buttonStyle(.plain).padding(.top, 8)
    }
}

private struct TaskRow: View {
    var done: Bool
    var title: String
    var active: Bool
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Palette.green : (active ? Palette.ink : Palette.line))
            KeyText(text: title, size: 14).font(.system(size: 14, weight: active ? .semibold : .regular))
                .foregroundStyle(done || active ? Palette.ink : Palette.muted)
        }
    }
}

private struct NumberRow: View {
    var n: Int
    var text: String
    var quote: String? = nil   // 要说的那句话：单独一块，左边一道红线（和“说话打字”那页右边的“试着说”一样）
    var body: some View {
        // 文字里有换行：第一行是这一步要做的，后面是补充说明（隔开一点、颜色浅一点）。
        // 编号是淡红底上的红字（左边全是纯黑色，看着有点烦）
        let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.red)
                .frame(width: 20, height: 20).background(Circle().fill(Palette.red.opacity(0.12)))
            VStack(alignment: .leading, spacing: 5) {
                KeyText(text: parts.first ?? text, size: 14).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                if let quote {
                    Text(quote).font(.system(size: 14, weight: .semibold)).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 11).padding(.vertical, 2)
                        .overlay(alignment: .leading) { Capsule().fill(Palette.red).frame(width: 3) }
                        .padding(.top, 2)
                }
                if parts.count > 1 {
                    Text(parts[1]).font(.system(size: 13)).foregroundStyle(Palette.muted).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// 右边能直接试的那一块：顶边上一枚小标签“在这里试试”
private struct TryHereTag: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "hand.point.down.fill").font(.system(size: 10))
            Text(L.t("onb.tryHere")).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(Palette.red)
        .padding(.horizontal, 11).frame(height: 24)
        .background(Capsule().fill(Palette.red.opacity(0.1)))
        .background(Capsule().fill(Palette.bg))   // 不透明：盖住底下舞台的边框
        .overlay(Capsule().strokeBorder(Palette.red.opacity(0.35), lineWidth: 1))
        .fixedSize()
    }
}

private struct LanguageStep: View {
    @ObservedObject var model: OnboardingModel
    private let common = ["en", "zh", "ja", "ko", "es", "fr", "de", "pt", "it", "ru", "ar", "hi", "id", "vi", "th", "tr"]
    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: Transcriber.languageChoices().map { ($0.code, $0.name) })
        let chosen = Set(Transcriber.spokenLanguages)
        let name = { (c: String) in (names[c] ?? c).components(separatedBy: " (").first ?? c }
        // 推荐的一组放最上面（根据系统语言和输入法，进这一步时已经替用户勾好）；下面是其他常用的，
        // 再加上已经选了、但两组里都没有的（比如在设置里选过的荷兰语）：选了的一定看得见
        let recommended = OnboardingModel.recommendedLanguages
        let others = common.filter { !recommended.contains($0) }
            + Transcriber.spokenLanguages.filter { !common.contains($0) && !recommended.contains($0) }
        VStack(alignment: .leading, spacing: 0) {
            Text(L.t("onb.lang.title")).font(.system(size: 28, weight: .semibold)).padding(.bottom, 16)
            Text(L.t("onb.lang.app")).font(.system(size: 13, weight: .semibold))
            Picker("", selection: Binding(get: { model.uiLanguage }, set: { model.uiLanguage = $0 })) {
                Text(L.t("menu.uiLanguageAuto")).tag("auto")
                ForEach(L.languages, id: \.code) { Text($0.name).tag($0.code) }
            }
            .labelsHidden().fixedSize().padding(.top, 6)   // 左边和上面的“App 语言”对齐（固定宽度的框里系统会把下拉框居中）
            Text(L.t("onb.lang.spoken")).font(.system(size: 13, weight: .semibold)).padding(.top, 18)
            Text(L.t("onb.lang.spokenPick")).font(.system(size: 12)).foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            groupLabel(L.t("onb.lang.recommended")).padding(.top, 12)
            FlowChips(items: recommended.map { ($0, name($0)) }, chosen: chosen) { model.toggleSpoken($0) }
                .padding(.top, 6)
            groupLabel(L.t("onb.lang.more")).padding(.top, 12)
            FlowChips(items: others.map { ($0, name($0)) }, chosen: chosen) { model.toggleSpoken($0) }
                .padding(.top, 6)
        }
    }

    private func groupLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.muted)
    }
}

/// 一排排可点选的语言标签
private struct FlowChips: View {
    var items: [(String, String)]
    var chosen: Set<String>
    var toggle: (String) -> Void
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.0) { code, name in
                let on = chosen.contains(code)
                Button { toggle(code) } label: {
                    // 选中的：墨色底 + 对勾，一眼看得出选了哪些
                    HStack(spacing: 4) {
                        if on { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                        Text(name).font(.system(size: 12, weight: on ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.75)
                    }
                        .padding(.horizontal, 9).padding(.vertical, 5).frame(maxWidth: .infinity)
                        .background(Capsule().fill(on ? Palette.ink : Palette.soft))
                        .foregroundStyle(on ? Palette.bg : Palette.ink)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// 第 2 步：登录（不能跳过）。在浏览器里选 Google 账号或用邮箱收验证码，完成后浏览器自动跳回来（见 Account）。
/// 登录好了，底下是“帮助改进”那一行（ImproveRow）
private struct SignInStep: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared

    var body: some View {
        StepText(title: L.t(account.signedIn ? "onb.signin.done" : "onb.signin.title"), body: L.t("onb.signin.body"))
        if account.signedIn {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.green).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.user?.email ?? account.user?.name ?? L.t("account.signedIn")).font(.system(size: 14, weight: .medium))
                    if let line = PlanText.short(account.plan) {
                        Text(line).font(.system(size: 12.5)).foregroundStyle(Palette.muted)
                    }
                }
            }
        } else if account.exchanging {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L.t("onb.signin.finishing")).font(.system(size: 13)).foregroundStyle(Palette.muted)
            }
        } else if account.waiting {
            Note(text: L.t("account.waiting"))
            HStack(spacing: 16) {
                LinkButton(title: L.t("onb.signin.reopen")) { account.signIn() }
                LinkButton(title: L.t("account.cancel")) { account.cancelSignIn() }
            }
        } else {
            SignInButtons(width: 250, height: 38, google: { account.signIn(method: "google") }, email: { account.signIn(method: "email") })
        }
        if account.signInServiceDown, !account.signedIn, !account.exchanging {
            // 登录服务连不上（还没上线、没联网）：写清楚连不上、给“重试”（再探测一次）。登录按钮照样摆着——登录这一步不能跳过，
            // 一次没联网、一次超时就把按钮藏起来的话，网络一好用户反而没法登录（审查）；先用本机转写，之后在 设置 → 账户 登录
            Note(text: L.t("onb.signin.serviceDown2"))
            HStack(spacing: 8) {
                LinkButton(title: L.t("plan.retry")) { Task { await account.probeSignInService() } }.disabled(account.probingSignIn)
                if account.probingSignIn { ProgressView().controlSize(.small).padding(.top, 8) }
            }
        }
        // 登录时连不上（换取令牌 404、断网）的那句和上面那条说明是同一个意思：说明显示着时不再重复
        if let e = account.error, !account.signedIn, !(account.signInServiceDown && !account.exchanging && e == L.t("account.serviceDown2")) {
            Text(e).font(.system(size: 12.5)).foregroundStyle(Palette.red).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
    }
}

/// 登录这一步右边：一张账户卡片。没登录时是空的头像和占位线，登录后是头像首字母、邮箱和试用天数
private struct SignInVisual: View {
    @ObservedObject private var account = Account.shared

    var body: some View {
        let signedIn = account.signedIn
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(Palette.soft).frame(width: 64, height: 64)
                if signedIn {
                    Text(String((account.user?.name ?? account.user?.email ?? "?").prefix(1)).uppercased())
                        .font(.system(size: 26, weight: .semibold))
                } else {
                    Image(systemName: "person.fill").font(.system(size: 26)).foregroundStyle(Palette.line)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if signedIn {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(Palette.green)
                        .background(Circle().fill(Palette.surface)).offset(x: 2, y: 2)
                }
            }
            if signedIn {
                Text(account.user?.email ?? "").font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
            } else {
                VStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 140, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 96, height: 8)
                }
                .frame(height: 16)
            }
            HStack(spacing: 6) {
                Circle().fill(Palette.red).frame(width: 6, height: 6)
                Text(signedIn ? PlanText.short(account.plan) ?? L.t("account.signedIn") : L.t("onb.signin.badge"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Palette.soft))
        }
        .padding(.vertical, 28).frame(width: 240)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.line))
        .animation(.easeInOut(duration: 0.25), value: signedIn)
    }
}

// MARK: 按钮样式

/// 主按钮：实心墨色、浅字。不能点的时候是灰底灰字（以前是半透明的墨色：和页面里该点的授权按钮分不清）。
/// 插图里的按钮、胶囊都画成浅色描边的示意，不会和它混
private struct InkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(label: configuration.label, pressed: configuration.isPressed) }

    private struct Face<L: View>: View {
        var label: L
        var pressed: Bool
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            label.font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 20).padding(.vertical, 9)
                .foregroundStyle(enabled ? Palette.bg : Palette.muted)
                .background {
                    if enabled {
                        Capsule().fill(Palette.ink)
                    } else {
                        Capsule().fill(Palette.soft).overlay(Capsule().strokeBorder(Palette.line))
                    }
                }
                .opacity(pressed ? 0.8 : 1)
                .contentShape(Capsule())
        }
    }
}

private struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.muted)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: 右边的小画面（都是代码画的、会动）

private struct Stage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ZStack { content }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Palette.soft))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// 一个小窗口里，光标绕着按钮画红色光迹，底下是录制中的胶囊
private struct WelcomeVisual: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Palette.surface).frame(width: 250, height: 170)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.line))
                    .offset(y: -22)
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 150, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 190, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 120, height: 8)
                    // 插图里的按钮画成浅色描边的小示意：不能和右下角真正要点的按钮抢。文字跟界面语言走（以前中文界面这里也是英文 Submit）
                    Text(L.t("onb.learn.sampleButton")).font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.muted)
                        .padding(.horizontal, 11).padding(.vertical, 4)
                        .overlay(Capsule().strokeBorder(Palette.line, lineWidth: 1.2)).padding(.top, 6)
                }
                .frame(width: 210, alignment: .leading).offset(y: -28)
                LaserTrail(t: t, center: CGPoint(x: 135, y: 145))
                MiniPill(t: t).offset(y: 112)
            }
        }
    }
}

/// 红色彗尾：最近 0.35 秒的轨迹，越新越粗
private struct LaserTrail: View {
    var t: Double
    var center: CGPoint
    var body: some View {
        Canvas { ctx, size in
            func p(_ s: Double) -> CGPoint {
                CGPoint(x: size.width / 2 - 165 + center.x + 26 * sin(s * 7.3) + 10 * sin(s * 13),
                        y: size.height / 2 - 150 + center.y + 9 * cos(s * 9.1))
            }
            let n = 24
            for i in 0..<n {
                let a = t - 0.35 * Double(n - i) / Double(n), b = t - 0.35 * Double(n - i - 1) / Double(n)
                var path = Path(); path.move(to: p(a)); path.addLine(to: p(b))
                let w = 0.6 + 3.2 * Double(i) / Double(n)
                ctx.stroke(path, with: .color(Palette.red.opacity(0.25 + 0.75 * Double(i) / Double(n))),
                           style: StrokeStyle(lineWidth: w, lineCap: .round))
            }
            let head = p(t)
            ctx.fill(Path(ellipseIn: CGRect(x: head.x - 3, y: head.y - 3, width: 6, height: 6)), with: .color(Palette.red))
        }
    }
}

/// 插图里的录音胶囊：画成浅色描边的小示意（真的胶囊是黑色的，但在向导里黑色实心的东西会被当成要点的按钮）
private struct MiniPill: View {
    var t: Double
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Palette.red).frame(width: 6, height: 6).opacity(0.6 + 0.4 * sin(t * 4))
            HStack(spacing: 2) {
                ForEach(0..<11, id: \.self) { i in
                    Capsule().fill(Palette.muted)
                        .frame(width: 2, height: Self.barHeight(t, i) * 0.8)
                }
            }
            .frame(height: 13)
        }
        .padding(.horizontal, 10).frame(height: 24)
        .background(Capsule().fill(Palette.surface))
        .overlay(Capsule().strokeBorder(Palette.line, lineWidth: 1.2))
    }

    /// 第 i 根声波条的高度（单独写成函数、标明类型：写在 .frame 里时 Xcode 16 的编译器推断不出来，报“无法在合理时间内完成类型检查”）
    static func barHeight(_ t: Double, _ i: Int) -> CGFloat {
        let k = Double(i)
        let wave: Double = abs(sin(t * 5 + k * 0.8))
        let envelope: Double = 0.5 + 0.5 * sin(k / 10 * Double.pi)
        return CGFloat(3 + 12 * wave * envelope)
    }
}

/// 麦克风：上面一个固定不动的话筒，下面一排音量条在固定高度的框里上下伸缩（以前话筒挂在音量条底下，
/// 音量一变整排的高度变了，话筒跟着上下跳）
private struct MeterVisual: View {
    var level: Double
    var active: Bool
    var body: some View {
        VStack(spacing: 26) {
            ZStack {
                Circle().fill(active ? Palette.red.opacity(0.1) : Palette.surface)
                Circle().strokeBorder(active ? Palette.red.opacity(0.25) : Palette.line, lineWidth: 1)
                Image(systemName: "mic.fill").font(.system(size: 26)).foregroundStyle(active ? Palette.red : Palette.muted)
            }
            .frame(width: 72, height: 72)
            TimelineView(.animation) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                HStack(spacing: 4) {
                    ForEach(0..<19, id: \.self) { i in
                        let edge = sin(Double(i + 1) / 20 * .pi)
                        let wobble = 0.65 + 0.35 * abs(sin(t * 6 + Double(i) * 0.9))
                        Capsule().fill(active ? Palette.red : Palette.line)
                            .frame(width: 5, height: 5 + 59 * CGFloat(level * edge * wobble))
                    }
                }
                .animation(.easeOut(duration: 0.1), value: level)
                .frame(height: 64)   // 固定高度：音量条在里面上下对称地伸缩，上面的话筒不动
            }
        }
    }
}

/// 画一个 macOS 权限弹窗的样子，突出“允许”
private struct DialogVisual: View {
    var granted: Bool
    var body: some View {
        TimelineView(.animation) { tl in
            let pulse = 0.5 + 0.5 * sin(tl.date.timeIntervalSinceReferenceDate * 3)
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 9).fill(Color.blue.opacity(0.85)).frame(width: 40, height: 40)
                    .overlay(Image(systemName: "hand.raised.fill").foregroundStyle(.white))
                RoundedRectangle(cornerRadius: 3).fill(Palette.ink.opacity(0.75)).frame(width: 190, height: 9)
                RoundedRectangle(cornerRadius: 3).fill(Palette.ink.opacity(0.75)).frame(width: 150, height: 9)
                RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 180, height: 7).padding(.top, 4)
                RoundedRectangle(cornerRadius: 3).fill(Palette.line).frame(width: 160, height: 7)
                Text(granted ? "✓" : L.t("onb.visual.allow")).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 200, height: 26).background(Capsule().fill(granted ? Palette.green : Color.blue))
                    .overlay(Capsule().strokeBorder(Palette.red.opacity(granted ? 0 : pulse), lineWidth: 3).padding(-5))
                    .padding(.top, 6)
                Capsule().fill(Palette.line).frame(width: 200, height: 26)
            }
            .padding(18)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.line))
            .overlay(alignment: .bottomTrailing) {
                if !granted {
                    Text(L.t("onb.screen.dialogHint")).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 5).background(Capsule().fill(Palette.red)).offset(x: 24, y: -42)
                }
            }
        }
    }
}

/// 系统设置里辅助功能列表的样子：Say Here 一行，开关打开。别的 App 名字跟界面语言走（和系统设置里显示的一样）
private struct SwitchVisual: View {
    var on: Bool
    var body: some View {
        VStack(spacing: 0) {
            row(name: L.t("onb.visual.scriptEditor"), on: true, highlight: false)
            Divider()
            row(name: "Say Here", on: on, highlight: true)
            Divider()
            row(name: L.t("onb.visual.terminal"), on: true, highlight: false)
        }
        .frame(width: 250)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.line))
    }
    private func row(name: String, on: Bool, highlight: Bool) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6).fill(highlight ? Palette.red : Palette.line).frame(width: 24, height: 24)
                .overlay(Image(systemName: highlight ? "waveform" : "app").font(.system(size: 11)).foregroundStyle(highlight ? Color.white : Palette.muted))
            Text(name).font(.system(size: 13, weight: highlight ? .semibold : .regular))
            Spacer()
            Capsule().fill(on ? Color.blue : Palette.line).frame(width: 34, height: 20)
                .overlay(Circle().fill(.white).padding(2).offset(x: on ? 7 : -7))
                .animation(.spring(response: 0.3), value: on)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(highlight && !on ? Palette.red.opacity(0.08) : Color.clear)
    }
}

/// 录制快捷键的键帽（默认 fn）：按下时下沉、变红
private struct KeyVisual: View {
    var down: Bool
    var body: some View {
        let key = Shortcuts.talk
        VStack(alignment: .leading, spacing: 4) {
            if key == .fn { Image(systemName: "globe").font(.system(size: 22)) }
            Text(key.display).font(.system(size: 30, weight: .medium)).lineLimit(1).minimumScaleFactor(0.4)
        }
        .foregroundStyle(down ? Color.white : Palette.ink)
        .frame(width: 118, height: 118, alignment: .bottomLeading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 22).fill(down ? Palette.red : Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Palette.line, lineWidth: 1))
        .shadow(color: .black.opacity(down ? 0.05 : 0.18), radius: down ? 2 : 10, y: down ? 1 : 7)
        .scaleEffect(down ? 0.94 : 1)
        .animation(.spring(response: 0.2, dampingFraction: 0.7), value: down)
    }
}

/// 怎么用：练习区。上面三个小任务（晃一晃、点一下、划选文字），做到一个打一个勾；
/// 区域里一段可以划选的文字和一个按钮，晃动用和录制时同一套检测、画同样的光迹，点击画同样的点击圈，划选后显示选中了什么。
/// 下面是灵敏度滑块（和 设置 → 鼠标指示 是同一个设置），边试边调。不录制、不截图
private struct LearnPointVisual: View {
    @ObservedObject var model: OnboardingModel
    @State private var sensitivity = PointerSensitivity.value
    @State private var selectionNote: (text: String, t: Double)?   // 右上角提示“认出来了：划选「…」”
    @State private var lastSelectAt = -Double.infinity   // 最近一次划选出文字的时刻：按住拖着划选不算“按住鼠标晃”

    var body: some View {
        let task = model.learnTask
        VStack(alignment: .leading, spacing: 0) {
            // 三个小标签是进度：当前这一样突出，做过的打勾，后面的淡
            HStack(spacing: 6) {
                chip(L.t("onb.learn.chipPoint"), .point)
                chip(L.t("onb.learn.chipClick"), .click)
                chip(L.t("onb.learn.chipSelect"), .select)
            }
            .padding(.bottom, 8)
            // 区域里只放当前这一样：要晃的空白区域（点阵）/ 要点的按钮 / 要划选的那句话，上面一行说要做什么
            PointerTryArea(height: 172, practice: true, dots: task == .point,
                           onPoint: { model.learnPointRecognized() },
                           onClick: { n in
                               model.learnClicked(button: false, count: n)
                               // 双击、三击选词：松开时右上角接着写“双击选中「…」”（和真的录制一样），不换成“点击”
                               if n >= 2, case .clickSelect = model.learnSeen { showNote(model.learnSeen) }
                           },
                           onPressedDrag: { wiggle, pressStart in model.learnPressedDrag(wiggle: wiggle, selected: lastSelectAt >= pressStart) },
                           note: selectionNote) {
                target(task)
                    .id(task)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 8) {
                Text(L.t("sensitivity.low")).font(.system(size: 11.5)).foregroundStyle(Palette.muted)
                Slider(value: Binding(get: { sensitivity }, set: { sensitivity = $0; PointerSensitivity.value = $0 }), in: 0...1)
                    .controlSize(.small).tint(Palette.ink)
                Text(L.t("sensitivity.high")).font(.system(size: 11.5)).foregroundStyle(Palette.muted)
            }
            .padding(.top, 10)
            Text(L.t("sensitivity.title") + " · " + PointerSensitivity.label(sensitivity))
                .font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(1).truncationMode(.tail)
                .padding(.top, 4)
        }
        .padding(14)
        .animation(.easeOut(duration: 0.25), value: model.learnTask)
        .animation(.easeOut(duration: 0.2), value: model.learnJustDone)
        .animation(.easeOut(duration: 0.2), value: model.learnPressedHint)
    }

    @ViewBuilder private func target(_ task: OnboardingModel.LearnTask) -> some View {
        VStack(spacing: 12) {
            switch task {
            case .point:
                IconView(icon: .pointer, size: 22, color: model.learnPressedHint ? Palette.red : MP.faint)
                // 按住鼠标晃了：那一行换成显眼的提示（和设置 → 鼠标指示里试验区的同一句）
                if model.learnPressedHint { pressedHint } else { instruction(L.t("onb.learn.doPoint")) }
            case .click:
                if model.learnPressedHint { pressedHint }   // 点一下、划选时按住晃了：提示放在说明上面
                instruction(L.t("onb.learn.doClick"))
                Button(L.t("onb.learn.sampleButton")) { model.learnClicked(button: true) }.buttonStyle(InkButtonStyle(small: true))
            case .select:
                if model.learnPressedHint { pressedHint }
                // 只有一行（两行太多）：这句说明本身就是要划选的那句
                selectableLine(L.t("onb.learn.doSelect")) { model.learnTextSelected($0, clickCount: $1) }
            case .done:
                // 做完以后练习区照样能玩：按住鼠标来回晃了也提示（放在最上面，勾先藏起来，放得下）
                if model.learnPressedHint {
                    pressedHint
                } else {
                    ZStack {
                        Circle().fill(Palette.green)
                        IconView(icon: .check, size: 11, color: .white, weight: 1.8)
                    }
                    .frame(width: 24, height: 24)
                }
                selectableLine(L.t("onb.learn.allDone")) { model.learnTextSelected($0, clickCount: $1) }   // 做完了这一句也能划选（用户想再玩一下）
            }
        }
        // 顶上留出右上角“认出来了：…”那一行，不压在文字上
        .padding(.horizontal, 18).padding(.top, 22).padding(.bottom, 8)
    }

    /// “不用按住鼠标，松开后晃一晃光标就行”：红色、带浅红底，很显眼
    private var pressedHint: some View {
        Text(L.t("main.ptr.tryPressed")).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.red)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.red.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.red.opacity(0.3), lineWidth: 1))
            .transition(.opacity)
    }

    /// 能划选的一行（和说明一样的字号、颜色，居中）：划选了两个字以上，右上角提示“认出来了：划选「…」”，再调 selected
    /// （带上选出这段字的那一下按下的连击数：双击、三击选词时文字框在按下的那一刻就选好了，这时的事件就是那一下按下；拖着划选是 1）
    private func selectableLine(_ text: String, selected: @escaping (String, Int) -> Void) -> some View {
        SelectableText(text: text, size: 13.5, weight: .medium, center: true) { s in
            if !s.isEmpty { lastSelectAt = Date().timeIntervalSinceReferenceDate }   // 按住拖着划选出了文字：这次按住不提示
            guard s.count >= 2 else { return }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            let e = NSApp.currentEvent
            let count = e.map { $0.type == .leftMouseDown || $0.type == .leftMouseUp ? max(1, $0.clickCount) : 1 } ?? 1
            showNote(count >= 2 ? .clickSelect(count: min(count, 3), text: t) : .select(t))
            selected(t, count)
        }
        .frame(height: 22)
    }

    /// 右上角“认出来了：…”写成和真的录制一样：划选「…」/ 双击（三击）选中「…」
    private func showNote(_ seen: OnboardingModel.LearnSeen) {
        func short(_ t: String) -> String { (t.count > 10 ? String(t.prefix(10)) + "…" : t).replacingOccurrences(of: "\n", with: " ") }
        let text: String
        switch seen {
        case .select(let t): text = L.t("main.ptr.trySelected", short(t))
        case .clickSelect(let c, let t): text = L.t("main.ptr.tryClickSelected", L.t(c >= 3 ? "act.tripleClick" : "act.doubleClick"), short(t))
        default: return
        }
        selectionNote = (text, Date().timeIntervalSinceReferenceDate)
    }

    private func instruction(_ text: String) -> some View {
        Text(text).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Palette.ink)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    private func chip(_ title: String, _ task: OnboardingModel.LearnTask) -> some View {
        let done = task.rawValue < model.learnTask.rawValue || (task == model.learnTask && model.learnJustDone)
        let current = task == model.learnTask && !done
        // 当前这一样：墨色实心（和语言那一步选中的标签一样）；做过的：绿勾；后面的：淡
        return HStack(spacing: 5) {
            ZStack {
                Circle().strokeBorder(done ? Color.clear : (current ? Palette.bg.opacity(0.8) : Palette.line), lineWidth: 1.2)
                if done {
                    Circle().fill(Palette.green)
                    IconView(icon: .check, size: 8, color: .white, weight: 1.6)
                }
            }
            .frame(width: 14, height: 14)
            Text(title).font(.system(size: 11.5, weight: done || current ? .semibold : .regular))
                .foregroundStyle(current ? Palette.bg : done ? Palette.ink : Palette.muted).lineLimit(1)
        }
        .padding(.horizontal, 9).frame(height: 24)
        .background(Capsule().fill(current ? Palette.ink : Palette.surface))
        .overlay(Capsule().strokeBorder(current ? Color.clear : Palette.line, lineWidth: 1))
        .opacity(done || current ? 1 : 0.55)
    }
}

/// “边说边指”左边那一块：跟着右边当前要练的那一样讲。晃一晃（和三样都做过之后）是“不用按住鼠标”（最容易做错的，带小动画）；
/// 点一下、划选是“照常…”（不是警告，用中性的样子）
private struct LearnTip: View {
    var task: OnboardingModel.LearnTask
    var body: some View {
        switch task {
        case .point, .done: NoHoldCallout()
        case .click: plain("cursorarrow.rays", L.t("onb.learn.tipClick"))
        case .select: plain("character.cursor.ibeam", L.t("onb.learn.tipSelect"))
        }
    }

    private func plain(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 20)).foregroundStyle(Palette.ink.opacity(0.7))
                .frame(width: 56, height: 40)
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.soft))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// 演示的 Tab（向导预览图用）
enum PasteLineDemoTab: Int { case ai, chat, doc }

/// “边说边指”：练习区认出一样以后，看看粘贴出来是什么样——跟着右边最近认出的那一样（晃一晃是“指着 …”、点一下是“点击 …”、
/// 划选是“划选 "…"”带上真的选中的字）。分几个 Tab：给 AI（带“> 指着 …（…截图：路径）”那一行）、
/// 聊天软件（Slack、飞书这类：只有说的话，标“（图1）”，截图跟在后面）、文档（备忘录、Word、微信这类：话和截图按顺序排）。
/// 都用真的生成函数做（SessionWriter.markdown、Clipboard.readableText、Clipboard.Rich），不手写样子：格式改了演示跟着变
private struct PasteLineDemo: View {
    enum Tab: Int, CaseIterable { case ai, chat, doc }
    typealias Seen = OnboardingModel.LearnSeen
    typealias Sample = (md: String, blocks: [[Clipboard.Line]])
    var seen: Seen
    @State private var tab: Tab = OnboardingPreview.demoTab.flatMap { Tab(rawValue: $0.rawValue) } ?? .ai

    /// 算过的示例（按 认出的那一样 + 界面语言）：重绘时不再重算，只在认出的动作变了（或换了语言）时算一次
    @MainActor private static var cache: [String: Sample] = [:]

    @MainActor static func sample(_ seen: Seen) -> Sample {
        let key = L.code + "\u{1}" + "\(seen)"
        if let s = cache[key] { return s }
        if cache.count > 16 { cache.removeAll() }   // 划选的字每次不一样：别越存越多
        let s = make(seen)
        cache[key] = s
        return s
    }

    /// 示例录制：在练习区里做了这一样、没说话（这一步用户只是动了鼠标，演示里不编一句话），
    /// 转写给空的，和真的录制没说话时一样。事件照真的录制时 InputTracker 填的造：
    /// 晃一晃是 point（指着的地方读不出名字）；点一下是 click（左键单击；点在按钮上时带元素名，和 AX.describeElement 一样写成
    /// “系统给的类型名「标题」”）；划选是 drag（选中的原文在截图那一项里，和 PostProcessor 一样）；
    /// 双击 / 三击选中是连击数 2 / 3 的 click，也带选中的原文（SessionWriter.describe 写成“双击选中 …”）
    @MainActor private static func make(_ seen: Seen) -> Sample {
        let dir = Storage.sessionsRoot.appendingPathComponent("…")
        var frame = KeyFrame(eventIndex: 0, file: dir.appendingPathComponent("1.jpg"))
        var ev: InputEvent
        switch seen {
        case .point:
            ev = InputEvent(kind: .point, t: 3, x: 0.5, y: 0.5)
            ev.endT = 4
        case .click(let button):
            ev = InputEvent(kind: .click, t: 3, x: 0.5, y: 0.6, button: "left", clickCount: 1)
            if button {
                let role = NSAccessibility.Role.button.description(with: nil) ?? ""
                ev.element = role.isEmpty ? "「\(L.t("onb.learn.sampleButton"))」" : "\(role)「\(L.t("onb.learn.sampleButton"))」"
            }
        case .select(let text):
            ev = InputEvent(kind: .drag, t: 3, x: 0.4, y: 0.5, button: "left")
            ev.endT = 4; ev.endX = 0.6; ev.endY = 0.5
            frame.selectedText = text
        case .clickSelect(let count, let text):
            // 双击 / 三击选中：和 InputTracker.addClick 一样是一个点击（连击数 2 / 3），选中的原文辅助功能读出来、放在截图那一项里
            ev = InputEvent(kind: .click, t: 3, x: 0.5, y: 0.5, button: "left", clickCount: count)
            frame.selectedText = text
        }
        ev.app = "Say Here"
        let md = SessionWriter.markdown(dir: dir, events: [ev], keep: [0], frames: [0: frame],
                                        transcript: TranscriptOutput(language: nil, model: "demo", prompt: nil, segments: []),
                                        transcriptError: nil)
        // 主目录写成 ~（演示里不露出用户名；真的粘贴照旧是完整路径）
        let shown = PasteController.withoutFooter(md.trimmingCharacters(in: .whitespacesAndNewlines))
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return (shown, Clipboard.parse(md))
    }

    /// 占位用的几样：高度取所有可能里最高的，换成别的一样时下面的字、左栏的标题都不跳
    /// （划选最多选中练习区里那一整句：拿两句整句占位）
    @MainActor private static var reserve: [Seen] {
        let lines = [L.t("onb.learn.doSelect"), L.t("onb.learn.allDone")]
        return [.point, .click(button: true)] + lines.map { .select($0) } + lines.map { .clickSelect(count: 3, text: $0) }
    }

    var body: some View {
        let sample = Self.sample(seen)
        VStack(alignment: .leading, spacing: 7) {
            // 标题一行、三个 Tab 一行：有的语言标题和 Tab 名都长，放一行放不下
            Text(L.t("onb.learn.demoTitle")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.muted)
            HStack(spacing: 6) { ForEach(Tab.allCases, id: \.self) { t in chip(t) } }
            // 三个 Tab、三样动作一样高（取最高的那个，看不见的只占位）：换 Tab、换一样时下面的字不跳
            ZStack(alignment: .topLeading) {
                ForEach(Tab.allCases, id: \.self) { t in
                    ForEach(Array(Self.reserve.enumerated()), id: \.offset) { _, s in
                        preview(t, Self.sample(s), kind: s).hidden().accessibilityHidden(true)
                    }
                    preview(t, sample, kind: seen).opacity(t == tab ? 1 : 0).accessibilityHidden(t != tab)
                }
            }
            // 演示里只有那一下操作、没有话（这一步用户只动了鼠标）：框收小一点，内边距也略收
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
            ZStack(alignment: .topLeading) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Text(note(t)).font(.system(size: 12.5)).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(t == tab ? 1 : 0).accessibilityHidden(t != tab)
                }
            }
        }
    }

    private func label(_ t: Tab) -> String {
        switch t {
        case .ai: return L.t("onb.learn.demoTabAI")
        case .chat: return L.t("onb.learn.demoTabChat")
        case .doc: return L.t("onb.learn.demoTabDoc")
        }
    }

    private func note(_ t: Tab) -> String {
        switch t {
        case .ai: return L.t("onb.learn.demoNoteAI")
        case .chat: return L.t("onb.learn.demoNoteChat")
        case .doc: return L.t("onb.learn.demoNoteDoc")
        }
    }

    private func chip(_ t: Tab) -> some View {
        let on = t == tab
        return Button { tab = t } label: {
            Text(label(t)).font(.system(size: 11.5, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(on ? Palette.bg : Palette.ink.opacity(0.75))
                .padding(.horizontal, 9).frame(height: 22)
                .background(Capsule().fill(on ? Palette.ink : Color.clear))
                .overlay(Capsule().strokeBorder(on ? Color.clear : Palette.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func preview(_ t: Tab, _ sample: Sample, kind: Seen) -> some View {
        switch t {
        case .ai:
            // 给 Agent 的版本就是 session.md 原文（最后那句读法说明不放：每次都一样，不是这里要看的）
            Text(sample.md).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
        case .chat:
            // 聊天软件：给人看的文字（句子里标“（图1）”），截图作为附件跟在后面
            VStack(alignment: .leading, spacing: 6) {
                Text(Clipboard.readableText(sample.blocks)).font(.system(size: 12.5)).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ForEach(Array(sample.blocks.flatMap { $0.compactMap(\.image) }.enumerated()), id: \.offset) { _ in
                        DemoShot(kind: kind).frame(width: 50, height: 36)
                    }
                }
            }
        case .doc:
            // 文档：说的话和截图按原顺序交错（不写“指着”“点击”这些操作描述）
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Clipboard.Rich(blocks: sample.blocks).pieces.enumerated()), id: \.offset) { _, piece in
                    switch piece {
                    case .text(let s): Text(s).font(.system(size: 12.5)).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                    case .image: DemoShot(kind: kind).frame(width: 80, height: 50)
                    }
                }
            }
        }
    }
}

/// 演示里的小截图，跟着认出的那一样画（和录制时截图里画的一样）：
/// 晃一晃是点阵上一道激光笔的轨迹（越新越粗，停下的地方一个亮点）；点一下是点击圈（点在按钮上时连按钮一起）；
/// 划选是一行字里选中的一段（双击、三击选中再加一个点击圈）
private struct DemoShot: View {
    var kind: OnboardingModel.LearnSeen = .point
    var body: some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size)
            ctx.fill(Path(roundedRect: r, cornerRadius: 6), with: .color(Palette.soft))
            switch kind {
            case .point:
                for x in stride(from: 6.0, to: size.width, by: 7) {
                    for y in stride(from: 6.0, to: size.height, by: 7) {
                        ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.2, height: 1.2)), with: .color(Palette.muted.opacity(0.35)))
                    }
                }
                func p(_ s: Double) -> CGPoint {
                    CGPoint(x: size.width * 0.5 + 13 * sin(s * 7.3) + 5 * sin(s * 13), y: size.height * 0.5 + 6 * cos(s * 9.1))
                }
                let n = 24, t = 1.0
                for i in 0..<n {
                    let a = t - 0.6 * Double(n - i) / Double(n), b = t - 0.6 * Double(n - i - 1) / Double(n)
                    var path = Path(); path.move(to: p(a)); path.addLine(to: p(b))
                    ctx.stroke(path, with: .color(Palette.red.opacity(0.25 + 0.75 * Double(i) / Double(n))),
                               style: StrokeStyle(lineWidth: 0.5 + 2 * Double(i) / Double(n), lineCap: .round))
                }
                let head = p(t)
                ctx.fill(Path(ellipseIn: CGRect(x: head.x - 2, y: head.y - 2, width: 4, height: 4)), with: .color(Palette.red))
            case .click(let button):
                // 点在“提交”按钮上：画那个按钮（墨色胶囊）；点在空白处：只有点击圈（和录制时的点击标记同色）
                let bw = size.width * 0.46, bh = max(8, size.height * 0.24)
                let b = CGRect(x: (size.width - bw) / 2, y: (size.height - bh) / 2, width: bw, height: bh)
                if button {
                    ctx.fill(Path(roundedRect: b, cornerRadius: bh / 2), with: .color(Palette.ink))
                    ctx.fill(Path(roundedRect: b.insetBy(dx: bw * 0.28, dy: bh * 0.4), cornerRadius: 1), with: .color(Palette.bg.opacity(0.8)))
                }
                let c = CGPoint(x: b.midX + (button ? bw * 0.12 : 0), y: b.midY), cr = bh * 0.9
                ctx.stroke(Path(ellipseIn: CGRect(x: c.x - cr, y: c.y - cr, width: cr * 2, height: cr * 2)),
                           with: .color(Color(nsColor: PointerOverlay.mark)), lineWidth: 1.6)
            case .select, .clickSelect:
                // 一行字（灰条），中间一段选中：选中色盖在字上面（半透明，透出下面的字），不是从色块中间横穿过去
                let lh = max(3, size.height * 0.09), x0 = size.width * 0.14, x1 = size.width * 0.86
                let y = size.height * 0.5 - lh / 2
                ctx.fill(Path(roundedRect: CGRect(x: x0, y: y, width: x1 - x0, height: lh), cornerRadius: lh / 2),
                         with: .color(Palette.muted.opacity(0.55)))
                for (dy, w) in [(-2.6, 0.8), (2.6, 0.6)] {
                    ctx.fill(Path(roundedRect: CGRect(x: x0, y: y + lh * dy, width: (x1 - x0) * w, height: lh), cornerRadius: lh / 2),
                             with: .color(Palette.muted.opacity(0.25)))
                }
                let sel = CGRect(x: x0 + (x1 - x0) * 0.3, y: y - lh * 0.7, width: (x1 - x0) * 0.42, height: lh * 2.4)
                ctx.fill(Path(roundedRect: sel, cornerRadius: 1.5), with: .color(Color(nsColor: .selectedTextBackgroundColor).opacity(0.75)))
                if case .clickSelect = kind {
                    // 双击 / 三击：选中的那段上一个点击圈
                    let cr = lh * 2.2
                    ctx.stroke(Path(ellipseIn: CGRect(x: sel.midX - cr, y: sel.midY - cr, width: cr * 2, height: cr * 2)),
                               with: .color(Color(nsColor: PointerOverlay.mark)), lineWidth: 1.4)
                }
            }
            ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 6), with: .color(Palette.line), lineWidth: 1)
        }
    }
}

/// 可以划选的一段文字（系统的文本视图：和在别的 App 里划选的手感一样），选中变化时回调选中的内容
private struct SelectableText: NSViewRepresentable {
    var text: String
    var size: CGFloat = 12.5
    var weight: NSFont.Weight = .regular
    var color: NSColor = .labelColor
    var center = false
    var onSelect: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    func makeNSView(context: Context) -> NSTextView {
        let tv = NSTextView(frame: .zero)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        if center { para.alignment = .center }
        tv.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: para,
        ]))
        tv.delegate = context.coordinator
        return tv
    }

    func updateNSView(_ tv: NSTextView, context: Context) { context.coordinator.onSelect = onSelect }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onSelect: (String) -> Void
        init(onSelect: @escaping (String) -> Void) { self.onSelect = onSelect }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let r = tv.selectedRange()
            onSelect(r.length > 0 ? (tv.string as NSString).substring(with: r) : "")
        }
    }
}

/// 登录这一步“帮助改进”的一行（不单独占一步、不弹卡片）：
/// 整页宽、在“返回 / 继续”上面，一个小开关加一句话，句末是“了解详情 ›”（弹出全文）。不放底色卡片；字的大小、颜色和这一页的说明一样
/// （合规：不显眼，但不能比别的说明字更淡更小），开关不用滚动就看得见。
/// 开关一开始：后台说这个账号可以默认开、而且这台 Mac 的系统地区在默认开的地方（美国、日本、香港、新西兰，Contribute.defaultOn）才开着，
/// 别处关着。
/// 开着、窗口在屏幕上露出来就记下告知过（Contribute.rowShown，之后点不点“继续”都算），没关就按默认开传；
/// 自己打开：按同意记（文案版本、时间、source row）；
/// 关着：不传。免费版在这台 Mac 上转写、录制本来就不传：照实写一句（开关照样能开，升级以后才传）
private struct ImproveRow: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var account = Account.shared
    @State private var details = false
    @State private var window = WindowBox()   // 这一行所在的窗口：露出来了才算看到

    var body: some View {
        let on = Contribute.switchOn
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { on }, set: { v in
                Contribute.choose(v, source: "row")
                model.objectWillChange.send()
                Prefs.shared.changed()   // 设置页的开关跟着变
            }))
            .toggleStyle(.switch).labelsHidden().controlSize(.mini).tint(Palette.ink)
            .accessibilityLabel(L.t("onb.improve.title"))
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                // 和 StepText 的说明一样：15 号、muted
                Text(ImproveText.withMore(L.t("onb.improve.row"))).font(.system(size: 15)).foregroundStyle(Palette.muted).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .tint(Palette.red)
                    .environment(\.openURL, OpenURLAction { _ in details = true; return .handled })
                    .popover(isPresented: $details, arrowEdge: .top) { ImproveDetails().frame(width: 400, height: 440) }
                if account.plan?.isFree == true {
                    Text(L.t("contribute.free")).font(.system(size: 15)).foregroundStyle(Palette.muted).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 开着（默认开、没选过）、窗口在屏幕上露出来：记下告知过（Contribute.rowShown），之后点“继续”还是直接关窗口都算。
        // 窗口在后面、被挡住时出现的：等它露出来再记。后台的 contrib_default 晚到、这一行从关变成开的，从那时算；换了账号，按新账号再记
        .background(WindowReader(box: window) { recordIfSeen() })
        .task(id: "\(on) \(account.user?.id ?? "")") { recordIfSeen() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in recordIfSeen() }
    }

    private func recordIfSeen() {
        guard Contribute.switchOn, Contribute.onScreen(window.view) else { return }
        Contribute.rowShown(source: "row")
    }
}

/// “帮助改进”那一句说明，句末接一个“了解详情 ›”链接（点了弹出全文，见 ImproveDetails）。用 openURL 接住这个链接（不真的打开网址）
enum ImproveText {
    static let detailsURL = URL(string: "sayhere-help-improve:details")!
    static func withMore(_ sentence: String) -> AttributedString {
        var a = AttributedString(sentence + " ")
        // 链接自己不折行（日语等会在字中间断开：“詳しく見 / る”）：字和字之间插 WORD JOINER，“›”前面用不断行空格
        let label = L.t("onb.improve.more").map(String.init).joined(separator: "\u{2060}") + "\u{00A0}→"   // 末尾带箭头
        var more = AttributedString(label)
        more.link = detailsURL
        a.append(more)
        return a
    }
}

/// “帮助改进”那一行的“了解详情”（弹出框）：做什么用，会上传什么、打开之前、怎么存放、随时可以关（审定的全文，以前同意窗口里的那些）。
/// onb.improve.body 两句：第一句做什么用，第二句“只由我们和我们的服务商用于这一目的”
/// 最后是官网隐私政策里那一节的链接
/// 放不下就在框里滚动（滚动条一直显示，看得出下面还有）；scroll false：截图预览里全文画出来
struct ImproveDetails: View {
    var scroll = true
    var body: some View {
        if scroll { ScrollView { rows }.scrollIndicators(.visible) } else { rows }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.t("onb.improve.title")).font(.system(size: 14, weight: .semibold))
            Text(L.t("onb.improve.body")).font(.system(size: 12)).foregroundStyle(Palette.muted).lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
            row("waveform", L.t("onb.improve.whatTitle"), L.t("onb.improve.what"))
            row("hand.raised", L.t("onb.improve.beforeTitle"), L.t("onb.improve.before"))
            row("lock.shield", L.t("onb.improve.privacyTitle"), L.t("onb.improve.privacy"))
            row("slider.horizontal.3", L.t("onb.improve.changeTitle"), L.t("onb.improve.change"))
            // 最后一个看得见的链接：官网隐私政策里“帮助改进”那一节（按界面语言）
            Link(destination: Backend.sitePage("privacy/", anchor: "privacy.improve")) {
                Text(L.t("onb.improve.policyLink") + " →").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.red)
            }
            .buttonStyle(.plain).padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Palette.red).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 12)).foregroundStyle(Palette.muted).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct GlobeVisual: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            let words = ["Hello", "你好", "こんにちは", "Hola", "Bonjour", "안녕하세요", "Hallo", "Olá"]
            ZStack {
                Image(systemName: "globe").font(.system(size: 64, weight: .light)).foregroundStyle(Palette.muted)
                ForEach(words.indices, id: \.self) { i in
                    let a = t * 0.35 + Double(i) / Double(words.count) * 2 * .pi
                    Text(words[i]).font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Palette.surface))
                        .overlay(Capsule().strokeBorder(Palette.line))
                        .offset(x: 112 * cos(a), y: 92 * sin(a))
                }
            }
        }
    }
}

/// 试一次：一张示例网页（价格页，三个方案里中间那个“选择”按钮低了一截，和官网演示是同一个例子），
/// 用户可以就指着它说“这个按钮比另外两个低，把它对齐”
private struct TryPageVisual: View {
    // 浏览器顶栏的红黄绿三个点；三张卡片各有一点颜色：基础版素色、专业版信号红（推荐，按钮实心）、团队版蓝色，都很淡
    /// 在示例网页上按下了鼠标：多半是以为“指”要按住（QQ 群里的真实用户就是按住鼠标晃），或者想把按钮拖正
    /// （反馈：“那个向上挪动按钮，会拖着窗口”）。一按下就提示不用按住（以前要拖出 6pt 才提示，按在文字上的根本看不到），松手 3.5 秒后收起
    @StateObject private var press = PagePress()

    var body: some View {
        page
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { press.frame = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in press.frame = f }
            })
            .onAppear { press.start() }
            .onDisappear { press.stop() }
            .overlay(alignment: .top) {
                // 盖在浏览器顶栏上，不挡要指的那几个按钮；和左边那一块说的是同样两句
                if press.shown {
                    HStack(spacing: 9) {
                        Image(systemName: "hand.raised.fill").font(.system(size: 14))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L.t("onb.noHold.title")).font(.system(size: 13, weight: .semibold))
                            Text(L.t("onb.noHold.sub")).font(.system(size: 12)).opacity(0.9)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.red))
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                    .padding(.horizontal, 20).padding(.top, 8)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
    }

    private var page: some View {
        VStack(spacing: 0) {
            // 浏览器顶栏
            HStack(spacing: 6) {
                ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.78, blue: 0.25)],
                        id: \.self) { c in Circle().fill(c.opacity(0.9)).frame(width: 8, height: 8) }
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill").font(.system(size: 7.5))
                    Text("/pricing").font(.system(size: 11, design: .monospaced))
                }
                .foregroundStyle(Palette.muted)
                .padding(.horizontal, 10).frame(height: 20).background(Capsule().fill(Palette.soft)).padding(.leading, 8)
                Spacer()
            }
            .padding(.horizontal, 12).frame(height: 34)
            Rectangle().fill(Palette.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 12) {
                Text(L.t("onb.try.pageTitle")).font(.system(size: 13, weight: .semibold)).padding(.leading, 2)
                HStack(alignment: .top, spacing: 6) {
                    plan(L.t("onb.try.planA"), "$9", L.t("onb.try.planADesc"), tint: nil, lower: false)
                    plan(L.t("onb.try.planB"), "$19", L.t("onb.try.planBDesc"), tint: Palette.red, lower: true)
                        .overlay(alignment: .top) {
                            Text(L.t("onb.try.popular")).font(.system(size: 9.5, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                                .padding(.horizontal, 7).frame(height: 16).background(Capsule().fill(Palette.red)).fixedSize()
                                .offset(y: -8)
                        }
                    plan(L.t("onb.try.planC"), "$49", L.t("onb.try.planCDesc"), tint: Palette.blue, lower: false)
                }
            }
            .padding(10)
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.line))
        .padding(12)   // 铺满右边这一块（以前只有 270 宽，下面还一直放着录音胶囊）
    }

    /// tint：这张卡片的颜色（底色、价格、按钮跟着变）；nil 是素色。lower：按钮低了一截（要指着说的那一个，按钮实心）
    private func plan(_ name: String, _ price: String, _ desc: String, tint: Color?, lower: Bool) -> some View {
        let accent = tint ?? Palette.ink
        return VStack(alignment: .leading, spacing: 6) {
            // 真的文字（系统文本视图），录制时可以划选，和在别的 App 里一样
            SelectableText(text: name, size: 12, color: .secondaryLabelColor) { _ in }.frame(height: 18)   // 印地语要 18
            Text(price).font(.system(size: 22, weight: .semibold)).foregroundStyle(accent)
            // 说明最多三行（德语、俄语、法语等两行放不下）
            SelectableText(text: desc, size: 11.5, color: .secondaryLabelColor) { _ in }.frame(height: 48)
            // 示例网页里的按钮：要做的是指着它说，不是点它（这一步右下角只有不显眼的“暂时跳过”，不会抢）
            Text(L.t("onb.try.planButton")).font(.system(size: 12, weight: .semibold)).foregroundStyle(lower ? .white : accent)
                .frame(maxWidth: .infinity).frame(height: 28)
                .background(Capsule().fill(lower ? accent : Palette.surface))
                .overlay(Capsule().strokeBorder(lower ? Color.clear : accent.opacity(tint == nil ? 0.35 : 0.5), lineWidth: 1.2))
                .padding(.top, lower ? 22 : 6)   // 这一个低了一截：可以指着它说
        }
        .padding(8)   // 卡片窄：德语“Zum Ausprobieren”这种长词才放得下一行
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.map { $0.opacity(0.08) } ?? Palette.soft.opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(tint.map { $0.opacity(lower ? 0.45 : 0.2) } ?? Color.clear, lineWidth: 1))
    }
}

/// 示例网页上有没有按下鼠标：用本 App 的鼠标事件看（按在卡片里的文字上时，系统文本视图先收到事件，SwiftUI 的手势收不到）。
/// frame 是示例网页在窗口里的位置（SwiftUI 的全局坐标，左上角为原点）
@MainActor private final class PagePress: ObservableObject {
    @Published var shown = OnboardingPreview.pressed
    var frame = CGRect.zero
    nonisolated(unsafe) private var monitor: Any?   // deinit 里也要拿掉（deinit 不在主线程的隔离里）
    private var hideToken = 0

    deinit { if let m = monitor { NSEvent.removeMonitor(m) } }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
            return e
        }
    }

    func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }

    private func handle(_ e: NSEvent) {
        if e.type == .leftMouseDown {
            // 只看向导窗口里的点击：别的 Say Here 窗口（结果卡片、主窗口）里落在同一块坐标上的不算
            guard let content = e.window?.contentView, content is NSHostingView<OnboardingView> else { return }
            var p = content.convert(e.locationInWindow, from: nil)
            if !content.isFlipped { p.y = content.bounds.height - p.y }
            guard frame.contains(p) else { return }
            hideToken += 1   // 又按下了：上一次松手时排的“收起”作废
            if !shown { withAnimation(.easeOut(duration: 0.15)) { shown = true } }
        } else if shown {
            hideToken += 1
            let token = hideToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, token == self.hideToken else { return }
                    withAnimation(.easeOut(duration: 0.3)) { self.shown = false }
                }
            }
        }
    }
}

/// “不用按住鼠标”：边说边指、试一次两步里最容易做错的一点（测试用户、QQ 群里的真实用户都按住鼠标晃）。
/// 不是一行灰字：淡红底的一块，左边一个小动画
/// （只有光标在晃、带和录制时一样颜色的光迹，没有按下去的动作），右边粗体一句“不用按住鼠标”、下面一行“晃一晃光标就行”
private struct NoHoldCallout: View {
    var body: some View {
        HStack(spacing: 12) {
            WiggleDemo().frame(width: 56, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.t("onb.noHold.title")).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.red)
                Text(L.t("onb.noHold.sub")).font(.system(size: 12.5)).foregroundStyle(Palette.ink.opacity(0.75))
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.red.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.red.opacity(0.28), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// 一个光标来回晃几下、停一停，循环（2 秒一轮：晃 1.3 秒、停 0.7 秒）；晃的时候拖着一小段光迹
private struct WiggleDemo: View {
    static let period = 2.0, moving = 1.3

    /// 一轮里第 u 秒光标离中心的位置：左右晃、带一点上下，开头结尾慢慢起停
    static func offset(_ u: Double) -> CGPoint {
        guard u >= 0, u < moving else { return .zero }
        let e = sin(Double.pi * u / moving)
        return CGPoint(x: 11 * e * sin(2 * .pi * 2.4 * u), y: 3 * e * sin(2 * .pi * 4.8 * u + 0.6))
    }

    var body: some View {
        TimelineView(.animation) { tl in
            let t = OnboardingPreview.frozenTime ?? tl.date.timeIntervalSinceReferenceDate
            let u = t.truncatingRemainder(dividingBy: Self.period)
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2 - 3, y: size.height / 2 - 6)
                let color = Color(nsColor: PointerColor.current.color)
                // 光迹：最近 0.22 秒走过的位置，越旧越细、越淡
                let steps = 12
                for k in stride(from: steps, to: 0, by: -1) {
                    let a = u - Double(k) * 0.018, b = u - Double(k - 1) * 0.018
                    guard a >= 0, b < Self.moving else { continue }
                    let p = Self.offset(a), q = Self.offset(b)
                    var seg = Path()
                    seg.move(to: CGPoint(x: c.x + p.x, y: c.y + p.y))
                    seg.addLine(to: CGPoint(x: c.x + q.x, y: c.y + q.y))
                    let w = 1 - Double(k) / Double(steps + 1)
                    ctx.stroke(seg, with: .color(color.opacity(0.85 * w)), style: StrokeStyle(lineWidth: 1 + 2.5 * w, lineCap: .round))
                }
                // 光标：系统箭头的样子（黑底白边），尖端在当前位置
                let o = Self.offset(u)
                let tip = CGPoint(x: c.x + o.x, y: c.y + o.y)
                var arrow = Path()
                for (i, v) in [(0.0, 0.0), (0, 13), (3.3, 10), (5.6, 15), (7.7, 14.1), (5.4, 9.3), (9.6, 9.3)].enumerated() {
                    let pt = CGPoint(x: tip.x + v.0, y: tip.y + v.1)
                    if i == 0 { arrow.move(to: pt) } else { arrow.addLine(to: pt) }
                }
                arrow.closeSubpath()
                ctx.stroke(arrow, with: .color(.white), style: StrokeStyle(lineWidth: 2.2, lineJoin: .round))
                ctx.fill(arrow, with: .color(.black))
            }
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
        .accessibilityHidden(true)
    }
}

/// “说话打字”右边：一个聊天窗口。对方问了一句；下面的输入框是真的（系统文本视图，光标已经在里面）。
/// 录制时输入框描红、显示“正在听”；说完松开，字写进框里，框上贴一张“打出来了”。点发送或按回车，变成自己的一条气泡
private struct DictateVisual: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        let typed = (model.holdDone || model.tapDone) && !model.dictText.isEmpty
        VStack(spacing: 0) {
            header
            Rectangle().fill(Palette.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 8) {
                bubble(L.t("onb.dict.chatAsk"), mine: false)
                if let last = model.dictSent.last {
                    bubble(last, mine: true).transition(.scale(scale: 0.9, anchor: .bottomTrailing).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                if !model.holdDone && !model.tapDone && model.dictSent.isEmpty { hint.transition(.opacity) }
            }
            .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            composer(typed: typed).padding(.horizontal, 12).padding(.bottom, 12)
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(12)
        .animation(.easeOut(duration: 0.15), value: model.listening)
    }

    private var header: some View {
        let name = L.t("onb.dict.chatName")
        return HStack(spacing: 9) {
            Text(String(name.prefix(1))).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(LinearGradient(colors: [Color(red: 0.42, green: 0.62, blue: 0.98), Color(red: 0.32, green: 0.47, blue: 0.9)],
                                                         startPoint: .top, endPoint: .bottom)))
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(Palette.green).frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(Palette.surface, lineWidth: 1.5)).offset(x: 1, y: 1)
                }
            Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14).frame(height: 46)
    }

    private func bubble(_ text: String, mine: Bool) -> some View {
        HStack {
            if mine { Spacer(minLength: 40) }
            Text(text).font(.system(size: 13)).lineSpacing(1.5).lineLimit(3)
                .foregroundStyle(mine ? Palette.bg : Palette.ink)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(mine ? Palette.ink : Palette.soft))
                .fixedSize(horizontal: false, vertical: true)
            if !mine { Spacer(minLength: 40) }
        }
    }

    /// 读哪句：故意带一处改口，打出来的是改过的那句（一眼看出不是逐字照抄）
    private var hint: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L.t("onb.dict.sayLabel")).font(.system(size: 11.5)).foregroundStyle(Palette.muted)
            Text(L.t("onb.dict.say")).font(.system(size: 13, weight: .medium)).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 11).padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) { Capsule().fill(Palette.red).frame(width: 3) }
        .padding(.horizontal, 2)
    }

    private func composer(typed: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            ZStack(alignment: .topLeading) {
                PracticeField(text: $model.dictText) { model.sendDictation() }
                if model.dictText.isEmpty {
                    Group {
                        if model.listening {
                            HStack(spacing: 7) {
                                ListeningBars()
                                Text(L.t("onb.dict.listening")).foregroundStyle(Palette.red)
                            }
                        } else {
                            KeyText(text: L.t("onb.dict.placeholder", Shortcuts.talk.display), size: 13).foregroundStyle(Palette.muted)
                        }
                    }
                    .font(.system(size: 13)).padding(.top, 4).allowsHitTesting(false)
                }
            }
            Button { model.sendDictation() } label: {
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.bg)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(model.dictText.isEmpty ? Palette.line : Palette.ink))
            }
            .buttonStyle(.plain).disabled(model.dictText.isEmpty)
        }
        .padding(.leading, 12).padding(.trailing, 7).padding(.vertical, 7)
        .frame(height: 64)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.bg))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(model.listening ? Palette.red : Palette.line, lineWidth: model.listening ? 1.5 : 1))
        .overlay(alignment: .topTrailing) {
            if typed {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy))
                    Text(L.t("onb.dict.sticker")).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                }
                .foregroundStyle(.white).padding(.horizontal, 10).frame(height: 24)
                .background(Capsule().fill(Palette.green))
                .rotationEffect(.degrees(-4)).offset(x: -10, y: -13)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
    }
}

/// 输入框里“正在听”前面的几根小声波条
private struct ListeningBars: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(Palette.red).frame(width: 2.5, height: 4 + 8 * abs(sin(t * 6 + Double(i) * 0.9)))
                }
            }
            .frame(height: 13)
        }
    }
}

/// 练习用的输入框（系统文本视图，和别的 App 里的输入框一样能粘贴、能改）：出现时把光标放进来，
/// 松开录制键后粘贴进来的字就落在这里。回车 = 发送（Shift+回车换行）
private struct PracticeField: NSViewRepresentable {
    @Binding var text: String
    var onSend: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onSend: onSend) }
    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSTextView.scrollableTextView()
        sv.drawsBackground = false; sv.hasVerticalScroller = false; sv.borderType = .noBorder
        let tv = sv.documentView as! NSTextView
        tv.font = .systemFont(ofSize: 13); tv.textColor = .labelColor
        tv.drawsBackground = false; tv.isRichText = false; tv.allowsUndo = true
        tv.textContainerInset = NSSize(width: 0, height: 4); tv.textContainer?.lineFragmentPadding = 0
        tv.string = text; tv.delegate = context.coordinator
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        return sv
    }
    func updateNSView(_ sv: NSScrollView, context: Context) {
        context.coordinator.onSend = onSend
        guard let tv = sv.documentView as? NSTextView, tv.string != text else { return }
        tv.string = text
        tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        tv.scrollToEndOfDocument(nil)
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var onSend: () -> Void
        init(text: Binding<String>, onSend: @escaping () -> Void) { self.text = text; self.onSend = onSend }
        func textDidChange(_ n: Notification) { if let tv = n.object as? NSTextView { text.wrappedValue = tv.string } }
        func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
            guard sel == #selector(NSResponder.insertNewline(_:)), !(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false) else { return false }
            onSend()
            return true
        }
    }
}

private struct PillVisual: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            VStack(spacing: 18) {
                RoundedRectangle(cornerRadius: 10).fill(Palette.surface).frame(width: 240, height: 46)
                    .overlay(alignment: .leading) {
                        HStack(spacing: 2) {
                            Text("|").font(.system(size: 16)).opacity(sin(t * 6) > 0 ? 1 : 0)
                        }.padding(.leading, 14)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.red.opacity(0.6), lineWidth: 1.5))
                KeyVisual(down: sin(t * 1.6) > 0).scaleEffect(0.55).frame(height: 90)
                MiniPill(t: t)
            }
        }
    }
}

private struct SuccessVisual: View {
    @State private var shown = false
    var body: some View {
        Image(systemName: "checkmark.circle.fill").font(.system(size: 86)).foregroundStyle(Palette.green)
            .scaleEffect(shown ? 1 : 0.5).opacity(shown ? 1 : 0)
            .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.6)) { shown = true } }
    }
}

// MARK: - 辅助功能：拖图标的小窗

private struct AccessibilityDropView: View {
    var close: () -> Void
    var body: some View {
        HStack(spacing: 14) {
            DragIcon().frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(L.t("onb.ax.dragTitle")).font(.system(size: 13, weight: .semibold))
                Text(L.t("onb.ax.dragBody")).font(.system(size: 11)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
            }
            Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold)).foregroundStyle(Palette.red)
        }
        .padding(16)
        .frame(width: 340, height: 108)
        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.bg))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.line))
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.muted)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(6).help(L.t("main.banner.close")).accessibilityLabel(L.t("main.banner.close"))
        }
        .foregroundStyle(Palette.ink)
    }
}

/// 可以拖走的 App 图标：拖进系统设置的辅助功能列表，等于把 Say Here 加进去
private struct DragIcon: NSViewRepresentable {
    func makeNSView(context: Context) -> DragIconView { DragIconView() }
    func updateNSView(_ nsView: DragIconView, context: Context) {}
}

final class DragIconView: NSView, NSDraggingSource {
    private let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    override func draw(_ dirtyRect: NSRect) { icon.draw(in: bounds) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
