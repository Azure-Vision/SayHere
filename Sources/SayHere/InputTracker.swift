import AppKit
import QuartzCore

/// 一条鼠标事件。坐标均为相对被录制显示器的归一化坐标（0~1，左上角原点）。
struct InputEvent: Codable {
    /// point：一边说话一边在某处晃动 / 绕圈（见 PointingTracker）。
    /// hover（光标停住）只在以前的版本录的里有：停住只是光标搁着，不再记、不列、不截图（只有晃鼠标、点击、滑动才截图）。
    /// scroll（滚动）也只在以前的版本录的里有：不再录、不列、不截图、不上传
    enum Kind: String, Codable { case click, drag, scroll, hover, point, move }

    var kind: Kind
    var t: Double                       // 开始时间（秒，相对录制开始）
    var x: Double
    var y: Double
    var button: String? = nil           // left / right / middle
    var clickCount: Int? = nil          // 1 单击, 2 双击(选词), 3 三击(选行)
    var endT: Double? = nil             // drag / scroll / point 结束时间
    var endX: Double? = nil
    var endY: Double? = nil
    var path: [[Double]]? = nil         // drag / point 轨迹 [[t,x,y], ...]
    var scrollDX: Double? = nil         // 滚动总量（以前的版本录的滚动；正数=内容向上/左滚）
    var scrollDY: Double? = nil
    var app: String? = nil
    var bundle: String? = nil           // App 的 bundle id（App 名跟着系统语言变；“帮助改进”按它认密码管理器）
    var window: String? = nil
    var windowID: Int? = nil            // 窗口编号（Windows.Info.id）
    var id: Int? = nil                  // 非 move 事件的序号，用于回填辅助功能读到的信息
    var selectedText: String? = nil     // 辅助功能读到的选中原文；"" = 确认没有选中；nil = 读不到
    var selectionStale: Bool? = nil     // true：重读几次还是和上一次划选一模一样，多半是 App 还给着旧选区（这时才用截图识别）
    var element: String? = nil          // 光标下界面元素，如 按钮「提交」
    var shown: Bool? = nil              // events.jsonl 中：是否出现在 session.md 里（false = 被判定为不重要）
    var shot: Int? = nil                // events.jsonl 中：截图的编号（N.jpg）。重新转写时重新筛滚动，按它找回截图（见 Retranscribe）
    var shape: String? = nil            // point：激光笔亮着时画的形状 check / cross / arrow（GestureShape；认不出时没有）。画箭头时 x、y 是箭尖
    /// 做在别的屏幕上（不是录屏的那块）：那块屏幕的名字；x、y、轨迹是相对那块屏幕的（0~1），截图是单独给它截的（ScreenShots）。
    /// nil = 录屏的那块（以前的版本录的都是）
    var screen: String? = nil
    var screenSize: [Double]? = nil     // 那块屏幕截图的像素尺寸 [宽, 高]（events.jsonl 里坐标按它换算成像素）
}

/// 采集鼠标点击、拖拽、滚动、晃动指示与轨迹。光标停住不记：停住只是光标搁着，不是在指（要指就晃一晃）。
/// 用 NSEvent 全局监听 + 轮询光标位置（10Hz 记轨迹，60Hz 检测晃动），这部分不需要“辅助功能”权限。
/// 有辅助功能权限时，另外在后台读取选中的原文、光标下界面元素的名字（见 AX）。
final class InputTracker {
    private(set) var events: [InputEvent] = []
    /// 按下鼠标的那一刻（录制时间）：录制时截图用，点击要截按下时的画面
    var onPress: ((Double) -> Void)?
    private var monitors: [Any] = []
    private var timer: Timer?
    private var ticker: FrameTicker?

    private var t0: CFTimeInterval = 0
    private var bounds: CGRect = .zero

    // 按下状态
    private var downT: Double = 0
    private var downPoint: CGPoint = .zero
    private var downButton: String = "left"
    private var downClickCount = 1
    private var dragPath: [[Double]] = []
    private var isDragging = false
    private var lastDragSampleT: Double = 0
    private var mouseIsDown = false
    /// 这次按下是在 Say Here 自己的窗口里（本 App 内的监听收到的）：文字框拖选时会自己取走后面的拖动、松开事件，
    /// 监听收不到，改由 tick 按光标位置补上拖动轨迹，看到鼠标已经松开就当作松开处理
    private var ownWindowPress = false

