import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 分享面板（数据页右上角“分享”）
// 一组方形的分享卡片，左右切换，每张只讲一件事（没有数据的卡不出现）：说话速度、说了多少字、省下的打字时间、边说边指、连续天数、在哪些 App 里说。
// 这一版：每张卡一种自己的浓底色（信号红、墨黑、钴蓝、琥珀、纸色），
// 背后一道很大的“光迹”——鼠标指示画出的那种绕一圈的线，末尾一颗点——同色系、只做装饰；
// 一句大标题（第一人称）、数字放在白色圆角块里；能换算成好懂的说法时给一句（几页纸），换算的依据写在卡上，不编数据。
// 不做“前 x%”这类需要全体用户数据的说法；卡上只有数字，没有说过的内容。底部是标志和 say.here。
// 能做的：复制图片、存成图片、发到 X / LinkedIn、系统分享（信息、邮件、隔空投送……）。
// X 和 LinkedIn 在 macOS 上没有内置的分享服务：先把图片复制到剪贴板，再打开它们网页版的发帖页（预填一句话和 say.here 链接），
// 面板里提示“按 ⌘V 粘贴图片”。以后有了账户，可以在卡片底部加个人邀请链接。

enum ShareCardKind: String, CaseIterable, Identifiable {
    case speed, words, saved, pointing, streak, apps
    var id: String { rawValue }
}

/// 一张卡的配色：底色、上面的字和标志、光迹（同色系的装饰）和光迹末尾那颗点。导出成图片，不跟着窗口深浅色变
struct CardStyle {
    var bg: Color
    var fg: Color          // 底上的大标题、标志
    var trail: Color       // 背后的大光迹
    var dot: Color         // 光迹末尾的点、标志里的点
    var variant: Int       // 光迹的位置、角度（每张卡不一样）
    var showDot = true     // 边说边指那张：卡上另画一圈真正的指示光迹，背景的点就不要了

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
    /// 有数据的卡片（至少一张）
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

    /// 说了多少字相当于几页纸：按每页 500 字（词）算，卡上写明
    var pages: Double { Double(words) / 500 }
}

