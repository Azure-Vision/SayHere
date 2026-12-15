import AppKit
import SwiftUI

// 套餐的界面：侧边栏的套餐卡片、升级页、账户页里的套餐和推荐（见 Account）。
// 价格写死在这里（$15/月，年付 $12/月即 $144/年，含税、美元），和官网价格页、Stripe 里的价格一致；改价要三处一起改。

/// 套餐的文字（侧边栏、账户页、设置向导共用）
@MainActor
enum PlanText {
    /// 邀请成功了几人、抵扣还剩多少（账户页和邀请卡片）：
    /// “还没有邀请成功的朋友” / “已邀请 2 人。账户里还有 $30 抵扣，会从下一张账单扣” / “已邀请 1 人。得到的 $15 抵扣已经用在账单上”
    static func referralStatus(_ r: Account.Plan.Referral) -> String {
        var parts: [String] = []
        if r.friends > 0 { parts.append(r.friends == 1 ? L.t("referral.friendsOne") : L.t("referral.friends", r.friends)) }
        if r.creditLeftCents > 0 {
            parts.append(L.t("referral.creditLeft", price(r.creditLeftCents)))
        } else if r.creditCents > 0 {
            parts.append(L.t("referral.creditUsed", price(r.creditCents)))
        }
        // 中文、日文句号后面不加空格
        return parts.isEmpty ? L.t("referral.none") : parts.joined(separator: parts.first?.hasSuffix("。") == true ? "" : " ")
    }

    static let monthly = "$15"
    static let yearlyPerMonth = "$12"
    static let yearly = "$144"

    static func name(_ p: Account.Plan) -> String {
        p.isTrial ? L.t("plan.trial") : p.isPro ? L.t("plan.pro") : L.t("plan.free")
    }

    /// 一行：“Pro 试用 · 还剩 3,200 字 · 9 天” / “Pro 试用 · 还剩 12 天”（后台没给字数时）/ “Pro” / “Free”
    static func short(_ p: Account.Plan?) -> String? {
        guard let p else { return nil }
        guard p.isTrial else { return name(p) }
        if let r = remaining(p) { return name(p) + " · " + r }
        let d = p.trialDaysLeft()
        return d == 1 ? L.t("plan.trialLeftOne") : L.t("plan.trialLeft", d)
    }

    /// 试用还剩多少：“还剩 3,200 字 · 9 天”（试用是 14 天或 5,000 字，先到为准）。后台没给字数时为 nil
    static func remaining(_ p: Account.Plan) -> String? {
        guard p.isTrial, let words = p.trialWordsLeft else { return nil }
        let d = p.trialDaysLeft()
        return d == 1 ? L.t("plan.trialRemainingOne", Fmt.number(words)) : L.t("plan.trialRemaining", Fmt.number(words), d)
    }

    /// 试用快到头了，胶囊上那一句，连用完以后会怎样一起说：“Pro 试用还剩 800 字、2 天，之后改用本机转写、不再整理”
    static func nearEnd(_ p: Account.Plan) -> String {
        if let w = p.trialWordsLeft { return L.t("plan.nearEndPill", Fmt.number(w), p.trialDaysLeft()) }
        return L.t("plan.nearEndPillDays", p.trialDaysLeft())
    }

    /// 账户页上的说明：什么时候到期、会不会续费
    static func detail(_ p: Account.Plan) -> String {
        // 扣款失败：上面另有一行红字说明；这里只说宽限期到哪天（后台给的 pro_until 就是宽限期结束）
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
            case nil: return L.t("plan.giftedUntil", date(until))   // 没有订阅的 Pro：手动送的（邀请奖励现在是账单抵扣，不再送时长）
            }
        }
        return L.t("plan.freeDetail")
    }

    static func date(_ d: Date) -> String {
        d.formatted(.dateTime.year().month(.abbreviated).day().locale(Locale(identifier: L.code)))
    }
}

// MARK: - 侧边栏

