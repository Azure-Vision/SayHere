import AppKit
import AVFoundation
import SwiftUI

/// 首页：
/// - 上面：按时间问候，一句大标题，按的键是一颗信号红的键帽；
/// - “边说边指”横幅：墨色底，右边一小块屏幕示意（鼠标绕一圈圈住一个按钮、底部的小胶囊在听），一眼看懂可以指着屏幕说；可以关掉；
/// - 需要处理的问题（权限、fn 冲突）；
/// - 左边按天分组的录制记录，右边一列大数字（字数、省下的时间、连续天数）+ 最近 7 天，新用户还有一张“上手”清单。
/// 右上角留空：窗口标题栏右边会放“升级到 Pro”和头像（登录那边加），标题区不往那边伸东西
struct HomePage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var history = History.shared
    @ObservedObject private var prefs = Prefs.shared
    @State private var query = ""
    @State private var searching = false
    @State private var selected: OpenDetail?

    /// 截图核对新用户的样子：`SAYHERE_HOME_NEW=1 SayHere --main-preview home …`，当作一条记录都没有
    private static let fresh = ProcessInfo.processInfo.environment["SAYHERE_HOME_NEW"] == "1"
    /// 截图核对用：不套滚动区（`SAYHERE_HOME_FLAT=1`）。屏幕锁着时系统截图截不了窗口，cacheDisplay 又画不出滚动区里的内容
    private static let flat = ProcessInfo.processInfo.environment["SAYHERE_HOME_FLAT"] == "1"

    var body: some View {
        GeometryReader { g in
            if Self.flat {
                content(wide: g.size.width > 940).fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: .infinity, alignment: .top).clipped()
                    .padding(.top, MP.titlebarClearance)
            } else {
                // 滚动区不伸进标题栏底下（见 MP.titlebarClearance）
                ScrollView { content(wide: g.size.width > 940) }.padding(.top, MP.titlebarClearance)
            }
        }
        .sheet(item: $selected) { open in
            HistoryDetail(item: open.item, playing: open.play) { selected = nil }
        }
        .onAppear { history.reload() }
    }

    /// wide：窄的时候统计放到上面一排，记录列表占满宽度
    private func content(wide: Bool) -> some View {
        let totals = Self.fresh ? Self.emptyTotals : history.totals
        let streak = Self.fresh ? 0 : InsightStats.make(history.usage, range: .all).streak
        let start = StartList.steps(talked: !Self.fresh && history.usage.contains { $0.words > 0 }, totals: totals,
                                    hasWords: !Self.fresh && !Vocabulary.terms.isEmpty, remember: !Self.fresh, nav: nav)
        return VStack(alignment: .leading, spacing: 0) {
            Greeting().padding(.bottom, 26)
            HomeWelcome()   // 刚走完向导：“准备好了”
            HealthCard(nav: nav)
            PointHero { nav.page = .pointer }
            if wide {
                HStack(alignment: .top, spacing: 28) {
                    historySection.frame(maxWidth: .infinity)
                    // 没做完的“上手”清单放在右栏最上面：放在数字下面时，常见的窗口高度（约 1000pt）要往下滚才看得到。
                    // 做完或关掉后清单不显示，数字回到最上面
                    VStack(alignment: .leading, spacing: 16) {
                        StartList(steps: start)
                        StatsCard(totals: totals, streak: streak) { nav.page = .insights }
                    }
                    .frame(width: 272)
                }
            } else {
                StatsRow(totals: totals, streak: streak) { nav.page = .insights }.padding(.bottom, 16)
                StartList(steps: start).padding(.bottom, 12)
                historySection.padding(.top, 12)
            }
        }
        .frame(maxWidth: 1100, alignment: .leading)
        .padding(.horizontal, 56).padding(.top, 52 - MP.titlebarClearance).padding(.bottom, 44)
        .frame(maxWidth: .infinity)
    }

    private static var emptyTotals: History.Totals {
        var t = History.Totals()
        let today = Calendar.current.startOfDay(for: Date())
        t.days = (0..<7).reversed().compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: today) }.map { ($0, 0) }
        return t
    }

    // MARK: 历史

    private var filtered: [HistoryItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = Self.fresh ? [] : history.items.filter { !$0.isEmpty }
        guard !q.isEmpty else { return list }
        return list.filter { $0.speech.lowercased().contains(q) || $0.raw.lowercased().contains(q) || ($0.app?.lowercased().contains(q) ?? false) }
    }

    private static func days(_ list: [HistoryItem]) -> [(day: Date, items: [HistoryItem])] {
        let cal = Calendar.current
        var out: [(Date, [HistoryItem])] = []
        for i in list {
            let d = cal.startOfDay(for: i.date)
            if out.last?.0 == d { out[out.count - 1].1.append(i) } else { out.append((d, [i])) }
        }
        return out
    }

    private var historySection: some View {
        let list = filtered
        let groups = Self.days(list)
        return VStack(alignment: .leading, spacing: 0) {
            // 一级：“录制记录”+ 搜索；二级：每天的日期；三级：一条条记录
            HStack(spacing: 10) {
                Text(L.t("main.home.history")).font(.system(size: 17, weight: .semibold)).kerning(-0.2).padding(.leading, 2)
                Spacer()
                if searching {
                    SearchField(text: $query, placeholder: L.t("main.home.search"), autofocus: true, onClose: {
                        query = ""
                        withAnimation(.easeOut(duration: 0.15)) { searching = false }
                    })
                    .frame(width: 240)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    IconButton(icon: .search, help: L.t("main.home.search"), plain: true) {
                        withAnimation(.easeOut(duration: 0.15)) { searching = true }
                    }
                }
            }
            .frame(height: 32)
            .padding(.bottom, 6)
            if !history.loaded && !Self.fresh {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(40)
            } else if list.isEmpty {
                EmptyHistory(searching: !query.isEmpty)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(groups.enumerated()), id: \.element.day) { n, day in
                        SectionLabel(text: Fmt.day(day.day)).padding(.top, n == 0 ? 6 : 24).padding(.bottom, 10)
                        VStack(spacing: 0) {
                            ForEach(Array(day.items.enumerated()), id: \.element.id) { n, item in
                                HistoryRow(item: item, last: n == day.items.count - 1, open: { selected = OpenDetail(item: item, play: false) },
                                           play: { selected = OpenDetail(item: item, play: true) })
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.card))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                Text(L.t("main.home.retention", Int(Storage.keepDays)))
                    .font(.system(size: 11.5)).foregroundStyle(MP.faint).padding(.top, 14).padding(.leading, 4)
            }
        }
    }
}