// MARK: - 卡片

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

    /// 右上角：哪段时间（连续天数卡写今天的日期）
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

    // MARK: 各张卡

    /// 说话速度：大数字 + 半圆表（红色走到我的速度，灰色刻度是打字），下面一颗白色胶囊“比打字快 x 倍”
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

    /// 说了多少字：大数字 +“字，一个都没打”，下面换算成几页纸（每页按 500 字算，卡上写明），一排小纸页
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

    /// 省下的打字时间：不到两小时写分钟，否则写小时（一位小数）；换算依据写在下面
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

    /// 边说边指：两块白色数字（指了几处、截了几张图）+ 一句话
    @ViewBuilder private var pointing: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Tile(padding: 24) { small(s.points, L.t("ins.point.points")) }
                Tile(padding: 24) { small(s.shots, L.t("ins.point.shots")) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .overlay { PointerLoop() }   // 像录制时鼠标指示那样，一圈光迹把两个数字圈起来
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

    /// 连续天数（不到 2 天时换成用了几天）+ 最近 20 周的格子 + 一共说了多少字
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

    /// 在哪些 App 里说：图标、名字、横条、次数（最多 5 个）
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

/// 白色圆角块（数字都放在这里面）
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

/// 白块里的大数字（墨色、紧一点的字距）
private struct Number: View {
    var text: String
    var size: CGFloat
    init(_ text: String, size: CGFloat) { self.text = text; self.size = size }
    var body: some View {
        Text(text).font(.system(size: size, weight: .bold).monospacedDigit()).kerning(-size * 0.045)
            .foregroundStyle(CardStyle.ink).lineLimit(1).minimumScaleFactor(0.45)
    }
}

/// 背后的大光迹：鼠标指示画出来的那种线，绕一圈多一点，末尾一颗点停在卡片边上（露出半颗，不压到字）。
/// 每张卡停的位置、大小、角度不同；同色系，只做装饰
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

    /// 略往外扩的椭圆螺线（转 1.1 圈），整体挪到末尾正好落在指定的卡片边上
    static func trail(_ variant: Int, _ size: CGSize) -> (Path, CGPoint) {
        // (末尾落点 x, y（按边长）, 末尾朝哪个方向离开圆心（度，0 = 右、90 = 下）, 半径 x, y, 旋转角度)
        let v: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (1.00, 0.80, 0, 0.54, 0.38, -12),     // 说话速度：右边偏下
            (0.56, 1.00, 90, 0.50, 0.40, 16),     // 字数：底边
            (0.00, 0.80, 180, 0.50, 0.38, 18),    // 省下的时间：左边偏下
            (0.64, 0.00, 270, 0.52, 0.36, -10),   // 边说边指：顶边
            (1.00, 0.42, 0, 0.46, 0.46, 8),       // 连续天数：右边
            (0.30, 0.00, 270, 0.50, 0.36, 14),    // App：顶边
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

/// 边说边指那张卡上的“指示光迹”：贴着两块数字外面绕一圈多一点（方圆形，不压到数字），白线、红色的头，和录制时鼠标指示一样
private struct PointerLoop: View {
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let c = CGPoint(x: w / 2, y: h / 2)
            let rx = w / 2 + 16, ry = h / 2 + 15
            let turn: CGFloat = 2.25 * .pi
            let aEnd: CGFloat = -0.2 * .pi   // 收在右上角往外
            let pts: [CGPoint] = (0...220).map { i in
                let t = CGFloat(i) / 220
                let a = aEnd - turn + t * turn
                let k = 0.985 + 0.07 * t
                // 超椭圆（n = 5）：贴着圆角矩形走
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

/// 速度表：半圆刻度，红色走到我的速度（末尾一颗红点），灰色短刻度是打字的速度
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

/// 一叠小纸页：说了几页就画几张（最多 8 张，多了就叠起来）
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

/// 卡片底部的标志：声线 + 点 + Say Here（颜色跟着卡片）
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
        .environment(\.layoutDirection, .leftToRight)   // 标志不跟着从右往左排
    }
}

/// 卡片里的活跃格子（没有月份、星期，格子更大）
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
        .frame(height: 139)   // 卡片里白块内宽 404：20 列，格子约 16.4，7 行 + 6 个间隔
        .environment(\.layoutDirection, .leftToRight)
    }
}

// MARK: - 面板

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
        // 从右往左的语言里面板是镜像的（“上一张”在右边）：方向键跟着按钮的位置走
        .keyboardShortcut((icon == .prev) != L.isRightToLeft ? .leftArrow : .rightArrow, modifiers: [])
        .help(L.t(icon == .prev ? "ins.share.prev" : "ins.share.next"))
    }

    // MARK: 操作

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
        // 发帖页一打开，浏览器就把这个面板挡住了：屏幕顶上再浮一句（不写进帖子正文，免得用户忘了删就发出去）
        ShareHint.shared.show(L.t("ins.share.pasteToast"))
    }

    private func more() {
        guard let r = render(), let url = ShareExport.tempFile(r.png), let v = anchor.view else { return }
        let picker = NSSharingServicePicker(items: [url, ShareExport.text(kind, stats)])
        picker.show(relativeTo: v.bounds, of: v, preferredEdge: .minY)
    }
}

/// 打开 X / LinkedIn 发帖页时屏幕顶上浮的一句“图片已复制 · 在帖子里按 ⌘V 粘贴”，4.5 秒后淡出。
/// 浮在浏览器上面（状态栏那一层），不接鼠标、不抢焦点（不影响在网页里按 ⌘V），切到别的 App 也不藏起来；
/// 出现在鼠标所在的屏幕（刚在这块屏幕上点了按钮，浏览器多半也开在这里）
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
        p.hasShadow = false            // 影子在 SwiftUI 里画（四周留了空）
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false    // 面板默认在 App 失去焦点时藏起来，而浏览器一打开我们就失去焦点了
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
        .padding(18)   // 给影子留地方
        .fixedSize()
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}

