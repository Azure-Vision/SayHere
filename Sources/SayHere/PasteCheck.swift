import AppKit

/// After auto-paste, confirms whether it went in (read-only, read in the background, every read with a timeout, never blocking the main thread).
/// Looks at 0.35, 1, 1.8 and 2.8 s after ⌘V (the first look is early: a paste that landed
/// is known right away, before the user presses Return to send and clears the field):
/// - The focused field's full text is readable: it contains one of the sentences just
///   spoken, or differs from what was read before ⌘V (the app reformatted on paste or turned
///   a link into a card, so no sentence matches; still counts): pasted. Unchanged all four times:
///   not pasted, call onMissed (tells the user to press ⌘V; the content is on the clipboard).
///   A genuine read of the clipboard after ⌘V also counts as pasted (fields that
///   accept but don't show it, e.g. claude.ai turning long pastes into attachments).
///   "Genuine read" excludes the system's own read: ordinary content is read by the
///   system (Universal Clipboard) a dozen or so ms after it's written and cached,
///   and apps pasting later use that cache without asking us. That read used to count
///   as pasted, so 飞书 (Feishu / Lark) showed "Pasted" even when nothing went in
///   (tested 2026-11-30: ordinary content is read after 14 ms; content marked "transient" or "concealed" isn't). So before ⌘V,
///   a copy that was read (or just written) is rewritten with the transient marker, so the other app must
///   ask when pasting (PasteController.pasteNow), and the system's read doesn't count (genuineReadAt).
///   Return pressed (may already be sent and cleared) or focus moved to another field: no verdict, no hint;
/// - Field not read before ⌘V (nothing to compare): pasted if the spoken words show up or the clipboard was genuinely read;
/// - Full text unreadable (fields without Accessibility support, terminals) or focus moved to another app: no verdict, no hint;
///   except blind pastes (⌘V pressed without knowing where the cursor is, see InputFocus): if the clipboard copy (or the one rewritten before ⌘V,
///   see PasteController.pasteNow) still hasn't been read at 1.8 s, it didn't go in (the rewritten
///   copy carries the transient marker, so the system and clipboard tools don't read it).
///   Deciding at 1 s is too early: slow apps can't make it.
/// If it lands within 8 s after the hint (slow app): call onLate to take the hint back
/// (readable fields: watch for the text; blind pastes: watch for a clipboard read).
/// Recordings with actions and no speech aren't checked (no words to look for; blind pastes still watch for a clipboard read).
/// The verdict goes into this recording's diagnostics (.diag.json paste_check: text / changed / read / missed / missed_blind / sent / focus_moved /
/// app_switched / unreadable / terminal / landed_after_notice), so cases like 飞书's "said pasted, actually not" can be found in diagnostics later
enum PasteCheck {
    private static let queue = DispatchQueue(label: "sayhere.pastecheck", qos: .utility)
    nonisolated(unsafe) private static var current = 0   // changed and read on the main thread only
    /// When to look, in seconds after ⌘V (counted from ⌘V, not from the end of the
    /// previous read: doesn't drift even when the app is stalled and a read takes 0.5 s)
    private static let checkTimes: [Double] = [0.35, 1.0, 1.8, 2.8]
    /// Which look decides for blind pastes (at 1.8 s)
    private static let blindDecideAttempt = 2
    private static let maxFieldLength = 200_000
    /// After the "didn't paste" hint, how much longer to watch for a paste (late ones take the hint back)
    private static let lateWatch: Double = 8
    /// Tag of the "didn't paste" notice (for taking it back)
    static let noticeTag = 0x9A57
    /// How long after ⌘V a blind paste keeps watching for a read (the deciding look plus the late-read watch after the hint).
    /// Late reads of a two-step paste in this window still continue with the attachments (see PasteController.afterRead)
    static var blindWatchSeconds: Double { checkTimes[blindDecideAttempt] + lateWatch }
    /// When the user last pressed Return (noted in FnKey's interception, main thread): Return after ⌘V means the field may already be sent and cleared
    nonisolated(unsafe) private static var returnAt: CFAbsoluteTime = 0

    /// Key down (called from FnKey's interception, main thread): only Return counts (main keyboard and keypad), no other keys are recorded.
    /// ⇧Return and ⌥Return insert a newline in chat boxes, they don't send
    static func noteKeyDown(_ code: Int64, flags: CGEventFlags) {
        if isSend(code: code, flags: flags) { returnAt = CFAbsoluteTimeGetCurrent() }
    }
    static func isSend(code: Int64, flags: CGEventFlags) -> Bool {
        (code == 36 || code == 76) && flags.intersection([.maskShift, .maskAlternate]).isEmpty
    }

