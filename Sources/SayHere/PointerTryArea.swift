import AppKit
import SwiftUI

/// The try area in Settings → Pointing: "wiggle here to try it".
/// Judged frame by frame with the same detection as recording (PointingTracker, at the slider's current sensitivity; moving the slider takes effect at once),
/// drawing the same laser trail as recording (PointerOverlay.trailShape); lights up and shows "Got it" when judged as "pointing".
/// Doesn't count while the mouse button is held (as in recording), and hints "no need to hold, just wiggle" (testers tend to hold the mouse button and drag to draw).
/// No recording, no screenshots, no reporting.
/// The setup wizard's "how to use" step uses it too (practice): it holds a selectable line of text, so both wiggling and selecting can be practiced (clicks aren't
/// recorded, so they aren't practiced either); holding the mouse button there means selecting, so no "no need to hold" hint at the bottom (back-and-forth wiggling
/// while held is hinted from outside, see onPressedDrag).
@MainActor
final class PointerTryModel {
    let tracker = PointingTracker()
    /// Pointer position in the try area (the area's own coordinates, in pt); nil when outside it
    var cursor: CGPoint?
    private(set) var recognizedAt = -Double.infinity   // When it was last lit
    private(set) var count = 0                          // How many times it was recognized
    private(set) var pressedAt = -Double.infinity       // When the mouse button was last held down in the try area
    var onPoint: (() -> Void)?
    /// Dragging with the mouse button held while practicing (only presses that started in the try area count): called once after dragging more than pressedWiggleDistance
    /// (wiggle false); called again once it reversed direction more than pressedWiggleReversals times (back and forth, circling) (wiggle true). The setup wizard's
    /// "Talk & point" uses it to hint "Don't hold the mouse button".
    /// pressStart: when this press started (Date().timeIntervalSinceReferenceDate), so the caller can check whether this press selected text (selecting is right, no hint).
    /// While held it never counts as pointing anyway (the tracker goes dark as soon as the button is pressed)
    var onPressedDrag: ((_ wiggle: Bool, _ pressStart: Double) -> Void)?
    static let pressedWiggleDistance: CGFloat = 120
    static let pressedWiggleReversals = 3
    static let reversalStep: CGFloat = 6   // Only counts as a direction change after moving this far the other way (hand tremor doesn't count)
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
    private let trailLife = 0.25             // Same as the laser pointer when recording: keep at most 0.25 s and 240 pt
    private let trailMaxLength: CGFloat = 240

    init() {
        tracker.onGesture = { [weak self] _, _, _, _ in self?.count += 1 }
    }

    // While holding a key (the try area when that mode is chosen in Settings): the laser lights up as soon as the key is held, a release counts as one, and a recognized check, cross or arrow is written out
    private var hold: HoldKeyDetector?
    private var keyMonitor: Any?
    private var holdPath: [(t: Double, p: CGPoint)] = []
    /// The shape drawn in the last hold (written after the top-right "Got it")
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

    /// Called once per frame
    func frame(now: Double) {
        let dt = lastNow.map { min(0.1, max(0, now - $0)) } ?? 0
        lastNow = now
        guard let p = cursor else { return }
        let active: Bool
        if let hold {
            // While holding a key: as in recording, the laser lights up once the key has been held for 0.2 s, no wiggle needed
            let mono = CACurrentMediaTime()
            hold.tick(t: mono)
            active = hold.holding
            if active { holdPath.append((mono, p)) }
        } else {
            tracker.sensitivity = PointerSensitivity.value
            if NSEvent.pressedMouseButtons != 0 { tracker.reset(final: true); pressedAt = now }   // Mouse button down (click, drag) doesn't count as pointing; the laser goes dark right away
            tracker.step(p, t: CACurrentMediaTime())   // Detection uses a monotonic clock: now is the view's wall-clock time, which jumps back when the system time changes
            active = tracker.laserOn   // Same as recording: once lit it stays lit for at least 0.4 s, and only lit ones count as recognized
        }
        if active { recognizedAt = now }
        // The trail lighting up counts as "wiggled" (it used to wait for the whole point to end, so the trail showed but the check often didn't)
        if active, !wasActive { notify(onPoint) }
        wasActive = active
        // From here on, the same as PointerOverlay.updateLaser: 0.05 s to light up, 0.15 s to fade out, slightly brighter when moving fast
        if let lc = lastCursor, dt > 0 {
            speed += (Double(hypot(p.x - lc.x, p.y - lc.y)) / dt - speed) * (1 - exp(-dt / 0.25))
        }
        lastCursor = p
        presence += ((active ? 1 : 0) - presence) * (dt > 0 ? 1 - exp(-dt / (active ? 0.05 : 0.15)) : 1)
        if !active, presence < 0.01 { presence = 0 }
        if presence > 0.02 { trail.append((now, p)) } else { trail = [] }
        while trail.count > 2, now - trail[1].t > trailLife { trail.removeFirst() }
    }

