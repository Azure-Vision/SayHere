import AppKit

/// 自动粘贴之后确认贴进去了没有（只读，在后台读、每次读都有超时，不卡主线程）。
/// 按 ⌘V 之后第 0.35、1、1.8、2.8 秒各看一次（第一次看得早：贴进去了马上就知道，不等用户按回车发出去、清空输入框）：
/// - 读得到焦点输入框的全文：里面有这次说的某一句，或者和按 ⌘V 之前读的不一样了（App 贴的时候改了格式、把链接变成卡片，
///   按句子找不到也算）：贴上了。四次都没变：没贴进去，调用 onMissed（提示用户自己按 ⌘V，内容已经在剪贴板里）。
///   剪贴板在按 ⌘V 之后真的被读走了也算贴上了（输入框收下了却不显示的，比如 claude.ai 把长段粘贴变成附件）。
///   “真的被读走”不算系统自己读的那一下：普通内容放进剪贴板十几毫秒后，系统（通用剪贴板）就会读一次、缓存起来，
///   之后要贴的 App 直接用缓存、不来问我们。以前把这一下当成贴上了，飞书里什么都没贴进去也显示“已粘贴”
///   （2026-11-30 实测：普通内容 14 毫秒后就被读走，带“临时内容”“隐藏内容”标记的不读）。所以按 ⌘V 之前，
///   被读过的（或者刚放的）重新放一份带临时标记的，对方要贴一定来问（PasteController.pasteNow），系统那一下也不算（genuineReadAt）。
///   按了回车（可能已经发出去、清空了）、焦点换到了另一个输入框：不下结论，不提示；
/// - 按 ⌘V 之前没读到输入框（没法比）的：读到这次说的话，或者剪贴板真的被读走了，就当贴上了；
/// - 读不到全文（不支持辅助功能的输入框、终端）、焦点换了 App：不下结论，不提示；
///   闭着眼贴的（看不出光标在哪也照样按了 ⌘V，见 InputFocus）例外：剪贴板里这份（或者按 ⌘V 之前重新放的那份，
///   见 PasteController.pasteNow）到 1.8 秒还没被读走，就是没贴进去（重新放的带临时标记，系统和剪贴板工具都不读）。
///   1 秒就下结论太早：反应慢的 App 来不及。
/// 提示之后 8 秒内贴上了（App 慢）：调用 onLate 把提示收回（读得到输入框的看字出现了没有，闭着眼贴的看剪贴板有没有被读走）。
/// 只有操作没有说话的录制不查（没有可以找的字；闭着眼贴的照样看剪贴板有没有被读走）。
/// 结论记进这段录制的诊断（.diag.json 的 paste_check：text / changed / read / missed / missed_blind / sent / focus_moved /
/// app_switched / unreadable / terminal / landed_after_notice），飞书这类“显示已粘贴、其实没有”的情况以后能从诊断里看出来
enum PasteCheck {
    private static let queue = DispatchQueue(label: "sayhere.pastecheck", qos: .utility)
    nonisolated(unsafe) private static var current = 0   // 只在主线程改、读
    /// 按 ⌘V 之后第几秒看（从按 ⌘V 算，不从上一次读完算：App 卡着、读一次要 0.5 秒时也不往后拖）
    private static let checkTimes: [Double] = [0.35, 1.0, 1.8, 2.8]
    /// 闭眼粘贴第几次看时下结论（第 1.8 秒）
    private static let blindDecideAttempt = 2
    private static let maxFieldLength = 200_000
    /// 提示“没贴进去”之后，再看多久有没有贴上（晚到的收回提示）
    private static let lateWatch: Double = 8
    /// “没贴进去”提示的标记（收回时用）
    static let noticeTag = 0x9A57
    /// 闭眼粘贴按了 ⌘V 之后，到多久都还在看有没有被读走（下结论那次，再加上提示之后看晚到的读取）。
    /// 两步粘贴晚到的读取在这段时间里还接着贴附件（见 PasteController.afterRead）
    static var blindWatchSeconds: Double { checkTimes[blindDecideAttempt] + lateWatch }
    /// 用户最近一次按回车的时间（FnKey 的拦截里记，主线程）：按 ⌘V 之后按了回车，输入框可能已经发出去、清空了
    nonisolated(unsafe) private static var returnAt: CFAbsoluteTime = 0

