import AppKit
import AVFoundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum State { case idle, starting, recording(Date), stopping, processing(String) }

    private var statusItem: NSStatusItem!
    private var state: State = .idle { didSet { refreshUI(); updatePill(); stateChangedAt = ProcessInfo.processInfo.systemUptime } }
    private var stateChangedAt = 0.0   // 自动更新：录完 20 秒内不重启（见 Updater.start 那里）
    private var recorder: ScreenRecorder?
    private var tracker: InputTracker?
    private var cloud: CloudTranscriber?   // 云端实时转写：录制时边录边转
    /// 按下快捷键那一刻开始的读屏（见 ScreenContext）：开流的配置等它，停止后拼音兜底用
    private var keyDownContext: ScreenContextRead?
    /// 按下快捷键的时刻：到录屏开始（t0）、到第一段麦克风采样各隔了多久，录完记进诊断
    private var keyDownAt: CFTimeInterval = 0
    private var liveShots: LiveShots?   // 录制时就截图、OCR，停止后少等几秒
    private var screenShots: ScreenShots?   // 别的屏幕上的操作：单独截的图（MultiScreen.swift）
    private var liveTimer: Timer?
    private var localStream: LocalStreamTranscriber?   // 本地转写（模型已下载时）：同样边录边转
    private var sessionDir: URL?
    private var startedAt = Date()
    private var tickTimer: Timer?
    private var hotKey: HotKey?
    private var pasteLastKey: HotKey?   // 粘贴上一次的结果（默认 ⌃⌥V）
    private let fnKey = FnKey()
    private let mouseKey = MouseTalkKey()   // 鼠标中键 / 侧键按住说话（设置里选，默认关）
    private var stopWhenStarted = false   // 还在启动时就要求结束（按住 fn 很快松开）
    private var cancelWhenStarted = false // 还在启动时就点了取消：启动完立刻丢掉
    private var lastSessionMD: URL?
    private var flash = false   // 刚完成：顶栏图标短暂显示对勾

    /// 登录网页完成后跳回 sayhere://auth?code=…（测试版 sayhere-test://auth）；付完款从网页回来 sayhere://account（见 Account）
    func application(_ application: NSApplication, open urls: [URL]) {
        guard Features.account else { return }
        for url in urls { Account.shared.handle(url) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        WebAXSession.shared.restoreNow()
        AudioDucker.shared.restore()   // 录音中退出：把调低的音量还回去
        // 跟踪中学到、还没定下来的词：不成立的拿掉，成立的定下来。放在最后：等词表写进文件最多要 2 秒（钥匙串弹框时），不能拖住还音量
        CorrectionLearner.shared.settleNow()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 从安装盘打开：先移到应用程序文件夹；已经有一个在运行：交给它（见 AppInstall）
        if AppInstall.handleLaunch() { return }
        Telemetry.appLaunched()   // 匿名统计：启动事件、发出上次没发完的、开始收闪退 / 卡死（设置里可关）
        AudioDucker.shared.restore()   // 上次录音中崩了：把调低的系统音量还回去（之后没人动过才还）
        WebAXSession.shared.restoreLeftovers()   // 上次闪退、被强制退出：给别的 App 打开的网页辅助功能树还开着的关回去
        if Features.account {
            // 登录了的话核对一下登录状态和套餐（之后每天一次）。录制 / 整理中不弹登录、升级窗口，空闲了再弹
            // 和自动更新一样：录制 / 整理中、结果卡片开着、刚录完不到 20 秒（正在粘贴、用户还在看）都不弹窗口
            Account.shared.isBusy = { [weak self] in
                guard let self else { return false }
                if case .idle = self.state {} else { return true }
                if NSApp.windows.contains(where: { $0 is EditablePanel && $0.isVisible }) { return true }
                return ProcessInfo.processInfo.systemUptime - self.stateChangedAt < 20
            }
            Account.shared.showNote = { [weak self] text in   // 试用快到头了：空闲时在胶囊上提示一句
                guard let self, case .idle = self.state else { return }
                PillController.shared.finish(text, seconds: 6)
            }
            Account.shared.start()
        }
        if Features.contribute {
            // 录制、整理中不编截图、不开始传（编 HEIC 会和录屏抢编码器），空闲了再传
            Contribute.isBusy = { [weak self] in
                guard let self else { return false }
                if case .idle = self.state { return false }
                return true
            }
            Contribute.start()    // “帮助改进”：上次没传完的录制接着传
        }
        // 别的实例（用户又双击了一次）让我们把主窗口叫出来
        DistributedNotificationCenter.default().addObserver(forName: AppInstall.showMainNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MainWindow.shared.show() }
        }
        Storage.migrateLegacyModels()
        Storage.migrateLegacyDefaults()
        // 顶栏图标放在最右边、紧挨控制中心（图标多时左边的会被刘海挡住）。
        // 只在第一次设置；之后用户按住 ⌘ 拖动换了位置，系统会记住，不再覆盖
        let positionKey = "NSStatusItem Preferred Position Item-0"
        if !UserDefaults.standard.bool(forKey: "placedStatusItem") {
            UserDefaults.standard.set(40, forKey: positionKey)
            UserDefaults.standard.set(true, forKey: "placedStatusItem")
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
        }
        // 测试版：正式版开着时快捷键让给它（两个 App 都注册了同样的组合键，都会收到）
        hotKey = HotKey { [weak self] in if !TestBuild.yieldKeys { self?.toggle() } }
        pasteLastKey = HotKey(id: 2, shortcut: { Shortcuts.pasteLast }) { [weak self] in if !TestBuild.yieldKeys { self?.pasteLast() } }
        TestBuild.startWatching()
        RecordingLimit.pasteLast = { [weak self] in self?.pasteLast() }   // 录满上限的提示上“粘贴上一次的结果”
        fnKey.isRecording = { [weak self] in
            switch self?.state { case .starting, .recording: return true; default: return false }
        }
        fnKey.onStart = { [weak self] in self?.requestStart() }
        fnKey.onStop = { [weak self] in self?.requestStop() }
        // 设置向导里练习 fn：只报告按键，不真的录
        fnKey.onPress = { down, held in Onboarding.shared.model.fnPress(down: down, held: held) }
        fnKey.practiceOnly = { Onboarding.shared.practiceOnly }
        fnKey.install()
        // 打字提醒（TypingNudge.swift）：在别的 App 里连续打字时，小胶囊上轻轻提示一句；正在录 / 处理时不提示
        TypingNudge.shared.isBusy = { [weak self] in
            guard let self else { return false }
            if case .idle = self.state { return false }
            return true
        }
        TypingNudge.shared.start()
        mouseKey.isRecording = fnKey.isRecording
        mouseKey.onStart = { [weak self] in self?.requestStart() }
        mouseKey.onStop = { [weak self] in self?.requestStop() }
        mouseKey.install()
        CancelledRecording.onDiscard = { PillController.shared.cancelNotice(tag: $0.tag) }
        DispatchQueue.global(qos: .utility).async { CancelledRecording.removeLeftovers() }
        PillController.shared.install(onRecord: { [weak self] in self?.requestStart() },
                                      onStop: { [weak self] in self?.requestStop() },
                                      onCancel: { [weak self] in self?.requestCancel() })
        refreshUI()
        updatePill()
        DispatchQueue.global(qos: .utility).async {
            Storage.installGuideIfNeeded()
            Storage.cleanup()
            TranscriptOutput.removeLeftoverShareableCopies()
        }
        // 新版本第一次加载转写模型要编译 1~2 分钟：启动后在后台先做掉
        Task.detached(priority: .utility) { await WhisperHost.shared.prewarmIfNeeded() }
        // 第一次启动：打开设置向导（权限一项项带着开）。向导走完以后，自己打开 App 时（不是开机自动启动）显示主窗口，
        // 免得双击了只多一个顶栏图标、以为没打开
        // 登录项启动时不一定带“作为登录项启动”的标记（SMAppService 注册的），开机后 3 分钟内启动的也当成是自动启动
        let launchedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
            || ProcessInfo.processInfo.systemUptime < 180
        // 开机自动启动默认打开：只在第一次设一次，之后用户在设置里关掉就不再自动打开
        if !UserDefaults.standard.bool(forKey: "defaultedLaunchAtLogin") {
            UserDefaults.standard.set(true, forKey: "defaultedLaunchAtLogin")
            if !Prefs.launchAtLogin { Prefs.launchAtLogin = true }
        }
        Onboarding.shared.showIfNeeded()
        let showMainOnLaunch = Onboarding.done && !launchedAtLogin && !Onboarding.shared.isShowing
        // 自动检查更新（每天一次）。点了“重启更新”但这些时候先不重启、空闲了再装：录制 / 整理中；结果卡片开着；
        // 录完不到 20 秒（自动粘贴的图片可能还在从我们的剪贴板里取，历史也还在保存）
        Updater.shared.start { [weak self] in
            guard let self else { return false }
            if case .idle = self.state {} else { return true }
            if NSApp.windows.contains(where: { $0 is EditablePanel && $0.isVisible }) { return true }
            return ProcessInfo.processInfo.systemUptime - self.stateChangedAt < 20
        }
        // 主窗口（历史、设置）：设置改了（主窗口或右键菜单）就刷新顶栏图标、底部胶囊、录制中的鼠标提示
        MainWindow.shared.install()
        if showMainOnLaunch { MainWindow.shared.show() }
        NotificationCenter.default.addObserver(forName: MainWindow.settingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tracker?.applyPointerSettings()
                self?.refreshUI()
                self?.updatePill()
            }
        }
    }

    /// App 已经在运行时又从 Finder / 聚焦搜索打开，或点了程序坞图标：打开主窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindow.shared.show()
        return false
    }

    // MARK: - UI

    /// 点顶栏图标（左键、右键都一样）弹出菜单，第一项是开始 / 结束录制。
    /// 以前左键直接开始录制，用户不小心点到就录上了，也不知道还有菜单
    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        showMenu()
    }

    private func showMenu() {
        statusItem.menu = buildStatusMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// 顶栏菜单的内容（`--menu-preview` 也用它画图）
    func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        switch state {
        case .recording, .idle:
            // “按住说话”的键（默认 fn，设置里可改）也能按一下开始、再按一下结束，是最常用的：写在下面一行小字里。
            // 系统菜单右边只能显示“修饰键 + 普通键”，放不下单独的 fn——这时右边就不放备用的“开始 / 结束”快捷键（⌥⌘R），
            // 免得看着像只能按它；fn 没开（或没有辅助功能权限）时右边照常显示它
            let recording: Bool
            if case .recording = state { recording = true } else { recording = false }
            let talk = FnKey.enabled && AX.isTrusted
            let it = item(L.t(recording ? "menu.stop" : "menu.start"), #selector(toggleAction), key: talk ? "" : "r")
            if talk, #available(macOS 14.4, *) {   // 菜单项的副标题 14.4 才有；更早的系统上只是少了这行提示
                it.subtitle = recording ? L.t("menu.stopHint", Shortcuts.talk.display) : L.t("pill.hint.fn", Shortcuts.talk.display)
            }
            menu.addItem(it)
        default: menu.addItem(NSMenuItem(title: L.t("menu.processing"), action: nil, keyEquivalent: ""))
        }
        // 菜单只放常用操作，开关类的设置都在主窗口里
        let paste = item(L.t("menu.pasteLast"), #selector(pasteLast))
        paste.isEnabled = Storage.latestSessionMD() != nil
        if HotKey.pasteLast?.isRegistered == true {
            let k = Shortcuts.pasteLast.menuEquivalent
            paste.keyEquivalent = k.key
            paste.keyEquivalentModifierMask = k.mods
        }
        menu.addItem(paste)
        // 刚才按 × 取消的录制：1 分钟内可以恢复（CancelledRecording）
        if case .idle = state, CancelledRecording.available {
            menu.addItem(item(L.t("menu.restoreCancelled"), #selector(restoreCancelled)))
        }
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.openMain"), #selector(openMain)))
        let update = NSMenuItem(title: L.t("menu.checkForUpdates"), action: #selector(Updater.checkForUpdates(_:)), keyEquivalent: "")
        update.target = Updater.shared
        menu.addItem(update)
        menu.addItem(.separator())
        // “设置…”：处理方法不能叫 openSettings（macOS 26 会给这个标准动作自动加齿轮图标，整组跟着往右缩进，实测）
        menu.addItem(item(L.t("menu.settings"), #selector(showSettingsPage)))
        menu.addItem(item(L.t("menu.shortcuts"), #selector(openShortcuts)))
        menu.addItem(microphoneMenu())
        menu.addItem(languagesMenu())
        // 需要用户处理的提醒（有才显示）
        var notes: [NSMenuItem] = []
        if FnKey.enabled, Shortcuts.talk.usesFn, let action = FnKey.systemFnAction {
            // 系统设置里按 🌐 键还会切输入法 / 开表情：提示改成“不执行任何操作”
            notes.append(item(L.t("menu.fnSystemAction", action), #selector(openKeyboardSettings)))
        }
        if FnKey.enabled, Shortcuts.talk.usesFn, let other = FnKey.conflictingApp {
            // 别的 App 也在用 fn：按住会两边同时录
            // 点了打开设置里的快捷键页（fn 开关和换键都在那里）
            notes.append(item(L.t("menu.fnConflict", other), #selector(openShortcuts)))
        }
        if !AX.isTrusted { notes.append(item(L.t("menu.enableAX"), #selector(enableAccessibility))) }
        if !notes.isEmpty {
            menu.addItem(.separator())
            notes.forEach(menu.addItem)
        }
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.help"), #selector(openHelp)))
        menu.addItem(item(L.t("menu.community"), #selector(openCommunity)))   // 加入社区：Discord 邀请链接（MainUI 里的 Community）
        menu.addItem(item(L.t("menu.feedback"), #selector(openFeedback)))   // 发送反馈（FeedbackWindow.swift）
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.quit"), #selector(quit), key: "q"))
        return menu
    }

    /// “麦克风”子菜单：跟随系统默认，或者固定用某个输入设备（蓝牙耳机连上时系统会自动切成耳机麦克风，音质差很多）
    private func microphoneMenu() -> NSMenuItem {
        let sub = NSMenu()
        let current = ScreenRecorder.microphoneID
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        let chosenExists = current.map { id in devices.contains { $0.uniqueID == id } } ?? false
        let def = item(L.t("menu.micDefault", AVCaptureDevice.default(for: .audio)?.localizedName ?? "—"), #selector(chooseMicrophone(_:)))
        def.state = chosenExists ? .off : .on
        sub.addItem(def)
        if !devices.isEmpty { sub.addItem(.separator()) }
        for d in devices {
            let it = item(d.localizedName, #selector(chooseMicrophone(_:)))
            it.representedObject = d.uniqueID
            it.state = current == d.uniqueID ? .on : .off
            sub.addItem(it)
        }
        let top = NSMenuItem(title: L.t("menu.microphone"), action: nil, keyEquivalent: "")
        top.submenu = sub
        return top
    }

    @objc private func chooseMicrophone(_ sender: NSMenuItem) {
        ScreenRecorder.microphoneID = sender.representedObject as? String
    }

    /// “语言”子菜单：说话用的语言（可以多选，都不选 = 自动识别）。常用的几种直接勾，其余在设置里
    private func languagesMenu() -> NSMenuItem {
        let sub = NSMenu()
        let chosen = Transcriber.spokenLanguages
        let auto = item(L.t("main.general.spokenAuto"), #selector(chooseLanguage(_:)))
        auto.state = chosen.isEmpty ? .on : .off
        sub.addItem(auto)
        sub.addItem(.separator())
        let names = Dictionary(Transcriber.languageChoices().map { ($0.code, $0.name) }, uniquingKeysWith: { a, _ in a })
        // 已选的在前，再补几种常用的
        var codes = chosen
        for c in ["zh", "en", "ja", "ko", "es", "fr", "de"] where !codes.contains(c) { codes.append(c) }
        for c in codes {
            let it = item(names[c] ?? c, #selector(chooseLanguage(_:)))
            it.representedObject = c
            it.state = chosen.contains(c) ? .on : .off
            sub.addItem(it)
        }
        sub.addItem(.separator())
        sub.addItem(item(L.t("menu.languagesMore"), #selector(showSettingsPage)))
        let top = NSMenuItem(title: L.t("menu.languages"), action: nil, keyEquivalent: "")
        top.submenu = sub
        return top
    }

    @objc private func chooseLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { Transcriber.spokenLanguages = []; return }
        var l = Transcriber.spokenLanguages
        if let i = l.firstIndex(of: code) { l.remove(at: i) } else { l.append(code) }
        Transcriber.spokenLanguages = l
    }

    /// 粘贴上一次的结果（菜单或全局快捷键默认 ⌃⌥V）：重新复制最近一次录制，再替用户按 ⌘V 贴进当前的输入框
    @objc private func pasteLast() {
        guard let md = Storage.latestSessionMD(), let text = try? String(contentsOf: md, encoding: .utf8) else { NSSound.beep(); return }
        Task { @MainActor in
            await Clipboard.copy(session: text, dir: md.deletingLastPathComponent())
            // 从菜单点的：等菜单收起、焦点回到原来的 App；用快捷键的：等 ⌃⌥ 这些键松开（最多 1.5 秒），
            // 不然有的 App 按当前按住的键算，收到的是 ⌃⌥⌘V 而不是 ⌘V
            try? await Task.sleep(for: .milliseconds(150))
            let mods: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
            for _ in 0..<30 where !CGEventSource.flagsState(.combinedSessionState).intersection(mods).isEmpty {
                try? await Task.sleep(for: .milliseconds(50))
            }
            PasteController.shared.autoPaste()
        }
    }

    @objc private func openShortcuts() { MainWindow.shared.show(.recording) }
    @objc private func openHelp() { NSWorkspace.shared.open(URL(string: "https://say.here/help")!) }
    @objc private func openCommunity() { NSWorkspace.shared.open(Community.invite) }

    @objc private func openMain() { MainWindow.shared.show(.home) }
    @objc private func showSettingsPage() { MainWindow.shared.show(.general) }   // 不叫 openSettings：macOS 26 认得这个标准动作名，会自动加齿轮图标、整组往右缩进
    @objc private func openFeedback() { FeedbackWindow.shared.show() }

    @objc private func toggleFn() {
        FnKey.enabled.toggle()
        if FnKey.enabled, !AX.isTrusted { enableAccessibility() }
        updatePill()
    }

    @objc private func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") { NSWorkspace.shared.open(url) }
    }

    /// 底部胶囊跟着录制状态变
    private func updatePill() {
        let pill = PillController.shared
        pill.model.hint = FnKey.enabled && AX.isTrusted ? L.t("pill.hint.fn", Shortcuts.talk.display) : L.t("pill.hint.key", Shortcuts.toggle.display)
        switch state {
        case .idle:
            if case .done = pill.model.phase { return }   // 正在显示“已粘贴 / 已复制”
            pill.set(.idle)
        case .starting: PasteCheck.cancel(); pill.set(.starting)
        case .recording: pill.set(.recording)
        case .stopping: pill.set(.processing(L.t("pill.saving")))
        case .processing(let msg): pill.set(.processing(msg))
        }
    }

    /// 取消录制（胶囊左边的 ×）：不转写、不粘贴，录下的文件删掉
    private func requestCancel() {
        switch state {
        case .recording: Task { @MainActor in await cancelRecording() }
        case .starting: cancelWhenStarted = true
        default: break
        }
    }

    /// 开始录制（fn、胶囊上的按钮）：只在空闲时
    private func requestStart() {
        if case .idle = state { toggle() }
    }

    /// 结束录制（fn、胶囊上的停止按钮）。还在启动时就要求结束（按住 fn 很快松开）：启动完立刻结束
    private func requestStop() {
        switch state {
        case .recording: toggle()
        case .starting: stopWhenStarted = true
        default: break
        }
    }

    private func item(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        if key == "r" {   // 开始 / 结束：显示设置里的快捷键（默认 ⌥⌘R）
            let k = Shortcuts.toggle.menuEquivalent
            it.keyEquivalent = k.key
            it.keyEquivalentModifierMask = k.mods
        }
        it.target = self
        return it
    }

    private func refreshUI() {
        guard let button = statusItem?.button else { return }
        let symbol: String, title: String, tint: NSColor?
        var logo: NSImage?   // Say Here 标志；没打包进 App（swift run）时为 nil，退回系统符号
        switch state {
        case .idle:
            symbol = flash ? "checkmark.circle" : "record.circle"; title = ""; tint = nil
            if !flash { logo = StatusIcon.idle }
        case .starting:
            symbol = "record.circle"; title = ""; tint = nil; logo = StatusIcon.idle
        case .recording(let since):
            let s = Int(Date().timeIntervalSince(since))
            symbol = "stop.circle.fill"; title = String(format: " %d:%02d", s / 60, s % 60); tint = .systemRed
            logo = StatusIcon.recording()   // 红点亮起
        case .stopping, .processing:
            symbol = "hourglass"; title = ""; tint = nil
        }
        if let logo {
            button.image = logo
        } else {
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Say Here")
            img?.isTemplate = tint == nil
            button.image = tint.flatMap { img?.withSymbolConfiguration(.init(paletteColors: [$0])) } ?? img
        }
        button.title = title
        let toggleKey = Shortcuts.toggle.display
        button.toolTip = L.t("status.tooltip", FnKey.enabled ? L.t("shortcut.fnOr", Shortcuts.talk.display, toggleKey) : toggleKey)
    }

    // MARK: - 录制

    @objc private func toggleAction() { toggle() }

    /// 登录服务连不上、先用本机转写录：这次启动里提示过没有
    private var signInLaterShown = false

    private func toggle() {
        switch state {
        case .idle:
            // 必须登录（见 Account）：没登录先登录，不录。登录服务连不上（还没上线、没联网）时不拦：
            // 照常录（云端能用就用云端），胶囊上提示稍后登录（每次启动提示一次），顺便再探测一次登录服务
            if Account.shared.needsSignIn {
                if Account.shared.signInServiceDown {
                    Account.shared.reprobeSignInIfDown()
                    if !signInLaterShown {
                        signInLaterShown = true
                        // 点“登录”打开登录页（和向导、设置 → 账户里的是同一个），同时再探测一次登录服务：
                        // 还连不上的话登录页上写着连不上、给“重试”，不摆出点了也没用的登录按钮（见 SignInStep）
                        PillController.shared.notice(L.t("account.signInLater"), action: L.t("account.signIn"),
                                                     icon: "person.crop.circle.badge.exclamationmark", seconds: 6, hold: true) {
                            Onboarding.shared.showSignIn()
                            Task { await Account.shared.probeSignInService() }
                        }
                    }
                } else {
                    Onboarding.shared.showSignIn()
                    Task { await Account.shared.probeSignInService() }   // 万一是登录服务连不上：下次按就先让录
                    NSSound.beep()
                    return
                }
            }
            // 有模态对话框开着（比如“检查更新”的结果框）：主线程被它占着，录制启动不了，胶囊会一直停在“准备中”。
            // 先把对话框叫到眼前，关掉之后再录
            if let modal = NSApp.modalWindow {
                NSApp.activate(ignoringOtherApps: true)
                modal.makeKeyAndOrderFront(nil)
                NSSound.beep()
                return
            }
            // 本机存的套餐是 Free：顺便向后台核对一下（不等结果，这段照旧按现在的套餐；在别处付了款的下一段就用回云端）
            Account.shared.refreshIfFreeStale()
            // 记下此刻光标位置：录制光标所在的那块屏幕（多显示器时）
            let cursor = CGEvent(source: nil)?.location
            stopWhenStarted = false
            cancelWhenStarted = false
            state = .starting   // 立即占住状态：权限提示框弹着时再点一次也不会启动第二个录制
            keyDownAt = CACurrentMediaTime()
            // 尽早打开各 App 的网页辅助功能树：Electron 要约 2 秒才能读到内容。
            // 最前面的 App（多半就是要贴进去的地方）不认 AXManualAccessibility 时可以用 AXEnhancedUserInterface；屏幕上别的只用前一个（见 WebAXSession）
            let front = NSWorkspace.shared.frontmostApplication
            WebAXSession.shared.beginRecording(front: front?.processIdentifier)   // 录制中什么都不关；上一段给别的 App 开的 EUI 先关掉
            if AX.isTrusted {
                if let front { WebAXSession.shared.enable(front.processIdentifier, allowEUI: true) }
                Windows.onScreen().forEach { WebAXSession.shared.enable($0.pid) }
            }
            // 读光标所在窗口里用户多半要回应的文字，切成词给语音识别（在后台读，开流的配置最多等它 0.7 秒）。
            // 只在用云端转写时读：本机转写说好了声音和屏幕都不离开这台 Mac，也不白读。
            // 用哪一家是拿令牌时后台才定的（Soniox 出错时才给 ElevenLabs），按下这一刻还不知道：照读，连上的是 ElevenLabs 时停止后丢掉（见 PostProcessor）
            keyDownContext = CloudTranscriber.available ? ScreenContextRead.start(front: front) : nil
            Task { @MainActor in await startRecording(displayAt: cursor) }
        case .recording: Task { @MainActor in await stopRecording() }
        default: NSSound.beep()
        }
    }

    @MainActor
    private func startRecording(displayAt cursor: CGPoint?) async {
        RecordingPlayback.pauseAll()   // 记录详情里正在放的录屏先停：要在麦克风开始录之前，不然外放的声音会录进去一点
        // 上一次贴进输入框的话改完了没有，到这里结算（在后台读输入框，学词推迟到录制开始之后，不拖住开始录制）
        CorrectionLearner.shared.finish(recordingStarts: true)
        flash = false
        var started = false
        // 没开始成（没有屏幕录制权限、录屏启动失败……）：开始前打开的网页辅助功能树照样排上关回去（打开时取消了待执行的关闭，没人再排就一直开着）
        defer { if !started { state = .idle; keyDownContext = nil; WebAXSession.shared.endRecording() } }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            alert(L.t("perm.screen.title"), L.t("perm.screen.body"))
            return
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            alert(L.t("perm.mic.title"), L.t("perm.mic.body"))
        }
        // 辅助功能（读取选中的原文、按钮名）：只主动问一次，之后可从右键菜单开启。
        // 系统自带的授权弹窗只在 App 处于前台时才显示，顶栏 App 平时不在前台，所以用自己的提示框来问。
        if !AX.isTrusted, !UserDefaults.standard.bool(forKey: "askedAccessibility") {
            UserDefaults.standard.set(true, forKey: "askedAccessibility")
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = L.t("perm.ax.title")
            a.informativeText = L.t("perm.ax.body")
            a.addButton(withTitle: L.t("perm.ax.open"))
            a.addButton(withTitle: L.t("perm.ax.later"))
            if a.runModal() == .alertFirstButtonReturn {
                enableAccessibility()
                return   // 先去授权，这次不开始录制
            }
        }

        do {
            let dir = try Storage.newSessionDir()
            // “帮助改进”：这段归谁、凭什么传，处理完时还一样才排队；本机转写的不传（声音不离开这台 Mac）。
            // 只看开始录制时：云端转写半路出错、改用本机转写的那一段照样排队——它的声音已经发给云端识别了，“不离开这台 Mac”说的是选了本机转写
            if Features.contribute { Contribute.recordingStarted(dir: dir, local: !CloudTranscriber.available) }
            let rec = ScreenRecorder()
            rec.onLevel = { level in DispatchQueue.main.async { PillController.shared.push(level: level) } }
            rec.onUnexpectedStop = { [weak self] _ in
                Task { @MainActor in
                    guard let self, case .recording = self.state else { return }
                    await self.stopRecording()   // 自动结束并保存已经录下的部分
                }
            }
            // 提示层（激光笔、点击标记）先建好：本 App 有了窗口，录屏才能按 App 把自己排除掉
            let overlay = PointerOverlay(displayBounds: ScreenRecorder.displayBounds(at: cursor))
            // 别的屏幕：也显示激光笔、点击标记（同样先建好），在那上面的操作单独截图
            let mainID = ScreenRecorder.displayID(at: cursor ?? CGEvent(source: nil)?.location ?? .zero) ?? CGMainDisplayID()
            let others = OtherScreen.current(excluding: mainID).map { (screen: $0, overlay: Optional(PointerOverlay(displayBounds: $0.bounds))) }
            // 云端实时转写：先换令牌、建连接（约 0.4 秒，和启动录屏同时进行），录制开始后把麦克风的声音边录边传
            // 这段录制的编号：要云端令牌、整理、报用量时都带上（见 Account.reportUsage）
            let recordingID = UUID().uuidString.lowercased()
            try? recordingID.write(to: dir.appendingPathComponent(".recording-id"), atomically: true, encoding: .utf8)
            let stream = CloudTranscriber.available ? CloudTranscriber(t0: 0) : nil
            stream?.recordingID = recordingID
            stream?.screenContext = keyDownContext
            stream?.start()
            // 本地转写：模型已经下载好就边录边转（还没下载的话录完整段转，期间显示下载进度）
            let local = stream == nil && Transcriber.modelDownloaded ? LocalStreamTranscriber(t0: 0) : nil
            do { try await rec.start(to: Storage.videoURL(in: dir), displayAt: cursor) } catch {
                overlay.close(); others.forEach { $0.overlay?.close() }; stream?.cancel(); throw error
            }
            if let stream {
                stream.t0 = rec.t0
                rec.onAudio = { stream.append($0) }
            } else if let local {
                local.t0 = rec.t0
                rec.onAudio = { local.append($0) }
            }
            cloud = stream
            localStream = local
            let tr = InputTracker()
            // 录屏实际选的屏幕和上面算的不一样（光标刚好在两块屏幕交界处）：那块不算“别的屏幕”
            let otherScreens = others.filter { o in
                if o.screen.bounds == rec.displayBounds { o.overlay?.close(); return false }
                return true
            }
            let shots = ScreenShots(dir: dir, screens: otherScreens.map(\.screen))
            tr.screenShots = shots
            screenShots = shots
            tr.start(t0: rec.t0, displayBounds: rec.displayBounds, overlay: overlay, others: otherScreens)
            // 录制时就截图、识别屏幕文字：每个操作到了该截图的时刻就从录屏流里取当前画面，后台做 OCR
            let live = LiveShots()
            tr.onPress = { [weak rec] t in live.press(at: t, frame: rec?.currentFrame()) }
            let liveTimer = Timer(timeInterval: 0.05, repeats: true) { [weak tr, weak rec] _ in
                MainActor.assumeIsolated {
                    guard let tr, let rec else { return }
                    live.poll(events: tr.events, now: CACurrentMediaTime() - rec.t0) { rec.currentFrame() }
                }
            }
            RunLoop.main.add(liveTimer, forMode: .common)
            self.liveTimer = liveTimer
            liveShots = live
            recorder = rec; tracker = tr; sessionDir = dir; startedAt = Date()
            started = true
            state = .recording(startedAt)
            Onboarding.shared.recordingStarted()   // 向导“说话打字”那一步：输入框显示“正在听”、开始计时
            Sounds.play(.start)   // 听到这声就可以说了
            AudioDucker.shared.duck()   // 提示音之后把其他 App 的声音调低（设置里可选不变 / 调低 / 静音）
            // 本地转写：录制的同时在后台加载模型（约 5 秒），停止时就不用再等
            if cloud == nil { Task { await WhisperHost.shared.preload() } }
            PillController.shared.model.elapsed = 0
            // 最长录制时间跟着套餐走（见 RecordingLimit）：套餐的单次上限（免费版默认 3 分钟、Pro 和试用 60 分钟，后台下发）；
            // 没有套餐（登录功能关着、没登录、后台没开收费）时 60 分钟。到了自动停止并照常保存，忘了停也不会一直录下去。
            // 云端转写再看这次连接能录多久（转写令牌带的 max_seconds，拿到令牌后才知道；没有时按 60 分钟）：
            // 超了连接会断、只能整段重推。都在开始时定下，录到一半不改
            let planLimit = Account.shared.recordingLimitSeconds
            let free = Account.shared.plan?.isFree == true && planLimit != nil
            let cap: () -> Int = { RecordingLimit.cap(planLimit: planLimit, cloud: stream != nil, cloudMax: stream?.maxSeconds) }
            var warned = false, finishing = false
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.refreshUI()
                let elapsed = Int(Date().timeIntervalSince(self.startedAt))
                PillController.shared.model.elapsed = elapsed
                guard case .recording = self.state, !finishing else { return }
                let c = cap()
                // 快到上限（免费版剩 30 秒、Pro 和没有套餐时剩 1 分钟）：胶囊上改成倒计时，响一声很轻的提示。只一次，不提升级
                if c - elapsed <= RecordingLimit.warnLead(cap: c, free: free) {
                    PillController.shared.model.remaining = max(0, c - elapsed)
                    if !warned { warned = true; Sounds.warn() }
                }
                guard elapsed >= c else { return }
                // 到点：等下一个停顿再停（最多再等 3 秒），走和点 ■ 一样的路径（转写、粘贴、存进历史），粘贴完再提示
                finishing = true
                // 没有套餐时也提示：设置里已经没有“最长录制时间”了，不说的话不知道为什么停了
                self.stopAtPause { RecordingLimit.noteHit(seconds: c, free: free) }
            }
            RunLoop.main.add(timer, forMode: .common)
            tickTimer = timer
            if cancelWhenStarted {
                cancelWhenStarted = false
                Task { @MainActor in await cancelRecording() }
            } else if stopWhenStarted {
                stopWhenStarted = false
                Task { @MainActor in await stopRecording() }
            }
        } catch {
            alert(L.t("error.start"), error.localizedDescription)
        }
    }

    /// 录到上限：等一个停顿（最近几个音量都低）再停，最多等 3 秒；这期间用户自己停了或取消了就不管了。
    /// 停下（转写、粘贴都做完）后调 after
    @MainActor
    private func stopAtPause(after: @escaping @MainActor () -> Void) {
        let deadline = Date().addingTimeInterval(RecordingLimit.graceSeconds)
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, case .recording = self.state else { t.invalidate(); return }
                let quiet = PillController.shared.model.levels.suffix(3).allSatisfy { $0 < RecordingLimit.pauseLevel }
                guard quiet || Date() >= deadline else { return }
                t.invalidate()
                Task { @MainActor in
                    await self.stopRecording()
                    after()
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }

    /// 丢掉这次录音：停掉录屏、转写连接和截图，删掉会话目录，回到空闲（按住 fn 时点了取消，松开 fn 也不会再结束一次：状态已经不是录制中）
    @MainActor
    private func cancelRecording() async {
        guard let rec = recorder, let tr = tracker, let dir = sessionDir else { return }
        AudioDucker.shared.restore()
        tickTimer?.invalidate(); tickTimer = nil
        state = .stopping
        Onboarding.shared.recordingStopped()   // 取消了也要让向导里的“正在听”停下
        let events = await tr.stop()
        WebAXSession.shared.endRecording()   // 不会再贴：EUI 约 60 秒后关
        recorder = nil; tracker = nil; sessionDir = nil
        liveTimer?.invalidate(); liveTimer = nil
        liveShots?.stop(); liveShots = nil
        screenShots?.cancel(); screenShots = nil
        cloud?.cancel(); cloud = nil
        localStream?.cancel(); localStream = nil
        // 读屏的结果存进录制文件夹：恢复这段录制时拼音兜底还能用
        if let ctx = keyDownContext {
            DispatchQueue.global(qos: .utility).async {
                if let r = ctx.wait(until: ctx.keyDown + ScreenContext.readDeadline), r.source != "none" { r.save(in: dir) }
            }
        }
        keyDownContext = nil
        try? await rec.stop()
        Task { await WhisperHost.shared.release() }   // 录制时预加载的模型
        // 先留 1 分钟（点错了还能恢复，见 CancelledRecording）：胶囊上显示“已取消”和“恢复”，菜单里也有。没录下视频的直接删
        guard FileManager.default.fileExists(atPath: Storage.videoURL(in: dir).path) else {
            try? FileManager.default.removeItem(at: dir)
            state = .idle
            PillController.shared.finish(L.t("status.cancelled"), seconds: 1.5)
            return
        }
        let meta = SessionMeta(startedAt: startedAt, videoWidth: Int(rec.videoSize.width), videoHeight: Int(rec.videoSize.height),
                               displayName: rec.displayName)
        Self.saveRaw(dir: dir, events: events, meta: meta)
        let kept = CancelledRecording.keep(dir: dir, events: events, meta: meta)
        state = .idle
        // 胶囊上只留几秒（和别的撤销提示一样，鼠标停在上面时先不收）：以前要挂满 1 分钟。
        // 1 分钟里菜单的“恢复刚才取消的录制”照样能恢复；开始新的一段就收起，录完也不再弹出来
        CancelledRecording.showNotice(tag: kept.tag) { [weak self] in self?.restoreCancelled() }
    }

    /// 恢复刚才取消的录制：照常转写、整理、复制、粘贴（录制时的实时转写已经断了，从录屏里的声音重新转）
    @objc private func restoreCancelled() {
        guard case .idle = state, let p = CancelledRecording.take() else { return }
        PillController.shared.cancelNotice(tag: p.tag)
        let diag = RecordingDiag()
        RecordingDiag.current = diag
        diag.set("restored", true)
        let front = NSWorkspace.shared.frontmostApplication
        let target = Task.detached(priority: .userInitiated) { ToneTarget.category(front: front) }
        Task { @MainActor in
            await processRecording(dir: p.dir, events: p.events, meta: p.meta, cloud: nil, local: nil, live: nil, target: target, diag: diag)
        }
    }

    @MainActor
    private func stopRecording() async {
        guard let rec = recorder, let tr = tracker, let dir = sessionDir else { return }
        // 要粘贴进去的地方是哪一类（ToneTarget.category：语气按它）：按下结束这一刻的，在后台读，和收尾的转写同时做
        let front = NSWorkspace.shared.frontmostApplication
        let target = Task.detached(priority: .userInitiated) { ToneTarget.category(front: front) }
        // 结束时最前面的 App 多半就是要贴进去的地方（录到一半切过去的也算）：现在就打开它的网页辅助功能树（可以用 AXEnhancedUserInterface），
        // 转写的时候建好，录完判断时不用再等。下面 tr.stop() 会排上关回去
        if AX.isTrusted, let front { WebAXSession.shared.enable(front.processIdentifier, allowEUI: true) }
        // 诊断记录：各步耗时、转写方式、出错原因（不含内容），写进 .diag.json，打开了匿名统计时上报（见 Telemetry.swift）
        let diag = RecordingDiag()
        RecordingDiag.current = diag
        tickTimer?.invalidate(); tickTimer = nil
        state = .stopping
        Onboarding.shared.recordingStopped()
        AudioDucker.shared.restore()   // 先把音量还回去，结束的“哒”才是正常音量
        Sounds.play(.stop)
        let events = await tr.stop()
        // 按下快捷键到录屏开始、到第一段麦克风采样隔了多久（话的开头被吞掉时看这里；读屏在后台，不该拖慢它）
        if keyDownAt > 0 {
            diag.set("keydown_to_t0_ms", Int((rec.t0 - keyDownAt) * 1000))
            if let a = rec.firstAudioAt { diag.set("keydown_to_audio_ms", Int((a - keyDownAt) * 1000)) }
        }
        WebAXSession.shared.endRecording(processing: true)   // 接着转写、粘贴：EUI 等贴的时候再定什么时候关（见 armAfterPaste）
        recorder = nil; tracker = nil
        liveTimer?.invalidate(); liveTimer = nil
        let live = liveShots
        liveShots = nil
        // 最后再看一眼刚到截图时刻的操作，然后不再截
        live?.poll(events: events, now: CACurrentMediaTime() - rec.t0) { rec.currentFrame() }
        live?.stop()
        // 别的屏幕上还在截的图：等它截完（最多 3 秒，在后台截，一般早就好了）
        let shots = screenShots
        screenShots = nil
        await shots?.finish()
        do { try await rec.stop() } catch {
            // 录制中途已经停止等情况：已写下的视频通常还能用，照常保存事件并处理
            guard FileManager.default.fileExists(atPath: Storage.videoURL(in: dir).path) else {
                state = .idle
                cloud?.cancel(); cloud = nil
                localStream?.cancel(); localStream = nil
                keyDownContext = nil
                Self.saveRaw(dir: dir, events: events, meta: SessionMeta(startedAt: startedAt, videoWidth: Int(rec.videoSize.width),
                                                                         videoHeight: Int(rec.videoSize.height)))
                Task { await WhisperHost.shared.release() }   // 录制时预加载的模型
                WebAXSession.shared.armAfterPaste()   // 不会再贴了：EUI 约 60 秒后关
                alert(L.t("error.save"), error.localizedDescription)
                return
            }
        }
        let meta = SessionMeta(startedAt: startedAt, videoWidth: Int(rec.videoSize.width), videoHeight: Int(rec.videoSize.height),
                               displayName: rec.displayName)
        Self.saveRaw(dir: dir, events: events, meta: meta)
        diag.mark("stop")
        let stream = cloud, local = localStream, screen = keyDownContext
        cloud = nil; localStream = nil; keyDownContext = nil
        await processRecording(dir: dir, events: events, meta: meta, cloud: stream, local: local, live: live, target: target,
                               screen: screen, diag: diag)
    }

    /// 录完（或恢复刚才取消的录制）之后：转写、整理、截图，复制，光标在输入框里就粘贴进去，否则弹出结果卡片
    @MainActor
    private func processRecording(dir: URL, events: [InputEvent], meta: SessionMeta, cloud stream: CloudTranscriber?,
                                  local: LocalStreamTranscriber?, live: LiveShots?, target: Task<ToneCategory?, Never>,
                                  screen: ScreenContextRead? = nil, diag: RecordingDiag) async {
        // 贴完、弹了卡片（或者没东西可贴）之后：给粘贴目标开的 AXEnhancedUserInterface 再留约 60 秒，它不在最前面了就关（见 WebAXSession）
        defer { WebAXSession.shared.armAfterPaste() }
        // “帮助改进”开始录制时记下的归属：recorded() 读完就删；出错、转写失败没走到它的，这里删掉
        defer { Contribute.discardStamp(dir) }
        state = .processing(L.t("progress.processing"))
        // 处理了 30 秒还没完（测试用户遇到过一直转圈）：先记一条，看卡在哪一步（stages_ms 里最后出现的那一步之后）
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak diag] in
            guard let diag, RecordingDiag.current === diag else { return }
            diag.write(to: dir)
            var p = diag.props
            p["where"] = "processing"; p["code"] = "slow"   // 后台只认 app_launch / recording / error / crash / hang
            Telemetry.record("error", p)
        }
        do {
            let md = try await PostProcessor.run(dir: dir, events: events, meta: meta, cloud: stream, local: local, live: live, target: target,
                                                 screenContext: screen) { msg in
                DispatchQueue.main.async { self.state = .processing(msg) }
            }
            lastSessionMD = md
            // 什么都没录到（没说话、也没有要列出的操作）：不复制、不粘贴，免得把一句“没有内容”贴进输入框
            if PostProcessor.capturedNothing(dir: dir) {
                diag.set("nothing", true); diag.setContentCounts(dir: dir); diag.mark("total"); diag.write(to: dir)
                Telemetry.record("recording", diag.props); RecordingDiag.current = nil
                Contribute.recorded(dir: dir)   // 没认出内容的录制对改进识别也有用
                state = .idle
                PillController.shared.finish(L.t("status.nothing"))
                let active = dir
                DispatchQueue.global(qos: .utility).async { Storage.cleanup(excluding: active) }
                return
            }
            // 转写没成功（要登录、要更新、本机模型没下好、超时……）、也没有要列出的操作：不复制、不粘贴（不把一句报错贴进输入框），
            // 记录留在历史里（原因写在里面），胶囊上说一句，点“查看”打开首页，那条记录里可以重新转写。
            // 有截图和操作的照常复制、粘贴：文字那里写着转写失败、可以稍后重新转写
            if PostProcessor.transcribeFailure(dir: dir) != nil, !PostProcessor.hasListedActions(dir: dir) {
                diag.set("transcribe_failed", true); diag.setContentCounts(dir: dir); diag.mark("total"); diag.write(to: dir)
                Telemetry.record("recording", diag.props); RecordingDiag.current = nil
                state = .idle
                History.shared.recorded(dir: dir, pasted: false)
                PillController.shared.notice(L.t("out.failedKept"), action: L.t("out.view"), done: L.t("out.opened"),
                                             icon: "exclamationmark.triangle.fill", seconds: 10) { MainWindow.shared.show(.home) }
                let active = dir
                DispatchQueue.global(qos: .utility).async { Storage.cleanup(excluding: active) }
                return
            }
            // 复制 session.md 全文：粘贴到输入框后还可以先修改再发送
            let text = try? String(contentsOf: md, encoding: .utf8)
            if let text {
                await Clipboard.copy(session: text, dir: dir)
            } else {
                Clipboard.copyPlain(md.path)
            }
            let copiedAt = CFAbsoluteTimeGetCurrent()
            // 光标在不在输入框里（InputFocus.decide，跨进程的读取都在后台）：在 → 直接粘贴进去；肯定不在 → 从底部胶囊弹出结果卡片；
            // 看不出来（App 什么都不暴露、网页树建不起来、读超时……）→ 先试着让它能读、等一等，还看不出来就照样按 ⌘V
            // （文件管理器、画布这类 ⌘V 会出事的 App 除外，见 BlindPaste），贴完核对不了就提示自己按 ⌘V。
            // 向导“说话打字”那一步、向导在最前：字由向导直接写进它的练习框（AX 不把自己的窗口算作输入框），算已粘贴、不按 ⌘V
            let practice = Onboarding.shared.takesDictation
            var focus: FocusDecision?
            if !practice, Clipboard.autoPasteIntoInput {
                var d = await InputFocus.decide()
                // 判断完到这里换了 App（判断里已经按新的 App 再判断过一次）：⌘V 会发给没判断过的 App，改弹卡片
                if d.action != .card, NSWorkspace.shared.frontmostApplication?.processIdentifier != d.frontPID {
                    d.action = .card
                    d.moved = true
                }
                d.record(in: diag)
                focus = d
            }
            let blind = focus?.action == .blindPaste
            var pasted = practice || focus?.action == .paste || blind
            // 闭眼粘贴（看不出光标在哪，微信就是这样）：剪贴板真的被读走了才说“已粘贴到 …”；按完 ⌘V 等一下（最多 0.3 秒），
            // 没读走就和光标不在输入框里一样：“已复制”、弹结果卡片；之后核对出贴上了（晚到的读取）收起卡片、改口（见 PasteCheck.pillAction）。
            // 以前一按 ⌘V 就说“已粘贴到 微信”，焦点在聊天记录上什么都没贴进去也这么说，1.8 秒后才换成“没贴进去？”
            var claim = PasteCheck.Claim.pasted
            var pastedLabel = L.t("status.pasted")
            var claimWaitMs: Int?
            let relabel = PillRelabel()
            if pasted, !practice {
                // 先结算上一次贴的（在按 ⌘V 之前：这次贴进去的字不能算成上一次的修改）
                CorrectionLearner.shared.finish(reason: "next_paste")
                // 按 ⌘V 之前还要核对一次是不是判断的那个 App（读 ChatGPT 的模式、删上一段的说明都要等一会儿；Spotlight 这类浮窗可能关了）：
                // 不是了就不贴，弹卡片。删上一段说明的要等它删完才知道贴没贴（最多约 1 秒）
                if await PasteController.shared.autoPasted(blind: focus?.verifiesByRead == true, expectedPID: focus?.frontPID,
                                                            focusPID: focus?.focusPID, diag: diag) {
                    // 真按了 ⌘V 才开始跟踪：贴进去之后用户把认错的词改对了，就把改对的词加进词表
                    if let text { CorrectionLearner.shared.willPaste(session: text, dir: dir) }
                    // 写清楚贴到了哪（“已粘贴到 Claude”）：用户想确认没贴错地方。焦点在另一个 App 的浮窗里（Spotlight 之类）时写那个 App
                    if let target = focus?.otherApp ?? PasteController.shared.pasteTargetName() { pastedLabel = L.t("main.meta.pastedInto", target) }
                    // 贴进了通知的回复框：横幅是哪个 App 的在后台读（已经按过 ⌘V，不拖住粘贴；最多 0.1 秒，出错就停），读出来改成“已粘贴到 微信 通知回复”
                    if focus?.notificationReply == true {
                        let before = pastedLabel
                        Task.detached(priority: .userInitiated) {
                            guard let name = AX.focusedElement().flatMap({ InputFocus.notificationSourceApp($0, budget: 0.1) }) else { return }
                            await relabel.set(L.t("main.meta.pastedInto", L.t("paste.notifReplyFrom", name)), replacing: before)
                        }
                    }
                    if focus?.verifiesByRead == true {
                        let t0 = CFAbsoluteTimeGetCurrent()
                        let readSeen = await PasteController.shared.waitForPasteRead(timeout: 0.3)
                        claimWaitMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded())
                        claim = PasteCheck.claim(verifiesByRead: true, readSeen: readSeen)
                    }
                } else {
                    pasted = false
                    diag.set("focus_moved", true)
                }
                // 贴完读回输入框（后台读、带超时）：读得到却找不到这次的话 = 没贴进去，提示用户自己按 ⌘V（内容已经在剪贴板里）。
                // 闭着眼贴的（读不到输入框）：放进剪贴板后谁都没读过、按了 ⌘V 也没被读走 = 没贴进去，同样提示
                if pasted, let text {
                    let c = claim, label = pastedLabel
                    let agentVersion = PasteController.shared.lastPastedAgentVersion
                    PasteCheck.verify(session: text, blindSince: focus?.verifiesByRead == true ? copiedAt : nil, dir: dir, onMissed: {
                        Self.showPill(PasteCheck.pillAction(c, .missed), label: label, text: text, dir: dir)
                    }, onLate: {
                        Self.showPill(PasteCheck.pillAction(c, .late), label: label, text: text, dir: dir)
                    }, onLanded: {
                        Self.showPill(PasteCheck.pillAction(c, .landed), label: label, text: text, dir: dir)
                    }, focusPID: focus?.focusPID, onVerdict: { verdict in
                        // 第一次往 Agent 里粘出带操作行的文字：确定贴进去了（核对出来、终端里、按了回车发出去）才说一次那几行是什么；
                        // 没贴进去、说不准的不说，也不记成说过（ActionLineTip）
                        if ActionLineTip.shownVerdicts.contains(verdict) { ActionLineTip.pasted(text, agentVersion: agentVersion) }
                    })
                }
            }
            flash = true
            state = .idle
            Onboarding.shared.recordingFinished(pasted: pasted, dir: dir)
            History.shared.recorded(dir: dir, pasted: pasted)   // 主窗口的历史和统计；粘贴目标 = 此刻最前面的 App
            // 免费版第一段改用本机转写：明确告诉用户体验变了（右上角一张卡片，每个账户一次；几天后再提醒一次）
            if Features.account {
                let model = (try? JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json"))))?.model
                Account.shared.recordingFinished(usedLocal: model == "local" && CloudTranscriber.mode == "cloud" && CloudGate.block == .plan)
            }
            diag.set("paste", pasted ? "auto" : "card")
            // 胶囊先说的是“已粘贴到 …”还是只说“已复制”（闭眼粘贴还没看到被读走），等被读走等了多久
            if pasted, !practice {
                diag.set("paste_claim", claim == .pending ? "pending" : "pasted")
                if let claimWaitMs { diag.set("paste_claim_wait_ms", claimWaitMs) }
            }
            diag.set("target", PasteController.shared.contentKind())
            diag.set("screenshots", ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.range(of: #"^\d+\.jpg$"#, options: .regularExpression) != nil }.count)
            diag.setContentCounts(dir: dir)   // 指了几处、说了几个字（只是数）
            diag.mark("total"); diag.write(to: dir)
            Telemetry.record("recording", diag.props); RecordingDiag.current = nil
            Contribute.recorded(dir: dir)   // 开着“帮助改进”：200 秒后上传（等用户在结果卡片里改完字、等修改跟踪结束）
            if pasted {
                // 闭眼粘贴还没看到被读走：先只说“已复制”（是真的），核对出来再说（见上面的 onLanded / onMissed，PasteCheck.pillAction）
                Self.showPill(PasteCheck.pillAction(claim, .pasteDone), label: relabel.label ?? pastedLabel, text: text, dir: dir)
            } else {
                PillController.shared.finish(L.t("status.copied"), seconds: 4)
                if let text { PillController.shared.showResult(session: text, dir: dir) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, case .idle = self.state else { return }
                self.flash = false; self.refreshUI()
            }
        } catch {
            diag.error("process_error", error.localizedDescription); diag.mark("total"); diag.write(to: dir)
            Telemetry.record("recording", diag.props); RecordingDiag.current = nil
            state = .idle
            alert(L.t("error.process.title"), L.t("error.process.body", dir.path, error.localizedDescription))
        }
        let active = dir
        DispatchQueue.global(qos: .utility).async { Storage.cleanup(excluding: active) }
    }

    /// 胶囊上“已粘贴到 …”后来读出了更好的写法（通知横幅是哪个 App 的）：还没显示就记下、等显示时用；已经显示着原来那句就换掉
    @MainActor
    final class PillRelabel: Sendable {
        nonisolated(unsafe) private(set) var label: String?
        func set(_ new: String, replacing old: String) {
            label = new
            if case .done(let shown) = PillController.shared.model.phase, shown == old { PillController.shared.finish(new) }
        }
    }

    /// 照 PasteCheck.pillAction 的结果改胶囊（录完自动粘贴之后）
    @MainActor
    private static func showPill(_ action: PasteCheck.PillAction, label: String, text: String?, dir: URL) {
        let pill = PillController.shared
        switch action {
        case .pastedLabel: pill.finish(label)
        case .copiedWithCard:
            pill.finish(L.t("status.copied"), seconds: 4)
            if let text { pill.showResult(session: text, dir: dir) }
        case .closeCardPastedLabel:
            // 0.3 秒没被读走时弹的结果卡片：其实贴上了，收起来免得两边矛盾。只收这次录制的（期间用户打开了别的录制的卡片就不动）
            if pill.shownResultDir?.standardizedFileURL == dir.standardizedFileURL { pill.closeResult() }
            pill.finish(label)
        case .missedNotice:
            pill.notice(L.t("paste.missed"), tag: PasteCheck.noticeTag, action: "", icon: "doc.on.clipboard", seconds: 8, urgent: true)
            if case .done = pill.model.phase { pill.set(.idle) }   // 换掉“已粘贴到 …”
        case .cancelMissedNotice: pill.cancelNotice(tag: PasteCheck.noticeTag)   // 晚到的：其实贴上了，收回提示
        case .nothing: break
        }
    }

    /// 原始事件与元数据另存一份，后处理失败时可用命令行重跑：SayHere --process <目录>
    static func saveRaw(dir: URL, events: [InputEvent], meta: SessionMeta) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try? enc.encode(events).write(to: dir.appendingPathComponent(".raw-events.json"))
        try? enc.encode(meta).write(to: dir.appendingPathComponent(".meta.json"))
    }

    // MARK: - 其他动作

    @objc private func enableAccessibility() {
        AX.requestTrust()
        AX.openSettings()
    }

    @objc private func quit() {
        if case .recording = state {
            Task { @MainActor in await stopRecording(); NSApp.terminate(nil) }
        } else {
            NSApp.terminate(nil)
        }
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