    /// What one check needs
    private struct Run {
        let id: Int
        let pid: pid_t
        /// The process the field belongs to: usually pid; when focus is in another process's
        /// floating window (a notification banner's reply box, Spotlight), that process
        var fieldPID: pid_t? = nil
        let bundleID: String
        let lines: [String]
        /// When ⌘V was pressed
        let since: CFAbsoluteTime
        /// Blind pastes: from when a "read" counts (see verify)
        let blindSince: CFAbsoluteTime?
        /// The focused field before ⌘V and its full text (recorded by PasteController; nil if not read)
        let element: AXUIElement?
        let before: String?
        /// At ⌘V the topmost window / focus belonged to another app (PasteController.PasteAttempt.elsewhere): a clipboard read doesn't count as pasted
        let elsewhere: Bool
        /// This recording's folder: the verdict goes into its .diag.json
        let dir: URL?
        let onMissed: @MainActor () -> Void
        let onLate: @MainActor () -> Void
        /// Reached a "pasted" verdict (text / changed / read): blind pastes wait for this before saying "Pasted into …" (see AppDelegate)
        let onLanded: @MainActor () -> Void
        /// Told which verdict each time one is reached (conclude) (ActionLineTip only speaks up when it surely went in)
        var onVerdict: @MainActor (String) -> Void = { _ in }
    }

    /// A new recording starts: the previous check still running is void, and its "didn't paste" hint (showing or queued) is taken back —
    /// otherwise the first paste's hint would pop up after the second was pasted, with the second on the clipboard, and following it would paste the second twice
    @MainActor
    static func cancel() {
        current += 1
        PillController.shared.cancelNotice(tag: noticeTag)
        // The previous blind paste's pending continuation is void too. Non-blind ones (Notion sequential, two-step for Slack etc.) are left to finish:
        // every step checks the frontmost app, and cutting it now would paste only half and leave the clipboard on a middle piece (review feedback)
        if PasteController.shared.blindPending { PasteController.shared.voidSequence() }
        PasteController.shared.cancelWebChecks()   // the screenshot check after pasting into an unrecognized web page: no more hints for the previous one
    }

    /// blindSince: for blind pastes, when this content went on the clipboard. The real start is PasteController.blindWrittenAt (the copy rewritten before ⌘V);
    /// if it wasn't rewritten (the clipboard was no longer ours), from blindSince: if anyone read it
    /// after that, the other app may paste from the system's cache without asking us, so no verdict.
    /// dir: this recording's folder (the verdict goes into .diag.json)
    @MainActor
    static func verify(session text: String, blindSince: CFAbsoluteTime? = nil, dir: URL? = nil, onMissed: @escaping @MainActor () -> Void,
                       onLate: @escaping @MainActor () -> Void = {}, onLanded: @escaping @MainActor () -> Void = {}, focusPID: pid_t? = nil,
                       onVerdict: @escaping @MainActor (String) -> Void = { _ in }) {
        guard AX.isTrusted, let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier, bundleID = app.bundleIdentifier ?? ""
        // Look for the spoken words: the first 24 characters of each sentence (a paste may join
        // sentences into one line or be reformatted per app, so whole sentences may not appear verbatim)
        let lines = CorrectionRules.speechLines(session: text).map { String(CorrectionRules.clean($0).prefix(24)) }.filter { $0.count >= 4 }
        guard !lines.isEmpty || blindSince != nil else { return }
        current += 1
        // What PasteController recorded at the moment of ⌘V (only if just pressed, and pressed for this app)
        let now = CFAbsoluteTimeGetCurrent()
        let attempt = PasteController.shared.takeAttempt().flatMap { now - $0.at < 3 && $0.pid == pid ? $0 : nil }
        let run = Run(id: current, pid: pid, fieldPID: focusPID, bundleID: bundleID, lines: lines, since: attempt?.at ?? now,
                      blindSince: blindSince.map { max($0, PasteController.shared.blindWrittenAt) },
                      element: attempt?.element, before: attempt?.value, elsewhere: attempt?.elsewhere ?? false,
                      dir: dir, onMissed: onMissed, onLate: onLate, onLanded: onLanded, onVerdict: onVerdict)
        check(run, attempt: 0)
    }

