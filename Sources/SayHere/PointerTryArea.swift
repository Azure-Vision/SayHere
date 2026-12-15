import AppKit
import SwiftUI

/// 设置 → 鼠标指示里的试验区：“在这里晃一晃试试”。
/// 用和录制时同一套检测（PointingTracker，按滑块当前的灵敏度，拖动滑块马上生效）逐帧判断，
/// 画出和录制时一样的激光光迹（PointerOverlay.trailShape）；判定为“在指”时亮起、显示“认出来了”。
/// 按住鼠标时不算（和录制时一样），并提示“不用按住，晃一晃就行”（测试用户习惯按住鼠标拖着画）。不录制、不截图、不上报。
/// 设置向导“怎么用”那一步也用它（practice）：里面放一段可以划选的文字和一个按钮，晃一晃、点一下、划选都能练，
/// 点击处画出和录制时一样的点击圈；这时按住鼠标是在点、在划选，不提示“不用按住”。
@MainActor
final class PointerTryModel {
    let tracker = PointingTracker()
    /// 光标在试验区里的位置（试验区自己的坐标，单位 pt）；不在区域里时为 nil
    var cursor: CGPoint?
    private(set) var recognizedAt = -Double.infinity   // 最近一次亮着的时间
    private(set) var count = 0                          // 认出了几次
    private(set) var pressedAt = -Double.infinity       // 最近一次在试验区里按着鼠标的时间
    /// 最近的点击（试验区坐标、时间）：画点击圈，0.7 秒后消失
    private(set) var clicks: [(p: CGPoint, t: Double)] = []
    private(set) var lastClickAt = -Double.infinity     // 最近一次点击（右上角提示“认出来了：点击”）
    private var press: (screen: CGPoint, local: CGPoint, t: Double)?
    var onPoint: (() -> Void)?
    /// 认出点了一下；参数是系统给这一下的连击数（双击 2、三击 3；和录制时 InputEvent.clickCount 一样，只有练习时监听得到，否则是 1）
    var onClick: ((Int) -> Void)?
    /// 这次按下的连击数（练习时的按下监听记下的）
    private var pressClickCount = 1
    /// 练习时按住鼠标拖动（在试验区里按下的才算）：拖了 pressedWiggleDistance 以上调一次（wiggle false）；其中来回转向了
    /// pressedWiggleReversals 次以上（来回晃、绕圈）再调一次（wiggle true）。设置向导“边说边指”用它提示“不用按住鼠标”。
    /// pressStart：这次按下的时刻（Date().timeIntervalSinceReferenceDate），外面拿来看这次按住有没有划选出文字（划选是对的，不提示）。
    /// 按着的时候本来就不算在指（tracker 一按下就熄掉）
    var onPressedDrag: ((_ wiggle: Bool, _ pressStart: Double) -> Void)?
    static let pressedWiggleDistance: CGFloat = 120
    static let pressedWiggleReversals = 3
    static let reversalStep: CGFloat = 6   // 朝反方向走够这么多才算转了一次向（手抖不算）
    private var dragInside = false
    private var dragPath: CGFloat = 0
    private var pressStart = 0.0
    private var longNotified = false, wiggleNotified = false
    private var dirX: CGFloat = 0, dirY: CGFloat = 0, runX: CGFloat = 0, runY: CGFloat = 0
    private(set) var reversals = 0
    private var wasActive = false
    private var monitor: Any?
    private var trail: [(t: Double, p: CGPoint)] = []
    private var presence = 0.0
    private var speed = 0.0
    private var lastCursor: CGPoint?
    private var lastNow: Double?
    private let trailLife = 0.25             // 和录制时的激光笔一样：最多保留 0.25 秒、240pt
    private let trailMaxLength: CGFloat = 240

    init() {
        tracker.onGesture = { [weak self] _, _, _, _ in self?.count += 1 }
    }

    // 按住键时才记（设置里选了这个模式时的试验区）：按住那个键激光笔马上亮，松手算一次，认出勾、叉、箭头就写出来
    private var hold: HoldKeyDetector?
    private var keyMonitor: Any?
    private var holdPath: [(t: Double, p: CGPoint)] = []
    /// 最近一次按住画出来的形状（右上角“认出来了”后面写上）
    private(set) var lastShape: GestureShape?