/// 侧边栏底部的套餐卡片：
/// - 试用：“Pro 试用”、还剩多少（字数和天数）、进度条，下面一个全宽的品牌色“升级到 Pro”；
/// - 免费版：“免费版 · 本机转写”和一句升级后有什么，同样的按钮；
/// - Pro：只一行“Say Here Pro ✓”；
/// - 付款失败、版本太旧、没登录：红点提示（和以前一样）
struct PlanCard: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    @ObservedObject private var model = LocalModel.shared

    var body: some View {
        if Features.account || account.updateRequired {   // “需要更新”和登录无关：功能关着也显示
            if account.updateRequired {
                card(alert: true, title: L.t("plan.updateTitle"), action: L.t("plan.updateAction")) { Updater.shared.checkForUpdates(nil) }
            } else if !account.signedIn {
                card(alert: true, title: L.t("plan.signedOut"), action: L.t("account.signIn")) { Onboarding.shared.showSignIn() }
            } else if let p = account.plan {
                if p.paymentFailed {
                    card(alert: true, title: L.t("plan.paymentFailed"), action: L.t("plan.updatePayment"), busy: account.billingBusy == "portal") {
                        // 打不开客户中心：去账户页，那里显示原因（侧边栏放不下）
                        Task { if await !account.portal(), account.billingError != nil { nav.page = .account } }
                    }
                } else if p.isPro {
                    ProSideRow { nav.page = .account }   // 设置 → 账户（套餐、续费、管理订阅、邀请都在那里）
                } else if p.isTrial {
                    // 侧边栏窄：第一行“Pro 试用”，第二行“还剩 3,200 字 · 9 天”（后台没给字数时第一行就是“Pro 试用 · 还剩 12 天”）
                    let r = PlanText.remaining(p)
                    PitchCard(title: r == nil ? (PlanText.short(p) ?? PlanText.name(p)) : PlanText.name(p), note: r, alert: p.nearTrialEnd(),
                              trial: p) { nav.page = .upgrade }
                } else {
                    let downloading = model.fraction.map { L.t("plan.downloadingModel", "\(Int(($0 * 100).rounded(.down)))%") }
                    // “免费版 · 本机转写”：一直看得到现在是哪种转写，再说一句升级后有什么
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

/// 试用 / 免费版的卡片：套餐、一句说明、（试用）进度条、全宽的“✦ 升级到 Pro”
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
            InviteLine()   // 邀请朋友得 $15：并在套餐卡片底下（侧边栏底部少一行）
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MP.line))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.bottom, 6)
    }
}

/// Pro：一张小卡片，上面一行“Say Here Pro ✓”（点了去 设置 → 账户），
/// 下面一行“邀请朋友得 $15”。悬停底色加深、右边出一个 ›；按下缩一下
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
        .disabled(busy)   // 正在开客户中心：不再点第二次
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .padding(.bottom, 8)
    }
}

// MARK: - 升级页

/// 套餐对比里一行的记号：有（绿勾）/ 没有（红叉）/ 上限（中性的时钟，比如“单次最长 3 分钟”）。
/// 读屏读“包含”“不包含”，时钟不读（那一行字自己说清楚了）。向导最后一屏（OnboardingPlan）和升级页共用
enum PlanMark {
    case yes, no, limit

