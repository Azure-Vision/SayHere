import AppKit
import SwiftUI

// Plan UI: the sidebar plan card, the upgrade page, and the plan and referrals on the account page (see Account).
// Prices are hard-coded here ($15/month, yearly $12/month i.e. $144/year, tax included, USD),
// matching the website's pricing page and Stripe; a price change has to update all three.

/// Plan text (shared by the sidebar, the account page and onboarding)
@MainActor
enum PlanText {
    /// How many invites succeeded and how much credit is left (account page and invite card):
    /// "No friends have joined through your link yet." / "2 friends joined. You have $30 in credit, taken off your next bill."
    /// / "1 friend joined. Your $15 in credit has gone toward your bills."
    static func referralStatus(_ r: Account.Plan.Referral) -> String {
        var parts: [String] = []
        if r.friends > 0 { parts.append(r.friends == 1 ? L.t("referral.friendsOne") : L.t("referral.friends", r.friends)) }
        if r.creditLeftCents > 0 {
            parts.append(L.t("referral.creditLeft", price(r.creditLeftCents)))
        } else if r.creditCents > 0 {
            parts.append(L.t("referral.creditUsed", price(r.creditCents)))
        }
        // No space after a Chinese or Japanese full stop
        return parts.isEmpty ? L.t("referral.none") : parts.joined(separator: parts.first?.hasSuffix("。") == true ? "" : " ")
    }

    static let monthly = "$15"
    static let yearlyPerMonth = "$12"
    static let yearly = "$144"

    static func name(_ p: Account.Plan) -> String {
        p.isTrial ? L.t("plan.trial") : p.isPro ? L.t("plan.pro") : L.t("plan.free")
    }

    /// One line: "Pro trial · 3,200 words · 9 days left" / "Pro trial · 12 days left" (when the backend gives no word count) / "Pro" / "Free"
    static func short(_ p: Account.Plan?) -> String? {
        guard let p else { return nil }
        guard p.isTrial else { return name(p) }
        if let r = remaining(p) { return name(p) + " · " + r }
        let d = p.trialDaysLeft()
        return d == 1 ? L.t("plan.trialLeftOne") : L.t("plan.trialLeft", d)
    }

    /// What's left of the trial: "3,200 words · 9 days left" (the trial is 14 days or 5,000 words,
    /// whichever comes first). nil when the backend gives no word count
    static func remaining(_ p: Account.Plan) -> String? {
        guard p.isTrial, let words = p.trialWordsLeft else { return nil }
        let d = p.trialDaysLeft()
        return d == 1 ? L.t("plan.trialRemainingOne", Fmt.number(words)) : L.t("plan.trialRemaining", Fmt.number(words), d)
    }

    /// The trial is nearly over: the line on the pill, saying what happens afterwards
    /// too: "Pro trial: 800 words, 2 days left. Then on-device, no cleanup"
    static func nearEnd(_ p: Account.Plan) -> String {
        if let w = p.trialWordsLeft { return L.t("plan.nearEndPill", Fmt.number(w), p.trialDaysLeft()) }
        return L.t("plan.nearEndPillDays", p.trialDaysLeft())
    }

    /// The explanation on the account page: when it ends, whether it renews
    static func detail(_ p: Account.Plan) -> String {
        // Charge failed: a red line above explains it; here just say until when the
        // grace period lasts (the backend's pro_until is the end of the grace period)
        if p.paymentFailed { return p.proUntil.map { L.t("plan.graceUntil", date($0)) } ?? L.t("plan.paymentFailedDetail") }
        if p.isTrial, let end = p.trialEndsAt {
            if let limit = p.trialWordsLimit, limit > 0 { return L.t("plan.trialDetailWords", date(end), Fmt.number(limit)) }
            return L.t("plan.trialDetail", date(end))
        }
        if p.isPro {
            guard let until = p.proUntil else { return L.t("plan.proDetail") }
            switch p.renews {
            case true?: return L.t(p.interval == "year" ? "plan.renewsYearly" : "plan.renewsMonthly", date(until))
            case false?: return L.t("plan.endsOn", date(until))
            case nil: return L.t("plan.giftedUntil", date(until))   // Pro without a subscription: given manually (invite rewards are billing credit now, no longer Pro time)
            }
        }
        return L.t("plan.freeDetail")
    }

    static func date(_ d: Date) -> String {
        d.formatted(.dateTime.year().month(.abbreviated).day().locale(Locale(identifier: L.code)))
    }
}

