import AppKit
import QuartzCore

/// 激光笔和标记可选的颜色
enum PointerColor: String, CaseIterable {
    case red, orange, yellow, green, blue, purple, pink

    static var current: PointerColor {
        get { UserDefaults.standard.string(forKey: "pointerColor").flatMap(PointerColor.init(rawValue:)) ?? .red }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pointerColor") }
    }

    var color: NSColor {
        switch self {
        case .red: return NSColor(srgbRed: 1.0, green: 0.17, blue: 0.25, alpha: 1)
        case .orange: return NSColor(srgbRed: 1.0, green: 0.5, blue: 0.05, alpha: 1)
        case .yellow: return NSColor(srgbRed: 1.0, green: 0.78, blue: 0.0, alpha: 1)
        case .green: return NSColor(srgbRed: 0.12, green: 0.78, blue: 0.36, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.1, green: 0.5, blue: 1.0, alpha: 1)
        case .purple: return NSColor(srgbRed: 0.6, green: 0.32, blue: 1.0, alpha: 1)
        case .pink: return NSColor(srgbRed: 1.0, green: 0.27, blue: 0.66, alpha: 1)
        }
    }

    /// 光迹中间的芯：同色、偏白
    var core: NSColor { color.blended(withFraction: 0.78, of: .white) ?? .white }

    var name: String { L.t("color." + rawValue) }

    /// 菜单里的小色块
    var swatch: NSImage {
        let c = color
        let img = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            c.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        return img
    }
}

/// 晃动指示的灵敏度。滑杆上是 0（最不灵敏，要用力来回晃）~ 1（最灵敏），默认在正中间 0.5。
/// 滑杆的 0~1 对应内部强度 0~1.5：2026-11 把上限往灵敏的一头加长了一截（用户反馈原来的最大值都还嫌不够灵敏），
/// 原来的最大值在现在滑杆的 2/3 处；默认从原来的 0.5 调到 0.75（滑杆正中）。
/// 各项阈值在四个参考点（强度 0 / 0.5 / 1 / 1.5）之间线性插值。
enum PointerSensitivity {
    static let maxStrength = 1.5
    static let defaultValue = 0.5

    /// 滑杆上的值 0~1
    static var value: Double {
        get {
            let d = UserDefaults.standard
            if let v = d.object(forKey: "pointerSensitivity2") as? Double { return min(1, max(0, v)) }
            // 旧版本存的（强度 0~1）：换算到新滑杆上，用户调好的手感不变
            if let v = d.object(forKey: "pointerSensitivity") as? Double { return min(1, max(0, v)) / maxStrength }
            switch d.string(forKey: "pointerSensitivity") {   // 更早的版本存的是三档
            case "low": return 0
            case "medium": return 0.5 / maxStrength
            case "high": return 1 / maxStrength
            default: return defaultValue
            }
        }
        set { UserDefaults.standard.set(min(1, max(0, newValue)), forKey: "pointerSensitivity2") }
    }

    /// 滑杆值 → 内部强度 0~1.5
    static func strength(_ v: Double) -> Double { min(1, max(0, v)) * maxStrength }

    /// 给人看的档位名
    static func label(_ v: Double) -> String {
        switch v {
        case ..<0.2: return L.t("sensitivity.l0")
        case ..<0.4: return L.t("sensitivity.l1")
        case ..<0.6: return L.t("sensitivity.l2")
        case ..<0.8: return L.t("sensitivity.l3")
        default: return L.t("sensitivity.l4")
        }
    }

    struct Params {
        var activity: ClosedRange<Double>    // 1.2 秒内走的路程（pt）：从开始有反应到满
        var passes: ClosedRange<Double>      // 路程 ÷ 轨迹范围：在同一块地方来回经过几遍（直线移动 = 1）；范围大时靠这个判断
        var reversals: ClosedRange<Double>   // 方向反转次数
        var wiggleExponent: Double           // “原地打转比例”的指数，越大越严格
    }

    private static let anchors: [Params] = [
        Params(activity: 80...450, passes: 2.2...3.2, reversals: 1.5...3.5, wiggleExponent: 2),     // 强度 0
        Params(activity: 30...220, passes: 1.6...2.4, reversals: 0.5...2.5, wiggleExponent: 1.5),   // 0.5
        Params(activity: 20...150, passes: 1.3...1.9, reversals: 0.3...1.8, wiggleExponent: 1),     // 1（原来的最大值）
        Params(activity: 12...100, passes: 1.25...1.75, reversals: 0.2...1.5, wiggleExponent: 0.8),  // 1.5
    ]

    /// 内部强度（0~1.5，见 strength）→ 各项阈值
    static func params(_ s: Double) -> Params {
        let x = min(maxStrength, max(0, s)) * 2
        let i = min(anchors.count - 2, Int(x)), f = x - Double(i)
        let a = anchors[i], b = anchors[i + 1]
        func l(_ p: Double, _ q: Double) -> Double { p + (q - p) * f }
        func r(_ p: ClosedRange<Double>, _ q: ClosedRange<Double>) -> ClosedRange<Double> {
            l(p.lowerBound, q.lowerBound)...l(p.upperBound, q.upperBound)
        }
        return Params(activity: r(a.activity, b.activity), passes: r(a.passes, b.passes),
                      reversals: r(a.reversals, b.reversals), wiggleExponent: l(a.wiggleExponent, b.wiggleExponent))
    }
}

/// “用鼠标指”的手势：一边说话一边在某处来回晃动或绕圈。
///
/// 每帧采样一次光标位置，看最近 1.2 秒的轨迹：
/// - 走了多少路（路程），越多越明显；
/// - 来回程度：路程里有多少是在原地打转（1 - 起点到终点的距离 / 路程），直线移动接近 0；
/// - 方向反转次数（带 10pt 回差，手抖不算）；
/// - 集中在一处：范围小，或者范围大但在同一块地方来回经过了好几遍（路程 ÷ 范围）——用力大幅晃、大幅慢慢来回扫、
///   绕大圈也算，只有横扫大半个屏幕（> 900pt）才逐渐不算；
/// - 来回对称：两个方向差不多快（逐行扫读是慢慢往右、一下甩回，不算）。
/// 几项相乘得到 0~1 的强度（阈值随灵敏度变化），再平滑（起来快、退得慢）；已经亮起时按更灵敏的标准维持。
/// 强度够高就算“在指这里”（激光笔亮起）；停手（0.25 秒内几乎不动）或强度退下去时记一个“指向”事件（之后会截图）。
/// 停手后从头开始判断，再晃马上又能亮。
/// 截图和激光笔一一对应：只有激光笔亮过的那次指示才记“指向”，从亮起的那一刻算起，截图的那一刻也还亮着（见 laserOn）。
/// 用户反馈（ndt3）：轻轻晃了一下，强度要等移过来的那段滑出窗口才够，判定亮起的同一帧又判定停手，激光笔一帧都没画，却照样截了图
final class PointingTracker {
    struct Sample { var t: Double; var p: CGPoint }

    /// 平滑后的强度 0~1
    private(set) var level: Double = 0
    /// 是否已判定为“在指这里”（会截图）
    private(set) var isPointing = false
    /// 在指，并且最近 0.3 秒内轨迹仍然像在指（变成移向别处时立刻熄灭，不等强度慢慢退下去）
    var isShowing: Bool { isPointing && (lastT ?? 0) - lastStrongT < 0.3 }
    /// 激光笔该不该亮着：提示层（录制时、设置里的试验区）只按这个画，“指向”也只从它亮过的指示里记——
    /// 用户看到激光笔就知道这里会截图，没看到就不会。每帧 step 之后读。
    /// isShowing，或者这次亮起还不到 minShown 秒（指示已经结束了也接着亮完：只闪一两帧用户注意不到，图却截了）。
    /// 按下鼠标（点击、拖拽）、录制结束时马上熄掉（reset(final:)）
    var laserOn: Bool { isShowing || (lastT ?? 0) < holdUntil }
    /// 激光笔一旦亮起，至少亮这么久（秒）
    static let minShown = 0.4
    /// 够上阈值时手已经停下这么久（秒）的不算（见 step）
    static let staleOnset = 0.15
    /// 激光笔马上熄掉的时候（录制结束提示层关掉、按下了鼠标）没法接着亮完 minShown：至少已经亮了这么久（淡入到九成五）才记
    static let minShownAtEnd = 0.15
    var sensitivity = PointerSensitivity.value