private struct EmptyHistory: View {
    var searching: Bool
    var body: some View {
        VStack(spacing: 12) {
            if searching {
                IconView(icon: .search, size: 24, color: MP.faint)
            } else {
                BrandMark(height: 26).opacity(0.85)
            }
            KeyText(text: searching ? L.t("main.home.noMatch") : L.t("main.home.empty", FnKey.enabled ? Shortcuts.talk.display : Shortcuts.toggle.display),
                    size: 13.5)
                .font(.system(size: 13.5)).foregroundStyle(MP.muted).lineSpacing(3)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 56)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}

struct SearchField: View {
    @Binding var text: String
    var placeholder: String
    var autofocus = false
    var onClose: (() -> Void)? = nil   // 有的话：清空按钮一直显示，点了收起
    @FocusState private var focused: Bool
    var body: some View {
        // 外观（悬停、焦点环、文本光标）见 Fields.swift
        InkTextField(placeholder: placeholder, text: $text, focus: $focused, size: 13, height: 32, radius: 9, leading: { f in
            FieldIcon(icon: .search, active: f || !text.isEmpty, size: 13)
        }, trailing: { _ in
            if !text.isEmpty || onClose != nil {
                FieldInlineButton(help: L.t("main.search.clear")) { text = ""; onClose?() }
            }
        })
        .onAppear { if autofocus { DispatchQueue.main.async { focused = true } } }
        .onExitCommand { onClose?() }
    }
}

/// 打开哪条记录的详情；play：从一条记录的“…”菜单点“播放录屏”，打开时直接放。
/// 放进 sheet 的 item 里一起传（另放一个 @State 的话，第一次打开时 sheet 里读到的还是旧值）
private struct OpenDetail: Identifiable {
    let item: HistoryItem
    let play: Bool
    var id: String { item.id }
}

// MARK: - 刚走完向导

/// 第一次走完向导后首页顶上的一张小卡片：准备好了，在任何 App 里按住 fn（画成键帽）说话；
/// 关掉这个窗口不会退出，Say Here 一直在顶栏。点 ✕ 就不再出现（Onboarding.finish 只在第一次走完时打开它）。
/// 没点 ✕ 的也不一直挂着：出现以后说成了 3 段、或者过了 3 天，自己收起
struct HomeWelcome: View {
    static let visibleKey = "homeWelcome"        // 现在要不要显示
    static let shownKey = "homeWelcomeShown"     // 出现过了（重新走一遍向导不再出现）
    static let sinceKey = "homeWelcomeSince"     // 什么时候出现的（秒）：从这时起数说成了几段、过了几天
    static let enoughRecordings = 3, enoughDays = 3.0

    /// 该自己收起了：出现以后说成了（有字的）3 段，或者出现了 3 天。since 是 nil（这一版之前就出现了、没记时间）：
    /// 一共说成过 3 段的老用户马上收起，不然从现在起算
    static func expired(usage: [UsageEntry], since: Double?, now: Date = Date()) -> Bool {
        let start = since.map { Date(timeIntervalSince1970: $0) } ?? .distantPast
        if usage.filter({ $0.words > 0 && $0.date >= start }).count >= enoughRecordings { return true }
        guard let since else { return false }
        return now.timeIntervalSince1970 - since >= enoughDays * 86_400
    }

    @AppStorage(HomeWelcome.visibleKey) private var visible = false
    @ObservedObject private var history = History.shared
    @ObservedObject private var prefs = Prefs.shared   // 快捷键改了：键帽跟着变
    /// 出现的时候定下来，之后不变（看到那一行、记下告知过之后，needsNotice 就变了，这一行不能跟着消失）。
    /// 只给这一版里走完向导、在向导里没看到开着的那一行、后来才变成默认开的新用户（Contribute.needsNotice）；老用户不用告知
    @State private var contributeLine = Contribute.needsNotice
    @State private var improveDetails = false   // 那一行末尾的“了解详情 →”：弹出全文
    @Environment(\.staticPreview) private var staticPreview   // 截图预览（--main-preview）：不记告知

    /// 现在已经该收起了（截图预览里不算）
    private var expiredNow: Bool {
        !staticPreview && Self.expired(usage: history.usage, since: UserDefaults.standard.object(forKey: Self.sinceKey) as? Double)
    }

    /// 收起（和点 ✕ 一样，之后不再出现）。“帮助改进”那一行没看到的新用户：没告知过，就一直不传（要传得自己在设置里打开）
    private func hide(animated: Bool) {
        if animated { withAnimation(.easeOut(duration: 0.2)) { visible = false } } else { visible = false }
    }

    /// 出现后说成了 3 段、或者过了 3 天：收起；这一版之前出现的（没记时间）从现在起算天数
    private func hideIfExpired() {
        guard visible, !staticPreview else { return }
        let d = UserDefaults.standard
        if expiredNow { hide(animated: true); return }
        if d.object(forKey: Self.sinceKey) == nil { d.set(Date().timeIntervalSince1970, forKey: Self.sinceKey) }
    }

    /// 那一行真的看得见（主窗口在屏幕上、没被挡住）才算告知过
    private func recordLineIfSeen() {
        guard !staticPreview, MainWindow.shared.isOnScreen else { return }
        Contribute.noticeShown(kind: "new")
    }

    var body: some View {
        // 第一次画出来时就已经该收起（比如走完向导去了结账页、过了 3 天才打开首页）：整张卡片都不画、直接收起——
        // 不然它会淡出 0.2 秒，这一下“帮助改进”那一行的 onAppear 也会记成告知过（审查发现）；没看到的由一次性通知补上
        if visible, expiredNow {
            Color.clear.frame(height: 0).onAppear { hide(animated: false) }
        } else if visible {
            let fn = FnKey.enabled && AX.isTrusted
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 18)).foregroundStyle(MP.green).padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(L.t("home.welcome.title")).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    KeyText(text: L.t(fn ? "home.welcome.fn" : "home.welcome.key", fn ? Shortcuts.talk.display : Shortcuts.toggle.display),
                            size: 13)
                        .font(.system(size: 13)).foregroundStyle(MP.muted).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    // “帮助改进”默认开的新用户：一行说明（不是选择），看到就算告知过（Contribute.noticeShown）
                    if contributeLine {
                        // 和引导里那一行同一句（同一版告知），句末一样有“了解详情 →”
                        Text(ImproveText.withMore(L.t("onb.improve.row"))).font(.system(size: 13)).foregroundStyle(MP.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .tint(MP.red)
                            .environment(\.openURL, OpenURLAction { _ in improveDetails = true; return .handled })
                            .popover(isPresented: $improveDetails, arrowEdge: .bottom) { ImproveDetails().frame(width: 400, height: 440) }
                            .onAppear { recordLineIfSeen() }
                            // 窗口在后面、最小化、在别的桌面时出现的：等它真的露出来再算
                            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in recordLineIfSeen() }
                    }
                }
                Spacer(minLength: 8)
                Button { hide(animated: true) } label: {
                    IconView(icon: .close, size: 12, color: MP.muted, weight: 1.5).frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(L.t("main.banner.close")).accessibilityLabel(L.t("main.banner.close"))
                .padding(.top, -4).padding(.trailing, -4)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.green.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.green.opacity(0.25), lineWidth: 1))
            .padding(.bottom, 22)
            .transition(.opacity)
            .onAppear { hideIfExpired() }
            .onChange(of: history.usage.count) { _, _ in hideIfExpired() }
        }
    }
}

