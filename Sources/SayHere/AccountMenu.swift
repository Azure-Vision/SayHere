import AppKit
import SwiftUI

// The account entry at the top right of the main window:
// - "✦ Upgrade to Pro": a capsule with the brand-red gradient, shown on trial and Free, not on Pro;
//   glows slightly on hover, with a small red dot in the corner when the trial is nearly over;
// - avatar (the Google avatar, or the initial without one; a small "Pro" badge in the corner on Pro):
//   opens a menu — name, email, plan (plus a progress bar on trial),
//   invite friends (copy link), Account Settings, Manage Subscription / Upgrade to Pro, Sign Out.
// Placed at the top right of the content panel, in the space above the page title (each page's
// title is 52pt from the panel top), on every page; hidden when the feature switch is off.
// The "Invite, Get $15" under the sidebar plan card lives here too (InviteLine); it opens the invite card.

// MARK: - Brand button

/// The brand-colored primary button (upgrade): a signal-red gradient capsule, white text, with ✦; glows slightly on hover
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
                // A very faint highlight on the top half, giving the gradient a bit of gloss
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

// MARK: - Top right

struct TopBar: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared

    var body: some View {
        if Features.account {
            HStack(spacing: 12) {
                if account.signedIn, let p = account.plan {
                    // The upgrade page is itself the place to upgrade, so don't repeat it there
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
            // A background matching the panel: invisible normally; when the page scrolls up,
            // titles and cards pass behind the buttons instead of showing through between them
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

/// The menu the avatar opens
struct AccountMenu: View {
    @ObservedObject var nav: MainNav
    var close: () -> Void
    @ObservedObject private var account = Account.shared

    var body: some View {
        let p = account.plan
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Avatar(user: account.user, size: 40)   // The line below already names the plan, so no Pro badge here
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
                            // Can't open the customer portal: go to the account page, which shows why
                            close(); Task { if await !account.portal(), account.billingError != nil { nav.page = .account } }
                        }
                    } else if !p.isPro {
                        MenuRow(icon: "sparkle", title: L.t("plan.upgradeToPro"), tint: MP.red) { close(); nav.page = .upgrade }
                    }
                }
            }
            .padding(6)
            Divider()
            // While deleting the account: can't sign out (signing out would leave no way to check the deletion's result)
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

/// A row in the menu: icon and text; a light background on hover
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

/// The invite in the menu: "Invite friends / You and your friend each get $15 (about a month of Pro)" and "Copy Link"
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

// MARK: - Trial progress

extension Account.Plan {
    /// How much of the trial is used (0…1): words or days, whichever runs out first (the trial is 14 days or 5,000 words,
    /// whichever comes first; 30 days for those who entered an invite code earlier)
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

    /// How many days this trial has in total: 14; 30 for those who entered a friend's invite code before 2026-11-23 (old trials still running).
    /// The backend doesn't say, so it can only be inferred: more than 14 days left means a 30-day one,
    /// and that end date is remembered so the last 14 days still count as 30 (otherwise the progress bar would suddenly jump back a long way)
    static func trialDays(end: Date, left: Double) -> Double {
        let key = "trial30." + String(Int(end.timeIntervalSince1970))
        if left > 14 {
            if !UserDefaults.standard.bool(forKey: key) { UserDefaults.standard.set(true, forKey: key) }
            return 30
        }
        return UserDefaults.standard.bool(forKey: key) ? 30 : 14
    }
}

/// A progress bar and "Pro trial · 3,200 words · 9 days left" (avatar menu);
/// compact: just the progress bar (the sidebar card writes the text separately)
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

// MARK: - "Invite, Get $15" under the plan card

/// The bottom line of the sidebar plan card (too many items at the bottom of the sidebar, keep it compact):
/// a divider, a gift icon and "Invite, Get $15"; opens the invite card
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

/// The invite card: link, copy, months earned so far, rules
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

// MARK: - Screenshot preview

/// --main-preview menu: the avatar menu and the invite card side by side on the
/// panel background (popovers are separate windows that offscreen capture can't get)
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
