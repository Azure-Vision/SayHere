import AppKit
import QuartzCore

/// Colors available for the laser pointer and marks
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

    /// The trail's core: the same color, toward white
    var core: NSColor { color.blended(withFraction: 0.78, of: .white) ?? .white }

    var name: String { L.t("color." + rawValue) }

    /// The small color swatch in the menu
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

/// Wiggle-to-point sensitivity. The slider goes from 0 (least sensitive, needs a vigorous back-and-forth) to 1 (most sensitive), default in the middle at 0.5.
/// Slider 0–1 maps to internal strength 0–1.5: in 2026-11 the range was extended at the sensitive end (feedback: even the old maximum wasn't sensitive enough),
/// so the old maximum now sits at 2/3 of the slider; the default went from the old 0.5 to 0.75 (the slider's middle).
/// Each threshold is linearly interpolated between four reference points (strength 0 / 0.5 / 1 / 1.5).
enum PointerSensitivity {
    static let maxStrength = 1.5
    static let defaultValue = 0.5

    /// Slider value 0–1
    static var value: Double {
        get {
            let d = UserDefaults.standard
            if let v = d.object(forKey: "pointerSensitivity2") as? Double { return min(1, max(0, v)) }
            // Saved by older versions (strength 0–1): converted to the new slider so the feel the user tuned stays the same
            if let v = d.object(forKey: "pointerSensitivity") as? Double { return min(1, max(0, v)) / maxStrength }
            switch d.string(forKey: "pointerSensitivity") {   // Even older versions saved one of three levels
            case "low": return 0
            case "medium": return 0.5 / maxStrength
            case "high": return 1 / maxStrength
            default: return defaultValue
            }
        }
        set { UserDefaults.standard.set(min(1, max(0, newValue)), forKey: "pointerSensitivity2") }
    }

    /// Slider value → internal strength 0–1.5
    static func strength(_ v: Double) -> Double { min(1, max(0, v)) * maxStrength }

    /// Level name shown to people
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
        var activity: ClosedRange<Double>    // Distance moved in 1.2 s (pt): from first response to full
        var passes: ClosedRange<Double>      // Distance ÷ trail extent: how many times it passed over the same spot (straight move = 1); decides it when the extent is large
        var reversals: ClosedRange<Double>   // Direction reversals
        var wiggleExponent: Double           // Exponent of the "circling in place" ratio; larger is stricter
    }

    private static let anchors: [Params] = [
        Params(activity: 80...450, passes: 2.2...3.2, reversals: 1.5...3.5, wiggleExponent: 2),     // Strength 0
        Params(activity: 30...220, passes: 1.6...2.4, reversals: 0.5...2.5, wiggleExponent: 1.5),   // 0.5
        Params(activity: 20...150, passes: 1.3...1.9, reversals: 0.3...1.8, wiggleExponent: 1),     // 1 (the old maximum)
        Params(activity: 12...100, passes: 1.25...1.75, reversals: 0.2...1.5, wiggleExponent: 0.8),  // 1.5
    ]

    /// Internal strength (0–1.5, see strength) → thresholds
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

/// The "point with the mouse" gesture: wiggling or circling somewhere while talking.
///
/// Samples the pointer position every frame and looks at the last 1.2 s of trail:
/// - how far it moved (distance): the more, the clearer;
/// - back-and-forth: how much of the distance was circling in place (1 - start-to-end distance / distance); a straight move is close to 0;
/// - direction reversals (with 10 pt hysteresis, so hand tremor doesn't count);
/// - concentrated in one spot: a small extent, or a large one passed over several times in the same place (distance ÷ extent): vigorous wide wiggles, slow wide
///   back-and-forth sweeps and big circles count too; only sweeping across most of the screen (> 900 pt) gradually stops counting;
/// - symmetric back-and-forth: both directions about equally fast (reading line by line moves slowly right and flicks back, which doesn't count).
/// Multiplied together they give a strength of 0–1 (thresholds depend on sensitivity), then smoothed (quick to rise, slow to fall); once lit it's kept by a more sensitive standard.
/// High enough strength counts as "pointing here" (the laser lights up); stopping (barely moving within 0.25 s) or the strength falling records a "pointing" event (a screenshot follows).
/// After stopping, judging starts over, so wiggling again lights it right away.
/// Screenshots and the laser match one to one: only a gesture where the laser lit up records "pointing", counted from the moment it lit, and it's still lit at the moment of the screenshot (see laserOn).
/// Feedback (ndt3): after a light wiggle, the strength only got high enough once the move-in part slid out of the window; it was judged lit and stopped in the same frame,
/// so the laser never drew a single frame, yet a screenshot was taken anyway
final class PointingTracker {
    struct Sample { var t: Double; var p: CGPoint }

    /// Smoothed strength 0–1
    private(set) var level: Double = 0
    /// Whether it's judged as "pointing here" (a screenshot will be taken)
    private(set) var isPointing = false
    /// Pointing, and the trail still looked like pointing within the last 0.3 s (goes dark immediately once it turns into moving elsewhere, without waiting for the strength to fall)
    var isShowing: Bool { isPointing && (lastT ?? 0) - lastStrongT < 0.3 }
    /// Whether the laser should be lit: the overlay (while recording, and the try area in Settings) draws only by this, and "pointing" is recorded only from gestures where it lit up:
    /// if the user sees the laser, they know a screenshot will be taken here, and if not, none will be. Read after step every frame.
    /// isShowing, or this lighting started less than minShown seconds ago (finishes lighting even if the gesture already ended: a flash of one or two frames goes unnoticed, yet the screenshot would be taken).
    /// Goes dark at once on mouse-down (click, drag) or when recording ends (reset(final:))
    var laserOn: Bool { isShowing || (lastT ?? 0) < holdUntil }
    /// Once lit, the laser stays lit at least this long (seconds)
    static let minShown = 0.4
    /// If the hand had already stopped this long (seconds) when the threshold was reached, it doesn't count (see step)
    static let staleOnset = 0.15
    /// When the laser has to go dark immediately (overlay closed at recording end, mouse pressed) it can't finish minShown: record only if it was lit at least this long (faded in to 95%)
    static let minShownAtEnd = 0.15
    var sensitivity = PointerSensitivity.value

