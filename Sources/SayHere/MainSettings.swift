import AppKit
import AVFoundation
import SwiftUI

// 主窗口的设置页和词表页。每一项都直接读写原来的设置（UserDefaults 里同样的键），右键菜单里看到的是同一份。

// MARK: - 通用

struct GeneralPage: View {
    @ObservedObject private var prefs = Prefs.shared
    @State private var showLanguages = false

    var body: some View {
        PageScroll(title: L.t("main.page.general"), subtitle: L.t("main.general.sub")) {
            SettingsGroup(title: L.t("main.general.language")) {
                SettingRow(title: L.t("menu.uiLanguage"), detail: L.t("main.general.uiLanguageDetail")) {
                    Picker("", selection: prefs.binding({ L.setting }, { L.setting = $0; MainWindow.shared.refreshMenu() })) {
                        Text(L.t("menu.uiLanguageAuto")).tag("auto")
                        Divider()
                        ForEach(L.languages, id: \.code) { Text($0.name).tag($0.code) }
                    }
                    .labelsHidden().frame(width: 190)
                }
                SettingRow(title: L.t("menu.spokenLanguages"), detail: spokenSummary, divider: false) {
                    Button(L.t("main.change")) { showLanguages = true }.buttonStyle(SoftButtonStyle())
                }
            }
            SettingsGroup(title: L.t("main.general.app")) {
                SettingRow(title: L.t("main.general.login"), detail: L.t("main.general.loginDetail")) {
                    InkToggle(isOn: prefs.binding({ Prefs.launchAtLogin }, { Prefs.launchAtLogin = $0 }))
                }
                SettingRow(title: L.t("main.general.dock"), detail: L.t("main.general.dockDetail")) {
                    InkToggle(isOn: prefs.binding({ MainWindow.dockAlways }, { MainWindow.dockAlways = $0 }))
                }
                SettingRow(title: L.t("main.general.appearance"), detail: L.t("main.general.appearanceDetail"), divider: false) {
                    Picker("", selection: prefs.binding({ MainWindow.appearance }, { MainWindow.appearance = $0 })) {
                        Text(L.t("main.general.appearanceSystem")).tag("system")
                        Text(L.t("main.general.appearanceLight")).tag("light")
                        Text(L.t("main.general.appearanceDark")).tag("dark")
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            // 帮助改进、删除已分享的录制、匿名统计挪到了“数据与隐私”那一页（PrivacyPage）
        }
        .sheet(isPresented: $showLanguages) { SpokenLanguagesSheet { showLanguages = false } }
    }

    private var spokenSummary: String {
        let chosen = Transcriber.spokenLanguages
        guard !chosen.isEmpty else { return L.t("main.general.spokenAuto") }
        let names = Dictionary(uniqueKeysWithValues: Transcriber.languageChoices().map { ($0.code, $0.name) })
        return chosen.map { names[$0] ?? $0 }.joined(separator: " · ")
    }
}

/// 说话用的语言：可以多选，都不选 = 自动识别
private struct SpokenLanguagesSheet: View {
    var close: () -> Void
    @ObservedObject private var prefs = Prefs.shared
    @State private var query = ""

    var body: some View {
        let chosen = Set(Transcriber.spokenLanguages)
        let all = Transcriber.languageChoices()
        let q = query.lowercased()
        let list = q.isEmpty ? all : all.filter { $0.name.lowercased().contains(q) || $0.code.hasPrefix(q) }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L.t("menu.spokenLanguages")).font(.system(size: 17, weight: .semibold))
                Text(L.t("onb.lang.spokenHint")).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                SearchField(text: $query, placeholder: L.t("main.general.searchLanguages")).padding(.top, 6)
            }
            .padding(20)
            Rectangle().fill(MP.line).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if q.isEmpty { row(L.t("menu.spokenAuto"), on: chosen.isEmpty) { set([]) } }
                    ForEach(list, id: \.code) { lang in
                        row(lang.name, on: chosen.contains(lang.code)) {
                            var l = Transcriber.spokenLanguages
                            if let i = l.firstIndex(of: lang.code) { l.remove(at: i) } else { l.append(lang.code) }
                            set(l)
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            Rectangle().fill(MP.line).frame(height: 1)
            HStack {
                Text(chosen.isEmpty ? L.t("main.general.spokenAuto") : L.t("main.general.spokenCount", chosen.count))
                    .font(.system(size: 12.5)).foregroundStyle(MP.muted)
                Spacer()
                Button(L.t("vocab.done"), action: close).buttonStyle(InkButtonStyle(small: true)).keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 420, height: 540)
        .background(MP.panel)
        .foregroundStyle(MP.ink)
    }

    private func set(_ l: [String]) {
        Transcriber.spokenLanguages = l
        prefs.changed()
    }

    private func row(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 13, weight: on ? .semibold : .regular))
                Spacer()
                if on { IconView(icon: .check, size: 13, color: MP.ink, weight: 1.6) }
            }
            .padding(.horizontal, 20).frame(height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 录制

struct RecordingPage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var capture = ShortcutCapture.shared
    @ObservedObject private var monitor = HealthMonitor.shared

    var body: some View {
        PageScroll(title: L.t("main.page.recording"), subtitle: L.t("main.rec.sub")) {
            SettingsGroup(title: L.t("main.rec.start")) {
                SettingRow(title: L.t("main.rec.fn"), detail: L.t("main.rec.fnDetail")) {
                    HStack(spacing: 14) {
                        ShortcutField(kind: .talk, disabled: !FnKey.enabled)
                        InkToggle(isOn: prefs.binding({ FnKey.enabled }, { on in
                            FnKey.enabled = on
                            if on, !AX.isTrusted { Permissions.requestAX() }
                        }))
                        .help(L.t("main.key.toggleHelp"))
                    }
                }
                keyError(.talk)
                // 权限、冲突都由 HealthMonitor 在后台查好，这里只读结果（以前每 2 秒在主线程查，界面会一顿一顿）
                VStack(spacing: 0) {
                    if FnKey.enabled, !monitor.report.ax {
                        note(L.t("main.rec.fnNeedsAX"), button: L.t("main.health.fix")) { Permissions.requestAX() }
                    }
                    if FnKey.enabled, Shortcuts.talk.usesFn, let action = FnKey.systemFnAction {
                        note(L.t("menu.fnSystemAction", action), button: L.t("main.health.fnDoNothing")) { FnKey.setSystemFnDoNothing() }
                    }
                    // fn 和别的 App 冲突：已有的这条提示上加“退出 X”（不另加一行）。
                    // 已知也用 fn 的 App 之外、抢 fn 抢不过的那个（FnKey.taker），也在这里说
                    // 按钮只在提示说的就是这个 App 时出现（撞的是系统快捷键时不出现）；点了之后它退出，HealthMonitor 马上重查，提示跟着消失
                    if FnKey.enabled, !Shortcuts.capturing {
                        let r = monitor.report
                        if let c = r.talkConflict {
                            if Shortcuts.talk.usesFn, let name = r.talkConflictApp, let app = FnKey.runningKnownApp(named: name), let label = app.localizedName {
                                note(c, button: L.t("fn.quitApp", label)) { app.terminate() }
                            } else {
                                note(c)
                            }
                        } else if Shortcuts.talk.usesFn, let name = r.fnTaker, let app = FnKey.taker {
                            note(L.t("fn.taken", name), button: L.t("fn.quitApp", name)) { app.terminate() }
                        }
                    }
                }
                SettingRow(title: L.t("main.rec.hotkey"), detail: L.t("main.rec.hotkeyDetail")) { ShortcutField(kind: .toggle) }
                keyError(.toggle)
                conflict(.toggle)
                // 鼠标中键 / 侧键按住说话（MouseTalkKey，默认关）。选中的键原来的功能（浏览器后退）会被拦下
                SettingRow(title: L.t("main.rec.mouse"), detail: L.t("main.rec.mouseDetail")) {
                    Picker("", selection: prefs.binding({ MouseTalkKey.button }, { b in
                        MouseTalkKey.button = b
                        if b != .off, !AX.isTrusted { Permissions.requestAX() }
                    })) {
                        Text(L.t("main.rec.mouseOff")).tag(MouseTalkKey.Button.off)
                        Text(L.t("main.rec.mouseMiddle")).tag(MouseTalkKey.Button.middle)
                        Text(L.t("main.rec.mouseBack")).tag(MouseTalkKey.Button.back)
                        Text(L.t("main.rec.mouseForward")).tag(MouseTalkKey.Button.forward)
                    }
                    .labelsHidden().frame(width: 160)
                }
                if MouseTalkKey.button != .off, !monitor.report.ax {
                    note(L.t("main.rec.mouseNeedsAX"), button: L.t("main.health.fix")) { Permissions.requestAX() }
                }
                // 粘贴上一次的结果（Shortcuts.pasteLast，默认 ⌃⌥V；和菜单里那一项是同一个）
                SettingRow(title: L.t("menu.pasteLast"), detail: L.t("main.rec.pasteLastDetail")) { ShortcutField(kind: .pasteLast) }
                keyError(.pasteLast)
                // 被别的 App 占着（注册不上）：这个快捷键不会生效，提示换一个
                if !Shortcuts.capturing, monitor.report.pasteLastTaken, capture.error?.kind != .pasteLast {
                    note(L.t("main.key.pasteLastTaken", Shortcuts.pasteLast.display))
                }
                conflict(.pasteLast)
                // 打字提醒（TypingNudge，默认开）：在别的 App 的输入框里连续打字时，小胶囊上轻轻提示一句“试试按住 fn 说”
                SettingRow(title: L.t("main.rec.nudge"), detail: L.t("main.rec.nudgeDetail")) {
                    InkToggle(isOn: prefs.binding({ TypingNudge.enabled }, { TypingNudge.enabled = $0 }))
                }
                SettingRow(title: L.t("main.rec.pill"), detail: L.t("main.rec.pillDetail"), divider: false) { EmptyView() }
            }
            SettingsGroup(title: L.t("main.rec.during"), footer: L.t("main.rec.screenNote")) {
                // 麦克风（ScreenRecorder.microphoneID，nil = 跟随系统默认；和菜单里“麦克风”是同一个）
                SettingRow(title: L.t("menu.microphone"), detail: L.t("main.rec.micDetail")) { MicrophonePicker() }
                // 录音时把其他 App 的声音调低 / 静音，录完恢复（AudioDucker，默认自动：外放时静音，戴耳机时调低）。
                // 自动档具体怎么做写在说明里：写进选项名太长，多数语言在下拉框里放不下
                SettingRow(title: L.t("main.rec.duck"), detail: L.t("main.rec.duckDetail"), divider: false) {
                    Picker("", selection: prefs.binding({ AudioDucker.mode }, { AudioDucker.mode = $0 })) {
                        Text(L.t("main.rec.duckAuto")).tag(AudioDucker.Mode.auto)
                        Divider()
                        Text(L.t("main.rec.duckOff")).tag(AudioDucker.Mode.off)
                        Text(L.t("main.rec.duckLower")).tag(AudioDucker.Mode.lower)
                        Text(L.t("main.rec.duckMute")).tag(AudioDucker.Mode.mute)
                    }
                    .labelsHidden().frame(maxWidth: 200).fixedSize()   // 按最长的选项定宽，不截断（和麦克风那个一样）
                }
            }
            SettingsGroup(title: L.t("main.rec.after")) {
                // 和右键菜单“录完直接粘贴到输入框”是同一个设置（Clipboard.autoPasteIntoInput，默认开）
                SettingRow(title: L.t("menu.autoPaste"), detail: L.t("main.rec.autoPasteDetail")) {
                    InkToggle(isOn: prefs.binding({ Clipboard.autoPasteIntoInput }, { Clipboard.autoPasteIntoInput = $0 }))
                }
                // 和右键菜单“粘贴时附带完整录屏”是同一个设置（Clipboard.attachVideo，默认关）
                SettingRow(title: L.t("menu.attachVideo"), detail: L.t("main.rec.attachVideoDetail")) {
                    InkToggle(isOn: prefs.binding({ Clipboard.attachVideo }, { Clipboard.attachVideo = $0 }))
                }
                SettingRow(title: L.t("main.rec.sound"), detail: L.t("main.rec.soundDetail"), divider: false) {
                    InkToggle(isOn: prefs.binding({ Prefs.finishSound }, { Prefs.finishSound = $0 }))
                }
            }
        }
    }

    /// 可能撞上的系统快捷键 / 别的 App 的快捷键（HealthMonitor 在后台查好）：只提示、不拦着。
    /// 录好新键时会发 Shortcuts.changed，监视器马上重查，所以录完马上能看到
    @ViewBuilder private func conflict(_ kind: ShortcutCapture.Kind) -> some View {
        if !Shortcuts.capturing, let c = kind == .toggle ? monitor.report.toggleConflict : monitor.report.pasteLastConflict {
            note(c)
        }
    }

    /// 录快捷键时的提示（按的键不能用、被占用、和另一个重复）
    @ViewBuilder private func keyError(_ kind: ShortcutCapture.Kind) -> some View {
        if let e = capture.error, e.kind == kind {
            note(e.text)
        }
    }

    private func note(_ text: String, button: String? = nil, action: @escaping () -> Void = {}) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle().fill(MP.red).frame(width: 6, height: 6)
                KeyText(text: text, size: 12.5).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let button { Button(button, action: action).buttonStyle(SoftButtonStyle()) }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20)
        }
    }
}