    func startHold() {
        guard hold == nil else { return }
        let h = HoldKeyDetector()
        h.onStart = { [weak self] _ in self?.holdPath = []; self?.lastShape = nil }
        h.onEnd = { [weak self] t in
            guard let self else { return }
            let g = HoldPointer.gesture(self.holdPath, start: self.holdPath.first?.t ?? t, end: t)
            self.holdPath = []
            self.lastShape = g?.shape
            self.count += 1
        }
        h.onCancel = { [weak self] _ in self?.holdPath = [] }
        hold = h
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] e in
            MainActor.assumeIsolated {
                let t = CACurrentMediaTime()
                if e.type == .flagsChanged { self?.hold?.flagsChanged(raw: e.modifierFlags.rawValue, t: t) } else { self?.hold?.keyDown(keyCode: e.keyCode, t: t) }
            }
            return e
        }
    }

    func stopHold() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        hold = nil
    }

    /// 每帧调用一次
    func frame(now: Double) {
        let dt = lastNow.map { min(0.1, max(0, now - $0)) } ?? 0
        lastNow = now
        guard let p = cursor else { return }
        // 点击：按下到松开没怎么动（5pt 内）、不到 0.8 秒。按下的位置用屏幕坐标比，拖动时悬停位置不一定跟着更新
        let down = NSEvent.pressedMouseButtons & 1 != 0
        if down, press == nil { press = (NSEvent.mouseLocation, p, now) }
        if !down, let pr = press {
            press = nil
            let m = NSEvent.mouseLocation
            if hypot(m.x - pr.screen.x, m.y - pr.screen.y) < 5, now - pr.t < 0.8 {
                clicks.append((pr.local, now))
                lastClickAt = now
                if let f = onClick { let n = pressClickCount; notify { f(n) } }
                pressClickCount = 1
            }
        }
        clicks.removeAll { now - $0.t > 0.7 }
        let active: Bool
        if let hold {
            // 按住键时才记：和录制时一样，按够 0.2 秒激光笔就亮，不用晃
            let mono = CACurrentMediaTime()
            hold.tick(t: mono)
            active = hold.holding
            if active { holdPath.append((mono, p)) }
        } else {
            tracker.sensitivity = PointerSensitivity.value
            if NSEvent.pressedMouseButtons != 0 { tracker.reset(final: true); pressedAt = now }   // 按着鼠标（点击、拖拽）不算在指，激光笔马上熄掉
            tracker.step(p, t: CACurrentMediaTime())   // 检测用单调时钟：now 是画面的墙上时间，系统改时间时会往回跳
            active = tracker.laserOn   // 和录制时一样：亮起后至少亮 0.4 秒，认出的次数也只算亮过的
        }
        if active { recognizedAt = now }
        // 光迹一亮就算“晃过了”（以前等整次指向结束才算，光迹出来了勾却常常打不上）
        if active, !wasActive { notify(onPoint) }
        wasActive = active
        // 下面和 PointerOverlay.updateLaser 一样：亮起 0.05 秒、熄灭 0.15 秒，动得快时略亮
        if let lc = lastCursor, dt > 0 {
            speed += (Double(hypot(p.x - lc.x, p.y - lc.y)) / dt - speed) * (1 - exp(-dt / 0.25))
        }
        lastCursor = p
        presence += ((active ? 1 : 0) - presence) * (dt > 0 ? 1 - exp(-dt / (active ? 0.05 : 0.15)) : 1)
        if !active, presence < 0.01 { presence = 0 }
        if presence > 0.02 { trail.append((now, p)) } else { trail = [] }
        while trail.count > 2, now - trail[1].t > trailLife { trail.removeFirst() }
    }

    /// frame() 是在画面刷新的过程中调用的，这时直接改界面状态会被 SwiftUI 丢掉（勾打不上）：等这一帧画完再通知
    private func notify(_ f: (() -> Void)?) {
        guard let f else { return }
        DispatchQueue.main.async(execute: f)
    }

    /// 练习时监听鼠标按下：点在文字、按钮上时，系统在按住的这段时间里不刷新画面，只靠逐帧检查会漏掉快速的点击。
    /// 也数按住拖了多远（拖的时候悬停位置不更新，逐帧也数不到）：在试验区里按下、拖够了、来回晃了就告诉外面（onPressedDrag）
    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch e.type {
                case .leftMouseDown:
                    if let p = self.cursor { self.press = (NSEvent.mouseLocation, p, Date().timeIntervalSinceReferenceDate) }
                    self.pressClickCount = max(1, e.clickCount)
                    self.startPress(inside: self.cursor != nil)
                case .leftMouseDragged:
                    self.pressedDrag(dx: e.deltaX, dy: e.deltaY)
                default:
                    self.dragInside = false
                }
            }
            return e
        }
    }

    private func startPress(inside: Bool) {
        dragInside = inside
        dragPath = 0
        pressStart = Date().timeIntervalSinceReferenceDate
        longNotified = false; wiggleNotified = false
        dirX = 0; dirY = 0; runX = 0; runY = 0; reversals = 0
    }

    /// 按住鼠标拖动了一段（在试验区里按下的才算）：拖够了调一次，来回晃（转向够次数）了再调一次
    func pressedDrag(dx: CGFloat, dy: CGFloat) {
        guard dragInside else { return }
        dragPath += hypot(dx, dy)
        Self.turn(dx, &dirX, &runX, &reversals)
        Self.turn(dy, &dirY, &runY, &reversals)
        guard dragPath >= Self.pressedWiggleDistance else { return }
        let start = pressStart
        if !longNotified {
            longNotified = true
            notify { [weak self] in self?.onPressedDrag?(false, start) }
        }
        if reversals >= Self.pressedWiggleReversals, !wiggleNotified {
            wiggleNotified = true
            notify { [weak self] in self?.onPressedDrag?(true, start) }
        }
    }

    /// 一个方向上转向了没有：朝反方向累计走够 reversalStep 才算一次（中途又转回来就不算）
    private static func turn(_ d: CGFloat, _ dir: inout CGFloat, _ run: inout CGFloat, _ count: inout Int) {
        guard d != 0 else { return }
        let s: CGFloat = d > 0 ? 1 : -1
        if dir == 0 { dir = s; return }
        if s == dir { run = 0; return }
        run += abs(d)
        if run >= reversalStep { count += 1; dir = s; run = 0 }
    }

    /// 测试用：当作在试验区里按下了鼠标
    func pressedDownInsideForTesting() { startPress(inside: true) }

    func stopMonitoring() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }

    func leave() {
        cursor = nil
        tracker.reset(hard: true)
        trail = []
        presence = 0
        lastCursor = nil
    }

    var opacity: Double { presence * (0.6 + 0.3 * PointingTracker.smoothstep(150, 1500, speed)) }

    /// 光迹上的点和粗细权重（越新越粗），和录制时的算法相同
    func weights(now: Double) -> [(CGPoint, Double)] {
        var out: [(CGPoint, Double)] = []
        var s: CGFloat = 0
        var prev: CGPoint?
        for q in trail.reversed() {
            if let pr = prev { s += hypot(q.p.x - pr.x, q.p.y - pr.y) }
            let w = 1 - max((now - q.t) / trailLife, Double(s / trailMaxLength))
            if w <= 0 {
                if let pr = prev, let lw = out.last?.1, lw - w > 1e-9 {
                    let f = CGFloat(lw / (lw - w))
                    out.append((CGPoint(x: pr.x + (q.p.x - pr.x) * f, y: pr.y + (q.p.y - pr.y) * f), 0))
                }
                break
            }
            out.append((q.p, w))
            prev = q.p
        }
        return out.reversed()
    }
}