    /// 键盘按下（FnKey 的拦截里调，主线程）：只认回车（主键盘、小键盘），不记别的键。
    /// ⇧回车、⌥回车在聊天框里是换行，不是发出去
    static func noteKeyDown(_ code: Int64, flags: CGEventFlags) {
        if isSend(code: code, flags: flags) { returnAt = CFAbsoluteTimeGetCurrent() }
    }
    static func isSend(code: Int64, flags: CGEventFlags) -> Bool {
        (code == 36 || code == 76) && flags.intersection([.maskShift, .maskAlternate]).isEmpty
    }

    /// 一次核对要用的东西
    private struct Run {
        let id: Int
        let pid: pid_t
        /// 输入框所在的进程：一般就是 pid；焦点在别的进程的浮窗里（通知横幅的回复框、Spotlight）时是那个进程
        var fieldPID: pid_t? = nil
        let bundleID: String
        let lines: [String]
        /// 按 ⌘V 的时间
        let since: CFAbsoluteTime
        /// 闭着眼贴的：从什么时候起算“被读走”（见 verify）
        let blindSince: CFAbsoluteTime?
        /// 按 ⌘V 之前的焦点输入框和里面的全文（PasteController 记的；没读到是 nil）
        let element: AXUIElement?
        let before: String?
        /// 按 ⌘V 时最上面的窗口、焦点是别的 App 的（PasteController.PasteAttempt.elsewhere）：剪贴板被读走不算贴上
        let elsewhere: Bool
        /// 这段录制的目录：结论记进它的 .diag.json
        let dir: URL?
        let onMissed: @MainActor () -> Void
        let onLate: @MainActor () -> Void
        /// 下了“贴上了”的结论（text / changed / read）：闭眼粘贴的要等这一下才说“已粘贴到 …”（见 AppDelegate）
        let onLanded: @MainActor () -> Void
        /// 每次下结论（conclude）都告诉一声是哪种（ActionLineTip 只在确定贴进去了的时候说）
        var onVerdict: @MainActor (String) -> Void = { _ in }
    }

    /// 开始新的录音：上一次还在跑的核对作废，它的“没贴进去”提示（正在显示或排着队）也收回——
    /// 不然第二段贴好之后才弹出第一段的提示，这时剪贴板里是第二段，照提示按 ⌘V 会把第二段贴两次
    @MainActor
    static func cancel() {
        current += 1
        PillController.shared.cancelNotice(tag: noticeTag)
        // 上一段闭眼粘贴还在等的“接着贴”也作废。不是闭眼的（Notion 逐段、Slack 等两步粘贴）让它贴完：
        // 每一步都核对前台 App，这时切断会只贴一半、剪贴板还停在中间那段（复查意见）
        if PasteController.shared.blindPending { PasteController.shared.voidSequence() }
        PasteController.shared.cancelWebChecks()   // 认不出的网页贴完截图后的核对：不再提示上一段的
    }