// MARK: - 一条记录

private struct HistoryRow: View {
    var item: HistoryItem
    var last: Bool
    var open: () -> Void
    var play: () -> Void
    @State private var hover = false
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                // 时间；前面是结果去了哪：粘贴到的 App 的图标（平时灰度、半透明，鼠标移到这行才有颜色，免得一列彩色小图标抢眼），
                // 只复制没粘贴的是“复制”图标；都没有时留空位，时间始终对齐
                HStack(spacing: 8) {
                    Group {
                        if let id = item.bundleID, let app = item.app {
                            AppIcon(bundleID: id, size: 15)
                                .saturation(hover ? 1 : 0).opacity(hover ? 1 : 0.55)
                                .help(L.t(item.pasted == true ? "main.meta.pastedInto" : "main.meta.in", app))
                        } else if item.pasted == false {
                            IconView(icon: .copy, size: 13, color: MP.faint).help(L.t("main.meta.copied"))
                        }
                    }
                    .frame(width: 15, height: 15)
                    Text(Fmt.time(item.date)).font(.system(size: 12.5).monospacedDigit()).foregroundStyle(MP.faint).lineLimit(1)
                }
                .frame(width: 88, alignment: .leading).padding(.top, 2)
                // 列表里只是预览：几段话接成一段，最多两行；点开详情还是原来的分段
                Text(item.speech.isEmpty ? L.t("main.home.noSpeech") : History.joinSentences(item.speech.components(separatedBy: .newlines)))
                    .font(.system(size: 14.5)).lineSpacing(3).lineLimit(2)
                    .foregroundStyle(item.speech.isEmpty ? MP.muted : MP.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // 缩略图在右边让出固定宽度：宽度确定，高度就按实际行数算
                    .padding(.trailing, item.shots.isEmpty ? 0 : thumbsWidth + 12)
            }
            .frame(minHeight: item.shots.isEmpty ? 0 : 36, alignment: .top)   // 一行字时也给缩略图留够高度，不压到分隔线
            .overlay(alignment: .topTrailing) {
                if !item.shots.isEmpty, !hover {
                    HStack(spacing: -16) {
                        ForEach(Array(item.shots.prefix(3).enumerated()), id: \.offset) { n, u in
                            ShotThumb(url: u, width: 54, height: 36).zIndex(Double(-n))
                        }
                    }
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 15)
            .background(hover ? MP.hover : Color.clear)
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
            // 鼠标移上去：时长、截图数和几个按钮，从右边浮出来，下面的文字渐隐，不挤动排版
            .overlay(alignment: .trailing) {
                if hover {
                    HStack(spacing: 6) {
                        if !meta.isEmpty {
                            Text(meta).font(.system(size: 12).monospacedDigit()).foregroundStyle(MP.muted).lineLimit(1).padding(.trailing, 6)
                        }
                        IconButton(icon: copied ? .check : .copy, help: L.t("main.action.copy")) { copy() }
                        IconButton(icon: .folder, help: L.t("main.action.reveal")) { Actions.reveal(item) }
                        MoreMenu(item: item, play: play)
                    }
                    .padding(.leading, 36).padding(.trailing, 16).frame(maxHeight: .infinity)
                    .background(LinearGradient(stops: [.init(color: MP.hover.opacity(0), location: 0), .init(color: MP.hover, location: 0.25)],
                                               startPoint: .leading, endPoint: .trailing))
                    .transition(.opacity)
                }
            }
            if !last { Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 124) }
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }

    /// 时长 · 截图数（鼠标移上去才显示）
    private var meta: String {
        var parts: [String] = []
        if item.duration > 0 { parts.append(Fmt.duration(item.duration)) }
        if !item.shots.isEmpty { parts.append(L.t(item.shots.count == 1 ? "main.meta.shot" : "main.meta.shots", item.shots.count)) }
        return parts.joined(separator: " · ")
    }

    /// 右上角缩略图一共多宽（最多 3 张，每张 54，叠着 16）
    private var thumbsWidth: CGFloat { 54 + 38 * CGFloat(min(3, item.shots.count) - 1) }

    private func copy() {
        Actions.copy(item)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

/// 所在 App · 时长 · 截图数 · 指了几处。始终一行：放不下时从后往前少显示几项，最后才把 App 名截短
private struct MetaLine: View {
    var item: HistoryItem
    var body: some View {
        let parts = rest
        ViewThatFits(in: .horizontal) {
            ForEach((0...parts.count).reversed(), id: \.self) { n in
                line(Array(parts.prefix(n))).fixedSize()
            }
            line([]).lineLimit(1)
        }
        .font(.system(size: 12)).foregroundStyle(MP.muted)
    }

    private func line(_ parts: [String]) -> some View {
        HStack(spacing: 6) {
            if let app = item.app {
                if item.bundleID != nil { AppIcon(bundleID: item.bundleID, size: 14) }
                Text(item.pasted == true ? L.t("main.meta.pastedInto", app) : L.t("main.meta.in", app)).lineLimit(1)
            } else if item.pasted == false {
                Text(L.t("main.meta.copied")).lineLimit(1)
            }
            ForEach(Array(parts.enumerated()), id: \.offset) { n, s in
                if n > 0 || item.app != nil || item.pasted == false { Text("·").foregroundStyle(MP.faint) }
                Text(s).monospacedDigit().lineLimit(1)
            }
        }
    }

    private var rest: [String] {
        var out: [String] = []
        if item.duration > 0 { out.append(Fmt.duration(item.duration)) }
        if !item.shots.isEmpty { out.append(L.t(item.shots.count == 1 ? "main.meta.shot" : "main.meta.shots", item.shots.count)) }
        if item.points > 0 { out.append(L.t(item.points == 1 ? "main.meta.point" : "main.meta.points", item.points)) }
        return out
    }
}

private struct MoreMenu: View {
    var item: HistoryItem
    var play: (() -> Void)?   // 没有：不显示“播放录屏”（详情里已经在放）
    var onDelete: () -> Void = {}
    var body: some View {
        Menu {
            Button(L.t("main.action.copyText")) { Clipboard.copyPlain(item.speech) }
            Button(L.t("main.action.copyPath")) { Clipboard.copyPlain(item.sessionURL.path) }
            if item.hasVideo, let play { Button(L.t("main.action.playVideo"), action: play) }
            Divider()
            Button(L.t("main.action.delete"), role: .destructive) { History.shared.delete(item); onDelete() }
        } label: {
            IconView(icon: .more, size: 15, color: MP.muted)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(MP.card))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(L.t("main.action.more"))
        .accessibilityLabel(L.t("main.action.more"))
    }
}

@MainActor
enum Actions {
    /// 和录完时一样复制：Agent 版文字 + 各 App 的图文格式
    static func copy(_ item: HistoryItem) {
        guard let text = try? String(contentsOf: item.sessionURL, encoding: .utf8) else { return }
        Task { await Clipboard.copy(session: text, dir: item.dir) }
    }

    /// video：选中录屏文件（详情里正在放录屏时），平时选中 session.md
    static func reveal(_ item: HistoryItem, video: Bool = false) {
        NSWorkspace.shared.activateFileViewerSelecting([video ? item.videoURL : item.sessionURL])
    }
}

// MARK: - 记录详情

struct HistoryDetail: View {
    var close: () -> Void
    @State private var item: HistoryItem
    @State private var showRaw = false
    @State private var copied = false
    @State private var units: [ResultDraft.Unit]
    @State private var canRetranscribe: Bool   // 录屏、原始事件都还在（打开时查一次）
    @State private var retranscribing = false
    @State private var retranscribeError: String?
    @State private var confirmRetranscribe = false   // 改过字的：重新转写前先问
    @State private var playing: Bool               // 录屏在详情最上面放着
    @State private var playID = 0                  // 每次点“播放录屏”换一个播放器（从头放）

    init(item: HistoryItem, playing: Bool = false, close: @escaping () -> Void) {
        _item = State(initialValue: item)
        _playing = State(initialValue: playing && item.hasVideo)
        self.close = close
        let text = (try? String(contentsOf: item.sessionURL, encoding: .utf8)) ?? ""
        _units = State(initialValue: MainActor.assumeIsolated { ResultDraft(session: text, dir: item.dir).units })
        _canRetranscribe = State(initialValue: Retranscribe.canRun(item.dir))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(Fmt.day(item.date) + "  " + Fmt.time(item.date)).font(.system(size: 17, weight: .semibold))
                    MetaLine(item: item)
                }
                Spacer()
                if item.raw != item.speech {
                    Picker("", selection: $showRaw) {
                        Text(L.t("main.detail.polished")).tag(false)
                        Text(L.t("main.detail.raw")).tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help(L.t("main.detail.rawHelp"))
                }
            }
            .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 14)
            Rectangle().fill(MP.line).frame(height: 1)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if playing {
                            RecordingPlayer(url: item.videoURL)
                                .id(playID).padding(.bottom, 6)
                                .transition(.opacity)
                        }
                        if showRaw {
                            Text(item.raw).font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
                        } else {
                            ForEach(groups, id: \.first!.id) { g in
                                if g[0].image != nil {
                                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], alignment: .leading, spacing: 10) {
                                        ForEach(g) { u in shot(u) }
                                    }
                                } else if g[0].kind == .speech {
                                    Text(g[0].text).font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    chip(Self.clean(g[0].caption))
                                }
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(Self.top)
                }
                // 在底部点“播放录屏”时可能已经往下滚了：滚回最上面，看得到播放器
                .onChange(of: playing) { _, on in if on { withAnimation(.easeOut(duration: 0.2)) { scroll.scrollTo(Self.top, anchor: .top) } } }
            }
            Rectangle().fill(MP.line).frame(height: 1)
            HStack(spacing: 8) {
                Button(copied ? L.t("main.action.copied") : L.t("main.action.copy")) {
                    Actions.copy(item); copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
                .buttonStyle(InkButtonStyle(small: true))
                .help(L.t("main.detail.copyHelp"))
                if item.hasVideo {
                    Button(L.t(playing ? "main.action.hideVideo" : "main.action.playVideo")) { togglePlaying() }.buttonStyle(SoftButtonStyle())
                }
                Button(L.t("main.action.reveal")) {
                    Actions.reveal(item, video: playing && FileManager.default.fileExists(atPath: item.videoURL.path))
                }.buttonStyle(SoftButtonStyle())
                // 用录屏重新转写、整理，换掉说的话，截图照旧（Retranscribe）
                if canRetranscribe {
                    Button(retranscribing ? L.t("retx.running") : L.t("retx.button")) {
                        if Retranscribe.edited(item.dir) { confirmRetranscribe = true } else { retranscribe() }
                    }
                    .buttonStyle(SoftButtonStyle()).disabled(retranscribing)
                    .help(L.t("retx.help"))
                    .alert(L.t("retx.confirm.title"), isPresented: $confirmRetranscribe) {
                        Button(L.t("retx.button")) { retranscribe() }
                        Button(L.t("main.cancel"), role: .cancel) {}
                    } message: {
                        Text(L.t("retx.confirm.text"))
                    }
                }
                if let e = retranscribeError {
                    Text(e).font(.system(size: 11.5)).foregroundStyle(MP.red).lineLimit(2).help(e)
                }
                Spacer(minLength: 8)
                MoreMenu(item: item, play: playing ? nil : { togglePlaying() }, onDelete: close)
                Button(L.t("main.detail.done"), action: close).buttonStyle(SoftButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 680, height: 620)
        .background(MP.panel)
        .foregroundStyle(MP.ink)
    }

    private static let top = "top"

    private func togglePlaying() {
        withAnimation(.easeOut(duration: 0.18)) {
            if !playing { playID += 1 }
            playing.toggle()
        }
    }

    private func retranscribe() {
        retranscribing = true
        retranscribeError = nil
        let dir = item.dir
        Task { @MainActor in
            do {
                let text = try await Retranscribe.run(dir: dir)
                units = ResultDraft(session: text, dir: dir).units
                if let fresh = History.item(at: dir) { item = fresh }
                showRaw = false
                History.shared.reload()
            } catch {
                retranscribeError = error.localizedDescription
            }
            retranscribing = false
        }
    }

    /// 连在一起的截图两张一行；说的话、没有截图的操作各占一行
    private var groups: [[ResultDraft.Unit]] {
        var out: [[ResultDraft.Unit]] = []
        for u in units {
            if u.image != nil, let last = out.last?.last, last.image != nil { out[out.count - 1].append(u) } else { out.append([u]) }
        }
        return out
    }

    private func shot(_ u: ResultDraft.Unit) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let url = u.image {
                Button { NSWorkspace.shared.open(url) } label: {
                    ShotThumb(url: url, width: 300, height: 190, fit: true)
                }
                .buttonStyle(.plain).help(L.t("card.openImage"))
            }
            Text(Self.clean(u.caption)).font(.system(size: 11.5)).foregroundStyle(MP.muted).lineLimit(2)
        }
    }

    /// 操作说明去掉行首的 “> ”
    static func clean(_ s: String) -> String { s.hasPrefix("> ") ? String(s.dropFirst(2)) : s }

    private func chip(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).foregroundStyle(MP.muted).lineLimit(2)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(MP.soft))
    }
}