// MARK: - 转写与整理

struct TranscriptionPage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var account = Account.shared   // 登录、套餐、要不要更新变了：锁和选中跟着变（CloudGate 由 Account 更新）

    var body: some View {
        // 云端、整理一直标“Pro”，本机、原样一直标“免费版”。云端现在用不了（没登录、Free、版本太旧，见 CloudGate）时，
        // Pro 的标签加一把锁，选中的是实际在用的本机 / 原样。用户选的不改：登录、升级、更新后自动回到云端。
        //   （其实用不了，后台也不给，但界面让人误会）
        let block = CloudGate.block
        let locked = block != .none
        let polishLocked = locked && TranscriptPolisher.APIKey.read() == nil   // 开发时直接调 OpenRouter 的不受套餐限制
        // 实际在用的（和录完时真的怎么转写一致）：没登录时根本不让录（一个都不选，上面有提示；要更新又没登录时 block 是 .update，
        // 所以单独看登录）；Free 时改用本机（会自动下载模型）；要更新时云端用不了，本机模型已经下好才能用（不会自动下载）
        let needsSignIn = account.needsSignIn && !account.signInServiceDown
        let cloudOn = !needsSignIn && !locked && CloudTranscriber.mode == "cloud"
        let localOn = !needsSignIn
            && (CloudTranscriber.mode != "cloud" || block == .plan || (block == .update && Transcriber.modelDownloaded))
        let cleanOn = !polishLocked && TranscriptPolisher.enabled && (cloudOn || localOn)
        let asIsOn = (cloudOn || localOn) && !cleanOn
        PageScroll(title: L.t("main.page.transcription"), subtitle: L.t("main.tr.sub")) {
            CloudNotices(nav: nav)   // Free / 没登录 / 要更新：一句说明和去解锁的按钮（风格页也有）
            GroupLabel(text: L.t("menu.transcription")).padding(.bottom, 8)
            // 免费的那张已经是实际在用的（带锁时）、或者没登录根本录不了：点了不改用户存的选择（改了的话登录、升级后就回不到云端了）。
            // 要更新、云端模式、本机模型还没下：点“本机”照常换过去（不更新也能接着用）
            HStack(spacing: 12) {
                OptionCard(title: L.t("main.tr.cloud"), detail: L.t("main.tr.cloudDetail"), badge: L.t("plan.pro"), locked: locked,
                           selected: cloudOn) { setMode("cloud"); if locked { unlock() } }
                OptionCard(title: L.t("main.tr.local"),
                           detail: L.t("main.tr.localDetail") + "\n" + L.t(Transcriber.modelDownloaded ? "main.tr.modelReady" : "main.tr.modelDownload"),
                           badge: L.t("plan.free"), selected: localOn) { if !needsSignIn && !(locked && localOn) { setMode("local") } }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 26)

            GroupLabel(text: L.t("menu.polish")).padding(.bottom, 8)
            // 和上面“转写”一样，默认的那个放左边
            HStack(spacing: 12) {
                OptionCard(title: L.t("main.tr.cleanup"), detail: L.t("main.tr.cleanupDetail"), example: L.t("main.tr.exampleClean"),
                           badge: L.t("plan.pro"), locked: polishLocked,
                           selected: cleanOn) { setPolish(true); if polishLocked { unlock() } }
                OptionCard(title: L.t("main.tr.asIs"), detail: L.t("main.tr.asIsDetail"), example: L.t("main.tr.exampleRaw"),
                           badge: L.t("plan.free"), selected: asIsOn) { if !needsSignIn && !(polishLocked && asIsOn) { setPolish(false) } }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 10)
            Text(L.t("main.tr.rawKept")).font(.system(size: 12)).foregroundStyle(MP.muted).padding(.leading, 4).padding(.bottom, 26)
                .fixedSize(horizontal: false, vertical: true)

            // 语气挪到侧边栏单独的“风格”页（StylePage）
            SettingsGroup(footer: L.t("main.tr.privacy")) {
                SettingRow(title: L.t("menu.noFinalPeriod"), detail: L.t("main.tr.periodDetail")) {
                    InkToggle(isOn: prefs.binding({ SessionWriter.dropFinalPeriod }, { SessionWriter.dropFinalPeriod = $0 }))
                }
                SettingRow(title: L.t("vocab.title"), detail: L.t("main.tr.dictDetail", Vocabulary.terms.count), divider: false) {
                    Button(L.t("main.tr.openDict")) { nav.page = .dictionary }.buttonStyle(SoftButtonStyle())
                }
            }
        }
    }

    private func setMode(_ m: String) { CloudTranscriber.mode = m; prefs.changed() }
    private func setPolish(_ on: Bool) { TranscriptPolisher.enabled = on; prefs.changed() }

    /// 点了带锁的卡片：选择照样记下（解锁后就用它），再带去解锁的地方：登录 / 升级 / 检查更新
    private func unlock() {
        switch CloudGate.block {
        case .none: break
        case .signIn: Onboarding.shared.showSignIn()
        case .plan: nav.page = .upgrade
        case .update: Updater.shared.checkForUpdates(nil)
        }
    }

    /// 没登录 / 要更新：一句说明和去解锁的按钮（和 Free 的那条提示一个样子）
}

