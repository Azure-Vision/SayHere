import AppKit
import SwiftUI

// MARK: - Colors (brand: paper / ink, signal red only for small accents; follows light / dark mode)
// The sidebar is the warm gray "desk", the content panel near-white and lifted by a very faint shadow,
// cards pure white with very light borders

enum MP {
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    static let chrome = dyn(0xEEEBE5, 0x0B0B0C)    // Window background, sidebar
    static let panel = dyn(0xFBFAF8, 0x141415)     // Content panel
    static let panelEdge = dyn(0xE6E2DA, 0x232325) // Content panel edge
    static let card = dyn(0xFFFFFF, 0x1B1B1D)      // Cards
    static let line = dyn(0xECE8E1, 0x29292B)      // Dividers, borders
    static let soft = dyn(0xE9E5DD, 0x252527)      // Selection, secondary button background
    static let hover = dyn(0xF7F5F1, 0x202022)     // A hovered row in a card
    static let ink = dyn(0x141414, 0xF4F0E8)       // Text: ink / ivory
    // Secondary text: about 6.4:1 contrast on white (the old #77736B was only 4.7:1,
    // and small text looked gray and fuzzy on ordinary external displays)
    static let muted = dyn(0x625E57, 0xAEAAA2)
    static let faint = dyn(0x8F8B83, 0x7E7A73)
    static let red = Color(red: 1, green: 75 / 255, blue: 43 / 255)   // Signal red #FF4B2B
    /// Brand gradient (upgrade button, Pro badge): centered on signal red, more orange at the top left, more rose at the bottom right
    static let brand = LinearGradient(colors: [Color(red: 1, green: 0.48, blue: 0.27), red, Color(red: 0.92, green: 0.2, blue: 0.29)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
    static let green = dyn(0x2E9E5B, 0x45BE76)
    /// The scroll view's top edge must clear the title bar (the window content extends under the
    /// title bar, which is about 32pt; the content panel is 10pt from the window top):
    /// if a scroll view reaches even slightly under the title bar, macOS 26 puts a "scroll
    /// edge effect" on it (a Gaussian-blurred mask + brightness adjustment
    /// over the whole scroll view), rendered once more on every frame while scrolling, and the settings
    /// pages stutter when scrolled. So the scroll view starts this far below the panel top,
    /// and the content's top padding is that much smaller, so it looks the same as before
    static let titlebarClearance: CGFloat = 22
}

// MARK: - Root view

struct MainView: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        let inSettings = MainPage.settings.contains(nav.page)
        HStack(spacing: 0) {
            Sidebar(nav: nav).frame(width: 232)
            Group {
                if inSettings { SettingsContainer(nav: nav) } else { page }
            }
            // Fade in when switching between Home, Dictionary and Settings; switching between the pages inside Settings is in SettingsContainer
            .id(inSettings ? "settings" : nav.page.rawValue)
            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .identity))   // The old page is replaced outright, the new one fades in, no overlap
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.panel)
                .shadow(color: .black.opacity(0.05), radius: 10, y: 2))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.panelEdge, lineWidth: 0.5))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            // Top right: the upgrade button and avatar (AccountMenu.swift). In the empty space above
            // each page's title (the title is 52pt from the panel top), on every page
            .overlay(alignment: .topTrailing) { TopBar(nav: nav).padding(.top, 7).padding(.trailing, 11) }
            .padding(.top, 10).padding(.trailing, 10).padding(.bottom, 10)
        }
        .animation(.easeOut(duration: 0.18), value: nav.page)
        .foregroundStyle(MP.ink)
        .background(MP.chrome)
        .ignoresSafeArea()
        .frame(minWidth: 980, minHeight: 640)
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
        .id(L.code)   // UI language changed: redraw the whole page
    }

    @ViewBuilder private var page: some View {
        switch nav.page {
        case .dictionary: DictionaryPage()
        case .insights: InsightsPage()
        case .style: StylePage(nav: nav)
        case .upgrade: UpgradePage(nav: nav)
        default: HomePage(nav: nav)
        }
    }
}