    private var samples: [Sample] = []
    /// 最近 traceSpan 秒的光标位置：只用来认“刚甩过来”（见 Approach）。不随 reset 清空——光标从别的屏幕甩过来时，
    /// 甩的那段在没录的屏幕上（每帧都 reset），要看得到
    private var trace: [Sample] = []
    static let traceSpan = 3.5
    /// 最近一次“甩过来”：几百 pt 的快速长距离移动（甩到另一块屏幕、屏幕另一头）停下的地方。
    /// 用户访谈：甩过去时往往冲过头，在目标附近来回修正几下，这几下看起来像在晃——以前会亮起激光笔、截一张图。
    /// 甩完之后的一会儿（approachGate）：判断只看甩完以后的轨迹（甩的那段不算进路程），而且要明显接着在晃才亮
    /// （来回 3 次以上、每趟差不多大，或者一直朝一个方向画圈，见 keepsWiggling）；修正几下、一下比一下小的不亮。
    /// 光标从别的屏幕进来、或者一帧里跳了很远（被 App 挪了光标），也当成刚甩过来：从头判断
    /// start：甩开始的时刻；speed：甩的平均速度（pt/s，最快那一段；判断“停下来”用）
    struct Approach { var end: Double; var p: CGPoint; var length: Double; var dir: CGVector; var start: Double = 0; var speed: CGFloat = 0 }
    private(set) var approach: Approach?
    /// 最近一次直线快移（还没确认停下来）：认甩和确认停下分开——慢慢减速的移动（触控板惯性、缓出），
    /// 减到平均速度的 30% 以下时最近 0.5 秒里早已走不满 250pt，同一帧里既要“0.5 秒直线 250pt”又要“已经停下”就永远认不出来。
    /// 记住它（最后一次看到后 settleSpan 秒内有效），停下或掉头时再把落点定成 approach
    private var candidate: Approach?
    private var candidateSeen = -Double.infinity
    static let settleSpan = 1.0
    private var liftedApproachEnd = -Double.infinity   // 已经不算“刚甩过来”的那次（不再被同一段甩认回来）
    private var shadowLevel: Double = 0   // approachGate 期间按整个窗口算的强度（见 step）
    private var wasGated = false
    private var afterApproach = false   // 这次指示是甩过来以后亮起的：轨迹从甩完的地方开始，开头不用再去掉“移过来的那段”
    private var wasOffDisplay = false
    /// 甩：0.5 秒内直线走了 250pt 以上（起点到终点 ≥ 路程的 95%：画圈、大幅绕圈的弦不算）
    static let runMin: CGFloat = 250
    static let runWindow = 0.5
    static let runStraightness: CGFloat = 0.95
    /// 一帧里跳了这么远、而且快过 jumpSpeed（pt/s）：不是手移过去的（App 挪了光标、换了屏幕）。卡了一下的那一帧（间隔长）不算
    static let jumpMin: CGFloat = 150
    static let jumpSpeed: CGFloat = 15000
    /// 甩完之后多久内按更严的标准（之后窗口里早就没有甩的那段了）
    static let approachGateSpan = 2.0
    /// 自检、重跑录制时对比用：false = 不认“刚甩过来”（改动前的判断）
    static var approachGuard = true
    private var gesture: [(t: Double, p: CGPoint, w: Double)] = []
    /// gesture 从第一个点到每个点的累计路程：判断“慢下来”时每帧只看最近一段，不用每帧把整段轨迹重算一遍
    private var gestureLen: [Double] = []
    private var gestureStart: Double = 0
    private var lastT: Double?
    private var armed = true          // 一次指示结束后，强度退下去（或换了地方）才能开始下一次
    private var lastCenter: CGPoint?
    private var lastStrongT: Double = 0   // 最近一次轨迹明显像在指的时间
    private var strongBox: CGRect?        // 这次指示（明显像在指的那些时刻）光标到过的范围
    private var leavingSince: Double?     // 从什么时候起看起来在移向别处（持续 0.2 秒才算真的移走）
    private var slowSince: Double?        // 从什么时候起慢下来了（持续 0.1 秒才算：从用力晃换成轻轻晃的那一下，平均会带进前面的大幅晃动）
    /// 调试用：最近一次判定开始的时间
    private(set) var lastOnsetT: Double?
    private var shown: [ClosedRange<Double>] = []  // 这次指示激光笔亮着（isShowing）的几段（还没亮过是空的；中间可能熄过一会儿）
    private var wasShowing = false
    private var holdUntil = -Double.infinity      // 激光笔至少亮到什么时候（亮起后 minShown 秒）
    /// 调试、自检用：越过了阈值、激光笔却没亮（手已经停了、判定开始的同一帧就结束），或者录制结束时还没亮够的指示，不记。
    /// 参数是这次动作的开始、结束时间
    var onUnshown: ((_ start: Double, _ end: Double) -> Void)?
    /// 自己结束（停手、移走……）时激光笔才亮了不到 minShownAtEnd 的那次：先不记，激光笔接着亮完 minShown、亮够 minShownAtEnd 时再记；
    /// 这之前按下鼠标、录制结束（激光笔马上熄掉）就不记了——亮了没多久就熄掉的，用户注意不到
    private var pending: Gesture?
    /// 一次记下的“指向”。at：记成指向的位置（截图中心、读界面元素的地方）——一般是 center，画的是箭头时是箭尖
    struct Gesture { var start: Double; var end: Double; var center: CGPoint; var path: [[Double]]; var shape: GestureShape?; var at: CGPoint }
    /// 和 onGesture 同时调用，多带画的形状（勾、叉、箭头，认不出是 nil）和该记的位置
    var onPoint: ((Gesture) -> Void)?
    private func emit(_ g: Gesture) {
        onGesture?(g.start, g.end, g.center, g.path)
        onPoint?(g)
    }

    let window = 1.2
    /// 慢而大的来回（每趟 0.6 秒左右）在 1.2 秒里只有两趟，再看最近 2 秒
    let longWindow = 2.0
    let onThreshold = 0.4
    let offThreshold = 0.15

    /// 一次“指向”结束：开始/结束时间、中心（加权）、轨迹 [[t, x, y]]（全局坐标，单位 point）
    var onGesture: ((_ start: Double, _ end: Double, _ center: CGPoint, _ path: [[Double]]) -> Void)?

    /// 清空轨迹（点击、滚动、按住鼠标时）：正在进行的指示就此结束并记下；激光笔接着亮完 minShown 再淡出。
    /// hard：连强度一起清零（开始录制时）；final：激光笔马上熄掉（录制结束提示层关掉；按下鼠标——点击、拖拽时激光笔不该还跟着），
    /// 这时还没亮够 minShownAtEnd 的不记
    func reset(hard: Bool = false, final: Bool = false) {
        samples = []
        if isPointing { finishGesture(at: lastT ?? 0, final: final) }
        if final || hard {
            holdUntil = -.infinity
            if let p = pending { pending = nil; onUnshown?(p.start, p.end) }   // 还没亮够就熄掉了：不记
        }
        if hard {
            level = 0; lastT = nil; shown = []; wasShowing = false
            trace = []; approach = nil; liftedApproachEnd = -.infinity; wasOffDisplay = false
            candidate = nil; candidateSeen = -.infinity
        }
    }