// MARK: - Sidebar

/// The plan card at the bottom of the sidebar:
/// - trial: "Pro trial", what's left (words and days), a progress bar, and a full-width brand-colored "Upgrade to Pro" below;
/// - Free: "Free · On-device" and one sentence on what upgrading brings, with the same button;
/// - Pro: a single line "Say Here Pro ✓";
/// - payment failed, version too old, signed out: a red-dot note (as before)
struct PlanCard: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    @ObservedObject private var model = LocalModel.shared

    var body: some View {
        if Features.account || account.updateRequired {   // "Update required" has nothing to do with sign-in: shown even with the feature off
            if account.updateRequired {
                card(alert: true, title: L.t("plan.updateTitle"), action: L.t("plan.updateAction")) { Updater.shared.checkForUpdates(nil) }
            } else if !account.signedIn {
                card(alert: true, title: L.t("plan.signedOut"), action: L.t("account.signIn")) { Onboarding.shared.showSignIn() }
            } else if let p = account.plan {
                if p.paymentFailed {
                    card(alert: true, title: L.t("plan.paymentFailed"), action: L.t("plan.updatePayment"), busy: account.billingBusy == "portal") {
                        // Can't open the customer portal: go to the account page, which shows why (no room in the sidebar)
                        Task { if await !account.portal(), account.billingError != nil { nav.page = .account } }
                    }
                } else if p.isPro {
                    ProSideRow { nav.page = .account }   // Settings → Account (plan, renewal, manage subscription and invites are all there)
                } else if p.isTrial {
                    // The sidebar is narrow: line one "Pro trial", line two "3,200 words · 9 days left"
                    // (when the backend gives no word count, line one is just "Pro trial · 12 days left")
                    let r = PlanText.remaining(p)
                    PitchCard(title: r == nil ? (PlanText.short(p) ?? PlanText.name(p)) : PlanText.name(p), note: r, alert: p.nearTrialEnd(),
                              trial: p) { nav.page = .upgrade }
                } else {
                    let downloading = model.fraction.map { L.t("plan.downloadingModel", "\(Int(($0 * 100).rounded(.down)))%") }
                    // "Free · On-device": always shows which transcription is in use, plus a sentence on what upgrading brings
                    PitchCard(title: L.t("plan.freeLocal"), note: L.t("plan.freePitch"), extra: downloading) { nav.page = .upgrade }
                }
            }
        }
    }

    private func card(alert: Bool, title: String, action: String?, note: String? = nil, busy: Bool = false,
                      tap: @escaping () -> Void) -> some View {
        SideCard(alert: alert, title: title, action: action, note: note, busy: busy, tap: tap)
    }
}

/// The trial / Free card: plan, one sentence, (trial) progress bar, and a full-width "✦ Upgrade to Pro"
private struct PitchCard: View {
    var title: String
    var note: String?
    var alert = false
    var trial: Account.Plan? = nil
    var extra: String? = nil
    var upgrade: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    if let note {
                        Text(note).font(.system(size: 11.5)).foregroundStyle(alert ? MP.red : MP.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let extra { Text(extra).font(.system(size: 11)).foregroundStyle(MP.muted) }
                }
                if let trial { TrialBar(plan: trial, compact: true).padding(.vertical, 1) }
                Button(L.t("plan.upgradeToPro"), action: upgrade).buttonStyle(BrandButtonStyle(size: .regular, fullWidth: true))
            }
            .padding(12)
            InviteLine()   // Invite, Get $15: merged into the bottom of the plan card (one fewer line at the bottom of the sidebar)
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MP.line))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.bottom, 6)
    }
}

/// Pro: a small card, the top line "Say Here Pro ✓" (goes to Settings → Account),
/// the line below "Invite, Get $15". On hover the background darkens and a › appears on the right; shrinks a little when pressed
private struct ProSideRow: View {
    var tap: () -> Void
    @State private var hover = false

    var body: some View {
        VStack(spacing: 0) {
            Button(action: tap) {
                HStack(spacing: 7) {
                    Text(L.t("plan.proLong")).font(.system(size: 13, weight: .semibold)).foregroundStyle(MP.ink)
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 13)).foregroundStyle(MP.brand)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MP.muted)
                        .opacity(hover ? 1 : 0)
                }
                .padding(.horizontal, 12).frame(height: 36)
                .background(hover ? MP.soft.opacity(0.6) : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
            .help(L.t("plan.viewPlan"))
            InviteLine()
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MP.line))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.bottom, 6)
    }
}

