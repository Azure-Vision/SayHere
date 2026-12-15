import AppKit
import SwiftUI

// MARK: - 配色（品牌：纸色 / 墨色，信号红只做小面积强调；跟随深浅色）
// 侧边栏是暖灰的“桌面”，内容面板接近白、用很淡的投影浮起来，卡片纯白、描边很浅

enum MP {
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    static let chrome = dyn(0xEEEBE5, 0x0B0B0C)    // 窗口底、侧边栏
    static let panel = dyn(0xFBFAF8, 0x141415)     // 内容面板
    static let panelEdge = dyn(0xE6E2DA, 0x232325) // 内容面板的边
    static let card = dyn(0xFFFFFF, 0x1B1B1D)      // 卡片
    static let line = dyn(0xECE8E1, 0x29292B)      // 分隔线、描边
    static let soft = dyn(0xE9E5DD, 0x252527)      // 选中、次要按钮底
    static let hover = dyn(0xF7F5F1, 0x202022)     // 卡片里悬停的一行
    static let ink = dyn(0x141414, 0xF4F0E8)       // 文字：墨线 / 象牙
    // 次要字：白底上对比度约 6.4:1（以前 #77736B 只有 4.7:1，小字在普通外接屏上发灰发虚）
    static let muted = dyn(0x625E57, 0xAEAAA2)
    static let faint = dyn(0x8F8B83, 0x7E7A73)
    static let red = Color(red: 1, green: 75 / 255, blue: 43 / 255)   // 信号红 #FF4B2B
    /// 品牌渐变（升级按钮、Pro 标）：以信号红为中心，左上偏橙、右下偏玫红
    static let brand = LinearGradient(colors: [Color(red: 1, green: 0.48, blue: 0.27), red, Color(red: 0.92, green: 0.2, blue: 0.29)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
    static let green = dyn(0x2E9E5B, 0x45BE76)
    /// 滚动区的顶边要让开标题栏（窗口内容铺满到标题栏下面，标题栏约 32pt，内容面板离窗口顶 10pt）：
    /// 滚动区只要有一点伸进标题栏底下，macOS 26 就给它套一层“滚动边缘效果”（带高斯模糊的遮罩 + 亮度调整，
    /// 罩在整个滚动区上），滚动时每一帧都要多渲染一遍，设置页滚起来发卡。所以滚动区从面板顶往下让开这么多，
    /// 里面内容的顶部留白相应少这么多，看起来和以前一样
    static let titlebarClearance: CGFloat = 22
}

// MARK: - 根视图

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
            // 首页、词表、设置三块之间切换时淡入；设置里各页之间的切换在 SettingsContainer 里
            .id(inSettings ? "settings" : nav.page.rawValue)
            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .identity))   // 旧页直接换掉，新页淡入，不叠在一起
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.panel)
                .shadow(color: .black.opacity(0.05), radius: 10, y: 2))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.panelEdge, lineWidth: 0.5))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            // 右上角：升级按钮和头像（AccountMenu.swift）。在各页标题上面的空白里（标题离面板顶 52pt），所有页面都在
            .overlay(alignment: .topTrailing) { TopBar(nav: nav).padding(.top, 7).padding(.trailing, 11) }
            .padding(.top, 10).padding(.trailing, 10).padding(.bottom, 10)
        }
        .animation(.easeOut(duration: 0.18), value: nav.page)
        .foregroundStyle(MP.ink)
        .background(MP.chrome)
        .ignoresSafeArea()
        .frame(minWidth: 980, minHeight: 640)
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
        .id(L.code)   // 换了界面语言：整页重画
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

/// 设置：面板里左边一列分页（通用、快捷键与录制……），右边是这一页的内容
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

/// 页面四周的留白：单独一页 56，设置里（左边有一列分页）44
private struct PageInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 56 }
extension EnvironmentValues {
    var pageInset: CGFloat {
        get { self[PageInsetKey.self] }
        set { self[PageInsetKey.self] = newValue }
    }
}

/// 用户社区（Discord 服务器，进来先到 #welcome）：侧边栏、顶栏菜单里的“加入社区”都打开这个永久邀请链接
enum Community {
    static let invite = URL(string: "https://discord.gg/FQb87btgkh")!
}

// MARK: - 侧边栏

/// 主区放首页、数据、风格、词表；底部是设置、加入社区、发送反馈、帮助（设置里再分页）。
/// 按钮大一号：行高 44、图标 21、字 15.5、行间 6，上下两组一样大
private struct Sidebar: View {
    @ObservedObject var nav: MainNav