    private var samples: [Sample] = []
    /// Pointer positions of the last traceSpan seconds: only for recognizing "just flung here" (see Approach). Not cleared by reset: when the pointer is flung over from another screen,
    /// the fling happens on a screen that isn't recorded (reset every frame), and must still be visible
    private var trace: [Sample] = []
    static let traceSpan = 3.5
    /// The most recent "fling": where a fast long move of a few hundred pt (to another screen, to the other side of the screen) stopped.
    /// User interviews: a fling often overshoots, then corrects back and forth near the target a few times, and those corrections look like wiggling; this used to light the laser and take a screenshot.
    /// For a while after a fling (approachGate): judging only looks at the trail after the fling (the fling itself isn't counted in the distance), and lights up only if it clearly keeps wiggling
    /// (back and forth 3+ times with each pass about the same size, or circling steadily in one direction, see keepsWiggling); a few corrections, each smaller than the last, don't light it.
    /// The pointer coming in from another screen, or jumping far in one frame (an app moved the pointer), also counts as just flung: judging starts over
    /// start: when the fling began; speed: the fling's average speed (pt/s, over its fastest part; used to judge "stopped")
    struct Approach { var end: Double; var p: CGPoint; var length: Double; var dir: CGVector; var start: Double = 0; var speed: CGFloat = 0 }
    private(set) var approach: Approach?
    /// The latest fast straight move (not yet confirmed as stopped): recognizing the fling and confirming the stop are separate. For a move that slows gradually (trackpad inertia, ease-out),
    /// by the time it's below 30% of the average speed the last 0.5 s no longer covers 250 pt, so requiring both "250 pt straight in 0.5 s" and "already stopped" in the same frame would never match.
    /// Remember it (valid for settleSpan seconds after it was last seen), and pin its landing point as approach once it stops or turns back
    private var candidate: Approach?
    private var candidateSeen = -Double.infinity
    static let settleSpan = 1.0
    private var liftedApproachEnd = -Double.infinity   // The fling that no longer counts as "just flung" (the same fling isn't recognized again)
    private var shadowLevel: Double = 0   // Strength computed over the whole window during approachGate (see step)
    private var wasGated = false
    private var afterApproach = false   // This gesture lit up after a fling: the trail starts where the fling ended, so there's no "move-in part" at the start to remove
    private var wasOffDisplay = false
    /// Fling: moved 250 pt or more in a straight line within 0.5 s (start-to-end ≥ 95% of the distance: chords of circles and wide loops don't count)
    static let runMin: CGFloat = 250
    static let runWindow = 0.5
    static let runStraightness: CGFloat = 0.95
    /// Jumped this far in one frame and faster than jumpSpeed (pt/s): not moved by hand (an app moved the pointer, a screen switch). A stalled frame (long interval) doesn't count
    static let jumpMin: CGFloat = 150
    static let jumpSpeed: CGFloat = 15000
    /// How long after a fling the stricter standard applies (after that the fling is long gone from the window)
    static let approachGateSpan = 2.0
    /// For self-tests and comparing re-run recordings: false = don't recognize "just flung" (the behavior before this change)
    static var approachGuard = true
    private var gesture: [(t: Double, p: CGPoint, w: Double)] = []
    /// Cumulative distance of gesture from the first point to each point: when judging "slowed down", each frame looks only at the latest stretch instead of recomputing the whole trail
    private var gestureLen: [Double] = []
    private var gestureStart: Double = 0
    private var lastT: Double?
    private var armed = true          // After a gesture ends, the next can start only once the strength falls (or the place changes)
    private var lastCenter: CGPoint?
    private var lastStrongT: Double = 0   // The last time the trail clearly looked like pointing
    private var strongBox: CGRect?        // The area the pointer covered during this gesture (at the moments it clearly looked like pointing)
    private var leavingSince: Double?     // Since when it seems to be moving elsewhere (only counts as really moved away after 0.2 s)
    private var slowSince: Double?        // Since when it has slowed down (only counts after 0.1 s: right when vigorous wiggling turns gentle, the average still carries the earlier wide wiggles)
    /// For debugging: when the last onset was judged
    private(set) var lastOnsetT: Double?
    private var shown: [ClosedRange<Double>] = []  // The stretches of this gesture when the laser was lit (isShowing) (empty if never lit; it may have gone dark for a while in between)
    private var wasShowing = false
    private var holdUntil = -Double.infinity      // The laser stays lit at least until this time (minShown seconds after lighting up)
    /// For debugging and self-tests: gestures that crossed the threshold but whose laser never lit (the hand had already stopped, ending in the same frame as the onset),
    /// or that hadn't been lit long enough when recording ended; these aren't recorded. Arguments are the gesture's start and end times
    var onUnshown: ((_ start: Double, _ end: Double) -> Void)?
    /// A gesture that ended by itself (stopped, moved away…) with the laser lit for less than minShownAtEnd: not recorded yet; the laser goes on to finish minShown, and it's recorded once lit for minShownAtEnd;
    /// if the mouse is pressed or recording ends before that (the laser goes dark at once), it isn't recorded: a laser that goes dark after a moment goes unnoticed by the user
    private var pending: Gesture?
    /// One recorded "pointing". at: where it's recorded as pointing (screenshot center, where UI elements are read); usually center, the arrow tip when an arrow was drawn
    struct Gesture { var start: Double; var end: Double; var center: CGPoint; var path: [[Double]]; var shape: GestureShape?; var at: CGPoint }
    /// Called together with onGesture, additionally carrying the drawn shape (check, cross, arrow; nil if unrecognized) and the position to record
    var onPoint: ((Gesture) -> Void)?
    private func emit(_ g: Gesture) {
        onGesture?(g.start, g.end, g.center, g.path)
        onPoint?(g)
    }

    let window = 1.2
    /// Slow, wide back-and-forth (about 0.6 s per pass) only has two passes in 1.2 s, so also look at the last 2 s
    let longWindow = 2.0
    let onThreshold = 0.4
    let offThreshold = 0.15

    /// One "pointing" ended: start/end time, (weighted) center, trail [[t, x, y]] (global coordinates, in points)
    var onGesture: ((_ start: Double, _ end: Double, _ center: CGPoint, _ path: [[Double]]) -> Void)?

    /// Clear the trail (on click, scroll, mouse held): a gesture in progress ends here and is recorded; the laser finishes minShown and then fades out.
    /// hard: also reset the strength (when recording starts); final: the laser goes dark at once (overlay closed at recording end; mouse pressed: the laser shouldn't keep
    /// following during a click or drag), and gestures not yet lit for minShownAtEnd aren't recorded
    func reset(hard: Bool = false, final: Bool = false) {
        samples = []
        if isPointing { finishGesture(at: lastT ?? 0, final: final) }
        if final || hard {
            holdUntil = -.infinity
            if let p = pending { pending = nil; onUnshown?(p.start, p.end) }   // Went dark before it was lit long enough: not recorded
        }
        if hard {
            level = 0; lastT = nil; shown = []; wasShowing = false
            trace = []; approach = nil; liftedApproachEnd = -.infinity; wasOffDisplay = false
            candidate = nil; candidateSeen = -.infinity
        }
    }