private struct SideCard: View {
    var alert: Bool
    var title: String
    var action: String?
    var note: String?
    var busy: Bool
    var tap: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: tap) {
            HStack(spacing: 10) {
                Group {
                    if busy { ProgressView().controlSize(.small).scaleEffect(0.8) } else { Circle().fill(alert ? MP.red : MP.ink).frame(width: 7, height: 7) }
                }
                .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(MP.ink)
                    if let note { Text(note).font(.system(size: 11.5)).foregroundStyle(MP.muted) }
                    if let action { Text(action).font(.system(size: 12, weight: .medium)).foregroundStyle(MP.red) }
                }
                .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover ? MP.hover : MP.card))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(MP.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .disabled(busy)   // Opening the customer portal: no second click
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .padding(.bottom, 8)
    }
}

// MARK: - Upgrade page

/// The mark on a row of the plan comparison: included (green check) / not included
/// (red cross) / limit (a neutral clock, e.g. "Up to 3 minutes per recording").
/// Screen readers say "Included" / "Not included"; the clock isn't read (the row's text says it all).
/// Shared by onboarding's last screen (OnboardingPlan) and the upgrade page
enum PlanMark {
    case yes, no, limit

    /// The cross on the upgrade page: a deeper red in light mode (enough contrast on white)
    static let crossColor = MP.dyn(0xCC3326, 0xFF6B5E)

    @ViewBuilder func icon(size: CGFloat, check: Color, cross: Color, muted: Color) -> some View {
        switch self {
        case .yes:
            Image(systemName: "checkmark").font(.system(size: size, weight: .bold)).foregroundStyle(check)
                .accessibilityLabel(L.t("plan.a11yIncluded"))
        case .no:
            Image(systemName: "xmark").font(.system(size: size, weight: .bold)).foregroundStyle(cross)
                .accessibilityLabel(L.t("plan.a11yNotIncluded"))
        case .limit:
            Image(systemName: "clock").font(.system(size: size, weight: .semibold)).foregroundStyle(muted)
                .accessibilityHidden(true)
        }
    }
}