    /// 升级页用的叉：浅色时深一点的红（白底上对比度够）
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

/// 升级到 Pro：顶上切换按月 / 按年（年付省 20%），下面免费版和 Pro 两张卡片，Pro 高亮、标“推荐”、大号品牌色按钮；
/// 在浏览器里结账（Stripe），付完回到 App 自动刷新套餐。底部是学生 / 教师优惠和优惠码。价格含税：$15/月，年付合 $12/月（$144/年）。
/// 已经是 Pro：显示当前订阅和“管理订阅”（客户中心）
struct UpgradePage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    @State private var interval = "year"
    @State private var deal: String? = UpgradePage.previewDeal   // 底部展开了哪一个："edu" / "promo"
    /// 截图核对：SAYHERE_PREVIEW_EDU 有值时学生 / 教师认证表单直接展开
    private static let previewDeal = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_EDU"] != nil ? "edu" : nil
    /// 正在开结账页（billingBusy 是 "month" / "year"；已经订阅过、后台回 409 转去客户中心时是 "portal"，也算还在忙）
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
                // Pro 没有单独的套餐页（和账户页重复）：进来就转到 设置 → 账户（比如付款成功、套餐刚变成 Pro）
                EmptyView()
            } else {
                if let p, p.isFree, p.trialEnded != nil {
                    TrialRecap(plan: p).padding(.bottom, 26)   // 试用期间你说了多少字、省了多少时间
                }
                HStack(alignment: .top, spacing: 16) {
                    // 免费版也列出 Pro 才有的（红叉），和 Pro 一眼看出差别；
                    // 写功能本身再打叉（不写“没有…”，免得双重否定），时长上限用中性的时钟
                    TierCard(name: L.t("plan.free"), price: "$0", note: L.t("upgrade.freeForever"), highlight: false, tag: nil, lead: nil,
                             features: [(.yes, L.t("upgrade.featLocal")), (.yes, L.t("upgrade.rowShots")),
                                        (.no, L.t("upgrade.featCloud")), (.no, L.t("upgrade.rowCleanup")),
                                        (.limit, L.t("limit.freeRow", RecordingLimit.text(p?.freeLimitSeconds ?? RecordingLimit.defaultFreeSeconds)))]) {
                        StatusPill(text: p?.isTrial == true ? L.t("upgrade.afterTrial") : L.t("upgrade.currentPlan"))
                    }
                    // 学生 / 教师认证过：直接显示折后价（原价划掉），标签换成“学生 5 折”；结账时后台自动用优惠券
                    let pct = PlanText.eduPercent(p?.discount)
                    let year = interval == "year"
                    TierCard(name: L.t("plan.pro"), price: PlanText.price(year ? PlanText.yearlyPerMonthCents : PlanText.monthlyCents, percent: pct),
                             // 学生 / 教师价只给 12 个月：写清楚之后是原价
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
                // 邀请得来的抵扣还没用：付款时第一张账单自动扣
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
                    // 不升级也能接着用：本机转写，不整理（模型没下完的接着下）
                    Button(L.t("upgrade.continueLocal")) {
                        if !Transcriber.modelDownloaded { LocalModel.shared.download() }
                        nav.page = .home
                        account.noteDowngrade()   // 选了不升级：还是明确告诉一次，现在起是本机转写、不整理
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

    /// 底部：学生 / 教师优惠（学校邮箱认证）、优惠码（在付款页填）。
    /// 认证过的只显示“已认证”一行：学生 / 教师优惠和优惠码不能一起用（付款页那时也不显示优惠码框）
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

    /// 标题：试用结束的说清楚是怎么结束的（用完 5,000 字 / 到了 14 天）；别的原因（比如 cloud：云端转写用满了后台计的时长）
    /// 和 DowngradeNotice 一样用通用的说法，不说成“14 天到了”
    private func title(_ p: Account.Plan?) -> String {
        guard let p else { return L.t("upgrade.title") }
        if p.isFree, p.trialEnded == "words" { return L.t("upgrade.endedWords", Fmt.number(p.trialWordsLimit ?? 5000)) }
        if p.isFree, p.trialEnded == "time" { return L.t("upgrade.endedTime") }
        if p.isFree, p.trialEnded != nil { return L.t("downgrade.title") }
        return L.t("upgrade.title")
    }
}

/// 按月 / 按年（按年标“省 20%”）
struct IntervalToggle: View {   // 向导最后一屏也用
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

/// 一张套餐卡片：名字（Pro 带“推荐”）、价格、按钮或状态、包含什么。Pro 那张描边是品牌渐变、底色带一点红
private struct TierCard<Action: View>: View {
    var name: String
    var price: String
    var note: String
    var highlight: Bool
    var tag: String?
    var lead: String?
    var features: [(PlanMark, String)]   // 有（绿勾）/ 没有（红叉，字是灰的）/ 上限（时钟）
    /// 打折前的价格（划掉显示在折后价旁边）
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
                // 有的打绿勾、没有的打红叉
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

/// 免费版卡片上按钮的位置：“当前套餐” / “试用结束后自动转为免费版”（和 Pro 的大按钮一样高，两张卡片对齐）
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

/// 升级页底部的小入口：图标和一行字，点开 / 收起说明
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

/// “管理订阅”：打开客户中心（换月付年付、取消、换卡、发票）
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

// MARK: - 账户页：套餐、推荐

/// 账户页的“套餐”一组：现在的套餐和说明；试用 / Free 给“升级”，有订阅的给“管理订阅”；付款失败时一行红字和“更新付款方式”
struct PlanSection: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    /// 已订阅的在这里就地重新认证学校邮箱（续学生 / 教师价）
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
                // 学生 / 教师优惠：
                // - 订阅上是学生 / 教师价：价格到哪天，提前再认证可续一年；价格已经结束：现在按原价，再认证恢复一年（都在这里就地认证）；
                // - 没订阅、认证有效：一行说明（结账时自动打折）；认证过期（Pro 订阅的不提示）：去升级页重新认证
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

/// 推荐：自己的推荐链接（复制）、已经得到的免费月份；新账户 7 天内可以填朋友的推荐码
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

/// 设置 → 转写：Free 时说明现在是本机转写、不整理（用户选的“云端”不改，付了款就回到云端），给“升级”；模型在下载就显示进度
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
                        // 不把下载库的原始报错（带模型名）显示出来：只说没下好、请重试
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

/// 试用用了多少字：一条细进度条和“已用 1,800 / 5,000 字”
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

/// 试用结束后的升级页顶上：用户自己的数字——试用期间说了多少字、比打字省了多少时间、录了几段。
/// 每块左边一个图标：和侧边栏同一套画法，信号点是红的，放在淡红底的小方块里
private struct TrialRecap: View {
    var plan: Account.Plan
    @ObservedObject private var history = History.shared

    var body: some View {
        let local = localStats
        // 字数以后台为准（它数的就是试用的 Pro 字数）；后台没给时用本机统计
        let words = plan.trialWordsUsed ?? local.words
        HStack(spacing: 12) {
            tile(.words, Fmt.number(words), L.t("upgrade.recapWords"))
            if local.saved >= 60 { tile(.timeSaved, InsightFmt.duration(local.saved), L.t("upgrade.recapSaved")) }
            if local.recordings > 0 { tile(.recordings, Fmt.number(local.recordings), L.t("upgrade.recapRecordings")) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 本机统计里试用期间的录制（试用从结束日往前 14 天算起）：录了几段、说了多少字、比打字省了多少时间（和数据页同一个算法）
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
