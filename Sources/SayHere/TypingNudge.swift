import AppKit

/// Typing nudge: after a stretch of typing in another app's text field, the small pill gently suggests "Try holding fn and talking instead",
/// with "Don't Remind Me".
/// - Only counts key presses; never records which keys or what was typed
/// - Not counted in password fields: password fields with "Secure Input" on never send us keystrokes at all;
///   ones without it (some web pages, Electron, Java password fields)
///   are recognized through Accessibility (role or subrole AXSecureTextField, or AXProtectedContent present). That query is cross-process,
///   so it runs in the background: once when each stretch of typing starts, again every 10 keys, and once more right before nudging;
///   Tab or Return (focus moves) starts a new stretch
/// - Turning the switch off also removes the global key monitor; turning it back on installs it again
/// - Very restrained: only 40 keys in a row (pauses no longer than 3 seconds) count as "typing"; at most once every 3 hours and twice a day;
///   no nudge right after talking (within 20 minutes), while recording, or while the setup assistant is open;
///   none in terminals, code editors, or password managers
/// - Can be turned off in Settings → Shortcuts & Recording; clicking "Don't Remind Me" on the nudge also turns off this switch
/// Needs Accessibility permission (global key monitor); without it nothing comes in, so there's no nudge
@MainActor
final class TypingNudge {
    static let shared = TypingNudge()

    /// The switch (on by default). Turning it off also removes the global key monitor
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "typingNudge") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "typingNudge")
            shared.updateMonitor()
        }
    }

    /// Recording / processing (set by AppDelegate): no nudge then
    var isBusy: () -> Bool = { false }

    static let burstKeys = 40           // how many keys in a row count as "typing"
    static let maxGap: Double = 3       // a pause longer than this between two keys restarts the count
    static let minInterval: Double = 3 * 3600
    static let maxPerDay = 2
    static let quietAfterDictation: Double = 20 * 60

    /// Apps with no nudge: terminals, code editors (what's typed is code), password managers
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
    private var burst = 0               // which stretch of typing this is (to match up results coming back from the background)
    private var burstSecure = false     // this stretch is typed in a password field: not counted

    /// Called once by AppDelegate at launch; installs the monitor only if the switch is on
    func start() {
        started = true
        updateMonitor()
    }

    /// Install the global key monitor if the switch is on, remove it if off
    func updateMonitor() {
        guard started else { return }
        if Self.enabled, monitor == nil {
            // The global key monitor only receives events while another app is frontmost (typing in our own windows doesn't come in)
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

    /// Tab, Return: focus most likely moves (e.g. from username to password), so the next key starts a new stretch (and rechecks for a password field)
    nonisolated private static func switchesFocus(_ e: NSEvent) -> Bool {
        e.keyCode == 48 || e.keyCode == 36 || e.keyCode == 76   // Tab, Return, keypad Enter
    }

    /// Only keys that type characters count: letters, digits, punctuation, space; with ⌘ ⌃ ⌥ it's a shortcut; Delete, Return, arrow keys and the like don't count
    nonisolated private static func isTyping(_ e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let s = e.charactersIgnoringModifiers?.unicodeScalars.first else { return false }
        if CharacterSet.controlCharacters.contains(s) { return false }        // Return, Tab, Delete, Esc
        if (0xF700...0xF8FF).contains(s.value) { return false }               // arrow keys, function keys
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
            checkSecure()   // a new stretch: check in the background whether focus is a password field
        }
        lastKey = now
        guard !burstSecure else { return }   // not counted in password fields
        count += 1
        if count % 10 == 0 { checkSecure() }   // recheck every 10 keys (focus may have moved into a password field)
        guard count >= Self.burstKeys else { return }
        count = 0   // this stretch is counted, start over whether or not we nudge
        guard shouldShow(now: now) else { return }
        // The last two ask Accessibility across processes: ask in the background, then nudge back on the main thread
        let id = burst
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = !Self.focusIsSecure() && AX.focusedTextInput()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if ok, id == self.burst, self.shouldShow(now: now) { self.show(now: now) } }
            }
        }
    }

    /// Check in the background whether focus is a password field; if it's still the same stretch when the answer comes back,
    /// mark it "in a password field" and stop counting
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

    /// Whether focus is a password field: role or subrole AXSecureTextField, or AXProtectedContent present.
    /// A cross-process query (waits at most 0.25 seconds), only called on a background thread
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

    /// Cheap conditions (no cross-process calls): only when all hold do we ask Accessibility in the background
    private func shouldShow(now: Date) -> Bool {
        let d = UserDefaults.standard
        guard Onboarding.done, !Onboarding.shared.isShowing, !isBusy() else { return false }
        guard !TestBuild.yieldKeys else { return false }   // test build: while the release build is open, fn belongs to it, so don't suggest pressing fn here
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