/// Upgrade to Pro: a monthly / yearly toggle on top (yearly saves 20%), then Free and Pro cards below,
/// Pro highlighted, tagged "Recommended", with a large brand-colored button;
/// checkout in the browser (Stripe), and the plan refreshes automatically on returning to the app. At the bottom,
/// the student / educator discount and promo codes. Prices include tax: $15/month, yearly $12/month ($144/year).
/// Already Pro: shows the current subscription and "Manage Subscription" (customer portal)
struct UpgradePage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    @State private var interval = "year"
    @State private var deal: String? = UpgradePage.previewDeal   // Which one is expanded at the bottom: "edu" / "promo"
    /// Screenshot check: with SAYHERE_PREVIEW_EDU set, the student / educator verification form opens expanded
    private static let previewDeal = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_EDU"] != nil ? "edu" : nil
    /// Opening the checkout page (billingBusy is "month" / "year"; "portal" when already subscribed
    /// and the backend's 409 sends it to the customer portal, which still counts as busy)
    private var checkingOut: Bool { account.billingBusy != nil }

    var body: some View {
        let p = account.plan
        let pro = p?.isPro == true
        PageScroll(title: title(p), subtitle: subtitle(p), maxWidth: 820) {
            if !pro { IntervalToggle(interval: $interval) }
        } content: {
            if account.confirmingPayment {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L.t("upgrade.confirming")).font(.system(size: 13)).foregroundStyle(MP.muted)
                }
                .padding(.bottom, 20)
            }
            if p?.isPro == true {
                // Pro has no separate plan page (it would duplicate the account page):
                // go straight to Settings → Account (e.g. after payment succeeds, when the plan has just become Pro)
                EmptyView()
            } else {
                if let p, p.isFree, p.trialEnded != nil {
                    TrialRecap(plan: p).padding(.bottom, 26)   // How many words you said during the trial and how much time it saved
                }
                HStack(alignment: .top, spacing: 16) {
                    // Free also lists what only Pro has (red crosses), so the difference from Pro is obvious at a glance;
                    // write the feature itself and cross it out (not "No …", to avoid a double negative); duration limits get a neutral clock
                    TierCard(name: L.t("plan.free"), price: "$0", note: L.t("upgrade.freeForever"), highlight: false, tag: nil, lead: nil,
                             features: [(.yes, L.t("upgrade.featLocal")), (.yes, L.t("upgrade.rowShots")),
                                        (.no, L.t("upgrade.featCloud")), (.no, L.t("upgrade.rowCleanup")),
                                        (.limit, L.t("limit.freeRow", RecordingLimit.text(p?.freeLimitSeconds ?? RecordingLimit.defaultFreeSeconds)))]) {
                        StatusPill(text: p?.isTrial == true ? L.t("upgrade.afterTrial") : L.t("upgrade.currentPlan"))
                    }
                    // Student / educator verified: show the discounted price directly (regular price struck through),
                    // with the tag changed to "Student 50% Off"; the backend applies the coupon at checkout
                    let pct = PlanText.eduPercent(p?.discount)
                    let year = interval == "year"
                    TierCard(name: L.t("plan.pro"), price: PlanText.price(year ? PlanText.yearlyPerMonthCents : PlanText.monthlyCents, percent: pct),
                             // The student / educator price lasts only 12 months: say clearly that it's the regular price after that
                             note: pct == nil
                                ? (year ? L.t("upgrade.billedYearly", PlanText.price(PlanText.yearlyCents)) : L.t("upgrade.billedMonthly"))
                                : (year ? L.t("edu.billedYearly", PlanText.price(PlanText.yearlyCents, percent: pct), PlanText.price(PlanText.yearlyCents))
                                        : L.t("edu.billedMonthly", PlanText.price(PlanText.monthlyCents))),
                             highlight: true, tag: PlanText.eduTag(p?.discount) ?? L.t("upgrade.recommended"), lead: L.t("upgrade.everythingFree"),
                             features: [(.yes, L.t("upgrade.featCloud")), (.yes, L.t("upgrade.rowCleanup")), (.yes, L.t("upgrade.featDictionary")),
                                        (.yes, L.t("limit.proRow", RecordingLimit.text(p.map(RecordingLimit.proSeconds) ?? RecordingLimit.defaultProSeconds))),
                                        (.yes, L.t("upgrade.featEverywhere"))],
                             was: pct == nil ? nil : (year ? PlanText.yearlyPerMonth : PlanText.monthly)) {
                        Button { Task { await account.checkout(interval) } } label: {
                            if checkingOut { ProgressView().controlSize(.small).tint(.white) } else { Text(L.t("plan.upgradeToPro")) }
                        }
                        .buttonStyle(BrandButtonStyle(size: .large, fullWidth: true, sparkle: !checkingOut))
                        .disabled(account.billingBusy != nil)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Text(L.t("upgrade.fineprint")).font(.system(size: 12)).foregroundStyle(MP.muted)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 14).padding(.leading, 2)
                // Invite credit not used yet: taken off the first bill automatically at payment
                if let left = p?.referral?.creditLeftCents, left > 0 {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        IconView(icon: .gift, size: 14, selected: true, color: MP.red).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                        Text(L.t("upgrade.creditNote", PlanText.price(left))).font(.system(size: 12.5, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 8).padding(.leading, 2)
                }
                if let e = account.billingError {
                    Text(e).font(.system(size: 12.5)).foregroundStyle(MP.red).padding(.top, 8)
                }
                if let p, p.isFree {
                    // Can keep using it without upgrading: on-device transcription, no cleanup (a model that hasn't finished downloading keeps downloading)
                    Button(L.t("upgrade.continueLocal")) {
                        if !Transcriber.modelDownloaded { LocalModel.shared.download() }
                        nav.page = .home
                        account.noteDowngrade()   // Chose not to upgrade: still say clearly once that from now on it's on-device transcription, no cleanup
                    }
                    .buttonStyle(SoftButtonStyle()).padding(.top, 14)
                }
                deals.padding(.top, 26)
            }
        }
        .onAppear {
            account.refresh(force: true)
            if let d = nav.openDeal { deal = d; nav.openDeal = nil }
            if account.plan?.isPro == true { nav.page = .account }
        }
        .onChange(of: account.plan?.isPro) { _, pro in if pro == true { nav.page = .account } }
    }

    /// Bottom: student / educator discount (school email verification), promo code (entered on the payment page).
    /// Verified accounts only see the "verified" line: the student / educator discount and promo
    /// codes can't be combined (the payment page then doesn't show the promo code box either)
    @ViewBuilder private var deals: some View {
        if let p = account.plan, p.eduDiscount {
            EduVerifiedLine(plan: p)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 22) {
                    DealLink(icon: "graduationcap", title: L.t(account.plan?.eduExpired == true ? "edu.expiredTitle" : "upgrade.edu"),
                             open: deal == "edu") { toggle("edu") }
                    DealLink(icon: "tag", title: L.t("upgrade.promo"), open: deal == "promo") { toggle("promo") }
                    Spacer(minLength: 0)
                }
                dealDetail
            }
        }
    }

    @ViewBuilder private var dealDetail: some View {
        if deal == "edu" {
            EduVerifyForm(previousEmail: account.plan?.eduExpired == true ? account.plan?.edu?.email : nil)
        } else if deal == "promo" {
            HStack(spacing: 10) {
                Text(L.t("upgrade.promoDetail")).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                Button(L.t("upgrade.checkout")) { Task { await account.checkout(interval) } }
                    .buttonStyle(SoftButtonStyle()).disabled(account.billingBusy != nil)
            }
        }
    }

    private func toggle(_ d: String) {
        withAnimation(.easeOut(duration: 0.15)) { deal = deal == d ? nil : d }
    }

    private func subtitle(_ p: Account.Plan?) -> String {
        guard let p else { return L.t("upgrade.sub") }
        if p.isTrial {
            if let r = PlanText.remaining(p) { return L.t("upgrade.subTrialWords", r) }
            let d = p.trialDaysLeft()
            return d == 1 ? L.t("upgrade.subTrialOne") : L.t("upgrade.subTrial", d)
        }
        if p.isFree { return p.trialEnded != nil ? L.t("upgrade.subEnded") : L.t("upgrade.subFree") }
        return L.t("upgrade.sub")
    }

    /// Title: if the trial ended, say how (5,000 words used / 14 days up); for other reasons (e.g.
    /// cloud: the cloud transcription time the backend counts was used up)
    /// use the general wording, as DowngradeNotice does, not "14 days are up"
    private func title(_ p: Account.Plan?) -> String {
        guard let p else { return L.t("upgrade.title") }
        if p.isFree, p.trialEnded == "words" { return L.t("upgrade.endedWords", Fmt.number(p.trialWordsLimit ?? 5000)) }
        if p.isFree, p.trialEnded == "time" { return L.t("upgrade.endedTime") }
        if p.isFree, p.trialEnded != nil { return L.t("downgrade.title") }
        return L.t("upgrade.title")
    }
}