// MARK: - 问候和大标题

/// 问候（早上好 / 下午好 / 晚上好 / 夜深了，前面一颗信号红点）+ 大标题“按住 [fn]，说出来，指出来”。
/// 键帽用信号红，标题放不下一行时换成整句文字（键名标红）
private struct Greeting: View {
    var body: some View {
        let fn = FnKey.enabled && AX.isTrusted
        let parts = L.t(fn ? "main.home.titleFn" : "main.home.titleKey").components(separatedBy: "%@")
        let key = fn ? Shortcuts.talk.display : Shortcuts.toggle.display
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(MP.red).frame(width: 7, height: 7)
                Text(L.t(Self.greetingKey())).font(.system(size: 15, weight: .medium)).foregroundStyle(MP.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 0) {
                    Text(parts.first ?? "")
                    AccentKey(text: key, size: 25).padding(.leading, (parts.first ?? "").isEmpty ? 0 : 8).padding(.trailing, 4)
                    if parts.count > 1 { Text(parts[1]) }
                }
                .fixedSize()
                Text(Self.joined(parts, key)).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 33, weight: .bold)).kerning(-1)
        }
    }

    static func greetingKey(_ now: Date = Date()) -> String {
        switch Calendar.current.component(.hour, from: now) {
        case 5..<12: return "main.home.greet.morning"
        case 12..<18: return "main.home.greet.afternoon"
        case 18..<23: return "main.home.greet.evening"
        default: return "main.home.greet.night"
        }
    }

    /// 放不下一行时：整句文字，键名用信号红
    private static func joined(_ parts: [String], _ key: String) -> AttributedString {
        var s = AttributedString(parts.first ?? "")
        var k = AttributedString(key)
        k.foregroundColor = MP.red
        s += k
        if parts.count > 1 { s += AttributedString(parts[1...].joined(separator: key)) }
        return s
    }
}