    var body: some View {
        let inSettings = MainPage.settings.contains(nav.page)
        VStack(alignment: .leading, spacing: 6) {
            Logo(height: 26, size: 21).padding(.leading, 14).padding(.top, 48).padding(.bottom, 28)
            item(.home)
            item(.insights)
            item(.style)   // 风格（各类 App 的语气）：从 设置 → 转写与整理 挪出来，单独一项（用户看了 Willow Voice 的侧边栏）
            item(.dictionary)
            Spacer(minLength: 16)
            TestBuildKeysTag()   // 测试版：正式版开着时“快捷键先归正式版 · 退出正式版”（TestBuild.swift）
            SimulationTag()   // 套餐模拟中（测试版）：“套餐模拟中 · 回到真实状态”
            PlanCard(nav: nav)   // 套餐：试用剩几天 / Pro / Free（底下一行“邀请朋友得 $15”），付款失败、要更新、没登录时是红点提示（PlanUI.swift）
            UpdateBanner()   // 有新版时：“有新版本 x · 重启更新”（UpdateBanner.swift）
            SideButton(icon: .settings, title: L.t("main.sidebar.settings"), selected: inSettings) {
                nav.page = nav.lastSettings
            }
            // 社区、反馈、帮助收成一排小图标（侧边栏底下项太多，要紧凑）；悬停显示名字
            HStack(spacing: 2) {
                // 加入社区：用浏览器打开 Discord 的邀请链接（不放进向导，免得流程变长）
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

/// 侧边栏最底下那排小图标（社区、反馈、帮助）：只有图标，悬停一层浅底、显示名字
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
                // 图标一直用墨色、线条粗一点（灰色细线在 1 倍外接屏上发虚）；选中：图形里铺一层淡底、信号点变红（Icons.swift）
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

/// 按下时轻轻缩一下（侧边栏、卡片）
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// 标志：一道声线落在红点上 + “Say Here”
struct Logo: View {
    var height: CGFloat = 23   // 声线的高
    var size: CGFloat = 19     // “Say Here”字号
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

// MARK: - 页面通用部件

/// 一页：标题 + 副标题 + 内容，内容限宽居中，可以滚动
struct PageScroll<Content: View, Trailing: View>: View {
    var title: String
    var subtitle: String? = nil
    var maxWidth: CGFloat = 760
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @Environment(\.pageInset) private var inset
    @Environment(\.staticPreview) private var staticPreview

    var body: some View {
        // 截图预览（--main-preview）：不放进滚动区，cacheDisplay 才画得出来。两条路顶上都让出标题栏（见 MP.titlebarClearance），排版一样
        if staticPreview {
            page.frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, MP.titlebarClearance)
        } else {
            ScrollView { page }
                .padding(.top, MP.titlebarClearance)   // 滚动区不伸进标题栏底下（见 MP.titlebarClearance）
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
        // 占满滚动区的宽度、内容居中。不能用 containerRelativeFrame(.horizontal)：它取的是整个窗口的宽度，
        // 设置页左边还有侧边栏和一列分页，内容就比窗口宽，整页被往两边挤出去（侧边栏连同“首页”都看不见了）
        .frame(maxWidth: .infinity)
    }
}

/// 截图预览时为 true：PageScroll 不用滚动区（滚动区里的内容 cacheDisplay 画不出来）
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

/// 一组设置：小标题 + 圆角卡片，卡片里一行行用细线隔开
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

/// 列表上方的小标题（今天、昨天……）：小一号、浅色、略加字距
struct SectionLabel: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 12, weight: .semibold)).kerning(0.4).foregroundStyle(MP.faint).padding(.leading, 4)
    }
}

/// 品牌声线 + 红点（空状态里用）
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

/// 设置的一行：标题 + 一句说明，右边是控件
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

/// 开关（墨色）
struct InkToggle: View {
    @Binding var isOn: Bool
    var body: some View {
        Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small).tint(MP.ink)
    }
}

/// 主要按钮：墨色胶囊
struct InkButtonStyle: ButtonStyle {
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        InkLabel(label: configuration.label, pressed: configuration.isPressed, small: small)
    }
}

/// 墨色按钮的样子；不能点时变淡（比如验证码还没填满 6 位）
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

/// 次要按钮：浅底圆角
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

/// 小图标按钮（列表悬停时出现的“复制”“在 Finder 中显示”等）
struct IconButton: View {
    var icon: Icon
    var help: String
    var plain = false   // 没有边框和底色（列表头的搜索）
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

/// 键帽：fn、⌥⌘R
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

/// 页面顶部的说明横幅（可以关掉，关了就不再出现）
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

/// 一排小标签（例子）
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

/// 可选的一张卡片（转写方式、文字整理）：标题、说明、例子；选中时描边加深
struct OptionCard: View {
    var title: String
    var detail: String
    var example: String? = nil
    var badge: String? = nil
    var locked = false   // 现在用不了（没登录、Free、版本太旧）：小标签前面加一把锁、用信号红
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

/// 单选圈：平时一个空心圈；选中时圈变墨色、中间一颗信号红的点（和图标的信号点一致）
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

/// App 图标（按 bundle ID 找；找不到时用通用图标）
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

/// 截图缩略图：后台按小尺寸解码，缓存
struct ShotThumb: View {
    var url: URL
    var width: CGFloat
    var height: CGFloat
    var fit = false   // true：整张图放进框里（详情页）；false：铺满裁边（列表里的小图）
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

/// 记下一个视图所在的窗口和它自己（弱引用）。“帮助改进”那一行要看自己露没露出来（Contribute.onScreen）：
/// 视图换了窗口、离开了窗口、自己的大小或位置变了（第一次排版、窗口改大小）、在滚动区里被滚动（外面那层 NSScrollView 的可见范围变了）、
/// 窗口改了大小，都调 moved（放到下一轮主线程里，不在布局中途改状态）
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
                // 窗口改大小：这一行可能从看不见变成看得见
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

        // 自己的大小、位置变了（第一次排版、上面的内容变高变矮把它挤上挤下）：再看一次
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            recheck()
        }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            recheck()
        }

        /// 下一轮主线程里调 moved（同一轮里多次变化只调一次）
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