extension L {
    static var isRightToLeft: Bool { code == "ar" || code == "he" }
}

/// Settings: a column of pages on the left inside the panel (General, Shortcuts & Recording…), this
/// page's content on the right
private struct SettingsContainer: View {
    @ObservedObject var nav: MainNav

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L.t("main.sidebar.settings")).font(.system(size: 12, weight: .semibold)).foregroundStyle(MP.faint)
                    .padding(.leading, 10).padding(.bottom, 8)
                ForEach(MainPage.settings) { p in
                    SettingsTab(icon: p.icon, title: p.title, selected: nav.page == p) { nav.page = p }
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.top, 52)
            .frame(width: 216)
            .overlay(alignment: .trailing) { Rectangle().fill(MP.line).frame(width: 1) }
            page
                .id(nav.page)
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.pageInset, 44)
        }
    }

    @ViewBuilder private var page: some View {
        switch nav.page {
        case .account: AccountPage(nav: nav)
        case .privacy: PrivacyPage()
        case .recording: RecordingPage(nav: nav)
        case .transcription: TranscriptionPage(nav: nav)
        case .pointer: PointerPage()
        case .permissions: PermissionsPage()
        case .about: AboutPage()
        case .simulator: PlanSimulatorPage()
        default: GeneralPage()
        }
    }
}

private struct SettingsTab: View {
    var icon: Icon
    var title: String
    var selected: Bool
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                IconView(icon: icon, size: 16, selected: selected, color: MP.ink, weight: 1.5)
                Text(title).font(.system(size: 13.5, weight: selected ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.8)
            }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? MP.soft : (hover ? MP.soft.opacity(0.5) : .clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// Padding around the page: 56 for a standalone page, 44 inside Settings (with a column of pages on the left)
private struct PageInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 56 }
extension EnvironmentValues {
    var pageInset: CGFloat {
        get { self[PageInsetKey.self] }
        set { self[PageInsetKey.self] = newValue }
    }
}

/// The user community (a Discord server, landing in #welcome first): "Join Community" in
/// the sidebar and in the menu bar menu both open this permanent invite link
enum Community {
    static let invite = URL(string: "https://discord.gg/FQb87btgkh")!
}

// MARK: - Sidebar

/// The main area holds Home, Insights, Style, Dictionary; at the bottom, Settings,
/// Join Community, Send Feedback, Help (Settings has its own pages).
/// Buttons one size up:
/// row height 44, icon 21, text 15.5, row spacing 6, both groups the same size
private struct Sidebar: View {
    @ObservedObject var nav: MainNav