    @MainActor
    private static func check(_ r: Run, attempt: Int) {
        let wait = max(0.05, r.since + checkTimes[attempt] - CFAbsoluteTimeGetCurrent())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            guard current == r.id else { return }   // recorded and pasted again: drop this one
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == r.pid else { conclude(r, "app_switched"); return }
            queue.async {
                // Terminals (including an editor's integrated terminal) read as the whole screen's text,
                // not a field: no verdict. Needs an Accessibility tree read, so not on the main thread
                if Clipboard.focusInTerminal(bundleID: r.bundleID) {
                    DispatchQueue.main.async { if current == r.id { conclude(r, "terminal") } }
                    return
                }
                let read = readField(r)
                DispatchQueue.main.async {
                    guard current == r.id else { return }
                    guard let field = read.text, !r.lines.isEmpty else { unreadable(r, attempt: attempt); return }
                    switch verdict(field: field, sameField: read.sameField, before: r.before, lines: r.lines,
                                   readAfterPaste: readSoonAfter(r), returnAfterPaste: returnAt >= r.since,
                                   last: attempt + 1 >= checkTimes.count) {
                    case nil:
                        check(r, attempt: attempt + 1)
                    case "missed":
                        r.onMissed()
                        conclude(r, "missed")
                        let now = CFAbsoluteTimeGetCurrent()
                        watchField(r, since: now, until: now + lateWatch)
                    case let v?:
                        conclude(r, v)
                    }
                }
            }
        }
    }

    /// Genuinely read after ⌘V: the app that pastes reads within milliseconds of ⌘V. If the field was read before ⌘V, only reads within 1 s count —
    /// marker or not, programs that read the clipboard later (another dictation app saving the
    /// clipboard as it starts, clipboard sync tools) must not turn "field unchanged" into pasted
    /// (late reads only take the hint back, see watchField)
    @MainActor
    private static func readSoonAfter(_ r: Run) -> Bool {
        readCounts(PasteController.shared.genuineReadAt, since: r.since, baseline: r.before != nil, elsewhere: r.elsewhere)
    }
    /// elsewhere: at ⌘V the topmost window / focus belonged to another app (the 飞书 case: another
    /// dictation app's floating window summoned with ⌃fn may have taken the ⌘V and read the clipboard) —
    /// a read doesn't show it was pasted into this app, so it's ignored; readable fields are still checked for changes
    static func readCounts(_ read: CFAbsoluteTime, since: CFAbsoluteTime, baseline: Bool, elsewhere: Bool = false) -> Bool {
        !elsewhere && read >= since && (!baseline || read <= since + 1.0)
    }

    /// Reads the current focused field (in the background): the full text (nil if unreadable or
    /// not this app's), and whether it's the field from before ⌘V (true if that wasn't read)
    private static func readField(_ r: Run) -> (text: String?, sameField: Bool) {
        guard let el = AX.focusedElement(), AX.pid(of: el) == (r.fieldPID ?? r.pid) else { return (nil, false) }
        let text = AX.text(of: el, maxLength: maxFieldLength, timeout: 0.5)
        return (text, r.element.map { CFEqual($0, el) } ?? true)
    }

    /// Whether it went in: the field contains one of the sentences just spoken that wasn't
    /// there before ⌘V ("text"; a sentence already in the field doesn't count, e.g. said again,
    /// or pasting the previous result), or it's still the same field and the full text differs from before ⌘V ("changed"); otherwise nil
    static func landed(field: String, sameField: Bool, before: String?, lines: [String]) -> String? {
        let clean = CorrectionRules.clean(field), old = before.map(CorrectionRules.clean)
        if lines.contains(where: { clean.contains($0) && !(old?.contains($0) ?? false) }) { return "text" }
        return sameField && before.map({ $0 != field }) == true ? "changed" : nil
    }

    /// The verdict of one look when the field is readable (pure function, --paste-verify-check self-check):
    /// "text" / "changed" (pasted), "read" (the clipboard was genuinely read after ⌘V: counts as pasted — for fields that accept but don't show it,
    /// e.g. claude.ai turning long pastes into attachments, this is the only sign), "sent"
    /// (Return pressed, may already be sent and cleared), "focus_moved" (clicked another field),
    /// none of which hint; otherwise nil if another look is to come (look again later), "missed" on the last one (hint that it didn't paste).
    /// readAfterPaste counts only genuine reads (PasteController.genuineReadAt): the system's own read a dozen or so ms after writing doesn't count,
    /// and before ⌘V a copy the system doesn't read is written (see PasteController.pasteNow)
    /// — that read used to count as pasted, so 飞书 showed "Pasted" even when nothing went in
    static func verdict(field: String, sameField: Bool, before: String?, lines: [String], readAfterPaste: Bool, returnAfterPaste: Bool,
                        last: Bool) -> String? {
        if let how = landed(field: field, sameField: sameField, before: before, lines: lines) { return how }
        if readAfterPaste { return "read" }
        if returnAfterPaste { return "sent" }
        if !sameField { return "focus_moved" }
        return last ? "missed" : nil
    }

    /// The field's text is unreadable: only blind pastes look at the clipboard — nobody has read
    /// that copy since it was written (the rewritten one has the transient marker, the system and
    /// clipboard tools don't read it), so if ⌘V didn't get it read, the other app didn't paste. Looks
    /// before the deciding one wait if it's not read yet (slow apps); if still not read at 1.8 s, hint
    @MainActor
    private static func unreadable(_ r: Run, attempt: Int) {
        let read = PasteController.shared.genuineReadAt
        guard let blindSince = r.blindSince else {
            if readSoonAfter(r) { conclude(r, "read"); return }
            // The field was read before ⌘V but not this time (app busy pasting, read timeout): look again; give up only if it's still unreadable on the last look
            if r.before != nil, !r.lines.isEmpty, attempt + 1 < checkTimes.count { check(r, attempt: attempt + 1); return }
            conclude(r, "unreadable")
            return
        }
        let step = blindStep(read: read, blindSince: blindSince, attempt: attempt)
        guard step != "read" else { conclude(r, "read"); return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == r.pid else { conclude(r, "app_switched"); return }
        if step == "again" { check(r, attempt: attempt + 1); return }
        r.onMissed()
        conclude(r, "missed_blind")
        // Watch until blindWatchSeconds after ⌘V (the same window PasteController.afterRead
        // waits for late reads: after a read it still continues with the attachments)
        watchRead(r, since: blindSince, until: r.since + blindWatchSeconds)
    }

    /// The verdict of one look for blind pastes (pure function, --paste-verify-check
    /// self-check): "read" (the copy rewritten before ⌘V was genuinely read: pasted),
    /// "again" (not read yet, look again later), "missed" (not read by 1.8 s: didn't go in).
    /// Ignores elsewhere (the topmost normal window belonged to another app at ⌘V): blind
    /// pastes can't read the focus, leaving only the window signal, which is unreliable —
    /// among pastes with a readable field where the text clearly went in, about 6% are "other" too (local
    /// diagnostics, 2026-12-01: 8 of 134); rejecting reads on that basis would call successful pastes failures
    static func blindStep(read: CFAbsoluteTime, blindSince: CFAbsoluteTime, attempt: Int) -> String {
        if read >= blindSince { return "read" }
        return attempt < blindDecideAttempt ? "again" : "missed"
    }

    /// After the "didn't paste" hint (readable fields): read again every half second;
    /// if the words appear, the full text changes, or the clipboard is genuinely read
    /// (slow app that pasted after all, or the user followed the hint and pressed ⌘V),
    /// take the hint back. Stops on a new recording, a new paste, or an app switch
    @MainActor
    private static func watchField(_ r: Run, since: CFAbsoluteTime, until: CFAbsoluteTime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard current == r.id, NSWorkspace.shared.frontmostApplication?.processIdentifier == r.pid else { return }
            queue.async {
                let read = readField(r)
                DispatchQueue.main.async {
                    guard current == r.id else { return }
                    let field = read.text.flatMap { landed(field: $0, sameField: read.sameField, before: r.before, lines: r.lines) }
                    if field != nil || PasteController.shared.genuineReadAt >= since {
                        r.onLate()
                        conclude(r, "landed_after_notice")
                        return
                    }
                    if CFAbsoluteTimeGetCurrent() < until { watchField(r, since: since, until: until) }
                }
            }
        }
    }

    /// After the "didn't paste" hint (blind pastes): if the clipboard is read after since (slow
    /// app that pasted after all), take the hint back. Stops on a new recording or a new paste
    @MainActor
    private static func watchRead(_ r: Run, since: CFAbsoluteTime, until: CFAbsoluteTime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard current == r.id else { return }
            if PasteController.shared.genuineReadAt >= since { r.onLate(); conclude(r, "landed_after_notice"); return }
            if CFAbsoluteTimeGetCurrent() < until { watchRead(r, since: since, until: until) }
        }
    }

    /// Writes the verdict into this recording's .diag.json (already written once when recording ended; only these keys are added, the rest left as is):
    /// the verdict, how long after ⌘V it was reached, how long after (or before) ⌘V
    /// the clipboard was last read, and whether another program replaced it afterwards
    @MainActor
    private static func conclude(_ r: Run, _ verdict: String) {
        if landedVerdicts.contains(verdict) { r.onLanded() }
        r.onVerdict(verdict)
        guard let dir = r.dir else { return }
        let now = CFAbsoluteTimeGetCurrent(), read = PasteController.shared.genuineReadAt
        var values: [String: Any] = ["paste_check": verdict, "paste_check_ms": ms(now - r.since)]
        if read >= r.since { values["paste_read_ms"] = ms(read - r.since) } else if read > 0 { values["paste_read_before_ms"] = ms(r.since - read) }
        if PasteController.shared.replacedByOthers { values["paste_clipboard_replaced"] = true }
        let types = PasteController.shared.readTypesSincePaste
        if !types.isEmpty { values["paste_read_types"] = types.joined(separator: ",") }   // which formats the other app read after ⌘V (not the content)
        values["paste_field"] = r.before == nil ? "unknown" : "known"
        if r.elsewhere, read >= r.since { values["paste_read_ignored"] = true }   // read, but the keyboard may have been on another app's floating window, so it doesn't count
        mergeDiag(values, in: dir)
    }

    /// What the pill says first after auto-paste presses ⌘V: pasted ("Pasted into …"), pending
    /// ("Copied" + result card; once the check finds it pasted, the card closes and the label changes)
    enum Claim: Equatable { case pasted, pending }
    /// Readable fields (read back after pasting, with a hint if it didn't land) still say "Pasted into …" right away.
    /// Those where only a clipboard read tells (blind pastes: UIs like 微信 (WeChat) that expose
    /// nothing; Word's document body): only say it if the clipboard was read once ⌘V is done,
    /// otherwise just "Copied" — with focus on the chat history and ⌘V pasting nothing,
    /// it used to say "Pasted into 微信" anyway
    static func claim(verifiesByRead: Bool, readSeen: Bool) -> Claim {
        !verifiesByRead || readSeen ? .pasted : .pending
    }

    /// When the pill says what (AppDelegate follows this). Events: ⌘V done (pasteDone), the check finds it pasted (landed), didn't paste (missed),
    /// pasted after the didn't-paste hint (late)
    enum PillEvent { case pasteDone, landed, missed, late }
    enum PillAction: Equatable {
        case pastedLabel            // "Pasted into …"
        case copiedWithCard         // "Copied" + result card (same as when the cursor isn't in a field)
        case closeCardPastedLabel   // close the result card (shown when not read within 0.3 s), change the label to "Pasted into …"
        case missedNotice           // "Didn't paste? It's on the clipboard: press ⌘V"
        case cancelMissedNotice     // take back the line above
        case nothing
    }
    static func pillAction(_ claim: Claim, _ event: PillEvent) -> PillAction {
        switch (claim, event) {
        case (.pasted, .pasteDone): return .pastedLabel
        case (.pasted, .landed): return .nothing
        case (.pasted, .missed): return .missedNotice
        case (.pasted, .late): return .cancelMissedNotice
        // Not read within 0.3 s: "Copied" and the result card appear together
        // ("Copied" used to come first and the card only after 1.8 s, which looked like a hitch).
        // In local diagnostics all 142 genuine reads came within 126 ms of ⌘V, 0 later than 0.3 s, so the card should
        // rarely pop up by mistake; if it does and the check then finds it pasted, the card closes and the label changes
        case (.pending, .pasteDone): return .copiedWithCard
        case (.pending, .landed): return .closeCardPastedLabel
        case (.pending, .missed): return .nothing
        case (.pending, .late): return .closeCardPastedLabel
        }
    }

    /// For self-checks: run one verdict through conclude and see which callbacks fire
    @MainActor
    static func testConclude(_ verdict: String) -> [String] {
        var called: [String] = []
        let r = Run(id: -1, pid: 0, bundleID: "", lines: [], since: 0, blindSince: nil, element: nil, before: nil, elsewhere: false, dir: nil,
                    onMissed: { called.append("missed") }, onLate: { called.append("late") }, onLanded: { called.append("landed") })
        conclude(r, verdict)
        return called
    }

    /// Verdicts that count as "pasted" (onLanded callback). Pasted after a didn't-paste hint (landed_after_notice) goes to onLate
    static let landedVerdicts: Set<String> = ["text", "changed", "read"]

    /// Adds a few keys to the existing .diag.json (the rest left as is); doesn't write if there isn't one yet
    static func mergeDiag(_ values: [String: Any], in dir: URL) {
        let url = dir.appendingPathComponent(".diag.json")
        guard let data = try? Data(contentsOf: url), var p = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        p.merge(values) { _, new in new }
        if let out = try? JSONSerialization.data(withJSONObject: p, options: [.prettyPrinted, .sortedKeys]) { try? out.write(to: url) }
    }

    private static func ms(_ s: Double) -> Int { Int((s * 1000).rounded()) }
}