struct PointerTryArea<Content: View>: View {
    var height: CGFloat
    var hint: String
    /// 设置向导里练习：区域里放 content（可以划选的文字、可以点的按钮），不显示中间的提示语、不提示“不用按住”
    var practice: Bool
    /// 画浅浅的点阵（看得出是一块可以晃的区域）：平时就画；练习时只在“晃一晃”那一样画（里面没别的东西）
    var dots: Bool
    var onPoint: (() -> Void)?
    var onClick: ((Int) -> Void)?
    var onPressedDrag: ((_ wiggle: Bool, _ pressStart: Double) -> Void)?
    /// 外面认出来的动作（练习时的划选）：和晃动、点击用同一个右上角提示。t 用 Date().timeIntervalSinceReferenceDate
    var note: (text: String, t: Double)?
    var content: Content
    @State private var model = PointerTryModel()
    @State private var hovering = false

    init(height: CGFloat = 190, hint: String = L.t("main.ptr.tryHint"), practice: Bool = false, dots: Bool? = nil,
         onPoint: (() -> Void)? = nil, onClick: ((Int) -> Void)? = nil, onPressedDrag: ((_ wiggle: Bool, _ pressStart: Double) -> Void)? = nil,
         note: (text: String, t: Double)? = nil, @ViewBuilder content: () -> Content) {
        self.height = height; self.hint = hint; self.practice = practice; self.dots = dots ?? !practice
        self.onPoint = onPoint; self.onClick = onClick; self.onPressedDrag = onPressedDrag; self.note = note; self.content = content()
    }

