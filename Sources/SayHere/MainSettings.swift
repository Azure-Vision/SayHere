import AppKit
import AVFoundation
import SwiftUI

// The main window's settings pages and dictionary page. Every item reads and writes the original settings
// directly (the same keys in UserDefaults), the same values the right-click menu shows.

// MARK: - General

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
            // Help improve Say Here, deleting shared recordings and usage stats moved to the "Data and Privacy" page (PrivacyPage)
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

/// The languages you speak: several allowed; none selected = auto-detect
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

// MARK: - Recording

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
                // Permissions and conflicts are all checked in the background by HealthMonitor; this only reads
                // the results (it used to check every 2 s on the main thread, and the UI stuttered)
                VStack(spacing: 0) {
                    if FnKey.enabled, !monitor.report.ax {
                        note(L.t("main.rec.fnNeedsAX"), button: L.t("main.health.fix")) { Permissions.requestAX() }
                    }
                    if FnKey.enabled, Shortcuts.talk.usesFn, let action = FnKey.systemFnAction {
                        note(L.t("menu.fnSystemAction", action), button: L.t("main.health.fnDoNothing")) { FnKey.setSystemFnDoNothing() }
                    }
                    // fn conflicts with another app: add "Quit X" to the existing hint, no extra line
                    // Besides the apps known to use fn too, the one we can't win fn from (FnKey.taker) is also mentioned here
                    // The button appears only when the hint is about that very app (not when the clash is with a macOS
                    // shortcut); after a click the app quits, HealthMonitor rechecks right away, and the hint goes away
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
                // Hold the middle / side mouse button to talk (MouseTalkKey, off by default). The
                // chosen button's original function (browser Back) gets intercepted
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
                // Paste the last result (Shortcuts.pasteLast, default ⌃⌥V; the same one as the menu item)
                SettingRow(title: L.t("menu.pasteLast"), detail: L.t("main.rec.pasteLastDetail")) { ShortcutField(kind: .pasteLast) }
                keyError(.pasteLast)
                // Taken by another app (can't be registered): this shortcut won't work; suggest picking another
                if !Shortcuts.capturing, monitor.report.pasteLastTaken, capture.error?.kind != .pasteLast {
                    note(L.t("main.key.pasteLastTaken", Shortcuts.pasteLast.display))
                }
                conflict(.pasteLast)
                // Typing nudge (TypingNudge, on by default): while typing continuously in another app's
                // text box, a gentle hint on the pill: "Try holding fn and talking instead"
                SettingRow(title: L.t("main.rec.nudge"), detail: L.t("main.rec.nudgeDetail")) {
                    InkToggle(isOn: prefs.binding({ TypingNudge.enabled }, { TypingNudge.enabled = $0 }))
                }
                SettingRow(title: L.t("main.rec.pill"), detail: L.t("main.rec.pillDetail"), divider: false) { EmptyView() }
            }
            SettingsGroup(title: L.t("main.rec.during"), footer: L.t("main.rec.screenNote")) {
                // Microphone (ScreenRecorder.microphoneID, nil = follow the system default; the same one as "Microphone" in the menu)
                SettingRow(title: L.t("menu.microphone"), detail: L.t("main.rec.micDetail")) { MicrophonePicker() }
                // Lower / mute other apps' audio while recording, restore it afterwards
                // (AudioDucker, Auto by default: mute on speakers, lower with headphones).
                // What Auto does exactly is in the description: it would make the option name too
                // long, and in most languages it wouldn't fit in the pop-up menu
                SettingRow(title: L.t("main.rec.duck"), detail: L.t("main.rec.duckDetail"), divider: false) {
                    Picker("", selection: prefs.binding({ AudioDucker.mode }, { AudioDucker.mode = $0 })) {
                        Text(L.t("main.rec.duckAuto")).tag(AudioDucker.Mode.auto)
                        Divider()
                        Text(L.t("main.rec.duckOff")).tag(AudioDucker.Mode.off)
                        Text(L.t("main.rec.duckLower")).tag(AudioDucker.Mode.lower)
                        Text(L.t("main.rec.duckMute")).tag(AudioDucker.Mode.mute)
                    }
                    .labelsHidden().frame(maxWidth: 200).fixedSize()   // Width set by the longest option, no truncation (same as the microphone one)
                }
            }
            SettingsGroup(title: L.t("main.rec.after")) {
                // The same setting as "Paste straight into the text box when done" in the right-click menu (Clipboard.autoPasteIntoInput, on by default)
                SettingRow(title: L.t("menu.autoPaste"), detail: L.t("main.rec.autoPasteDetail")) {
                    InkToggle(isOn: prefs.binding({ Clipboard.autoPasteIntoInput }, { Clipboard.autoPasteIntoInput = $0 }))
                }
                // The same setting as "Attach full screen recording when pasting" in the right-click menu (Clipboard.attachVideo, off by default)
                SettingRow(title: L.t("menu.attachVideo"), detail: L.t("main.rec.attachVideoDetail")) {
                    InkToggle(isOn: prefs.binding({ Clipboard.attachVideo }, { Clipboard.attachVideo = $0 }))
                }
                SettingRow(title: L.t("main.rec.sound"), detail: L.t("main.rec.soundDetail"), divider: false) {
                    InkToggle(isOn: prefs.binding({ Prefs.finishSound }, { Prefs.finishSound = $0 }))
                }
            }
        }
    }

    /// Possible clashes with macOS shortcuts / other apps' shortcuts (checked in the
    /// background by HealthMonitor): a hint only, nothing is blocked.
    /// Recording a new key posts Shortcuts.changed and the monitor rechecks right away, so the result shows as soon as the key is recorded
    @ViewBuilder private func conflict(_ kind: ShortcutCapture.Kind) -> some View {
        if !Shortcuts.capturing, let c = kind == .toggle ? monitor.report.toggleConflict : monitor.report.pasteLastConflict {
            note(c)
        }
    }

    /// Hints while recording a shortcut (the pressed key can't be used, is taken, or duplicates another one)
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

