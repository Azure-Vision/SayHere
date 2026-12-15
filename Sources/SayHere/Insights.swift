import AppKit
import SwiftUI

// MARK: - 数据页（侧边栏“数据”）
// 从 usage.json（History.usage，每段录制一条数字）算：说话速度、比打字快几倍、省下的时间；边说边指；结果去了哪；
// 整理帮你改了什么（Cleanup.swift，2026-11 起才记）；活跃日历和连续天数；总量。可切“近 7 天 / 全部”。
// 全部在本机算，不上传。右上角“分享”打开分享面板（InsightsShare.swift）。
// 不做“速度排名前 1%”这类需要全体用户数据的说法。

enum InsightRange: String {
    case week, all
}

struct InsightStats {
    var range: InsightRange = .week
    var words = 0, recordings = 0, shots = 0, points = 0
    /// 有字、有时长的录制：一共多少字、说了多久、同样的字打出来要多久（算速度用）
    var talkWords = 0
    var talkSeconds = 0.0
    var typingSeconds = 0.0
    var savedSeconds = 0.0
    var apps: [(name: String, bundleID: String?, count: Int)] = []
    var pasted = 0, copied = 0
    /// 整理改了什么：有记录的录制段数（0 = 这段时间都没记，不显示这一块）、从哪天开始记的
    var cleaned = 0, fillers = 0, fixes = 0
    var cleanupSince: Date?
    // 下面这些不分范围（日历、连续天数看的是全部）
    var perDay: [Date: Int] = [:]   // 每天说的字（有录制的天才有）
    var streak = 0, longest = 0
    var allWords = 0
    var activeDays = 0              // 这个范围里有录制的天数

    var isEmpty: Bool { recordings == 0 }
    /// 说话的总时长太短（不到 20 秒）时速度不准，不显示
    var wpm: Double? { talkSeconds >= 20 && talkWords > 0 ? Double(talkWords) / (talkSeconds / 60) : nil }
    var typingWpm: Double? { typingSeconds > 0 ? Double(talkWords) / (typingSeconds / 60) : nil }
    var speedup: Double? { wpm != nil && typingSeconds > 0 ? typingSeconds / talkSeconds : nil }

    static func make(_ usage: [UsageEntry], range: InsightRange, now: Date = Date()) -> InsightStats {
        var s = InsightStats(range: range)
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let from = range == .week ? cal.date(byAdding: .day, value: -6, to: today) ?? today : .distantPast
        var apps: [String: (String?, Int)] = [:]
        var days = Set<Date>()
        for u in usage {
            let day = cal.startOfDay(for: u.date)
            s.perDay[day, default: 0] += u.words
            s.allWords += u.words
            guard day >= from else { continue }
            days.insert(day)
            s.words += u.words
            s.recordings += 1
            s.shots += u.shots
            s.points += u.points
            if u.words > 0, u.duration > 0 {
                s.talkWords += u.words
                s.talkSeconds += u.duration
                s.typingSeconds += u.typingSeconds
            }
            if u.pasted == true {
                s.pasted += 1
                if let a = u.app { apps[a] = (u.bundleID ?? apps[a]?.0, (apps[a]?.1 ?? 0) + 1) }
            } else if u.pasted == false {
                s.copied += 1
            }
            if let f = u.fillers {
                s.cleaned += 1
                s.fillers += f
                s.fixes += u.fixes ?? 0
                if s.cleanupSince.map({ u.date < $0 }) ?? true { s.cleanupSince = u.date }
            }
        }
        // 省下的时间和“比打字快几倍”用同一组录制、同一组总数：逐段只算省下的会和速度对不上（比打字慢时还显示省了时间）
        s.savedSeconds = max(0, s.typingSeconds - s.talkSeconds)
        s.activeDays = days.count
        s.apps = apps.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0 }
        // 连续天数：从今天往回数（今天还没录也不断，从昨天数起）
        // 往回一天也要取当天零点：夏令时从零点开始的地方（智利、埃及…），今天从 01:00 算起，减一天会落在昨天 01:00，对不上 perDay 的键
        var d = s.perDay[today] != nil ? today : cal.startOfDay(for: cal.date(byAdding: .day, value: -1, to: today) ?? today)
        while s.perDay[d] != nil {
            s.streak += 1
            d = cal.startOfDay(for: cal.date(byAdding: .day, value: -1, to: d) ?? d)
        }
        var run = 0, last: Date?
        for day in s.perDay.keys.sorted() {
            run = last.flatMap { cal.date(byAdding: .day, value: 1, to: $0) }.map { cal.startOfDay(for: $0) } == day ? run + 1 : 1
            s.longest = max(s.longest, run)
            last = day
        }
        return s
    }
}

