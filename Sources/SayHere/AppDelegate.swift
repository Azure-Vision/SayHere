import AppKit
import AVFoundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum State { case idle, starting, recording(Date), stopping, processing(String) }

    private var statusItem: NSStatusItem!
    private var state: State = .idle { didSet { refreshUI(); updatePill(); stateChangedAt = ProcessInfo.processInfo.systemUptime } }
    private var stateChangedAt = 0.0   // Auto-update: no restart within 20 s of a recording (see Updater.start)
    private var recorder: ScreenRecorder?
    private var tracker: InputTracker?
    private var cloud: CloudTranscriber?   // Cloud live transcription: transcribes while recording
    /// The screen read started the moment the shortcut is pressed (see ScreenContext): the
    /// stream's config waits for it; after stopping, the pinyin fallback uses it
    private var keyDownContext: ScreenContextRead?
    /// When the shortcut was pressed: how long until screen recording started (t0) and until
    /// the first microphone samples; logged in the diagnostics after recording
    private var keyDownAt: CFTimeInterval = 0
    private var liveShots: LiveShots?   // Screenshots and OCR during recording, so less waiting after stop
    private var screenShots: ScreenShots?   // Actions on other screens: screenshots taken separately (MultiScreen.swift)
    private var liveTimer: Timer?
    private var localStream: LocalStreamTranscriber?   // Local transcription (when the model is downloaded): also transcribes while recording
    private var sessionDir: URL?
    private var startedAt = Date()
    private var tickTimer: Timer?
    private var hotKey: HotKey?
    private var pasteLastKey: HotKey?   // Paste the last result (default ⌃⌥V)
    private let fnKey = FnKey()
    private let mouseKey = MouseTalkKey()   // Hold the middle / side mouse button to talk (chosen in Settings, off by default)
    private var stopWhenStarted = false   // Asked to stop while still starting (fn held and released quickly)
    private var cancelWhenStarted = false // Cancel clicked while still starting: discard as soon as it has started
    private var lastSessionMD: URL?
    private var flash = false   // Just finished: the menu bar icon briefly shows a checkmark

    /// After signing in on the web page, it jumps back to sayhere://auth?code=… (test build:
    /// sayhere-test://auth); after paying, the web page comes back to sayhere://account (see Account)
    func application(_ application: NSApplication, open urls: [URL]) {
        guard Features.account else { return }
        for url in urls { Account.shared.handle(url) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        WebAXSession.shared.restoreNow()
        AudioDucker.shared.restore()   // Quitting while recording: restore the lowered volume
        // Words learned during tracking that aren't settled yet: drop the ones that don't hold up, settle the ones that do. Done last:
        // writing the dictionary to file can take up to 2 s (when the keychain prompts) and must not hold up restoring the volume
        CorrectionLearner.shared.settleNow()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened from the install disk: move to the Applications folder first; another one already running: hand over to it (see AppInstall)
        if AppInstall.handleLaunch() { return }
        Telemetry.appLaunched()   // Anonymous analytics: launch event, send what didn't get sent last time, start collecting crashes / hangs (can be turned off in Settings)
        AudioDucker.shared.restore()   // Crashed while recording last time: restore the lowered system volume (only if nobody has touched it since)
        WebAXSession.shared.restoreLeftovers()   // Crashed or force-quit last time: turn back off the web accessibility trees left open for other apps
        if Features.account {
            // If signed in, check the sign-in state and plan (then once a day). No sign-in or
            // upgrade window while recording / processing; show it once idle
            // Same as auto-update: no windows while recording / processing, while the result card is
            // open, or within 20 s of a recording (still pasting, the user still looking)
            Account.shared.isBusy = { [weak self] in
                guard let self else { return false }
                if case .idle = self.state {} else { return true }
                if NSApp.windows.contains(where: { $0 is EditablePanel && $0.isVisible }) { return true }
                return ProcessInfo.processInfo.systemUptime - self.stateChangedAt < 20
            }
            Account.shared.showNote = { [weak self] text in   // Trial almost over: a hint on the pill when idle
                guard let self, case .idle = self.state else { return }
                PillController.shared.finish(text, seconds: 6)
            }
            Account.shared.start()
        }
        if Features.contribute {
            // No screenshot encoding and no uploads while recording or processing (HEIC encoding
            // competes with screen recording for the encoder); upload once idle
            Contribute.isBusy = { [weak self] in
                guard let self else { return false }
                if case .idle = self.state { return false }
                return true
            }
            Contribute.start()    // "Help improve Say Here": resume uploading the recordings that didn't finish last time
        }
        // Another instance (the user double-clicked again) asks us to bring up the main window
        DistributedNotificationCenter.default().addObserver(forName: AppInstall.showMainNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MainWindow.shared.show() }
        }
        Storage.migrateLegacyModels()
        Storage.migrateLegacyDefaults()
        // The menu bar icon goes on the far right, next to Control Center
        // (with many icons, the ones on the left get hidden behind the notch).
        // Only set the first time; after that, if the user ⌘-drags it somewhere else, the system remembers and we don't override it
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
        // Test build: yields the shortcut to the release build while that is running
        // (both apps register the same key combination, and both receive it)
        hotKey = HotKey { [weak self] in if !TestBuild.yieldKeys { self?.toggle() } }
        pasteLastKey = HotKey(id: 2, shortcut: { Shortcuts.pasteLast }) { [weak self] in if !TestBuild.yieldKeys { self?.pasteLast() } }
        TestBuild.startWatching()
        RecordingLimit.pasteLast = { [weak self] in self?.pasteLast() }   // "Paste Last Result" on the recording-limit notice
        fnKey.isRecording = { [weak self] in
            switch self?.state { case .starting, .recording: return true; default: return false }
        }
        fnKey.onStart = { [weak self] in self?.requestStart() }
        fnKey.onStop = { [weak self] in self?.requestStop() }
        // Practicing fn in the setup guide: only report the key presses, don't actually record
        fnKey.onPress = { down, held in Onboarding.shared.model.fnPress(down: down, held: held) }
        fnKey.practiceOnly = { Onboarding.shared.practiceOnly }
        fnKey.install()
        // Typing nudge (TypingNudge.swift): while typing continuously in another app, a gentle hint on the pill; not while recording / processing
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
        // A new version's first load of the transcription model takes 1~2 minutes to compile: do it in the background after launch
        Task.detached(priority: .utility) { await WhisperHost.shared.prewarmIfNeeded() }
        // First launch: open the setup guide (walks through the permissions one by one). Once the guide
        // is done, opening the app yourself (not launch at login) shows the main window,
        // so that double-clicking doesn't just add a menu bar icon and look like nothing opened
        // A login item launch doesn't always carry the "launched as a login item" flag (registered
        // via SMAppService); a launch within 3 minutes of boot also counts as automatic
        let launchedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
            || ProcessInfo.processInfo.systemUptime < 180
        // Launch at login is on by default: set only once, the first time; after the user turns it off in Settings, it stays off
        if !UserDefaults.standard.bool(forKey: "defaultedLaunchAtLogin") {
            UserDefaults.standard.set(true, forKey: "defaultedLaunchAtLogin")
            if !Prefs.launchAtLogin { Prefs.launchAtLogin = true }
        }
        Onboarding.shared.showIfNeeded()
        let showMainOnLaunch = Onboarding.done && !launchedAtLogin && !Onboarding.shared.isShowing
        // Check for updates automatically (once a day). After "Restart to update" is clicked, don't restart
        // yet at these times, install once idle: recording / processing; result card open;
        // less than 20 s after a recording (an auto-pasted image may still be being read from our clipboard, and history is still saving)
        Updater.shared.start { [weak self] in
            guard let self else { return false }
            if case .idle = self.state {} else { return true }
            if NSApp.windows.contains(where: { $0 is EditablePanel && $0.isVisible }) { return true }
            return ProcessInfo.processInfo.systemUptime - self.stateChangedAt < 20
        }
        // Main window (history, settings): when a setting changes (in the main window or the right-click
        // menu), refresh the menu bar icon, the bottom pill and the mouse hints during recording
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

    /// Opened again from Finder / Spotlight while already running, or the Dock icon clicked: open the main window
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindow.shared.show()
        return false
    }

    // MARK: - UI

    /// Clicking the menu bar icon (left or right click alike) opens the menu; its first item starts / stops recording.
    /// Left-click used to start recording directly: users started recordings by accident and didn't know there was a menu
    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        showMenu()
    }

    private func showMenu() {
        statusItem.menu = buildStatusMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// The menu bar menu's contents (`--menu-preview` also uses it to draw an image)
    func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        switch state {
        case .recording, .idle:
            // The "hold to talk" key (fn by default, changeable in Settings) can also be pressed once to start
            // and again to stop, the most common way: shown in small text on the line below.
            // The system menu can only show "modifier + regular key" on the right and can't fit fn alone;
            // then the backup "Start / stop" shortcut (⌥⌘R) isn't shown on the right either,
            // so it doesn't look like that's the only key; when fn is off (or there's no Accessibility permission), it's shown on the right as usual
            let recording: Bool
            if case .recording = state { recording = true } else { recording = false }
            let talk = FnKey.enabled && AX.isTrusted
            let it = item(L.t(recording ? "menu.stop" : "menu.start"), #selector(toggleAction), key: talk ? "" : "r")
            if talk, #available(macOS 14.4, *) {   // Menu item subtitles need 14.4; on older systems this hint line is just missing
                it.subtitle = recording ? L.t("menu.stopHint", Shortcuts.talk.display) : L.t("pill.hint.fn", Shortcuts.talk.display)
            }
            menu.addItem(it)
        default: menu.addItem(NSMenuItem(title: L.t("menu.processing"), action: nil, keyEquivalent: ""))
        }
        // The menu only has common actions; toggle-type settings are all in the main window
        let paste = item(L.t("menu.pasteLast"), #selector(pasteLast))
        paste.isEnabled = Storage.latestSessionMD() != nil
        if HotKey.pasteLast?.isRegistered == true {
            let k = Shortcuts.pasteLast.menuEquivalent
            paste.keyEquivalent = k.key
            paste.keyEquivalentModifierMask = k.mods
        }
        menu.addItem(paste)
        // A recording just cancelled with ×: can be restored within 1 minute (CancelledRecording)
        if case .idle = state, CancelledRecording.available {
            menu.addItem(item(L.t("menu.restoreCancelled"), #selector(restoreCancelled)))
        }
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.openMain"), #selector(openMain)))
        let update = NSMenuItem(title: L.t("menu.checkForUpdates"), action: #selector(Updater.checkForUpdates(_:)), keyEquivalent: "")
        update.target = Updater.shared
        menu.addItem(update)
        menu.addItem(.separator())
        // "Settings…": the handler can't be named openSettings (macOS 26 automatically adds a gear icon
        // to that standard action, and the whole group gets indented to the right; tested)
        menu.addItem(item(L.t("menu.settings"), #selector(showSettingsPage)))
        menu.addItem(item(L.t("menu.shortcuts"), #selector(openShortcuts)))
        menu.addItem(microphoneMenu())
        menu.addItem(languagesMenu())
        // Reminders that need the user to act (shown only when there are any)
        var notes: [NSMenuItem] = []
        if FnKey.enabled, Shortcuts.talk.usesFn, let action = FnKey.systemFnAction {
            // In System Settings, pressing the 🌐 key also switches input source / opens emoji: suggest changing it to "Do Nothing"
            notes.append(item(L.t("menu.fnSystemAction", action), #selector(openKeyboardSettings)))
        }
        if FnKey.enabled, Shortcuts.talk.usesFn, let other = FnKey.conflictingApp {
            // Another app also uses fn: holding it records in both
            // Clicking opens the Shortcuts page in Settings (the fn switch and changing the key are both there)
            notes.append(item(L.t("menu.fnConflict", other), #selector(openShortcuts)))
        }
        if !AX.isTrusted { notes.append(item(L.t("menu.enableAX"), #selector(enableAccessibility))) }
        if !notes.isEmpty {
            menu.addItem(.separator())
            notes.forEach(menu.addItem)
        }
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.help"), #selector(openHelp)))
        menu.addItem(item(L.t("menu.community"), #selector(openCommunity)))   // Join the community: Discord invite link (Community in MainUI)
        menu.addItem(item(L.t("menu.feedback"), #selector(openFeedback)))   // Send feedback (FeedbackWindow.swift)
        menu.addItem(.separator())
        menu.addItem(item(L.t("menu.quit"), #selector(quit), key: "q"))
        return menu
    }

    /// "Microphone" submenu: follow the system default, or always use a specific input device (when Bluetooth
    /// headphones connect, the system switches to their mic automatically, which sounds much worse)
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

    /// "Language" submenu: the languages you speak (several allowed; none selected =
    /// auto-detect). A few common ones can be checked here, the rest in Settings
    private func languagesMenu() -> NSMenuItem {
        let sub = NSMenu()
        let chosen = Transcriber.spokenLanguages
        let auto = item(L.t("main.general.spokenAuto"), #selector(chooseLanguage(_:)))
        auto.state = chosen.isEmpty ? .on : .off
        sub.addItem(auto)
        sub.addItem(.separator())
        let names = Dictionary(Transcriber.languageChoices().map { ($0.code, $0.name) }, uniquingKeysWith: { a, _ in a })
        // Selected ones first, then a few common ones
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

    /// Paste the last result (menu, or the global shortcut, default ⌃⌥V): copy the most recent
    /// recording again, then press ⌘V for the user into the current text box
    @objc private func pasteLast() {
        guard let md = Storage.latestSessionMD(), let text = try? String(contentsOf: md, encoding: .utf8) else { NSSound.beep(); return }
        Task { @MainActor in
            await Clipboard.copy(session: text, dir: md.deletingLastPathComponent())
            // From the menu: wait for the menu to close and focus to return to the previous app;
            // from the shortcut: wait for ⌃⌥ and the like to be released (up to 1.5 s),
            // otherwise some apps go by the keys currently held and receive ⌃⌥⌘V instead of ⌘V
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
    @objc private func showSettingsPage() { MainWindow.shared.show(.general) }   // Not named openSettings: macOS 26 recognizes that standard action name, adds a gear icon and indents the whole group to the right
    @objc private func openFeedback() { FeedbackWindow.shared.show() }

    @objc private func toggleFn() {
        FnKey.enabled.toggle()
        if FnKey.enabled, !AX.isTrusted { enableAccessibility() }
        updatePill()
    }

    @objc private func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") { NSWorkspace.shared.open(url) }
    }

    /// The bottom pill follows the recording state
    private func updatePill() {
        let pill = PillController.shared
        pill.model.hint = FnKey.enabled && AX.isTrusted ? L.t("pill.hint.fn", Shortcuts.talk.display) : L.t("pill.hint.key", Shortcuts.toggle.display)
        switch state {
        case .idle:
            if case .done = pill.model.phase { return }   // Showing "Pasted / Copied"
            pill.set(.idle)
        case .starting: PasteCheck.cancel(); pill.set(.starting)
        case .recording: pill.set(.recording)
        case .stopping: pill.set(.processing(L.t("pill.saving")))
        case .processing(let msg): pill.set(.processing(msg))
        }
    }

    /// Cancel recording (the × on the left of the pill): no transcription, no paste, the recorded files are deleted
    private func requestCancel() {
        switch state {
        case .recording: Task { @MainActor in await cancelRecording() }
        case .starting: cancelWhenStarted = true
        default: break
        }
    }

    /// Start recording (fn, the button on the pill): only when idle
    private func requestStart() {
        if case .idle = state { toggle() }
    }

    /// Stop recording (fn, the stop button on the pill). Asked to stop while still
    /// starting (fn held and released quickly): stop as soon as it has started
    private func requestStop() {
        switch state {
        case .recording: toggle()
        case .starting: stopWhenStarted = true
        default: break
        }
    }

    private func item(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        if key == "r" {   // Start / stop: show the shortcut from Settings (default ⌥⌘R)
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
        var logo: NSImage?   // Say Here logo; nil when not bundled into the app (swift run), falls back to a system symbol
        switch state {
        case .idle:
            symbol = flash ? "checkmark.circle" : "record.circle"; title = ""; tint = nil
            if !flash { logo = StatusIcon.idle }
        case .starting:
            symbol = "record.circle"; title = ""; tint = nil; logo = StatusIcon.idle
        case .recording(let since):
            let s = Int(Date().timeIntervalSince(since))
            symbol = "stop.circle.fill"; title = String(format: " %d:%02d", s / 60, s % 60); tint = .systemRed
            logo = StatusIcon.recording()   // Red dot lit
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

    // MARK: - Recording

    @objc private func toggleAction() { toggle() }

    /// Sign-in service unreachable, recording with on-device transcription for now: whether this launch has already said so
    private var signInLaterShown = false

    private func toggle() {
        switch state {
        case .idle:
            // Sign-in required (see Account): if not signed in, sign in first, no recording. When the
            // sign-in service can't be reached (not live yet, offline), don't block:
            // record as usual (cloud if available), say "sign in later" on the pill (once per launch), and probe the sign-in service again
            if Account.shared.needsSignIn {
                if Account.shared.signInServiceDown {
                    Account.shared.reprobeSignInIfDown()
                    if !signInLaterShown {
                        signInLaterShown = true
                        // "Sign In" opens the sign-in page (the same one as in the guide and Settings → Account), and probes the sign-in service again:
                        // if it's still unreachable, the sign-in page says so and offers "Try Again"
                        // instead of a sign-in button that wouldn't work (see SignInStep)
                        PillController.shared.notice(L.t("account.signInLater"), action: L.t("account.signIn"),
                                                     icon: "person.crop.circle.badge.exclamationmark", seconds: 6, hold: true) {
                            Onboarding.shared.showSignIn()
                            Task { await Account.shared.probeSignInService() }
                        }
                    }
                } else {
                    Onboarding.shared.showSignIn()
                    Task { await Account.shared.probeSignInService() }   // In case the sign-in service is unreachable: let the next press record
                    NSSound.beep()
                    return
                }
            }
            // A modal dialog is open (e.g. the "Check for Updates…" result): it holds the main
            // thread, so recording can't start and the pill would stay on "Starting…".
            // Bring the dialog to the front first; record once it's closed
            if let modal = NSApp.modalWindow {
                NSApp.activate(ignoringOtherApps: true)
                modal.makeKeyAndOrderFront(nil)
                NSSound.beep()
                return
            }
            // The plan stored locally is Free: check with the backend while we're at it (no waiting for the result; this
            // recording uses the current plan; if they paid elsewhere, the next one uses the cloud again)
            Account.shared.refreshIfFreeStale()
            // Note the cursor position now: record the screen the cursor is on (with multiple displays)
            let cursor = CGEvent(source: nil)?.location
            stopWhenStarted = false
            cancelWhenStarted = false
            state = .starting   // Claim the state immediately: clicking again while a permission prompt is up won't start a second recording
            keyDownAt = CACurrentMediaTime()
            // Open each app's web accessibility tree as early as possible: Electron needs about 2 s before its content can be read.
            // The frontmost app (most likely where we'll paste) may use AXEnhancedUserInterface when it doesn't
            // honor AXManualAccessibility; other apps on screen only get the former (see WebAXSession)
            let front = NSWorkspace.shared.frontmostApplication
            WebAXSession.shared.beginRecording(front: front?.processIdentifier)   // Nothing is turned off while recording; the EUI opened for another app during the previous recording is turned off first
            if AX.isTrusted {
                if let front { WebAXSession.shared.enable(front.processIdentifier, allowEUI: true) }
                Windows.onScreen().forEach { WebAXSession.shared.enable($0.pid) }
            }
            // Read the text in the cursor's window that the user will most likely reply to, split into words for
            // speech recognition (read in the background; the stream's config waits up to 0.7 s for it).
            // Only read with cloud transcription: on-device transcription promises that audio and
            // screen never leave this Mac, and there's no point reading for nothing.
            // Which provider is used is decided by the backend when it issues the token (ElevenLabs only when Soniox fails),
            // unknown at key-down: read anyway, and discard after stopping if connected to ElevenLabs (see PostProcessor)
            keyDownContext = CloudTranscriber.available ? ScreenContextRead.start(front: front) : nil
            Task { @MainActor in await startRecording(displayAt: cursor) }
        case .recording: Task { @MainActor in await stopRecording() }
        default: NSSound.beep()
        }
    }

    @MainActor
    private func startRecording(displayAt cursor: CGPoint?) async {
        RecordingPlayback.pauseAll()   // Pause any screen recording playing in a record's details first: before the microphone starts, or a bit of its sound gets recorded
        // Settle whether the text pasted last time was edited (reads the text box in the background; word
        // learning is deferred until after recording starts, so it doesn't hold up the start)
        CorrectionLearner.shared.finish(recordingStarts: true)
        flash = false
        var started = false
        // Didn't start (no screen recording permission, screen recording failed to start…): still schedule closing the web accessibility
        // trees opened before the start (opening cancelled the pending close; if nobody schedules it again, they stay open)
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
        // Accessibility (reading the selected original text, button names): ask proactively
        // only once; after that it can be turned on from the right-click menu.
        // The system's own permission prompt only shows when the app is in the foreground,
        // and a menu bar app usually isn't, so we ask with our own dialog.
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
                return   // Grant permission first; no recording this time
            }
        }

        do {
            let dir = try Storage.newSessionDir()
            // "Help improve Say Here": who this recording belongs to and on what basis it may be uploaded; queued only if still the
            // same when processing ends; on-device transcriptions aren't uploaded (audio doesn't leave this Mac).
            // Only the start of recording counts: a recording whose cloud transcription failed midway and fell back to on-device is still
            // queued; its audio was already sent to the cloud; "doesn't leave this Mac" means having chosen on-device transcription
            if Features.contribute { Contribute.recordingStarted(dir: dir, local: !CloudTranscriber.available) }
            let rec = ScreenRecorder()
            rec.onLevel = { level in DispatchQueue.main.async { PillController.shared.push(level: level) } }
            rec.onUnexpectedStop = { [weak self] _ in
                Task { @MainActor in
                    guard let self, case .recording = self.state else { return }
                    await self.stopRecording()   // Stop automatically and save what has been recorded
                }
            }
            // Build the hint layer (laser pointer, click markers) first: once this app has a window, screen recording can exclude it by app
            let overlay = PointerOverlay(displayBounds: ScreenRecorder.displayBounds(at: cursor))
            // Other screens: also show the laser pointer and click markers (also built first); actions there are screenshotted separately
            let mainID = ScreenRecorder.displayID(at: cursor ?? CGEvent(source: nil)?.location ?? .zero) ?? CGMainDisplayID()
            let others = OtherScreen.current(excluding: mainID).map { (screen: $0, overlay: Optional(PointerOverlay(displayBounds: $0.bounds))) }
            // Cloud live transcription: exchange the token and connect first (about 0.4 s, in parallel with starting
            // screen recording); once recording starts, stream the microphone audio as it's recorded
            // This recording's ID: sent along when getting the cloud token, cleaning up and reporting usage (see Account.reportUsage)
            let recordingID = UUID().uuidString.lowercased()
            try? recordingID.write(to: dir.appendingPathComponent(".recording-id"), atomically: true, encoding: .utf8)
            let stream = CloudTranscriber.available ? CloudTranscriber(t0: 0) : nil
            stream?.recordingID = recordingID
            stream?.screenContext = keyDownContext
            stream?.start()
            // Local transcription: if the model is already downloaded, transcribe while recording (if not,
            // transcribe the whole thing after recording, showing download progress meanwhile)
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
            // The screen the recorder actually picked differs from the one computed above (cursor right
            // at the border of two screens): that one doesn't count as an "other screen"
            let otherScreens = others.filter { o in
                if o.screen.bounds == rec.displayBounds { o.overlay?.close(); return false }
                return true
            }
            let shots = ScreenShots(dir: dir, screens: otherScreens.map(\.screen))
            tr.screenShots = shots
            screenShots = shots
            tr.start(t0: rec.t0, displayBounds: rec.displayBounds, overlay: overlay, others: otherScreens)
            // Screenshots and on-screen text recognition during recording: when an action reaches its screenshot
            // time, grab the current frame from the screen recording stream and OCR it in the background
            let live = LiveShots()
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
            Onboarding.shared.recordingStarted()   // The guide's "Dictate" step: the text box shows "Listening…" and the timer starts
            Sounds.play(.start)   // Once you hear this, you can talk
            AudioDucker.shared.duck()   // After the start sound, lower other apps' audio (Settings: unchanged / lower / mute)
            // Local transcription: load the model in the background while recording (about 5 s), so there's no wait at stop
            if cloud == nil { Task { await WhisperHost.shared.preload() } }
            PillController.shared.model.elapsed = 0
            // The maximum recording length follows the plan (see RecordingLimit): the plan's per-recording
            // limit (Free 3 minutes by default, Pro and trial 60 minutes, set by the backend);
            // without a plan (sign-in off, not signed in, backend not charging), 60 minutes. When reached, it
            // stops automatically and saves as usual, so forgetting to stop won't record forever.
            // With cloud transcription, also check how long this connection may record (max_seconds on the
            // transcription token, known only once we have the token; 60 minutes if absent):
            // past that, the connection drops and the whole recording has to be re-sent. All decided at the start, never changed midway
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
                // Near the limit (30 s left on Free, 1 minute on Pro and without a plan): the pill
                // switches to a countdown, with a very soft sound. Only once, no upgrade pitch
                if c - elapsed <= RecordingLimit.warnLead(cap: c, free: free) {
                    PillController.shared.model.remaining = max(0, c - elapsed)
                    if !warned { warned = true; Sounds.warn() }
                }
                guard elapsed >= c else { return }
                // Time's up: wait for the next pause to stop (up to 3 more seconds), the same path as
                // clicking ■ (transcribe, paste, save to history); notify after pasting
                finishing = true
                // Notify even without a plan: Settings no longer has "maximum recording length", and without a word the user wouldn't know why it stopped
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

    /// At the recording limit: wait for a pause (the last few levels all low) before
    /// stopping, up to 3 s; if the user stops or cancels meanwhile, leave it.
    /// Calls after once stopped (transcription and paste done)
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

    /// Discard this recording: stop screen recording, the transcription connection and screenshots, delete the session folder, return to
    /// idle (cancel clicked while holding fn: releasing fn won't stop it again, since the state is no longer recording)
    @MainActor
    private func cancelRecording() async {
        guard let rec = recorder, let tr = tracker, let dir = sessionDir else { return }
        AudioDucker.shared.restore()
        tickTimer?.invalidate(); tickTimer = nil
        state = .stopping
        Onboarding.shared.recordingStopped()   // Cancelled too: stop "Listening…" in the guide
        let events = await tr.stop()
        WebAXSession.shared.endRecording()   // Won't paste: EUI turns off after about 60 s
        recorder = nil; tracker = nil; sessionDir = nil
        liveTimer?.invalidate(); liveTimer = nil
        liveShots?.stop(); liveShots = nil
        screenShots?.cancel(); screenShots = nil
        cloud?.cancel(); cloud = nil
        localStream?.cancel(); localStream = nil
        // Save the screen read into the recording folder: the pinyin fallback still works when this recording is restored
        if let ctx = keyDownContext {
            DispatchQueue.global(qos: .utility).async {
                if let r = ctx.wait(until: ctx.keyDown + ScreenContext.readDeadline), r.source != "none" { r.save(in: dir) }
            }
        }
        keyDownContext = nil
        try? await rec.stop()
        Task { await WhisperHost.shared.release() }   // The model preloaded during recording
        // Keep it for 1 minute first (can be restored after a mis-click, see CancelledRecording): the pill shows
        // "Recording cancelled" and "Restore", and the menu has it too. Delete right away if no video was recorded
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
        // Stays on the pill only a few seconds (like the other undo notices, not dismissed while the mouse is
        // on it): it used to stay a full minute.
        // Within that minute the menu's "Restore Cancelled Recording" still restores it; starting a
        // new recording dismisses it, and it doesn't pop up again after that recording
        CancelledRecording.showNotice(tag: kept.tag) { [weak self] in self?.restoreCancelled() }
    }

    /// Restore the recording just cancelled: transcribe, clean up, copy and paste as usual (the live
    /// transcription during recording was cut off, so re-transcribe from the screen recording's audio)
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
        // What kind of place we're pasting into (ToneTarget.category: the tone follows it): as of the
        // moment stop is pressed, read in the background alongside the final transcription
        let front = NSWorkspace.shared.frontmostApplication
        let target = Task.detached(priority: .userInitiated) { ToneTarget.category(front: front) }
        // The frontmost app at stop is most likely where we'll paste (including one switched to
        // midway): open its web accessibility tree now (AXEnhancedUserInterface allowed),
        // built while transcribing, so the check after recording doesn't have to wait. tr.stop() below schedules closing it
        if AX.isTrusted, let front { WebAXSession.shared.enable(front.processIdentifier, allowEUI: true) }
        // Diagnostics: time for each step, transcription method, failure reasons (no content), written
        // to .diag.json, reported when anonymous analytics is on (see Telemetry.swift)
        let diag = RecordingDiag()
        RecordingDiag.current = diag
        tickTimer?.invalidate(); tickTimer = nil
        state = .stopping
        Onboarding.shared.recordingStopped()
        AudioDucker.shared.restore()   // Restore the volume first, so the stop sound plays at normal volume
        Sounds.play(.stop)
        let events = await tr.stop()
        // Time from the shortcut press to screen recording start and to the first microphone samples (look here when the
        // start of speech gets cut off; the screen read runs in the background and shouldn't slow it down)
        if keyDownAt > 0 {
            diag.set("keydown_to_t0_ms", Int((rec.t0 - keyDownAt) * 1000))
            if let a = rec.firstAudioAt { diag.set("keydown_to_audio_ms", Int((a - keyDownAt) * 1000)) }
        }
        WebAXSession.shared.endRecording(processing: true)   // Continue with transcription and paste: EUI decides when to turn off at paste time (see armAfterPaste)
        recorder = nil; tracker = nil
        liveTimer?.invalidate(); liveTimer = nil
        let live = liveShots
        liveShots = nil
        // One last look at actions that just reached their screenshot time, then no more screenshots
        live?.poll(events: events, now: CACurrentMediaTime() - rec.t0) { rec.currentFrame() }
        live?.stop()
        // Screenshots still being taken on other screens: wait for them (up to 3 s; taken in the background, usually long done)
        let shots = screenShots
        screenShots = nil
        await shots?.finish()
        do { try await rec.stop() } catch {
            // Recording already stopped midway and similar cases: the video written so far
            // is usually still usable; save the events and process as usual
            guard FileManager.default.fileExists(atPath: Storage.videoURL(in: dir).path) else {
                state = .idle
                cloud?.cancel(); cloud = nil
                localStream?.cancel(); localStream = nil
                keyDownContext = nil
                Self.saveRaw(dir: dir, events: events, meta: SessionMeta(startedAt: startedAt, videoWidth: Int(rec.videoSize.width),
                                                                         videoHeight: Int(rec.videoSize.height)))
                Task { await WhisperHost.shared.release() }   // The model preloaded during recording
                WebAXSession.shared.armAfterPaste()   // Won't paste anymore: EUI turns off after about 60 s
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

    /// After recording (or restoring a just-cancelled one): transcribe, clean up, screenshot,
    /// copy; paste if the cursor is in a text box, otherwise pop up the result card
    @MainActor
    private func processRecording(dir: URL, events: [InputEvent], meta: SessionMeta, cloud stream: CloudTranscriber?,
                                  local: LocalStreamTranscriber?, live: LiveShots?, target: Task<ToneCategory?, Never>,
                                  screen: ScreenContextRead? = nil, diag: RecordingDiag) async {
        // After pasting or showing the card (or with nothing to paste): keep the AXEnhancedUserInterface opened for the
        // paste target about 60 s more, turning it off once that app isn't frontmost (see WebAXSession)
        defer { WebAXSession.shared.armAfterPaste() }
        // The "Help improve Say Here" ownership noted at recording start: recorded() deletes it after
        // reading; errors and failed transcriptions that never get there delete it here
        defer { Contribute.discardStamp(dir) }
        state = .processing(L.t("progress.processing"))
        // Still processing after 30 s (test users saw it spin forever): log an entry to see
        // which step it's stuck on (the one after the last step in stages_ms)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak diag] in
            guard let diag, RecordingDiag.current === diag else { return }
            diag.write(to: dir)
            var p = diag.props
            p["where"] = "processing"; p["code"] = "slow"   // The backend only accepts app_launch / recording / error / crash / hang
            Telemetry.record("error", p)
        }
        do {
            let md = try await PostProcessor.run(dir: dir, events: events, meta: meta, cloud: stream, local: local, live: live, target: target,
                                                 screenContext: screen) { msg in
                DispatchQueue.main.async { self.state = .processing(msg) }
            }
            lastSessionMD = md
            // Nothing recorded (no speech, no actions to list): don't copy or paste, so we don't paste a "nothing here" line into the text box
            if PostProcessor.capturedNothing(dir: dir) {
                diag.set("nothing", true); diag.setContentCounts(dir: dir); diag.mark("total"); diag.write(to: dir)
                Telemetry.record("recording", diag.props); RecordingDiag.current = nil
                Contribute.recorded(dir: dir)   // Recordings with nothing recognized are useful for improving recognition too
                state = .idle
                PillController.shared.finish(L.t("status.nothing"))
                let active = dir
                DispatchQueue.global(qos: .utility).async { Storage.cleanup(excluding: active) }
                return
            }
            // Transcription failed (sign-in needed, update needed, local model not downloaded, timeout…) and there
            // are no actions to list: don't copy or paste (don't paste an error into the text box);
            // the record stays in history (with the reason in it), the pill says so, and "View" opens Home, where that record can be re-transcribed.
            // With screenshots and actions, copy and paste as usual: the text part says transcription failed and can be re-transcribed later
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
            // Copy the whole session.md: once pasted into the text box, it can still be edited before sending
            let text = try? String(contentsOf: md, encoding: .utf8)
            if let text {
                await Clipboard.copy(session: text, dir: dir)
            } else {
                Clipboard.copyPlain(md.path)
            }
            let copiedAt = CFAbsoluteTimeGetCurrent()
            // Is the cursor in a text box (InputFocus.decide, all cross-process reads in the background): yes → paste
            // right in; definitely not → pop up the result card from the bottom pill;
            // can't tell (the app exposes nothing, the web tree can't be built, the read timed out…) →
            // first try making it readable and wait a bit; if still unclear, press ⌘V anyway
            // (except apps where ⌘V does damage, such as file managers and canvases, see BlindPaste); if
            // the paste can't be verified afterwards, tell the user to press ⌘V themselves.
            // The guide's "Dictate" step with the guide in front: the guide writes the text straight into its
            // practice box (AX doesn't count our own window as a text box); counts as pasted, no ⌘V
            let practice = Onboarding.shared.takesDictation
            var focus: FocusDecision?
            if !practice, Clipboard.autoPasteIntoInput {
                var d = await InputFocus.decide()
                // The app changed between the check and here (the check already re-ran for the new
                // app): ⌘V would go to an app that wasn't checked, so show the card instead
                if d.action != .card, NSWorkspace.shared.frontmostApplication?.processIdentifier != d.frontPID {
                    d.action = .card
                    d.moved = true
                }
                d.record(in: diag)
                focus = d
            }
            let blind = focus?.action == .blindPaste
            var pasted = practice || focus?.action == .paste || blind
            // Blind paste (can't tell where the cursor is; 微信 (WeChat) is like that): only say "Pasted into
            // …" if the clipboard was actually read; after ⌘V, wait a moment (up to 0.3 s);
            // if not read, same as the cursor not being in a text box: "Copied" plus the result card; if it later turns out to
            // have pasted (a late read), close the card and correct the message (see PasteCheck.pillAction).
            // Before, pressing ⌘V immediately said "Pasted into 微信", even with focus on the chat history and
            // nothing pasted, and only after 1.8 s changed to "Didn't paste?"
            var claim = PasteCheck.Claim.pasted
            var pastedLabel = L.t("status.pasted")
            var claimWaitMs: Int?
            let relabel = PillRelabel()
            if pasted, !practice {
                // Settle the previous paste first (before pressing ⌘V: text pasted this time must not count as an edit of the previous one)
                CorrectionLearner.shared.finish(reason: "next_paste")
                // Before pressing ⌘V, check once more that it's still the app we checked (reading ChatGPT's mode and deleting the
                // previous segment's note both take a moment; a floating window like Spotlight may have closed):
                // if not, don't paste; show the card. When deleting the previous segment's note, whether
                // it pasted is known only after the deletion finishes (up to about 1 s)
                if await PasteController.shared.autoPasted(blind: focus?.verifiesByRead == true, expectedPID: focus?.frontPID,
                                                            focusPID: focus?.focusPID, diag: diag) {
                    // Start tracking only once ⌘V was actually pressed: if the user fixes a misheard
                    // word after the paste, the corrected word is added to the dictionary
                    if let text { CorrectionLearner.shared.willPaste(session: text, dir: dir) }
                    // Say exactly where it went ("Pasted into Claude"): the user wants to confirm it didn't land in the wrong
                    // place. With focus in another app's floating window (Spotlight and the like), name that app
                    if let target = focus?.otherApp ?? PasteController.shared.pasteTargetName() { pastedLabel = L.t("main.meta.pastedInto", target) }
                    // Pasted into a notification's reply box: which app the banner belongs to is read in the background (⌘V already pressed, so the
                    // paste isn't held up; up to 0.1 s, stops on error); once read, it becomes "Pasted into 微信 notification reply"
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
                // Read the text box back after pasting (in the background, with a timeout): readable but this text isn't there
                // = not pasted; tell the user to press ⌘V themselves (the content is already on the clipboard).
                // Blind pastes (text box unreadable): nobody read the clipboard after we put it
                // there, and ⌘V didn't get it read either = not pasted; same hint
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
                        // The first time text with action lines is pasted into an agent: explain once what those lines
                        // are, only when it surely went in (verified, in a terminal, sent with Return);
                        // when not pasted or uncertain, say nothing and don't record it as said (ActionLineTip)
                        if ActionLineTip.shownVerdicts.contains(verdict) { ActionLineTip.pasted(text, agentVersion: agentVersion) }
                    })
                }
            }
            flash = true
            state = .idle
            Onboarding.shared.recordingFinished(pasted: pasted, dir: dir)
            History.shared.recorded(dir: dir, pasted: pasted)   // History and stats in the main window; paste target = the frontmost app right now
            // The Free plan's first recording switches to on-device transcription: tell the user clearly that the
            // experience changed (a card in the top right, once per account; one more reminder a few days later)
            if Features.account {
                let model = (try? JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: dir.appendingPathComponent("transcript.json"))))?.model
                Account.shared.recordingFinished(usedLocal: model == "local" && CloudTranscriber.mode == "cloud" && CloudGate.block == .plan)
            }
            diag.set("paste", pasted ? "auto" : "card")
            // Whether the pill first said "Pasted into …" or only "Copied" (blind paste not yet seen being read), and how long we waited for the read
            if pasted, !practice {
                diag.set("paste_claim", claim == .pending ? "pending" : "pasted")
                if let claimWaitMs { diag.set("paste_claim_wait_ms", claimWaitMs) }
            }
            diag.set("target", PasteController.shared.contentKind())
            diag.set("screenshots", ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.range(of: #"^\d+\.jpg$"#, options: .regularExpression) != nil }.count)
            diag.setContentCounts(dir: dir)   // How many places were pointed at and how many words were spoken (counts only)
            diag.mark("total"); diag.write(to: dir)
            Telemetry.record("recording", diag.props); RecordingDiag.current = nil
            Contribute.recorded(dir: dir)   // With "Help improve Say Here" on: upload after 200 s (once the user is done editing in the result card and edit tracking has ended)
            if pasted {
                // Blind paste not yet seen being read: say only "Copied" for now (which is true), say
                // more once verified (see onLanded / onMissed above, PasteCheck.pillAction)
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

    /// A better wording for the pill's "Pasted into …" was read later (which app the notification banner is
    /// from): if not shown yet, keep it for when it is; if the original is already showing, replace it
    @MainActor
    final class PillRelabel: Sendable {
        nonisolated(unsafe) private(set) var label: String?
        func set(_ new: String, replacing old: String) {
            label = new
            if case .done(let shown) = PillController.shared.model.phase, shown == old { PillController.shared.finish(new) }
        }
    }

    /// Update the pill per the result of PasteCheck.pillAction (after the auto-paste at the end of a recording)
    @MainActor
    private static func showPill(_ action: PasteCheck.PillAction, label: String, text: String?, dir: URL) {
        let pill = PillController.shared
        switch action {
        case .pastedLabel: pill.finish(label)
        case .copiedWithCard:
            pill.finish(L.t("status.copied"), seconds: 4)
            if let text { pill.showResult(session: text, dir: dir) }
        case .closeCardPastedLabel:
            // The result card shown when nothing was read within 0.3 s: it did paste after all, so close it to avoid a
            // contradiction. Only this recording's card (leave it if the user opened another recording's card meanwhile)
            if pill.shownResultDir?.standardizedFileURL == dir.standardizedFileURL { pill.closeResult() }
            pill.finish(label)
        case .missedNotice:
            pill.notice(L.t("paste.missed"), tag: PasteCheck.noticeTag, action: "", icon: "doc.on.clipboard", seconds: 8, urgent: true)
            if case .done = pill.model.phase { pill.set(.idle) }   // Replace "Pasted into …"
        case .cancelMissedNotice: pill.cancelNotice(tag: PasteCheck.noticeTag)   // Late arrival: it did paste after all; take back the hint
        case .nothing: break
        }
    }

    /// Save the raw events and metadata separately, so post-processing can be re-run
    /// from the command line if it fails: SayHere --process <folder>
    static func saveRaw(dir: URL, events: [InputEvent], meta: SessionMeta) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try? enc.encode(events).write(to: dir.appendingPathComponent(".raw-events.json"))
        try? enc.encode(meta).write(to: dir.appendingPathComponent(".meta.json"))
    }

    // MARK: - Other actions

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