/// 云端（转写、整理）现在用不了时页面顶上的说明：Free（本机转写、不整理，带“升级到 Pro”，PlanUI.swift 的 FreeNotice）、
/// 没登录（带“登录”）、要更新（带“更新 Say Here”）。转写与整理页、风格页共用（语气要靠整理，风格页也得看得到为什么、去哪解锁）
private struct CloudNotices: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared

    var body: some View {
        FreeNotice(nav: nav)
        if account.needsSignIn && !account.signInServiceDown {
            notice(L.t("main.tr.signInNotice"), action: L.t("account.signIn")) { Onboarding.shared.showSignIn() }
        }
        if CloudGate.block == .update {
            notice(L.t("plan.updateTitle"), action: L.t("plan.updateAction")) { Updater.shared.checkForUpdates(nil) }
        }
    }

    private func notice(_ text: String, action: String, _ run: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Circle().fill(MP.red).frame(width: 7, height: 7)
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(action, action: run).buttonStyle(SoftButtonStyle())
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.soft.opacity(0.7)))
        .padding(.bottom, 22)
    }
}

/// 侧边栏的“风格”页：
/// 各类 App 用什么语气，就是以前 设置 → 转写与整理 里的那一段，搬过来，逻辑不变（自动整理关着时只有句末句号按语气，下面有一句说明）
struct StylePage: View {
    @ObservedObject var nav: MainNav
    var body: some View {
        PageScroll(title: L.t("main.page.style"), subtitle: L.t("tone.sub")) {
            CloudNotices(nav: nav)   // 和转写与整理页一样：Free 有“升级到 Pro”，没登录有“登录”，要更新有“更新”
            ToneSection { nav.page = .transcription }.padding(.bottom, 30)
        }
    }
}