    /// 每帧调用一次。onDisplay：光标在不在被录制的屏幕上（不在时不判断、不亮：亮了也不会截图；回到这块屏幕时从头判断，见 Approach）
    func step(_ p: CGPoint, t: Double, onDisplay: Bool = true) {
        let jump = trace.last.map { q -> Bool in
            let d = hypot(p.x - q.p.x, p.y - q.p.y), gap = t - q.t
            return d >= Self.jumpMin && gap > 0 && d / CGFloat(gap) >= Self.jumpSpeed
        } ?? false
        let from = trace.last?.p
        trace.append(Sample(t: t, p: p))
        while let first = trace.first, t - first.t > Self.traceSpan { trace.removeFirst() }
        if !onDisplay {
            reset()
            wasOffDisplay = true
        } else if Self.approachGuard, wasOffDisplay || jump {
            // 从别的屏幕进来、一帧里跳了很远：前面的轨迹不算（跳的那一下也不算进正在进行的指示），从这里从头判断
            if isPointing { finishGesture(at: lastT ?? t) }
            samples = []
            level = 0
            armed = true
            wasOffDisplay = false
            let d = from.map { CGVector(dx: p.x - $0.x, dy: p.y - $0.y) } ?? CGVector(dx: 1, dy: 0)
            approach = Approach(end: t, p: p, length: Double(max(Self.runMin, from.map { hypot(p.x - $0.x, p.y - $0.y) } ?? 0)),
                                dir: Self.unit(d))
        }
        // 刚甩过来：记下甩完停在哪（甩的过程中每帧都更新到最远的那一点）
        if Self.approachGuard {
            if let run = Self.ballisticRun(trace) {
                // 同一次甩（开始时刻一样）：留着最快时的速度
                if let c = candidate, abs(c.start - run.start) < 1e-9 { var r = run; r.speed = max(r.speed, c.speed); candidate = r } else { candidate = run }
                candidateSeen = t
            }
            if let c = candidate {
                if t - candidateSeen > Self.settleSpan { candidate = nil }
                else if let a = Self.settled(c, trace), a.end > liftedApproachEnd, a.end >= (approach?.end ?? -.infinity) {
                    // 同一次甩已经定过落点的：往前又挪了 30pt 以上（减速的尾巴还在往前滑）才挪落点；
                    // 晃动里顺着甩的方向的那点分量会让“最远点”一直往后变，每变一次门控就从头数来回，轻晃永远数不够（审查实测）
                    let same = approach.map { abs($0.start - c.start) < 1e-9 } ?? false
                    let ahead = approach.map { (a.p.x - $0.p.x) * c.dir.dx + (a.p.y - $0.p.y) * c.dir.dy } ?? 0
                    if !same || ahead > 30 { approach = a }
                }
            }
        }
        let dt = lastT.map { min(0.1, max(0, t - $0)) } ?? 1.0 / 60
        lastT = t
        samples.append(Sample(t: t, p: p))
        while let first = samples.first, t - first.t > longWindow { samples.removeFirst() }
        // 刚甩过来（approachGate）：甩的那段不算进来，只看甩完以后的。不从 samples 里删：
        // 甩完接着大幅来回扫的（approachGate 马上不算了），前面那几趟照样算
        let gate = isPointing ? nil : approachGate(t)
        let view = gate.map { g in samples.filter { $0.t >= g.end } } ?? samples
        let recent = Array(view.drop { t - $0.t > window })

        // 已经亮起来时按更灵敏的标准维持：人晃一会儿动作往往变大、变慢，不能因此突然断掉
        // （强度 1 以内和原来一样：+0.3、最多到 1；更高的档本身已经够宽松，按原值维持）
        let s = PointerSensitivity.strength(sensitivity)
        let k = PointerSensitivity.params(isPointing ? max(s, min(1, s + 0.3)) : s)
        let rawShort = Self.rawIntensity(recent, k)
        let raw = max(rawShort, Self.rawIntensity(view, k, scale: longWindow / window))
        // “最近还像在指”只看 1.2 秒窗口：2 秒窗口里残留的晃动会让移向别处的那一段也显得像在指
        let leaving = isLeaving(t)
        leavingSince = leaving ? (leavingSince ?? t) : nil
        if isPointing, rawShort >= 0.2, !leaving {
            lastStrongT = t
            // 走直线的时候不扩大范围，否则范围会一路追着移走的光标，永远判断不出“已经离开”
            if !isStraightRun(t) { strongBox = strongBox?.union(CGRect(origin: p, size: .zero)) }
        }
        let tau = raw > level ? 0.08 : 0.3
        level += (raw - level) * (1 - exp(-dt / tau))
        if level < 0.002 { level = 0 }
        // 不算甩的那段时，另按整个窗口（改动前的算法）算一份强度：甩完接着大幅来回扫的，approachGate 一不算了就接上它，
        // 不因为前面那一会儿只看了甩完以后的就晚亮
        if gate != nil {
            let full = max(Self.rawIntensity(Array(samples.drop { t - $0.t > window }), k), Self.rawIntensity(samples, k, scale: longWindow / window))
            shadowLevel += (full - shadowLevel) * (1 - exp(-dt / (full > shadowLevel ? 0.08 : 0.3)))
        } else {
            if wasGated, !isPointing { level = max(level, shadowLevel) }
            shadowLevel = level
        }
        wasGated = gate != nil

        if !armed, level < 0.3 || (lastCenter.map { hypot($0.x - p.x, $0.y - p.y) > 150 } ?? true) { armed = true }
        // 刚甩过来、甩完只修正了几下：不亮（level 照样算，接着晃够了马上就亮）
        if !isPointing, armed, level >= onThreshold, gate?.wiggling() ?? true {
            // 轨迹从真正开始动的地方算起（窗口开头可能有一段停着没动）
            let s0 = recent.firstIndex { hypot($0.p.x - recent[0].p.x, $0.p.y - recent[0].p.y) > 3 }.map { max(0, $0 - 1) } ?? 0
            // 够上阈值时手已经停了（最近 0.15 秒光标几乎没动），或者早就慢下来、不再来回（超过 staleOnset 秒）：不亮、不记，
            // 和停手一样从头判断。强度够上阈值有时是因为前面快速移过来的那段滑出了窗口，剩下的一小下显得“集中在一处”（ndt3）：
            // 这时亮起来，激光笔是在手停下之后才出现的，用户不会觉得自己在指
            let now = recent.drop { t - $0.t > 0.15 }
            let movingNow = zip(now, now.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.p.x - $1.0.p.x, $1.1.p.y - $1.0.p.y) } >= 4
            let cut = Self.endOfMotion(recent[s0...].map { ($0.t, $0.p, 0.5) })
            if !movingNow || cut.map({ t - $0 > Self.staleOnset }) == true {
                onUnshown?(recent[s0].t, cut ?? t)
                samples = []
                level = 0
                return
            }
            isPointing = true
            armed = false
            lastOnsetT = t
            // 甩过来以后亮起的：甩的那段从此不算（亮着时强度按整个窗口算，带上甩的那段会显得“在移动”，指示被断成两次）
            if let g = gate { samples.removeAll { $0.t < g.end } }
            afterApproach = gate != nil
            gestureStart = recent[s0].t
            gesture = recent[s0...].map { ($0.t, $0.p, 0.5) }
            gestureLen = [0]
            for (a, b) in zip(gesture, gesture.dropFirst()) { gestureLen.append(gestureLen.last! + Double(hypot(b.p.x - a.p.x, b.p.y - a.p.y))) }
            lastStrongT = t
            strongBox = recent[s0...].reduce(CGRect(origin: p, size: .zero)) { $0.union(CGRect(origin: $1.p, size: .zero)) }
            shown = []
        }
        if isPointing {
            if let prev = gesture.last { gestureLen.append((gestureLen.last ?? 0) + Double(hypot(p.x - prev.p.x, p.y - prev.p.y))) }
            else { gestureLen.append(0) }
            gesture.append((t, p, level))
            // 停手：最近 0.25 秒几乎没动
            let still = samples.filter { t - $0.t <= 0.25 }
            let moved = zip(still, still.dropFirst()).map { hypot($1.p.x - $0.p.x, $1.p.y - $0.p.y) }.reduce(0, +)
            // 停手、或者移向别处，都是一次指示的分界：清空窗口重新判断，
            // 否则窗口里残留的晃动会让强度迟迟退不下去（再晃也亮不起来，或者移走的那段也亮着）
            // 移走要持续 0.2 秒才算：用力晃时偶尔一下甩出原来的范围、马上又甩回来，不算
            slowSince = isSlowedDown(t) ? (slowSince ?? t) : nil
            if (t - gestureStart > 0.5 && still.count >= 10 && moved < 6) || (leavingSince.map { t - $0 >= 0.2 } ?? false)
                || (slowSince.map { t - $0 >= 0.1 } ?? false) {
                finishGesture(at: t)
                samples = []
                level = 0
                armed = true
            } else if level < offThreshold {
                finishGesture(at: t)
            }
        }
        // 这一帧激光笔亮不亮（提示层在 step 之后按 laserOn 画）。判定开始的同一帧就判定结束了的，到这里已经不在指：一帧都不亮
        if isShowing {
            if shown.isEmpty { holdUntil = t + Self.minShown }
            // 时间往回跳（试验区以前用墙上时钟）也不能崩：结尾不早于开头
            if wasShowing, let r = shown.last { shown[shown.count - 1] = r.lowerBound...max(r.lowerBound, t) } else { shown.append(t...t) }
        }
        wasShowing = isShowing
        // 先不记的那次亮够了（这一帧激光笔还接着亮着）：记下
        if let p = pending, t - p.start >= Self.minShownAtEnd {
            pending = nil
            emit(p)
        }
    }

    /// 移向别处：最近 0.3 秒基本是直线、走了 120pt 以上，而且已经出了这次指示的范围（大幅来回扫的一趟在范围里，不算）
    private func isLeaving(_ t: Double) -> Bool {
        guard isPointing, let box = strongBox, let p = samples.last?.p, isStraightRun(t) else { return false }
        let margin = max(60, 0.25 * max(box.width, box.height))
        return !box.insetBy(dx: -margin, dy: -margin).contains(p)
    }

    /// 最近 0.3 秒基本是直线、走了 120pt 以上
    private func isStraightRun(_ t: Double) -> Bool {
        let last = samples.drop { t - $0.t > 0.3 }
        guard let a = last.first, let b = last.last else { return false }
        let length = zip(last, last.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.p.x - $1.0.p.x, $1.1.p.y - $1.0.p.y) }
        let net = hypot(b.p.x - a.p.x, b.p.y - a.p.y)
        return net > 120 && net > 0.85 * length
    }

    /// 甩过来以后还在“只算甩完以后的轨迹、要明显接着晃才亮”的那一会儿：返回甩完的时刻，和甩完以后是不是已经明显在晃。
    /// 甩完以后走出了修正的范围（max(150pt, 甩的距离的 60%)：沿原路大幅来回扫、接着往别处移），或者过了 approachGateSpan 秒，就不算了
    /// wiggling 只在够上阈值、要判断亮不亮时才算（每帧都算太费：甩完以后的轨迹最多 2 秒、240 个点）
    private func approachGate(_ t: Double) -> (end: Double, wiggling: () -> Bool)? {
        guard let a = approach else { return nil }
        // 不算了：这次甩的候选也一起扔掉（不然接着动、落点往前挪一点，又被认成刚甩过来）
        func lift() -> (end: Double, wiggling: () -> Bool)? {
            liftedApproachEnd = a.end; approach = nil
            if let c = candidate, abs(c.start - a.start) < 1e-9 { candidate = nil }
            return nil
        }
        if t - a.end > Self.approachGateSpan { return lift() }
        var i = trace.count
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity, minY = CGFloat.infinity, maxY = -CGFloat.infinity
        while i > 0, trace[i - 1].t >= a.end {
            i -= 1
            let q = trace[i].p
            minX = min(minX, q.x); maxX = max(maxX, q.x); minY = min(minY, q.y); maxY = max(maxY, q.y)
        }
        guard i < trace.count else { return (a.end, { false }) }
        if max(maxX - minX, maxY - minY) > max(150, 0.6 * CGFloat(a.length)) { return lift() }
        let post = trace[i...], dir = a.dir
        return (a.end, { Self.keepsWiggling(post.map(\.p), along: dir) })
    }

    /// 甩完以后是不是明显在接着晃（不是冲过头修正几下）：沿甩的方向、垂直方向各看来回（10pt 回差），
    /// 修正是一下比一下小（每下差不多只剩前一下的一半），晃动每趟差不多大。只看走完的各趟（最后一趟还在走）：
    /// - 某个方向来回 3 次以上，最后走完的一趟不小于前一趟的 85%（第一趟是冲过头往回拉的那下，不拿来比）；
    /// - 或者在画圈：一直朝一个方向转，转了 3/4 圈以上（修正时拐来拐去，转向一会儿正一会儿负，加起来很少；
    ///   冲过头往回拉的那一下掉头最多算半圈）。h2s7：从下面移上来马上圈了一圈正文，要在圈完之前亮。
    /// 修正多半是沿甩的方向往回拉一两下；斜着甩时 x、y 会一起反转，所以不按 x、y 看
    static func keepsWiggling(_ post: [CGPoint], along d: CGVector) -> Bool {
        let u = post.map { $0.x * d.dx + $0.y * d.dy }, v = post.map { -$0.x * d.dy + $0.y * d.dx }
        let eu = Array(excursions(u).dropLast()), ev = Array(excursions(v).dropLast())   // 走完的各趟；每两趟之间一次反转
        func steady(_ e: [CGFloat]) -> Bool {
            if e.count == 2 { return e[1] >= 0.6 * e[0] }
            // 比最后两趟：修正每下只剩前一下的 45%~80%；晃动每趟差不多大（慢慢变小的轻晃，每趟也只小一点点）
            guard e.count >= 3 else { return false }
            return e[e.count - 1] >= 0.85 * e[e.count - 2]
        }
        if eu.count >= 3, steady(eu) { return true }
        if ev.count >= 3, steady(ev) { return true }
        // 斜着晃（和甩的方向成 45° 左右）：投到两个方向上各只剩七成，小幅轻晃数不出来——再沿晃动的主方向看一遍
        if let a = principalAxis(post) {
            let ep = Array(excursions(post.map { $0.x * a.dx + $0.y * a.dy }).dropLast())
            if ep.count >= 3, steady(ep) { return true }
        }
        return abs(turning(post)) >= 1.5 * .pi
    }

    /// 一串点的主方向（协方差最大的方向）；点太少返回 nil
    static func principalAxis(_ p: [CGPoint]) -> CGVector? {
        guard p.count >= 3 else { return nil }
        let n = CGFloat(p.count)
        let mx = p.reduce(0) { $0 + $1.x } / n, my = p.reduce(0) { $0 + $1.y } / n
        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for q in p { sxx += (q.x - mx) * (q.x - mx); syy += (q.y - my) * (q.y - my); sxy += (q.x - mx) * (q.y - my) }
        let ang = 0.5 * atan2(2 * sxy, sxx - syy)
        return CGVector(dx: cos(ang), dy: sin(ang))
    }

    /// 一路转了多少（带正负，弧度）：每走 4pt 取一次方向，累加相邻两次的转角；掉头（150° 以上）不算
    static func turning(_ p: [CGPoint]) -> CGFloat {
        var q: [CGPoint] = []
        for x in p where q.last.map({ hypot(x.x - $0.x, x.y - $0.y) >= 4 }) ?? true { q.append(x) }
        guard q.count >= 3 else { return 0 }
        var sum: CGFloat = 0, prev = atan2(q[1].y - q[0].y, q[1].x - q[0].x)
        for k in 2..<q.count {
            let a = atan2(q[k].y - q[k - 1].y, q[k].x - q[k - 1].x)
            var d = a - prev
            while d > .pi { d -= 2 * .pi }
            while d < -.pi { d += 2 * .pi }
            if abs(d) < .pi * 5 / 6 { sum += d }
            prev = a
        }
        return sum
    }

    /// 一维序列每一趟走了多远（反向超过 10pt 才算换一趟；最后一趟算到目前为止）。来回不到 10pt 时为空
    static func excursions(_ v: [CGFloat], hysteresis h: CGFloat = 10) -> [CGFloat] {
        guard let first = v.first else { return [] }
        var dir: CGFloat = 0, extreme = first, start = first
        var lo = first, hi = first
        var out: [CGFloat] = []
        for x in v.dropFirst() {
            if dir == 0 {
                // 还没定方向：按到过的最低、最高点算（从中间开始轻轻晃 ±8pt，离起点总不到 10pt，但来回有 16pt），
                // 第一趟从另一头算起
                lo = min(lo, x); hi = max(hi, x)
                if hi - lo > h {
                    dir = x >= hi ? 1 : -1
                    start = dir > 0 ? lo : hi
                    extreme = x
                }
            } else if (x - extreme) * dir > 0 {
                extreme = x
            } else if abs(x - extreme) > h {
                out.append(abs(extreme - start))
                start = extreme; dir = -dir; extreme = x
            }
        }
        if dir != 0 { out.append(abs(extreme - start)) }
        return out
    }

    static func unit(_ v: CGVector) -> CGVector {
        let l = hypot(v.dx, v.dy)
        return l > 1e-6 ? CGVector(dx: v.dx / l, dy: v.dy / l) : CGVector(dx: 1, dy: 0)
    }

    /// 以最后一个点结尾的一次“甩”：runWindow 秒内直线走了 runMin 以上，而且甩到了新的地方（终点离起点之前 2 秒光标到过的地方都远：
    /// 大幅来回晃、两头停一下的慢慢来回扫，每一趟都回到刚到过的地方，不算），甩之前一刻也没有刚朝反方向走了一大段（大幅来回晃的头一两趟）。
    /// 终点取这段里离起点最远的点（冲过头再往回拉的那几下不算）。这只是“候选”：要停下来或者掉头才定成 approach（见 settled）
    static func ballisticRun(_ s: [Sample]) -> Approach? {
        guard let last = s.last, s.count >= 2 else { return nil }
        var len: CGFloat = 0, best: Int?
        var i = s.count - 1
        while i > 0, last.t - s[i - 1].t <= runWindow {
            len += hypot(s[i].p.x - s[i - 1].p.x, s[i].p.y - s[i - 1].p.y)
            i -= 1
            let net = hypot(last.p.x - s[i].p.x, last.p.y - s[i].p.y)
            if net >= runMin, net >= runStraightness * len { best = i }
        }
        guard let a = best else { return nil }
        var far = a, fd: CGFloat = 0
        for k in a..<s.count {
            let d = hypot(s[k].p.x - s[a].p.x, s[k].p.y - s[a].p.y)
            if d > fd { fd = d; far = k }
        }
        // 甩之前一刻刚朝反方向快速走了一大段（大幅来回晃、来回扫的每一趟：前一趟刚掉头）：不算甩过来。
        // 只看“刚往反方向走了一大段”：在 A 处晃着指、然后甩去 B 的，甩之前是小幅晃动，照样算甩过来
        var j = a
        while j > 0, s[a].t - s[j - 1].t <= 0.3 { j -= 1 }
        let px = s[a].p.x - s[j].p.x, py = s[a].p.y - s[j].p.y, pl = hypot(px, py)
        let rx = s[far].p.x - s[a].p.x, ry = s[far].p.y - s[a].p.y
        if pl >= max(80, 0.4 * fd), (px * rx + py * ry) / (pl * fd) < -0.3 { return nil }
        let reach = max(120, 0.4 * fd)
        var k = a - 1
        while k >= 0, s[a].t - s[k].t <= 2.0 {
            if hypot(s[k].p.x - s[far].p.x, s[k].p.y - s[far].p.y) < reach { return nil }
            k -= 1
        }
        return Approach(end: s[far].t, p: s[far].p, length: Double(fd),
                        dir: unit(CGVector(dx: s[far].p.x - s[a].p.x, dy: s[far].p.y - s[a].p.y)),
                        start: s[a].t, speed: fd / CGFloat(max(0.05, s[far].t - s[a].t)))
    }

    /// 这次甩停下来了没有：最近 0.05 秒走的路不到甩的平均速度的 30%（掉头往回拉时也会慢到这个程度）。
    /// 停下了就返回落点：从甩的起点算起最远到过的地方（慢慢减速的尾巴、冲过头的那一下都算进去，往回拉的不算）。
    /// 画大圈（半径 240pt 以上）时 0.5 秒里的那段弧也“直线走了 250pt”、第一圈的终点都是新地方，但画圈一直在动、不减速，
    /// 也就一直不算停下（审查实测：以前每帧都被重新认成“刚甩过来”，r250 0.8 圈/秒的圈不亮了）；
    /// 画到一半慢下来的，从甩的起点到落点转了 60° 以上（在拐弯），也不算
    static func settled(_ c: Approach, _ s: [Sample]) -> Approach? {
        guard let last = s.last, let i0 = s.lastIndex(where: { $0.t <= c.start }) else { return nil }
        var m = s.count - 1, tail: CGFloat = 0
        while m > 0, last.t - s[m - 1].t <= 0.05 {
            tail += hypot(s[m].p.x - s[m - 1].p.x, s[m].p.y - s[m - 1].p.y)
            m -= 1
        }
        let span = last.t - s[m].t
        guard span > 0, tail / CGFloat(span) < 0.3 * c.speed else { return nil }
        // 落点：沿甩的方向走得最远的那一点（往回拉、掉头甩回去的都不算）
        let a = s[i0].p
        var far = i0, best: CGFloat = 0
        for k in i0..<s.count {
            let d = (s[k].p.x - a.x) * c.dir.dx + (s[k].p.y - a.y) * c.dir.dy
            if d > best { best = d; far = k }
        }
        let fd = hypot(s[far].p.x - a.x, s[far].p.y - a.y)
        guard fd >= runMin, abs(turning(s[i0...far].map(\.p))) <= .pi / 3 else { return nil }
        var r = c
        r.end = s[far].t; r.p = s[far].p; r.length = Double(fd)
        r.dir = unit(CGVector(dx: s[far].p.x - a.x, dy: s[far].p.y - a.y))
        return r
    }

    /// 慢下来了：最近 0.4 秒的速度不到这次指示此前平均速度的 15%（最多按 100pt/s 算），而且没有来回。
    /// 画完圈把光标搁在旁边、边说边慢慢挪，不能再算“在指”：手没完全停（“停手”要 0.25 秒内不到 6pt）、
    /// 1.2 秒的窗口里又还留着刚才的圈，以前这段会一直算进去，把中心拖到旁边的按钮上（h2s7：圈的是正文，认成了下面的“标记为章节”）。
    /// 还在来回（用力晃完改成轻轻晃）的不算慢下来；亮起不到 0.4 秒的也不算（不然灵敏度低时可能亮起的同一帧就结束，激光笔一次都没亮）
    private func isSlowedDown(_ t: Double) -> Bool {
        guard t - gestureStart > 0.8, let onset = lastOnsetT, t - onset >= 0.4,
              gesture.count == gestureLen.count, gesture.count >= 12 else { return false }
        // 最近 0.4 秒从第 k 个点开始
        var k = gesture.count - 1
        while k > 0, t - gesture[k - 1].t <= 0.4 { k -= 1 }
        let n = gesture.count - 1
        guard k >= 2, n - k + 1 >= 10 else { return false }
        let b0 = gesture[0].t, b1 = gesture[k - 1].t, r0 = gesture[k].t, r1 = gesture[n].t
        guard b1 - b0 >= 0.3, r1 - r0 >= 0.3 else { return false }
        let mean = gestureLen[k - 1] / (b1 - b0)
        let v = (gestureLen[n] - gestureLen[k]) / (r1 - r0)
        guard v < Self.slowSpeed(mean: mean) else { return false }
        return !Self.isBackAndForth(gesture, from: k)
    }

    /// 这一段还在来回（轻轻晃）：先按 0.1 秒做滑动平均，再看是不是走了 16pt 以上、起点到终点却不到路程的一半。
    /// 手搁着时的抖动多在 5~11Hz，0.1 秒平均后几乎没有路程；轻轻晃（2Hz 左右、±8pt 以上）平均后还在来回。
    /// 不先平均的话，2pt 的抖动 0.4 秒也能走出 16pt，会被当成还在晃，圈完搁在按钮上就一直结束不了。
    /// 也不能按来回的幅度判断：0.4 秒里只有不到一个来回，幅度量出来随相位变，和抖动分不开。
    /// 不用 countReversals：不到一个来回时第一段不算反转，数出来是 0
    /// g[from...] 这一段；平均时用到它前面 0.1 秒的点（只在段内平均的话，段首几个点平均得不够，起点会偏，量出来的“起点到终点”不准）
    static func isBackAndForth(_ g: [(t: Double, p: CGPoint, w: Double)], from: Int) -> Bool {
        guard from >= 0, g.count - from >= 3 else { return false }
        var j = from
        while j > 0, g[from].t - g[j - 1].t <= 0.1 { j -= 1 }
        var smooth: [CGPoint] = []
        smooth.reserveCapacity(g.count - from)
        var sx: CGFloat = 0, sy: CGFloat = 0
        for i in j..<g.count {
            sx += g[i].p.x; sy += g[i].p.y
            while g[i].t - g[j].t > 0.1 { sx -= g[j].p.x; sy -= g[j].p.y; j += 1 }
            if i >= from {
                let n = CGFloat(i - j + 1)
                smooth.append(CGPoint(x: sx / n, y: sy / n))
            }
        }
        let len = zip(smooth, smooth.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        let net = hypot(smooth.last!.x - smooth.first!.x, smooth.last!.y - smooth.first!.y)
        return len >= 16 && net < 0.5 * len
    }

    /// 比这个速度慢就算“慢下来了”（pt/s）
    static func slowSpeed(mean: Double) -> Double { min(100, 0.15 * mean) }

    private static func length(_ g: [(t: Double, p: CGPoint, w: Double)]) -> Double {
        Double(zip(g, g.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.p.x - $1.0.p.x, $1.1.p.y - $1.0.p.y) })
    }

    private func finishGesture(at now: Double, final: Bool = false) {
        isPointing = false
        armed = false
        strongBox = nil
        leavingSince = nil
        slowSince = nil
        let lit = shown
        shown = []
        defer { gesture = []; gestureLen = [] }
        // 结束在最后一次明显像在指的时候：之后移向别处（比如去点顶栏的停止按钮）的那段不算，截图也不截在那里
        var t = min(now, lastStrongT + 0.15)
        gesture.removeAll { $0.t > t }
        let kept = gesture
        // 再去掉结尾慢下来的那段（画完圈停在旁边、边说边慢慢挪）：截图截在还在画的时候，不截到悬停弹出的提示框
        if let cut = Self.endOfMotion(gesture), cut - gestureStart >= 0.4 {
            t = min(t, cut)
            gesture.removeAll { $0.t > t }
        }
        // 激光笔没亮过（判定开始的同一帧就判定结束），或者录制结束时还没亮够：不记（用户没看到，就不该截图）。
        // 亮过的照记，不再按“从开始动算起不到 0.4 秒”丢掉：激光笔已经亮了（至少 minShown），看到了却没截图也对不上
        guard let since = lit.first?.lowerBound, let lastLit = lit.last?.upperBound, !(final && lastLit - since < Self.minShownAtEnd) else {
            if t - gestureStart >= 0.4 { onUnshown?(gestureStart, t) }   // 以前会记成的那次（以前不满 0.4 秒的本来就不记）
            return
        }
        guard !gesture.isEmpty else { return }   // 不会发生：判定开始那一帧就有点，结束时间不早于开始动的时刻
        // 中心按移动的路程加权：在哪里动得多，就是在指哪里；停着、慢慢挪的地方几乎不占分量。
        // 以前按强度加权，强度退得慢（0.3 秒），停在旁边的那段分量反而大
        // 开头从别处直线移过来的那段（超过 120pt）也不算：先移到正文上再画圈，移过来的路不是在指
        var lead = 0, run: CGFloat = 0
        // 甩过来以后亮起的：甩的那段已经不在轨迹里了，紧接着画的圈开头那段弧不能再当成“移过来的路”（h2s7 中心会偏 25pt）
        for k in 1..<max(1, afterApproach ? 1 : gesture.count) {
            run += hypot(gesture[k].p.x - gesture[k - 1].p.x, gesture[k].p.y - gesture[k - 1].p.y)
            let net = hypot(gesture[k].p.x - gesture[0].p.x, gesture[k].p.y - gesture[0].p.y)
            if net < 0.9 * run { break }
            if run >= 120 { lead = k }
        }
        // 结尾同理：晃完快速移走（去点顶栏、移到别的窗口），判定“已经移走”之前的那一小段还留在轨迹里，
        // 又因为快，按路程算分量很大（晃 ±15pt 后横移 1200pt，中心会被拖出去 100 多 pt）。
        // 结尾一路远离这次指示的中心、终点明显出了前面那段的范围的，这段不算，结束时间也提前到移走之前（见 trailingExit）
        // 剪完可能不到 0.4 秒（短促用力晃一下就甩走）：照剪，最短时长上面已经按整段判过；不剪的话移走那段会算进中心
        let exit = Self.trailingExit(gesture, after: lead)
        if exit < gesture.count - 1 {
            // 结束时间至少留 0.2 秒（移走前只晃了一两下时，不能记成只有两帧的指示）
            t = max(gesture[exit].t, min(t, gestureStart + 0.2))
            gesture.removeSubrange((exit + 1)...)
        }
        let body = gesture[lead...]
        var wsum = 0.0, cx = 0.0, cy = 0.0
        for (a, b) in zip(body, body.dropFirst()) {
            let w = Double(hypot(b.p.x - a.p.x, b.p.y - a.p.y)) * (a.w + b.w) / 2
            wsum += w; cx += w * Double(a.p.x + b.p.x) / 2; cy += w * Double(a.p.y + b.p.y) / 2
        }
        if wsum < 1e-6 {   // 几乎没动（不该发生）：退回按强度加权
            wsum = gesture.map(\.w).reduce(0, +)
            cx = gesture.map { Double($0.p.x) * $0.w }.reduce(0, +)
            cy = gesture.map { Double($0.p.y) * $0.w }.reduce(0, +)
        }
        let c = CGPoint(x: cx / wsum, y: cy / wsum)
        // 画的是勾、叉、箭头：按剪掉移走那段以后的认（不按没剪的认：晃完甩走的那一长笔会让晃的几下像勾的头一笔）；
        // 认出来的那段整个留在轨迹里（下面按“移走”“慢下来”剪的可能剪掉箭杆、勾的长笔，截图要盖住整个形状）
        let shape = GestureShape.classify(kept.map(\.p))
        let drawn = shape != nil ? kept : gesture
        // 轨迹每 0.05 秒留一个点（最后一个点总是留着：形状的最后一笔不能少一截）
        var path: [[Double]] = []
        var lastKept = -Double.infinity
        for (i, g) in drawn.enumerated() where g.t - lastKept >= 0.05 || (shape != nil && i == drawn.count - 1) {
            path.append([g.t, Double(g.p.x), Double(g.p.y)])
            lastKept = g.t
        }
        lastCenter = c
        // 时间和激光笔对上：从亮起的那一刻开始；结束（截图的那一刻）落在激光笔亮着的时候——
        // 不早于亮起（判定开始时手已经慢下来了的，结束会剪到亮起之前）；亮起后 minShown 秒内一直亮着
        // （录制结束时只亮到最后一帧）；再往后落在中间熄灭的那一会儿里的，挪到这之前最后亮着的时刻
        var end = max(t, since)
        let held = final ? min(holdUntil, now) : holdUntil
        if end > held, !lit.contains(where: { $0.contains(end) }) {
            end = max(held, lit.last { $0.lowerBound <= end }?.upperBound ?? since)
        }
        // 上一次先不记的还挂着（它的激光笔一直接着亮到了现在）：先把它记下，次序不乱
        if let p = pending { pending = nil; emit(p) }
        let g = Gesture(start: since, end: end, center: c, path: path, shape: shape?.shape, at: shape?.anchor ?? c)
        // 激光笔才亮了不到 minShownAtEnd 就自己结束了：先不记，等它接着亮够了再记（见 pending）
        if !final, now - since < Self.minShownAtEnd { pending = g; return }
        emit(g)
    }

    /// 结尾移向别处的那段从第几个点开始（没有就返回最后一个点）。
    /// 以这次指示的中心为准（取中位数：移走那段快、点数少，带不偏它），从结尾往前，只要越往后离中心越远就算在移走，
    /// 一直找到离中心最近的地方；再看终点是不是明显出了前面那段的范围（往外放 max(20pt, 范围的一半)），移走的路程至少 40pt。
    /// 不看“是不是直线”：斜着甩到屏幕边会沿边再滑一段，甩的路线也常带弧度，手抖、坐标取整会让直线判断断在半路；
    /// 而晃动、绕圈的轨迹离中心时远时近，往前找到折返处就停了，吃不进去。
    /// 中心第一遍按整段取中位数；找到移走的起点后，再用前面那段的平均位置算两遍（短促晃一下就甩走时，移走那段点数不少；
    /// 圆弧上各点的中位数落在弧上，平均位置才在圈里面）
    static func trailingExit(_ g: [(t: Double, p: CGPoint, w: Double)], after lead: Int) -> Int {
        let n = g.count - 1
        guard n - lead >= 3 else { return n }
        func median(_ v: [CGFloat]) -> CGFloat { let s = v.sorted(); return s[s.count / 2] }
        var k = n, c = CGPoint.zero
        func r(_ i: Int) -> CGFloat { hypot(g[i].p.x - c.x, g[i].p.y - c.y) }
        for round in 0..<3 {
            let body = g[lead...k]
            if round == 0 {
                c = CGPoint(x: median(body.map(\.p.x)), y: median(body.map(\.p.y)))
            } else {
                let m = CGFloat(body.count)
                c = CGPoint(x: body.map(\.p.x).reduce(0, +) / m, y: body.map(\.p.y).reduce(0, +) / m)
            }
            // 往前走到比目前最近的还远 3pt（手抖）为止；移走从离中心最近（3pt 以内）的点里最靠后的那个算起
            // （绕小圈后沿切线移走时，圈上各点离中心差不多远，取最近的那个会退到圈里很早的地方）
            var i = n, rmin = r(n)
            while i - 1 > lead, r(i - 1) <= rmin + 3 {
                i -= 1
                rmin = min(rmin, r(i))
            }
            k = n
            while k > i, r(k) > rmin + 3 { k -= 1 }
        }
        guard k - lead >= 2, r(n) - r(k) >= 40 else { return n }
        var reach: CGFloat = 0
        for i in lead...k { reach = max(reach, r(i)) }
        guard r(n) > reach + max(20, 0.5 * reach) else { return n }
        // 移走是径直往外的，下面两条都从出了前面那段范围的那一点（a）算起
        // （k 是离中心最近的点，从 k 算会带上晃动的最后半趟，路程比被顶高）
        var a = k
        while a < n, r(a) <= reach { a += 1 }
        // 1. 往外的速度不能一阵快一阵慢：在别处边晃边挪（顺着挪的方向晃时路程几乎不多），离中心也是越来越远，但还在指。
        //    每 0.05 秒往外走了多少；中间（前后都有快的）出现过两次以上不到中位数三成的低谷，算还在晃。
        //    不按时长、平均速度判断：慢慢移走（300pt/s）的时候追踪器要过很久才判出“移走”，留在轨迹里的那段很长
        var dr: [CGFloat] = []
        var q0 = a
        for q in a...n where q > q0 {
            let dt = g[q].t - g[q0].t
            guard dt >= 0.05 || (q == n && dt >= 0.025) else { continue }
            dr.append((r(q) - r(q0)) / CGFloat(dt))
            q0 = q
        }
        if dr.count >= 5 {
            let med = dr.sorted()[dr.count / 2]
            var dips = 0, seenFast = false, inDip = false
            for x in dr {
                if x >= 0.7 * med {
                    if inDip { dips += 1 }
                    inDip = false
                    seenFast = true
                } else if x < 0.3 * med, seenFast {
                    inDip = true
                }
            }
            if dips >= 2 { return n }
        }
        // 2. 路程不超过起点到终点直线距离的 1.25 倍（边晃边挪、横着晃的路程多）；往外最快到过 400pt/s 以上的放宽到 1.4 倍：
        //    带弧度甩到屏幕边、再沿边滑，路程会多出一截（沿边滑得慢，所以看最快的时候，不看平均）。
        //    不和“离中心远了多少”比：从晃动的一端垂直移走时，刚开始离中心的距离几乎不变
        var exitLen: CGFloat = 0
        for q in a..<n { exitLen += hypot(g[q + 1].p.x - g[q].p.x, g[q + 1].p.y - g[q].p.y) }
        let fast = (dr.max() ?? 0) >= 400
        let chord = hypot(g[n].p.x - g[a].p.x, g[n].p.y - g[a].p.y)
        guard exitLen <= (fast ? 1.4 : 1.25) * chord else { return n }
        // 一路在转弯的是在画圈、画椭圆，不是移走：从静止画 3/4 圈时，开头那段被当成移入剔掉，最后那段弧离剩下的中心越来越远。
        // 斜着甩到屏幕边再沿边滑也会拐弯（最多 90° 左右），但只在撞边那一下拐；画圈是一路均匀地转。
        // 所以：转了 120° 以上，或者转了 60° 以上、而且转得分散（单个 0.03 秒内的转角不到总数的 40%），算画圈，不剪。
        // 按每 0.03 秒的位移方向累加转角（带正负，手抖互相抵消）；从出了前面那段的范围之后算起
        // （之前可能还有晃动的最后半趟，接着掉头移走，那一下掉头不算）
        var turn: CGFloat = 0, sharpest: CGFloat = 0, prev: CGFloat?, i = a
        while i < n {
            var j = i + 1
            while j < n, g[j].t - g[i].t < 0.03 { j += 1 }
            let dx = g[j].p.x - g[i].p.x, dy = g[j].p.y - g[i].p.y
            if hypot(dx, dy) >= 1.5 {
                let ang = atan2(dy, dx)
                if let q = prev {
                    var d = ang - q
                    while d > .pi { d -= 2 * .pi }
                    while d < -.pi { d += 2 * .pi }
                    // 掉头（150° 以上）不计：正负号取决于浮点误差，算进去会让总转角在 90° 和 270° 之间来回翻
                    if abs(d) < .pi * 5 / 6 {
                        turn += d
                        sharpest = max(sharpest, abs(d))
                    }
                }
                prev = ang
            }
            i = j
        }
        let drawing = abs(turn) > 2 * .pi / 3 || (abs(turn) > .pi / 3 && sharpest < 0.4 * abs(turn))
        return drawing ? n : k
    }

    /// 结尾慢下来的那段从什么时候开始：从后往前找最后一个还在正常移动的时刻（按往前 0.1 秒的路程算速度，滤掉单帧跳动）。
    /// 结尾本来就在动时返回 nil
    static func endOfMotion(_ g: [(t: Double, p: CGPoint, w: Double)]) -> Double? {
        guard let first = g.first, let last = g.last, last.t - first.t > 0.3 else { return nil }
        // 每个点往前 0.1 秒的速度
        var speeds: [Double?] = Array(repeating: nil, count: g.count)
        for i in 1..<g.count {
            var j = i
            while j > 0, g[i].t - g[j - 1].t <= 0.1 { j -= 1 }
            let span = g[i].t - g[j].t
            if span > 0.05 { speeds[i] = length(Array(g[j...i])) / span }
        }
        // 参考速度取正常移动时的速度（第 75 百分位），不用整段平均：结尾那段慢的会把平均拉低
        let sorted = speeds.compactMap { $0 }.sorted()
        guard !sorted.isEmpty else { return nil }
        let slow = slowSpeed(mean: sorted[min(sorted.count - 1, sorted.count * 3 / 4)])
        guard let i = speeds.lastIndex(where: { ($0 ?? 0) >= slow }), i < g.count - 1 else { return nil }
        // 慢下来的那段还在来回（改成轻轻晃了）：还在指，不截
        if isBackAndForth(g, from: i) { return nil }
        return g[i].t
    }

    /// 最近一段轨迹“像在指”的程度 0~1（未平滑）
    /// scale：窗口比 1.2 秒长几倍，路程和反转次数的阈值跟着放大（“经过几遍”不放大：来回晃的遍数随时间增加，直线移动始终是 1 遍）
    static func rawIntensity(_ s: [Sample], _ k: PointerSensitivity.Params, scale f: Double = 1) -> Double {
        guard s.count >= 6 else { return 0 }
        var length: CGFloat = 0
        var minX = s[0].p.x, maxX = minX, minY = s[0].p.y, maxY = minY
        for i in 1..<s.count {
            let a = s[i - 1].p, b = s[i].p
            length += hypot(b.x - a.x, b.y - a.y)
            minX = min(minX, b.x); maxX = max(maxX, b.x); minY = min(minY, b.y); maxY = max(maxY, b.y)
        }
        guard length > 1 else { return 0 }
        let net = hypot(s.last!.p.x - s[0].p.x, s.last!.p.y - s[0].p.y)
        let reversals = countReversals(s.map(\.p.x)) + countReversals(s.map(\.p.y))
        let span = max(maxX - minX, maxY - minY)

        let wiggle = Double(1 - net / length)                                         // 原地打转的比例
        let activity = smoothstep(k.activity.lowerBound * f, k.activity.upperBound * f, Double(length))  // 动得够多
        // 集中在一处：范围小（< 200~380pt），或者范围大但在同一块地方来回经过了好几遍（用力大幅晃、绕大圈）；
        // 横扫大半个屏幕不算
        let passes = Double(length / max(span, 12))
        let local = max(1 - smoothstep(200, 380, Double(span)), smoothstep(k.passes.lowerBound, k.passes.upperBound, passes))
            * (1 - smoothstep(900, 1500, Double(span)))
        let back = smoothstep(k.reversals.lowerBound * f, k.reversals.upperBound * f, Double(reversals)) // 有来回
        // 来回要对称：逐行扫读是慢慢往右、一下甩回（两个方向速度差好几倍），晃动、绕圈两个方向差不多快
        let sym = smoothstep(0.18, 0.38, symmetry(s, horizontal: maxX - minX >= maxY - minY))
        return pow(max(0, wiggle), k.wiggleExponent) * activity * local * back * sym
    }

    /// 主方向上正、反两个方向的最大速度之比（0~1）。速度按相隔 3 帧算，滤掉单帧的跳动；几乎不动时返回 1
    static func symmetry(_ s: [Sample], horizontal: Bool) -> Double {
        let k = 3
        guard s.count > k else { return 1 }
        var pos: CGFloat = 0, neg: CGFloat = 0
        for i in k..<s.count {
            let dt = s[i].t - s[i - k].t
            guard dt > 0 else { continue }
            let v = (horizontal ? s[i].p.x - s[i - k].p.x : s[i].p.y - s[i - k].p.y) / CGFloat(dt)
            if v > 0 { pos = max(pos, v) } else { neg = max(neg, -v) }
        }
        let hi = max(pos, neg)
        guard hi > 50 else { return 1 }
        return Double(min(pos, neg) / hi)
    }

    /// 一维序列的方向反转次数；反向超过 10pt 才算（滤掉手抖）
    static func countReversals(_ v: [CGFloat], hysteresis h: CGFloat = 10) -> Int {
        guard let first = v.first else { return 0 }
        var dir: CGFloat = 0, extreme = first, count = 0
        for x in v.dropFirst() {
            if dir == 0 {
                if abs(x - first) > h { dir = x > first ? 1 : -1; extreme = x }
            } else if (x - extreme) * dir > 0 {
                extreme = x
            } else if abs(x - extreme) > h {
                count += 1; dir = -dir; extreme = x
            }
        }
        return count
    }

    static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }
}


