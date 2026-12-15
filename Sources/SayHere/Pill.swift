import AppKit
import SwiftUI

/// 屏幕底部的小胶囊：
/// - 平时：光标所在那块屏幕的底部中间，一个灰色小横条；鼠标移上去展开成“开始录制”按钮，上方提示快捷键。
/// - 录制中：深色胶囊——红点、随说话起伏的声波、时长、停止按钮。记下了会列出来、截图的操作（指向、点击、划选）时，
///   计时后面出现一个相机和数（每记下一个“跳”一下），胶囊上方淡入一句“[相机] 指向「…」”，约 1.5 秒后淡出（见 captured）。
/// - 处理中：转圈 + 当前步骤（转写语音…、整理文字…）。
/// - 完成：已粘贴 / 已复制。没有自动粘贴时，从胶囊上方弹出结果卡片（文字 + 截图），告诉用户已经复制，可以去别处粘贴；
///   卡片里可以改字、删截图、拖动换顺序，改动自动更新到剪贴板（ResultEditor.swift）。
/// 窗口不抢焦点；只有鼠标在胶囊上时才接收鼠标，其他地方点击照常落到下面的窗口。录屏时整个 App 被排除，不会录进去。
@MainActor
final class PillController {
    /// 胶囊、结果卡片、拖动时的停靠提示所在的层级：比屏幕保护程序（1000）高一层。
    /// 别的听写软件的浮窗也在 1000（实测 Wispr Flow 的胶囊就在 1000），原来的状态栏层级（25）会被它们压在下面
    static let windowLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)

    static let shared = PillController()
    let model = PillModel()

    private var panel: NSPanel!
    private var screen: NSScreen?
    /// 停在哪：屏幕底部中间（默认）、左边中间、右边中间。拖动胶囊换位置（松手吸到最近的一个），记住
    private var dock: PillDock = PillDock(rawValue: UserDefaults.standard.string(forKey: "pillDock") ?? "") ?? .bottom
    private var dragging = false
    private var grabOffset = CGPoint.zero
    private let snap = SnapOverlay()
    private var timer: Timer?
    private var unhoverAt: Double?
    private var doneWork: DispatchWorkItem?
    private let size = CGSize(width: 600, height: 100)   // 底部：够放下较长的处理步骤（德语等）；透明的地方不接收鼠标
    private let sideSize = CGSize(width: 380, height: 320)   // 侧边：竖着的胶囊 + 旁边弹出的文字
    /// 胶囊上的提示，可以带一个按钮：文字、来源、按钮上的字（空 = 没有按钮）、点了要做的事（返回点完之后显示的一句）、
    /// 前面的图标（SF Symbols 名字）、显示多久。ask：是在问用户要不要做一件事（“把 GLM 加入词表？”+“加入”）——
    /// 按钮是白底的、点完那一句多留一会儿。hold：鼠标停在上面时先不收（问用户的，和“已加入词表：GLM”+“撤销”这种先做了、可以撤销的）
    /// onShow：真的显示到胶囊上时调用（排着队、还没显示就被收回的不调；被顶掉后再显示会再调一次）。
    /// dropOnRecording：开始录制时就作废（刚取消的录音可以恢复：开始新的一段之后再弹出来就过时了，菜单里照样能恢复）——不退回队列、录完不再显示
    private typealias Notice = (text: String, tag: Int?, action: String, perform: () -> String, icon: String, seconds: Double, ask: Bool, hold: Bool,
                                onShow: (() -> Void)?, dropOnRecording: Bool, wrap: Bool)
    private var pendingNotices: [Notice] = []   // 等胶囊回到平时的样子再显示的提示，按先后
    private var shownNotice: Notice?            // 正在显示的那条
    private var noticeWidth: CGFloat = 0
    private let askLife = 8.0    // 问用户的提示没人点的话，这么久后自己收起（要用户点了才算数，比“已粘贴”那种留得久一点）
    /// 鼠标停在问用户的（或者可以撤销的）提示上时最多再多留这么久：停靠在底部时提示就在程序坞上方，鼠标随手停在那里很常见，
    /// 不设上限的话提示会一直挂着，后面排队的也出不来
    private let noticeHoverExtra = 10.0
    private var noticeHardEnd = 0.0
    /// 正在做提示按钮的事（perform）：这时收起这条提示（比如“恢复”里收起自己）不接着显示排着的下一条，点完、说完那一句再显示
    private var actionInProgress = false

    private var result: NSPanel?
    private var draft: ResultDraft?
    /// 正在显示的结果卡片是哪个录制的（重新转写完，卡片还开着才换成新的内容）
    var shownResultDir: URL? { result == nil ? nil : draft?.dir }
    private var resultShownAt = 0.0
    private var resultMonitor: Any?
    private let resultLife = 5.0    // 结果卡片没被鼠标碰过、也没改过的话，这么久后自动收起

    func install(onRecord: @escaping () -> Void, onStop: @escaping () -> Void, onCancel: @escaping () -> Void = {}) {
        model.onRecord = onRecord
        model.onStop = onStop
        model.onCancel = onCancel
        model.dock = dock
        model.onDragChanged = { [weak self] in self?.dragChanged() }
        model.onDragEnded = { [weak self] in self?.dragEnded() }
        let p = FloatingPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = PillController.windowLevel
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.contentView = FirstMouseHostingView(rootView: PillView(model: model))
        panel = p
        follow(force: true)
        p.orderFrontRegardless()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // 屏幕保护程序开着时别浮在它上面（胶囊的层级比屏幕保护程序高一层，见 windowLevel）
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screensaver.didstart"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.orderOut(nil) }
        }
        dnc.addObserver(forName: .init("com.apple.screensaver.didstop"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.orderFrontRegardless() }
        }
        // 分辨率、程序坞位置、菜单栏自动隐藏变了：同一块屏幕上也要重新摆（否则可能压着程序坞，或者跑到屏幕外面）
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow(force: true) }
        }
    }

    // MARK: 状态

    func set(_ phase: PillModel.Phase) {
        // 已经在录了：不用再设一遍（设置变了也会走到这里，比如学到了词——不能把声波和倒计时清掉，录到一半会闪一下）
        if phase == .recording, model.phase == .recording { return }
        // 先收卡片：卡片里改的词可能带出一条提示。学词推迟到录制开始之后再算，不拖住开始录制时的按键处理
        if phase == .starting || phase == .recording {
            closeResult(learnAfter: CorrectionLearner.deferAtRecordingStart)
            // 开始录制就作废的提示：排着的拿掉，正显示着的不退回队列（见 Notice.dropOnRecording）
            pendingNotices.removeAll { $0.dropOnRecording }
            if case .notice = model.phase, shownNotice?.dropOnRecording == true { shownNotice = nil }
        }
        if phase == .idle {
            if case .notice = model.phase { return }   // 正在显示提示（“已加入词表”）：到时间自己收起
            if !pendingNotices.isEmpty, !actionInProgress { showNotice(pendingNotices.removeFirst()); return }
        } else if case .notice = model.phase, let n = shownNotice {
            // 提示还没显示完就被别的状态顶掉了（录完那一下先回到平时、马上又显示“已粘贴”）：之后再显示一次
            pendingNotices.insert(n, at: 0)
        }
        shownNotice = nil
        doneWork?.cancel(); doneWork = nil
        // 新的一段：记下的操作从零数起；不在录制了：上方那一句收起
        if phase == .starting || (phase == .recording && model.phase != .recording) { resetCaptures() }
        else if phase != .recording { hideCaption() }
        if model.phase != phase { model.phase = phase }
        if phase == .recording { model.levels = Array(repeating: 0, count: model.levels.count); model.remaining = nil }
    }

    // MARK: 录制中记下的操作（相机 + 数、上方一句）

    /// 已经数过、说过的操作（InputTracker 给的事件序号）
    private var capturedIDs: Set<Int> = []
    /// 上方正说着的是哪一个（事件序号）：读出它的名字 / 选中的字时原地补上
    private var captionID: Int?
    private var captionHideWork: DispatchWorkItem?
    /// 什么时候收起（systemUptime）
    private var captionHideAt = 0.0
    /// 上方那一句显示多久（从记下那一刻算）
    private let captionLife = 1.5
    /// 名字是后来补上的：补上之后至少再留这么久，看得清
    private let captionNameLinger = 1.0

    /// InputTracker 只传最近这么多秒里记下的操作（见 InputTracker.recentActions）：列不列看之后 5 秒内开始的点击、划选，
    /// 读选中的字最多还要约 4 秒（Electron 重试）
    nonisolated static let captureWindow = 10.0   // InputTracker 在非主线程隔离的地方也读它
    /// 已经出了那几秒、定下来会列出来的操作有几个
    private var settledCaptures = 0
    /// 已经定下来的（再传来也不重算、不重数）
    private var settledIDs: Set<Int> = []
    /// 上一次传来的那几个操作：事件序号 → 列不列、什么时候记下的（结束时刻，没有就是开始时刻）
    private var windowListed: [Int: (listed: Bool, at: Double)] = [:]

    /// 录制中记下的操作变了（InputTracker 每记下一个、每读出一个名字时调，只传最近 captureWindow 秒的；只有录制中才管）。
    /// 按录完时的筛法（PostProcessor.importantEvents）数：胶囊上的数就是结果里会列出来、截图的操作数——
    /// 指着说完紧接着在附近点了、单击后马上划选，前一个录完不列，这里也不算；新的那个顶掉它，照样“跳”一下、说一句。
    /// display：被录制的那块屏幕（CG 坐标）：按录屏的像素算距离（和录完时一样）
    func captured(_ events: [InputEvent], since: Double, display: CGRect) {
        guard model.phase == .recording, display.width > 0, display.height > 0 else { return }
        let video = Self.videoSize(display)
        // 定下来的照样放进去一起筛（它们会影响后面的列不列），只是不再数
        let listed = PostProcessor.importantEvents(events, W: video.width, H: video.height)
            .filter { events[$0].id.map { !settledIDs.contains($0) } ?? true }
        // 这次没传来的：早于 since 的是出了那几秒，按上一次的结果定下来；不早的是被拿掉了（双击换掉了前一次单击）：不算
        let ids = Set(events.compactMap(\.id))
        for (id, rec) in windowListed where !ids.contains(id) {
            if rec.at < since {
                if rec.listed { settledCaptures += 1 }
                settledIDs.insert(id)
            }
            windowListed[id] = nil
        }
        for e in events { if let id = e.id, !settledIDs.contains(id) { windowListed[id] = (false, e.endT ?? e.t) } }
        for i in listed { if let id = events[i].id { windowListed[id]?.listed = true } }
        let count = settledCaptures + listed.count
        if model.captures != count { model.captures = count }
        // 最新记下的那一个（按记下的先后，不按开始时间：划选的开始时间是按下鼠标那一刻）
        guard let newest = listed.max(), let id = events[newest].id else { return }
        // 一记下就说：先是图标 + 动作词（“指着这里”“点击”），
        // 名字、选中的字读出来了原地补上；指着紧接着点了（录完只列点击）也是原地换字——一次只有一句，不叠、不重新淡入
        let text = Self.captionText(events[newest])
        if !capturedIDs.contains(id) {
            capturedIDs.insert(id)
            model.capturePulse += 1
            captionID = id
            model.captureCaption = text
            scheduleCaptionHide(after: captionLife)
        } else if captionID == id, let shown = model.captureCaption, shown != text {
            model.captureCaption = text
            let left = captionHideAt - ProcessInfo.processInfo.systemUptime
            if left < captionNameLinger { scheduleCaptionHide(after: captionNameLinger) }
        }
    }

    /// 录屏的像素大小（按它算距离，和录完时一样）：被录制的那块屏幕按像素，长边最多 1920（ScreenRecorder.maxLongEdge）
    static func videoSize(_ display: CGRect) -> CGSize {
        let scale = min(PointerOverlay.screen(for: display)?.backingScaleFactor ?? 2, 1920 / max(display.width, display.height))
        return CGSize(width: display.width * scale, height: display.height * scale)
    }

    /// 过 seconds 秒收起上方那一句（收起后再读出的名字不再补：captionID 清掉）
    private func scheduleCaptionHide(after seconds: Double) {
        captionHideWork?.cancel()
        captionHideAt = ProcessInfo.processInfo.systemUptime + seconds
        let work = DispatchWorkItem { [weak self] in self?.model.captureCaption = nil; self?.captionID = nil }
        captionHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func hideCaption() {
        captionID = nil
        captionHideWork?.cancel(); captionHideWork = nil
        if model.captureCaption != nil { model.captureCaption = nil }
    }

    private func resetCaptures() {
        hideCaption()
        capturedIDs = []
        settledCaptures = 0
        settledIDs = []
        windowListed = [:]
        if model.captures != 0 { model.captures = 0 }
    }

    /// “指向「Invalid email」”（前面的相机图标由 captionBubble 画，不写“已记下”）：
    /// 动作和结果里写的一样（act.*），知道指着 / 点着的名字、选中的字就带上（一行、太长截断）；不知道的只有动作词
    static func captionText(_ ev: InputEvent) -> String {
        func clip(_ s: String?) -> String? {
            guard let s else { return nil }
            let one = s.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            guard !one.isEmpty else { return nil }
            let short = one.count > 24 ? String(one.prefix(24)).trimmingCharacters(in: .whitespaces) + "…" : one
            return L.t("capture.quote", short)
        }
        let name = clip(PostProcessor.elementName(ev.element))
        let action: String
        switch ev.kind {
        case .point, .hover:
            action = name.map { L.t("act.point", $0) } ?? L.t("act.pointPlain")
        case .drag:
            action = clip(ev.selectedText).map { L.t("act.select", $0) } ?? L.t("act.drag")
        case .click:
            let count = ev.clickCount ?? 1
            let verb: String
            switch ev.button ?? "left" {
            case "right": verb = L.t("act.rightClick")
            case "middle": verb = L.t("act.middleClick")
            default: verb = L.t(count >= 3 ? "act.tripleClick" : (count == 2 ? "act.doubleClick" : "act.click"))
            }
            if count >= 2, let sel = clip(ev.selectedText) { action = L.t("act.clickSelect", verb, sel) }
            else { action = name.map { verb + " " + $0 } ?? verb }
        case .scroll, .move:
            action = ""
        }
        // 中文、日文的引号「」前后不留空格（“指向 %@”里的空格是给带空格的语言的）
        let tight = action.replacingOccurrences(of: " 「", with: "「").replacingOccurrences(of: "」 ", with: "」")
        return tight
    }

    /// 完成时短暂显示一句（已粘贴 / 已复制 / Slack 再按 ⌘V…），然后回到平时的样子
    func finish(_ text: String, seconds: Double = 2.5) {
        set(.done(text))
        let work = DispatchWorkItem { [weak self] in
            guard let self, case .done = self.model.phase else { return }
            self.model.phase = .idle
            self.set(.idle)   // 有等着的提示就接着显示
        }
        doneWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// 在胶囊上显示一句提示，可以带一个按钮，seconds 秒后收起。正在录制 / 处理 / 显示“已粘贴”时先等着，回到平时的样子再显示
    /// tag：同一个来源的提示只留最新的一条——内容变了就地换掉，不排队
    /// action / done：按钮上的字和点了之后显示的一句；action 为空：只是一句话，没有按钮。perform：点了按钮要做的事
    /// icon / seconds：前面的图标和显示多久
    /// urgent：要马上看到、过一会儿就没用了的（没贴进去、刚取消的录音可以恢复）：插到最前面，正在显示的提示（比如“加入词表？”）先退回队列，之后再显示。
    /// 不上下叠着同时显示：胶囊就一条，两句话一起出现反而都看不清
    /// hold：鼠标停在上面时先不收（最多多留 noticeHoverExtra 秒，和 undoable 一样）；dropOnRecording：开始录制时就作废（要带 tag）
    func notice(_ text: String, tag: Int? = nil, action: String, done: String = "",
                icon: String = "text.book.closed.fill", seconds: Double = 6, urgent: Bool = false, hold: Bool = false,
                dropOnRecording: Bool = false, undo perform: @escaping () -> Void = {}) {
        post((text, tag, action, { perform(); return done }, icon, seconds, false, hold, nil, dropOnRecording, false), urgent: urgent)
    }

    /// 和 notice 一样（不是问句的样式），但点完之后说什么由 perform 决定：做成了才说（“已退出 X”），没做成返回空的，什么都不说
    func offer(_ text: String, tag: Int? = nil, action: String, icon: String, seconds: Double, perform: @escaping () -> String) {
        post((text, tag, action, perform, icon, seconds, false, false, nil, false, false))
    }

    /// 已经做了、给一个撤销（“已加入词表：GLM”+“撤销”）：样式和 notice 一样，但鼠标停在上面时先不收（最多多留 noticeHoverExtra 秒），
    /// 免得正要点撤销时提示没了。perform 返回点完之后显示的一句（撤销没做成返回空的，什么都不说）。
    /// tag：同一次输入框跟踪的提示只留最新的一条——加的词变了（多了一个、换了一个）就地换掉，不排队
    /// wrap：这句话长、又要整句看到（一次性的说明，ActionLineTip）：最多折成两行（宽 wrapWidth），不截断
    func undoable(_ text: String, tag: Int? = nil, action: String, icon: String = "text.book.closed.fill", seconds: Double,
                  onShow: (() -> Void)? = nil, wrap: Bool = false, perform: @escaping () -> String) {
        post((text, tag, action, perform, icon, seconds, false, true, onShow, false, wrap))
    }

    /// 在胶囊上问一句、点了才做（“把 GLM 加入词表？”+“加入”），没人点的话 askLife 秒后收起（鼠标停在上面时先不收，见 endNotice）。
    /// perform 返回点完之后显示的一句（“已加入词表：GLM”——要加完才知道哪些词真的进了词表）。
    /// tag：同一次输入框跟踪的提示只留最新的一条——内容变了（多了一个词、换了一个）就地换掉，不排队
    func ask(_ text: String, tag: Int? = nil, action: String, icon: String = "text.book.closed.fill", perform: @escaping () -> String) {
        post((text, tag, action, perform, icon, askLife, true, true, nil, false, false))
    }

    private func post(_ n: Notice, urgent: Bool = false) {
        let tag = n.tag
        if let tag {
            pendingNotices.removeAll { $0.tag == tag }
            if case .notice = model.phase, shownNotice?.tag == tag { showNotice(n); return }
        }
        if urgent {
            if case .notice = model.phase, let shown = shownNotice {
                pendingNotices.insert(shown, at: 0)   // 正在显示的退回队列最前面，这条先显示
                showNotice(n)
                return
            }
            guard model.phase == .idle else { pendingNotices.insert(n, at: 0); return }
            showNotice(n)
            return
        }
        guard model.phase == .idle else { pendingNotices.append(n); return }
        showNotice(n)
    }

    /// 所有提示都不要了（调试命令在两段测试之间用）
    func dismissNotices() {
        pendingNotices = []
        shownNotice = nil
        doneWork?.cancel(); doneWork = nil
        model.phase = .idle
    }

    /// 调试（`--learn-test`）：胶囊现在的样子、窗口是不是真的显示着
    var debugState: String {
        let visible = panel?.isVisible ?? false, clear = panel?.occlusionState.contains(.visible) ?? false
        return "胶囊: \(model.phase)  窗口显示着: \(visible)  没被挡住: \(clear)  位置: \(panel?.frame ?? .zero)"
    }

    /// 调试（`--learn-test`）：提示上那个按钮的中心（屏幕坐标，左下角为原点）。没在显示提示、或者胶囊停在侧边时是 nil
    var noticeButtonCenter: CGPoint? {
        guard case .notice = model.phase, dock == .bottom, let frame = panel?.frame else { return nil }
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let button = (model.noticeAction as NSString).size(withAttributes: [.font: font]).width + 20
        let capsule = min(noticeWidth, size.width) - 20   // 胶囊比能点的范围（noticeWidth）窄一点
        return CGPoint(x: frame.midX + capsule / 2 - 12 - button / 2, y: frame.minY + 3 + 17)
    }

    /// 这个来源的提示还在不在：正显示着，或者排着队等胶囊回到平时的样子
    func hasNotice(tag: Int) -> Bool {
        shownNotice?.tag == tag || pendingNotices.contains { $0.tag == tag }
    }

    /// 这个来源的提示正显示在胶囊上（不是排着队）：用户看得到
    func isShowing(tag: Int) -> Bool {
        guard case .notice = model.phase else { return false }
        return shownNotice?.tag == tag
    }

    /// 这个来源的提示作废（提示里的词已经被拿掉了）：还没显示的不显示了，正在显示的收起
    func cancelNotice(tag: Int) {
        pendingNotices.removeAll { $0.tag == tag }
        guard case .notice = model.phase, shownNotice?.tag == tag else { return }
        shownNotice = nil
        doneWork?.cancel(); doneWork = nil
        model.phase = .idle
        set(.idle)
    }

    private func showNotice(_ n: Notice) {
        let text = n.text, perform = n.perform
        defer { n.onShow?() }   // 显示好了再告诉来源（它可能马上又来问 isShowing）
        model.noticeAction = n.action
        model.noticeIcon = n.icon
        model.noticeWrap = n.wrap
        model.noticeProminent = n.ask
        doneWork?.cancel(); doneWork = nil
        shownNotice = n
        let doneSeconds = n.ask ? 1.8 : 1.5
        model.onNoticeAction = { [weak self] in
            guard let self, case .notice = self.model.phase else { return }
            // perform 里可能收起这条提示自己（“恢复”：restoreCancelled → cancelNotice）：这时不接着显示排着的下一条，
            // 不然下面清掉 shownNotice、显示“正在恢复…”会把刚显示的那条盖掉、丢了。点完、说完再显示
            self.actionInProgress = true
            let done = perform()
            self.actionInProgress = false
            self.shownNotice = nil
            // 点完没什么可说的（比如要退出的 App 没退出）：直接回到平时的样子，不显示一个空的“完成”
            if done.isEmpty { self.model.phase = .idle; self.set(.idle) } else { self.finish(done, seconds: doneSeconds) }
        }
        // 胶囊多宽（按钮要能点到，透明的地方不能挡住下面的窗口）：图标 + 文字 + 按钮 + 留白
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
            + KeyText.extraWidth(text, size: 13, keys: KeyText.currentKeys)   // 按键名画成键帽要宽一点
        let actionWidth = n.action.isEmpty ? -24 : (n.action as NSString).size(withAttributes: [.font: font]).width
        // 不超过窗口宽（见 hitRect）；更长的文字在胶囊里截断。可以折行的：文字最宽 wrapWidth，折成两行
        noticeWidth = ceil((n.wrap ? min(textWidth, Self.wrapWidth) : textWidth) + actionWidth) + 96
        model.phase = .notice(text)
        noticeHardEnd = ProcessInfo.processInfo.systemUptime + n.seconds + (n.hold ? noticeHoverExtra : 0)
        endNotice(after: n.seconds)
    }

    /// 过一会儿把提示收起。问用户的、可以撤销的提示，鼠标正停在上面（多半是要去点）就先不收，再等一会儿；最多多等 noticeHoverExtra 秒
    private func endNotice(after seconds: Double) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, case .notice = self.model.phase else { return }
            let left = self.noticeHardEnd - ProcessInfo.processInfo.systemUptime
            if self.model.hovering, left > 0.05 { self.endNotice(after: min(1.5, left)); return }
            self.shownNotice = nil
            self.model.phase = .idle
            self.set(.idle)   // 还有下一条提示就接着显示
        }
        doneWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// 可以折行的提示（wrap）文字最宽多少
    static let wrapWidth: CGFloat = 340
    /// 自检：现在这条提示的胶囊多宽（能点的范围）
    var noticeWidthForTesting: CGFloat { noticeWidth }

    func push(level: Double) {
        guard model.phase == .recording else { return }
        var l = model.levels
        l.removeFirst()
        l.append(level)
        model.levels = l
    }

    // MARK: 跟着光标换屏、悬停

    private func tick() {
        if !dragging { follow(force: false) }
        let m = NSEvent.mouseLocation
        let inside = hitRect().contains(m)
        panel.ignoresMouseEvents = !inside
        let now = ProcessInfo.processInfo.systemUptime
        if inside {
            unhoverAt = nil
            if !model.hovering { model.hovering = true }
        } else if model.hovering {
            if let t = unhoverAt { if now - t > 0.25 { model.hovering = false; unhoverAt = nil } } else { unhoverAt = now }
        }
        if let r = result {
            // 鼠标在卡片上、或者点进卡片里正在改字（卡片成了键盘窗口）：不自动收起；鼠标离开后再过 resultLife 秒才收起。
            // 改过内容的不自动收起（点卡片外面才收起）
            if r.frame.insetBy(dx: -8, dy: -8).contains(m) || r.isKeyWindow { resultShownAt = now }
            else if now - resultShownAt > resultLife, draft?.touched != true { closeResult() }
        }
    }

    /// 光标换到另一块屏幕时，胶囊跟过去。光标还在胶囊附近（停在两块屏幕交界的那条边上、往胶囊移时冲过了头）不跟：
    /// 否则左右并排的两块屏幕之间，贴在交界那条边上的胶囊一碰就跳到另一块屏幕的另一头
    private func follow(force: Bool) {
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.underMouse else { return }
        guard force || s != screen else { return }
        if !force, model.hovering || panel.frame.insetBy(dx: -80, dy: -80).contains(m) { return }
        screen = s
        panel.setFrame(frame(on: s, dock: dock), display: true)
        if let r = result { position(r) }
    }

    /// 胶囊窗口在某块屏幕、某个停靠位置时的范围
    private func frame(on s: NSScreen, dock: PillDock) -> NSRect {
        let vf = s.visibleFrame
        switch dock {
        // 胶囊离屏幕边（或程序坞）一共 3 点：窗口贴边，胶囊在窗口里留 3 点（用户希望再贴近边一点，原来是 2 + 6 = 8 点）
        case .bottom: return NSRect(x: (vf.midX - size.width / 2).rounded(), y: vf.minY, width: size.width, height: size.height)
        case .left: return NSRect(x: vf.minX, y: (vf.midY - sideSize.height / 2).rounded(), width: sideSize.width, height: sideSize.height)
        case .right: return NSRect(x: vf.maxX - sideSize.width, y: (vf.midY - sideSize.height / 2).rounded(),
                                   width: sideSize.width, height: sideSize.height)
        }
    }

    // MARK: 拖动换位置

    /// 三个停靠位置（屏幕坐标里胶囊的中心）
    private func anchors(_ s: NSScreen) -> [(PillDock, CGPoint)] {
        let vf = s.visibleFrame
        return [(.bottom, CGPoint(x: vf.midX, y: vf.minY + 23)), (.left, CGPoint(x: vf.minX + 25, y: vf.midY)),
                (.right, CGPoint(x: vf.maxX - 25, y: vf.midY))]
    }

    private func nearest(to m: CGPoint, on s: NSScreen) -> PillDock {
        anchors(s).min { hypot($0.1.x - m.x, $0.1.y - m.y) < hypot($1.1.x - m.x, $1.1.y - m.y) }!.0
    }

    private func dragChanged() {
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? screen else { return }
        if !dragging {
            dragging = true
            // 一开始拖就挡住点击（不等松手）：SwiftUI 里松手时按钮的点击和拖动结束谁先到没有保证，
            // 先到的话松手那一下会开始 / 停止录制，拖着 × 松手甚至会丢掉这段录制
            model.suppressTap = true
            grabOffset = CGPoint(x: m.x - panel.frame.minX, y: m.y - panel.frame.minY)
            closeResult()
        }
        panel.setFrameOrigin(NSPoint(x: m.x - grabOffset.x, y: m.y - grabOffset.y))
        snap.show(on: s, highlight: nearest(to: m, on: s))
    }

    private func dragEnded() {
        guard dragging else { return }
        dragging = false
        snap.hide()
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? screen else { return }
        dock = nearest(to: m, on: s)
        UserDefaults.standard.set(dock.rawValue, forKey: "pillDock")
        screen = s
        model.dock = dock
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            panel.animator().setFrame(frame(on: s, dock: dock), display: true)
        }
        // 松手时鼠标还在按钮上：别把这一下当成点击（开始录制 / 停止）
        model.suppressTap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.model.suppressTap = false }
    }

    /// 胶囊能接收鼠标的范围（屏幕坐标）：收起时比看得见的小横条大一圈，好移上去
    private func hitRect() -> CGRect {
        let f = panel.frame
        if dragging { return f }
        if dock != .bottom {
            // 侧边：竖着的胶囊贴着屏幕边，上下居中
            let s: CGSize
            switch model.phase {
            case .idle: s = model.hovering ? CGSize(width: 50, height: 70) : CGSize(width: 26, height: 80)
            case .recording: s = CGSize(width: 50, height: 236 + (model.captures > 0 ? 34 : 0))   // 下面多了相机 + 数
            case .notice: s = CGSize(width: min(noticeWidth, sideSize.width), height: model.noticeWrap ? 80 : 44)   // 竖胶囊 + 旁边带按钮的文字（可以折行的最多三行）
            default: s = .zero
            }
            let x = dock == .left ? f.minX : f.maxX - s.width
            return CGRect(x: x, y: f.midY - s.height / 2, width: s.width, height: s.height)
        }
        let s: CGSize
        switch model.phase {
        case .idle: s = model.hovering ? CGSize(width: 150, height: 44) : CGSize(width: 76, height: 22)
        case .recording: s = CGSize(width: 220 + (model.captures > 0 ? 36 : 0), height: 44)   // 计时后面多了相机 + 数
        case .notice: s = CGSize(width: min(noticeWidth, size.width), height: model.noticeWrap ? 64 : 44)
        default: s = .zero   // 处理中、完成：不用点
        }
        return CGRect(x: f.midX - s.width / 2, y: f.minY, width: s.width, height: s.height)
    }

    // MARK: 结果卡片

    /// 从胶囊上方弹出结果：文字 + 截图，提示已经复制到剪贴板；内容可以直接在卡片里改
    func showResult(session text: String, dir: URL) {
        closeResult()
        let draft = ResultDraft(session: text, dir: dir)
        guard !draft.units.isEmpty else { return }
        self.draft = draft
        let view = ResultEditor(draft: draft, onClose: { [weak self] in self?.closeResult() },
                                onSize: { [weak self] size in self?.resizeResult(size) })
            .fixedSize()
        let host = FirstMouseHostingView(rootView: view)
        let p = EditablePanel(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false   // 阴影由 SwiftUI 画
        p.level = PillController.windowLevel
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = true   // 点截图、拖动不抢键盘；开始改字时才成为键盘窗口
        p.contentView = host
        result = p
        position(p)
        p.orderFrontRegardless()
        resultShownAt = ProcessInfo.processInfo.systemUptime
        // 点卡片外面任何地方：收起（改动已经自动保存、复制）
        resultMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let r = self.result, !r.frame.contains(NSEvent.mouseLocation) else { return }
                self.closeResult()
            }
        }
    }

    /// 内容变了（删了、改了字）：卡片跟着变高变矮，底边贴着胶囊不动
    private func resizeResult(_ size: CGSize) {
        guard let r = result, abs(r.frame.height - size.height) > 0.5 || abs(r.frame.width - size.width) > 0.5 else { return }
        r.setContentSize(size)
        position(r)
    }

    /// learnAfter：卡片里改过的词过这么久再学（开始录制时收卡片用：学词要查拼写词典、跑分词，不能拖住按键处理）
    func closeResult(learnAfter: Double = 0) {
        if let m = resultMonitor { NSEvent.removeMonitor(m); resultMonitor = nil }
        // 先把草稿拿走再做后面的事：加了词会发“设置变了”的通知，那边又会来收一次卡片，不能让它把同一份改动再学一遍
        let closing = draft
        draft = nil
        closing?.flush()
        // 在卡片里把认错的词改对了：把改对的词加进词表、给撤销。几段话的改动合在一起算一次（一张卡片最多学两个词、只说一次）
        if let edits = closing?.speechEdits(), !edits.isEmpty {
            let original = edits.map(\.original).joined(separator: "\n\n")
            let edited = edits.map(\.edited).joined(separator: "\n\n")
            let learn = { CorrectionLearner.learn(baseline: original, final: edited, speech: original.components(separatedBy: "\n")) }
            if learnAfter > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + learnAfter, execute: learn) } else { learn() }
        }
        guard let r = result else { return }
        result = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            r.animator().alphaValue = 0
        }, completionHandler: { r.orderOut(nil) })
    }

    /// 结果卡片：底部时在胶囊上方；停在左边时在胶囊右边，停在右边时在左边（上下居中，不超出屏幕）
    private func position(_ r: NSPanel) {
        let f = panel.frame
        let s = r.frame.size
        switch dock {
        case .bottom:
            r.setFrameOrigin(NSPoint(x: (f.midX - s.width / 2).rounded(), y: f.minY + 46))
        case .left, .right:
            let vf = (screen ?? NSScreen.main)?.visibleFrame ?? f
            let x = dock == .left ? f.minX + 44 : f.maxX - 44 - s.width
            let y = min(max(vf.minY, (f.midY - s.height / 2).rounded()), vf.maxY - s.height)
            r.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }
}