/// 语气（Tone.swift）：上面一排是 App 的分类（每个标签下写着现在选的语气），下面是这一类用在哪些 App、可选的语气卡片
private struct ToneSection: View {
    var openCleanup: () -> Void   // “自动整理关着”那句后面的链接：去 设置 → 转写与整理（开关在那里）
    @ObservedObject private var prefs = Prefs.shared
    // 截图预览（--main-preview）可以用环境变量 SAYHERE_PREVIEW_TONE=email 打开某一类
    @State private var category = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_TONE"].flatMap(ToneCategory.init(rawValue:)) ?? .personal

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ToneTabs(selection: $category)
            usedIn
            // 四种语气排成两行两列（一行四张太窄，英文的“默认”标签都放不下）；三种的一行排完
            let tones = category.tones, columns = tones.count == 4 ? 2 : tones.count
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach(Array(stride(from: 0, to: tones.count, by: columns)), id: \.self) { i in
                    GridRow {
                        ForEach(tones[i..<min(i + columns, tones.count)]) { t in
                            OptionCard(title: t.title, detail: t.detail, example: category.example(t),
                                       badge: t == category.defaultTone ? L.t("main.tr.default") : nil,
                                       selected: category.tone == t) { category.tone = t; prefs.changed() }
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .id(category)   // 换分类时卡片整个换掉，不在两类之间做动画
            ToneNoteField(category: category).id(category).padding(.top, 4)
            // 整理关着，或者这个账户用不了整理（Free 只在本机转写、没登录、版本太旧，见 TranscriptPolisher.apply）：只有句末句号、小写按语气
            if !TranscriptPolisher.enabled || !(CloudGate.allowed || TranscriptPolisher.APIKey.read() != nil) {
                VStack(alignment: .leading, spacing: 4) {   // 链接放在下一行：有的语言这句很长
                    Text(L.t("tone.polishOff")).font(.system(size: 12)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                    Button(L.t("menu.polish") + " ›", action: openCleanup).buttonStyle(.plain)   // 和那个设置自己的名字一样
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(MP.ink)
                }
                .padding(.leading, 4)
            }
        }
    }

    /// 这一类用在哪些 App：只列这台 Mac 上装了的（图标和本机显示的名字，美国常用的在前）；一个都没装，就列浏览器里的网页版
    private var usedIn: some View {
        HStack(spacing: 8) {
            if category == .other {
                Text(L.t("tone.cat.other.apps"))
            } else {
                let apps = category.installedApps
                if apps.isEmpty {
                    if let browser = Self.defaultBrowser { AppIcon(bundleID: browser, size: 18) }
                    Text(L.t("tone.usedIn.web", Self.list(category.webApps)))
                } else {
                    HStack(spacing: -4) {
                        ForEach(apps, id: \.bundleID) { AppIcon(bundleID: $0.bundleID, size: 18) }
                    }
                    Text(L.t("tone.usedIn", Self.list(apps.map(\.name))))
                }
            }
        }
        .font(.system(size: 12.5)).foregroundStyle(MP.muted).padding(.leading, 4)
    }

    /// 只是举例（后面跟着“等”），不用“和”连最后一个
    private static func list(_ names: [String]) -> String {
        names.joined(separator: ["zh", "ja"].contains(where: L.code.hasPrefix) ? "、" : L.code.hasPrefix("ar") ? "، " : ", ")
    }

    private static var defaultBrowser: String? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).flatMap { Bundle(url: $0)?.bundleIdentifier }
    }
}

/// 这一类“我的要求”：一行，最多 ToneCategory.noteLimit 个字，边打边存（ToneCategory.noteDraft）。
/// 点进去或快写满时右边显示字数
private struct ToneNoteField: View {
    let category: ToneCategory
    @State private var text: String
    @FocusState private var focused: Bool

    init(category: ToneCategory) {
        self.category = category
        _text = State(initialValue: category.noteDraft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L.t("tone.note.title")).font(.system(size: 13, weight: .medium)).foregroundStyle(MP.ink).padding(.leading, 4)
            InkTextField(placeholder: L.t("tone.note.placeholder"), text: $text, focus: $focused, size: 13, height: 36,
                         leading: { _ in EmptyView() }, trailing: { f in
                if f || text.count > ToneCategory.noteLimit - 20 {
                    Text("\(text.count)/\(ToneCategory.noteLimit)").font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(text.count >= ToneCategory.noteLimit ? MP.ink : MP.faint)
                }
            })
            .onChange(of: text) { _, v in
                let limited = ToneCategory.limitNote(v)
                if limited != v { text = limited; return }   // 粘贴进来的长文字、换行：截到上限、换成空格，再存
                category.noteDraft = v
            }
            Text(L.t("tone.note.hint")).font(.system(size: 12)).foregroundStyle(MP.muted).padding(.leading, 4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 分类标签：一排等宽的分段按钮，选中的那个是白底卡片
private struct ToneTabs: View {
    @Binding var selection: ToneCategory
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ToneCategory.allCases) { c in
                Button { withAnimation(.easeOut(duration: 0.15)) { selection = c } } label: {
                    VStack(spacing: 2) {
                        Text(c.title).font(.system(size: 13, weight: selection == c ? .semibold : .medium)).foregroundStyle(MP.ink)
                        Text(c.tone.title).font(.system(size: 11)).foregroundStyle(MP.muted)
                    }
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity).frame(height: 46)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selection == c ? MP.card : .clear)
                        .shadow(color: .black.opacity(selection == c ? 0.08 : 0), radius: 2, y: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.soft.opacity(0.7)))
    }
}

// MARK: - 鼠标指示