    var body: some View {
        let inSettings = MainPage.settings.contains(nav.page)
        VStack(alignment: .leading, spacing: 6) {
            Logo(height: 26, size: 21).padding(.leading, 14).padding(.top, 48).padding(.bottom, 28)
            item(.home)
            item(.insights)
            item(.style)   // Style (tone for each kind of app): moved out of Settings → Transcription into its own item
            item(.dictionary)
            Spacer(minLength: 16)
            TestBuildKeysTag()   // Test build: while the release build is running, "Keys go to Say Here · Quit It" (TestBuild.swift)
            SimulationTag()   // Plan simulation on (test build): "Plan simulation · Back to Real State"
            PlanCard(nav: nav)   // Plan: trial days left / Pro / Free ("Invite, Get $15" below it); a red dot for a failed payment, update needed or signed out (PlanUI.swift)
            UpdateBanner()   // When there's a new version: "New version x · Restart to update" (UpdateBanner.swift)
            SideButton(icon: .settings, title: L.t("main.sidebar.settings"), selected: inSettings) {
                nav.page = nav.lastSettings
            }
            // Community, feedback and help gathered into a row of small icons (too many items
            // at the bottom of the sidebar, make it compact); names shown on hover
            HStack(spacing: 2) {
                // Join Community: open the Discord invite link in the browser (not part of the guide, so the flow doesn't get longer)
                SideIcon(icon: .community, help: L.t("main.sidebar.communityHelp")) { NSWorkspace.shared.open(Community.invite) }
                SideIcon(icon: .feedback, help: L.t("main.sidebar.feedback")) { FeedbackWindow.shared.show() }
                SideIcon(icon: .help, help: L.t("main.sidebar.help")) {
                    if let u = URL(string: "https://say.here") { NSWorkspace.shared.open(u) }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 6)
        }
        .padding(.horizontal, 12).padding(.bottom, 14)
    }

    private func item(_ p: MainPage) -> some View {
        SideButton(icon: p.icon, title: p.title, selected: nav.page == p) { nav.page = p }
    }
}

/// The row of small icons at the very bottom of the sidebar (community, feedback,
/// help): icons only; on hover, a light background and the name
private struct SideIcon: View {
    var icon: Icon
    var help: String
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            IconView(icon: icon, size: 19, color: MP.ink, weight: 1.55)
                .frame(width: 38, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hover ? MP.soft.opacity(0.7) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct SideButton: View {
    var icon: Icon
    var title: String
    var selected = false
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 13) {
                // Icons always in ink, with slightly thicker strokes (thin gray lines look fuzzy on 1x external
                // displays); selected: a faint fill inside the shape and the signal dot turns red (Icons.swift)
                IconView(icon: icon, size: 21, selected: selected, color: MP.ink, weight: 1.65)
                    .frame(width: 24)
                Text(title).font(.system(size: 15.5, weight: selected ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).frame(height: 44)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(MP.soft)
                } else if hover {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(MP.soft.opacity(0.5))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// Shrinks slightly when pressed (sidebar, cards)
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Logo: a voice line landing on a red dot + "Say Here"
struct Logo: View {
    var height: CGFloat = 23   // Height of the voice line
    var size: CGFloat = 19     // "Say Here" font size
    private static let line = Bundle.main.image(forResource: "menubar-line")
    private static let dot = Bundle.main.image(forResource: "menubar-dot")
    var body: some View {
        HStack(spacing: size * 0.37) {
            if let line = Self.line, let dot = Self.dot {
                ZStack {
                    Image(nsImage: line).renderingMode(.template).resizable().foregroundStyle(MP.ink)
                    Image(nsImage: dot).renderingMode(.template).resizable().foregroundStyle(MP.red)
                }
                .aspectRatio(line.size, contentMode: .fit)
                .frame(height: height)
            }
            Text("Say Here").font(.system(size: size, weight: .semibold)).kerning(-0.4)
        }
    }
}

// MARK: - Common page parts

/// A page: title + subtitle + content; the content is width-limited, centered and scrollable
struct PageScroll<Content: View, Trailing: View>: View {
    var title: String
    var subtitle: String? = nil
    var maxWidth: CGFloat = 760
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @Environment(\.pageInset) private var inset
    @Environment(\.staticPreview) private var staticPreview

    var body: some View {
        // Screenshot preview (--main-preview): not inside a scroll view, so cacheDisplay can draw it.
        // Both paths clear the title bar at the top (see MP.titlebarClearance), same layout
        if staticPreview {
            page.frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, MP.titlebarClearance)
        } else {
            ScrollView { page }
                .padding(.top, MP.titlebarClearance)   // The scroll view doesn't extend under the title bar (see MP.titlebarClearance)
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title).font(.system(size: 28, weight: .semibold)).kerning(-0.6)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 14)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 16)
                trailing
            }
            .padding(.bottom, 30)
            content
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
        .padding(.horizontal, inset).padding(.top, 52 - MP.titlebarClearance).padding(.bottom, inset)
        // Fill the scroll view's width and center the content. containerRelativeFrame(.horizontal) won't do: it takes the whole window's width,
        // and settings pages also have the sidebar and a column of pages on the left, so the content would be wider than
        // the window and the whole page pushed out on both sides (the sidebar, "Home" included, disappears)
        .frame(maxWidth: .infinity)
    }
}

/// true for screenshot previews: PageScroll uses no scroll view (cacheDisplay can't draw content inside a scroll view)
private struct StaticPreviewKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var staticPreview: Bool {
        get { self[StaticPreviewKey.self] }
        set { self[StaticPreviewKey.self] = newValue }
    }
}

extension PageScroll where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, maxWidth: CGFloat = 760, @ViewBuilder content: () -> Content) {
        self.init(title: title, subtitle: subtitle, maxWidth: maxWidth, trailing: { EmptyView() }, content: content)
    }
}