    /// Called once per frame. onDisplay: whether the pointer is on the display being recorded (if not, no judging and no lighting: it wouldn't make a screenshot anyway; back on this display, judging starts over, see Approach)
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
            // Came in from another screen or jumped far in one frame: the earlier trail doesn't count (nor does the jump count toward the gesture in progress); judging starts over from here
            if isPointing { finishGesture(at: lastT ?? t) }
            samples = []
            level = 0
            armed = true
            wasOffDisplay = false
            let d = from.map { CGVector(dx: p.x - $0.x, dy: p.y - $0.y) } ?? CGVector(dx: 1, dy: 0)
            approach = Approach(end: t, p: p, length: Double(max(Self.runMin, from.map { hypot(p.x - $0.x, p.y - $0.y) } ?? 0)),
                                dir: Self.unit(d))
        }
        // Just flung here: note where the fling stopped (updated to the farthest point every frame during the fling)
        if Self.approachGuard {
            if let run = Self.ballisticRun(trace) {
                // The same fling (same start time): keep its fastest speed
                if let c = candidate, abs(c.start - run.start) < 1e-9 { var r = run; r.speed = max(r.speed, c.speed); candidate = r } else { candidate = run }
                candidateSeen = t
            }
            if let c = candidate {
                if t - candidateSeen > Self.settleSpan { candidate = nil }
                else if let a = Self.settled(c, trace), a.end > liftedApproachEnd, a.end >= (approach?.end ?? -.infinity) {
                    // For a fling whose landing point is already pinned: only move the landing point if it advanced another 30 pt or more (the decelerating tail is still sliding forward);
                    // the component of a wiggle along the fling direction would keep moving the "farthest point", each move restarting the gate's back-and-forth count, so a gentle wiggle could never count enough (measured in review)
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
        // Just flung here (approachGate): the fling isn't counted, only what came after. Not removed from samples:
        // for wide sweeps right after the fling (approachGate stops applying at once), the earlier passes still count
        let gate = isPointing ? nil : approachGate(t)
        let view = gate.map { g in samples.filter { $0.t >= g.end } } ?? samples
        let recent = Array(view.drop { t - $0.t > window })

        // Once lit, keep it by a more sensitive standard: people's motions tend to get bigger and slower after wiggling for a while, and it mustn't suddenly cut out because of that
        // (up to strength 1 as before: +0.3, capped at 1; the higher levels are loose enough already and keep their values)
        let s = PointerSensitivity.strength(sensitivity)
        let k = PointerSensitivity.params(isPointing ? max(s, min(1, s + 0.3)) : s)
        let rawShort = Self.rawIntensity(recent, k)
        let raw = max(rawShort, Self.rawIntensity(view, k, scale: longWindow / window))
        // "Still looked like pointing recently" uses only the 1.2 s window: leftover wiggles in the 2 s window would make the move elsewhere look like pointing too
        let leaving = isLeaving(t)
        leavingSince = leaving ? (leavingSince ?? t) : nil
        if isPointing, rawShort >= 0.2, !leaving {
            lastStrongT = t
            // Don't grow the area during a straight run, or it would keep chasing the departing pointer and never judge "left"
            if !isStraightRun(t) { strongBox = strongBox?.union(CGRect(origin: p, size: .zero)) }
        }
        let tau = raw > level ? 0.08 : 0.3
        level += (raw - level) * (1 - exp(-dt / tau))
        if level < 0.002 { level = 0 }
        // While the fling isn't counted, also compute a strength over the whole window (the algorithm before this change): for wide sweeps right after a fling it takes over as soon as approachGate
        // stops applying, so it doesn't light up late just because it briefly looked only at what came after the fling
        if gate != nil {
            let full = max(Self.rawIntensity(Array(samples.drop { t - $0.t > window }), k), Self.rawIntensity(samples, k, scale: longWindow / window))
            shadowLevel += (full - shadowLevel) * (1 - exp(-dt / (full > shadowLevel ? 0.08 : 0.3)))
        } else {
            if wasGated, !isPointing { level = max(level, shadowLevel) }
            shadowLevel = level
        }
        wasGated = gate != nil

        if !armed, level < 0.3 || (lastCenter.map { hypot($0.x - p.x, $0.y - p.y) > 150 } ?? true) { armed = true }
        // Just flung here and only a few corrections after: don't light up (level is still computed, so it lights as soon as the wiggling is enough)
        if !isPointing, armed, level >= onThreshold, gate?.wiggling() ?? true {
            // The trail starts where it really began moving (the start of the window may have a still stretch)
            let s0 = recent.firstIndex { hypot($0.p.x - recent[0].p.x, $0.p.y - recent[0].p.y) > 3 }.map { max(0, $0 - 1) } ?? 0
            // When the threshold was reached the hand had already stopped (the pointer barely moved in the last 0.15 s), or had slowed down long ago and stopped going back and forth (over staleOnset
            // seconds): don't light, don't record, start over as after a stop. Sometimes the strength reaches the threshold because the fast move-in part slid out of the window, and the small remainder
            // looks "concentrated in one spot" (ndt3): lighting up then would show the laser after the hand stopped, and the user wouldn't feel they were pointing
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
            // Lit up after a fling: the fling no longer counts from here on (while lit, strength is over the whole window, and including the fling would look like "moving", splitting the gesture in two)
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
            // Stopped: barely moved in the last 0.25 s
            let still = samples.filter { t - $0.t <= 0.25 }
            let moved = zip(still, still.dropFirst()).map { hypot($1.p.x - $0.p.x, $1.p.y - $0.p.y) }.reduce(0, +)
            // Stopping or moving elsewhere both end a gesture: clear the window and start judging again,
            // otherwise leftover wiggles in the window keep the strength from falling (wiggling again won't light it, or the move away stays lit too)
            // Moving away only counts after 0.2 s: during vigorous wiggles, an occasional swing out of the area that comes straight back doesn't count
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
        // Whether the laser is lit this frame (the overlay draws by laserOn after step). If the gesture ended in the same frame it started, it's no longer pointing here: not lit for a single frame
        if isShowing {
            if shown.isEmpty { holdUntil = t + Self.minShown }
            // Time jumping back (the try area used the wall clock before) mustn't crash: the end is never before the start
            if wasShowing, let r = shown.last { shown[shown.count - 1] = r.lowerBound...max(r.lowerBound, t) } else { shown.append(t...t) }
        }
        wasShowing = isShowing
        // The gesture held back earlier has now been lit long enough (the laser is still lit this frame): record it
        if let p = pending, t - p.start >= Self.minShownAtEnd {
            pending = nil
            emit(p)
        }
    }

    /// Moving elsewhere: the last 0.3 s was basically straight, covered 120 pt or more, and has left this gesture's area (a pass of a wide sweep stays inside it and doesn't count)
    private func isLeaving(_ t: Double) -> Bool {
        guard isPointing, let box = strongBox, let p = samples.last?.p, isStraightRun(t) else { return false }
        let margin = max(60, 0.25 * max(box.width, box.height))
        return !box.insetBy(dx: -margin, dy: -margin).contains(p)
    }

    /// The last 0.3 s was basically straight and covered 120 pt or more
    private func isStraightRun(_ t: Double) -> Bool {
        let last = samples.drop { t - $0.t > 0.3 }
        guard let a = last.first, let b = last.last else { return false }
        let length = zip(last, last.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.p.x - $1.0.p.x, $1.1.p.y - $1.0.p.y) }
        let net = hypot(b.p.x - a.p.x, b.p.y - a.p.y)
        return net > 120 && net > 0.85 * length
    }

    /// The period after a fling where only the post-fling trail counts and it must clearly keep wiggling to light up: returns when the fling ended, and whether it's clearly wiggling since.
    /// It ends once the pointer leaves the correction range after the fling (max(150 pt, 60% of the fling distance): wide sweeps back along the path, moving on elsewhere), or after approachGateSpan seconds
    /// wiggling is computed only when the threshold is reached and lighting has to be decided (every frame would be too costly: up to 2 s, 240 points after the fling)
    private func approachGate(_ t: Double) -> (end: Double, wiggling: () -> Bool)? {
        guard let a = approach else { return nil }
        // No longer applies: drop this fling's candidate too (otherwise continued movement nudging the landing point forward would be recognized as just flung again)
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

    /// Whether it clearly keeps wiggling after the fling (not just a few overshoot corrections): looks at back-and-forth along the fling direction and perpendicular to it (10 pt hysteresis);
    /// corrections get smaller each time (each about half the previous one), while wiggle passes are about the same size. Only completed passes count (the last one is still in progress):
    /// - 3+ back-and-forths in one direction, with the last completed pass at least 85% of the one before (the first pass is the pull-back from the overshoot and isn't compared);
    /// - or circling: turning steadily in one direction for more than 3/4 of a turn (corrections zigzag, turning positive then negative, adding up to little;
    ///   the pull-back turn after an overshoot counts as half a turn at most). h2s7: moved up from below and immediately circled the body text; it must light up before the circle is done.
    /// Corrections are mostly one or two pull-backs along the fling direction; a diagonal fling reverses x and y together, so it doesn't go by x and y
    static func keepsWiggling(_ post: [CGPoint], along d: CGVector) -> Bool {
        let u = post.map { $0.x * d.dx + $0.y * d.dy }, v = post.map { -$0.x * d.dy + $0.y * d.dx }
        let eu = Array(excursions(u).dropLast()), ev = Array(excursions(v).dropLast())   // Completed passes; one reversal between every two
        func steady(_ e: [CGFloat]) -> Bool {
            if e.count == 2 { return e[1] >= 0.6 * e[0] }
            // Compare the last two passes: corrections shrink to 45%–80% of the previous one each time; wiggle passes are about the same size (a gentle wiggle that gradually shrinks only shrinks a little each pass)
            guard e.count >= 3 else { return false }
            return e[e.count - 1] >= 0.85 * e[e.count - 2]
        }
        if eu.count >= 3, steady(eu) { return true }
        if ev.count >= 3, steady(ev) { return true }
        // Diagonal wiggles (about 45° to the fling direction): projected on each axis only ~70% is left, too little to count for small gentle wiggles, so look again along the wiggle's principal direction
        if let a = principalAxis(post) {
            let ep = Array(excursions(post.map { $0.x * a.dx + $0.y * a.dy }).dropLast())
            if ep.count >= 3, steady(ep) { return true }
        }
        return abs(turning(post)) >= 1.5 * .pi
    }

    /// The principal direction of a set of points (the direction of maximum covariance); nil with too few points
    static func principalAxis(_ p: [CGPoint]) -> CGVector? {
        guard p.count >= 3 else { return nil }
        let n = CGFloat(p.count)
        let mx = p.reduce(0) { $0 + $1.x } / n, my = p.reduce(0) { $0 + $1.y } / n
        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for q in p { sxx += (q.x - mx) * (q.x - mx); syy += (q.y - my) * (q.y - my); sxy += (q.x - mx) * (q.y - my) }
        let ang = 0.5 * atan2(2 * sxy, sxx - syy)
        return CGVector(dx: cos(ang), dy: sin(ang))
    }

    /// How much it turned overall (signed, radians): sample the direction every 4 pt and add up the angles between neighbors; U-turns (over 150°) don't count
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

    /// How far each pass of a 1-D sequence went (a new pass only after reversing more than 10 pt; the last pass is counted so far). Empty when the back-and-forth is under 10 pt
    static func excursions(_ v: [CGFloat], hysteresis h: CGFloat = 10) -> [CGFloat] {
        guard let first = v.first else { return [] }
        var dir: CGFloat = 0, extreme = first, start = first
        var lo = first, hi = first
        var out: [CGFloat] = []
        for x in v.dropFirst() {
            if dir == 0 {
                // No direction yet: use the lowest and highest points reached (a gentle ±8 pt wiggle from the middle never gets 10 pt from the start, but its back-and-forth spans 16 pt),
                // and the first pass counts from the other end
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

    /// A "fling" ending at the last point: moved more than runMin in a straight line within runWindow seconds, and reached a new place (the end is far from everywhere the pointer was in the
    /// 2 s before the start: wide wiggles and slow back-and-forth sweeps pausing at each end return to recently visited places on every pass and don't count), and right before it there
    /// wasn't a long move the opposite way (the first pass or two of a wide wiggle).
    /// The end is the point farthest from the start in this stretch (the pull-backs after an overshoot don't count). This is only a "candidate": it becomes approach once it stops or turns back (see settled)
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
        // Right before the fling there was a long fast move the opposite way (each pass of a wide wiggle or sweep: it just turned around): not a fling.
        // Only "just moved a long way the opposite way" counts here: wiggling to point at A and then flinging to B has small wiggles before the fling, so it's still a fling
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

    /// Whether this fling has stopped: the distance moved in the last 0.05 s is below 30% of the fling's average speed (pulling back after turning around also gets this slow).
    /// Once stopped, returns the landing point: the farthest place reached from the fling's start (the slowly decelerating tail and the overshoot count, the pull-back doesn't).
    /// When drawing big circles (radius 240 pt or more), the arc covered in 0.5 s also "moves 250 pt straight" and the first lap always ends somewhere new, but circling keeps moving without slowing,
    /// so it never counts as stopped (measured in review: every frame used to be recognized as "just flung" again, and circles of r250 at 0.8 turns/s no longer lit up);
    /// one that slows down halfway through has turned 60° or more from the fling start to the landing point (it's turning), and doesn't count either
    static func settled(_ c: Approach, _ s: [Sample]) -> Approach? {
        guard let last = s.last, let i0 = s.lastIndex(where: { $0.t <= c.start }) else { return nil }
        var m = s.count - 1, tail: CGFloat = 0
        while m > 0, last.t - s[m - 1].t <= 0.05 {
            tail += hypot(s[m].p.x - s[m - 1].p.x, s[m].p.y - s[m - 1].p.y)
            m -= 1
        }
        let span = last.t - s[m].t
        guard span > 0, tail / CGFloat(span) < 0.3 * c.speed else { return nil }
        // Landing point: the farthest point along the fling direction (pulling back, or flinging back after a U-turn, doesn't count)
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

    /// Slowed down: speed over the last 0.4 s is under 15% of this gesture's earlier average speed (taken as 100 pt/s at most), with no back-and-forth.
    /// After drawing a circle, parking the pointer beside it and nudging it slowly while talking must stop counting as "pointing": the hand hasn't fully stopped ("stopped" needs under 6 pt in 0.25 s),
    /// and the 1.2 s window still holds the circle just drawn, so this stretch used to keep counting and dragged the center onto the button next to it (h2s7: circled the body text, but it was
    /// recognized as "标记为章节" (Mark as chapter) below). Still going back and forth (switched from vigorous to gentle wiggling) doesn't count as slowing down; neither does being lit for less
    /// than 0.4 s (otherwise at low sensitivity it could end in the same frame it lit, with the laser never shown)
    private func isSlowedDown(_ t: Double) -> Bool {
        guard t - gestureStart > 0.8, let onset = lastOnsetT, t - onset >= 0.4,
              gesture.count == gestureLen.count, gesture.count >= 12 else { return false }
        // The last 0.4 s starts at the k-th point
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

    /// This stretch is still going back and forth (gentle wiggling): first apply a 0.1 s moving average, then check that it moved 16 pt or more while start-to-end is under half the distance.
    /// Tremor while the hand rests is mostly 5–11 Hz and leaves almost no distance after 0.1 s averaging; a gentle wiggle (around 2 Hz, ±8 pt or more) still goes back and forth after averaging.
    /// Without averaging first, a 2 pt tremor also covers 16 pt in 0.4 s and would count as still wiggling, so a circle finished and parked on a button would never end.
    /// Nor can it go by the amplitude of the back-and-forth: 0.4 s holds less than one round trip, so the measured amplitude varies with phase and can't be told apart from tremor.
    /// Not countReversals: with less than one round trip the first leg isn't a reversal, so it counts 0
    /// The stretch g[from...]; averaging uses the points of the 0.1 s before it (averaging only within the stretch under-averages its first few points, skewing the start and making the measured "start to end" wrong)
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

    /// Slower than this counts as "slowed down" (pt/s)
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
        // End at the last moment it clearly looked like pointing: the move elsewhere afterwards (e.g. to click the stop button in the menu bar) doesn't count, and the screenshot isn't taken there
        var t = min(now, lastStrongT + 0.15)
        gesture.removeAll { $0.t > t }
        let kept = gesture
        // Also cut the slowed-down stretch at the end (parked beside the finished circle, nudging slowly while talking): the screenshot is taken while still drawing, without catching a hover tooltip
        if let cut = Self.endOfMotion(gesture), cut - gestureStart >= 0.4 {
            t = min(t, cut)
            gesture.removeAll { $0.t > t }
        }
        // The laser never lit (onset and end judged in the same frame), or hadn't been lit long enough when recording ended: not recorded (the user didn't see it, so no screenshot).
        // Lit ones are always recorded, no longer dropped for "under 0.4 s since it started moving": the laser has already lit (for at least minShown), and seeing it without a screenshot wouldn't match
        guard let since = lit.first?.lowerBound, let lastLit = lit.last?.upperBound, !(final && lastLit - since < Self.minShownAtEnd) else {
            if t - gestureStart >= 0.4 { onUnshown?(gestureStart, t) }   // The one that would have been recorded before (anything under 0.4 s wasn't recorded before anyway)
            return
        }
        guard !gesture.isEmpty else { return }   // Can't happen: the onset frame has a point, and the end isn't before the moment it started moving
        // The center is weighted by distance moved: where it moved most is where it points; places where it paused or drifted slowly carry almost no weight.
        // It used to be weighted by strength, which falls slowly (0.3 s), so the stretch parked beside it got even more weight
        // The straight move-in from elsewhere at the start (over 120 pt) doesn't count either: moving onto the body text and then circling, the path getting there isn't pointing
        var lead = 0, run: CGFloat = 0
        // Lit up after a fling: the fling is already out of the trail, so the opening arc of the circle drawn right after must not be taken as the "move-in path" (in h2s7 the center would shift 25 pt)
        for k in 1..<max(1, afterApproach ? 1 : gesture.count) {
            run += hypot(gesture[k].p.x - gesture[k - 1].p.x, gesture[k].p.y - gesture[k - 1].p.y)
            let net = hypot(gesture[k].p.x - gesture[0].p.x, gesture[k].p.y - gesture[0].p.y)
            if net < 0.9 * run { break }
            if run >= 120 { lead = k }
        }
        // Likewise at the end: wiggling and then quickly moving away (to click the menu bar, to another window), the bit before "moved away" is judged still stays in the trail,
        // and being fast it weighs a lot by distance (wiggle ±15 pt, then move sideways 1200 pt, and the center gets dragged out by 100+ pt).
        // If the end keeps moving away from this gesture's center and ends clearly outside the earlier stretch's area, that part doesn't count and the end time moves to before the move-away (see trailingExit)
        // After cutting it may be under 0.4 s (a short vigorous wiggle, then a fling away): cut anyway, the minimum duration was already checked on the whole stretch above; uncut, the move-away would count toward the center
        let exit = Self.trailingExit(gesture, after: lead)
        if exit < gesture.count - 1 {
            // Keep at least 0.2 s for the end time (with only a wiggle or two before moving away, it mustn't be recorded as a two-frame gesture)
            t = max(gesture[exit].t, min(t, gestureStart + 0.2))
            gesture.removeSubrange((exit + 1)...)
        }
        let body = gesture[lead...]
        var wsum = 0.0, cx = 0.0, cy = 0.0
        for (a, b) in zip(body, body.dropFirst()) {
            let w = Double(hypot(b.p.x - a.p.x, b.p.y - a.p.y)) * (a.w + b.w) / 2
            wsum += w; cx += w * Double(a.p.x + b.p.x) / 2; cy += w * Double(a.p.y + b.p.y) / 2
        }
        if wsum < 1e-6 {   // Barely moved (shouldn't happen): fall back to weighting by strength
            wsum = gesture.map(\.w).reduce(0, +)
            cx = gesture.map { Double($0.p.x) * $0.w }.reduce(0, +)
            cy = gesture.map { Double($0.p.y) * $0.w }.reduce(0, +)
        }
        let c = CGPoint(x: cx / wsum, y: cy / wsum)
        // A check, cross or arrow drawn: recognize it after cutting the move-away part (not before: the long stroke of flinging away after wiggling would make the wiggles look like a check's first stroke);
        // the recognized stretch stays in the trail whole (the cuts below for "moved away" and "slowed down" might cut off an arrow's shaft or a check's long stroke, and the screenshot must cover the whole shape)
        let shape = GestureShape.classify(kept.map(\.p))
        let drawn = shape != nil ? kept : gesture
        // Keep one trail point every 0.05 s (always keep the last one: the shape's last stroke mustn't come up short)
        var path: [[Double]] = []
        var lastKept = -Double.infinity
        for (i, g) in drawn.enumerated() where g.t - lastKept >= 0.05 || (shape != nil && i == drawn.count - 1) {
            path.append([g.t, Double(g.p.x), Double(g.p.y)])
            lastKept = g.t
        }
        lastCenter = c
        // Match the times to the laser: start at the moment it lit; the end (the moment of the screenshot) falls while the laser is lit:
        // not before it lit (if the hand had already slowed down at onset, the end gets cut to before lighting); lit throughout the minShown seconds after lighting
        // (when recording ends, only up to the last frame); anything later that falls into a stretch where it went dark in between moves to the last lit moment before that
        var end = max(t, since)
        let held = final ? min(holdUntil, now) : holdUntil
        if end > held, !lit.contains(where: { $0.contains(end) }) {
            end = max(held, lit.last { $0.lowerBound <= end }?.upperBound ?? since)
        }
        // The previously held-back gesture is still pending (its laser kept lighting until now): record it first, so the order stays right
        if let p = pending { pending = nil; emit(p) }
        let g = Gesture(start: since, end: end, center: c, path: path, shape: shape?.shape, at: shape?.anchor ?? c)
        // The laser lit for less than minShownAtEnd before it ended by itself: hold off, and record it once it has stayed lit long enough (see pending)
        if !final, now - since < Self.minShownAtEnd { pending = g; return }
        emit(g)
    }

    /// Which point the move elsewhere at the end starts from (the last point if none).
    /// Relative to this gesture's center (the median of x and y: the move-away part is fast with few points and can't skew it), walking back from the end, it's moving away as long as
    /// later points are farther from the center, up to the point nearest the center; then the end must be clearly outside the earlier stretch's area (expanded by max(20 pt, half the extent)),
    /// and the move-away must be at least 40 pt.
    /// Doesn't check "straight": a diagonal fling to the screen edge slides along the edge for a bit, fling paths are often curved, and tremor and coordinate rounding break straightness checks midway;
    /// while wiggle and circle trails get nearer to and farther from the center, so walking back stops at a turnaround and swallows nothing.
    /// The first pass takes the center as the median of the whole stretch; once the start of the move-away is found, two more passes use the mean position of the earlier stretch
    /// (with a short wiggle and a fling away, the move-away has quite a few points; the median of points on an arc lies on the arc, while the mean is inside the circle)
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
            // Walk back until 3 pt farther than the nearest so far (tremor); the move-away counts from the latest of the points nearest the center (within 3 pt)
            // (moving off along a tangent after a small circle, the points on the circle are all about equally far from the center, and taking the very nearest would go back too early into the circle)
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
        // Moving away goes straight out; both checks below count from the point (a) where it left the earlier stretch's area
        // (k is the point nearest the center; counting from k would include the last half pass of the wiggle, pushing the distance up)
        var a = k
        while a < n, r(a) <= reach { a += 1 }
        // 1. The outward speed mustn't alternate fast and slow: wiggling while drifting elsewhere (wiggling along the drift adds hardly any distance) also gets farther and farther from the center,
        //    but is still pointing. How far it moved outward per 0.05 s; two or more dips below 30% of the median in the middle (with fast ones before and after) count as still wiggling.
        //    Not by duration or average speed: when moving away slowly (300 pt/s) the tracker takes a long time to judge "moved away", leaving a long stretch in the trail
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
        // 2. The distance is at most 1.25× the straight start-to-end distance (wiggling while drifting, or sideways wiggles, add distance); relaxed to 1.4× if the outward speed ever exceeded 400 pt/s:
        //    a curved fling to the screen edge that then slides along the edge adds some distance (sliding along the edge is slow, hence the peak, not the average).
        //    Not compared with "how much farther from the center": moving away perpendicular from one end of the wiggle barely changes the distance to the center at first
        var exitLen: CGFloat = 0
        for q in a..<n { exitLen += hypot(g[q + 1].p.x - g[q].p.x, g[q + 1].p.y - g[q].p.y) }
        let fast = (dr.max() ?? 0) >= 400
        let chord = hypot(g[n].p.x - g[a].p.x, g[n].p.y - g[a].p.y)
        guard exitLen <= (fast ? 1.4 : 1.25) * chord else { return n }
        // Turning all the way is drawing a circle or ellipse, not moving away: drawing 3/4 of a circle from rest, the opening is removed as move-in, and the final arc gets farther and farther from the remaining center.
        // A diagonal fling to the screen edge then sliding along it also turns (up to about 90°), but only at the moment it hits the edge; circling turns evenly all the way.
        // So: turning 120° or more, or 60° or more spread out (no single 0.03 s turn over 40% of the total), counts as circling and isn't cut.
        // Turning angles add up from the displacement direction every 0.03 s (signed, so tremor cancels out); counted from after it left the earlier stretch's area
        // (before that there may be the last half pass of a wiggle followed by a U-turn to move away, and that U-turn doesn't count)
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
                    // U-turns (over 150°) aren't counted: their sign depends on floating-point error, and counting them would make the total flip between 90° and 270°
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

    /// When the slowed-down stretch at the end begins: search backward for the last moment of normal movement (speed from the distance over the preceding 0.1 s, filtering single-frame jumps).
    /// nil when it's still moving at the end
    static func endOfMotion(_ g: [(t: Double, p: CGPoint, w: Double)]) -> Double? {
        guard let first = g.first, let last = g.last, last.t - first.t > 0.3 else { return nil }
        // Speed at each point over the preceding 0.1 s
        var speeds: [Double?] = Array(repeating: nil, count: g.count)
        for i in 1..<g.count {
            var j = i
            while j > 0, g[i].t - g[j - 1].t <= 0.1 { j -= 1 }
            let span = g[i].t - g[j].t
            if span > 0.05 { speeds[i] = length(Array(g[j...i])) / span }
        }
        // The reference speed is the normal-movement speed (75th percentile), not the whole-stretch average: the slow stretch at the end would pull the average down
        let sorted = speeds.compactMap { $0 }.sorted()
        guard !sorted.isEmpty else { return nil }
        let slow = slowSpeed(mean: sorted[min(sorted.count - 1, sorted.count * 3 / 4)])
        guard let i = speeds.lastIndex(where: { ($0 ?? 0) >= slow }), i < g.count - 1 else { return nil }
        // The slowed-down stretch is still going back and forth (switched to gentle wiggling): still pointing, don't cut
        if isBackAndForth(g, from: i) { return nil }
        return g[i].t
    }

    /// How much the recent trail "looks like pointing", 0–1 (unsmoothed)
    /// scale: how many times longer than 1.2 s the window is; the distance and reversal thresholds scale with it ("passes" doesn't: back-and-forth passes grow with time, a straight move is always 1 pass)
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

        let wiggle = Double(1 - net / length)                                         // Ratio of circling in place
        let activity = smoothstep(k.activity.lowerBound * f, k.activity.upperBound * f, Double(length))  // Moved enough
        // Concentrated in one spot: a small extent (< 200–380 pt), or a large one passed over several times in the same place (vigorous wide wiggles, big circles);
        // sweeping across most of the screen doesn't count
        let passes = Double(length / max(span, 12))
        let local = max(1 - smoothstep(200, 380, Double(span)), smoothstep(k.passes.lowerBound, k.passes.upperBound, passes))
            * (1 - smoothstep(900, 1500, Double(span)))
        let back = smoothstep(k.reversals.lowerBound * f, k.reversals.upperBound * f, Double(reversals)) // Has back-and-forth
        // Back-and-forth must be symmetric: reading line by line moves slowly right and flicks back (speeds differ several times over), while wiggles and circles are about equally fast both ways
        let sym = smoothstep(0.18, 0.38, symmetry(s, horizontal: maxX - minX >= maxY - minY))
        return pow(max(0, wiggle), k.wiggleExponent) * activity * local * back * sym
    }

    /// Ratio of the maximum speeds in the two directions along the principal axis (0–1). Speed is taken 3 frames apart to filter single-frame jumps; 1 when barely moving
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

    /// Number of direction reversals in a 1-D sequence; only counts after reversing more than 10 pt (filters tremor)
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


/// On-screen feedback while recording: lets the user know actions were captured, looking the same as the marks in screenshots.
/// - Laser pointer: when judged as pointing (wiggling / circling / moving back and forth in one place), a short thin trail follows the pointer, thickest at the head and tapering behind;
///   it fades in and out smoothly, and while pointing its brightness is steady, varying only slightly with speed (no flicker).
///   Updated every frame at the display's refresh rate; the trail is a shape grown out from a spline and drawn by the GPU (no per-pixel drawing on the main thread, no dropped frames).
/// - Drag (selection): a translucent red line follows, with a hollow circle where it's released, then fades. Clicks aren't recorded, and no mark is drawn for them.
/// Covers the whole recorded display, takes no mouse events and no focus; the whole app is excluded from the screen recording (see ScreenRecorder).
final class PointerOverlay {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "pointerEffect") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "pointerEffect") }
    }
    /// Color of the laser and drag marks (right-click menu → Mouse Pointing → Color, red by default); marks in screenshots use the same color
    static var laser: NSColor { PointerColor.current.color }
    static var laserCore: NSColor { PointerColor.current.core }   // The whitish core at the trail's head
    static var mark: NSColor { PointerColor.current.color.withAlphaComponent(0.95) }

    private let bounds: CGRect          // The recorded display, in CG global coordinates
    private let panel: NSPanel
    private let root = CALayer()
    private let laserGroup = CALayer()
    private let beamGlow = CAShapeLayer()   // A wide, faint glow around the outside
    private let beam = CAShapeLayer()       // The red trail
    private let beamCore = CAShapeLayer()   // The whitish core at the head
    private var trailPoints: [(t: Double, p: CGPoint)] = []
    private var presence: Double = 0        // 0–1: how lit the laser is (fade in / out)
    private var speed: Double = 0           // Pointer speed in pt/s (smoothed)
    private var lastCursor: CGPoint?
    private var lastNow: Double?
    private var drag: (group: CALayer, line: CAShapeLayer, path: CGMutablePath)?
    private let trailLife = 0.25                    // How long the trail is kept at most (seconds)
    private let trailMaxLength: CGFloat = 240       // Maximum trail length in pt: stays short even with vigorous wide wiggles
    /// Turning off "Show laser pointer and click marks" only hides it (the window stays, so the screen recording exclusion stays in effect)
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
        // All three layers are plain filled shapes, no layer shadows: shadow blur is computed separately and drifts from the trail itself during fast moves (faint ghosting)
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

    /// Apply the currently chosen color (changing the color in the menu while recording takes effect immediately)
    func applyColors() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        beamGlow.fillColor = Self.laser.withAlphaComponent(0.13).cgColor
        beam.fillColor = Self.laser.cgColor
        beamCore.fillColor = Self.laserCore.cgColor
        CATransaction.commit()
    }

    /// CG global coordinates → this window's layer coordinates (bottom-left origin)
    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - bounds.minX, y: bounds.maxY - p.y) }

    // MARK: Laser pointer

    /// Called every frame: cursor is the pointer position (CG global coordinates), active is whether it's judged as pointing
    func updateLaser(cursor: CGPoint, active: Bool, now: Double) {
        guard isActive else { return }
        let dt = lastNow.map { min(0.1, max(0, now - $0)) } ?? 0
        lastNow = now
        let p = local(cursor)
        if let lc = lastCursor, dt > 0 {
            speed += (Double(hypot(p.x - lc.x, p.y - lc.y)) / dt - speed) * (1 - exp(-dt / 0.25))
        }
        lastCursor = p
        // Quick to light up (0.05 s), a bit slower to go dark (0.15 s); follows only the stable "pointing or not" state, not the frame-by-frame strength
        presence += ((active ? 1 : 0) - presence) * (dt > 0 ? 1 - exp(-dt / (active ? 0.05 : 0.15)) : 1)
        if !active, presence < 0.01 { presence = 0 }
        if presence > 0.02 { trailPoints.append((now, p)) } else { trailPoints = [] }
        while trailPoints.count > 2, now - trailPoints[1].t > trailLife { trailPoints.removeFirst() }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // A bit brighter when moving fast
        laserGroup.opacity = Float(presence * (0.6 + 0.3 * PointingTracker.smoothstep(150, 1500, speed)))
        guard let shape = Self.trailShape(trailWeights(now: now)) else {
            beamGlow.path = nil; beam.path = nil; beamCore.path = nil
            return
        }
        beamGlow.path = shape.glow
        beam.path = shape.outer
        beamCore.path = shape.inner
    }

    /// Points on the trail (oldest to newest) and their thickness weights 0–1 (newer is larger). Parts older than trailLife seconds, or farther than trailMaxLength along the trail from the pointer,
    /// aren't drawn; the tail end interpolates a point by weight, so a shortening trail retracts smoothly instead of jumping a segment at a time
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

    // MARK: Drag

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
        line.strokeColor = Self.mark.withAlphaComponent(0.55).cgColor   // Translucent, so it doesn't hide the selected text
        line.fillColor = nil
        line.lineWidth = 2.5
        line.lineCap = .round; line.lineJoin = .round
        g.addSublayer(line)
        g.addSublayer(circle(center: s, radius: 5, fill: Self.mark))   // Solid dot: start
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
        d.group.addSublayer(circle(center: local(p), radius: 9, stroke: Self.mark, width: 2.5))   // Hollow circle: end
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]; fade.keyTimes = [0, 0.45, 1]
        animateThenRemove(d.group, [fade], duration: 1.0)
    }

    func dragCancelled() {
        drag?.group.removeFromSuperlayer()
        drag = nil
    }

    // MARK: Utilities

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
        layer.opacity = 0   // Stay hidden after the animation ends
        CATransaction.begin()
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        layer.add(group, forKey: "show")
        CATransaction.commit()
    }

    /// The NSScreen for a display (CG global coordinates)
    static func screen(for cgBounds: CGRect) -> NSScreen? {
        NSScreen.screens.first {
            guard let id = ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return false }
            return CGDisplayBounds(id) == cgBounds
        }
    }

    /// Debug: render the laser to an image (optional background)
    static func renderPreview(to url: URL, background: CGImage?) {
        let size = CGSize(width: 520, height: 300), scale: CGFloat = 2
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(CGColor(gray: 0.96, alpha: 1)); ctx.fill(CGRect(origin: .zero, size: size))
        if let bg = background { ctx.draw(bg, in: CGRect(origin: .zero, size: size)) }
        // Laser: on the left, fast small circles sampled at 60 Hz (about 10 pt per frame, where kinks show up most easily); on the right, vigorous wide random wiggles (30+ pt per frame)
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
        if let img = ctx.makeImage() { PostProcessor.writeJPEG(img, to: url) }
    }
}