struct PointerPage: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var monitor = HealthMonitor.shared

    var body: some View {
        PageScroll(title: L.t("main.page.pointer"), subtitle: L.t("main.ptr.sub")) {
            // 怎么记指向（PointerMode）：自动（晃一晃）/ 按住键时才记 / 关。录到一半改了，下次录制生效
            SettingsGroup {
                SettingRow(title: L.t("ptrmode.title"), detail: L.t("ptrmode." + PointerMode.current.rawValue + "Detail"),
                           divider: PointerMode.current == .hold) {
                    Picker("", selection: prefs.binding({ PointerMode.current }, { m in
                        PointerMode.current = m
                        if m == .hold, !AX.isTrusted { Permissions.requestAX() }   // 看按键要辅助功能权限
                    })) {
                        ForEach(PointerMode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().frame(width: 170)
                }
                if PointerMode.current == .hold {
                    let key = PointerHoldKey.current
                    SettingRow(title: L.t("ptrmode.key"), detail: L.t("ptrmode.keyDetail", key.display),
                               divider: true) {
                        Picker("", selection: prefs.binding({ PointerHoldKey.current }, { PointerHoldKey.current = $0 })) {
                            ForEach(PointerHoldKey.allCases) { Text($0.display).tag($0) }
                        }
                        .labelsHidden().frame(width: 110)
                    }
                    if key.conflicts(with: Shortcuts.talk) { note(L.t("ptrmode.keyConflict", key.display, Shortcuts.talk.display)) }
                    if !monitor.report.ax { note(L.t("ptrmode.needsAX"), button: L.t("main.health.fix")) { Permissions.requestAX() } }
                    // 按住的键会改变点击的意思（⌃ 点击 = 右键，⌥ 点链接 = 下载，⌘ 点链接 = 新标签页……）：每个键都说一句，
                    // 这个模式下指着说就好，要点击时先松开键
                    hint(key.clickHint)
                }
            }
            if PointerMode.current != .off {
            SettingsGroup {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(L.t("sensitivity.title")).font(.system(size: 13.5, weight: .medium))
                        Spacer()
                        Text(PointerSensitivity.label(PointerSensitivity.value)).font(.system(size: 12.5)).foregroundStyle(MP.muted)
                    }
                    HStack(spacing: 10) {
                        Text(L.t("sensitivity.low")).font(.system(size: 12)).foregroundStyle(MP.muted)
                        Slider(value: prefs.binding({ PointerSensitivity.value }, { PointerSensitivity.value = $0 }), in: 0...1).tint(MP.ink)
                        Text(L.t("sensitivity.high")).font(.system(size: 12)).foregroundStyle(MP.muted)
                    }
                    Text(L.t("main.ptr.sensitivityDetail")).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                    // 试验区：用录制时同一套检测，按上面滑块的值，当场试灵敏度
                    PointerTryArea().padding(.top, 8)
                }
                .padding(20)
                .modifier(Hidden(PointerMode.current != .auto))
                if PointerMode.current == .hold {
                    // 按住键时才记：试验区里按住那个键指一指、画一画（勾、叉、箭头认出来会写出来）
                    PointerTryArea(hint: L.t("ptrmode.tryHint", PointerHoldKey.current.display)).padding(20)
                }
                Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20)
                SettingRow(title: L.t("main.ptr.show"), detail: L.t("main.ptr.showDetail")) {
                    InkToggle(isOn: prefs.binding({ PointerOverlay.enabled }, { PointerOverlay.enabled = $0 }))
                }
                SettingRow(title: L.t("menu.pointerColor"), detail: L.t("main.ptr.colorDetail"), divider: false) {
                    HStack(spacing: 8) {
                        ForEach(PointerColor.allCases, id: \.self) { c in
                            Button { PointerColor.current = c; prefs.changed() } label: {
                                Circle().fill(Color(nsColor: c.color)).frame(width: 18, height: 18)
                                    .overlay(Circle().strokeBorder(MP.panel, lineWidth: PointerColor.current == c ? 2 : 0).padding(-1))
                                    .overlay(Circle().strokeBorder(MP.ink, lineWidth: PointerColor.current == c ? 1.5 : 0).padding(-3.5))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain).help(c.name)
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
            }
        }
    }

    private func note(_ text: String, button: String? = nil, action: @escaping () -> Void = {}) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle().fill(MP.red).frame(width: 6, height: 6)
                KeyText(text: text, size: 12.5).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let button { Button(button, action: action).buttonStyle(SoftButtonStyle()) }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20)
        }
    }

    /// 一句说明（不是问题，不带红点）
    private func hint(_ text: String) -> some View {
        KeyText(text: text, size: 12.5).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 12)
    }
}

/// 隐藏但不移除（试验区的状态、滑杆保持着；切回“自动”时原样出来）
private struct Hidden: ViewModifier {
    let hidden: Bool
    init(_ hidden: Bool) { self.hidden = hidden }
    func body(content: Content) -> some View {
        if hidden { content.frame(height: 0).opacity(0).clipped().allowsHitTesting(false) } else { content }
    }
}

// MARK: - 权限

struct PermissionsPage: View {
    @ObservedObject private var monitor = HealthMonitor.shared   // 后台查好的权限状态（切回 App 时马上重查）

    var body: some View {
        PageScroll(title: L.t("main.page.permissions"), subtitle: L.t("main.perm.sub")) {
            SettingsGroup {
                row(L.t("main.perm.mic"), L.t("main.perm.micDetail"), monitor.report.mic) { Permissions.requestMic() }
                row(L.t("main.perm.screen"), L.t("main.perm.screenDetail"), monitor.report.screen) { Permissions.requestScreen() }
                row(L.t("main.perm.ax"), L.t("main.perm.axDetail"), monitor.report.ax, divider: false) { Permissions.requestAX() }
            }
            SettingsGroup(footer: L.t("main.perm.reopenNote")) {
                SettingRow(title: L.t("main.perm.guide"), detail: L.t("main.perm.guideDetail"), divider: false) {
                    Button(L.t("main.perm.openGuide")) { Onboarding.shared.show() }.buttonStyle(SoftButtonStyle())
                }
            }
        }
    }

    private func row(_ title: String, _ detail: String, _ granted: Bool, divider: Bool = true, action: @escaping () -> Void) -> some View {
        SettingRow(title: title, detail: detail, divider: divider) {
            if granted {
                Label(L.t("main.perm.granted"), systemImage: "checkmark.circle.fill").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MP.green)
            } else {
                Button(L.t("main.perm.allow"), action: action).buttonStyle(InkButtonStyle(small: true))
            }
        }
    }
}

// MARK: - 关于

struct AboutPage: View {
    var body: some View {
        PageScroll(title: L.t("main.page.about")) {
            HStack(alignment: .center, spacing: 18) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Say Here").font(.system(size: 22, weight: .semibold)).kerning(-0.4)
                    Text(L.t("main.about.version", Self.version)).font(.system(size: 12.5)).foregroundStyle(MP.muted).textSelection(.enabled)
                    Text("Show what you mean, to your team or your AI.").font(.system(size: 13)).foregroundStyle(MP.muted)
                }
            }
            .padding(.bottom, 26)
            SettingsGroup {
                SettingRow(title: L.t("menu.checkForUpdates").replacingOccurrences(of: "…", with: ""), detail: L.t("main.about.updatesDetail")) {
                    UpdateCheckButton()   // 和菜单同一个状态（UpdateBanner.swift）
                }
                SettingRow(title: L.t("main.about.feedback"), detail: L.t("main.about.feedbackDetail")) {
                    Button(L.t("menu.feedback")) { FeedbackWindow.shared.show() }.buttonStyle(SoftButtonStyle())
                }
                SettingRow(title: L.t("main.about.website"), detail: "say.here") {
                    Button(L.t("main.about.open")) { open("https://say.here") }.buttonStyle(SoftButtonStyle())
                }
                SettingRow(title: L.t("main.about.guide"), detail: L.t("main.about.guideDetail"), divider: false) {
                    Button(L.t("main.about.open")) { open("https://say.here/agent.md") }.buttonStyle(SoftButtonStyle())
                }
            }
        }
    }

    static var version: String {
        let i = Bundle.main.infoDictionary
        let v = i?["CFBundleShortVersionString"] as? String ?? "dev"
        let b = i?["CFBundleVersion"] as? String
        return b.map { "\(v) (\($0))" } ?? v
    }

    private func open(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }
}

// MARK: - 词表