/// 录制时屏幕上的提示：让用户知道操作被记下了，样子和截图里的标记一致。
/// - 激光笔：判定在指（在一处晃动 / 绕圈 / 来回移动）时，光标后面拖一条短而细的光迹，头部最粗，往后渐细；
///   亮起和熄灭都是平滑淡入淡出，指的过程中亮度稳定，只随移动快慢略有变化（不会忽明忽暗）。
///   每帧按屏幕刷新率更新；光迹是样条曲线外扩成的形状，交给 GPU 画（不在主线程逐像素绘制，不掉帧）。
/// - 点击：红圈 + 红点，淡出；拖拽：半透明红线跟着走，松手处一个空心圈，淡出。
/// 覆盖整块被录制的屏幕，不接收鼠标、不抢焦点；录屏时整个 App 被排除在画面外（见 ScreenRecorder）。
final class PointerOverlay {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "pointerEffect") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "pointerEffect") }
    }
    /// 激光笔、点击和拖拽标记的颜色（右键菜单 → 鼠标指示 → 颜色，默认红色）；截图里的标记用同一个颜色
    static var laser: NSColor { PointerColor.current.color }
    static var laserCore: NSColor { PointerColor.current.core }   // 光迹头部中间偏白的芯
    static var mark: NSColor { PointerColor.current.color.withAlphaComponent(0.95) }

    private let bounds: CGRect          // 被录制显示器，CG 全局坐标
    private let panel: NSPanel
    private let root = CALayer()
    private let laserGroup = CALayer()
    private let beamGlow = CAShapeLayer()   // 外面一圈宽而淡的光晕
    private let beam = CAShapeLayer()       // 红色光迹
    private let beamCore = CAShapeLayer()   // 头部中间偏白的芯
    private var trailPoints: [(t: Double, p: CGPoint)] = []
    private var presence: Double = 0        // 0~1：激光笔亮起的程度（淡入淡出）
    private var speed: Double = 0           // 光标速度 pt/s（平滑过）
    private var lastCursor: CGPoint?
    private var lastNow: Double?
    private var drag: (group: CALayer, line: CAShapeLayer, path: CGMutablePath)?
    private let trailLife = 0.25                    // 光迹最长保留多久（秒）
    private let trailMaxLength: CGFloat = 240       // 光迹最长多少 pt：用力大幅晃时也不会拖得很长
    /// 关掉“显示激光笔和点击标记”时只是隐藏（窗口仍在，录屏的排除设置才一直有效）
    var isActive = true {
        didSet {
            root.isHidden = !isActive
            if !isActive { trailPoints = []; presence = 0; dragCancelled() }
        }
    }

    init(displayBounds b: CGRect) {
        bounds = b
        let primaryH = NSScreen.screens.first?.frame.height ?? b.height
        let frame = NSRect(x: b.minX, y: primaryH - b.maxY, width: b.width, height: b.height)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let scale = Self.screen(for: b)?.backingScaleFactor ?? 2
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.frame = view.bounds
        view.layer = root
        view.wantsLayer = true
        panel.contentView = view

        laserGroup.frame = root.bounds
        // 三层都是普通的填充形状，不用图层阴影：阴影的模糊是另算的，快速移动时会和光迹本身对不上（出现淡色重影）
        for l in [beamGlow, beam, beamCore] {
            l.frame = root.bounds
            l.contentsScale = scale
            laserGroup.addSublayer(l)
        }
        applyColors()
        laserGroup.opacity = 0
        root.addSublayer(laserGroup)
        panel.orderFrontRegardless()
    }

    func close() { panel.orderOut(nil) }

    /// 按当前选的颜色上色（录制中在菜单里换了颜色也立即生效）
    func applyColors() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        beamGlow.fillColor = Self.laser.withAlphaComponent(0.13).cgColor
        beam.fillColor = Self.laser.cgColor
        beamCore.fillColor = Self.laserCore.cgColor
        CATransaction.commit()
    }

    /// CG 全局坐标 → 本窗口图层坐标（左下原点）
    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - bounds.minX, y: bounds.maxY - p.y) }

    // MARK: 激光笔

    /// 每帧调用：cursor 为光标位置（CG 全局坐标），active 为是否判定在指
    func updateLaser(cursor: CGPoint, active: Bool, now: Double) {
        guard isActive else { return }
        let dt = lastNow.map { min(0.1, max(0, now - $0)) } ?? 0
        lastNow = now
        let p = local(cursor)
        if let lc = lastCursor, dt > 0 {
            speed += (Double(hypot(p.x - lc.x, p.y - lc.y)) / dt - speed) * (1 - exp(-dt / 0.25))
        }
        lastCursor = p
        // 亮起快（0.05 秒）、熄灭稍慢（0.15 秒）；只看“是否在指”这一个稳定的状态，不跟着强度逐帧起伏
        presence += ((active ? 1 : 0) - presence) * (dt > 0 ? 1 - exp(-dt / (active ? 0.05 : 0.15)) : 1)
        if !active, presence < 0.01 { presence = 0 }
        if presence > 0.02 { trailPoints.append((now, p)) } else { trailPoints = [] }
        while trailPoints.count > 2, now - trailPoints[1].t > trailLife { trailPoints.removeFirst() }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // 动得快时更亮一点
        laserGroup.opacity = Float(presence * (0.6 + 0.3 * PointingTracker.smoothstep(150, 1500, speed)))
        guard let shape = Self.trailShape(trailWeights(now: now)) else {
            beamGlow.path = nil; beam.path = nil; beamCore.path = nil
            return
        }
        beamGlow.path = shape.glow
        beam.path = shape.outer
        beamCore.path = shape.inner
    }

    /// 光迹上各点（从旧到新）和粗细权重 0~1（越新越大）。超过 trailLife 秒、或沿轨迹离光标超过 trailMaxLength 的部分不画；
    /// 尾端按权重插值出一个点，光迹缩短时是连续地收回，而不是一段一段地跳
    private func trailWeights(now: Double) -> [(CGPoint, Double)] {
        var out: [(CGPoint, Double)] = []
        var s: CGFloat = 0
        var prev: CGPoint?
        for q in trailPoints.reversed() {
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

    // MARK: 点击 / 拖拽

    func click(at p: CGPoint) {
        guard isActive else { return }
        let c = local(p)
        let g = CALayer()
        g.frame = CGRect(x: c.x - 30, y: c.y - 30, width: 60, height: 60)
        let ring = circle(center: CGPoint(x: 30, y: 30), radius: 17, stroke: Self.mark, width: 3)
        let center = circle(center: CGPoint(x: 30, y: 30), radius: 3.5, fill: Self.mark)
        g.addSublayer(ring); g.addSublayer(center)
        root.addSublayer(g)
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.5, 1.0, 1.0]; scale.keyTimes = [0, 0.18, 1]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]; fade.keyTimes = [0, 0.12, 0.55, 1]
        animateThenRemove(g, [scale, fade], duration: 0.9)
    }

    func dragBegan(at p: CGPoint) {
        dragCancelled()
        guard isActive else { return }
        let s = local(p)
        let g = CALayer()
        g.frame = root.bounds
        let path = CGMutablePath()
        path.move(to: s)
        let line = CAShapeLayer()
        line.path = path
        line.strokeColor = Self.mark.withAlphaComponent(0.55).cgColor   // 半透明，不挡住被选中的文字
        line.fillColor = nil
        line.lineWidth = 2.5
        line.lineCap = .round; line.lineJoin = .round
        g.addSublayer(line)
        g.addSublayer(circle(center: s, radius: 5, fill: Self.mark))   // 实心点：起点
        root.addSublayer(g)
        drag = (g, line, path)
    }

    func dragMoved(to p: CGPoint) {
        guard let d = drag else { return }
        d.path.addLine(to: local(p))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        d.line.path = d.path
        CATransaction.commit()
    }

    func dragEnded(at p: CGPoint) {
        guard let d = drag else { return }
        drag = nil
        dragMoved(to: p)
        d.group.addSublayer(circle(center: local(p), radius: 9, stroke: Self.mark, width: 2.5))   // 空心圈：终点
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]; fade.keyTimes = [0, 0.45, 1]
        animateThenRemove(d.group, [fade], duration: 1.0)
    }

    func dragCancelled() {
        drag?.group.removeFromSuperlayer()
        drag = nil
    }

    // MARK: 工具

    private func circle(center: CGPoint, radius r: CGFloat, stroke: NSColor? = nil, fill: NSColor? = nil, width: CGFloat = 0) -> CAShapeLayer {
        let l = CAShapeLayer()
        l.path = CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2), transform: nil)
        l.strokeColor = stroke?.cgColor
        l.fillColor = fill?.cgColor ?? nil
        l.lineWidth = width
        l.contentsScale = beam.contentsScale
        return l
    }

    private func animateThenRemove(_ layer: CALayer, _ animations: [CAAnimation], duration: Double) {
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.opacity = 0   // 动画结束后保持隐藏
        CATransaction.begin()
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        layer.add(group, forKey: "show")
        CATransaction.commit()
    }

    /// 某块显示器（CG 全局坐标）对应的 NSScreen
    static func screen(for cgBounds: CGRect) -> NSScreen? {
        NSScreen.screens.first {
            guard let id = ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return false }
            return CGDisplayBounds(id) == cgBounds
        }
    }

    /// 调试：把激光笔、点击、拖拽标记画成一张图（背景可选）
    static func renderPreview(to url: URL, background: CGImage?) {
        let size = CGSize(width: 520, height: 300), scale: CGFloat = 2
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(CGColor(gray: 0.96, alpha: 1)); ctx.fill(CGRect(origin: .zero, size: size))
        if let bg = background { ctx.draw(bg, in: CGRect(origin: .zero, size: size)) }
        // 激光笔：左边 60Hz 采样快速绕小圈（每帧走 10pt 左右，最容易出现折线）；右边用力大幅乱晃（每帧走 30pt 以上）
        let o = PointerOverlay(displayBounds: CGRect(x: -10000, y: -10000, width: size.width, height: size.height))
        let o2 = PointerOverlay(displayBounds: CGRect(x: -10000, y: -10000, width: size.width, height: size.height))
        o.panel.orderOut(nil); o2.panel.orderOut(nil)
        var t = 0.0
        while t < 0.6 {
            o.updateLaser(cursor: CGPoint(x: -10000 + 120 + 45 * cos(t * 14), y: -10000 + 150 + 30 * sin(t * 14)), active: true, now: t)
            o2.updateLaser(cursor: CGPoint(x: -10000 + 250 + 70 * sin(t * 17) + 30 * sin(t * 29), y: -10000 + 110 + 45 * cos(t * 13) + 20 * sin(t * 31)),
                           active: true, now: t)
            t += 1.0 / 60
        }
        o.root.render(in: ctx)
        o2.root.render(in: ctx)
        // 点击标记（静态样子）
        let click = CALayer()
        click.frame = CGRect(x: 330, y: 190, width: 60, height: 60)
        click.addSublayer(o.circle(center: CGPoint(x: 30, y: 30), radius: 17, stroke: mark, width: 3))
        click.addSublayer(o.circle(center: CGPoint(x: 30, y: 30), radius: 3.5, fill: mark))
        click.render(in: ctx)
        if let img = ctx.makeImage() { PostProcessor.writeJPEG(img, to: url) }
    }
}

