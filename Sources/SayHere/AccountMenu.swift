import AppKit
import SwiftUI

// 主窗口右上角的账户入口：
// - “✦ 升级到 Pro”：品牌红渐变的胶囊，试用和免费版显示，Pro 不显示；悬停微微发光，试用快到头时角上一个小红点；
// - 头像（Google 头像，没有就是首字母；Pro 角上一个小“Pro”标）：点开一个菜单——名字、邮箱、套餐（试用多一条进度条）、
//   邀请朋友（复制链接）、账户设置、管理订阅 / 升级到 Pro、退出登录。
// 放在内容面板右上角、页面标题上面的空白里（各页标题离面板顶 52pt），所有页面都在；功能开关关着时不显示。
// 侧边栏套餐卡片底下的“邀请朋友得 $15”也在这里（InviteLine），点开是邀请卡片。

// MARK: - 品牌按钮

/// 品牌色的主要按钮（升级）：信号红渐变的胶囊、白字、带 ✦；悬停时微微发光
struct BrandButtonStyle: ButtonStyle {
    enum Size { case small, regular, large }
    var size: Size = .regular
    var fullWidth = false
    var sparkle = true

    func makeBody(configuration: Configuration) -> some View {
        BrandLabel(label: configuration.label, pressed: configuration.isPressed, size: size, fullWidth: fullWidth, sparkle: sparkle)
    }
}

private struct BrandLabel<L: View>: View {
    var label: L
    var pressed: Bool
    var size: BrandButtonStyle.Size
    var fullWidth: Bool
    var sparkle: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    var body: some View {
        let (h, font, pad): (CGFloat, CGFloat, CGFloat) = switch size {
        case .small: (28, 12.5, 12)
        case .regular: (32, 13, 14)
        case .large: (44, 15, 22)
        }
        HStack(spacing: size == .large ? 7 : 5) {
            if sparkle { Image(systemName: "sparkle").font(.system(size: font * 0.82, weight: .bold)) }
            label
        }
        .font(.system(size: font, weight: .semibold))
        .lineLimit(1).minimumScaleFactor(0.8)
        .foregroundStyle(.white)
        .padding(.horizontal, pad)
        .frame(maxWidth: fullWidth ? .infinity : nil)
        .frame(height: h)
        .background(
            Capsule().fill(MP.brand)
                // 上半截一层很淡的高光，让渐变有点光泽
                .overlay(Capsule().fill(LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: .center)))
        )
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: MP.red.opacity(hover && enabled ? 0.45 : 0.18), radius: hover && enabled ? 10 : 4, y: hover && enabled ? 2 : 1)
        .opacity(enabled ? (pressed ? 0.85 : 1) : 0.55)
        .scaleEffect(pressed ? 0.97 : 1)
        .animation(.easeOut(duration: 0.1), value: pressed)
        .contentShape(Capsule())
        .onHover { h in withAnimation(.easeOut(duration: 0.18)) { hover = h } }
    }
}

// MARK: - 右上角

struct TopBar: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared

    var body: some View {
        if Features.account {
            HStack(spacing: 12) {
                if account.signedIn, let p = account.plan {
                    // 升级页自己就是升级的地方，不再重复
                    if !p.isPro, nav.page != .upgrade {
                        Button(L.t("plan.upgradeToPro")) { nav.page = .upgrade }
                            .buttonStyle(BrandButtonStyle(size: .small))
                            .overlay(alignment: .topTrailing) {
                                if p.nearTrialEnd() {
                                    Circle().fill(MP.red).frame(width: 8, height: 8)
                                        .overlay(Circle().strokeBorder(MP.panel, lineWidth: 1.5))
                                        .offset(x: 2, y: -2)
                                }
                            }
                    }
                }
                if account.signedIn {
                    AvatarButton(nav: nav)
                } else {
                    Button(L.t("account.signIn")) { Onboarding.shared.showSignIn() }.buttonStyle(SoftButtonStyle())
                }
            }
            // 和面板同色的底：平时看不出来；页面往上滚时，标题和卡片从按钮后面过去，不会从按钮之间透出来
            .padding(5)
            .background(Capsule().fill(MP.panel.opacity(0.94)).shadow(color: MP.panel, radius: 6))
        }
    }
}