final class PillModel: ObservableObject {
    enum Phase: Equatable { case idle, starting, recording, processing(String), done(String), notice(String) }
    @Published var phase: Phase = .idle
    @Published var hovering = false
    @Published var levels: [Double] = Array(repeating: 0, count: 15)
    @Published var elapsed = 0
    /// 快到单次录音上限时（免费版剩 30 秒、Pro 剩 1 分钟，见 RecordingLimit）：计时改成倒计时，还剩几秒
    @Published var remaining: Int?
    /// 胶囊上的计时：平时正计时，快到上限时倒计时
    var clockText: String {
        let t = remaining ?? elapsed
        return String(format: "%d:%02d", t / 60, t % 60)
    }
    /// 录制中记下了几个会列出来、截图的操作（指向、点击、划选）：计时后面的相机旁边的数，0 时不显示（见 PillController.captured）
    @Published var captures = 0
    /// 每记下一个新的加 1：相机和数“跳”一下（减少动态效果时不跳）
    @Published var capturePulse = 0
    /// 录制中胶囊上方的一句“指向「…」”（前面画相机图标），显示约 1.5 秒；nil = 不显示。新的直接换掉旧的，不叠
    @Published var captureCaption: String?
    /// 平时悬停时的提示，如“按住 fn 说话 · 按一下 fn 开始”
    @Published var hint = ""
    @Published var dock: PillDock = .bottom
    /// 刚拖完：松手那一下不算点击
    var suppressTap = false
    var onRecord: () -> Void = {}
    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}
    var onDragChanged: () -> Void = {}
    var onDragEnded: () -> Void = {}
    /// 点了提示上的按钮（“加入”）
    var onNoticeAction: () -> Void = {}
    /// 提示上那个按钮的字
    @Published var noticeAction = ""
    @Published var noticeIcon = "text.book.closed.fill"
    /// 这条提示可以折成两行（见 PillController.undoable 的 wrap）
    @Published var noticeWrap = false
    /// 提示上的按钮是不是白底的（问用户要不要做一件事时：这是这条提示上唯一要用户做的事）
    @Published var noticeProminent = false
}