/// Monthly / yearly (yearly tagged "Save 20%")
struct IntervalToggle: View {   // Also used by onboarding's last screen
    @Binding var interval: String

    var body: some View {
        HStack(spacing: 2) {
            segment("month", L.t("upgrade.monthly"), badge: nil)
            segment("year", L.t("upgrade.yearly"), badge: L.t("upgrade.save"))
        }
        .padding(3)
        .background(Capsule().fill(MP.soft))
        .fixedSize()
    }

    private func segment(_ value: String, _ title: String, badge: String?) -> some View {
        let on = interval == value
        return Button { withAnimation(.easeOut(duration: 0.15)) { interval = value } } label: {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 13, weight: on ? .semibold : .medium))
                if let badge {
                    Text(badge).font(.system(size: 10.5, weight: .bold)).foregroundStyle(MP.red)
                        .padding(.horizontal, 6).frame(height: 17).background(Capsule().fill(MP.red.opacity(0.12)))
                }
            }
            .padding(.horizontal, 14).frame(height: 30)
            .foregroundStyle(on ? MP.ink : MP.muted)
            .background(Capsule().fill(on ? MP.card : .clear).shadow(color: .black.opacity(on ? 0.08 : 0), radius: 2, y: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// One plan card: name (Pro with "Recommended"), price, button or status,
/// what's included. Pro's card has a brand-gradient outline and a slightly red background
private struct TierCard<Action: View>: View {
    var name: String
    var price: String
    var note: String
    var highlight: Bool
    var tag: String?
    var lead: String?
    var features: [(PlanMark, String)]   // Included (green check) / not included (red cross, gray text) / limit (clock)
    /// The price before the discount (struck through next to the discounted price)
    var was: String? = nil
    @ViewBuilder var action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(name).font(.system(size: 16, weight: .semibold))
                Spacer(minLength: 0)
                if let tag {
                    Text(tag).font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 9).frame(height: 21).background(Capsule().fill(MP.brand))
                }
            }
            .frame(height: 22)
            .padding(.bottom, 12)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(price).font(.system(size: 36, weight: .semibold)).kerning(-1).contentTransition(.numericText())
                Text(L.t("upgrade.perMonth")).font(.system(size: 13.5)).foregroundStyle(MP.muted)
                if let was {
                    Text(was).font(.system(size: 16, weight: .medium)).strikethrough().foregroundStyle(MP.faint).padding(.leading, 4)
                }
            }
            Text(note).font(.system(size: 12)).foregroundStyle(MP.muted).padding(.top, 3)
            action.padding(.top, 18).padding(.bottom, 20)
            Rectangle().fill(MP.line).frame(height: 1).padding(.bottom, 16)
            if let lead {
                Text(lead).font(.system(size: 12.5, weight: .medium)).foregroundStyle(MP.muted).padding(.bottom, 11)
            }
            VStack(alignment: .leading, spacing: 11) {
                // Included gets a green check, not included a red cross
                ForEach(features.indices, id: \.self) { i in
                    let (mark, f) = features[i]
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        mark.icon(size: 11, check: MP.green, cross: PlanMark.crossColor, muted: MP.muted).frame(width: 13)
                        Text(f).font(.system(size: 13.5)).foregroundStyle(mark == .no ? MP.muted : MP.ink).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(MP.card))
        .overlay {
            if highlight {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(MP.red.opacity(0.035))
                    .allowsHitTesting(false)
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(MP.brand, lineWidth: 1.5)
            } else {
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(MP.line, lineWidth: 1)
            }
        }
        .shadow(color: MP.red.opacity(highlight ? 0.12 : 0), radius: 18, y: 8)
    }
}

