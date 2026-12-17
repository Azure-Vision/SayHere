import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Share panel ("Share" at the top right of the Insights page)
// A set of square share cards, switched left and right, each telling one thing (cards without data don't appear):
// speaking speed, words spoken, typing time saved,
// pointing while talking, streak, which apps you talk in.
// This version: each card has its own rich background color
// (signal red, ink black, cobalt, amber, paper),
// with a very large "light trail" behind it (the kind of loop the mouse pointer indicator draws, with a dot at the end), same color family, purely decorative;
// one big headline (first person), numbers in white rounded blocks; where a number converts into something easy to grasp,
// one line says so (how many pages), with the basis written on the card, no made-up data.
// No claims like "top x%" that need data from all users; cards only have numbers, nothing that was said. At the bottom: the logo and say.here.
// Actions: copy image, save image, post to X / LinkedIn, system share (Messages, Mail, AirDrop…).
// X and LinkedIn have no built-in share service on macOS: copy the image to the clipboard first,
// then open their web compose page (prefilled with a sentence and the say.here link),
// and the panel says "press ⌘V to paste the image". Once there are accounts, a personal invite link could go at the bottom of the card.

enum ShareCardKind: String, CaseIterable, Identifiable {
    case speed, words, saved, pointing, streak, apps
    var id: String { rawValue }
}

/// A card's colors: background, the text and logo on it, the light trail (decoration in the same color family) and the dot at its end. Exported as
/// an image, so it doesn't follow the window's light/dark mode
struct CardStyle {
    var bg: Color
    var fg: Color          // big headline and logo on the background
    var trail: Color       // the big light trail behind
    var dot: Color         // dot at the end of the light trail, dot in the logo
    var variant: Int       // position and angle of the light trail (different on each card)
    var showDot = true     // the pointing card: it draws a real pointer trail loop on the card, so the background dot is dropped

    static func rgb(_ v: UInt32, _ a: Double = 1) -> Color {
        Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255, opacity: a)
    }
    static let red = rgb(0xFF4B2B)
    static let ink = rgb(0x141414)
    static let paper = rgb(0xF4EFE6)
    static let white = rgb(0xFFFFFF)
    static let tileMuted = rgb(0x6F6B63)
    static let tileFaint = rgb(0xEDE9E1)

    static func of(_ k: ShareCardKind) -> CardStyle {
        switch k {
        case .speed: return CardStyle(bg: red, fg: white, trail: white.opacity(0.16), dot: ink, variant: 0)
        case .words: return CardStyle(bg: ink, fg: white, trail: white.opacity(0.09), dot: red, variant: 1)
        case .saved: return CardStyle(bg: rgb(0xFFB321), fg: ink, trail: white.opacity(0.28), dot: red, variant: 2)
        case .pointing: return CardStyle(bg: rgb(0x2E48DE), fg: white, trail: white.opacity(0.09), dot: red, variant: 3, showDot: false)
        case .streak: return CardStyle(bg: paper, fg: ink, trail: ink.opacity(0.06), dot: red, variant: 4)
        case .apps: return CardStyle(bg: ink, fg: white, trail: white.opacity(0.09), dot: red, variant: 5)
        }
    }
}

extension InsightStats {
    /// Cards that have data (at least one)
    var shareKinds: [ShareCardKind] {
        var k: [ShareCardKind] = []
        if wpm != nil { k.append(.speed) }
        if words > 0 { k.append(.words) }
        if savedSeconds >= 60 { k.append(.saved) }
        if points + shots > 0 { k.append(.pointing) }
        if !perDay.isEmpty { k.append(.streak) }
        if !apps.isEmpty { k.append(.apps) }
        return k.isEmpty ? [.words] : k
    }

    /// How many pages of paper the spoken words make: 500 words per page, stated on the card
    var pages: Double { Double(words) / 500 }
}

// MARK: - Cards

struct ShareCard: View {
    static let side: CGFloat = 540
    var kind: ShareCardKind
    var s: InsightStats