enum PillDock: String { case bottom, left, right }

/// 不抢焦点的浮动面板：点里面的按钮不会让正在打字的 App 失去输入焦点
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 窗口不在前台时，第一次点击就生效（不用先点一下“激活”）
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 胶囊

struct PillView: View {
    @ObservedObject var model: PillModel
    private let red = Color(red: 1, green: 0.27, blue: 0.3)

    var body: some View {
        Group {
            if model.dock == .bottom { bottom } else { side }
        }
        // 按住拖动：换停靠位置（松手吸到底部中间、左边中间或右边中间）
        .simultaneousGesture(DragGesture(minimumDistance: 4)
            .onChanged { _ in model.onDragChanged() }
            .onEnded { _ in model.onDragEnded() })
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: model.phase)
        .animation(.spring(response: 0.26, dampingFraction: 0.9), value: model.hovering)
        // 相机出现时胶囊变宽（减少动态效果：只淡入淡出），上方那一句淡入淡出
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.82), value: model.captures)
        // 那一句只在出现、收起时淡入淡出；换字（补上名字、点击顶掉指着）原地换，不闪
        .animation(.easeInOut(duration: 0.2), value: model.captureCaption == nil)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 录制中胶囊上方（侧边：旁边）的一句：相机图标（和计数用的同一个，表示“这一下截了图”）+“指向「…」”，
    /// 和平时悬停的提示一个样子
    private func captionBubble(_ text: String) -> some View {
        // 不 fixedSize：给多宽就占多宽，放不下（侧边 380 宽的窗口里很长的一句）末尾变成“…”，不会被窗口边切掉
        HStack(spacing: 5) {
            Image(systemName: "camera.fill").font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.75))
            Text(text).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.tail)
        }
            .foregroundStyle(.white)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.86)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
    }

    /// 计时旁边的相机 + 记下了几个：第一次记下时出现，之后每记下一个“跳”一下。vertical：侧边竖着的胶囊里上下排
    @ViewBuilder private func captureBadge(vertical: Bool) -> some View {
        let parts = Group {
            Image(systemName: "camera.fill").font(.system(size: vertical ? 9 : 10, weight: .medium))
            Text("\(model.captures)")
                .font(.system(size: vertical ? 10 : 12, weight: .medium).monospacedDigit())
                .contentTransition(reduceMotion ? .identity : .numericText())
        }
        Group {
            if vertical { VStack(spacing: 2) { parts } } else { HStack(spacing: 3) { parts } }
        }
        .foregroundStyle(.white.opacity(0.75))
        .fixedSize()
        .keyframeAnimator(initialValue: 1.0, trigger: reduceMotion ? 0 : model.capturePulse) { content, scale in
            content.scaleEffect(scale)
        } keyframes: { _ in
            CubicKeyframe(1.28, duration: 0.09)
            SpringKeyframe(1.0, duration: 0.32, spring: .init(response: 0.3, dampingRatio: 0.55))
        }
        .help(L.t("capture.help"))
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.4)))
    }

    private func tap(_ f: @escaping () -> Void) -> () -> Void { { if !model.suppressTap { f() } } }

    /// 屏幕底部：横着的胶囊，提示在上方
    private var bottom: some View {
        VStack(spacing: 7) {
            Spacer(minLength: 0)
            if model.phase == .idle, model.hovering, !model.hint.isEmpty {
                KeyText(text: model.hint, size: 12)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(Capsule().fill(Color.black.opacity(0.86)))
                    .transition(.opacity.combined(with: .offset(y: 4)))
            }
            if model.phase == .recording, let caption = model.captureCaption {
                captionBubble(caption)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 4)))
            }
            capsule
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 3)
    }

    /// 屏幕左边 / 右边：竖着的胶囊贴着屏幕边，文字（提示、处理步骤、已粘贴）在旁边朝屏幕里弹出
    private var side: some View {
        let left = model.dock == .left
        let text: String? = {
            switch model.phase {
            case .idle: return model.hovering && !model.hint.isEmpty ? model.hint : nil
            case .starting: return L.t("pill.preparing")
            case .processing(let m), .done(let m), .notice(let m): return m
            case .recording: return model.captureCaption   // 录制中：“[相机] 指向「…」”
            }
        }()
        var action = false
        if case .notice = model.phase { action = true }
        // 录制中那一句（元素名、选中的字）用普通的字：里面的 fn、⌘ 不画成键帽
        let plain = model.phase == .recording
        return HStack(spacing: 8) {
            if !left, let text { if plain { captionBubble(text).transition(.opacity) } else { bubble(text, action: action) } }
            vertical
            if left, let text { if plain { captionBubble(text).transition(.opacity) } else { bubble(text, action: action) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: left ? .leading : .trailing)
        .padding(.horizontal, 3)
    }

    private func bubble(_ text: String, action: Bool = false) -> some View {
        // 可以折行的提示（一次性的说明）：最多三行，给多宽占多宽，底色换成圆角矩形（几行高的胶囊两头太圆）
        let wrap = action && model.noticeWrap
        return HStack(spacing: 8) {
            // 侧边的窗口窄（380）：折成三行（底部两行）
            KeyText(text: text, size: 12).font(.system(size: 12, weight: .medium)).lineLimit(wrap ? 3 : 1)
                .fixedSize(horizontal: false, vertical: wrap)
            if action, !model.noticeAction.isEmpty { noticeButton }
        }
        .foregroundStyle(.white)
        .padding(.leading, 11).padding(.trailing, action && !model.noticeAction.isEmpty ? 6 : 11)
        .padding(.vertical, wrap ? 7 : (action && !model.noticeAction.isEmpty ? 4 : 6))
        .background(RoundedRectangle(cornerRadius: wrap ? 16 : 100, style: .continuous).fill(Color.black.opacity(0.86)))
        .transition(.opacity)
    }

    /// 提示后面的按钮。“把 GLM 加入词表？”后面的“加入”是白底黑字：这条提示上唯一要用户做的事，要一眼看得到；
    /// 别的提示（“恢复”“查看”“不再提醒”）是半透明的
    @ViewBuilder private var noticeButton: some View {
        if model.noticeProminent {
            Button(action: tap(model.onNoticeAction)) {
                Text(model.noticeAction).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.88))
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(Capsule().fill(Color.white.opacity(0.94)))
            }
            .buttonStyle(.plain)
        } else {
            Button(action: tap(model.onNoticeAction)) {
                Text(model.noticeAction).font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 9).frame(height: 22)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
            }
            .buttonStyle(.plain)
        }
    }

    /// 竖着的胶囊（侧边）
    @ViewBuilder private var vertical: some View {
        switch model.phase {
        case .idle where !model.hovering:
            Capsule()
                .fill(Color(white: 0.45, opacity: 0.6))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.3), lineWidth: 0.5))
                .frame(width: 7, height: 40)
                .padding(.horizontal, 4)
        case .idle:
            Button(action: tap(model.onRecord)) {
                Circle().fill(red).frame(width: 10, height: 10).darkVertical(height: 44)
            }
            .buttonStyle(.plain)
            .help(L.t("pill.start"))
        case .starting, .processing:
            Spinner().darkVertical(height: 34)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green).darkVertical(height: 34)
        case .notice:
            Image(systemName: model.noticeIcon).font(.system(size: 12)).darkVertical(height: 34)
        case .recording:
            VStack(spacing: 9) {
                Button(action: tap(model.onCancel)) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.cancel"))
                PulsingDot(color: red)
                VerticalWaveform(levels: model.levels)
                Text(model.clockText)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(model.remaining == nil ? 0.75 : 1))
                    .fixedSize()
                if model.captures > 0 { captureBadge(vertical: true) }
                Button(action: tap(model.onStop)) {
                    RoundedRectangle(cornerRadius: 2.5).fill(Color.white).frame(width: 9, height: 9)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.stop"))
            }
            // 上下两个圆按钮（22pt）离边 6pt：和胶囊（34pt 宽）两头的半圆同心
            .padding(.vertical, (34 - 22) / 2)
            .darkVertical(height: nil)
        }
    }

    @ViewBuilder private var capsule: some View {
        switch model.phase {
        case .idle where !model.hovering:
            Capsule()
                .fill(Color(white: 0.45, opacity: 0.6))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.3), lineWidth: 0.5))
                .frame(width: 40, height: 7)
                .padding(.bottom, 4)
        case .idle:
            Button(action: tap(model.onRecord)) {
                HStack(spacing: 7) {
                    Circle().fill(red).frame(width: 9, height: 9)
                    Text(L.t("pill.start")).font(.system(size: 13, weight: .medium))
                }
                .dark()
            }
            .buttonStyle(.plain)
        case .starting:
            HStack(spacing: 8) {
                Spinner()
                Text(L.t("pill.preparing")).font(.system(size: 13, weight: .medium))
            }
            .dark()
        case .recording:
            HStack(spacing: 10) {
                // 左边的 ×：不要这次录音（不转写、不粘贴，录下的文件删掉）；右边的 ■ 是正常结束
                Button(action: tap(model.onCancel)) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.cancel"))
                PulsingDot(color: red)
                Waveform(levels: model.levels)
                // 快到上限：倒计时，字号不变、不变色、不闪，只是不透明度从 0.75 提到 1
                Text(model.clockText)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(model.remaining == nil ? 0.75 : 1))
                if model.captures > 0 { captureBadge(vertical: false) }
                Button(action: tap(model.onStop)) {
                    RoundedRectangle(cornerRadius: 2.5).fill(Color.white).frame(width: 9, height: 9)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(model.hovering ? 0.22 : 0.12)))
                }
                .buttonStyle(.plain)
                .help(L.t("pill.stop"))
            }
            // 两端的圆按钮（22pt）离边 6pt：正好和胶囊（34pt 高）两头的半圆同心
            .dark(horizontal: (34 - 22) / 2)
        case .processing(let message):
            HStack(spacing: 8) {
                Spinner()
                Text(message).font(.system(size: 13, weight: .medium)).lineLimit(1)
            }
            .dark()
        case .done(let message):
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                Text(message).font(.system(size: 13, weight: .medium)).lineLimit(1)
            }
            .dark()
        case .notice(let message) where model.noticeWrap:
            // 可以折行的提示（一次性的说明）：文字最宽 wrapWidth，最多两行；底色是圆角矩形（两行高的胶囊两头太圆）
            HStack(spacing: 8) {
                Image(systemName: model.noticeIcon).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                KeyText(text: message, size: 13).font(.system(size: 13, weight: .medium)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: PillController.wrapWidth, alignment: .leading)
                if !model.noticeAction.isEmpty { noticeButton }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: 34)
            .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Color.black.opacity(0.84)))
            .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 7, y: 2)
            .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottom)))
        case .notice(let message):
            HStack(spacing: 8) {
                Image(systemName: model.noticeIcon).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                KeyText(text: message, size: 13).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if !model.noticeAction.isEmpty { noticeButton }
            }
            .dark(horizontal: 12)
        }
    }
}