    /// blindSince：闭着眼贴的，这次的内容放进剪贴板的时间。真正从哪儿算看 PasteController.blindWrittenAt（按 ⌘V 之前重新放的那份）；
    /// 没重新放（剪贴板已经不是我们的了）就从 blindSince 算：之后有人读过的话，对方贴的时候可能直接用系统缓存的那份、不来问我们，下不了结论。
    /// dir：这段录制的目录（结论记进 .diag.json）
    @MainActor
    static func verify(session text: String, blindSince: CFAbsoluteTime? = nil, dir: URL? = nil, onMissed: @escaping @MainActor () -> Void,
                       onLate: @escaping @MainActor () -> Void = {}, onLanded: @escaping @MainActor () -> Void = {}, focusPID: pid_t? = nil,
                       onVerdict: @escaping @MainActor (String) -> Void = { _ in }) {
        guard AX.isTrusted, let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier, bundleID = app.bundleIdentifier ?? ""
        // 找的是说的话：每句取前 24 个字（贴的时候可能把几句接成一行、给不同 App 换了格式，整句不一定原样在里面）
        let lines = CorrectionRules.speechLines(session: text).map { String(CorrectionRules.clean($0).prefix(24)) }.filter { $0.count >= 4 }
        guard !lines.isEmpty || blindSince != nil else { return }
        current += 1
        // 按 ⌘V 那一刻 PasteController 记下的（刚按的、按给的就是这个 App 才算）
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
            guard current == r.id else { return }   // 又录了一次、又贴了一次：这次的不管了
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == r.pid else { conclude(r, "app_switched"); return }
            queue.async {
                // 终端（包括编辑器里焦点在集成终端）读到的是整屏文字，不是输入框：不下结论。要读辅助功能树，不在主线程上做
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

    /// 按 ⌘V 之后真的被读走了：要贴的 App 收到 ⌘V 几毫秒内就来读。按 ⌘V 之前读到了输入框的，只认 1 秒内的读取——
    /// 不管临时标记、过后才来读剪贴板的程序（另一个语音输入开始时存一份剪贴板、剪贴板同步工具）不能把“框里没变”说成贴上了
    /// （晚到的读取只用来收回提示，见 watchField）
    @MainActor
    private static func readSoonAfter(_ r: Run) -> Bool {
        readCounts(PasteController.shared.genuineReadAt, since: r.since, baseline: r.before != nil, elsewhere: r.elsewhere)
    }
    /// elsewhere：按 ⌘V 时最上面的窗口、焦点是别的 App 的（飞书那次：⌃fn 叫出的另一个语音输入的浮窗可能收走了 ⌘V、读走了剪贴板）——
    /// 读取说明不了贴进了这个 App，不认；读得到输入框的照样看框里变没变
    static func readCounts(_ read: CFAbsoluteTime, since: CFAbsoluteTime, baseline: Bool, elsewhere: Bool = false) -> Bool {
        !elsewhere && read >= since && (!baseline || read <= since + 1.0)
    }

    /// 读现在的焦点输入框（后台）：全文（读不到、不是这个 App 的是 nil），还是不是按 ⌘V 之前那个输入框（之前没读到就当是）
    private static func readField(_ r: Run) -> (text: String?, sameField: Bool) {
        guard let el = AX.focusedElement(), AX.pid(of: el) == (r.fieldPID ?? r.pid) else { return (nil, false) }
        let text = AX.text(of: el, maxLength: maxFieldLength, timeout: 0.5)
        return (text, r.element.map { CFEqual($0, el) } ?? true)
    }

    /// 贴上了没有：输入框里有这次说的某一句、而按 ⌘V 之前没有（"text"；同一句以前就在框里的不算，比如又说了一遍、粘贴上一次的结果），
    /// 或者还是那个输入框、全文和按 ⌘V 之前不一样了（"changed"）；都不是返回 nil
    static func landed(field: String, sameField: Bool, before: String?, lines: [String]) -> String? {
        let clean = CorrectionRules.clean(field), old = before.map(CorrectionRules.clean)
        if lines.contains(where: { clean.contains($0) && !(old?.contains($0) ?? false) }) { return "text" }
        return sameField && before.map({ $0 != field }) == true ? "changed" : nil
    }

    /// 读得到输入框时，这一次看下来的结论（纯函数，--paste-verify-check 自检）：
    /// "text" / "changed"（贴上了）、"read"（剪贴板在按 ⌘V 之后真的被读走了：当贴上了——输入框收下了却不显示的，
    /// 比如 claude.ai 把长段粘贴变成附件，只能靠这个）、"sent"（按了回车，可能已经发出去、清空了）、"focus_moved"（点到了别的输入框），
    /// 这几种都不提示；都不是：还有下一次就 nil（过一会儿再看），这是最后一次就 "missed"（提示没贴进去）。
    /// readAfterPaste 只算真的读（PasteController.genuineReadAt）：系统自己放进去十几毫秒就读的那一下不算，
    /// 按 ⌘V 之前又重新放了一份系统不读的（见 PasteController.pasteNow）——以前把那一下当成贴上了，飞书里什么都没贴进去也显示“已粘贴”
    static func verdict(field: String, sameField: Bool, before: String?, lines: [String], readAfterPaste: Bool, returnAfterPaste: Bool,
                        last: Bool) -> String? {
        if let how = landed(field: field, sameField: sameField, before: before, lines: lines) { return how }
        if readAfterPaste { return "read" }
        if returnAfterPaste { return "sent" }
        if !sameField { return "focus_moved" }
        return last ? "missed" : nil
    }

    /// 读不到输入框里的字：只有闭着眼贴的才看剪贴板——那份放进去之后谁都没读过（重新放的带临时标记，系统、剪贴板工具都不读），
    /// 按了 ⌘V 也没被读走：对方没贴。下结论之前的几次还没读走就再等（反应慢的 App），到 1.8 秒还没有就提示
    @MainActor
    private static func unreadable(_ r: Run, attempt: Int) {
        let read = PasteController.shared.genuineReadAt
        guard let blindSince = r.blindSince else {
            if readSoonAfter(r) { conclude(r, "read"); return }
            // 按 ⌘V 之前读到过输入框，这次却没读出来（App 正忙着贴、读超时）：再看，到最后一次还读不出来才算了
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
        // 看到按 ⌘V 之后 blindWatchSeconds 为止（和 PasteController.afterRead 等晚到读取的时间一样：读到了附件还会接着贴）
        watchRead(r, since: blindSince, until: r.since + blindWatchSeconds)
    }

    /// 闭着眼贴的这一次看下来的结论（纯函数，--paste-verify-check 自检）："read"（按 ⌘V 之前重新放的那份被真的读走了：贴上了）、
    /// "again"（还没被读走，过一会儿再看）、"missed"（到 1.8 秒还没被读走：没贴进去）。
    /// 不看 elsewhere（按 ⌘V 时最上面的普通窗口是别的 App 的）：闭眼粘贴读不到焦点，只剩窗口这一条，它不准——
    /// 读得到输入框、字确实贴进去了的那些里约 6% 也是“别的”（本机诊断，2026-12-01：134 次里 8 次），拿它否掉读取会把贴上了的说成没贴
    static func blindStep(read: CFAbsoluteTime, blindSince: CFAbsoluteTime, attempt: Int) -> String {
        if read >= blindSince { return "read" }
        return attempt < blindDecideAttempt ? "again" : "missed"
    }

    /// 提示了“没贴进去”之后（读得到输入框的）：每半秒再读一次，这次的话出现了、全文变了、剪贴板真的被读走了
    /// （App 慢，其实贴上了；或者用户照提示按了 ⌘V）就把提示收回。又录了一次、又贴了一次、换了 App 就不管了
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

    /// 提示了“没贴进去”之后（闭着眼贴的）：剪贴板在 since 之后被读走了（App 反应慢，其实贴上了）就收回提示。又录了一次、又贴了一次就不管了
    @MainActor
    private static func watchRead(_ r: Run, since: CFAbsoluteTime, until: CFAbsoluteTime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard current == r.id else { return }
            if PasteController.shared.genuineReadAt >= since { r.onLate(); conclude(r, "landed_after_notice"); return }
            if CFAbsoluteTimeGetCurrent() < until { watchRead(r, since: since, until: until) }
        }
    }

    /// 结论记进这段录制的 .diag.json（录完时已经写过一次，这里只补这几项、别的原样留着）：
    /// 结论、按 ⌘V 之后多久下的、剪贴板最近一次被读是在按 ⌘V 之后多久（或之前多久）、之后有没有被别的程序换掉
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
        if !types.isEmpty { values["paste_read_types"] = types.joined(separator: ",") }   // 按 ⌘V 之后对方读的是哪几种格式（不是内容）
        values["paste_field"] = r.before == nil ? "unknown" : "known"
        if r.elsewhere, read >= r.since { values["paste_read_ignored"] = true }   // 被读走了，但键盘可能在别的 App 的浮窗上，不算
        mergeDiag(values, in: dir)
    }

    /// 自动粘贴按完 ⌘V 后胶囊上先说什么：pasted（“已粘贴到 …”）、pending（“已复制” + 结果卡片，核对出贴上了再收起卡片、改口）
    enum Claim: Equatable { case pasted, pending }
    /// 读得到输入框的（贴完能读回来核对，没贴上会提示）照旧马上说“已粘贴到 …”。
    /// 只能看剪贴板有没有被读走的（闭眼粘贴：微信这种界面什么都不暴露的；Word 的正文）：按完 ⌘V 已经被读走了才说，
    /// 不然只说“已复制”——焦点在聊天记录上、⌘V 什么都没贴进去时，以前照样说“已粘贴到 微信”
    static func claim(verifiesByRead: Bool, readSeen: Bool) -> Claim {
        !verifiesByRead || readSeen ? .pasted : .pending
    }

    /// 胶囊上什么时候说什么（AppDelegate 照着做）。事件：按完 ⌘V（pasteDone）、核对出贴上了（landed）、没贴进去（missed）、
    /// 提示过没贴进去之后又贴上了（late）
    enum PillEvent { case pasteDone, landed, missed, late }
    enum PillAction: Equatable {
        case pastedLabel            // “已粘贴到 …”
        case copiedWithCard         // “已复制” + 结果卡片（和光标不在输入框里一样）
        case closeCardPastedLabel   // 收起结果卡片（0.3 秒没被读走时弹的），改口“已粘贴到 …”
        case missedNotice           // “没贴进去？内容已在剪贴板里，按 ⌘V”
        case cancelMissedNotice     // 收回上面那句
        case nothing
    }
    static func pillAction(_ claim: Claim, _ event: PillEvent) -> PillAction {
        switch (claim, event) {
        case (.pasted, .pasteDone): return .pastedLabel
        case (.pasted, .landed): return .nothing
        case (.pasted, .missed): return .missedNotice
        case (.pasted, .late): return .cancelMissedNotice
        // 0.3 秒还没被读走：“已复制”和结果卡片一起出来（以前先“已复制”、1.8 秒才弹卡片，像卡了一下）。
        // 本机诊断里 142 次真的被读走都在按 ⌘V 后 126 毫秒以内，晚于 0.3 秒的 0 次，误弹卡片应该很少；弹了又核对出贴上了就收起卡片、改口
        case (.pending, .pasteDone): return .copiedWithCard
        case (.pending, .landed): return .closeCardPastedLabel
        case (.pending, .missed): return .nothing
        case (.pending, .late): return .closeCardPastedLabel
        }
    }

    /// 自检用：拿一个结论走一遍 conclude，看调了哪几个回调
    @MainActor
    static func testConclude(_ verdict: String) -> [String] {
        var called: [String] = []
        let r = Run(id: -1, pid: 0, bundleID: "", lines: [], since: 0, blindSince: nil, element: nil, before: nil, elsewhere: false, dir: nil,
                    onMissed: { called.append("missed") }, onLate: { called.append("late") }, onLanded: { called.append("landed") })
        conclude(r, verdict)
        return called
    }

    /// 算“贴上了”的结论（回调 onLanded）。提示过没贴进去、后来又贴上的（landed_after_notice）走 onLate
    static let landedVerdicts: Set<String> = ["text", "changed", "read"]

    /// 往已经写好的 .diag.json 里补几项（别的原样留着）；还没写过就不写
    static func mergeDiag(_ values: [String: Any], in dir: URL) {
        let url = dir.appendingPathComponent(".diag.json")
        guard let data = try? Data(contentsOf: url), var p = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        p.merge(values) { _, new in new }
        if let out = try? JSONSerialization.data(withJSONObject: p, options: [.prettyPrinted, .sortedKeys]) { try? out.write(to: url) }
    }

    private static func ms(_ s: Double) -> Int { Int((s * 1000).rounded()) }
}

extension PasteCheck {
    /// 自检（--paste-verify-check）：贴完核对怎么下结论、按 ⌘V 前要等哪些键、剪贴板被换掉时重新放、结论补进 .diag.json。
    /// 用写好的输入框内容和私有剪贴板，不碰任何 App、不按任何键。全对返回 true
    static func selfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            let pass = got == want
            if !pass { ok = false }
            print((pass ? "✓ " : "✗ ") + name + (pass ? "" : "：得到 \(got)，应为 \(want)"))
        }
        let lines = ["帮我看一下这个按钮为什么", "然后把标题改成蓝色"]
        let empty = "Message 自己\n\u{200B}\n\u{200B}"   // 飞书空输入框读出来的样子（提示文字 + 零宽空格）
        func v(_ field: String, same: Bool = true, before: String? = empty, read: Bool = false, ret: Bool = false, last: Bool = false) -> String {
            verdict(field: field, sameField: same, before: before, lines: lines, readAfterPaste: read, returnAfterPaste: ret, last: last) ?? "again"
        }
        // 飞书那次：什么都没贴进去，只有系统自己读了一下剪贴板（那一下现在不算，见 PasteController.genuineReadAt）——以前就当贴上了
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
        // 按 ⌘V 时最上面的普通窗口是谁的：Say Here 自己的、看不见的、很小的不算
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