/// A group of settings: small heading + rounded card, its rows separated by thin lines
struct SettingsGroup<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title { GroupLabel(text: title) }
            VStack(spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.card))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
            if let footer {
                Text(footer).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.bottom, 30)
    }
}

/// The small heading above a list (Today, Yesterday…): one size smaller, light color, slightly letter-spaced
struct SectionLabel: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 12, weight: .semibold)).kerning(0.4).foregroundStyle(MP.faint).padding(.leading, 4)
    }
}

/// Brand voice line + red dot (used in empty states)
struct BrandMark: View {
    var height: CGFloat
    private static let line = Bundle.main.image(forResource: "menubar-line")
    private static let dot = Bundle.main.image(forResource: "menubar-dot")
    var body: some View {
        if let line = Self.line, let dot = Self.dot {
            ZStack {
                Image(nsImage: line).renderingMode(.template).resizable().foregroundStyle(MP.faint)
                Image(nsImage: dot).renderingMode(.template).resizable().foregroundStyle(MP.red)
            }
            .aspectRatio(line.size, contentMode: .fit)
            .frame(height: height)
        }
    }
}

struct GroupLabel: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 13, weight: .semibold)).foregroundStyle(MP.muted).padding(.leading, 4)
    }
}

/// A settings row: title + one-sentence description, control on the right
struct SettingRow<Control: View>: View {
    var title: String
    var detail: String? = nil
    var divider = true
    @ViewBuilder var control: Control
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 14, weight: .medium))
                    if let detail, !detail.isEmpty {
                        Text(detail).font(.system(size: 13)).foregroundStyle(MP.muted).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                control
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            if divider { Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20) }
        }
    }
}

/// Switch (ink)
struct InkToggle: View {
    @Binding var isOn: Bool
    var body: some View {
        Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small).tint(MP.ink)
    }
}

/// Primary button: ink pill
struct InkButtonStyle: ButtonStyle {
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        InkLabel(label: configuration.label, pressed: configuration.isPressed, small: small)
    }
}

/// The ink button's look; faded when disabled (e.g. the verification code doesn't have all 6 digits yet)
private struct InkLabel<L: View>: View {
    var label: L
    var pressed: Bool
    var small: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        label.font(.system(size: small ? 12.5 : 13.5, weight: .semibold))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, small ? 14 : 18).frame(height: small ? 30 : 36)
            .background(Capsule().fill(MP.ink))
            .foregroundStyle(MP.panel)
            .opacity(enabled ? (pressed ? 0.75 : 1) : 0.35)
            .scaleEffect(pressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: pressed)
            .contentShape(Capsule())
    }
}

/// Secondary button: light background, rounded
struct SoftButtonStyle: ButtonStyle {
    var destructive = false
    func makeBody(configuration: Configuration) -> some View {
        SoftLabel(label: configuration.label, pressed: configuration.isPressed, destructive: destructive)
    }
}