// MARK: - Transcription and cleanup

struct TranscriptionPage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var account = Account.shared   // Sign-in, plan or update-needed changed: locks and selection follow (Account updates CloudGate)

    var body: some View {
        // Cloud and Cleaned up are always labeled "Pro", On this Mac and As spoken always "Free". When the
        // cloud can't be used right now (not signed in, Free, version too old, see CloudGate),
        // the Pro label gets a lock and the selection shows what's actually in use, On this Mac / As spoken. The
        // user's choice isn't changed: after signing in, upgrading or updating, it goes back to the cloud.
        // Signed out, the cloud and auto cleanup never actually ran (the backend doesn't allow it either), but the UI made it look as if they did
        let block = CloudGate.block
        let locked = block != .none
        let polishLocked = locked && TranscriptPolisher.APIKey.read() == nil   // Calling OpenRouter directly during development isn't limited by the plan
        // What's actually in use (matching how recordings are really transcribed): when not signed in, recording isn't allowed at
        // all (nothing selected, with a notice above; when an update is needed and not signed in, block is .update,
        // so sign-in is checked separately); on Free, On this Mac (the model downloads automatically); when an update is needed, the
        // cloud can't be used, and On this Mac only works if the model is already downloaded (no automatic download)
        let needsSignIn = account.needsSignIn && !account.signInServiceDown
        let cloudOn = !needsSignIn && !locked && CloudTranscriber.mode == "cloud"
        let localOn = !needsSignIn
            && (CloudTranscriber.mode != "cloud" || block == .plan || (block == .update && Transcriber.modelDownloaded))
        let cleanOn = !polishLocked && TranscriptPolisher.enabled && (cloudOn || localOn)
        let asIsOn = (cloudOn || localOn) && !cleanOn
        PageScroll(title: L.t("main.page.transcription"), subtitle: L.t("main.tr.sub")) {
            CloudNotices(nav: nav)   // Free / not signed in / update needed: a sentence and a button to unlock (the Style page has it too)
            GroupLabel(text: L.t("menu.transcription")).padding(.bottom, 8)
            // The free card is already what's in use (when locked), or not signed in and recording isn't possible at all: a click doesn't
            // change the user's stored choice (otherwise it couldn't go back to the cloud after signing in or upgrading).
            // Update needed, cloud mode, local model not downloaded yet: clicking "On this
            // Mac" switches over as usual (so it keeps working without updating)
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
            // Like "Transcription" above, the default one goes on the left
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

            // Tone moved to its own "Style" page in the sidebar (StylePage)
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

    /// A locked card was clicked: still record the choice (used once unlocked), then
    /// go to where it unlocks: sign in / upgrade / check for updates
    private func unlock() {
        switch CloudGate.block {
        case .none: break
        case .signIn: Onboarding.shared.showSignIn()
        case .plan: nav.page = .upgrade
        case .update: Updater.shared.checkForUpdates(nil)
        }
    }

    /// Not signed in / update needed: a sentence and a button to unlock (looks the same as the Free notice)
}

/// The note at the top of the page when the cloud (transcription, cleanup) can't be used right now: Free
/// (on-device transcription, no cleanup, with "Upgrade to Pro", FreeNotice in PlanUI.swift),
/// not signed in (with "Sign In"), update needed (with "Update Say Here"). Shared by the Transcription page and the
/// Style page (tone depends on cleanup, so the Style page also needs to show why, and where to unlock it)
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

/// The sidebar "Style" page:
/// the tone for each kind of app, i.e. the section that used to be in Settings → Transcription, moved here with
/// the same logic (with Auto Cleanup off, only the final period follows the tone, with a note below)
struct StylePage: View {
    @ObservedObject var nav: MainNav
    var body: some View {
        PageScroll(title: L.t("main.page.style"), subtitle: L.t("tone.sub")) {
            CloudNotices(nav: nav)   // Same as the Transcription page: Free gets "Upgrade to Pro", not signed in gets "Sign In", update needed gets "Update"
            ToneSection { nav.page = .transcription }.padding(.bottom, 30)
        }
    }
}

/// Tone (Tone.swift): the top row is the app categories (each tab shows the tone currently
/// chosen), below are the apps this category covers and the tone cards to choose from
private struct ToneSection: View {
    var openCleanup: () -> Void   // The link after the "Auto Cleanup is off" sentence: goes to Settings → Transcription (where the switch is)
    @ObservedObject private var prefs = Prefs.shared
    // Screenshot previews (--main-preview) can open a given category with the environment variable SAYHERE_PREVIEW_TONE=email
    @State private var category = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_TONE"].flatMap(ToneCategory.init(rawValue:)) ?? .personal

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ToneTabs(selection: $category)
            usedIn
            // Four tones in two rows of two (four in a row is too narrow; the English "Default" label doesn't even fit); three fit in one row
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
            .id(category)   // Switching categories replaces the cards entirely, no animation between categories
            ToneNoteField(category: category).id(category).padding(.top, 4)
            // Cleanup is off, or this account can't use cleanup (Free transcribes on this Mac only, not signed in, version
            // too old, see TranscriptPolisher.apply): only the final period and lowercase follow the tone
            if !TranscriptPolisher.enabled || !(CloudGate.allowed || TranscriptPolisher.APIKey.read() != nil) {
                VStack(alignment: .leading, spacing: 4) {   // The link goes on the next line: in some languages this sentence is long
                    Text(L.t("tone.polishOff")).font(.system(size: 12)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                    Button(L.t("menu.polish") + " ›", action: openCleanup).buttonStyle(.plain)   // Same as that setting's own name
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(MP.ink)
                }
                .padding(.leading, 4)
            }
        }
    }

    /// Which apps this category covers: only those installed on this Mac (icon and local display name,
    /// popular US apps first); if none are installed, list the web versions in the browser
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

    /// Just examples (followed by "etc."), so the last one isn't joined with "and"
    private static func list(_ names: [String]) -> String {
        names.joined(separator: ["zh", "ja"].contains(where: L.code.hasPrefix) ? "、" : L.code.hasPrefix("ar") ? "، " : ", ")
    }

    private static var defaultBrowser: String? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).flatMap { Bundle(url: $0)?.bundleIdentifier }
    }
}