extension PointerOverlay {
    /// Draw the laser trail in screenshots, looking the same as on screen while recording: points oldest to newest, weights 0–1 (newer is thicker); scale enlarges the thickness
    static func strokeTrail(_ ctx: CGContext, _ pts: [(CGPoint, Double)], scale: CGFloat = 1) {
        guard let s = trailShape(pts, scale: scale) else { return }
        for (path, color) in [(s.glow, laser.withAlphaComponent(0.13)), (s.outer, laser), (s.inner, laserCore)] {
            ctx.setFillColor(color.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }
    }

    /// The trail's shape: glow (wide and faint), body (red), core (whitish). The center line is a spline through the sample points, grown by thickness into a closed shape,
    /// each layer filled in one go: no segment seams, so no kinks and no uneven "beads". With a single point (stopped) it's a small dot.
    static func trailShape(_ pts: [(CGPoint, Double)], scale: CGFloat = 1) -> (glow: CGPath, outer: CGPath, inner: CGPath)? {
        let c = centerline(pts)
        guard let first = c.first else { return nil }
        let glowW = { (w: Double) in (0.8 + 3.2 * CGFloat(pow(max(0, w), 0.8))) * scale }    // 8 pt wide at the head
        let outerW = { (w: Double) in (0.3 + 1.5 * CGFloat(pow(max(0, w), 0.9))) * scale }   // 3.6 pt wide at the head, tapering behind
        let innerW = { (w: Double) in 0.45 * CGFloat(pow(max(0, w), 2)) * scale }   // The core shows only at the head and fades quickly behind
        if c.count == 1 {
            func disk(_ r: CGFloat) -> CGPath {
                CGPath(ellipseIn: CGRect(x: first.p.x - r, y: first.p.y - r, width: r * 2, height: r * 2), transform: nil)
            }
            return (disk(glowW(first.w)), disk(outerW(first.w)), disk(innerW(first.w)))
        }
        return (outline(c, glowW), outline(c, outerW), outline(c, innerW))
    }

    /// Center line: a centripetal Catmull-Rom spline through the sample points (smooth, passes through the pointer positions, no little loops at sharp turns), a point about every 3 pt;
    /// weights interpolated linearly along the line
    static func centerline(_ raw: [(CGPoint, Double)]) -> [(p: CGPoint, w: Double)] {
        var pts: [(p: CGPoint, w: Double)] = []
        for (i, q) in raw.enumerated() {
            if let l = pts.last, hypot(q.0.x - l.p.x, q.0.y - l.p.y) < 0.5 {
                if i == raw.count - 1 { pts[pts.count - 1] = (q.0, q.1) }   // The head is always the latest position
                continue
            }
            pts.append((q.0, q.1))
        }
        let n = pts.count
        guard n >= 2 else { return pts }
        func P(_ i: Int) -> CGPoint {   // Extend one virtual point beyond each end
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

    /// Centripetal Catmull-Rom (Barry–Goldman algorithm): the point at u∈[0,1] on the p1→p2 segment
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

    /// Grow the center line by thickness into a closed shape: left and right edges, a semicircle at the head, a point at the tail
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
        path.addArc(center: head, radius: halfWidth(c[n - 1].w), startAngle: a0, endAngle: a0 - .pi, clockwise: true)   // Forward-facing semicircle
        for q in right.reversed() { path.addLine(to: q) }
        path.closeSubpath()
        return path
    }
}

/// Calls back at the display's refresh rate (120 Hz on ProMotion displays), so the laser keeps up with the pointer; falls back to a 60 Hz timer when no screen is found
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

/// The sensitivity slider in the menu: drag from "Low" to "High", takes effect immediately while dragging, with a line below describing the current level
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

/// Shapes drawn while the laser is lit: check, cross, arrow. Pure geometry (count strokes, measure angles and lengths after polyline simplification), no model call, no time spent.
/// Better to miss than to misfire: a wrong recognition is worse than none (the user drew a circle but it says "Check mark"), so when unsure return nil and write "pointing" as usual.
/// Coordinates are screen points, y down (CG global coordinates).
/// - Check: a short stroke down (or down-right), then a long stroke up-right (1.3–6× the short one), and only those two strokes;
/// - Cross: two diagonals (25°–65° from horizontal, one each way) with a connecting stroke between, crossing at their middles, about equal in length;
/// - Arrow: one long stroke (the shaft) to the tip, then two barbs behind the tip (15°–65° from the reverse of the shaft, one on each side, each 12%–60% of the shaft long),
///   possibly returning to the tip in between; the point it points at is the tip (not the trail's center).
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
        // The polyline must hug the original trail closely: too rounded at the turns (circles, curves) isn't recognized
        guard maxDeviation(pts, v) <= max(8, 0.12 * diag) else { return nil }
        if let m = check(v) { return m }
        if let m = cross(v) { return m }
        if let m = arrow(v) { return m }
        return nil
    }