/// 信号红的键帽（底下一道深一点的红，像按得下去的键）
private struct AccentKey: View {
    var text: String
    var size: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.34, style: .continuous)
        Text(text).font(.system(size: size, weight: .bold, design: .rounded)).foregroundStyle(.white)
            .padding(.horizontal, size * 0.42).padding(.top, size * 0.1).padding(.bottom, size * 0.16)
            .background(shape.fill(MP.red))
            .background(shape.fill(Color(red: 0.78, green: 0.2, blue: 0.1)).offset(y: 3))
            .padding(.bottom, 3)
            .fixedSize()
            .accessibilityLabel(text)
    }
}

// MARK: - 边说边指

/// “边说边指”横幅：墨色底（深色模式下比面板亮一点），左边一句话和“试一试”（去“鼠标指示”页，那里有试的地方），
/// 右边一小块屏幕：鼠标绕一圈圈住一个按钮、气泡里是正在说的话、底部的小胶囊在听。关掉就不再出现
private struct PointHero: View {
    var tryIt: () -> Void
    @AppStorage("home.pointHeroClosed") private var closed = false
    @State private var closeHover = false

    static let bg = MP.dyn(0x141414, 0x222224)
    static let ivory = Color(red: 0xF4 / 255, green: 0xF0 / 255, blue: 0xE8 / 255)

    var body: some View {
        if !closed {
            let fn = FnKey.enabled && AX.isTrusted
            HStack(alignment: .bottom, spacing: 24) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 7) {
                        IconView(icon: .pointer, size: 14, selected: true, color: MP.red, weight: 1.5)
                        Text(L.t("ins.point.title")).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(MP.red)
                    }
                    .padding(.bottom, 12)
                    Text(L.t("main.home.hero.title")).font(.system(size: 22, weight: .bold)).kerning(-0.5)
                        .foregroundStyle(Self.ivory).fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 8)
                    Text(L.t("main.home.hero.text")).font(.system(size: 13.5)).lineSpacing(2.5)
                        .foregroundStyle(Self.ivory.opacity(0.66)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 18)
                    HStack(spacing: 14) {
                        Button(L.t("main.home.hero.try"), action: tryIt).buttonStyle(HeroButtonStyle())
                        Text(L.t(fn ? "main.home.tipFn" : "main.home.tipKey")).font(.system(size: 12))
                            .foregroundStyle(Self.ivory.opacity(0.45)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                HeroScreen().frame(width: 262, height: 150)
            }
            .padding(.leading, 26).padding(.trailing, 30)
            .frame(minHeight: 196)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Self.bg))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(alignment: .topTrailing) {
                Button { withAnimation(.easeOut(duration: 0.18)) { closed = true } } label: {
                    IconView(icon: .close, size: 11, color: Self.ivory.opacity(closeHover ? 0.9 : 0.45), weight: 1.5)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white.opacity(closeHover ? 0.12 : 0)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).help(L.t("main.banner.close")).accessibilityLabel(L.t("main.banner.close"))
                .onHover { h in withAnimation(.easeOut(duration: 0.12)) { closeHover = h } }
                .padding(10)
            }
            .padding(.bottom, 32)
            .transition(.opacity)
        }
    }
}

/// 横幅上的按钮：象牙色胶囊、墨色字
private struct HeroButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12.5, weight: .semibold))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 15).frame(height: 30)
            .background(Capsule().fill(PointHero.ivory))
            .foregroundStyle(Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x14 / 255))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