// MARK: - 页面

struct InsightsPage: View {
    @ObservedObject private var history = History.shared
    @AppStorage("insightsRange") private var rangeRaw = InsightRange.week.rawValue
    @State private var sharing = false

    private var range: InsightRange { InsightRange(rawValue: rangeRaw) ?? .week }

    var body: some View {
        let s = InsightStats.make(history.usage, range: range)
        let ready = history.loaded && !s.isEmpty   // 数据还没读完、这段时间没有录制时，分享置灰
        PageScroll(title: L.t("main.page.insights"), subtitle: L.t("ins.sub"), maxWidth: 880) {
            HStack(spacing: 10) {
                RangePicker(range: $rangeRaw)
                Button { sharing = true } label: {
                    HStack(spacing: 7) {
                        IconView(icon: .share, size: 14, color: MP.panel, weight: 1.5)
                        Text(L.t("ins.share"))
                    }
                }
                .buttonStyle(InkButtonStyle(small: true))
                .disabled(!ready)
                .opacity(ready ? 1 : 0.4)
                .help(ready ? L.t("ins.share.title") : L.t("ins.share.notReady"))
            }
        } content: {
            if !history.loaded && history.usage.isEmpty {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(60)
            } else if history.usage.isEmpty {
                InsightsEmpty(text: L.t("ins.empty"))
            } else if s.isEmpty {
                InsightsEmpty(text: L.t("ins.emptyWeek"), button: L.t("ins.showAll")) { rangeRaw = InsightRange.all.rawValue }
            } else {
                sections(s)
            }
        }
        .sheet(isPresented: $sharing) {
            SharePanel(stats: s) { sharing = false }
        }
        .onAppear { history.reload() }
    }

    @ViewBuilder private func sections(_ s: InsightStats) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if s.wpm != nil { SpeedCard(s: s) }
            HStack(spacing: 16) {
                Tile(value: Fmt.number(s.words), label: L.t("main.stat.words"))
                Tile(value: Fmt.number(s.recordings), label: L.t("main.stat.recordings"))
                Tile(value: InsightFmt.duration(s.talkSeconds), label: L.t("ins.total.talk"))
            }
            .fixedSize(horizontal: false, vertical: true)
            CalendarCard(s: s)
            HStack(alignment: .top, spacing: 16) {
                PointCard(s: s).frame(maxHeight: .infinity, alignment: .top)
                if s.cleaned > 0 { CleanupCard(s: s).frame(maxHeight: .infinity, alignment: .top) }
            }
            .fixedSize(horizontal: false, vertical: true)
            AppsCard(s: s)
        }
    }
}

/// 一张卡片的底和边（和首页一样：纯白、很浅的描边）
private struct InsightCard<C: View>: View {
    var title: String? = nil
    var help: String? = nil
    var padding: CGFloat = 22
    var trailing: AnyView? = nil
    var content: C

    init(title: String? = nil, help: String? = nil, padding: CGFloat = 22, trailing: AnyView? = nil, @ViewBuilder content: () -> C) {
        self.title = title; self.help = help; self.padding = padding; self.trailing = trailing; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let title {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title).font(.system(size: 13.5, weight: .semibold))
                    if let help { IconView(icon: .info, size: 12, color: MP.faint, weight: 1.1).help(help) }
                    Spacer(minLength: 8)
                    if let trailing { trailing }
                }
            }
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}