private struct AvatarButton: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    @State private var open = false
    @State private var hover = false

    var body: some View {
        Button { open.toggle() } label: {
            Avatar(user: account.user, size: 28, pro: account.plan?.isPro == true)
                .padding(3)
                .background(Circle().fill(hover || open ? MP.soft : .clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(account.user?.email ?? L.t("main.page.account"))
        .accessibilityLabel(L.t("main.page.account"))
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            AccountMenu(nav: nav) { open = false }
        }
    }
}

/// 头像点开的菜单
struct AccountMenu: View {
    @ObservedObject var nav: MainNav
    var close: () -> Void
    @ObservedObject private var account = Account.shared

    var body: some View {
        let p = account.plan
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Avatar(user: account.user, size: 40)   // 下面一行已经写着套餐，不再加 Pro 标
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.user?.name ?? account.user?.email ?? L.t("account.signedIn"))
                        .font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    if account.user?.name != nil, let email = account.user?.email {
                        Text(email).font(.system(size: 12)).foregroundStyle(MP.muted).lineLimit(1)
                    }
                    if let p, !p.isTrial {
                        Text(planLine(p)).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(p.paymentFailed ? MP.red : (p.isPro ? MP.ink : MP.muted)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, p?.isTrial == true ? 12 : 14)
            if let p, p.isTrial {
                TrialBar(plan: p).padding(.horizontal, 16).padding(.bottom, 14)
            }
            if let r = p?.referral {
                Divider()
                InviteRow(referral: r).padding(.horizontal, 16).padding(.vertical, 12)
            }
            Divider()
            VStack(spacing: 0) {
                MenuRow(icon: "person.crop.circle", title: L.t("menu.accountSettings")) { close(); nav.page = .account }
                if let p {
                    if p.subscribed {
                        MenuRow(icon: "creditcard", title: L.t(p.paymentFailed ? "plan.updatePayment" : "plan.manage")) {
                            // 打不开客户中心：去账户页，那里显示原因
                            close(); Task { if await !account.portal(), account.billingError != nil { nav.page = .account } }
                        }
                    } else if !p.isPro {
                        MenuRow(icon: "sparkle", title: L.t("plan.upgradeToPro"), tint: MP.red) { close(); nav.page = .upgrade }
                    }
                }
            }
            .padding(6)
            Divider()
            // 正在删除账户：不能退出（退了，删除的结果就没法核对）
            MenuRow(icon: "rectangle.portrait.and.arrow.right", title: L.t("account.signOut")) { close(); account.signOut() }
                .disabled(account.deletingAccount).opacity(account.deletingAccount ? 0.45 : 1)
                .padding(6)
        }
        .frame(width: 320)
        .foregroundStyle(MP.ink)
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
    }

    private func planLine(_ p: Account.Plan) -> String {
        if p.paymentFailed { return L.t("plan.paymentFailed") }
        if p.isPro { return L.t("plan.proLong") }
        return L.t("plan.freeLocal")
    }
}

/// 菜单里的一行：图标、字；悬停时一层浅底
private struct MenuRow: View {
    var icon: String
    var title: String
    var tint: Color? = nil
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium)).frame(width: 18)
                    .foregroundStyle(tint ?? MP.muted)
                Text(title).font(.system(size: 13.5, weight: tint == nil ? .regular : .semibold)).foregroundStyle(tint ?? MP.ink)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? MP.soft : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in hover = h }
    }
}

/// 菜单里的邀请：“邀请朋友 / 你和朋友各得 $15（约 1 个月 Pro）”和“复制链接”
private struct InviteRow: View {
    var referral: Account.Plan.Referral
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            IconView(icon: .gift, size: 20, selected: true, color: MP.ink)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.t("referral.title")).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(L.t("referral.eachGet", PlanText.price(referral.rewardCents))).font(.system(size: 12)).foregroundStyle(MP.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button(copied ? L.t("referral.copied") : L.t("referral.copy")) {
                Clipboard.copyPlain(referral.link)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            }
            .buttonStyle(SoftButtonStyle())
        }
    }
}

// MARK: - 试用进度

extension Account.Plan {
    /// 试用用掉了多少（0…1）：字数和天数，哪个先到头按哪个算（试用是 14 天或 5,000 字，先到为准；以前填过邀请码的是 30 天）
    var trialProgress: Double? {
        guard isTrial else { return nil }
        var f = 0.0
        if let limit = trialWordsLimit, limit > 0 { f = Double(trialWordsUsed ?? 0) / Double(limit) }
        if let end = trialEndsAt {
            let left = end.timeIntervalSinceNow / 86_400
            f = max(f, 1 - left / Self.trialDays(end: end, left: left))
        }
        return min(1, max(0, f))
    }