/// 横幅右边的小屏幕（262×150，下沿压出横幅、被裁掉）：
/// 标题栏三个点、几行字、一个按钮；鼠标绕着按钮转一圈（白线、红色的头，和录制时一样），
/// 左边气泡是正在说的话，底部是在听的小胶囊。只画示意，不随语言镜像
private struct HeroScreen: View {
    private let ivory = PointHero.ivory

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 屏幕
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.07))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.13), lineWidth: 1))
                .frame(width: 262, height: 172)
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { _ in Circle().fill(Color.white.opacity(0.22)).frame(width: 7, height: 7) }
            }
            .offset(x: 13, y: 11)
            bar(44, 5, 0.14).offset(x: 14, y: 36)
            bar(36, 5, 0.14).offset(x: 14, y: 48)
            bar(40, 5, 0.14).offset(x: 14, y: 60)
            bar(118, 7, 0.24).offset(x: 76, y: 32)
            bar(150, 5, 0.12).offset(x: 76, y: 48)
            bar(104, 5, 0.12).offset(x: 76, y: 58)
            // 被指着的按钮
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.9))
                .overlay(Capsule().fill(Color.black.opacity(0.55)).frame(width: 38, height: 5))
                .frame(width: 80, height: 26)
                .position(x: 186, y: 92)
            Loop(center: CGPoint(x: 186, y: 92), rx: 56, ry: 28)
            // 正在说的话
            Text(L.t("main.home.hero.sample"))
                .font(.system(size: 11, weight: .medium)).foregroundStyle(Color(white: 0.1))
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(Bubble().fill(ivory))
                .frame(maxWidth: 108, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .offset(x: 10, y: 82)
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            // 在听的小胶囊
            HStack(spacing: 6) {
                Circle().fill(MP.red).frame(width: 7, height: 7)
                HStack(spacing: 2.5) {
                    ForEach(Array([4, 9, 13, 7, 11, 5, 8].enumerated()), id: \.offset) { _, h in
                        Capsule().fill(Color.white.opacity(0.92)).frame(width: 2.5, height: CGFloat(h))
                    }
                }
            }
            .padding(.horizontal, 11).frame(height: 24)
            .background(Capsule().fill(Color.black.opacity(0.9)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5))
            .position(x: 131, y: 134)
        }
        .frame(width: 262, height: 150, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func bar(_ w: CGFloat, _ h: CGFloat, _ o: Double) -> some View {
        Capsule().fill(Color.white.opacity(o)).frame(width: w, height: h)
    }

    /// 绕着按钮的指示光迹：手画的椭圆转一圈多一点（略微歪一点、一圈比一圈大），尾巴淡出，头在右上角，头上一个鼠标箭头
    private struct Loop: View {
        var center: CGPoint
        var rx: CGFloat
        var ry: CGFloat
        var body: some View {
            let turn: CGFloat = 2.2 * .pi
            let aEnd: CGFloat = -0.24 * .pi
            let tilt: CGFloat = -0.06
            let pts: [CGPoint] = (0...180).map { i in
                let t = CGFloat(i) / 180
                let a = aEnd - turn + t * turn
                let k = 0.88 + 0.16 * t
                let cx = cos(a), cy = sin(a)
                let x = rx * k * (cx < 0 ? -1 : 1) * pow(abs(cx), 0.8)
                let y = ry * k * (cy < 0 ? -1 : 1) * pow(abs(cy), 0.8)
                return CGPoint(x: center.x + x * cos(tilt) - y * sin(tilt), y: center.y + x * sin(tilt) + y * cos(tilt))
            }
            let end = pts.last ?? center
            ZStack(alignment: .topLeading) {
                // 分三段画，越往后越不透明：尾巴淡出，和录制时的光迹一样
                ForEach(0..<3, id: \.self) { n in
                    Path { p in p.addLines(Array(pts[(n * 60)...min(pts.count - 1, n * 60 + 61)])) }
                        .stroke(Color.white.opacity([0.3, 0.65, 1][n]), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                }
                Circle().fill(MP.red).frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.white, lineWidth: 2))
                    .position(end)
                Arrow().fill(Color.white).overlay(Arrow().stroke(Color.black.opacity(0.85), lineWidth: 1))
                    .frame(width: 11, height: 17)
                    .position(x: end.x + 8, y: end.y + 11)
            }
        }
    }

    /// 鼠标箭头
    private struct Arrow: Shape {
        func path(in r: CGRect) -> Path {
            let s = r.width / 11
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * s, y: r.minY + y * s) }
            var path = Path()
            path.move(to: p(0, 0)); path.addLine(to: p(0, 15)); path.addLine(to: p(3.8, 11.4))
            path.addLine(to: p(6.3, 17)); path.addLine(to: p(8.6, 16)); path.addLine(to: p(6.2, 10.6))
            path.addLine(to: p(11, 10.6)); path.closeSubpath()
            return path
        }
    }

    /// 气泡：圆角矩形，右下角一个小尾巴指向胶囊
    /// 气泡 + 右下角的小尾巴。尾巴的走向要和圆角矩形一致：以前方向相反，按默认的填充规则两块重叠的地方互相抵消成镂空，
    /// 重叠的那 1pt 就成了一道透出深色的细线。尾巴伸进气泡里一截，接缝处不会露底
    private struct Bubble: Shape {
        func path(in r: CGRect) -> Path {
            var p = Path(roundedRect: r, cornerRadius: 9, style: .continuous)
            p.move(to: CGPoint(x: r.maxX - 15, y: r.maxY - 5))
            p.addLine(to: CGPoint(x: r.maxX - 7, y: r.maxY + 7))
            p.addLine(to: CGPoint(x: r.maxX - 24, y: r.maxY - 5))
            p.closeSubpath()
            return p
        }
    }
}

// MARK: - 统计

/// 右边一列的数字卡：几个大数字（字数、省下的打字时间、连续天数）、最近 7 天、去数据页。
/// 速度、边说边指、结果去了哪、活跃日历都在“数据”页（Insights.swift）
private struct StatsCard: View {
    var totals: History.Totals
    var streak: Int
    var open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                BigStat(value: Fmt.number(totals.words), label: L.t("main.stat.words"))
                BigStat(value: Fmt.number(Int(totals.savedMinutes.rounded())), label: L.t("main.stat.saved"), help: L.t("main.stat.savedHelp"))
                if streak > 0 { BigStat(value: Fmt.number(streak), label: L.t("main.stat.streak")) }
            }
            .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 18)
            Rectangle().fill(MP.line).frame(height: 1)
            WeekChart(days: totals.days, total: totals.weekWords).padding(20)
            Rectangle().fill(MP.line).frame(height: 1)
            MoreLink(open: open).padding(.horizontal, 20).frame(height: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}

/// 大数字 + 说明（说明跟着数字的基线，太长就折行）
private struct BigStat: View {
    var value: String
    var label: String
    var help: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(value).font(.system(size: 34, weight: .bold).monospacedDigit()).kerning(-1.1).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.system(size: 13)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
            if let help {
                IconView(icon: .info, size: 12, color: MP.faint, weight: 1.1).help(help)
            }
        }
    }
}

/// 窗口窄的时候：几个数字排成一排，最后是去数据页
private struct StatsRow: View {
    var totals: History.Totals
    var streak: Int
    var open: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            stat(Fmt.number(totals.words), L.t("main.stat.words"))
            divider
            stat(Fmt.number(Int(totals.savedMinutes.rounded())), L.t("main.stat.saved"))
            if streak > 0 {
                divider
                stat(Fmt.number(streak), L.t("main.stat.streak"))
            }
            divider
            MoreLink(open: open).padding(.horizontal, 20).frame(maxHeight: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)   // 几栏一样高
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 28, weight: .bold).monospacedDigit()).kerning(-0.9).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.system(size: 12)).foregroundStyle(MP.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20).padding(.vertical, 16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var divider: some View { Rectangle().fill(MP.line).frame(width: 1).padding(.vertical, 14) }
}