    private var st: CardStyle { CardStyle.of(kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(title).font(.system(size: 34, weight: .bold)).kerning(-0.8).foregroundStyle(st.fg)
                    .lineLimit(2).minimumScaleFactor(0.6).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text(corner).font(.system(size: 14, weight: .semibold)).foregroundStyle(st.fg).lineLimit(1).fixedSize()
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(Capsule().fill(st.fg.opacity(0.14)))
            }
            Spacer(minLength: 18)
            content
            Spacer(minLength: 18)
            HStack(alignment: .center) {
                CardLogo(fg: st.fg, dot: st.dot)
                Spacer(minLength: 12)
                Text("say.here").font(.system(size: 19, weight: .semibold)).kerning(-0.2).foregroundStyle(st.fg)
            }
        }
        .padding(40)
        .frame(width: Self.side, height: Self.side)
        .background { TrailBackground(style: st) }
        .clipped()
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
    }

    private var title: String {
        switch kind {
        case .speed: return L.t("ins.card.mySpeed")
        case .words: return L.t("ins.card.spoke")
        case .saved: return L.t("ins.card.savedTitle")
        case .pointing: return L.t("ins.card.myPoint")
        case .streak: return L.t(s.streak >= 2 ? "ins.card.streakTitle" : "ins.card.activeTitle")
        case .apps: return L.t("ins.card.appsTitle")
        }
    }

    /// Top right: which period (the streak card shows today's date)
    private var corner: String {
        kind == .streak ? InsightFmt.longDate(Date()) : L.t(s.range == .week ? "ins.card.week" : "ins.card.all")
    }

    @ViewBuilder private var content: some View {
        switch kind {
        case .speed: speed
        case .words: words
        case .saved: saved
        case .pointing: pointing
        case .streak: streak
        case .apps: apps
        }
    }

    // MARK: The cards

    /// Speaking speed: big number + half-circle gauge (red goes up to my speed, the gray tick is typing), below it a white pill "x× faster than typing"
    @ViewBuilder private var speed: some View {
        let wpm = s.wpm ?? 0
        VStack(alignment: .leading, spacing: 14) {
            Tile {
                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 2) {
                        Number(Fmt.number(Int(wpm.rounded())), size: 100)
                        Text(L.t("ins.speed.unit")).font(.system(size: 18, weight: .semibold)).foregroundStyle(CardStyle.tileMuted).lineLimit(1)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 0)
                    VStack(spacing: 8) {
                        SpeedGauge(speak: wpm, typing: s.typingWpm ?? 0).frame(width: 156, height: 90)
                        HStack(spacing: 12) {
                            legend(CardStyle.red, L.t("ins.card.me"), Int(wpm.rounded()))
                            legend(CardStyle.ink.opacity(0.35), L.t("ins.card.typing"), Int((s.typingWpm ?? 0).rounded()))
                        }
                    }
                }
            }
            if let x = s.speedup, x >= 1.05 {
                HStack(spacing: 10) {
                    Circle().fill(CardStyle.red).frame(width: 10, height: 10)
                    Text(L.t("ins.speed.faster", InsightFmt.ratio(x))).font(.system(size: 22, weight: .bold)).foregroundStyle(CardStyle.ink)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                .padding(.horizontal, 20).frame(height: 50)
                .background(Capsule().fill(CardStyle.white))
            }
        }
    }

    private func legend(_ c: Color, _ label: String, _ n: Int) -> some View {
        HStack(spacing: 5) {
            Circle().fill(c).frame(width: 7, height: 7)
            Text(label + " " + Fmt.number(n)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(CardStyle.tileMuted).lineLimit(1).fixedSize()
        }
    }

    /// Words spoken: big number + "words, not one typed", below it converted into pages (500 words per page, stated on the card), a row of small pages
    @ViewBuilder private var words: some View {
        Tile {
            VStack(alignment: .leading, spacing: 0) {
                Number(Fmt.number(s.words), size: 108)
                Text(L.t("ins.card.wordsNoTyping")).font(.system(size: 21, weight: .semibold)).foregroundStyle(CardStyle.tileMuted)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if s.pages >= 1 {
                    Rectangle().fill(CardStyle.tileFaint).frame(height: 1.5).padding(.vertical, 20)
                    HStack(spacing: 14) {
                        PageStack(count: Int(s.pages.rounded()))
                        Text(L.t("ins.card.pages", InsightFmt.ratio(s.pages >= 10 ? s.pages.rounded() : s.pages)))
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(CardStyle.ink)
                            .lineLimit(2).minimumScaleFactor(0.7).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// Typing time saved: minutes under two hours, otherwise hours (one decimal); the basis for the conversion is written below
    @ViewBuilder private var saved: some View {
        let minutes = s.savedSeconds / 60
        Tile {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if minutes < 120 {
                        Number(Fmt.number(Int(minutes.rounded())), size: 128)
                        Text(L.t("ins.card.minutes")).font(.system(size: 28, weight: .bold)).foregroundStyle(CardStyle.ink).lineLimit(1)
                    } else {
                        Number(InsightFmt.ratio(minutes / 60), size: 128)
                        Text(L.t("ins.card.hours")).font(.system(size: 28, weight: .bold)).foregroundStyle(CardStyle.ink).lineLimit(1)
                    }
                }
                Text(L.t("ins.card.savedNote")).font(.system(size: 14)).foregroundStyle(CardStyle.tileMuted).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Pointing while talking: two white number blocks (places pointed at, screenshots taken) + one sentence
    @ViewBuilder private var pointing: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Tile(padding: 24) { small(s.points, L.t("ins.point.points")) }
                Tile(padding: 24) { small(s.shots, L.t("ins.point.shots")) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .overlay { PointerLoop() }   // a light trail loops around the two numbers, the way the mouse pointer indicator does while recording
            .padding(.vertical, 14)
            Text(L.t("ins.card.pointCaption")).font(.system(size: 22, weight: .semibold)).foregroundStyle(st.fg).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func small(_ n: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Number(Fmt.number(n), size: 76)
            Text(label).font(.system(size: 17, weight: .semibold)).foregroundStyle(CardStyle.tileMuted).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Streak (days used instead when under 2 days) + grid of the last 20 weeks + total words spoken
    @ViewBuilder private var streak: some View {
        let inRow = s.streak >= 2
        Tile {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Number(Fmt.number(inRow ? s.streak : s.perDay.count), size: 84)
                    Text(L.t(inRow ? "ins.card.daysInRow" : "ins.card.days")).font(.system(size: 26, weight: .bold)).foregroundStyle(CardStyle.ink).lineLimit(1)
                }
                CardGrid(perDay: s.perDay, weeks: 20).padding(.top, 8)
                Text(L.t("ins.card.streakCaption", Fmt.number(s.allWords))).font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(CardStyle.tileMuted).padding(.top, 16)
            }
        }
    }

    /// Which apps you talk in: icon, name, bar, count (at most 5)
    @ViewBuilder private var apps: some View {
        let top = Array(s.apps.prefix(5))
        let peak = max(1, top.first?.count ?? 1)
        Tile(padding: 24) {
            VStack(spacing: 14) {
                ForEach(Array(top.enumerated()), id: \.offset) { n, a in
                    HStack(spacing: 12) {
                        AppIcon(bundleID: a.bundleID, size: 34)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(a.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(CardStyle.ink).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(Fmt.number(a.count)).font(.system(size: 15, weight: .bold).monospacedDigit()).foregroundStyle(CardStyle.tileMuted)
                            }
                            GeometryReader { g in
                                Capsule().fill(CardStyle.tileFaint).overlay(alignment: .leading) {
                                    Capsule().fill(n == 0 ? CardStyle.red : CardStyle.ink.opacity(0.8))
                                        .frame(width: max(8, g.size.width * CGFloat(a.count) / CGFloat(peak)))
                                }
                            }
                            .frame(height: 8)
                            .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
                        }
                    }
                }
            }
        }
    }
}

/// White rounded block (all numbers go in one)
private struct Tile<C: View>: View {
    var padding: CGFloat = 28
    @ViewBuilder var content: C
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 26, style: .continuous).fill(CardStyle.white))
    }
}

/// Big number inside a white block (ink color, slightly tighter letter spacing)
private struct Number: View {
    var text: String
    var size: CGFloat
    init(_ text: String, size: CGFloat) { self.text = text; self.size = size }
    var body: some View {
        Text(text).font(.system(size: size, weight: .bold).monospacedDigit()).kerning(-size * 0.045)
            .foregroundStyle(CardStyle.ink).lineLimit(1).minimumScaleFactor(0.45)
    }
}

/// The big light trail behind: the kind of line the mouse pointer indicator draws, a little more than one loop,
/// its end dot resting on the card edge (half showing, not over the text).
/// Each card has a different position, size and angle; same color family, purely decorative
private struct TrailBackground: View {
    var style: CardStyle
    var body: some View {
        GeometryReader { g in
            let (path, end) = Self.trail(style.variant, g.size)
            ZStack {
                style.bg
                path.stroke(style.trail, style: StrokeStyle(lineWidth: g.size.width * 0.085, lineCap: .round, lineJoin: .round))
                if style.showDot {
                    Circle().fill(style.dot).frame(width: g.size.width * 0.075, height: g.size.width * 0.075).position(end)
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    /// A slightly outward-growing elliptical spiral (1.1 turns), shifted so its end lands exactly on the given card edge
    static func trail(_ variant: Int, _ size: CGSize) -> (Path, CGPoint) {
        // (end point x, y (relative to the side length), direction the end leaves the center (degrees, 0 = right, 90 = down), radius x, y, rotation)
        let v: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (1.00, 0.80, 0, 0.54, 0.38, -12),     // speaking speed: right side, lower
            (0.56, 1.00, 90, 0.50, 0.40, 16),     // words: bottom edge
            (0.00, 0.80, 180, 0.50, 0.38, 18),    // time saved: left side, lower
            (0.64, 0.00, 270, 0.52, 0.36, -10),   // pointing: top edge
            (1.00, 0.42, 0, 0.46, 0.46, 8),       // streak: right side
            (0.30, 0.00, 270, 0.50, 0.36, 14),    // apps: top edge
        ]
        let (tx, ty, dir, rx, ry, rot) = v[variant % v.count]
        let w = size.width, h = size.height
        let r = rot * .pi / 180
        let turn: CGFloat = 2.2 * .pi
        let a0 = (dir - rot) * .pi / 180 - turn
        var pts: [CGPoint] = []
        let steps = 160
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let a = a0 + t * turn
            let k = 0.84 + 0.24 * t
            let x = rx * w * k * cos(a), y = ry * w * k * sin(a)
            pts.append(CGPoint(x: x * cos(r) - y * sin(r), y: x * sin(r) + y * cos(r)))
        }
        let e = pts.last ?? .zero
        let shift = CGPoint(x: tx * w - e.x, y: ty * h - e.y)
        let moved = pts.map { CGPoint(x: $0.x + shift.x, y: $0.y + shift.y) }
        var p = Path()
        p.addLines(moved)
        return (p, moved.last ?? .zero)
    }
}

/// The "pointer trail" on the pointing card: a little more than one loop just outside the two number blocks (squircle, not over the numbers),
/// white line, red head, same as the mouse pointer indicator while recording
private struct PointerLoop: View {
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let c = CGPoint(x: w / 2, y: h / 2)
            let rx = w / 2 + 16, ry = h / 2 + 15
            let turn: CGFloat = 2.25 * .pi
            let aEnd: CGFloat = -0.2 * .pi   // ends at the top right heading outward
            let pts: [CGPoint] = (0...220).map { i in
                let t = CGFloat(i) / 220
                let a = aEnd - turn + t * turn
                let k = 0.985 + 0.07 * t
                // Superellipse (n = 5): follows a rounded rectangle
                let cx = cos(a), cy = sin(a)
                let x = rx * k * (cx < 0 ? -1 : 1) * pow(abs(cx), 0.4)
                let y = ry * k * (cy < 0 ? -1 : 1) * pow(abs(cy), 0.4)
                return CGPoint(x: c.x + x, y: c.y + y)
            }
            let end = pts.last ?? c
            ZStack {
                Path { p in p.addLines(pts) }
                    .stroke(CardStyle.white, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                Circle().fill(CardStyle.red).frame(width: 20, height: 20)
                    .overlay(Circle().strokeBorder(CardStyle.white, lineWidth: 3.5))
                    .position(end)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
    }
}

/// Speed gauge: half-circle scale, red goes up to my speed (a red dot at its end), the short gray tick is typing speed
private struct SpeedGauge: View {
    var speak: Double
    var typing: Double
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, lw: CGFloat = 14
            let r = w / 2 - lw / 2
            let c = CGPoint(x: w / 2, y: r + lw / 2)
            let top = max(speak, typing) * 1.25
            let fs = CGFloat(min(1, speak / max(top, 1))), ft = CGFloat(min(1, typing / max(top, 1)))
            let point = { (f: CGFloat, rr: CGFloat) -> CGPoint in
                let a = CGFloat.pi * (1 + f)
                return CGPoint(x: c.x + rr * cos(a), y: c.y + rr * sin(a))
            }
            ZStack {
                Path { p in p.addArc(center: c, radius: r, startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false) }
                    .stroke(CardStyle.tileFaint, style: StrokeStyle(lineWidth: lw, lineCap: .round))
                Path { p in p.addArc(center: c, radius: r, startAngle: .degrees(180), endAngle: .degrees(180 + 180 * Double(fs)), clockwise: false) }
                    .stroke(CardStyle.red, style: StrokeStyle(lineWidth: lw, lineCap: .round))
                Path { p in p.move(to: point(ft, r - lw * 0.9)); p.addLine(to: point(ft, r + lw * 0.9)) }
                    .stroke(CardStyle.ink.opacity(0.45), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                Circle().fill(CardStyle.white).frame(width: lw * 0.55, height: lw * 0.55).position(point(fs, r))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// A stack of small pages: one per page spoken (at most 8, more get stacked)
private struct PageStack: View {
    var count: Int
    var body: some View {
        let n = max(1, min(8, count))
        ZStack(alignment: .bottomLeading) {
            ForEach(0..<n, id: \.self) { i in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(CardStyle.white)
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(CardStyle.ink.opacity(0.55), lineWidth: 1.5))
                    .overlay(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3.5) {
                            ForEach(0..<4, id: \.self) { l in
                                Capsule().fill(CardStyle.ink.opacity(0.35)).frame(width: l == 3 ? 9 : 15, height: 2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 5).padding(.top, 6)
                    }
                    .frame(width: 26, height: 33)
                    .offset(x: CGFloat(i) * 5, y: -CGFloat(i) * 3)
            }
        }
        .frame(width: 26 + CGFloat(n - 1) * 5, height: 33 + CGFloat(n - 1) * 3, alignment: .bottomLeading)
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// The logo at the bottom of the card: voice line + dot + Say Here (colors follow the card)
private struct CardLogo: View {
    var fg: Color
    var dot: Color
    private static let line = Bundle.main.image(forResource: "menubar-line")
    private static let dotImage = Bundle.main.image(forResource: "menubar-dot")
    var body: some View {
        HStack(spacing: 8) {
            if let line = Self.line, let d = Self.dotImage {
                ZStack {
                    Image(nsImage: line).renderingMode(.template).resizable().foregroundStyle(fg)
                    Image(nsImage: d).renderingMode(.template).resizable().foregroundStyle(dot)
                }
                .aspectRatio(line.size, contentMode: .fit)
                .frame(height: 24)
            }
            Text("Say Here").font(.system(size: 21, weight: .bold)).kerning(-0.4).foregroundStyle(fg)
        }
        .environment(\.layoutDirection, .leftToRight)   // the logo doesn't flip right-to-left
    }
}

/// The activity grid on the card (no months or weekdays, bigger cells)
private struct CardGrid: View {
    var perDay: [Date: Int]
    var weeks: Int
    var body: some View {
        GeometryReader { g in
            let gap: CGFloat = 4
            let cell = (g.size.width - gap * CGFloat(weeks - 1)) / CGFloat(weeks)
            let cols = ActivityGrid.weeks(weeks)
            let peak = Double(max(1, perDay.values.max() ?? 1))
            HStack(alignment: .top, spacing: gap) {
                ForEach(Array(cols.enumerated()), id: \.offset) { _, w in
                    VStack(spacing: gap) {
                        ForEach(0..<7, id: \.self) { r in
                            let d = w[r]
                            let words = d.flatMap { perDay[$0] }
                            let today = d.map(Calendar.current.isDateInToday) ?? false
                            RoundedRectangle(cornerRadius: cell * 0.26, style: .continuous)
                                .fill(d == nil ? Color.clear : words == nil ? CardStyle.tileFaint
                                      : today ? CardStyle.red : CardStyle.ink.opacity(ActivityGrid.level(Double(words ?? 0) / peak)))
                                .frame(width: cell, height: cell)
                        }
                    }
                }
            }
        }
        .frame(height: 139)   // white block inner width on the card is 404: 20 columns, cells about 16.4, 7 rows + 6 gaps
        .environment(\.layoutDirection, .leftToRight)
    }
}

// MARK: - Panel

struct SharePanel: View {
    var stats: InsightStats
    var close: () -> Void
    @State private var index = 0
    @State private var note: String?
    @State private var copied = false
    @State private var anchor = ShareAnchor()
    private let display: CGFloat = 368

    private var kinds: [ShareCardKind] { stats.shareKinds }
    private var kind: ShareCardKind { kinds[min(index, kinds.count - 1)] }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L.t("ins.share.title")).font(.system(size: 20, weight: .semibold)).kerning(-0.3)
                    Text(L.t("ins.share.sub")).font(.system(size: 13)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: close) {
                    IconView(icon: .close, size: 11, color: MP.muted, weight: 1.5).frame(width: 26, height: 26)
                        .background(Circle().fill(MP.soft.opacity(0.8))).contentShape(Circle())
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction).help(L.t("fb.close"))
            }
            .padding(.bottom, 20)

            HStack(spacing: 12) {
                arrow(.prev, enabled: index > 0) { go(-1) }
                ShareCard(kind: kind, s: stats)
                    .scaleEffect(display / ShareCard.side)
                    .frame(width: display, height: display)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
                    .id(kind.rawValue)
                    .transition(.opacity)
                arrow(.next, enabled: index < kinds.count - 1) { go(1) }
            }

            HStack(spacing: 6) {
                ForEach(kinds.indices, id: \.self) { i in
                    Capsule().fill(i == index ? MP.ink : MP.faint.opacity(0.5)).frame(width: i == index ? 16 : 6, height: 6)
                        .contentShape(Rectangle().inset(by: -4))
                        .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { index = i } }
                }
            }
            .frame(width: display).padding(.top, 18)

            actions.padding(.top, 22)
            Text(note ?? " ").font(.system(size: 12.5)).foregroundStyle(MP.muted).lineLimit(2).multilineTextAlignment(.center)
                .frame(minHeight: 34).padding(.top, 8)
        }
        .padding(.horizontal, 28).padding(.top, 26).padding(.bottom, 14)
        .frame(width: 620)
        .background(MP.panel)
        .foregroundStyle(MP.ink)
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
        .animation(.easeOut(duration: 0.18), value: index)
    }

    private func go(_ d: Int) {
        index = max(0, min(kinds.count - 1, index + d))
        note = nil
    }

    private func arrow(_ icon: Icon, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            IconView(icon: icon, size: 14, color: enabled ? MP.ink : MP.faint.opacity(0.5), weight: 1.6)
                .scaleEffect(x: L.isRightToLeft ? -1 : 1)
                .frame(width: 32, height: 32)
                .background(Circle().fill(MP.soft.opacity(enabled ? 0.9 : 0.4)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        // In right-to-left languages the panel is mirrored ("previous" on the right): arrow keys follow the buttons' positions
        .keyboardShortcut((icon == .prev) != L.isRightToLeft ? .leftArrow : .rightArrow, modifiers: [])
        .help(L.t(icon == .prev ? "ins.share.prev" : "ins.share.next"))
    }

    // MARK: Actions

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { primary; Spacer(minLength: 12); social }
            VStack(spacing: 10) {
                HStack(spacing: 8) { primary; Spacer(minLength: 0) }
                HStack(spacing: 8) { social; Spacer(minLength: 0) }
            }
        }
    }

    @ViewBuilder private var primary: some View {
        Button { copyImage() } label: {
            HStack(spacing: 7) {
                IconView(icon: copied ? .check : .copy, size: 13, color: MP.panel, weight: 1.5)
                Text(L.t(copied ? "ins.share.copied" : "ins.share.copy"))
            }
        }
        .buttonStyle(InkButtonStyle(small: true))
        Button { save() } label: {
            HStack(spacing: 7) {
                IconView(icon: .download, size: 13, color: MP.ink, weight: 1.5)
                Text(L.t("ins.share.save"))
            }
        }
        .buttonStyle(SoftButtonStyle())
    }

    @ViewBuilder private var social: some View {
        Button { post(.x) } label: { site("X") }.buttonStyle(SoftButtonStyle()).help(L.t("ins.share.on", "X"))
        Button { post(.linkedIn) } label: { site("LinkedIn") }.buttonStyle(SoftButtonStyle()).help(L.t("ins.share.on", "LinkedIn"))
        Button { more() } label: {
            HStack(spacing: 6) {
                IconView(icon: .share, size: 13, color: MP.ink, weight: 1.5)
                Text(L.t("ins.share.more"))
            }
        }
        .buttonStyle(SoftButtonStyle())
        .background(ShareAnchorView(anchor: anchor))
    }

    private func site(_ name: String) -> some View {
        HStack(spacing: 5) {
            Text(name)
            IconView(icon: .external, size: 11, color: MP.muted, weight: 1.4)
        }
    }

    private func render() -> ShareExport.Rendered? { ShareExport.render(kind, stats) }

    private func copyImage() {
        guard let r = render() else { return }
        ShareExport.copy(r)
        copied = true
        note = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
    }

    private func save() {
        guard let r = render() else { return }
        let p = NSSavePanel()
        p.allowedContentTypes = [.png]
        p.nameFieldStringValue = ShareExport.fileName
        p.canCreateDirectories = true
        p.begin { resp in
            guard resp == .OK, let url = p.url else { return }
            do {
                try r.png.write(to: url, options: .atomic)
                note = L.t("ins.share.saved")
            } catch {
                note = error.localizedDescription
            }
        }
    }

    private func post(_ site: ShareExport.Site) {
        guard let r = render() else { return }
        ShareExport.copy(r)
        ShareExport.open(site, text: ShareExport.text(kind, stats))
        note = L.t("ins.share.pasteHint")
        // Once the compose page opens, the browser covers this panel: float a line at the top of the screen too (not in the post text,
        // so the user can't forget to delete it and post it)
        ShareHint.shared.show(L.t("ins.share.pasteToast"))
    }

    private func more() {
        guard let r = render(), let url = ShareExport.tempFile(r.png), let v = anchor.view else { return }
        let picker = NSSharingServicePicker(items: [url, ShareExport.text(kind, stats)])
        picker.show(relativeTo: v.bounds, of: v, preferredEdge: .minY)
    }
}

/// The line floated at the top of the screen when opening the X / LinkedIn compose page, "Image copied · press ⌘V in your post to add it";
/// fades out after 4.5 seconds.
/// Floats above the browser (the status bar level), ignores the mouse, doesn't take focus (⌘V in the web page still works), doesn't hide when switching apps;
/// shows on the screen the mouse is on (the button was just clicked on that screen, so the browser most likely opened there too)
@MainActor
final class ShareHint {
    static let shared = ShareHint()
    private var panel: NSPanel?
    private var generation = 0
    var windowNumber: Int? { panel?.windowNumber }

    func show(_ text: String, seconds: Double = 4.5) {
        let view = NSHostingView(rootView: ShareHintView(text: text))
        let size = view.fittingSize
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let p = panel ?? makePanel()
        panel = p
        p.contentView = view
        p.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.maxY - size.height - 6, width: size.width, height: size.height), display: true)
        generation += 1
        let gen = generation
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; p.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == gen else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; p.animator().alphaValue = 0 }, completionHandler: {
                MainActor.assumeIsolated { if self.generation == gen { p.orderOut(nil) } }
            })
        }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false            // shadow drawn in SwiftUI (space left around it)
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false    // panels hide by default when the app loses focus, and we lose focus as soon as the browser opens
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isReleasedWhenClosed = false
        return p
    }
}