extension PointerOverlay {
    /// 截图里画激光光迹，和录制时屏幕上的样子相同：点从旧到新，权重 0~1（越新越粗）；scale 放大粗细
    static func strokeTrail(_ ctx: CGContext, _ pts: [(CGPoint, Double)], scale: CGFloat = 1) {
        guard let s = trailShape(pts, scale: scale) else { return }
        for (path, color) in [(s.glow, laser.withAlphaComponent(0.13)), (s.outer, laser), (s.inner, laserCore)] {
            ctx.setFillColor(color.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }
    }

    /// 光迹的形状：光晕（宽而淡）、本体（红）、芯（偏白）。中心线是穿过各采样点的样条曲线，按粗细外扩成封闭形状，
    /// 每层一次填充画完——没有线段接缝，也就没有折线和深浅不一的“珠子”。只有一个点（停住）时是一个小圆点。
    static func trailShape(_ pts: [(CGPoint, Double)], scale: CGFloat = 1) -> (glow: CGPath, outer: CGPath, inner: CGPath)? {
        let c = centerline(pts)
        guard let first = c.first else { return nil }
        let glowW = { (w: Double) in (0.8 + 3.2 * CGFloat(pow(max(0, w), 0.8))) * scale }    // 头部 8pt 宽
        let outerW = { (w: Double) in (0.3 + 1.5 * CGFloat(pow(max(0, w), 0.9))) * scale }   // 头部 3.6pt 宽，往后渐细
        let innerW = { (w: Double) in 0.45 * CGFloat(pow(max(0, w), 2)) * scale }   // 芯只在头部明显，往后很快消失
        if c.count == 1 {
            func disk(_ r: CGFloat) -> CGPath {
                CGPath(ellipseIn: CGRect(x: first.p.x - r, y: first.p.y - r, width: r * 2, height: r * 2), transform: nil)
            }
            return (disk(glowW(first.w)), disk(outerW(first.w)), disk(innerW(first.w)))
        }
        return (outline(c, glowW), outline(c, outerW), outline(c, innerW))
    }

    /// 中心线：向心 Catmull-Rom 样条穿过各采样点（圆滑、经过光标所在的点，急转弯处也不会甩出小圈），约每 3pt 取一点；
    /// 权重沿线线性插值
    static func centerline(_ raw: [(CGPoint, Double)]) -> [(p: CGPoint, w: Double)] {
        var pts: [(p: CGPoint, w: Double)] = []
        for (i, q) in raw.enumerated() {
            if let l = pts.last, hypot(q.0.x - l.p.x, q.0.y - l.p.y) < 0.5 {
                if i == raw.count - 1 { pts[pts.count - 1] = (q.0, q.1) }   // 头部始终是最新的位置
                continue
            }
            pts.append((q.0, q.1))
        }
        let n = pts.count
        guard n >= 2 else { return pts }
        func P(_ i: Int) -> CGPoint {   // 两端外延一个虚拟点
            if i < 0 { return CGPoint(x: 2 * pts[0].p.x - pts[1].p.x, y: 2 * pts[0].p.y - pts[1].p.y) }
            if i >= n { return CGPoint(x: 2 * pts[n - 1].p.x - pts[n - 2].p.x, y: 2 * pts[n - 1].p.y - pts[n - 2].p.y) }
            return pts[i].p
        }
        var out: [(p: CGPoint, w: Double)] = [pts[0]]
        for i in 0..<(n - 1) {
            let p1 = P(i), p2 = P(i + 1)
            let k = min(16, max(1, Int(ceil(hypot(p2.x - p1.x, p2.y - p1.y) / 3))))
            for j in 1...k {
                let u = CGFloat(j) / CGFloat(k)
                out.append((catmullRom(P(i - 1), p1, p2, P(i + 2), u), pts[i].w + (pts[i + 1].w - pts[i].w) * Double(u)))
            }
        }
        return out
    }

    /// 向心 Catmull-Rom（Barry–Goldman 算法）：p1→p2 这一段上 u∈[0,1] 处的点
    static func catmullRom(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ u: CGFloat) -> CGPoint {
        func knot(_ a: CGPoint, _ b: CGPoint) -> CGFloat { max(1e-3, sqrt(hypot(b.x - a.x, b.y - a.y))) }
        let t0: CGFloat = 0, t1 = t0 + knot(p0, p1), t2 = t1 + knot(p1, p2), t3 = t2 + knot(p2, p3)
        let t = t1 + (t2 - t1) * u
        func lerp(_ a: CGPoint, _ b: CGPoint, _ ta: CGFloat, _ tb: CGFloat) -> CGPoint {
            let f = (t - ta) / (tb - ta)
            return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
        }
        let a1 = lerp(p0, p1, t0, t1), a2 = lerp(p1, p2, t1, t2), a3 = lerp(p2, p3, t2, t3)
        return lerp(lerp(a1, a2, t0, t2), lerp(a2, a3, t1, t3), t1, t2)
    }

    /// 按粗细把中心线外扩成封闭形状：左右两条边，头部半圆，尾部收尖
    static func outline(_ c: [(p: CGPoint, w: Double)], _ halfWidth: (Double) -> CGFloat) -> CGPath {
        let n = c.count
        var left: [CGPoint] = [], right: [CGPoint] = []
        var tx: CGFloat = 1, ty: CGFloat = 0
        for j in 0..<n {
            let a = c[max(0, j - 1)].p, b = c[min(n - 1, j + 1)].p
            let dx = b.x - a.x, dy = b.y - a.y, l = hypot(dx, dy)
            if l > 1e-6 { tx = dx / l; ty = dy / l }
            let h = halfWidth(c[j].w)
            left.append(CGPoint(x: c[j].p.x - ty * h, y: c[j].p.y + tx * h))
            right.append(CGPoint(x: c[j].p.x + ty * h, y: c[j].p.y - tx * h))
        }
        let path = CGMutablePath()
        path.move(to: left[0])
        for q in left.dropFirst() { path.addLine(to: q) }
        let head = c[n - 1].p
        let a0 = atan2(left[n - 1].y - head.y, left[n - 1].x - head.x)
        path.addArc(center: head, radius: halfWidth(c[n - 1].w), startAngle: a0, endAngle: a0 - .pi, clockwise: true)   // 朝前的半圆
        for q in right.reversed() { path.addLine(to: q) }
        path.closeSubpath()
        return path
    }
}

/// 按屏幕刷新率回调（ProMotion 屏上 120Hz），激光笔才跟得上光标；找不到屏幕时退回 60Hz 定时器
final class FrameTicker: NSObject {
    private var link: CADisplayLink?
    private var timer: Timer?
    private let onFrame: () -> Void