private extension View {
    /// 深色胶囊外观
    func dark(horizontal: CGFloat = 15) -> some View {
        self.foregroundStyle(.white)
            .padding(.horizontal, horizontal)
            .frame(height: 34)
            .background(Capsule().fill(Color.black.opacity(0.84)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 7, y: 2)
            .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottom)))
    }
}

private extension View {
    /// 竖着的深色胶囊（侧边）：34pt 宽；height 为 nil 时按内容高
    func darkVertical(height: CGFloat?) -> some View {
        self.foregroundStyle(.white)
            .frame(width: 34, height: height)
            .background(Capsule().fill(Color.black.opacity(0.84)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 7, y: 2)
            .transition(.opacity.combined(with: .scale(scale: 0.85)))
    }
}

/// 竖着的声波（侧边录制中）：一根根横条，从下往上滚动
struct VerticalWaveform: View {
    var levels: [Double]
    var body: some View {
        VStack(alignment: .center, spacing: 2.5) {
            ForEach(levels.indices.reversed(), id: \.self) { i in
                let edge = sin(Double(i + 1) / Double(levels.count + 1) * .pi)
                Capsule()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 3 + 15 * CGFloat(levels[i] * (0.55 + 0.45 * edge)), height: 3)
            }
        }
        .frame(width: 22)
        .animation(.easeOut(duration: 0.1), value: levels)
    }
}