/// Where the Free card's button would be: "Current Plan" / "Your plan after the trial" (as tall as Pro's big button, so the two cards line up)
private struct StatusPill: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 13.5, weight: .medium)).foregroundStyle(MP.muted)
            .lineLimit(1).minimumScaleFactor(0.75)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(Capsule().fill(MP.soft.opacity(0.7)))
    }
}

/// The small entry points at the bottom of the upgrade page: icon and one line of text; click to show / hide the explanation
private struct DealLink: View {
    var icon: String
    var title: String
    var open: Bool
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12.5, weight: .medium))
                Text(title).font(.system(size: 13, weight: .medium))
                Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 9.5, weight: .bold)).foregroundStyle(MP.faint)
            }
            .foregroundStyle(hover || open ? MP.ink : MP.muted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in hover = h }
    }
}

/// "Manage Subscription": opens the customer portal (switch monthly / yearly, cancel, change card, invoices)
struct ManageButton: View {
    @ObservedObject private var account = Account.shared
    var body: some View {
        HStack(spacing: 8) {
            if account.billingBusy == "portal" { ProgressView().controlSize(.small) }
            Button(L.t("plan.manage")) { Task { await account.portal() } }
                .buttonStyle(SoftButtonStyle())
                .disabled(account.billingBusy != nil)
        }
    }
}

// MARK: - Account page: plan, referrals