private struct ShareHintView: View {
    var text: String
    var body: some View {
        HStack(spacing: 10) {
            IconView(icon: .check, size: 10, color: CardStyle.white, weight: 2)
                .frame(width: 20, height: 20).background(Circle().fill(CardStyle.red))
            Text(text).font(.system(size: 14, weight: .semibold)).foregroundStyle(CardStyle.white).lineLimit(1).fixedSize()
        }
        .padding(.leading, 10).padding(.trailing, 18).frame(height: 40)
        .background(Capsule().fill(CardStyle.rgb(0x141414, 0.94)))
        .overlay(Capsule().strokeBorder(CardStyle.white.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
        .padding(18)   // room for the shadow
        .fixedSize()
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}

/// The system share menu has to attach to an NSView: use this empty view behind the "More" button
final class ShareAnchor {
    weak var view: NSView?
}

private struct ShareAnchorView: NSViewRepresentable {
    let anchor: ShareAnchor
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        anchor.view = v
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { anchor.view = v }
}

// MARK: - Export

@MainActor
enum ShareExport {
    static let link = "https://say.here"

    struct Rendered {
        var image: NSImage
        var png: Data
    }

    enum Site { case x, linkedIn }

    /// Render the card as a 1080×1080 PNG
    static func render(_ kind: ShareCardKind, _ s: InsightStats) -> Rendered? {
        let r = ImageRenderer(content: ShareCard(kind: kind, s: s))
        r.scale = 2
        guard let cg = r.cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = NSSize(width: ShareCard.side, height: ShareCard.side)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return Rendered(image: img, png: png)
    }

    /// Put the image on the clipboard (PNG + TIFF, so every app can paste it)
    static func copy(_ r: Rendered) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setData(r.png, forType: .png)
        if let tiff = r.image.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        pb.writeObjects([item])
    }

    static var fileName: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return "Say Here " + f.string(from: Date()) + ".png"
    }

    /// For system share: write to a temp folder (AirDrop and mail attachments get this file name)
    static func tempFile(_ png: Data) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SayHere-Share", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName)
        return (try? png.write(to: url, options: .atomic)) != nil ? url : nil
    }