struct DictionaryPage: View {
    @ObservedObject private var prefs = Prefs.shared
    @State private var newTerm = ""
    @State private var query = ""
    @State private var bulk = false
    @State private var bulkText = ""
    @State private var bulkBefore: [String] = []   // 打开批量编辑时的词表
    @FocusState private var addFocused: Bool
    @State private var importing = false
    @State private var imported: Int?   // 刚导入了几个（页面上提示几秒）

    var body: some View {
        let terms = Vocabulary.terms
        let auto = Set(Vocabulary.autoTerms)
        PageScroll(title: L.t("vocab.title"), subtitle: L.t("main.dict.sub")) {
            HStack(spacing: 8) {
                // 从其他听写软件、文件或粘贴的文字导入（VocabularyImportSheet.swift）
                if !bulk { Button(L.t("main.dict.import")) { importing = true }.buttonStyle(SoftButtonStyle()) }
                Button(bulk ? L.t("vocab.done") : L.t("main.dict.bulk")) { toggleBulk() }
                    .buttonStyle(bulk ? AnyButtonStyle(InkButtonStyle(small: true)) : AnyButtonStyle(SoftButtonStyle()))
            }
        } content: {
            if let n = imported {
                HStack(spacing: 8) {
                    IconView(icon: .check, size: 12, color: MP.green, weight: 1.7)
                    Text(n == 1 ? L.t("imp.doneOne") : L.t("imp.done", n)).font(.system(size: 13, weight: .medium))
                }
                .padding(.horizontal, 4).padding(.bottom, 12)
                .transition(.opacity)
            }
            Banner(id: "dictionary", title: L.t("main.dict.bannerTitle"), text: L.t("main.dict.bannerText")) {
                ChipRow(items: ["Say Here", "PostgreSQL", "Kubernetes", "Figma"])   // 示例词：不放竞品和我们用的服务商的名字
            }
            if CloudTranscriber.mode != "cloud" {
                HStack(spacing: 8) {
                    Circle().fill(MP.red).frame(width: 6, height: 6)
                    Text(L.t("main.dict.cloudOnly")).font(.system(size: 12.5)).foregroundStyle(MP.muted)
                }
                .padding(.bottom, 14)
            }
            // 词表暂时读不到（钥匙串锁着、没允许读取，见 VocabularyStore）：别让人以为词表空了；现在加的词先存着，读到后并进去
            if Vocabulary.unavailable {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(MP.red).frame(width: 6, height: 6)
                    Text(L.t("vocab.unavailable")).font(.system(size: 12.5)).foregroundStyle(MP.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(L.t("vocab.retry")) { Vocabulary.retryLoad() }.buttonStyle(SoftButtonStyle())
                }
                .padding(.bottom, 14)
            }
            if bulk {
                VStack(alignment: .leading, spacing: 8) {
                    // 能改、能粘贴，但不能拷贝 / 剪切 / 拖出去：不然 ⌘A ⌘C 就能把整份词表拿走（NoCopyTextEditor.swift）
                    NoCopyTextEditor(text: $bulkText, size: 13, accessibilityLabel: L.t("vocab.title"))
                        .frame(minHeight: 320)
                    Text(L.t("main.dict.bulkHint")).font(.system(size: 12)).foregroundStyle(MP.muted)
                }
                .padding(.bottom, 14)
            } else {
                // 添加框单独一块（有自己的悬停 / 焦点状态），下面是词的列表
                DictionaryAddField(text: $newTerm, focus: $addFocused, add: add)
                    .padding(.bottom, 12)
                if !terms.isEmpty {
                    let shown = filtered(terms)
                    VStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element) { n, t in
                            TermRow(term: t, auto: auto.contains(t), last: n == shown.count - 1) { remove(t) }
                        }
                        if shown.isEmpty {
                            Text(L.t("main.home.noMatch")).font(.system(size: 13)).foregroundStyle(MP.muted)
                                .frame(maxWidth: .infinity).frame(height: 46)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.card))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.bottom, 12)
                }
                HStack {
                    Text(L.t("vocab.count", terms.count) + " / \(Vocabulary.maxTerms)").font(.system(size: 12)).foregroundStyle(MP.muted)
                    Spacer()
                    if terms.count > 12 { SearchField(text: $query, placeholder: L.t("main.dict.search")).frame(width: 200) }
                }
                .padding(.horizontal, 4).padding(.bottom, 16)
                SettingsGroup {
                    // 说明一句话讲清楚做什么、能撤销
                    SettingRow(title: L.t("learn.setting"), detail: L.t("learn.settingDetail"), divider: false) {
                        InkToggle(isOn: prefs.binding({ Vocabulary.autoLearn }, { on in
                            Vocabulary.autoLearn = on
                            if !on { CorrectionLearner.shared.finish(reason: "turned_off") }
                        }))
                    }
                }
                .padding(.bottom, 16)
            }
            Text(L.t("vocab.note")).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
        .sheet(isPresented: $importing) {
            VocabImportSheet { n in
                importing = false
                guard n > 0 else { return }
                query = ""
                withAnimation(.easeOut(duration: 0.2)) { imported = n }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { withAnimation(.easeOut(duration: 0.3)) { imported = nil } }
            }
        }
        .onAppear {
            // 截图核对批量编辑框：SAYHERE_PREVIEW_DICT_BULK=1 SayHere --main-preview dictionary <输出.png>
            if ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_DICT_BULK"] == "1", !bulk { toggleBulk() }
        }
    }

    private func filtered(_ terms: [String]) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = Array(terms.reversed())   // 新加的在上面
        return q.isEmpty ? list : list.filter { $0.lowercased().contains(q) }
    }

    /// 回车添加；一次粘贴好几行也行
    private func add() {
        let parsed = Vocabulary.parse(newTerm)
        guard !parsed.isEmpty else { return }
        Vocabulary.addManual(parsed)
        newTerm = ""
        addFocused = true
        prefs.changed()
    }

    private func remove(_ t: String) {
        let before = Vocabulary.terms
        Vocabulary.terms.removeAll { $0 == t }
        Vocabulary.edited(before: before)   // 删的是学到的词：记下来，以后再改对时先问，不自动加回来
        prefs.changed()
    }

    private func toggleBulk() {
        if bulk {
            // 和打开批量编辑时的词表比（不是和现在的比）：编辑期间学到的词不在这段文字里，不能当成被删掉了，接在后面
            let learnedMeanwhile = Vocabulary.terms.filter { !bulkBefore.contains($0) }
            Vocabulary.terms = Vocabulary.parse((bulkText.components(separatedBy: .newlines) + learnedMeanwhile).joined(separator: "\n"))
            Vocabulary.edited(before: bulkBefore)
            prefs.changed()
        } else {
            bulkBefore = Vocabulary.terms
            bulkText = bulkBefore.joined(separator: "\n")
        }
        bulk.toggle()
    }
}

/// 词表的添加框：左边的“＋”平时淡灰、点进去变墨色，有内容时变成可以点的实心按钮；右边出现“添加 ↩”
struct DictionaryAddField: View {
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    var add: () -> Void