    init(screen: NSScreen?, onFrame: @escaping () -> Void) {
        self.onFrame = onFrame
        super.init()
        if let screen {
            let l = screen.displayLink(target: self, selector: #selector(frame(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            l.add(to: .main, forMode: .common)
            link = l
        } else {
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.onFrame() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    @objc private func frame(_ l: CADisplayLink) { onFrame() }

    func stop() {
        link?.invalidate(); link = nil
        timer?.invalidate(); timer = nil
    }
}

/// 菜单里的灵敏度滑杆：从“低”拖到“高”，拖动时即时生效，下面一行说明当前档位
final class SensitivityView: NSView {
    private let slider: NSSlider
    private let hint = NSTextField(labelWithString: "")
    private let onChange: (Double) -> Void

    init(onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        slider = NSSlider(value: PointerSensitivity.value, minValue: 0, maxValue: 1, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 74))
        let title = NSTextField(labelWithString: L.t("sensitivity.title"))
        title.font = .menuFont(ofSize: 0)
        title.frame = NSRect(x: 20, y: 50, width: 240, height: 18)
        let low = NSTextField(labelWithString: L.t("sensitivity.low")), high = NSTextField(labelWithString: L.t("sensitivity.high"))
        for l in [low, high, hint] { l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor }
        low.frame = NSRect(x: 20, y: 27, width: 16, height: 16)
        high.frame = NSRect(x: 246, y: 27, width: 16, height: 16)
        slider.frame = NSRect(x: 38, y: 24, width: 204, height: 22)
        slider.numberOfTickMarks = 11
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changed)
        hint.frame = NSRect(x: 20, y: 4, width: 250, height: 16)
        hint.stringValue = PointerSensitivity.label(slider.doubleValue)
        [title, low, high, slider, hint].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        hint.stringValue = PointerSensitivity.label(slider.doubleValue)
        onChange(slider.doubleValue)
    }
}

/// 激光笔亮着时画的形状：勾、叉、箭头。只用几何（折线化以后数笔画、量角度和长短），不调模型、不花时间。
/// 宁缺毋滥：认错比不认糟（用户画了个圈却写成“画了个勾”），拿不准就返回 nil，照旧写“指向”。
/// 坐标是屏幕 point，y 朝下（CG 全局坐标）。
/// - 勾：先往下（或右下）一小笔，再往右上一长笔（长的是短的 1.3~6 倍），只有这两笔；
/// - 叉：两条斜线（与水平成 25°~65°，一正一反）、中间一笔过渡，两条斜线在各自中段相交、长短差不多；
/// - 箭头：一长笔（箭杆）到箭尖，然后在箭尖后面画两根倒刺（和箭杆反方向成 15°~65°，左右各一根，各长箭杆的 12%~60%），
///   中间可以回到箭尖；指的地方是箭尖（不是轨迹中心）。
enum GestureShape: String, Codable {
    case check, cross, arrow