// MARK: - 上手

/// 新用户的“上手”清单：几件事做过一次就打勾（都看真实记录：有没有说过话、指过、贴进过输入框、词表里有没有词），
/// 上面一条信号红的进度。全做完、或者点了关掉就不显示
private struct StartList: View {
    struct Step: Identifiable {
        var id: String
        var text: String
        var done: Bool
        var action: (() -> Void)?
    }

    var steps: [Step]
    @AppStorage("home.startClosed") private var closed = false
    @State private var closeHover = false

    /// 做过一次就一直算做过（存下来）：删光词表、清掉记录后清单不会再冒出来。
    /// 关了“自动贴进输入框”的人，“贴进输入框”这一步没法完成，直接算做过
    @MainActor static func steps(talked: Bool, totals: History.Totals, hasWords: Bool, remember: Bool, nav: MainNav) -> [Step] {
        let live = [Step(id: "talk", text: L.t("main.home.start.talk"), done: talked),
                    Step(id: "point", text: L.t("main.home.start.point"), done: totals.points > 0) { nav.page = .pointer },
                    Step(id: "paste", text: L.t("main.home.start.paste"), done: totals.pastedCount > 0 || !Clipboard.autoPasteIntoInput),
                    Step(id: "word", text: L.t("main.home.start.word"), done: hasWords) { nav.page = .dictionary }]
        guard remember else { return live }   // 截新用户的样子（SAYHERE_HOME_NEW）时不读不写
        var saved = Set(UserDefaults.standard.stringArray(forKey: doneKey) ?? [])
        let newlyDone = live.filter { $0.done && !saved.contains($0.id) }.map(\.id)
        if !newlyDone.isEmpty {
            saved.formUnion(newlyDone)
            UserDefaults.standard.set(saved.sorted(), forKey: doneKey)
        }
        return live.map { s in var s = s; s.done = s.done || saved.contains(s.id); return s }
    }
    private static let doneKey = "home.startDone"

    var body: some View {
        let done = steps.filter(\.done).count
        if !closed, done < steps.count {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(L.t("main.home.start.title")).font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 8)
                    Text("\(Fmt.number(done))/\(Fmt.number(steps.count))").font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(MP.muted)
                    Button { withAnimation(.easeOut(duration: 0.18)) { closed = true } } label: {
                        IconView(icon: .close, size: 10, color: closeHover ? MP.ink : MP.faint, weight: 1.5)
                            .frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help(L.t("main.banner.close")).accessibilityLabel(L.t("main.banner.close"))
                    .onHover { h in closeHover = h }
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(MP.soft)
                        if done > 0 { Capsule().fill(MP.red).frame(width: g.size.width * CGFloat(done) / CGFloat(steps.count)) }
                    }
                }
                .frame(height: 6)
                .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
                .padding(.top, 10).padding(.bottom, 8)
                ForEach(steps) { s in StartRow(step: s) }
            }
            .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MP.card))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
            .transition(.opacity)
        }
    }
}

private struct StartRow: View {
    var step: StartList.Step
    @State private var hover = false
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                if step.done {
                    Circle().fill(MP.red)
                    IconView(icon: .check, size: 11, color: .white, weight: 1.9)
                } else {
                    Circle().strokeBorder(MP.faint.opacity(0.7), lineWidth: 1.5)
                }
            }
            .frame(width: 18, height: 18)
            Text(step.text).font(.system(size: 13)).foregroundStyle(step.done ? MP.muted : MP.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if !step.done, step.action != nil {
                HStack(spacing: 3) {
                    Text(L.t("main.home.start.go")).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                    IconView(icon: .next, size: 8, color: hover ? MP.ink : MP.muted, weight: 1.6)
                        .scaleEffect(x: L.isRightToLeft ? -1 : 1)
                }
                .foregroundStyle(hover ? MP.ink : MP.muted)
            }
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture { if !step.done { step.action?() } }
        .onHover { h in if !step.done && step.action != nil { withAnimation(.easeOut(duration: 0.12)) { hover = h } } }
    }
}

/// “查看全部数据 ›”：去数据页
private struct MoreLink: View {
    var open: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                IconView(icon: .insights, size: 14, selected: hover, color: hover ? MP.ink : MP.muted, weight: 1.3)
                Text(L.t("ins.open")).font(.system(size: 12.5, weight: .medium)).foregroundStyle(hover ? MP.ink : MP.muted).lineLimit(1)
                IconView(icon: .next, size: 9, color: hover ? MP.ink : MP.faint, weight: 1.5)
                    .scaleEffect(x: L.isRightToLeft ? -1 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// 最近 7 天每天说的字数
private struct WeekChart: View {
    var days: [(date: Date, words: Int)]
    var total: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(L.t("main.stat.week")).font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text(L.t("main.stat.weekWords", Fmt.number(total))).font(.system(size: 11.5)).foregroundStyle(MP.muted)
            }
            let peak = max(1, days.map(\.words).max() ?? 1)
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(days, id: \.date) { d in
                    let today = Calendar.current.isDateInToday(d.date)
                    VStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(today ? MP.red : (d.words > 0 ? MP.ink.opacity(0.8) : MP.line))
                            .frame(height: max(3, 56 * CGFloat(d.words) / CGFloat(peak)))
                            .help(L.t("main.stat.dayWords", Fmt.number(d.words)))
                        Text(Fmt.weekday(d.date)).font(.system(size: 10)).foregroundStyle(today ? MP.ink : MP.faint)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 74, alignment: .bottom)
        }
    }
}

// MARK: - 需要处理的问题