        // 按 ⌘V 前要等松开的键：⌃⌥⇧⌘ 看键盘上的和系统按事件算的；fn（录音键，拦下了 App 看不到）、别的标记位不等
        let numPad = CGEventFlags.maskNumericPad, nonCoalesced = CGEventFlags.maskNonCoalesced
        check("键盘上按着 ⌃（⌃fn 叫出别的语音输入之后还没松）：要等", AX.modifierNames(AX.blockingModifiers(hid: [.maskControl, nonCoalesced], session: [])), "ctrl")
        check("系统按事件算还按着 ⌃（别的程序发了按下没发松开）：要等", AX.modifierNames(AX.blockingModifiers(hid: [], session: [.maskControl])), "ctrl")
        check("fn 按着（按住 fn 开始下一段）：不等，不然上一段要在录下一段时才贴出来",
              AX.modifierNames(AX.blockingModifiers(hid: [.maskSecondaryFn], session: [.maskSecondaryFn, numPad])), "")
        check("几个一起", AX.modifierNames(AX.blockingModifiers(hid: [.maskAlternate, .maskShift], session: [.maskCommand])), "opt,shift,cmd")

        // 按 ⌘V 前剪贴板被别的内容换掉了：自动粘贴要贴的是这次的结果，重新放一份（私有剪贴板，不碰用户的）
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
        // 放进去马上被读（系统自己那一下）：不算真的读；按 ⌘V 前重放一份带临时标记的，之后被读才算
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
        p.reset()   // 已经不管剪贴板了（放的是录制目录的路径之类）
        pb.clearContents(); pb.setString("用户自己复制的", forType: .string)
        check("不管剪贴板了：不去动它", [p.ensureOwned(blind: false) ? "owned" : "replaced", pb.string(forType: .string) ?? ""], ["replaced", "用户自己复制的"])