private struct SoftLabel<L: View>: View {
    var label: L
    var pressed: Bool
    var destructive: Bool
    @State private var hover = false
    var body: some View {
        label.font(.system(size: 13, weight: .medium))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 14).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hover ? MP.soft.opacity(1) : MP.soft.opacity(0.75)))
            .foregroundStyle(destructive ? MP.red : MP.ink)
            .opacity(pressed ? 0.7 : 1)
            .scaleEffect(pressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: pressed)
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// Small icon button ("Copy", "Show in Finder" and the like, shown when hovering a list row)
struct IconButton: View {
    var icon: Icon
    var help: String
    var plain = false   // No border or background (search in the list header)
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            IconView(icon: icon, size: 15, color: hover ? MP.ink : MP.muted)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? MP.soft : (plain ? .clear : MP.card)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(plain ? .clear : MP.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// Keycap: fn, ⌥⌘R
struct KeyCap: View {
    var text: String
    var size: CGFloat = 13
    var body: some View {
        Text(text).font(.system(size: size, weight: .semibold, design: .rounded))
            .padding(.horizontal, size * 0.5).padding(.vertical, size * 0.18)
            .background(RoundedRectangle(cornerRadius: size * 0.4, style: .continuous).fill(MP.card))
            .overlay(RoundedRectangle(cornerRadius: size * 0.4, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: size * 0.4, style: .continuous).fill(MP.line).frame(height: 2).padding(.horizontal, 2)
            }
    }
}

/// An explanatory banner at the top of a page (can be closed; once closed, it never shows again)
struct Banner<Extra: View>: View {
    var id: String
    var title: String
    var text: String
    @ViewBuilder var extra: Extra
    @AppStorage private var dismissed: Bool

    init(id: String, title: String, text: String, @ViewBuilder extra: () -> Extra) {
        self.id = id; self.title = title; self.text = text; self.extra = extra()
        _dismissed = AppStorage(wrappedValue: false, "banner." + id)
    }

    var body: some View {
        if !dismissed {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(MP.red).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    Text(title).font(.system(size: 18, weight: .semibold)).kerning(-0.3)
                    Spacer()
                    Button { withAnimation(.easeOut(duration: 0.2)) { dismissed = true } } label: {
                        IconView(icon: .close, size: 12, color: MP.muted, weight: 1.5).frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help(L.t("main.banner.close"))
                }
                Text(text).font(.system(size: 13)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 15)
                extra.padding(.leading, 15).padding(.top, 4)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.soft.opacity(0.7)))
            .padding(.bottom, 22)
        }
    }
}

extension Banner where Extra == EmptyView {
    init(id: String, title: String, text: String) { self.init(id: id, title: title, text: text) { EmptyView() } }
}

/// A row of small tags (examples)
struct ChipRow: View {
    var items: [String]
    var body: some View {
        HStack(spacing: 6) {
            ForEach(items, id: \.self) { s in
                Text(s).font(.system(size: 12, weight: .medium)).padding(.horizontal, 10).frame(height: 24)
                    .background(Capsule().fill(MP.card)).overlay(Capsule().strokeBorder(MP.line, lineWidth: 1))
            }
        }
    }
}

/// A selectable card (transcription method, text cleanup): title, description, example; darker border when selected
struct OptionCard: View {
    var title: String
    var detail: String
    var example: String? = nil
    var badge: String? = nil
    var locked = false   // Not available right now (not signed in, Free, version too old): a lock before the small tag, in signal red
    var selected: Bool
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    RadioDot(selected: selected)
                    Text(title).font(.system(size: 14, weight: .semibold))
                    if let badge {
                        HStack(spacing: 3) {
                            if locked { Image(systemName: "lock.fill").font(.system(size: 8, weight: .semibold)) }
                            Text(badge)
                        }
                        .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(locked ? MP.red : MP.muted)
                        .padding(.horizontal, 6).frame(height: 18).background(Capsule().fill(locked ? MP.red.opacity(0.1) : MP.soft))
                    }
                }
                Text(detail).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let example {
                    Text(example).font(.system(size: 12)).italic().lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(MP.soft.opacity(0.6)))
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.card))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? MP.ink : (hover ? MP.faint : MP.line), lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PressScale())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// Radio button: an empty circle normally; when selected, the circle turns ink with
/// a signal-red dot in the middle (matching the icons' signal dot)
struct RadioDot: View {
    var selected: Bool
    var body: some View {
        ZStack {
            Circle().strokeBorder(selected ? MP.ink : MP.faint, lineWidth: 1.4)
            Circle().fill(MP.red).frame(width: 6, height: 6).scaleEffect(selected ? 1 : 0.2).opacity(selected ? 1 : 0)
        }
        .frame(width: 15, height: 15)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: selected)
    }
}