/// 近 7 天 / 全部
private struct RangePicker: View {
    @Binding var range: String
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            seg(.week, L.t("ins.range.week"))
            seg(.all, L.t("ins.range.all"))
        }
        .padding(3)
        .background(Capsule().fill(MP.soft.opacity(0.8)))
    }

    private func seg(_ r: InsightRange, _ title: String) -> some View {
        let on = range == r.rawValue
        return Button { withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { range = r.rawValue } } label: {
            Text(title).font(.system(size: 12.5, weight: on ? .semibold : .medium)).lineLimit(1).fixedSize()
                .foregroundStyle(on ? MP.ink : MP.muted)
                .padding(.horizontal, 12).frame(height: 24)
                .background {
                    if on {
                        Capsule().fill(MP.card).shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                            .matchedGeometryEffect(id: "seg", in: ns)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct InsightsEmpty: View {
    var text: String
    var button: String? = nil
    var action: () -> Void = {}
    var body: some View {
        VStack(spacing: 14) {
            BrandMark(height: 26).opacity(0.85)
            Text(text).font(.system(size: 13.5)).foregroundStyle(MP.muted).lineSpacing(3).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let button { Button(button, action: action).buttonStyle(SoftButtonStyle()) }
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity).padding(.vertical, 64)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}

// MARK: 说话速度

private struct SpeedCard: View {
    var s: InsightStats
    var body: some View {
        InsightCard(title: L.t("ins.speed.title"), help: L.t("ins.speed.help")) {
            HStack(alignment: .bottom, spacing: 28) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Fmt.number(Int((s.wpm ?? 0).rounded()))).font(.system(size: 56, weight: .semibold).monospacedDigit()).kerning(-1.6)
                        Text(L.t("ins.speed.unit")).font(.system(size: 14)).foregroundStyle(MP.muted).fixedSize()
                    }
                    if let x = s.speedup, x >= 1.05 {
                        HStack(spacing: 8) {
                            Circle().fill(MP.red).frame(width: 7, height: 7)
                            Text(L.t("ins.speed.faster", InsightFmt.ratio(x))).font(.system(size: 15, weight: .semibold))
                        }
                    }
                    if s.savedSeconds >= 30 {
                        Text(L.t("ins.speed.saved", InsightFmt.duration(s.savedSeconds))).font(.system(size: 13)).foregroundStyle(MP.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                // 说话和打字（估算）各一条，长度按每分钟字数比
                if let you = s.wpm, let typing = s.typingWpm {
                    VStack(alignment: .leading, spacing: 14) {
                        bar(L.t("ins.speed.you"), you, max(you, typing), MP.ink)
                        bar(L.t("ins.speed.typing"), typing, max(you, typing), MP.faint.opacity(0.6))
                    }
                    .frame(maxWidth: 300)
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func bar(_ label: String, _ v: Double, _ peak: Double, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).font(.system(size: 12)).foregroundStyle(MP.muted).lineLimit(1)
                Spacer()
                Text(Fmt.number(Int(v.rounded()))).font(.system(size: 12, weight: .semibold).monospacedDigit())
            }
            GeometryReader { g in
                Capsule().fill(MP.soft.opacity(0.7)).overlay(alignment: .leading) {
                    Capsule().fill(color).frame(width: max(6, g.size.width * CGFloat(v / max(peak, 1))))
                }
            }
            .frame(height: 8)
        }
    }
}

private struct Tile: View {
    var value: String
    var label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.system(size: 26, weight: .semibold).monospacedDigit()).kerning(-0.6).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.system(size: 12.5)).foregroundStyle(MP.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20).padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}

// MARK: 活跃日历

private struct CalendarCard: View {
    var s: InsightStats
    var body: some View {
        InsightCard(title: L.t("ins.cal.title"), trailing: AnyView(summary)) {
            ActivityGrid(perDay: s.perDay)
        }
    }

    private var summary: some View {
        HStack(spacing: 14) {
            if s.streak > 0 {
                HStack(spacing: 6) {
                    Circle().fill(MP.red).frame(width: 6, height: 6)
                    Text(L.t("ins.cal.streak", s.streak)).font(.system(size: 12.5, weight: .semibold))
                }
            }
            if s.longest > 1 { Text(L.t("ins.cal.longest", s.longest)).font(.system(size: 12.5)).foregroundStyle(MP.muted) }
            Text(L.t("ins.cal.active", s.activeDays)).font(.system(size: 12.5)).foregroundStyle(MP.muted)
        }
        .lineLimit(1)
    }
}

/// 按天的格子：一列一周，最右边是这周；颜色越深说得越多，今天是信号红
struct ActivityGrid: View {
    var perDay: [Date: Int]
    var cell: CGFloat = 13
    var gap: CGFloat = 3
    var labels = true

    var body: some View {
        let label: CGFloat = labels ? 26 : 0
        GeometryReader { g in
            let cols = max(6, min(53, Int((g.size.width - label + gap) / (cell + gap))))
            let weeks = Self.weeks(cols)
            let peak = Double(max(1, weeks.flatMap { $0 }.compactMap { $0.flatMap { perDay[$0] } }.max() ?? 1))
            VStack(alignment: .leading, spacing: 6) {
                if labels {
                    // 月份：标在含有这个月 1 号的那一列上面
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(weeks.enumerated()), id: \.offset) { n, w in
                            if n > 0, let first = Self.monthStart(w) {
                                Text(InsightFmt.month(first)).font(.system(size: 10.5)).foregroundStyle(MP.faint).fixedSize()
                                    .offset(x: label + CGFloat(n) * (cell + gap))
                            }
                        }
                    }
                    .frame(height: 12, alignment: .topLeading)
                }
                HStack(alignment: .top, spacing: gap) {
                    if labels {
                        VStack(alignment: .leading, spacing: gap) {
                            ForEach(0..<7, id: \.self) { r in
                                Text(r % 2 == 1 ? InsightFmt.weekday(row: r) : "").font(.system(size: 10)).foregroundStyle(MP.faint)
                                    .frame(width: label - gap, height: cell, alignment: .leading)
                            }
                        }
                    }
                    ForEach(Array(weeks.enumerated()), id: \.offset) { _, w in
                        VStack(spacing: gap) {
                            ForEach(0..<7, id: \.self) { r in
                                if let d = w[r] { square(d, peak) } else { Color.clear.frame(width: cell, height: cell) }
                            }
                        }
                    }
                }
                if labels { legend.padding(.leading, label).padding(.top, 4) }
            }
        }
        .frame(height: 7 * (cell + gap) - gap + (labels ? 18 + 26 : 0))
    }

    private func square(_ d: Date, _ peak: Double) -> some View {
        let words = perDay[d]
        let today = Calendar.current.isDateInToday(d)
        return RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(words == nil ? MP.soft.opacity(0.75) : (today ? MP.red : MP.ink.opacity(Self.level(Double(words ?? 0) / peak))))
            .overlay {
                if today && words == nil { RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(MP.red, lineWidth: 1.2) }
            }
            .frame(width: cell, height: cell)
            .help(Fmt.day(d) + " · " + L.t("ins.cal.day", Fmt.number(words ?? 0)))
    }

    /// 有录制的天分四档深浅（按这段时间里最多的一天比）
    static func level(_ ratio: Double) -> Double {
        ratio > 0.66 ? 0.9 : ratio > 0.33 ? 0.65 : ratio > 0.1 ? 0.42 : 0.24
    }

    private var legend: some View {
        HStack(spacing: 4) {
            Text(L.t("ins.cal.less")).font(.system(size: 10.5)).foregroundStyle(MP.faint).padding(.trailing, 2)
            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(MP.soft.opacity(0.75)).frame(width: 10, height: 10)
            ForEach([0.05, 0.2, 0.5, 0.9], id: \.self) { r in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(MP.ink.opacity(Self.level(r))).frame(width: 10, height: 10)
            }
            Text(L.t("ins.cal.more")).font(.system(size: 10.5)).foregroundStyle(MP.faint).padding(.leading, 2)
            Spacer(minLength: 12)
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(MP.red).frame(width: 10, height: 10)
                Text(L.t("main.today")).font(.system(size: 10.5)).foregroundStyle(MP.faint)
            }
        }
    }

    /// 最近 cols 周，每周 7 天（按系统设置的一周第一天）；今天以后的格子是 nil
    static func weeks(_ cols: Int) -> [[Date?]] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let weekStart = cal.dateInterval(of: .weekOfYear, for: today).map { cal.startOfDay(for: $0.start) } ?? today
        guard let first = cal.date(byAdding: .day, value: -7 * (cols - 1), to: weekStart) else { return [] }
        return (0..<cols).map { c in
            (0..<7).map { r in
                guard let d = cal.date(byAdding: .day, value: c * 7 + r, to: first) else { return nil }
                return d > today ? nil : cal.startOfDay(for: d)
            }
        }
    }

    /// 这一列里某个月的 1 号（没有就是 nil）。第一列不标：常常是半个月，标了会和下一个月份挤在一起
    static func monthStart(_ week: [Date?]) -> Date? {
        week.compactMap { $0 }.first { Calendar.current.component(.day, from: $0) == 1 }
    }
}