    struct Match { var shape: GestureShape; var anchor: CGPoint?; var vertices: [CGPoint] }

    static func classify(_ raw: [CGPoint]) -> Match? {
        let pts = resample(raw, step: 3)
        guard pts.count >= 8 else { return nil }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let diag = hypot(xs.max()! - xs.min()!, ys.max()! - ys.min()!)
        guard diag >= 40, diag <= 1200 else { return nil }
        var v = rdp(pts, epsilon: max(5, 0.07 * diag))
        let total = zip(v, v.dropFirst()).reduce(CGFloat(0)) { $0 + dist($1.0, $1.1) }
        v = mergeShort(v, minLength: max(8, 0.06 * total))
        // 折线和原轨迹要贴得够紧：拐弯处圆得太厉害（画圈、绕弯）的不认
        guard maxDeviation(pts, v) <= max(8, 0.12 * diag) else { return nil }
        if let m = check(v) { return m }
        if let m = cross(v) { return m }
        if let m = arrow(v) { return m }
        return nil
    }

    // MARK: 各个形状

    static func check(_ v: [CGPoint]) -> Match? {
        guard v.count == 3 else { return nil }
        let a = v[0], b = v[1], c = v[2]
        let l1 = dist(a, b), l2 = dist(b, c)
        guard l1 >= 12, l2 >= 1.3 * l1, l2 <= 6 * l1, c.y < a.y else { return nil }
        let down = deg(atan2(b.y - a.y, b.x - a.x))   // 往下为正：30°（右下）~110°（略偏左往下）
        let up = deg(atan2(b.y - c.y, c.x - b.x))     // 往右上：与水平成 25°~80°
        guard (30...110).contains(down), (25...80).contains(up) else { return nil }
        return Match(shape: .check, anchor: nil, vertices: v)
    }