/// The "Plan" group on the account page: current plan and explanation; trial / Free get "Upgrade",
/// subscribers get "Manage Subscription"; on payment failure, a red line and "Update Payment Method"
struct PlanSection: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    /// Subscribers verify the school email again right here (to renew the student / educator price)
    @State private var eduForm = false

    var body: some View {
        if let p = account.plan {
            SettingsGroup(title: L.t("plan.title")) {
                if p.paymentFailed {
                    SettingRow(title: L.t("plan.paymentFailed"), detail: L.t("plan.paymentFailedDetail")) {
                        Button(L.t("plan.updatePayment")) { Task { await account.portal() } }
                            .buttonStyle(InkButtonStyle(small: true)).disabled(account.billingBusy != nil)
                    }
                }
                SettingRow(title: PlanText.short(p) ?? PlanText.name(p), detail: PlanText.detail(p), divider: false) {
                    if p.subscribed {
                        ManageButton()
                    } else if !p.isPro {
                        Button(L.t("plan.upgradeToPro")) { nav.page = .upgrade }.buttonStyle(BrandButtonStyle(size: .small))
                    }
                }
                if p.isTrial, let limit = p.trialWordsLimit, limit > 0 {
                    TrialMeter(used: p.trialWordsUsed ?? 0, limit: limit).padding(.horizontal, 20).padding(.bottom, 18).padding(.top, -6)
                }
                // Student / educator discount:
                // - the subscription has the student / educator price: until when, and verifying again early renews it for a year;
                //   price ended: now at the regular price, and verifying again restores it for a year (both verified in place here);
                // - no subscription, verification valid: a line of explanation (discounted automatically at checkout);
                //   verification expired (not shown to Pro subscribers): go to the upgrade page to verify again
                if let edu = p.edu, let priceUntil = edu.priceUntil {
                    Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20)
                    let active = p.eduPriceActive()
                    SettingRow(title: L.t(p.discount == "educator" ? "edu.priceRowEducator" : "edu.priceRowStudent"),
                               detail: L.t(active ? "edu.priceUntil" : "edu.priceEnded", PlanText.date(priceUntil)), divider: false) {
                        if !eduForm {
                            Button(L.t("edu.reverify")) { withAnimation(.easeOut(duration: 0.15)) { eduForm = true } }.buttonStyle(SoftButtonStyle())
                        }
                    }
                } else if p.eduDiscount, let edu = p.edu {
                    Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20)
                    SettingRow(title: L.t(p.discount == "educator" ? "edu.rowEducator" : "edu.rowStudent"),
                               detail: L.t("edu.rowDetail", edu.email, edu.until.map(PlanText.date) ?? "-"), divider: false) { EmptyView() }
                } else if p.eduExpired, !p.isPro, let edu = p.edu {
                    Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 20)
                    SettingRow(title: L.t("edu.expiredTitle"), detail: L.t("edu.introExpired", edu.email), divider: false) {
                        Button(L.t("edu.reverify")) { nav.openDeal = "edu"; nav.page = .upgrade }.buttonStyle(SoftButtonStyle())
                    }
                }
            }
            if eduForm, let edu = p.edu {
                EduVerifyForm(previousEmail: edu.email, renewUntil: edu.priceUntil) {
                    withAnimation(.easeOut(duration: 0.15)) { eduForm = false }
                }
                .padding(.top, -14).padding(.bottom, 26)
            }
            if let e = account.billingError {
                Text(e).font(.system(size: 12.5)).foregroundStyle(MP.red).padding(.horizontal, 4).padding(.top, -20).padding(.bottom, 20)
            }
        }
    }
}

/// Referrals: your own referral link (copy) and the free months earned so far; new accounts can enter a friend's referral code within 7 days
struct ReferralSection: View {
    @ObservedObject private var account = Account.shared
    @State private var copied = false
    @State private var code = ""
    @State private var claiming = false
    @State private var claimError: String?
    @State private var claimed = false
    @FocusState private var focused: Bool