    /// The prefilled post (in the UI language): first line is "my" result, then after a blank line what Say Here is,
    /// inviting the reader to try it with the link, and a hashtag at the end.
    /// Most people who see the post have never heard of Say Here, so the second paragraph needs one sentence on what it does, not just "try it too"
    static func text(_ kind: ShareCardKind, _ s: InsightStats) -> String {
        headline(kind, s) + "\n\n" + L.t("ins.share.cta", link) + "\n\n#SayHere"
    }

    private static func headline(_ kind: ShareCardKind, _ s: InsightStats) -> String {
        switch kind {
        case .speed, .words, .saved, .apps:   // speaking speed, words, time saved, apps: all use the "words spoken, times faster than typing" sentence
            if let x = s.speedup, x >= 1.05 {
                return L.t(s.range == .week ? "ins.share.textWeek" : "ins.share.textAll", Fmt.number(s.words), InsightFmt.ratio(x))
            }
            // When the card says "Last 7 days", the post must say the last 7 days too, so it isn't read as a total
            return L.t(s.range == .week ? "ins.share.textWordsWeek" : "ins.share.textWords", Fmt.number(s.words))
        case .pointing:
            return L.t(s.range == .week ? "ins.share.textPointWeek" : "ins.share.textPoint", Fmt.number(s.points))
        case .streak:
            return s.streak >= 2 ? L.t("ins.share.textStreak", s.streak) : L.t("ins.share.textDays", s.perDay.count)
        }
    }