    static func cross(_ v: [CGPoint]) -> Match? {
        guard v.count == 4 else { return nil }
        let s1 = (v[0], v[1]), s3 = (v[2], v[3])
        let l1 = dist(s1.0, s1.1), l3 = dist(s3.0, s3.1), l2 = dist(v[1], v[2])
        guard min(l1, l3) >= 30, max(l1, l3) <= 1.8 * min(l1, l3), l2 <= 1.5 * max(l1, l3) else { return nil }
        func slope(_ s: (CGPoint, CGPoint)) -> (angle: Double, sign: CGFloat) {
            let dx = s.1.x - s.0.x, dy = s.1.y - s.0.y
            return (deg(atan(abs(dy) / max(abs(dx), 1e-6))), (dx * dy).sign == .minus ? -1 : 1)
        }
        let a1 = slope(s1), a3 = slope(s3)
        guard (25...65).contains(a1.angle), (25...65).contains(a3.angle), a1.sign != a3.sign else { return nil }
        guard let (t1, t3) = intersect(s1.0, s1.1, s3.0, s3.1), (0.2...0.8).contains(t1), (0.2...0.8).contains(t3) else { return nil }
        return Match(shape: .cross, anchor: nil, vertices: v)
    }

    static func arrow(_ v: [CGPoint]) -> Match? {
        guard (4...6).contains(v.count) else { return nil }
        let tail = v[0], tip = v[1]
        let L = dist(tail, tip)
        guard L >= 60 else { return nil }
        let u = CGVector(dx: (tip.x - tail.x) / L, dy: (tip.y - tail.y) / L)
        var barbs: [CGPoint] = []
        for k in 2..<v.count {
            let p = v[k], d = dist(p, tip)
            guard d <= 0.6 * L, dist(v[k - 1], p) <= 0.75 * L else { return nil }   // 箭头都在箭尖附近，每笔比箭杆短得多
            if d < 0.12 * L { continue }                                             // 回到箭尖
            let along = (p.x - tip.x) * u.dx + (p.y - tip.y) * u.dy
            guard along < 0 else { return nil }                                      // 倒刺在箭尖后面
            let ang = deg(acos(min(1, max(-1, -along / d))))                         // 和箭杆反方向的夹角
            guard (15...65).contains(ang) else { return nil }
            barbs.append(p)
        }
        guard barbs.count == 2 else { return nil }
        func side(_ p: CGPoint) -> CGFloat { u.dx * (p.y - tip.y) - u.dy * (p.x - tip.x) }
        guard side(barbs[0]) * side(barbs[1]) < 0 else { return nil }                // 左右各一根
        let headMax = barbs.map { dist($0, tip) }.max()!
        guard L >= 1.6 * headMax else { return nil }
        return Match(shape: .arrow, anchor: tip, vertices: v)
    }

    // MARK: 工具

    static func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }
    static func deg(_ r: CGFloat) -> Double { Double(r) * 180 / .pi }

    /// 按弧长每 step pt 取一个点（采样快慢不影响折线化）
    static func resample(_ p: [CGPoint], step: CGFloat) -> [CGPoint] {
        guard var prev = p.first else { return [] }
        var out = [prev], acc: CGFloat = 0
        for q in p.dropFirst() {
            var d = dist(prev, q)
            var from = prev
            while acc + d >= step {
                let f = (step - acc) / d
                let n = CGPoint(x: from.x + (q.x - from.x) * f, y: from.y + (q.y - from.y) * f)
                out.append(n)
                d -= step - acc; acc = 0; from = n
            }
            acc += d
            prev = q
        }
        if let l = p.last, dist(out.last!, l) > 0.5 { out.append(l) }
        return out
    }

    /// Ramer–Douglas–Peucker：折线化，保留拐角
    static func rdp(_ p: [CGPoint], epsilon e: CGFloat) -> [CGPoint] {
        guard p.count > 2 else { return p }
        var keep = Array(repeating: false, count: p.count)
        keep[0] = true; keep[p.count - 1] = true
        var stack = [(0, p.count - 1)]
        while let (i, j) = stack.popLast() {
            guard j > i + 1 else { continue }
            var best = 0.0 as CGFloat, k = i
            for m in (i + 1)..<j {
                let d = segmentDistance(p[m], p[i], p[j])
                if d > best { best = d; k = m }
            }
            if best > e { keep[k] = true; stack.append((i, k)); stack.append((k, j)) }
        }
        return p.indices.filter { keep[$0] }.map { p[$0] }
    }

    /// 去掉太短的一笔（手抖、停笔时的小钩）：两端合成一点；在头尾的直接去掉
    static func mergeShort(_ v0: [CGPoint], minLength m: CGFloat) -> [CGPoint] {
        var v = v0
        while v.count > 2 {
            guard let i = (0..<(v.count - 1)).min(by: { dist(v[$0], v[$0 + 1]) < dist(v[$1], v[$1 + 1]) }),
                  dist(v[i], v[i + 1]) < m else { break }
            if i == 0 { v.remove(at: 0) } else if i + 1 == v.count - 1 { v.remove(at: i + 1) } else {
                v[i] = CGPoint(x: (v[i].x + v[i + 1].x) / 2, y: (v[i].y + v[i + 1].y) / 2)
                v.remove(at: i + 1)
            }
        }
        return v
    }

    /// 原轨迹离折线最远多少
    static func maxDeviation(_ p: [CGPoint], _ v: [CGPoint]) -> CGFloat {
        guard v.count >= 2 else { return .infinity }
        return p.map { q in zip(v, v.dropFirst()).map { segmentDistance(q, $0.0, $0.1) }.min()! }.max() ?? 0
    }

    static func segmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
        guard l2 > 1e-9 else { return dist(p, a) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2))
        return dist(p, CGPoint(x: a.x + t * dx, y: a.y + t * dy))
    }

    /// 两条线段相交处在各自上的位置（0~1）；不相交返回 nil
    static func intersect(_ p: CGPoint, _ p2: CGPoint, _ q: CGPoint, _ q2: CGPoint) -> (CGFloat, CGFloat)? {
        let r = CGPoint(x: p2.x - p.x, y: p2.y - p.y), s = CGPoint(x: q2.x - q.x, y: q2.y - q.y)
        let den = r.x * s.y - r.y * s.x
        guard abs(den) > 1e-9 else { return nil }
        let t = ((q.x - p.x) * s.y - (q.y - p.y) * s.x) / den
        let u = ((q.x - p.x) * r.y - (q.y - p.y) * r.x) / den
        guard (0...1).contains(t), (0...1).contains(u) else { return nil }
        return (t, u)
    }
}