    var body: some View {
        if let r = account.plan?.referral {
            SettingsGroup(title: L.t("referral.title"), footer: L.t("referral.howCredit", PlanText.price(r.rewardCents))) {
                SettingRow(title: r.link.replacingOccurrences(of: "https://", with: ""), detail: PlanText.referralStatus(r),
                           divider: account.canClaimReferral || claimed || claimError != nil) {
                    Button(copied ? L.t("referral.copied") : L.t("referral.copy")) { copy(r.link) }.buttonStyle(SoftButtonStyle())
                }
                if claimed {
                    SettingRow(title: L.t("referral.claimed"), detail: L.t("referral.claimedCredit", PlanText.price(r.rewardCents)), divider: false) { EmptyView() }
                } else if account.canClaimReferral || claimError != nil {
                    SettingRow(title: L.t("referral.enter"), detail: claimError ?? L.t("referral.enterCredit", PlanText.price(r.rewardCents)), divider: false) {
                        HStack(spacing: 8) {
                            TextField(L.t("referral.placeholder"), text: $code)
                                .textFieldStyle(.roundedBorder).frame(width: 130).focused($focused)
                                .onSubmit { claim() }
                            Button(L.t("referral.apply")) { claim() }
                                .buttonStyle(InkButtonStyle(small: true))
                                .disabled(claiming || code.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
            }
        }
    }

    private func copy(_ link: String) {
        Clipboard.copyPlain(link)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    private func claim() {
        guard !claiming else { return }
        claiming = true
        claimError = nil
        Task {
            let e = await account.claimReferral(code)
            claiming = false
            if let e { claimError = e } else { claimed = true; code = "" }
        }
    }
}

/// Settings → Transcription: on Free, explains that transcription is now on-device without cleanup (the user's choice
/// of "Cloud" stays; it's back to the cloud after paying), with "Upgrade"; shows progress while the model downloads
struct FreeNotice: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    @ObservedObject private var model = LocalModel.shared

    var body: some View {
        if Features.account, account.signedIn, account.cloudDenied || account.plan?.cloud == false {
            HStack(alignment: .center, spacing: 12) {
                Circle().fill(MP.red).frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L.t("plan.freeNotice")).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    if let f = model.fraction {
                        Text(L.t("plan.downloadingModel", "\(Int((f * 100).rounded(.down)))%")).font(.system(size: 12)).foregroundStyle(MP.muted)
                    } else if model.failure != nil, !Transcriber.modelDownloaded {
                        // Don't show the download library's raw error (it includes the model name): just say it didn't finish and to try again
                        Text(L.t("plan.downloadFailedRetry")).font(.system(size: 12)).foregroundStyle(MP.red).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if model.failure != nil, model.fraction == nil, !Transcriber.modelDownloaded {
                    Button(L.t("plan.retry")) { LocalModel.shared.download() }.buttonStyle(SoftButtonStyle())
                }
                Button(L.t("plan.upgradeToPro")) { nav.page = .upgrade }.buttonStyle(BrandButtonStyle(size: .small))
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.soft.opacity(0.7)))
            .padding(.bottom, 22)
        }
    }
}

/// How many trial words are used: a thin progress bar and "1,800 of 5,000 words used"
private struct TrialMeter: View {
    var used: Int
    var limit: Int
    var body: some View {
        let f = min(1, Double(used) / Double(max(1, limit)))
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(MP.soft)
                    Capsule().fill(f >= 0.8 ? MP.red : MP.ink).frame(width: max(4, g.size.width * f))
                }
            }
            .frame(height: 5)
            Text(L.t("plan.wordsUsed", Fmt.number(min(used, limit)), Fmt.number(limit))).font(.system(size: 11.5)).foregroundStyle(MP.muted)
        }
    }
}

/// At the top of the upgrade page after the trial ends: the user's own numbers
/// — words said during the trial, time saved versus typing, number of recordings.
/// Each block has an icon on the left: drawn the same way as the sidebar's, with a red signal dot, in a small square on a light red background
private struct TrialRecap: View {
    var plan: Account.Plan
    @ObservedObject private var history = History.shared

    var body: some View {
        let local = localStats
        // The word count per the backend (what it counts is exactly the trial's Pro words); local stats when the backend gives none
        let words = plan.trialWordsUsed ?? local.words
        HStack(spacing: 12) {
            tile(.words, Fmt.number(words), L.t("upgrade.recapWords"))
            if local.saved >= 60 { tile(.timeSaved, InsightFmt.duration(local.saved), L.t("upgrade.recapSaved")) }
            if local.recordings > 0 { tile(.recordings, Fmt.number(local.recordings), L.t("upgrade.recapRecordings")) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Recordings during the trial in local stats (the trial counted back 14 days from its end date):
    /// number of recordings, words said, time saved versus typing (the same calculation as the Insights page)
    private var localStats: (words: Int, saved: Double, recordings: Int) {
        let end = min(plan.trialEndsAt ?? Date(), Date())
        let start = (plan.trialEndsAt ?? Date()).addingTimeInterval(-14 * 86_400)
        var words = 0, typing = 0.0, talk = 0.0, n = 0
        for u in history.usage where u.date >= start && u.date <= end {
            n += 1
            words += u.words
            if u.words > 0, u.duration > 0 { typing += u.typingSeconds; talk += u.duration }
        }
        return (words, max(0, typing - talk), n)
    }

    private func tile(_ icon: Icon, _ value: String, _ label: String) -> some View {
        HStack(alignment: .center, spacing: 14) {
            IconView(icon: icon, size: 22, selected: true, color: MP.ink, weight: 1.5)
                .frame(width: 42, height: 42)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(MP.red.opacity(0.08)))
            VStack(alignment: .leading, spacing: 3) {
                Text(value).font(.system(size: 24, weight: .semibold).monospacedDigit()).kerning(-0.5).lineLimit(1).minimumScaleFactor(0.7)
                Text(label).font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
    }
}
