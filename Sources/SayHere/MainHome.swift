import AppKit
import AVFoundation
import SwiftUI

/// Home:
/// - Top: a time-of-day greeting and a big title, with the key to press as a signal-red keycap;
/// - "Talk and point" banner: ink background, a small screen sketch on the right (the mouse circles a button, the pill at the
///   bottom is listening), showing at a glance that you can talk while pointing at the screen; can be closed;
/// - Issues that need attention (permissions, fn conflicts);
/// - Left: recordings grouped by day; right: a column of big numbers (words, time saved,
///   streak) + the last 7 days, plus a "Getting started" checklist for new users.
/// The top right stays empty: the right side of the window title bar will hold "Upgrade to Pro" and the
/// avatar (added by the sign-in work), so nothing in the title area reaches over there
struct HomePage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var history = History.shared
    @ObservedObject private var prefs = Prefs.shared
    @State private var query = ""
    @State private var searching = false
    @State private var selected: OpenDetail?

    /// For checking what a new user sees in screenshots: `SAYHERE_HOME_NEW=1 SayHere
    /// --main-preview home …`, treated as having no records at all
    private static let fresh = ProcessInfo.processInfo.environment["SAYHERE_HOME_NEW"] == "1"
    /// For screenshot checks: no scroll view (`SAYHERE_HOME_FLAT=1`). With the screen locked, system
    /// screenshots can't capture the window, and cacheDisplay can't draw a scroll view's content
    private static let flat = ProcessInfo.processInfo.environment["SAYHERE_HOME_FLAT"] == "1"

    var body: some View {
        GeometryReader { g in
            if Self.flat {
                content(wide: g.size.width > 940).fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: .infinity, alignment: .top).clipped()
                    .padding(.top, MP.titlebarClearance)
            } else {
                // The scroll view doesn't extend under the title bar (see MP.titlebarClearance)
                ScrollView { content(wide: g.size.width > 940) }.padding(.top, MP.titlebarClearance)
            }
        }
        .sheet(item: $selected) { open in
            HistoryDetail(item: open.item, playing: open.play) { selected = nil }
        }
        .onAppear { history.reload() }
    }

    /// wide: when narrow, the stats go in a row on top and the record list takes the full width
    private func content(wide: Bool) -> some View {
        let totals = Self.fresh ? Self.emptyTotals : history.totals
        let streak = Self.fresh ? 0 : InsightStats.make(history.usage, range: .all).streak
        let start = StartList.steps(talked: !Self.fresh && history.usage.contains { $0.words > 0 }, totals: totals,
                                    hasWords: !Self.fresh && !Vocabulary.terms.isEmpty, remember: !Self.fresh, nav: nav)
        return VStack(alignment: .leading, spacing: 0) {
            Greeting().padding(.bottom, 26)
            HomeWelcome()   // Just finished the guide: "You're all set"
            HealthCard(nav: nav)
            PointHero { nav.page = .pointer }
            if wide {
                HStack(alignment: .top, spacing: 28) {
                    historySection.frame(maxWidth: .infinity)
                    // An unfinished "Getting started" checklist goes at the top of the right column: below the
                    // numbers, at a common window height (about 1000pt) you'd have to scroll to see it.
                    // Once it's done or closed, the checklist isn't shown and the numbers move back to the top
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

    // MARK: History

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
            // Level 1: "Recordings" + search; level 2: each day's date; level 3: the individual records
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
    var onClose: (() -> Void)? = nil   // If set: the clear button is always shown, and clicking it closes the field
    @FocusState private var focused: Bool
    var body: some View {
        // Look (hover, focus ring, text cursor): see Fields.swift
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

/// Which record's details to open; play: "Play Recording" clicked in a record's "…" menu, so it plays right away on open.
/// Passed inside the sheet's item (with a separate @State, the sheet would still read the old value the first time it opens)
private struct OpenDetail: Identifiable {
    let item: HistoryItem
    let play: Bool
    var id: String { item.id }
}

// MARK: - Just finished the guide

/// A small card at the top of Home after the guide is finished the first time:
/// you're all set, hold fn (drawn as a keycap) in any app and talk;
/// closing this window doesn't quit, Say Here stays in the menu bar. Click ✕ and it
/// never shows again (Onboarding.finish only opens it after the first run).
/// Not left hanging even without ✕:
/// it hides itself after 3 recordings or 3 days since it appeared
struct HomeWelcome: View {
    static let visibleKey = "homeWelcome"        // Whether to show it now
    static let shownKey = "homeWelcomeShown"     // Has appeared (going through the guide again won't bring it back)
    static let sinceKey = "homeWelcomeSince"     // When it appeared (seconds): recordings and days are counted from then
    static let enoughRecordings = 3, enoughDays = 3.0

    /// Time to hide itself: 3 recordings (with text) since it appeared, or 3 days since it
    /// appeared. since is nil (it appeared before this version, no time recorded):
    /// existing users with 3 recordings in total hide it right away; otherwise count from now
    static func expired(usage: [UsageEntry], since: Double?, now: Date = Date()) -> Bool {
        let start = since.map { Date(timeIntervalSince1970: $0) } ?? .distantPast
        if usage.filter({ $0.words > 0 && $0.date >= start }).count >= enoughRecordings { return true }
        guard let since else { return false }
        return now.timeIntervalSince1970 - since >= enoughDays * 86_400
    }

    @AppStorage(HomeWelcome.visibleKey) private var visible = false
    @ObservedObject private var history = History.shared
    @ObservedObject private var prefs = Prefs.shared   // Shortcut changed: the keycap follows
    /// Fixed when it appears and unchanged after that (once the line has been seen and the notice
    /// recorded, needsNotice changes, but this line must not disappear with it).
    /// Only for new users who finished the guide in this version, didn't see the line saying it's on in the guide,
    /// and only later got it on by default (Contribute.needsNotice); existing users need no notice
    @State private var contributeLine = Contribute.needsNotice
    @State private var improveDetails = false   // The "Learn more →" at the end of that line: pops up the full text
    @Environment(\.staticPreview) private var staticPreview   // Screenshot preview (--main-preview): don't record the notice

    /// Already due to hide (doesn't apply in screenshot previews)
    private var expiredNow: Bool {
        !staticPreview && Self.expired(usage: history.usage, since: UserDefaults.standard.object(forKey: Self.sinceKey) as? Double)
    }

    /// Hide (same as clicking ✕, never shows again). New users who never saw the "Help improve Say Here" line
    /// weren't notified, so nothing is ever uploaded (to share, they turn it on in Settings themselves)
    private func hide(animated: Bool) {
        if animated { withAnimation(.easeOut(duration: 0.2)) { visible = false } } else { visible = false }
    }

    /// 3 recordings or 3 days since it appeared: hide; for one that appeared before this version (no time recorded), days count from now
    private func hideIfExpired() {
        guard visible, !staticPreview else { return }
        let d = UserDefaults.standard
        if expiredNow { hide(animated: true); return }
        if d.object(forKey: Self.sinceKey) == nil { d.set(Date().timeIntervalSince1970, forKey: Self.sinceKey) }
    }

    /// The notice only counts once the line is actually visible (main window on screen, not covered)
    private func recordLineIfSeen() {
        guard !staticPreview, MainWindow.shared.isOnScreen else { return }
        Contribute.noticeShown(kind: "new")
    }

    var body: some View {
        // Already due to hide when first drawn (e.g. went to the checkout page after the guide and
        // opened Home only 3 days later): don't draw the card at all, just hide it;
        // otherwise it would fade out over 0.2 s, and in that moment the "Help improve Say Here" line's onAppear would also
        // record the notice as shown (found in review); a one-time notification covers those who didn't see it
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
                    // New users with "Help improve Say Here" on by default: a one-line explanation (not
                    // a choice); seeing it counts as notified (Contribute.noticeShown)
                    if contributeLine {
                        // The same sentence as the line in the guide (the same version of the notice), also ending in "Learn more →"
                        Text(ImproveText.withMore(L.t("onb.improve.row"))).font(.system(size: 13)).foregroundStyle(MP.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .tint(MP.red)
                            .environment(\.openURL, OpenURLAction { _ in improveDetails = true; return .handled })
                            .popover(isPresented: $improveDetails, arrowEdge: .bottom) { ImproveDetails().frame(width: 400, height: 440) }
                            .onAppear { recordLineIfSeen() }
                            // Appeared while the window was behind, minimized or on another desktop: count it only once it's actually visible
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

// MARK: - A record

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
                // Time; before it, where the result went: the icon of the app it was pasted into (normally grayscale and translucent,
                // in color only when the mouse is on this row, so a column of colorful icons doesn't grab attention),
                // a "copy" icon if only copied, not pasted; an empty slot when neither, so the times always line up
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
                // Only a preview in the list: passages joined into one, at most two lines; the details still show the original paragraphs
                Text(item.speech.isEmpty ? L.t("main.home.noSpeech") : History.joinSentences(item.speech.components(separatedBy: .newlines)))
                    .font(.system(size: 14.5)).lineSpacing(3).lineLimit(2)
                    .foregroundStyle(item.speech.isEmpty ? MP.muted : MP.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Thumbnails take a fixed width on the right: with the width fixed, the height follows the actual number of lines
                    .padding(.trailing, item.shots.isEmpty ? 0 : thumbsWidth + 12)
            }
            .frame(minHeight: item.shots.isEmpty ? 0 : 36, alignment: .top)   // Even with one line of text, leave enough height for the thumbnails so they don't overlap the divider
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
            // On hover: duration, screenshot count and a few buttons float in from the right, the text underneath fades out, the layout doesn't shift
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

    /// Duration · screenshot count (shown only on hover)
    private var meta: String {
        var parts: [String] = []
        if item.duration > 0 { parts.append(Fmt.duration(item.duration)) }
        if !item.shots.isEmpty { parts.append(L.t(item.shots.count == 1 ? "main.meta.shot" : "main.meta.shots", item.shots.count)) }
        return parts.joined(separator: " · ")
    }

    /// Total width of the top-right thumbnails (at most 3, 54 each, overlapping by 16)
    private var thumbsWidth: CGFloat { 54 + 38 * CGFloat(min(3, item.shots.count) - 1) }

    private func copy() {
        Actions.copy(item)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

/// App · duration · screenshot count · places pointed at. Always one line: if it
/// doesn't fit, drop items from the end; truncating the app name comes last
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
    var play: (() -> Void)?   // nil: no "Play Recording" (already playing in the details)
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
    /// Copy the same way as after recording: the agent version of the text + each app's rich text format
    static func copy(_ item: HistoryItem) {
        guard let text = try? String(contentsOf: item.sessionURL, encoding: .utf8) else { return }
        Task { await Clipboard.copy(session: text, dir: item.dir) }
    }

    /// video: select the screen recording file (when it's playing in the details); otherwise select session.md
    static func reveal(_ item: HistoryItem, video: Bool = false) {
        NSWorkspace.shared.activateFileViewerSelecting([video ? item.videoURL : item.sessionURL])
    }
}

// MARK: - Record details

struct HistoryDetail: View {
    var close: () -> Void
    @State private var item: HistoryItem
    @State private var showRaw = false
    @State private var copied = false
    @State private var units: [ResultDraft.Unit]
    @State private var canRetranscribe: Bool   // The screen recording and raw events still exist (checked once on open)
    @State private var retranscribing = false
    @State private var retranscribeError: String?
    @State private var confirmRetranscribe = false   // Text was edited: ask before re-transcribing
    @State private var playing: Bool               // The screen recording plays at the top of the details
    @State private var playID = 0                  // A new player each time "Play Recording" is clicked (plays from the start)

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
                // "Play Recording" clicked at the bottom, maybe after scrolling down: scroll back to the top so the player is visible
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
                // Re-transcribe and clean up from the screen recording, replacing what was said; screenshots stay as they are (Retranscribe)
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

    /// Consecutive screenshots two per row; speech and actions without screenshots each get their own row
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

    /// Remove the leading "> " from action descriptions
    static func clean(_ s: String) -> String { s.hasPrefix("> ") ? String(s.dropFirst(2)) : s }

    private func chip(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).foregroundStyle(MP.muted).lineLimit(2)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(MP.soft))
    }
}

// MARK: - Greeting and big title

/// Greeting (Good morning / Good afternoon / Good evening / Working late, with a
/// signal-red dot in front) + big title "Hold [fn], say it, point at it".
/// The keycap is signal red; when the title doesn't fit on one line, it becomes a plain sentence (key name in red)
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

    /// When it doesn't fit on one line: a plain sentence, key name in signal red
    private static func joined(_ parts: [String], _ key: String) -> AttributedString {
        var s = AttributedString(parts.first ?? "")
        var k = AttributedString(key)
        k.foregroundColor = MP.red
        s += k
        if parts.count > 1 { s += AttributedString(parts[1...].joined(separator: key)) }
        return s
    }
}

/// A signal-red keycap (a darker red strip underneath, like a key you can press down)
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

// MARK: - Talk and point

/// "Talk and point" banner: ink background (slightly lighter than the panel in dark mode), a sentence
/// and "Try it" on the left (goes to the "Pointing" page, which has a place to try it),
/// a small screen on the right: the mouse circles a button, a bubble shows what's being
/// said, the pill at the bottom is listening. Never shows again once closed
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

/// The banner's button: ivory pill, ink text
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

/// The small screen on the right of the banner (262×150, its bottom edge extends past the banner and is clipped):
/// three title bar dots, a few lines of text, a button; the mouse circles the button (white trail, red head, same as while recording),
/// a bubble on the left with what's being said, the listening pill at the bottom. Only a sketch, not mirrored for right-to-left languages
private struct HeroScreen: View {
    private let ivory = PointHero.ivory

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Screen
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
            // The button being pointed at
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.9))
                .overlay(Capsule().fill(Color.black.opacity(0.55)).frame(width: 38, height: 5))
                .frame(width: 80, height: 26)
                .position(x: 186, y: 92)
            Loop(center: CGPoint(x: 186, y: 92), rx: 56, ry: 28)
            // What's being said
            Text(L.t("main.home.hero.sample"))
                .font(.system(size: 11, weight: .medium)).foregroundStyle(Color(white: 0.1))
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(Bubble().fill(ivory))
                .frame(maxWidth: 108, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .offset(x: 10, y: 82)
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            // The listening pill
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

    /// The pointer trail around the button: a hand-drawn ellipse going a bit more than one full turn (slightly
    /// tilted, each loop a bit bigger), tail fading out, head at the top right with a mouse arrow on it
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
                // Drawn in three segments, more opaque toward the end: the tail fades out, like the trail while recording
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

    /// Mouse arrow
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

    /// Bubble: a rounded rectangle with a small tail at the bottom right pointing at the pill
    /// Bubble + the small tail at the bottom right. The tail must wind the same way as the rounded rectangle: it
    /// used to wind the other way, and with the default fill rule the overlap canceled out into a hole,
    /// so the 1pt overlap became a thin line showing the dark background.
    /// The tail reaches a bit into the bubble, so the seam doesn't show through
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

// MARK: - Stats

/// The number card in the right column: a few big numbers (words, typing time saved, streak), the last 7 days, a link to the Insights page.
/// Speed, talk and point, where results went and the activity calendar are all on the "Insights" page (Insights.swift)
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

/// Big number + caption (the caption sits on the number's baseline and wraps if too long)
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

/// When the window is narrow: the numbers in one row, ending with a link to the Insights page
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
        .fixedSize(horizontal: false, vertical: true)   // All columns the same height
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

// MARK: - Getting started

/// The new user's "Getting started" checklist: each item gets checked once done (all from real
/// records: talked, pointed, pasted into a text box, words in the dictionary),
/// with a signal-red progress bar on top. Hidden once everything is done or it's closed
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

    /// Done once counts as done for good (stored): the checklist won't come back after emptying the dictionary or clearing the records.
    /// For people who turned off auto-paste into the text box, the "paste into a text box" step can't be done, so it counts as done
    @MainActor static func steps(talked: Bool, totals: History.Totals, hasWords: Bool, remember: Bool, nav: MainNav) -> [Step] {
        let live = [Step(id: "talk", text: L.t("main.home.start.talk"), done: talked),
                    Step(id: "point", text: L.t("main.home.start.point"), done: totals.points > 0) { nav.page = .pointer },
                    Step(id: "paste", text: L.t("main.home.start.paste"), done: totals.pastedCount > 0 || !Clipboard.autoPasteIntoInput),
                    Step(id: "word", text: L.t("main.home.start.word"), done: hasWords) { nav.page = .dictionary }]
        guard remember else { return live }   // When capturing what a new user sees (SAYHERE_HOME_NEW): neither read nor write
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

/// "All insights ›": go to the Insights page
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

/// Words spoken per day over the last 7 days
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

// MARK: - Issues that need attention

/// Permissions off, fn conflicting with another app, the system 🌐 key switching input sources:
/// listed at the top of Home, with buttons to fix them. Hidden when all is well
/// Issues that need attention: a small hint on a light background, no longer big buttons in red boxes.
/// - Permissions off, the system 🌐 key switching input sources: one line each,
///   followed by "Turn On…", can't be dismissed (they really get in the way);
/// - Shortcuts that may clash with other apps / macOS shortcuts: merged into one line "N
///   shortcuts may clash · View", dismissible, comes back only when the conflicts change.
/// Hidden when all is well. The checks run in the background (HealthMonitor); this only reads the results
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
        // Apps we can't win fn from (not on the known list, so the conflict line above can't
        // name them): say so as in Settings → Shortcuts & Recording, with "Quit X"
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
                            // fn conflicts with another running app: it can be quit right here (same as that line in Settings → Shortcuts & Recording)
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
        // Intercepting fn can't stop the system's 🌐 key action (see FnKey.systemFnAction); shown with or without Accessibility permission
        if FnKey.enabled, Shortcuts.talk.usesFn, let action = FnKey.systemFnAction {
            out.append(Issue(id: "fnAction", text: L.t("menu.fnSystemAction", action), button: L.t("main.health.fnDoNothing")) {
                FnKey.setSystemFnDoNothing()
            })
        }
        return out
    }

    /// The ones among the three shortcuts that clash with another app / a macOS shortcut (or can't be registered): the
    /// id includes the specific key and problem, so "dismiss" stops applying once the content changes
    @MainActor static func keyConflicts(_ r: HealthMonitor.Report) -> [(id: String, name: String)] {
        guard !Shortcuts.capturing else { return [] }
        let paste = r.pasteLastConflict ?? (r.pasteLastTaken ? "taken" : nil)
        let all: [(String, Shortcut, String?)] = [("talk", Shortcuts.talk, r.talkConflict), ("toggle", Shortcuts.toggle, r.toggleConflict),
                                                  ("pasteLast", Shortcuts.pasteLast, paste)]
        return all.compactMap { k, key, problem in problem.map { (k + ":" + key.display + ":" + $0, key.display) } }
    }
}

/// Open the individual permissions in System Settings (the same way the setup guide does)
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

// MARK: - Formatting

@MainActor
enum Fmt {
    static var locale: Locale { Locale(identifier: L.code) }

    /// Creating a formatter isn't cheap (every row in the list uses one): cached by UI language + style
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

    /// Today / Yesterday / Sunday, November 16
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