    /// frame() is called during the view update, where changing UI state directly gets dropped by SwiftUI (the check doesn't appear): notify after this frame is drawn
    private func notify(_ f: (() -> Void)?) {
        guard let f else { return }
        DispatchQueue.main.async(execute: f)
    }

    /// While practicing, monitor mouse-down and drags: measure how far the held drag went (the hover position doesn't update while dragging, so per-frame counting misses it):
    /// pressed in the try area, dragged far enough, wiggled back and forth → tell the caller (onPressedDrag)
    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch e.type {
                case .leftMouseDown:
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

    /// Dragged a stretch with the mouse button held (only presses that started in the try area count): called once when far enough, again when wiggling back and forth (enough direction changes)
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

    /// Whether one axis changed direction: counts once after moving reversalStep the other way in total (turning back midway doesn't count)
    private static func turn(_ d: CGFloat, _ dir: inout CGFloat, _ run: inout CGFloat, _ count: inout Int) {
        guard d != 0 else { return }
        let s: CGFloat = d > 0 ? 1 : -1
        if dir == 0 { dir = s; return }
        if s == dir { run = 0; return }
        run += abs(d)
        if run >= reversalStep { count += 1; dir = s; run = 0 }
    }

    /// For tests: as if the mouse was pressed inside the try area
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

    /// Points on the trail with their thickness weights (newer is thicker), the same algorithm as in recording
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
    /// Practice in the setup wizard: the area holds content (selectable text), with no prompt in the middle and no "no need to hold" hint
    var practice: Bool
    /// Draw a faint dot grid (so it reads as an area to wiggle in): always, normally; when practicing, only for the "wiggle" task (nothing else is inside)
    var dots: Bool
    var onPoint: (() -> Void)?
    var onPressedDrag: ((_ wiggle: Bool, _ pressStart: Double) -> Void)?
    /// An action recognized outside (selection while practicing): uses the same top-right note as wiggling. t is Date().timeIntervalSinceReferenceDate
    var note: (text: String, t: Double)?
    var content: Content
    @State private var model = PointerTryModel()
    @State private var hovering = false

    init(height: CGFloat = 190, hint: String = L.t("main.ptr.tryHint"), practice: Bool = false, dots: Bool? = nil,
         onPoint: (() -> Void)? = nil, onPressedDrag: ((_ wiggle: Bool, _ pressStart: Double) -> Void)? = nil,
         note: (text: String, t: Double)? = nil, @ViewBuilder content: () -> Content) {
        self.height = height; self.hint = hint; self.practice = practice; self.dots = dots ?? !practice
        self.onPoint = onPoint; self.onPressedDrag = onPressedDrag; self.note = note; self.content = content()
    }

    var body: some View {
        TimelineView(.animation(paused: !hovering)) { tl in
            let now = tl.date.timeIntervalSinceReferenceDate
            let _ = model.frame(now: now)
            // Both actions (wiggle, select) use the same top-right note, showing the most recent one
            let noteT = note?.t ?? -.infinity
            let latest = max(model.recognizedAt, noteT)
            let label = latest == noteT ? (note?.text ?? "")
                : model.lastShape.map { L.t("main.ptr.tryRecognized") + " · " + L.t("act." + $0.rawValue + "Plain") } ?? L.t("main.ptr.tryRecognized")
            let lit = now - latest < (latest == model.recognizedAt ? 0.9 : 1.6)
            Canvas { ctx, _ in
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
                .fixedSize()   // Sized to the text's actual length, not stretched into a long bar; long text is truncated at 220
                .font(.system(size: 12.5, weight: .semibold))
                .padding(.horizontal, 10).frame(height: 28)
                .background(Capsule().fill(MP.card))
                .overlay(Capsule().strokeBorder(MP.line, lineWidth: 1))
                .padding(12)
                .opacity(lit ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: lit)
            }
            .overlay(alignment: .bottom) {
                // Dragging with the mouse button held: hint that holding isn't needed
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
        .allowsHitTesting(false)   // Neither the trail nor the hint blocks the text underneath (it must be selectable when practicing)
        .frame(height: height)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.panel)
                if dots {
                    // A faint dot grid, so it reads as an area to "play" in (not drawn when practicing with content inside)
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
                content   // Practice text: on top, selectable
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
            model.onPoint = onPoint; model.onPressedDrag = onPressedDrag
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