    var body: some View {
        let has = !text.trimmingCharacters(in: .whitespaces).isEmpty
        InkTextField(placeholder: L.t("main.dict.addPlaceholder"), text: $text, focus: focus, size: 14, height: 48, radius: 12, submit: add,
                     leading: { f in
            Button(action: add) {
                ZStack {
                    Circle().fill(has ? MP.ink : Color.clear)
                    IconView(icon: .plus, size: has ? 10 : 13, color: has ? MP.panel : f ? MP.ink : MP.faint, weight: has ? 1.6 : 1.5)
                }
                .frame(width: 22, height: 22).contentShape(Circle())
            }
            .buttonStyle(.plain).pointerStyleIfAvailable(.arrow)
            .allowsHitTesting(has)   // 没内容时点它 = 点进输入框
            .help(L.t("main.dict.add")).accessibilityLabel(L.t("main.dict.add"))
        }, trailing: { _ in
            if has {
                Button(action: add) {
                    HStack(spacing: 6) {
                        Text(L.t("main.dict.add"))
                        IconView(icon: .enter, size: 11, color: MP.panel, weight: 1.4).opacity(0.75)
                    }
                }
                .buttonStyle(InkButtonStyle(small: true)).pointerStyleIfAvailable(.arrow)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        })
        .animation(.easeOut(duration: 0.15), value: has)
    }
}

private struct TermRow: View {
    var term: String
    var auto = false   // 从修改里学到的词（改对后自动加的，或者在胶囊上点了“加入”的）：后面带个小标记
    var last: Bool
    var remove: () -> Void
    @State private var hover = false
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(term).font(.system(size: 13.5))   // 不能选中拷贝（防止别的软件 / 人整份拿走词表）
                if auto {
                    Text(L.t("learn.autoTag")).font(.system(size: 10.5, weight: .medium)).foregroundStyle(MP.muted)
                        .padding(.horizontal, 6).frame(height: 18)
                        .background(Capsule().fill(MP.soft))
                        .help(L.t("learn.autoHelp"))
                }
                Spacer()
                if hover {
                    Button(action: remove) {
                        IconView(icon: .close, size: 9, color: MP.muted, weight: 1.5)
                            .frame(width: 22, height: 22).background(Circle().fill(MP.soft))
                    }
                    .buttonStyle(.plain).help(L.t("card.delete"))
                }
            }
            .padding(.horizontal, 20).frame(height: 46)
            .background(hover ? MP.hover : Color.clear)
            if !last { Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20) }
        }
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// 两种按钮样式之间切换用
struct AnyButtonStyle: ButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ s: S) { make = { AnyView(s.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// 麦克风选择：系统默认（当前设备名）+ 各输入设备，读写 ScreenRecorder.microphoneID（和菜单同一个）；
/// 选的设备拔掉了时录音自动用系统默认（见 ScreenRecorder）
private struct MicrophonePicker: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var mics = MicDevices.shared   // 设备列表后台取好缓存（取一次约 28ms），插拔时更新

    var body: some View {
        let saved = ScreenRecorder.microphoneID ?? ""
        Picker("", selection: prefs.binding({ ScreenRecorder.microphoneID ?? "" }, { ScreenRecorder.microphoneID = $0.isEmpty ? nil : $0 })) {
            Text(L.t("menu.micDefault", mics.defaultName)).tag("")
            if !mics.devices.isEmpty { Divider() }
            ForEach(mics.devices, id: \.id) { Text($0.name).tag($0.id) }
            // 选过的设备现在没连着：显示出来，免得下拉框一片空白
            if !saved.isEmpty, !mics.devices.contains(where: { $0.id == saved }) {
                Text(L.t("main.rec.micMissing")).tag(saved)
            }
        }
        .labelsHidden().frame(maxWidth: 260)
        .fixedSize()
        .onAppear { mics.load() }
    }
}

/// “帮助改进”那一行（设置 → 通用；设置 → 账户 里登录后也用它）：标题、和引导里同一句说明（句末“了解详情 ›”弹出全文）、开关。
/// 以前这里是一大段“会上传什么”，全文挪进了“了解详情”。
/// 免费版在这台 Mac 上转写、录制本来就不传（Contribute.recordingStarted 的 local）：照实补一句，开关开着也不传。
/// 打开、关掉都直接生效（一个开关，哪里都不单独问）：自己打开按同意记（文案版本、时间、source：settings / account）。
/// 没登录：开关是灰的（同意按账号记，没登录时选的会算到下一个登录的人头上）
struct ContributeSettingRow: View {
    var source: String
    var divider = true
    /// 开着（默认开、没选过）、所在窗口露出来时记下告知过，记成这个来源（数据与隐私那一页：settings）；nil 不记
    var noticeSource: String? = nil
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var account = Account.shared
    @State private var details = false
    @State private var window = WindowBox()

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L.t("main.general.contribute")).font(.system(size: 14, weight: .medium))
                    Text(ImproveText.withMore(L.t("onb.improve.row"))).font(.system(size: 13)).foregroundStyle(MP.muted).lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .tint(MP.red)
                        .environment(\.openURL, OpenURLAction { _ in details = true; return .handled })
                        .popover(isPresented: $details, arrowEdge: .bottom) { ImproveDetails().frame(width: 400, height: 440) }
                    if account.plan?.isFree == true {
                        Text(L.t("contribute.free")).font(.system(size: 13)).foregroundStyle(MP.muted).lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                InkToggle(isOn: prefs.binding({ Contribute.switchOn }, { Contribute.choose($0, source: source) }))
                    .disabled(!Contribute.signedIn).opacity(Contribute.signedIn ? 1 : 0.45)
                    .accessibilityLabel(L.t("main.general.contribute"))
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            if divider { Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20) }
        }
        // 开着、所在的窗口露出来：记下告知（在后面、被挡住时等露出来再记）；换了账号按新账号再记
        .background(WindowReader(box: window) { recordIfSeen() })
        .task(id: "\(Contribute.switchOn) \(account.user?.id ?? "")") { recordIfSeen() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in recordIfSeen() }
    }

    private func recordIfSeen() {
        guard let noticeSource, Contribute.switchOn, Contribute.onScreen(window.view) else { return }
        Contribute.rowShown(source: noticeSource)
    }
}

// MARK: - 数据与隐私