/// 系统分享菜单要挂在一个 NSView 上：拿“更多”按钮背后的这个空视图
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

// MARK: - 导出

@MainActor
enum ShareExport {
    static let link = "https://say.here"

    struct Rendered {
        var image: NSImage
        var png: Data
    }

    enum Site { case x, linkedIn }

    /// 卡片画成 1080×1080 的 PNG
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

    /// 图片放进剪贴板（PNG + TIFF，各 App 都能粘）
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

    /// 系统分享用：写到临时目录（隔空投送、邮件附件拿到的是这个文件名）
    static func tempFile(_ png: Data) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SayHere-Share", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName)
        return (try? png.write(to: url, options: .atomic)) != nil ? url : nil
    }

    /// 预填的帖子（跟界面语言）：第一行是“我”的成绩，空一行说 Say Here 是什么、邀请对方试试并附链接，最后一个话题标签。
    /// 看到帖子的人多半没听说过 Say Here，所以第二段要一句话讲清楚它干什么，而不只是“你也来试试”
    static func text(_ kind: ShareCardKind, _ s: InsightStats) -> String {
        headline(kind, s) + "\n\n" + L.t("ins.share.cta", link) + "\n\n#SayHere"
    }

    private static func headline(_ kind: ShareCardKind, _ s: InsightStats) -> String {
        switch kind {
        case .speed, .words, .saved, .apps:   // 说话速度、字数、省下的时间、App：都用“说了多少字、比打字快几倍”这一句
            if let x = s.speedup, x >= 1.05 {
                return L.t(s.range == .week ? "ins.share.textWeek" : "ins.share.textAll", Fmt.number(s.words), InsightFmt.ratio(x))
            }
            // 卡片上写着“近 7 天”时，帖子也要说是最近 7 天，别读成一共
            return L.t(s.range == .week ? "ins.share.textWordsWeek" : "ins.share.textWords", Fmt.number(s.words))
        case .pointing:
            return L.t(s.range == .week ? "ins.share.textPointWeek" : "ins.share.textPoint", Fmt.number(s.points))
        case .streak:
            return s.streak >= 2 ? L.t("ins.share.textStreak", s.streak) : L.t("ins.share.textDays", s.perDay.count)
        }
    }

    /// 打开 X / LinkedIn 网页版的发帖页，预填一句话和链接（图片要用户自己粘贴）
    static func open(_ site: Site, text: String) {
        let url: String
        switch site {
        case .x: url = "https://x.com/intent/post?text=" + enc(text)   // 链接已经在正文里，不再用 url 参数（那样会接在最后、排在话题标签后面）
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

// MARK: - 预览（--main-preview share / cards，截图核对用）

struct SharePreview: View {
    var cards = false
    var body: some View {
        let range = InsightRange(rawValue: UserDefaults.standard.string(forKey: "insightsRange") ?? "") ?? .week
        let s = InsightStats.make(History.shared.usage, range: range)
        if cards {
            // 一行三张，按导出的样子缩到 0.6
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
                // 环境变量 SAYHERE_CARD_EXPORT=前缀：把每张卡按导出的样子（ImageRenderer）写成 PNG
                guard let prefix = ProcessInfo.processInfo.environment["SAYHERE_CARD_EXPORT"] else { return }
                for k in s.shareKinds {
                    try? ShareExport.render(k, s)?.png.write(to: URL(fileURLWithPath: "\(prefix)-\(k.rawValue).png"))
                }
            }
        } else {
            SharePanel(stats: s, close: {}).frame(maxWidth: .infinity, maxHeight: .infinity).background(MP.chrome)
                .onAppear {
                    // 环境变量 SAYHERE_TOAST_SHOT=路径：真的浮出那句提示，只截这个提示窗口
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