    private var lastMove: (x: Double, y: Double)?

    /// 别的屏幕（不录视频，指、点、划选照记，截图单独截，见 MultiScreen.swift）和它们的提示层
    private var others: [(screen: OtherScreen, overlay: PointerOverlay?)] = []
    /// 别的屏幕上的操作的截图（AppDelegate 建好传进来；nil = 不截）
    var screenShots: ScreenShots?
    /// 这次按下鼠标在哪块别的屏幕上（nil = 录屏的那块）：拖拽的轨迹都按它算
    private var downScreen: Int?
    /// 上一帧光标在哪块屏幕上（换了屏幕：晃动检测从头来）
    private var lastScreenKey: Int?
    /// 上一次在别的屏幕上截备用图的时刻
    private var lastLitShot = -Double.infinity

    // 晃动指示
    private let pointing = PointingTracker()
    private var overlay: PointerOverlay?
    /// 怎么记指向（自动 / 按住键时才记 / 关，见 PointerMode）：开始录制时定下，录到一半改了设置下次录制才生效
    private var mode: PointerMode = .auto
    /// 按住键时才记：认“单独按住了那个键”；按住期间光标走过的轨迹
    private var hold: HoldKeyDetector?
    private var holdSamples: [(t: Double, p: CGPoint)] = []
    /// 这次按下鼠标不记（按住键时才记、按下时没按住）：之后的拖动、松开也不记
    private var ignorePress = false
    /// 这次按下鼠标时按着 ⌃：macOS 当成右键点击（弹出菜单），记成右键
    private var downControl = false

    // 参数
    let dragThreshold: CGFloat = 6        // point


    // 辅助功能读取（后台串行队列，结果回到主线程）
    private let axQueue = DispatchQueue(label: "agentcapture.ax")
    private let axGroup = DispatchGroup()
    private var axResults: [Int: (text: String?, element: String?, stale: Bool)] = [:]
    private var lastSelection: (text: String, at: CGPoint)?   // 上一次划选读到的原文和位置（只在 axQueue 上读写）
    private var nextID = 0