/// 权限没开、fn 和别的 App 冲突、系统 🌐 键会切输入法：在首页顶上列出来，带按钮去处理。都好的时候不显示
/// 需要处理的问题：一条浅底的小提示，不再是红框大按钮。
/// - 权限没开、系统 🌐 键会切输入法：每条一行，后面一个“去开启”，关不掉（真的影响使用）；
/// - 快捷键可能撞上别的 App / 系统快捷键：合成一行“N 个快捷键可能冲突 · 查看”，可以关掉，冲突的内容变了才再出现。
/// 都好的时候不显示。检查在后台做（HealthMonitor），这里只读结果
struct HealthCard: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var monitor = HealthMonitor.shared
    @AppStorage("dismissedKeyNotice") private var dismissed = ""

    struct Issue: Identifiable {
        var id: String
        var text: String
        var button: String
        var action: () -> Void
    }

    var body: some View {
        let r = monitor.report
        let issues = Self.permissionIssues(r)
        let keys = Self.keyConflicts(r)
        let signature = keys.map(\.id).joined(separator: ",")
        let showKeys = !keys.isEmpty && dismissed != signature
        // 抢 fn 抢不过的 App（不在已知名单里、上面那条冲突说不到它）：和 设置 → 快捷键与录制 里一样说一句，带“退出 X”
        let taker = FnKey.enabled && Shortcuts.talk.usesFn && r.talkConflict == nil ? r.fnTaker.flatMap { n in FnKey.taker.map { (n, $0) } } : nil
        if !issues.isEmpty || showKeys || taker != nil {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(issues) { issue in
                    row(issue.text) {
                        Button(issue.button, action: issue.action).buttonStyle(.plain).font(.system(size: 13, weight: .semibold))
                    }
                }
                if let (name, app) = taker {
                    row(L.t("fn.taken", name)) {
                        Button(L.t("fn.quitApp", name)) { app.terminate() }.buttonStyle(.plain).font(.system(size: 13, weight: .semibold))
                    }
                }
                if showKeys {
                    let text = keys.count == 1 ? L.t("main.health.keyConflict", keys[0].name) : L.t("main.health.keysConflict", keys.count)
                    row(text) {
                        HStack(spacing: 14) {
                            // fn 和正在运行的别的 App 冲突：可以直接退出它（和 设置 → 快捷键与录制 里那条一样）
                            if Shortcuts.talk.usesFn, keys.contains(where: { $0.id.hasPrefix("talk:") }), let known = r.talkConflictApp,
                               let app = FnKey.runningKnownApp(named: known), let name = app.localizedName {
                                Button(L.t("fn.quitApp", name)) { app.terminate() }
                                    .buttonStyle(.plain).font(.system(size: 13, weight: .semibold))
                            }
                            Button(L.t("main.health.view") + " ›") { nav.page = .recording }
                                .buttonStyle(.plain).font(.system(size: 13, weight: .semibold))
                            Button { withAnimation(.easeOut(duration: 0.15)) { dismissed = signature } } label: {
                                IconView(icon: .close, size: 11, color: MP.faint, weight: 1.4).frame(width: 18, height: 18).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help(L.t("main.banner.close"))
                        }
                    }
                }
            }
            .padding(.bottom, 26)
        }
    }

    private func row<B: View>(_ text: String, @ViewBuilder _ trailing: () -> B) -> some View {
        HStack(spacing: 10) {
            Circle().fill(MP.red).frame(width: 6, height: 6)
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(MP.soft.opacity(0.65)))
    }

    @MainActor static func permissionIssues(_ r: HealthMonitor.Report) -> [Issue] {
        var out: [Issue] = []
        if !r.mic { out.append(Issue(id: "mic", text: L.t("main.health.mic"), button: L.t("main.health.fix")) { Permissions.requestMic() }) }
        if !r.screen { out.append(Issue(id: "screen", text: L.t("main.health.screen"), button: L.t("main.health.fix")) { Permissions.requestScreen() }) }
        if !r.ax { out.append(Issue(id: "ax", text: L.t("main.health.ax"), button: L.t("main.health.fix")) { Permissions.requestAX() }) }
        // 拦截 fn 挡不住系统的 🌐 键动作（见 FnKey.systemFnAction），有没有辅助功能权限都提示
        if FnKey.enabled, Shortcuts.talk.usesFn, let action = FnKey.systemFnAction {
            out.append(Issue(id: "fnAction", text: L.t("menu.fnSystemAction", action), button: L.t("main.health.fnDoNothing")) {
                FnKey.setSystemFnDoNothing()
            })
        }
        return out
    }

    /// 三个快捷键里撞上别的 App / 系统快捷键（或者注册不上）的：id 带上具体的键和问题，内容变了“关掉”就失效
    @MainActor static func keyConflicts(_ r: HealthMonitor.Report) -> [(id: String, name: String)] {
        guard !Shortcuts.capturing else { return [] }
        let paste = r.pasteLastConflict ?? (r.pasteLastTaken ? "taken" : nil)
        let all: [(String, Shortcut, String?)] = [("talk", Shortcuts.talk, r.talkConflict), ("toggle", Shortcuts.toggle, r.toggleConflict),
                                                  ("pasteLast", Shortcuts.pasteLast, paste)]
        return all.compactMap { k, key, problem in problem.map { (k + ":" + key.display + ":" + $0, key.display) } }
    }
}

/// 打开系统设置里的各项权限（和设置向导一样的做法）
@MainActor
enum Permissions {
    static func requestMic() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            NSApp.activate(ignoringOtherApps: true)
            Task { _ = await AVCaptureDevice.requestAccess(for: .audio) }
        } else if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(u)
        }
    }

    static func requestScreen() {
        if !CGRequestScreenCaptureAccess() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if !CGPreflightScreenCaptureAccess() { OnboardingModel.openScreenSettings() }
            }
        }
    }

    static func requestAX() {
        AX.requestTrust()
        AX.openSettings()
        Onboarding.shared.showAccessibilityHelper()
    }

    static func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") { NSWorkspace.shared.open(url) }
    }
}

// MARK: - 格式

@MainActor
enum Fmt {
    static var locale: Locale { Locale(identifier: L.code) }

    /// 格式器新建一次不便宜（列表每行都要用）：按界面语言 + 样式缓存
    private static var cache: [String: Formatter] = [:]
    private static func formatter<F: Formatter>(_ key: String, _ make: () -> F) -> F {
        let k = L.code + "|" + key
        if let f = cache[k] as? F { return f }
        let f = make()
        cache[k] = f
        return f
    }

    static func time(_ d: Date) -> String {
        formatter("time") { () -> DateFormatter in
            let f = DateFormatter()
            f.locale = locale
            f.timeStyle = .short
            f.dateStyle = .none
            return f
        }.string(from: d)
    }

    /// 今天 / 昨天 / 11月16日 星期日
    static func day(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return L.t("main.today") }
        if cal.isDateInYesterday(d) { return L.t("main.yesterday") }
        let template = cal.isDate(d, equalTo: Date(), toGranularity: .year) ? "MMMMdEEEE" : "yMMMMd"
        return formatter("day-" + template) { () -> DateFormatter in
            let f = DateFormatter()
            f.locale = locale
            f.setLocalizedDateFormatFromTemplate(template)
            return f
        }.string(from: d)
    }

    static func weekday(_ d: Date) -> String {
        formatter("weekday") { () -> DateFormatter in
            let f = DateFormatter()
            f.locale = locale
            f.setLocalizedDateFormatFromTemplate("EEEEE")
            return f
        }.string(from: d)
    }

    static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    static func number(_ n: Int) -> String {
        formatter("number") { () -> NumberFormatter in
            let f = NumberFormatter()
            f.locale = locale
            f.numberStyle = .decimal
            return f
        }.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}