    /// Open the X / LinkedIn web compose page, prefilled with a sentence and the link (the user pastes the image themselves)
    static func open(_ site: Site, text: String) {
        let url: String
        switch site {
        case .x: url = "https://x.com/intent/post?text=" + enc(text)   // the link is already in the text, so no url parameter (that would append it at the end, after the hashtag)
        case .linkedIn: url = "https://www.linkedin.com/feed/?shareActive=true&text=" + enc(text)
        }
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    private static func enc(_ s: String) -> String {
        var ok = CharacterSet.alphanumerics
        ok.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: ok) ?? ""
    }
}

// MARK: - Preview (--main-preview share / cards, for checking screenshots)

struct SharePreview: View {
    var cards = false
    var body: some View {
        let range = InsightRange(rawValue: UserDefaults.standard.string(forKey: "insightsRange") ?? "") ?? .week
        let s = InsightStats.make(History.shared.usage, range: range)
        if cards {
            // Three per row, scaled to 0.6 of the exported size
            let rows = stride(from: 0, to: s.shareKinds.count, by: 3).map { Array(s.shareKinds[$0..<min($0 + 3, s.shareKinds.count)]) }
            VStack(alignment: .leading, spacing: 24) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 24) {
                        ForEach(row) { k in
                            ShareCard(kind: k, s: s).scaleEffect(0.6).frame(width: ShareCard.side * 0.6, height: ShareCard.side * 0.6)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(MP.chrome)
            .onAppear {
                // Environment variable SAYHERE_CARD_EXPORT=prefix: write each card as a PNG the way it's exported (ImageRenderer)
                guard let prefix = ProcessInfo.processInfo.environment["SAYHERE_CARD_EXPORT"] else { return }
                for k in s.shareKinds {
                    try? ShareExport.render(k, s)?.png.write(to: URL(fileURLWithPath: "\(prefix)-\(k.rawValue).png"))
                }
            }
        } else {
            SharePanel(stats: s, close: {}).frame(maxWidth: .infinity, maxHeight: .infinity).background(MP.chrome)
                .onAppear {
                    // Environment variable SAYHERE_TOAST_SHOT=path: actually float that hint and capture only the hint window
                    guard let path = ProcessInfo.processInfo.environment["SAYHERE_TOAST_SHOT"] else { return }
                    ShareHint.shared.show(L.t("ins.share.pasteToast"), seconds: 2)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        guard let n = ShareHint.shared.windowNumber else { return }
                        let shot = Process()
                        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        shot.arguments = ["-x", "-o", "-l\(n)", path]
                        try? shot.run(); shot.waitUntilExit()
                    }
                }
        }
    }
}