    // MARK: Shapes

    static func check(_ v: [CGPoint]) -> Match? {
        guard v.count == 3 else { return nil }
        let a = v[0], b = v[1], c = v[2]
        let l1 = dist(a, b), l2 = dist(b, c)
        guard l1 >= 12, l2 >= 1.3 * l1, l2 <= 6 * l1, c.y < a.y else { return nil }
        let down = deg(atan2(b.y - a.y, b.x - a.x))   // Down is positive: 30° (down-right) to 110° (down, slightly left)
        let up = deg(atan2(b.y - c.y, c.x - b.x))     // Up-right: 25°–80° from horizontal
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
            guard d <= 0.6 * L, dist(v[k - 1], p) <= 0.75 * L else { return nil }   // Barbs are all near the tip, each stroke much shorter than the shaft
            if d < 0.12 * L { continue }                                             // Back to the tip
            let along = (p.x - tip.x) * u.dx + (p.y - tip.y) * u.dy
            guard along < 0 else { return nil }                                      // Barbs are behind the tip
            let ang = deg(acos(min(1, max(-1, -along / d))))                         // Angle to the reverse of the shaft
            guard (15...65).contains(ang) else { return nil }
            barbs.append(p)
        }
        guard barbs.count == 2 else { return nil }
        func side(_ p: CGPoint) -> CGFloat { u.dx * (p.y - tip.y) - u.dy * (p.x - tip.x) }
        guard side(barbs[0]) * side(barbs[1]) < 0 else { return nil }                // One on each side
        let headMax = barbs.map { dist($0, tip) }.max()!
        guard L >= 1.6 * headMax else { return nil }
        return Match(shape: .arrow, anchor: tip, vertices: v)
    }

    // MARK: Utilities

    static func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }
    static func deg(_ r: CGFloat) -> Double { Double(r) * 180 / .pi }

    /// Take a point every step pt by arc length (so sampling speed doesn't affect simplification)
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

    /// Ramer–Douglas–Peucker: polyline simplification that keeps corners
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

    /// Remove strokes that are too short (tremor, little hooks when stopping): merge both ends into one point; at the start or end, drop them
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

    /// How far the original trail strays from the polyline at most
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

    /// Where two segments intersect, as a position on each (0–1); nil if they don't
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