/// App icon (looked up by bundle ID; a generic icon if not found)
struct AppIcon: View {
    var bundleID: String?
    var size: CGFloat = 14
    var body: some View {
        Image(nsImage: Self.icon(bundleID)).resizable().frame(width: size, height: size)
    }

    private static var cache: [String: NSImage] = [:]
    static func icon(_ id: String?) -> NSImage {
        let key = id ?? ""
        if let i = cache[key] { return i }
        var img = NSWorkspace.shared.icon(for: .application)
        if let id, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { img = NSWorkspace.shared.icon(forFile: url.path) }
        cache[key] = img
        return img
    }
}

/// Screenshot thumbnail: decoded at a small size in the background, cached
struct ShotThumb: View {
    var url: URL
    var width: CGFloat
    var height: CGFloat
    var fit = false   // true: fit the whole image in the frame (details page); false: fill and crop (small images in the list)
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(MP.soft)
            if let image {
                if fit { Image(nsImage: image).resizable().scaledToFit() } else { Image(nsImage: image).resizable().scaledToFill() }
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
        .task(id: url) { image = await ThumbCache.shared.image(url, maxPixel: Int(max(width, height) * 2.5)) }
    }
}

actor ThumbCache {
    static let shared = ThumbCache()
    private var cache: [String: NSImage] = [:]

    func image(_ url: URL, maxPixel: Int) -> NSImage? {
        let key = url.path + "#\(maxPixel)"
        if let i = cache[key] { return i }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                    kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                                                    kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        if cache.count > 400 { cache.removeAll() }
        cache[key] = img
        return img
    }
}

/// Keeps track of a view's window and the view itself (weak references). The "Help improve
/// Say Here" row needs to know whether it's visible (Contribute.onScreen):
/// the view moving to another window or leaving its window, its own size or position changing (first layout,
/// window resize), being scrolled in a scroll view (the outer NSScrollView's visible area changing),
/// or the window being resized all call moved (on the next main-thread turn, never changing state mid-layout)
final class WindowBox {
    weak var view: NSView?
    var window: NSWindow? { view?.window }
}

struct WindowReader: NSViewRepresentable {
    let box: WindowBox
    var moved: () -> Void = {}

    func makeNSView(context: Context) -> NSView {
        let v = ReaderView()
        v.box = box
        v.moved = moved
        box.view = v
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        (v as? ReaderView)?.moved = moved
        box.view = v
    }

    final class ReaderView: NSView {
        var box: WindowBox?
        var moved: () -> Void = {}
        private var observers: [Any] = []
        private var recheckQueued = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.view = self
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let window {
                // Window resized: this row may go from hidden to visible
                observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                                                        queue: .main) { [weak self] _ in self?.recheck() })
                if let clip = enclosingScrollView?.contentView {
                    clip.postsBoundsChangedNotifications = true
                    observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                                                            queue: .main) { [weak self] _ in self?.recheck() })
                }
            }
            recheck()
        }

        // Its own size or position changed (first layout, content above growing or shrinking and pushing it up or down): check again
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            recheck()
        }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            recheck()
        }

        /// Calls moved on the next main-thread turn (several changes in the same turn call it only once)
        private func recheck() {
            guard !recheckQueued else { return }
            recheckQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.recheckQueued = false
                self.moved()
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}