/// 设置 → 数据与隐私：隐私相关的设置（从“通用”挪出来）和以前的“存储”合成一页，放在以前“存储”的位置。
/// 上面“存储”：录制保存在哪、占多少、自动清理、给 Agent 的读法说明、删除全部录制、清空统计；最下面“隐私”（用户）：
/// 帮助改进 Say Here（开关、那一句、了解详情 →）、删除已分享的录制（按钮；没登录、正在删、删的结果才有小字）、
/// 分享匿名使用统计（开关、一句），再一个“隐私政策 →”。
/// 这一页上那一行开着、滚到看得见的地方才算告知过（source settings；Contribute.onScreen 看这一行自己在不在可见范围里）
struct PrivacyPage: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var deletion = ContributeDeletion.shared   // 删除的进度在模型里：离开这一页再回来照样知道正在删
    @ObservedObject private var history = History.shared
    @State private var confirmDeleteShared = false
    @State private var size: Int64?
    @State private var confirmDelete = false
    @State private var confirmReset = false

    var body: some View {
        PageScroll(title: L.t("main.page.privacy"), subtitle: L.t("main.privacy.subtitle")) {
            storage   // 存储在上，隐私在最下面（用户）
            SettingsGroup(title: L.t("main.general.privacy")) {
                if Features.contribute {
                    ContributeSettingRow(source: "settings", noticeSource: "settings")
                    SettingRow(title: L.t("main.general.contributeDelete"), detail: deletion.detail) {
                        // 没登录：后台只删得到这台 Mac 现在这个编号的，不能说“全删了”，这一行是灰的
                        let off = deletion.running || !Contribute.signedIn
                        Button(L.t("main.general.contributeDeleteButton")) { confirmDeleteShared = true }.buttonStyle(SoftButtonStyle(destructive: true))
                            .disabled(off).opacity(off ? 0.45 : 1)   // 这个按钮样式自己不变灰
                    }
                }
                // 匿名统计（Telemetry.enabled）：欧盟、欧洲经济区、英国、瑞士默认关，其他地方默认开（Telemetry.defaultOn）。用时、出错和闪退报告，不含录音、截图和文字
                SettingRow(title: L.t("main.general.usage"), detail: L.t("main.general.usageDetail"), divider: false) {
                    InkToggle(isOn: prefs.binding({ Telemetry.enabled }, { Telemetry.enabled = $0 }))
                }
            }
            Link(destination: Backend.sitePage("privacy/")) {
                Text(L.t("main.privacy.policy") + " →").font(.system(size: 13, weight: .medium)).foregroundStyle(MP.red)
            }
            .buttonStyle(.plain).padding(.horizontal, 4)
        }
        .alert(L.t("main.general.contributeDeleteConfirm"), isPresented: $confirmDeleteShared) {
            Button(L.t("card.delete"), role: .destructive) { deletion.start() }
            Button(L.t("main.cancel"), role: .cancel) {}
        } message: {
            // 删除不会关掉分享：开着的时候说一句，要停止得关上面的开关
            Text(L.t(Contribute.switchOn ? "main.general.contributeDeleteConfirmBodyOn" : "main.general.contributeDeleteConfirmBody"))
        }
        .task(id: history.items.count) {
            size = await Task.detached(priority: .utility) { Storage.directorySize(Storage.sessionsRoot) }.value
        }
        .alert(L.t("main.store.deleteAllConfirm"), isPresented: $confirmDelete) {
            Button(L.t("main.store.deleteAllButton"), role: .destructive) { History.shared.deleteAll() }
            Button(L.t("main.cancel"), role: .cancel) {}
        } message: { Text(L.t("main.store.deleteAllConfirmBody", history.items.count)) }
        .alert(L.t("main.store.resetStatsConfirm"), isPresented: $confirmReset) {
            Button(L.t("main.store.resetStatsButton"), role: .destructive) { History.shared.resetUsage() }
            Button(L.t("main.cancel"), role: .cancel) {}
        }
    }

    /// 以前“存储”那一页的内容（录制只在这台 Mac 上：“帮助改进”打开的那一版起说“保存在这台 Mac 上”）
    @ViewBuilder private var storage: some View {
        SettingsGroup(title: L.t("main.page.storage"), footer: L.t(Features.contribute ? "main.store.subSaved" : "main.store.sub")) {
            SettingRow(title: L.t("main.store.location"), detail: Storage.sessionsRootDisplay) {
                Button(L.t("main.action.reveal")) {
                    try? FileManager.default.createDirectory(at: Storage.sessionsRoot, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([Storage.sessionsRoot])
                }
                .buttonStyle(SoftButtonStyle())
            }
            SettingRow(title: L.t("main.store.used"), divider: false) {
                Text(size.map { L.t("main.store.usedValue", Fmt.bytes($0), history.items.count) } ?? "…")
                    .font(.system(size: 12.5)).foregroundStyle(MP.muted).monospacedDigit()
            }
        }
        SettingsGroup(title: L.t("main.store.cleanup"), footer: L.t("main.store.cleanupNote")) {
            SettingRow(title: L.t("main.store.keepVideo"), detail: L.t("main.store.keepVideoDetail")) {
                dayPicker(key: "keepVideoDays", value: Storage.keepVideoDays, options: [1, 3, 7, 14, 30])
            }
            SettingRow(title: L.t("main.store.keep"), detail: L.t("main.store.keepDetail")) {
                dayPicker(key: "keepDays", value: Storage.keepDays, options: [3, 7, 14, 30, 90])
            }
            SettingRow(title: L.t("main.store.max"), detail: L.t("main.store.maxDetail"), divider: false) {
                Picker("", selection: prefs.binding({ Int(Storage.maxTotalBytes / 1_073_741_824) },
                                                    { UserDefaults.standard.set(Double($0), forKey: "maxTotalGB") })) {
                    ForEach([1, 2, 5, 10, 20], id: \.self) { Text("\($0) GB").tag($0) }
                }
                .labelsHidden().frame(width: 110)
            }
        }
        SettingsGroup(title: L.t("main.store.advanced")) {
            SettingRow(title: L.t("main.store.guide"), detail: L.t("main.store.guideDetail"), divider: false) {
                Picker("", selection: prefs.binding({ UserDefaults.standard.string(forKey: "guideReference") == "local" ? "local" : "web" },
                                                    { UserDefaults.standard.set($0 == "local" ? "local" : nil, forKey: "guideReference") })) {
                    Text(L.t("main.store.guideWeb")).tag("web")
                    Text(L.t("main.store.guideLocal")).tag("local")
                }
                .labelsHidden().frame(width: 150)
            }
        }
        SettingsGroup {
            SettingRow(title: L.t("main.store.deleteAll"), detail: L.t("main.store.deleteAllDetail")) {
                Button(L.t("main.store.deleteAllButton")) { confirmDelete = true }.buttonStyle(SoftButtonStyle(destructive: true))
                    .disabled(history.items.isEmpty)
            }
            SettingRow(title: L.t("main.store.resetStats"), detail: L.t("main.store.resetStatsDetail"), divider: false) {
                Button(L.t("main.store.resetStatsButton")) { confirmReset = true }.buttonStyle(SoftButtonStyle(destructive: true))
            }
        }
    }

    private func dayPicker(key: String, value: Double, options: [Int]) -> some View {
        Picker("", selection: prefs.binding({ Int(value) }, { UserDefaults.standard.set(Double($0), forKey: key) })) {
            ForEach(Array(Set(options + [Int(value)])).sorted(), id: \.self) { Text(L.t($0 == 1 ? "main.day" : "main.days", $0)).tag($0) }
        }
        .labelsHidden().frame(width: 110)
    }
}