    /// - Parameter overlay: 录制开始前建好的提示层（激光笔、点击标记）；nil 表示不显示
    /// - Parameter others: 别的屏幕和它们的提示层（录制前建好；空 = 只管录屏的那块）
    func start(t0: CFTimeInterval, displayBounds: CGRect, overlay: PointerOverlay? = nil,
               others: [(screen: OtherScreen, overlay: PointerOverlay?)] = []) {
        self.t0 = t0
        self.bounds = displayBounds
        self.others = others
        for o in others { o.overlay?.isActive = PointerOverlay.enabled }
        events = []
        axResults = [:]
        nextID = 0
        lastMove = nil
        if AX.isTrusted {
            // 预先打开屏幕上各 App（尤其 Electron / Chrome）的网页辅助功能树。只用 AXManualAccessibility：
            // 不认它的（新版 ChatGPT）要用 AXEnhancedUserInterface，影响大，只给粘贴目标开（见 WebAXSession）
            for pid in onScreenPIDs() { enableWeb(pid) }
        }
        mode = PointerMode.current
        var mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        // 按住键时才记：还要看修饰键（只看按下松开和有没有别的键，不记按了什么）
        if mode == .hold {
            mask.formUnion([.flagsChanged, .keyDown])
            let h = HoldKeyDetector()
            h.onStart = { [weak self] _ in self?.holdSamples = [] }
            h.onEnd = { [weak self] t in self?.holdEnded(at: t) }
            h.onCancel = { [weak self] _ in self?.holdSamples = [] }
            hold = h
        } else {
            hold = nil
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e) }) {
            monitors.append(m)
        }
        // 全局监听收不到发给本 App 的事件：在 Say Here 自己的普通窗口（设置向导“试一次”的示例页、主窗口）里点击、划选也要记下。
        // 底部小胶囊、结果卡片这些浮在上面的窗口不算（点胶囊上的停止不该记成一次操作）
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            // 按键：不管在哪个窗口（按住键时才记的那个键，在 Say Here 自己的窗口里按也算）
            if e.type == .flagsChanged || e.type == .keyDown { self?.handle(e); return e }
            if e.window?.level == .normal {
                if e.type == .leftMouseDown { self?.ownWindowPress = true }
                self?.handle(e)
            }
            return e
        }) {
            monitors.append(m)
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        self.overlay = overlay
        overlay?.isActive = PointerOverlay.enabled
        pointing.sensitivity = PointerSensitivity.value
        pointing.reset(hard: true)
        pointing.onPoint = { [weak self] g in self?.addPoint(g) }
        ticker = FrameTicker(screen: PointerOverlay.screen(for: displayBounds)) { [weak self] in self?.frameTick() }
    }

    /// 录制中从菜单改了灵敏度 / 特效开关时调用
    func applyPointerSettings() {
        pointing.sensitivity = PointerSensitivity.value
        for o in [overlay] + others.map(\.overlay) {
            o?.isActive = PointerOverlay.enabled
            o?.applyColors()
        }
    }

    /// 必须在主线程执行：要关掉提示层窗口、停掉主线程上的定时器（不标注的话 async 函数会跑到后台线程，关窗口时崩溃）
    @MainActor
    func stop() async -> [InputEvent] {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        timer?.invalidate()
        timer = nil
        ticker?.stop()
        ticker = nil
        pointing.reset(final: true)   // 还在晃动、激光笔也亮够了的话，把这一次记下来
        for o in others { o.overlay?.close() }
        // 按住键时才记：录制结束时还按着的，记下到这一刻为止的那段（激光笔已经亮着，看到了就该截图）
        if let h = hold, h.holding, let s = h.holdStart { holdEnded(at: now(), start: s) }
        hold?.reset(); hold = nil
        overlay?.close()
        overlay = nil
        // 等后台的辅助功能读取完成（划选读不到时会重试，最多约 3.5 秒）
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            let finish = { if !done { done = true; c.resume() } }
            axGroup.notify(queue: .main, execute: finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: finish)
        }
        for i in events.indices {
            guard let id = events[i].id, let r = axResults[id] else { continue }
            events[i].selectedText = r.text
            events[i].element = r.element
            if r.stale { events[i].selectionStale = true }
        }
        return events.sorted { $0.t < $1.t }
    }

    // MARK: - 辅助功能

    /// 给事件分配序号，并在后台读取选中文字 / 界面元素
    private func assignID(_ ev: inout InputEvent) -> Int {
        nextID += 1
        ev.id = nextID
        return nextID
    }

    private func requestAX(id: Int, at p: CGPoint, selection: Bool, element: Bool, nearText: CGFloat = 0, pid: pid_t? = nil, delay: Double = 0) {
        guard AX.isTrusted else { return }
        let group = axGroup
        group.enter()
        // 选区要等目标 App 处理完鼠标松开后才更新（0.2 秒后读）。
        // Electron 的辅助功能树刚打开时约 2 秒内读不到内容：只有目标 App 正处在这段预热期时，
        // 划选读到空才在 1、2、3 秒时再试（拖窗口等本来就没有选中文字的操作不会白等）。
        let queue = axQueue
        // Claude 等 Electron / Chrome 内核的 App 刚松手时有时还给着上一次的选区：
        // 读到的和上一次划选一模一样，就隔 0.3 秒再读，最多再读 3 次；还是一样才标记为“旧选区”
        func attempt(_ delays: [Double], staleTries: Int, element el: String?) {
            queue.asyncAfter(deadline: .now() + delays[0]) { [weak self] in
                let text = selection ? AX.selectedText(at: p) : nil
                let el = el ?? (element ? AX.describeElement(at: p, nearText: nearText) : nil)
                if selection, (text ?? "").isEmpty, delays.count > 1, WebAXSession.shared.isWarming(pid) {
                    attempt(Array(delays.dropFirst()), staleTries: staleTries, element: el)
                    return
                }
                // 在差不多同一个地方又选了同样的字：是真的又选了一次，不算旧选区
                let last = self?.lastSelection
                let sameAsLast = selection && !(text ?? "").isEmpty && text == last?.text
                    && last.map { hypot($0.at.x - p.x, $0.at.y - p.y) > 40 } ?? false
                if sameAsLast, staleTries > 0 {
                    attempt([0.3], staleTries: staleTries - 1, element: el)
                    return
                }
                if selection, let t = text, !t.isEmpty { self?.lastSelection = (t, p) }
                DispatchQueue.main.async {
                    self?.axResults[id] = (text, el, sameAsLast)
                    self?.notifyPill(id)
                    group.leave()
                }
            }
        }
        attempt(selection ? [0.2, 0.8, 1.0, 1.0] : [delay], staleTries: 3, element: nil)
    }

    private func enableWeb(_ pid: pid_t) { WebAXSession.shared.enable(pid) }

    private func onScreenPIDs() -> Set<pid_t> { Set(Windows.onScreen().map(\.pid)) }

    // MARK: - 处理

    private func now() -> Double { CACurrentMediaTime() - t0 }

    private func currentLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func norm(_ p: CGPoint) -> (Double, Double) {
        (Double((p.x - bounds.minX) / bounds.width), Double((p.y - bounds.minY) / bounds.height))
    }

    private func onScreen(_ p: CGPoint) -> Bool { bounds.contains(p) }

    /// p 在哪块别的屏幕上（others 的下标）；在录屏的那块、或者哪块都不在时为 nil
    private func other(at p: CGPoint) -> Int? { onScreen(p) ? nil : others.firstIndex { $0.screen.bounds.contains(p) } }
    /// 在某一块屏幕上（录屏的那块或者别的）
    private func anyScreen(_ p: CGPoint) -> Bool { onScreen(p) || other(at: p) != nil }
    /// 某块屏幕的提示层（k = nil：录屏的那块）
    private func overlay(_ k: Int?) -> PointerOverlay? { k.map { others[$0].overlay } ?? overlay }
    /// 相对某块屏幕的 0~1 坐标（k = nil：录屏的那块）
    private func norm(_ p: CGPoint, in k: Int?) -> (Double, Double) {
        let b = k.map { others[$0].screen.bounds } ?? bounds
        return (Double((p.x - b.minX) / b.width), Double((p.y - b.minY) / b.height))
    }
    /// 事件做在别的屏幕上：记下是哪块（名字、截图尺寸）
    private func tag(_ ev: inout InputEvent, _ k: Int?) {
        guard let k else { return }
        ev.screen = others[k].screen.name
        ev.screenSize = [Double(others[k].screen.pixelSize.width), Double(others[k].screen.pixelSize.height)]
    }

    private func leftDragged(_ p: CGPoint, _ t: Double) {
        guard mouseIsDown, !ignorePress else { return }
        if !isDragging, hypot(p.x - downPoint.x, p.y - downPoint.y) > dragThreshold {
            isDragging = true
            overlay(downScreen)?.dragBegan(at: downPoint)
        }
        if isDragging { overlay(downScreen)?.dragMoved(to: p) }
        if t - lastDragSampleT >= 0.05 {
            let (x, y) = norm(p, in: downScreen)
            dragPath.append([t, x, y])
            lastDragSampleT = t
        }
    }

    private func leftUp(_ p: CGPoint, _ t: Double) {
        guard mouseIsDown else { return }
        mouseIsDown = false
        ownWindowPress = false
        if ignorePress {   // 按住键时才记、按下时没按住：这次点击、划选不记
            ignorePress = false
            isDragging = false
            overlay(downScreen)?.dragCancelled()
            return
        }
        if isDragging {
            // 坐标、截图都按按下时那块屏幕算（拖到别的屏幕上的那段照样记在轨迹里，坐标会超出 0~1）
            let (x, y) = norm(downPoint, in: downScreen), (ex, ey) = norm(p, in: downScreen)
            dragPath.append([t, ex, ey])
            var ev = InputEvent(kind: .drag, t: downT, x: x, y: y, button: "left")
            ev.endT = t; ev.endX = ex; ev.endY = ey; ev.path = dragPath
            tag(&ev, downScreen)
            let pid = fillWindowInfo(&ev, at: downPoint)
            if anyScreen(downPoint) {
                let id = assignID(&ev)
                events.append(ev)
                notifyPill(id)
                requestAX(id: id, at: p, selection: true, element: false, pid: pid)
                overlay(downScreen)?.dragEnded(at: p)
                // 别的屏幕上的划选：松手后 0.15 秒（看得到选中的高亮，和 PostProcessor.captureTime 一样）单独截一张
                if let k = downScreen { screenShots?.capture(ScreenShots.name(ev), screen: others[k].screen, delay: 0.15) }
            } else {
                overlay(downScreen)?.dragCancelled()
            }
        } else {
            overlay(downScreen)?.dragCancelled()
            addClick(at: downPoint, t: downT, button: downControl ? "right" : "left", count: downClickCount)
        }
        isDragging = false
    }

    private func handle(_ e: NSEvent) {
        let p = e.cgEvent?.location ?? currentLocation()
        let t = now()
        switch e.type {
        case .flagsChanged:
            hold?.flagsChanged(raw: e.modifierFlags.rawValue, t: t)
            return
        case .keyDown:
            hold?.keyDown(keyCode: e.keyCode, t: t)
            return
        case .leftMouseDown:
            mouseIsDown = true
            downT = t; downPoint = p; downButton = "left"; downClickCount = e.clickCount
            ignorePress = !Self.recordsPress(mode: mode, holding: hold?.holding ?? false)
            downControl = e.modifierFlags.contains(.control)
            downScreen = other(at: p)
            if onScreen(p), !ignorePress { onPress?(t) }
            // 别的屏幕：按下这一刻单独截一张（点击要按下时的样子；成了拖拽就不用它，松手后另截）
            if !ignorePress, let k = downScreen { screenShots?.capture(ScreenShots.name(kind: "press", t: t), screen: others[k].screen) }
            isDragging = false
            let (x, y) = norm(p, in: downScreen)
            dragPath = [[t, x, y]]
            lastDragSampleT = t
        case .leftMouseDragged:
            leftDragged(p, t)
        case .leftMouseUp:
            leftUp(p, t)
        case .rightMouseDown:
            if Self.recordsPress(mode: mode, holding: hold?.holding ?? false) {
                if let k = other(at: p) { screenShots?.capture(ScreenShots.name(kind: "press", t: t), screen: others[k].screen) }
                addClick(at: p, t: t, button: "right", count: e.clickCount)
            }
        case .otherMouseDown:
            // 选作“按住说话”的鼠标键（MouseTalkKey）是在控制录制，不是在点屏幕上的东西：不记成点击
            // （平时它在拦截里就被接走了，这里收不到；没拦截上时兜个底）
            if MouseTalkKey.isTalkButton(e.buttonNumber) { return }
            if Self.recordsPress(mode: mode, holding: hold?.holding ?? false) {
                if let k = other(at: p) { screenShots?.capture(ScreenShots.name(kind: "press", t: t), screen: others[k].screen) }
                addClick(at: p, t: t, button: "middle", count: e.clickCount)
            }
        case .scrollWheel:
            // 滚动不记成操作、不截图（录制时屏幕上没有提示的动作不该被截进来）；
            // 下面照样结束正在进行的晃动指示（激光笔接着亮完）
            break
        default:
            break
        }
        // 任何按键 / 滚动都结束正在进行的晃动指示；按下鼠标时激光笔马上熄掉（滚动时接着亮完 minShown）
        if e.type != .leftMouseDragged { pointing.reset(final: e.type != .scrollWheel) }
    }

    /// 这次按下鼠标记不记：按住键时才记的模式下，只有按住时点、划选才记（自动、关：照记）
    static func recordsPress(mode: PointerMode, holding: Bool) -> Bool { mode != .hold || holding }

    private func addClick(at p: CGPoint, t: Double, button: String, count: Int) {
        guard anyScreen(p) else { return }
        let k = other(at: p)
        overlay(k)?.click(at: p)
        let (x, y) = norm(p, in: k)
        let screenName = k.map { others[$0].screen.name }
        // 双击/三击：替换前一次同位置的点击，避免重复
        // 中间可能夹着每 0.1 秒记一次的光标移动，要找上一个非移动的事件
        if count > 1, let i = events.lastIndex(where: { $0.kind != .move }), events[i].kind == .click, events[i].button == button,
           events[i].screen == screenName, t - events[i].t < 1.0, abs(events[i].x - x) < 0.01, abs(events[i].y - y) < 0.01 {
            events.remove(at: i)
        }
        var ev = InputEvent(kind: .click, t: t, x: x, y: y, button: button, clickCount: count)
        tag(&ev, k)
        let pid = fillWindowInfo(&ev, at: p)
        let id = assignID(&ev)
        events.append(ev)
        notifyPill(id)
        // 双击/三击会选中词/行，读出选中的原文
        requestAX(id: id, at: p, selection: count > 1 && button == "left", element: true, pid: pid)
    }

    /// 10Hz：记录轨迹
    private func tick() {
        let p = currentLocation()
        let t = now()
        // 在 Say Here 自己的窗口里按下的：监听收不到拖动和松开，这里按光标位置补
        if ownWindowPress, mouseIsDown {
            leftDragged(p, t)   // 先按当前位置补一段拖动（很快的拖动可能在两次 tick 之间就结束了）
            if NSEvent.pressedMouseButtons & 1 == 0 { leftUp(p, t) }
        }
        if onScreen(p) {
            let (x, y) = norm(p)
            // 没动就不重复记录
            if lastMove == nil || abs(lastMove!.x - x) >= 0.0005 || abs(lastMove!.y - y) >= 0.0005 {
                events.append(InputEvent(kind: .move, t: t, x: x, y: y))
                lastMove = (x, y)
            }
        }
    }

    /// 每帧（跟屏幕刷新率）：检测晃动指示，画激光笔
    private func frameTick() {
        let t = now()
        let p = currentLocation()
        // 按住鼠标时（拖拽、划选）不算晃动；光标在没录的屏幕上时也不提示（提示了却不会截图）。
        // 从别的屏幕回到这块屏幕时从头判断，甩过来冲过头修正的那几下不算（PointingTracker.Approach）
        // 光标在哪块屏幕上（-1：录屏的那块；nil：哪块都不在）。每块屏幕都显示激光笔；换了屏幕，晃动检测从头来
        // （从一块屏幕甩到另一块，甩过去修正的那几下不算，见 PointingTracker.Approach）
        let k = other(at: p)
        let key: Int? = onScreen(p) ? -1 : k
        let changed = lastScreenKey != nil && key != lastScreenKey
        lastScreenKey = key
        var active = false
        switch mode {
        case .auto:
            if mouseIsDown { pointing.reset(final: true) }
            pointing.step(p, t: t, onDisplay: key != nil && !changed)
            // 激光笔只按 laserOn 画：“指向”也只从它亮过的那次指示里记（PointingTracker.laserOn），看到激光笔就会截图，没看到就不会。
            // 关掉了“显示激光笔”时照样判断、照样记（设置里写着“关掉也照样记录”），只是不画
            active = pointing.laserOn
        case .hold:
            // 按住键：激光笔马上亮，不用晃；按住期间光标走过的都记下（松手时记成一条指向，见 holdEnded）
            hold?.tick(t: t)
            let on = hold?.holding ?? false
            if on { holdSamples.append((t, p)) }
            active = on && key != nil
        case .off:
            break
        }
        overlay?.updateLaser(cursor: p, active: active && key == -1, now: t)
        for (i, o) in others.enumerated() { o.overlay?.updateLaser(cursor: p, active: active && key == i, now: t) }
        // 激光笔在别的屏幕上亮着：每 0.2 秒截一张备用，指完用结束时刻之前最近的那张（ScreenShots）
        if active, let k, key == k, t - lastLitShot >= 0.2 {
            lastLitShot = t
            screenShots?.captureLit(screen: others[k].screen, t: t)
        }
    }

    /// 按住键时才记：松手了，按住期间的轨迹记成一条指向（光标不在被录的屏幕上的不记）
    private func holdEnded(at t: Double, start: Double? = nil) {
        let samples = holdSamples
        holdSamples = []
        guard let s0 = start ?? samples.first?.t, let g = HoldPointer.gesture(samples, start: s0, end: t) else { return }
        addPoint(g)
    }

    /// 一次晃动指示结束（只有激光笔亮过的才会到这里）：记成“指向”事件，start 是激光笔亮起的时刻，end（截图的时刻）时还亮着；
    /// 截图里画出激光笔的轨迹
    /// 画的是箭头时，位置（截图中心、读界面元素的地方）用箭尖，不用轨迹中心
    private func addPoint(_ g: PointingTracker.Gesture) {
        let center = anyScreen(g.at) ? g.at : g.center
        guard anyScreen(center) else { return }
        let k = other(at: center)
        let (x, y) = norm(center, in: k)
        var ev = InputEvent(kind: .point, t: g.start, x: x, y: y)
        ev.endT = g.end
        ev.shape = g.shape?.rawValue
        ev.path = g.path.map { p in
            let (px, py) = norm(CGPoint(x: p[1], y: p[2]), in: k)
            return [p[0], px, py]
        }
        tag(&ev, k)
        // 别的屏幕上指的：用激光笔亮着时截的、结束时刻之前最近的那张；没有的话现在补截一张
        if let k, let shots = screenShots, !shots.adoptLit(ScreenShots.name(ev), screen: others[k].screen, end: g.end) {
            shots.capture(ScreenShots.name(ev), screen: others[k].screen)
        }
        let pid = fillWindowInfo(&ev, at: center)
        let id = assignID(&ev)
        events.append(ev)
        notifyPill(id)
        requestAX(id: id, at: center, selection: false, element: true, nearText: 60, pid: pid)   // 指在两行字中间也算指着那段字
    }

    /// 录制中胶囊上记下的操作（相机 + 数、上方一句）：记下了操作、读出了它的名字 / 选中的字时告诉胶囊（只在主线程上调）。
    /// 只传最近记下的（见 recentActions）：更早的已经定了（胶囊那边记着数），录制再长每次也只看几个事件——
    /// 不能每次把整段录制（10Hz 的光标移动，一小时几万条）过一遍，激光笔是每帧画的
    /// id：刚记下 / 刚读出名字的那个操作
    private func notifyPill(_ id: Int) {
        let touched = events.last { $0.id == id }?.t   // 从后往前找，刚记下的就在末尾附近
        let r = Self.recentActions(events, ax: axResults, now: now(), pressedAt: mouseIsDown ? downT : nil, touched: touched,
                                   axTrusted: AX.isTrusted)
        let display = bounds
        MainActor.assumeIsolated { PillController.shared.captured(r.events, since: r.since, display: display) }
    }

    /// 最近记下的操作（不含移动），带上辅助功能读到的名字、选中的字；since：比它早的都定下来了。
    /// 列不列（importantEvents）只看开始之后 5 秒内开始的点击 / 划选，所以从“还可能改变前面的”那一刻往前留 PillController.captureWindow 秒：
    /// 正按着鼠标（划选还没松手）从按下的时刻、还在读选中的字 / 名字的从那个操作开始的时刻、最新记下的从它开始的时刻、
    /// 这次刚记下 / 刚读出的（touched：它读出来的字可能让前面的不列）从它开始的时刻算起。
    /// 从后往前取，碰到早于 since 的光标移动就停（移动是实时记的，它前面的都是更早记下的；按住很久才松手的点击开始得早也算在里面）
    static func recentActions(_ events: [InputEvent], ax: [Int: (text: String?, element: String?, stale: Bool)], now: Double,
                              pressedAt: Double?, touched: Double? = nil, axTrusted: Bool) -> (events: [InputEvent], since: Double) {
        var anchor = min(now, pressedAt ?? now, touched ?? now)
        if let newest = events.last(where: { $0.kind != .move }) { anchor = min(anchor, newest.t) }
        var out: [InputEvent] = []
        var since = anchor - PillController.captureWindow
        for _ in 0..<4 {
            since = anchor - PillController.captureWindow
            out = []
            for e in events.reversed() {
                if e.kind == .move { if e.t < since { break } else { continue } }
                var a = e
                if let id = a.id, let r = ax[id] { a.selectedText = r.text; a.element = r.element }
                out.append(a)
            }
            out.reverse()
            // 还没读完辅助功能的（读出来的字可能让前面的单击不列）：从它开始的时刻再往前留
            let waiting = axTrusted ? out.filter { $0.id.map { ax[$0] == nil } ?? false }.map(\.t).min() : nil
            guard let w = waiting, w < anchor else { return (out, since) }
            anchor = w
        }
        // 往前推满了几次还有没读完的：返回取 out 时实际用的 since（更早的那一段没取，不能让胶囊以为它们被拿掉了）
        return (out, since)
    }

    /// 进程号 → bundle id（同一次录制里记住，不每次都问）
    private var bundles: [pid_t: String] = [:]
    private func bundleID(_ pid: pid_t) -> String? {
        if let b = bundles[pid] { return b }
        guard let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        bundles[pid] = b
        return b
    }

    /// 取光标下最上层窗口的 App 名与窗口标题（标题需要“屏幕录制”权限，本来就有）。
    @discardableResult
    private func fillWindowInfo(_ ev: inout InputEvent, at p: CGPoint) -> pid_t? {
        // 不跳过 Say Here 自己：提示层不是普通窗口（layer 0），本来就不在列表里；主窗口、设置向导要算上
        guard let w = Windows.topmost(at: p) else { return nil }
        ev.app = w.app
        ev.bundle = bundleID(w.pid)
        ev.window = w.title
        ev.windowID = w.id
        if AX.isTrusted { enableWeb(w.pid) }   // 录制中新出现的 App（只用 AXManualAccessibility，同上）
        return w.pid
    }
}