// MARK: 边说边指

private struct PointCard: View {
    var s: InsightStats
    var body: some View {
        InsightCard(title: L.t("ins.point.title")) {
            HStack(alignment: .firstTextBaseline, spacing: 28) {
                number(s.points, L.t("ins.point.points"))
                number(s.shots, L.t("ins.point.shots"))
            }
            Text(L.t("ins.point.detail", InsightFmt.ratio(Double(s.points + s.shots) / Double(max(1, s.recordings)))))
                .font(.system(size: 12.5)).foregroundStyle(MP.muted).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func number(_ n: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(Fmt.number(n)).font(.system(size: 30, weight: .semibold).monospacedDigit()).kerning(-0.6)
            Text(label).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: 整理帮你改了什么

private struct CleanupCard: View {
    var s: InsightStats
    var body: some View {
        InsightCard(title: L.t("ins.clean.title")) {
            HStack(alignment: .firstTextBaseline, spacing: 28) {
                number(s.fillers, L.t("ins.clean.fillers"))
                number(s.fixes, L.t("ins.clean.fixes"))
            }
            Text(L.t("ins.clean.detail", s.cleanupSince.map(InsightFmt.monthDay) ?? ""))
                .font(.system(size: 12.5)).foregroundStyle(MP.muted).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func number(_ n: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(Fmt.number(n)).font(.system(size: 30, weight: .semibold).monospacedDigit()).kerning(-0.6)
            Text(label).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: 结果去了哪

private struct AppsCard: View {
    var s: InsightStats
    var body: some View {
        InsightCard(title: L.t("ins.apps.title")) {
            if s.pasted + s.copied > 0 { split }
            if s.apps.isEmpty {
                Text(L.t("ins.apps.none")).font(.system(size: 12.5)).foregroundStyle(MP.muted)
            } else {
                let top = Array(s.apps.prefix(6))
                let peak = max(1, top.first?.count ?? 1)
                VStack(spacing: 12) {
                    ForEach(top, id: \.name) { a in
                        HStack(spacing: 10) {
                            AppIcon(bundleID: a.bundleID, size: 20)
                            Text(a.name).font(.system(size: 13)).lineLimit(1).frame(width: 150, alignment: .leading)
                            GeometryReader { g in
                                Capsule().fill(MP.ink.opacity(0.75)).frame(width: max(5, g.size.width * CGFloat(a.count) / CGFloat(peak)), height: 6)
                                    .frame(maxHeight: .infinity, alignment: .center)
                            }
                            .frame(height: 20)
                            Text(Fmt.number(a.count)).font(.system(size: 12.5, weight: .medium).monospacedDigit()).foregroundStyle(MP.muted)
                                .frame(minWidth: 28, alignment: .trailing)
                        }
                    }
                }
            }
        }
    }

    /// 直接粘贴 vs 复制（弹出结果卡片）的比例
    private var split: some View {
        let total = Double(s.pasted + s.copied)
        let p = Double(s.pasted) / total
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { g in
                HStack(spacing: 3) {
                    if s.pasted > 0 { Capsule().fill(MP.ink.opacity(0.85)).frame(width: max(6, (g.size.width - 3) * p)) }
                    if s.copied > 0 { Capsule().fill(MP.faint.opacity(0.45)) }
                }
            }
            .frame(height: 8)
            HStack(spacing: 18) {
                legend(MP.ink.opacity(0.85), L.t("ins.apps.pasted"), InsightFmt.percent(p))
                legend(MP.faint.opacity(0.45), L.t("ins.apps.copied"), InsightFmt.percent(1 - p))
            }
        }
        .padding(.bottom, 6)
    }

    private func legend(_ c: Color, _ label: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(c).frame(width: 7, height: 7)
            Text(label).font(.system(size: 12)).foregroundStyle(MP.muted).lineLimit(1)
            Text(value).font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
    }
}

// MARK: - 格式

@MainActor
enum InsightFmt {
    private static var cache: [String: Formatter] = [:]
    private static func make<F: Formatter>(_ key: String, _ build: () -> F) -> F {
        let k = L.code + "|" + key
        if let f = cache[k] as? F { return f }
        let f = build()
        cache[k] = f
        return f
    }

    /// 1 小时 12 分钟 / 1 hr, 12 min（跟界面语言）
    static func duration(_ seconds: Double) -> String {
        let f = make("duration") { () -> DateComponentsFormatter in
            let f = DateComponentsFormatter()
            var cal = Calendar.current
            cal.locale = Fmt.locale
            f.calendar = cal
            f.unitsStyle = .short
            f.allowedUnits = [.hour, .minute, .second]
            f.maximumUnitCount = 2
            return f
        }
        let s = seconds >= 3600 ? (seconds / 60).rounded() * 60 : seconds.rounded()
        return f.string(from: max(0, s)) ?? ""
    }

    /// 2.6（最多一位小数，按界面语言的小数点）
    static func ratio(_ x: Double) -> String {
        make("ratio") { () -> NumberFormatter in
            let f = NumberFormatter()
            f.locale = Fmt.locale
            f.numberStyle = .decimal
            f.maximumFractionDigits = 1
            f.minimumFractionDigits = 0
            return f
        }.string(from: NSNumber(value: x)) ?? String(format: "%.1f", x)
    }

    static func percent(_ x: Double) -> String {
        make("percent") { () -> NumberFormatter in
            let f = NumberFormatter()
            f.locale = Fmt.locale
            f.numberStyle = .percent
            f.maximumFractionDigits = 0
            return f
        }.string(from: NSNumber(value: x)) ?? "\(Int(x * 100))%"
    }

    static func month(_ d: Date) -> String {
        make("month") { () -> DateFormatter in
            let f = DateFormatter()
            f.locale = Fmt.locale
            f.setLocalizedDateFormatFromTemplate("MMM")
            return f
        }.string(from: d)
    }

    /// 日历左边的星期几（第 r 行，按系统设置的一周第一天）
    static func weekday(row r: Int) -> String {
        let cal = Calendar.current
        let f = make("weekdayShort") { () -> DateFormatter in
            let f = DateFormatter()
            f.locale = Fmt.locale
            return f
        }
        let symbols = f.veryShortWeekdaySymbols ?? []
        guard symbols.count == 7 else { return "" }
        return symbols[(cal.firstWeekday - 1 + r) % 7]
    }

    /// 11月18日（月份写全称：缩写在德语、法语里带句点，后面再接句号就成了“Nov..”；不是今年时带年份）
    static func monthDay(_ d: Date) -> String {
        let template = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year) ? "MMMMd" : "yMMMMd"
        return make("md-" + template) { () -> DateFormatter in
            let f = DateFormatter()
            f.locale = Fmt.locale
            f.setLocalizedDateFormatFromTemplate(template)
            return f
        }.string(from: d)
    }

    static func longDate(_ d: Date) -> String {
        make("longDate") { () -> DateFormatter in
            let f = DateFormatter()
            f.locale = Fmt.locale
            f.setLocalizedDateFormatFromTemplate("yMMMMd")
            return f
        }.string(from: d)
    }
}