    /// 这次试用一共几天：14 天；2026-11-23 以前填了朋友邀请码的是 30 天（还在用的老试用）。后台没说，只能看出来：剩下的多于 14 天就是 30 天的，
    /// 把这个结束日期记下来，到最后 14 天也还按 30 天算（不然进度条会突然往回跳一大截）
    static func trialDays(end: Date, left: Double) -> Double {
        let key = "trial30." + String(Int(end.timeIntervalSince1970))
        if left > 14 {
            if !UserDefaults.standard.bool(forKey: key) { UserDefaults.standard.set(true, forKey: key) }
            return 30
        }
        return UserDefaults.standard.bool(forKey: key) ? 30 : 14
    }
}

/// 一条进度条和“Pro 试用 · 还剩 3,200 字 · 9 天”（头像菜单）；compact：只要进度条（侧边栏卡片里字另外写）
struct TrialBar: View {
    var plan: Account.Plan
    var compact = false

    var body: some View {
        let f = plan.trialProgress ?? 0
        let near = plan.nearTrialEnd()
        VStack(alignment: .leading, spacing: 7) {
            if !compact {
                Text(PlanText.short(plan) ?? "").font(.system(size: 12.5, weight: .medium)).foregroundStyle(near ? MP.red : MP.ink).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(MP.soft)
                    Capsule().fill(near ? AnyShapeStyle(MP.red) : AnyShapeStyle(MP.ink)).frame(width: max(5, g.size.width * f))
                }
            }
            .frame(height: 5)
        }
    }
}

// MARK: - 套餐卡片底下的“邀请朋友得 $15”

/// 侧边栏套餐卡片最底下一行（侧边栏底下项太多，要紧凑）：分隔线、礼物图标和“邀请朋友得 $15”，点开是邀请卡片
struct InviteLine: View {
    @ObservedObject private var account = Account.shared
    @State private var open = false
    @State private var hover = false

    var body: some View {
        if Features.account, account.signedIn, let r = account.plan?.referral {
            VStack(spacing: 0) {
                Rectangle().fill(MP.line).frame(height: 1)
                Button { open.toggle() } label: {
                    HStack(spacing: 7) {
                        IconView(icon: .gift, size: 15, selected: open, color: MP.ink, weight: 1.4)
                        Text(L.t("referral.sideShort", PlanText.price(r.rewardCents))).font(.system(size: 12.5)).foregroundStyle(MP.ink)
                            .lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(MP.muted)
                            .opacity(hover || open ? 1 : 0)
                    }
                    .padding(.horizontal, 12).frame(height: 32)
                    .background(hover || open ? MP.soft.opacity(0.6) : .clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
                .popover(isPresented: $open, arrowEdge: .trailing) { InviteCard(referral: r) }
            }
        }
    }
}

/// 邀请卡片：链接、复制、已经得到几个月、规则
struct InviteCard: View {
    var referral: Account.Plan.Referral
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                IconView(icon: .gift, size: 24, selected: true, color: MP.ink)
                Text(L.t("referral.cardTitle", PlanText.price(referral.rewardCents))).font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Text(referral.link.replacingOccurrences(of: "https://", with: ""))
                    .font(.system(size: 13, weight: .medium, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(MP.soft.opacity(0.7)))
                Button(copied ? L.t("referral.copied") : L.t("referral.copy")) {
                    Clipboard.copyPlain(referral.link)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
                .buttonStyle(InkButtonStyle(small: true))
            }
            Text(PlanText.referralStatus(referral)).font(.system(size: 12.5, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            Text(L.t("referral.howCredit", PlanText.price(referral.rewardCents))).font(.system(size: 12)).foregroundStyle(MP.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(width: 340)
        .foregroundStyle(MP.ink)
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}

// MARK: - 截图预览

/// --main-preview menu：头像菜单和邀请卡片并排画在面板底色上（弹出框是单独的窗口，离屏截不到）
struct AccountMenuPreview: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared

    var body: some View {
        HStack(alignment: .top, spacing: 36) {
            card(AccountMenu(nav: nav) {})
            if let r = account.plan?.referral { card(InviteCard(referral: r)) }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MP.panel)
        .foregroundStyle(MP.ink)
    }

    private func card<V: View>(_ v: V) -> some View {
        v.background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.card))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MP.line))
            .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
    }
}