extension PasteCheck {
    /// Self-check (--paste-verify-check): how the post-paste check decides, which keys to wait
    /// for before ⌘V, rewriting when the clipboard was replaced, verdicts added to .diag.json.
    /// Uses fixed field contents and a private pasteboard, touches no app, presses no keys. Returns true if all pass
    static func selfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            let pass = got == want
            if !pass { ok = false }
            print((pass ? "✓ " : "✗ ") + name + (pass ? "" : "：得到 \(got)，应为 \(want)"))
        }
        let lines = ["帮我看一下这个按钮为什么", "然后把标题改成蓝色"]
        let empty = "Message 自己\n\u{200B}\n\u{200B}"   // how an empty 飞书 input box reads (placeholder + zero-width spaces)
        func v(_ field: String, same: Bool = true, before: String? = empty, read: Bool = false, ret: Bool = false, last: Bool = false) -> String {
            verdict(field: field, sameField: same, before: before, lines: lines, readAfterPaste: read, returnAfterPaste: ret, last: last) ?? "again"
        }
        // The 飞书 case: nothing went in, only the system's own clipboard read (which no longer counts, see PasteController.genuineReadAt) — it used to count as pasted
        check("输入框没变、剪贴板没被真的读走：再看", v(empty), "again")
        check("……最后一次还是没变：提示没贴进去", v(empty, last: true), "missed")
        check("输入框没变、剪贴板真的被读走了（claude.ai 把长段粘贴变成附件）：贴上了", v(empty, read: true), "read")
        check("输入框里有这次说的话：贴上了", v(empty + "帮我看一下这个按钮为什么会变灰"), "text")
        check("这句话按 ⌘V 之前就在框里（又说了一遍）、框也没变：不算贴上",
              v(empty + "帮我看一下这个按钮为什么会变灰", before: empty + "帮我看一下这个按钮为什么会变灰", last: true), "missed")
        check("App 贴的时候改了格式、找不到原句，但输入框变了：贴上了", v("帮我看一下这个按钮为…（卡片）"), "changed")
        check("变了，但已经不是那个输入框（点了搜索框）：不算贴上，也不提示", v("搜索的字", same: false), "focus_moved")
        check("按 ⌘V 前没读到输入框（没法比）、剪贴板真的被读走：当贴上了", v("别的字", before: nil, read: true), "read")
        check("按 ⌘V 前没读到输入框、也没被读走：最后一次提示（同以前）", v("别的字", before: nil, last: true), "missed")
        check("按了回车（可能发出去、清空了）：不下结论、不提示", v(empty, ret: true, last: true), "sent")
        check("贴上又发出去了：第一次（0.35 秒）就看到了", v(empty + "然后把标题改成蓝色吧", ret: false), "text")
        check("按 ⌘V 之前读到了输入框：只认 1 秒内的读取（过后才来读剪贴板的程序不算）；没读到的不限",
              [readCounts(10.4, since: 10, baseline: true), readCounts(11.5, since: 10, baseline: true), readCounts(11.5, since: 10, baseline: false),
               readCounts(9.9, since: 10, baseline: false)], [true, false, true, false])
        check("按 ⌘V 时最上面的窗口 / 焦点是别的 App 的（另一个语音输入的浮窗收走了 ⌘V）：读取不算贴上",
              [readCounts(10.2, since: 10, baseline: true, elsewhere: true), readCounts(10.2, since: 10, baseline: false, elsewhere: true)], [false, false])
        check("……框里没变：最后一次照样提示没贴进去", v(empty, read: readCounts(10.2, since: 10, baseline: true, elsewhere: true), last: true), "missed")
        // Whose is the topmost normal window at ⌘V: Say Here's own, invisible and tiny ones don't count
        func win(_ pid: Int, layer: Int = 0, alpha: Double = 1, w: Double = 800, h: Double = 600) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: CGRect(x: 0, y: 0, width: w, height: h).dictionaryRepresentation as NSDictionary]
        }
        check("最上面的窗口：跳过菜单栏这类非 0 层、自己的、透明的、很小的",
              [PasteController.topWindowOwner(in: [win(1, layer: 25), win(99), win(2, alpha: 0), win(3, w: 10, h: 10), win(4), win(5)], me: 99),
               PasteController.topWindowOwner(in: [win(99)], me: 99)], [4, nil])
        check("回车、⌘回车算发出去；⇧回车、⌥回车是换行，不算",
              [isSend(code: 36, flags: []), isSend(code: 36, flags: .maskCommand), isSend(code: 76, flags: []),
               isSend(code: 36, flags: .maskShift), isSend(code: 36, flags: .maskAlternate), isSend(code: 49, flags: [])],
              [true, true, true, false, false, false])

        // Keys to wait for before ⌘V: ⌃⌥⇧⌘, both physical and as the system computes from events; fn
        // (the recording key, intercepted so apps don't see it) and other flag bits aren't waited for
        let numPad = CGEventFlags.maskNumericPad, nonCoalesced = CGEventFlags.maskNonCoalesced
        check("键盘上按着 ⌃（⌃fn 叫出别的语音输入之后还没松）：要等", AX.modifierNames(AX.blockingModifiers(hid: [.maskControl, nonCoalesced], session: [])), "ctrl")
        check("系统按事件算还按着 ⌃（别的程序发了按下没发松开）：要等", AX.modifierNames(AX.blockingModifiers(hid: [], session: [.maskControl])), "ctrl")
        check("fn 按着（按住 fn 开始下一段）：不等，不然上一段要在录下一段时才贴出来",
              AX.modifierNames(AX.blockingModifiers(hid: [.maskSecondaryFn], session: [.maskSecondaryFn, numPad])), "")
        check("几个一起", AX.modifierNames(AX.blockingModifiers(hid: [.maskAlternate, .maskShift], session: [.maskCommand])), "opt,shift,cmd")

        // The clipboard replaced by other content before ⌘V: auto-paste must paste this result, so write a fresh copy (private pasteboard, not the user's)
        let pb = NSPasteboard(name: NSPasteboard.Name("sayhere.selftest." + UUID().uuidString))
        defer { pb.releaseGlobally() }
        let p0 = PasteController()
        p0.pasteboard = pb
        p0.testLoad(agentText: "这次的结果", targets: [])
        let cc0 = pb.changeCount
        check("不带标记的、还没被读过：按 ⌘V 前也重放（系统那一下可能还在路上）", [p0.prepareForPaste(blind: false), pb.changeCount != cc0], [true, true])
        let p = PasteController()
        p.pasteboard = pb
        p.testLoad(agentText: "这次的结果", targets: [])
        let cc = pb.changeCount
        check("剪贴板还是我们的：不重放", [p.ensureOwned(blind: false), pb.changeCount == cc], [true, true])
        // Read right after writing (the system's own read): not genuine; rewrite a marked copy before ⌘V, only reads after that count
        _ = pb.string(forType: .string)
        check("不带标记的那份被读（系统自己那一下，早晚都一样）：不算真的被读", p.genuineReadAt, 0)
        let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        check("按 ⌘V 前：被读过的重放一份带临时标记的", [p.prepareForPaste(blind: false), pb.types?.contains(transientType) ?? false], [true, true])
        check("临时标记排在最后（只拿第一种格式的 App 拿到的是文字，不是空的标记）",
              [pb.pasteboardItems?.first?.types.first == .string, pb.pasteboardItems?.first?.types.last == transientType], [true, true])
        _ = pb.string(forType: .string)
        check("带临时标记的被读：是真的读（对方来要了）", p.genuineReadAt > 0, true)
        let cc2 = pb.changeCount
        check("已经是带标记的、按 ⌘V 前又被读过：再重放一份（系统缓存了）", [p.prepareForPaste(blind: false), pb.changeCount != cc2], [true, true])
        let cc3 = pb.changeCount
        check("带标记的、没被读过：不重放", [p.prepareForPaste(blind: false), pb.changeCount == cc3], [true, true])
        pb.clearContents(); pb.setString("别的语音输入恢复的旧内容", forType: .string)
        check("被换掉了：重新放这次的结果", [p.ensureOwned(blind: false) ? "owned" : "replaced", pb.string(forType: .string) ?? ""], ["replaced", "这次的结果"])
        check("重放之后又是我们的", p.ensureOwned(blind: false), true)
        pb.clearContents(); pb.setString("又被换掉", forType: .string)
        p.ensureOwned(blind: true)
        check("闭眼粘贴被换掉：重放的带临时标记（系统、剪贴板工具不读，核对才准）",
              [pb.types?.contains(transientType) ?? false, p.blindWrittenAt > 0], [true, true])
        p.reset()   // no longer managing the clipboard (holding a recording folder path or similar)
        pb.clearContents(); pb.setString("用户自己复制的", forType: .string)
        check("不管剪贴板了：不去动它", [p.ensureOwned(blind: false) ? "owned" : "replaced", pb.string(forType: .string) ?? ""], ["replaced", "用户自己复制的"])

        // The verdict added to the .diag.json written when recording ended: other keys left as is; not written if it doesn't exist yet
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-paste-verify-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        mergeDiag(["paste_check": "missed"], in: dir)
        check("还没写过 .diag.json：不写", FileManager.default.fileExists(atPath: dir.appendingPathComponent(".diag.json").path), false)
        try? JSONSerialization.data(withJSONObject: ["paste": "auto", "words": 10]).write(to: dir.appendingPathComponent(".diag.json"))
        mergeDiag(["paste_check": "missed", "paste_check_ms": 2800], in: dir)
        let merged = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(".diag.json")))) as? [String: Any] ?? [:]
        check("补进结论，别的项原样留着", [merged["paste"] as? String ?? "", merged["paste_check"] as? String ?? "", "\(merged["words"] ?? "")", "\(merged["paste_check_ms"] ?? "")"],
              ["auto", "missed", "10", "2800"])
        // 微信: pressing Fn to talk with focus on the chat history (not in the input box). 微信's UI exposes nothing (tested 4.1:
        // no focused element, the window only has the traffic lights; clicking the input box or the chat history
        // reads exactly the same), so only a blind paste works, checked by whether the clipboard was genuinely read
        check("微信、焦点在聊天记录上：读出来的焦点和在输入框里一样（看不出来，闭眼贴）",
              InputFocus.refine((.unknown, "no_focus"), role: nil) { false }.state, .unknown)
        let t0: CFAbsoluteTime = 100   // when the copy rewritten before ⌘V was written
        check("……按了 ⌘V，微信没来读：先再看，1.8 秒还没读走就是没贴进去",
              [blindStep(read: 0, blindSince: t0, attempt: 0), blindStep(read: 0, blindSince: t0, attempt: 1), blindStep(read: 0, blindSince: t0, attempt: 2)],
              ["again", "again", "missed"])
        check("……系统、剪贴板工具在按 ⌘V 之前读的那一下（重放之前）：不算贴上", blindStep(read: t0 - 0.2, blindSince: t0, attempt: 2), "missed")
        check("焦点在输入框里：微信按 ⌘V 后 12～123 毫秒来读（本机诊断）→ 贴上了", blindStep(read: t0 + 0.012, blindSince: t0, attempt: 0), "read")
        check("胶囊先说什么：闭眼粘贴、还没被读走 → 只说“已复制”（不说已粘贴）；已经读走了 → “已粘贴到 …”；读得到输入框的照旧",
              [claim(verifiesByRead: true, readSeen: false), claim(verifiesByRead: true, readSeen: true), claim(verifiesByRead: false, readSeen: false)],
              [Claim.pending, .pasted, .pasted])
        let wechat = FocusDecision(action: .blindPaste, state: .unknown, first: .unknown, reason: "no_focus")
        let word = FocusDecision(action: .paste, state: .input, first: .input, reason: "replace_text")
        let field = FocusDecision(action: .paste, state: .input, first: .input, reason: "text")
        check("哪些要等被读走才说已粘贴：闭眼粘贴（微信）、Word 的正文；读得到输入框的不用",
              [wechat.verifiesByRead, word.verifiesByRead, field.verifiesByRead], [true, true, false])
        check("算贴上了的结论（改口成“已粘贴到 …”）：text / changed / read；没贴进去、说不准的不算",
              ["text", "changed", "read", "missed", "missed_blind", "app_switched", "unreadable", "sent", "focus_moved", "terminal"].filter(landedVerdicts.contains),
              ["text", "changed", "read"])
        check("下结论时真的调了 onLanded（贴上了的才调）",
              MainActor.assumeIsolated { [testConclude("read"), testConclude("text"), testConclude("missed_blind"), testConclude("app_switched")] },
              [["landed"], ["landed"], [], []])
        check("胶囊：已经说了“已粘贴到 …”的照旧（没贴上提示按 ⌘V、晚到的收回提示）",
              [pillAction(.pasted, .pasteDone), pillAction(.pasted, .landed), pillAction(.pasted, .missed), pillAction(.pasted, .late)],
              [PillAction.pastedLabel, .nothing, .missedNotice, .cancelMissedNotice])
        check("胶囊：0.3 秒还没看到被读走——“已复制”和结果卡片一起出来；之后核对出贴上了（晚到的读取）收起卡片、改口；1.8 秒没贴上不再动",
              [pillAction(.pending, .pasteDone), pillAction(.pending, .landed), pillAction(.pending, .missed), pillAction(.pending, .late)],
              [PillAction.copiedWithCard, .closeCardPastedLabel, .nothing, .closeCardPastedLabel])
        check("谁开着安全输入（微信的聊天输入框开着它）：判断的 App / 别的 / 没有",
              [InputFocus.secureInputHolder(pid: 42, front: 42), InputFocus.secureInputHolder(pid: 7, front: 42), InputFocus.secureInputHolder(pid: nil, front: 42),
               InputFocus.secureInputHolder(pid: 0, front: 42)], ["front", "other", "none", "none"])
        // Blind paste check: only a read of the copy rewritten before ⌘V counts (private pasteboard, no keys pressed)
        let pw = PasteController()
        pw.pasteboard = pb
        pw.testLoad(agentText: "这次的结果", targets: [])
        _ = pb.string(forType: .string)   // the system's own read
        pw.prepareForPaste(blind: true)
        pw.testMarkPaste()
        check("闭眼粘贴：按了 ⌘V 没人来读（微信焦点在聊天记录上）→ 没有算数的读取", [pw.genuineReadAt >= pw.lastPasteAt, pw.readTypesSincePaste.isEmpty], [false, true])
        _ = pb.string(forType: .string)
        check("……对方来读了 → 算数，记下读的是纯文本", [pw.genuineReadAt >= pw.lastPasteAt, pw.readTypesSincePaste == ["string"]], [true, true])
        // After ⌘V, wait for the other app to read (at most timeout seconds): really runs this wait (spinning the main RunLoop for a while)
        final class Box: @unchecked Sendable { var v: Bool? }
        func waited(_ timeout: Double, readAfter: Double? = nil) -> Bool? {
            let box = Box()
            if let readAfter { DispatchQueue.main.asyncAfter(deadline: .now() + readAfter) { _ = pb.string(forType: .string) } }
            Task { @MainActor in box.v = await pw.waitForPasteRead(timeout: timeout) }
            let until = Date().addingTimeInterval(3)
            while box.v == nil, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            return box.v
        }
        pw.prepareForPaste(blind: true)
        pw.testMarkPaste()
        let t1 = CFAbsoluteTimeGetCurrent()
        let noRead = waited(0.15)
        let waitedFor = CFAbsoluteTimeGetCurrent() - t1
        check("等被读走：一直没人来读 → 等满就返回“没读”（先说“已复制”）", [noRead == false, waitedFor >= 0.14, waitedFor < 1], [true, true, true])
        pw.prepareForPaste(blind: true)
        pw.testMarkPaste()
        check("等被读走：等的时候对方来读了（40 毫秒后）→ 马上返回“读了”", waited(0.5, readAfter: 0.04), true)
        pw.prepareForPaste(blind: true)
        pw.testMarkPaste()
        _ = pb.string(forType: .string)
        check("等被读走：等之前就读了 → “读了”", waited(0.15), true)
        // Which formats the other app read after ⌘V (recorded in diagnostics): format names only
        check("读走的格式名", [PasteController.readTypeName(.string), PasteController.readTypeName(.html), PasteController.readTypeName(.rtfd),
                          PasteController.readTypeName(PasteController.customDataType), PasteController.readTypeName(.png)],
              ["string", "html", "rtfd", "lark", "other"])
        print(ok ? "全部通过" : "有没通过的")
        return ok
    }
}