/// 拖动胶囊时显示的三个停靠位：底部中间（横）、左边中间、右边中间（竖），离光标最近的那个亮起来
@MainActor
final class SnapOverlay {
    private var panel: NSPanel?
    private let model = SnapModel()

    func show(on s: NSScreen, highlight: PillDock) {
        if panel == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = PillController.windowLevel
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: SnapView(model: model))
            panel = p
        }
        guard let p = panel else { return }
        if p.frame != s.visibleFrame { p.setFrame(s.visibleFrame, display: true) }
        if model.highlight != highlight { model.highlight = highlight }
        if !p.isVisible { p.alphaValue = 1; p.orderFrontRegardless() }
    }

    func hide() { panel?.orderOut(nil) }
}

final class SnapModel: ObservableObject {
    @Published var highlight: PillDock = .bottom
}

private struct SnapView: View {
    @ObservedObject var model: SnapModel
    var body: some View {
        GeometryReader { g in
            ZStack {
                slot(.bottom, size: CGSize(width: 120, height: 34)).position(x: g.size.width / 2, y: g.size.height - 6 - 17)
                slot(.left, size: CGSize(width: 34, height: 120)).position(x: 6 + 17, y: g.size.height / 2)
                slot(.right, size: CGSize(width: 34, height: 120)).position(x: g.size.width - 6 - 17, y: g.size.height / 2)
                // 亮起来的那个旁边写一句“松开停在这里”
                let (x, y): (CGFloat, CGFloat) = {
                    switch model.highlight {
                    case .bottom: return (g.size.width / 2, g.size.height - 6 - 34 - 22)
                    case .left: return (6 + 34 + 70, g.size.height / 2)
                    case .right: return (g.size.width - 6 - 34 - 70, g.size.height / 2)
                    }
                }()
                Text(L.t("pill.dropHere")).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.black.opacity(0.8)))
                    .fixedSize()
                    .position(x: x, y: y)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.highlight)
    }

    private func slot(_ d: PillDock, size: CGSize) -> some View {
        let on = model.highlight == d
        return Capsule()
            .fill(Color.black.opacity(on ? 0.35 : 0.12))
            .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.9 : 0.5), style: StrokeStyle(lineWidth: 1.5, dash: on ? [] : [5, 4])))
            .frame(width: size.width, height: size.height)
    }
}

/// 声波：最近一段时间的音量，从右往左滚动；中间高、两头低一点，看起来更柔和
struct Waveform: View {
    var levels: [Double]
    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(levels.indices, id: \.self) { i in
                let edge = sin(Double(i + 1) / Double(levels.count + 1) * .pi)   // 两头收一点
                Capsule()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 3, height: 3 + 17 * CGFloat(levels[i] * (0.55 + 0.45 * edge)))
            }
        }
        .frame(height: 22)
        .animation(.easeOut(duration: 0.1), value: levels)
    }
}

/// 转圈：一段白色圆弧匀速旋转
struct Spinner: View {
    @State private var spinning = false
    var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: 13, height: 13)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .onAppear { withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { spinning = true } }
    }
}

struct PulsingDot: View {
    var color: Color
    @State private var dim = false
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .opacity(dim ? 0.35 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true } }
    }
}