/// This category's "Your own rule": one line, at most ToneCategory.noteLimit characters, saved as you type (ToneCategory.noteDraft).
/// The character count shows on the right when focused or nearly full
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
                if limited != v { text = limited; return }   // Long pasted text, line breaks: cut to the limit, replaced with spaces, then saved
                category.noteDraft = v
            }
            Text(L.t("tone.note.hint")).font(.system(size: 12)).foregroundStyle(MP.muted).padding(.leading, 4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Category tabs: a row of equal-width segment buttons, the selected one a white card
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

// MARK: - Pointing

struct PointerPage: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var monitor = HealthMonitor.shared

    var body: some View {
        PageScroll(title: L.t("main.page.pointer"), subtitle: L.t("main.ptr.sub")) {
            // How pointing is recorded (PointerMode): Automatic (wiggle) / While holding a
            // key / Off. Changes made mid-recording apply to the next recording
            SettingsGroup {
                SettingRow(title: L.t("ptrmode.title"), detail: L.t("ptrmode." + PointerMode.current.rawValue + "Detail"),
                           divider: PointerMode.current == .hold) {
                    Picker("", selection: prefs.binding({ PointerMode.current }, { m in
                        PointerMode.current = m
                        if m == .hold, !AX.isTrusted { Permissions.requestAX() }   // Watching keys needs Accessibility permission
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
                    // The held key changes what a click means (⌃-click = right-click, ⌥-click on a link =
                    // download, ⌘-click on a link = new tab…): one sentence for each key;
                    // in this mode just point and talk, and let go of the key before clicking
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
                    // Try area: the same detection as during recording, with the slider value above, to try the sensitivity on the spot
                    PointerTryArea().padding(.top, 8)
                }
                .padding(20)
                .modifier(Hidden(PointerMode.current != .auto))
                if PointerMode.current == .hold {
                    // While holding a key: in the try area, hold that key and point or draw (a recognized check, cross or arrow gets written out)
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

    /// A one-line explanation (not an issue, no red dot)
    private func hint(_ text: String) -> some View {
        KeyText(text: text, size: 12.5).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 12)
    }
}

/// Hidden but not removed (the try area's state and the slider are kept; they come back as they were when switching back to "Automatic")
private struct Hidden: ViewModifier {
    let hidden: Bool
    init(_ hidden: Bool) { self.hidden = hidden }
    func body(content: Content) -> some View {
        if hidden { content.frame(height: 0).opacity(0).clipped().allowsHitTesting(false) } else { content }
    }
}

// MARK: - Permissions

struct PermissionsPage: View {
    @ObservedObject private var monitor = HealthMonitor.shared   // Permission status checked in the background (rechecked as soon as you switch back to the app)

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

// MARK: - About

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
                    UpdateCheckButton()   // Same state as the menu (UpdateBanner.swift)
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

// MARK: - Dictionary

struct DictionaryPage: View {
    @ObservedObject private var prefs = Prefs.shared
    @State private var newTerm = ""
    @State private var query = ""
    @State private var bulk = false
    @State private var bulkText = ""
    @State private var bulkBefore: [String] = []   // The dictionary as it was when bulk editing was opened
    @FocusState private var addFocused: Bool
    @State private var importing = false
    @State private var imported: Int?   // How many were just imported (shown on the page for a few seconds)

    var body: some View {
        let terms = Vocabulary.terms
        let auto = Set(Vocabulary.autoTerms)
        PageScroll(title: L.t("vocab.title"), subtitle: L.t("main.dict.sub")) {
            HStack(spacing: 8) {
                // Import from other dictation apps, a file or pasted text (VocabularyImportSheet.swift)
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
                ChipRow(items: ["Say Here", "PostgreSQL", "Kubernetes", "Figma"])   // Example words: no names of competitors or of the providers we use
            }
            if CloudTranscriber.mode != "cloud" {
                HStack(spacing: 8) {
                    Circle().fill(MP.red).frame(width: 6, height: 6)
                    Text(L.t("main.dict.cloudOnly")).font(.system(size: 12.5)).foregroundStyle(MP.muted)
                }
                .padding(.bottom, 14)
            }
            // The dictionary can't be read right now (keychain locked, reading not allowed, see VocabularyStore):
            // don't make it look empty; words added now are kept and merged in once it can be read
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
                    // Editable and pasteable, but no copy / cut / drag out: otherwise ⌘A ⌘C would take the whole dictionary (NoCopyTextEditor.swift)
                    NoCopyTextEditor(text: $bulkText, size: 13, accessibilityLabel: L.t("vocab.title"))
                        .frame(minHeight: 320)
                    Text(L.t("main.dict.bulkHint")).font(.system(size: 12)).foregroundStyle(MP.muted)
                }
                .padding(.bottom, 14)
            } else {
                // The add field is its own block (with its own hover / focus states), the word list is below it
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
                    // The description says in one sentence what it does and that it can be undone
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
            // Screenshot check for the bulk edit box: SAYHERE_PREVIEW_DICT_BULK=1 SayHere --main-preview dictionary <output.png>
            if ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_DICT_BULK"] == "1", !bulk { toggleBulk() }
        }
    }

    private func filtered(_ terms: [String]) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = Array(terms.reversed())   // Newest on top
        return q.isEmpty ? list : list.filter { $0.lowercased().contains(q) }
    }

    /// Return adds it; pasting several lines at once works too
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
        Vocabulary.edited(before: before)   // Deleting a learned word: remember it, so next time it's corrected we ask first instead of adding it back automatically
        prefs.changed()
    }

    private func toggleBulk() {
        if bulk {
            // Compare with the dictionary as it was when bulk editing opened (not as it is now): words
            // learned during editing aren't in this text and must not count as deleted; append them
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

/// The dictionary's add field: the "＋" on the left is light gray normally and ink when focused,
/// turning into a solid clickable button when there's text; "Add ↩" appears on the right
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
            .allowsHitTesting(has)   // With no text, clicking it = clicking into the field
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
    var auto = false   // A word learned from corrections (added automatically after a fix, or by clicking "Add" on the pill): gets a small badge after it
    var last: Bool
    var remove: () -> Void
    @State private var hover = false
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(term).font(.system(size: 13.5))   // Not selectable for copying (so other software / people can't take the whole dictionary)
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

/// For switching between two button styles
struct AnyButtonStyle: ButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ s: S) { make = { AnyView(s.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// Microphone picker: system default (current device name) + each input device, reads
/// and writes ScreenRecorder.microphoneID (the same one as the menu);
/// if the chosen device is unplugged, recording uses the system default automatically (see ScreenRecorder)
private struct MicrophonePicker: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var mics = MicDevices.shared   // The device list is fetched and cached in the background (about 28ms per fetch), updated on plug / unplug

    var body: some View {
        let saved = ScreenRecorder.microphoneID ?? ""
        Picker("", selection: prefs.binding({ ScreenRecorder.microphoneID ?? "" }, { ScreenRecorder.microphoneID = $0.isEmpty ? nil : $0 })) {
            Text(L.t("menu.micDefault", mics.defaultName)).tag("")
            if !mics.devices.isEmpty { Divider() }
            ForEach(mics.devices, id: \.id) { Text($0.name).tag($0.id) }
            // A previously chosen device isn't connected now: still show it, so the pop-up menu isn't blank
            if !saved.isEmpty, !mics.devices.contains(where: { $0.id == saved }) {
                Text(L.t("main.rec.micMissing")).tag(saved)
            }
        }
        .labelsHidden().frame(maxWidth: 260)
        .fixedSize()
        .onAppear { mics.load() }
    }
}

/// The "Help improve Say Here" row (Settings → General; also used in Settings → Account after signing in): title,
/// the same sentence as in the guide (ending in "Learn more ›", which pops up the full text), switch.
/// This used to be
/// a long "what gets uploaded" section; the full text moved into "Learn more".
/// The Free plan transcribes on this Mac and its recordings aren't uploaded anyway (local in
/// Contribute.recordingStarted): one more sentence says so truthfully; nothing is uploaded even with the switch on.
/// Turning it on or off takes effect immediately (one switch, never asked separately anywhere): turning
/// it on yourself is recorded as consent (copy version, time, source: settings / account).
/// Not signed in: the switch is grayed out (consent is recorded per account; a
/// choice made while signed out would count for whoever signs in next)
struct ContributeSettingRow: View {
    var source: String
    var divider = true
    /// When on (on by default, never chosen) and its window is visible, record the notice as shown,
    /// with this source (the Data and Privacy page: settings); nil = don't record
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
        // On and its window visible: record the notice (if behind or covered, wait until it's
        // visible); after switching accounts, record again for the new account
        .background(WindowReader(box: window) { recordIfSeen() })
        .task(id: "\(Contribute.switchOn) \(account.user?.id ?? "")") { recordIfSeen() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in recordIfSeen() }
    }

    private func recordIfSeen() {
        guard let noticeSource, Contribute.switchOn, Contribute.onScreen(window.view) else { return }
        Contribute.rowShown(source: noticeSource)
    }
}

// MARK: - Data and Privacy

/// Settings → Data and Privacy: the privacy settings (moved out of "General") and
/// the former "Storage" merged into one page, in the former "Storage" spot.
/// "Storage" on top: where recordings are saved, how much space they use, automatic cleanup, the reading guide
/// for agents, delete all recordings, clear stats; "Privacy" at the very bottom:
/// Help improve Say Here (switch, that sentence, Learn more →), delete shared recordings (a button;
/// small print only when signed out, while deleting, or with the deletion result),
/// share usage stats (switch, a short description), then a "Privacy Policy →".
/// The notice only counts when that row on this page is on and scrolled into view (source
/// settings; Contribute.onScreen checks whether this row itself is in the visible area)
struct PrivacyPage: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var deletion = ContributeDeletion.shared   // Deletion progress lives in the model: leave this page and come back, and it still knows a deletion is running
    @ObservedObject private var history = History.shared
    @State private var confirmDeleteShared = false
    @State private var size: Int64?
    @State private var confirmDelete = false
    @State private var confirmReset = false

    var body: some View {
        PageScroll(title: L.t("main.page.privacy"), subtitle: L.t("main.privacy.subtitle")) {
            storage   // Storage on top, privacy at the very bottom
            SettingsGroup(title: L.t("main.general.privacy")) {
                if Features.contribute {
                    ContributeSettingRow(source: "settings", noticeSource: "settings")
                    SettingRow(title: L.t("main.general.contributeDelete"), detail: deletion.detail) {
                        // Not signed in: the backend can only delete what belongs to this Mac's current
                        // ID, so we can't say "everything deleted"; this row is grayed out
                        let off = deletion.running || !Contribute.signedIn
                        Button(L.t("main.general.contributeDeleteButton")) { confirmDeleteShared = true }.buttonStyle(SoftButtonStyle(destructive: true))
                            .disabled(off).opacity(off ? 0.45 : 1)   // This button style doesn't gray itself out
                    }
                }
                // Usage stats (Telemetry.enabled; linked to the account while signed in): off by default in the EU, EEA, UK and Switzerland, on elsewhere
                // (Telemetry.defaultOn). Usage time, error and crash reports, no audio, screenshots or text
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
            // Deleting doesn't turn sharing off: when it's on, say so; to stop, turn off the switch above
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

    /// What used to be the "Storage" page (recordings stay only on this Mac; in builds
    /// with "Help improve Say Here" turned on, it says "saved on this Mac")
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