    var body: some View {
        TimelineView(.animation(paused: !hovering)) { tl in
            let now = tl.date.timeIntervalSinceReferenceDate
            let _ = model.frame(now: now)
            // 三种动作（晃动、点击、划选）都用右上角同一个提示，显示最近的那一个
            let noteT = note?.t ?? -.infinity
            let latest = max(model.recognizedAt, model.lastClickAt, noteT)
            let label = latest == noteT ? (note?.text ?? "")
                : latest == model.lastClickAt ? L.t("main.ptr.tryClicked")
                : model.lastShape.map { L.t("main.ptr.tryRecognized") + " · " + L.t("act." + $0.rawValue + "Plain") } ?? L.t("main.ptr.tryRecognized")
            let lit = now - latest < (latest == model.recognizedAt ? 0.9 : 1.6)
            Canvas { ctx, _ in
                // 点击圈：和录制时的点击标记一样的颜色，0.7 秒里放大、变淡
                for c in model.clicks {
                    let a = min(1, (now - c.t) / 0.7)
                    let r = 9 + 13 * a
                    ctx.stroke(Path(ellipseIn: CGRect(x: c.p.x - r, y: c.p.y - r, width: r * 2, height: r * 2)),
                               with: .color(Color(nsColor: PointerOverlay.mark).opacity(1 - a)), lineWidth: 3)
                }
                guard model.opacity > 0.01, let shape = PointerOverlay.trailShape(model.weights(now: now)) else { return }
                let c = PointerColor.current
                ctx.opacity = model.opacity
                ctx.fill(Path(shape.glow), with: .color(Color(nsColor: c.color.withAlphaComponent(0.13))))
                ctx.fill(Path(shape.outer), with: .color(Color(nsColor: c.color)))
                ctx.fill(Path(shape.inner), with: .color(Color(nsColor: c.core)))
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 6) {
                    IconView(icon: .check, size: 9, color: .white, weight: 1.6)
                        .frame(width: 16, height: 16).background(Circle().fill(Color(nsColor: PointerColor.current.color)))
                    Text(label).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                }
                .fixedSize()   // 按文字实际长度，不撑成一长条；太长时文字在 220 处截断
                .font(.system(size: 12.5, weight: .semibold))
                .padding(.horizontal, 10).frame(height: 28)
                .background(Capsule().fill(MP.card))
                .overlay(Capsule().strokeBorder(MP.line, lineWidth: 1))
                .padding(12)
                .opacity(lit ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: lit)
            }
            .overlay(alignment: .bottom) {
                // 按着鼠标拖：提示不用按
                Text(L.t("main.ptr.tryPressed"))
                    .font(.system(size: 12, weight: .medium)).multilineTextAlignment(.center)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(MP.card))
                    .overlay(Capsule().strokeBorder(MP.line, lineWidth: 1))
                    .padding(12)
                    .opacity(!practice && now - model.pressedAt < 2.5 ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: now - model.pressedAt < 2.5)
            }
            .overlay(alignment: .bottomLeading) {
                if !practice, model.count > 0, now - model.pressedAt >= 2.5 {
                    Text(L.t("main.ptr.tryCount", model.count)).font(.system(size: 11.5)).foregroundStyle(MP.muted).padding(12)
                }
            }
        }
        .allowsHitTesting(false)   // 光迹、提示都不挡住下面的文字和按钮（练习时要能点、能划选）
        .frame(height: height)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.panel)
                if dots {
                    // 浅浅的点阵，看得出是一块可以“玩”的区域（练习时里面有内容就不画）
                    Canvas { ctx, size in
                        let step: CGFloat = 18
                        var y = step / 2
                        while y < size.height {
                            var x = step / 2
                            while x < size.width {
                                ctx.fill(Path(ellipseIn: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)), with: .color(MP.line))
                                x += step
                            }
                            y += step
                        }
                    }
                }
                content   // 练习用的文字、按钮：在最上面，能点、能划选
                if !hovering, !practice {
                    VStack(spacing: 6) {
                        IconView(icon: .pointer, size: 24, color: MP.faint)
                        Text(hint).font(.system(size: 13)).foregroundStyle(MP.muted).multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 24)
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(hovering ? MP.faint : MP.line, style: StrokeStyle(lineWidth: 1, dash: hovering ? [] : [5, 4])))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let p):
                model.cursor = p
                if !hovering { hovering = true }
            case .ended:
                model.leave()
                hovering = false
            }
        }
        .accessibilityLabel(hint)
        .onAppear {
            model.onPoint = onPoint; model.onClick = onClick; model.onPressedDrag = onPressedDrag
            if practice { model.startMonitoring() }
            if !practice, PointerMode.current == .hold { model.startHold() }
        }
        .onDisappear { model.stopMonitoring(); model.stopHold() }
    }
}

extension PointerTryArea where Content == EmptyView {
    init(height: CGFloat = 190, hint: String = L.t("main.ptr.tryHint")) {
        self.init(height: height, hint: hint) { EmptyView() }
    }
}