        // 结论补进录完时写好的 .diag.json：别的项原样留着；还没写过就不写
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
        // 微信：焦点在聊天记录上（不在输入框里）按 Fn 说话。微信的界面什么都不暴露（实测 4.1：
        // 没有焦点元素，窗口里只有红绿灯；点了输入框、点了聊天记录读出来一模一样），只能闭眼贴，靠剪贴板有没有被真的读走核对
        check("微信、焦点在聊天记录上：读出来的焦点和在输入框里一样（看不出来，闭眼贴）",
              InputFocus.refine((.unknown, "no_focus"), role: nil) { false }.state, .unknown)
        let t0: CFAbsoluteTime = 100   // 按 ⌘V 之前重新放那份的时间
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
        // 闭眼粘贴的核对：按 ⌘V 之前重放的那份被读走才算（私有剪贴板，不按任何键）
        let pw = PasteController()
        pw.pasteboard = pb
        pw.testLoad(agentText: "这次的结果", targets: [])
        _ = pb.string(forType: .string)   // 系统自己那一下
        pw.prepareForPaste(blind: true)
        pw.testMarkPaste()
        check("闭眼粘贴：按了 ⌘V 没人来读（微信焦点在聊天记录上）→ 没有算数的读取", [pw.genuineReadAt >= pw.lastPasteAt, pw.readTypesSincePaste.isEmpty], [false, true])
        _ = pb.string(forType: .string)
        check("……对方来读了 → 算数，记下读的是纯文本", [pw.genuineReadAt >= pw.lastPasteAt, pw.readTypesSincePaste == ["string"]], [true, true])
        // 按完 ⌘V 等对方来读（最多 timeout 秒）：真的跑这个等待（转一会儿主线程的 RunLoop）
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
        // 按 ⌘V 之后对方读了哪几种格式（记进诊断）：只记格式的名字
        check("读走的格式名", [PasteController.readTypeName(.string), PasteController.readTypeName(.html), PasteController.readTypeName(.rtfd),
                          PasteController.readTypeName(PasteController.customDataType), PasteController.readTypeName(.png)],
              ["string", "html", "rtfd", "lark", "other"])
        print(ok ? "全部通过" : "有没通过的")
        return ok
    }
}
