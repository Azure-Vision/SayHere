import SwiftUI

// 设置向导最后一屏：
// - 顶上：你现在在用 Pro 试用（14 天或 5,000 字，先到为准，不用绑卡），试用结束后自动转为免费版，功能都在，只是慢一些、没那么准；
// - 两张卡片对比：免费版（本机转写，边说边指和截图都有，没有 AI 整理）/ Pro（云端边说边转、AI 整理、录得更长）；
// - Pro 卡片底下：按月 / 按年（省 20%）、价格、“现在升级”（打开结账页）；右下角主按钮“开始使用”（接着试用）。
// 配色：
// Pro 卡片淡红底、红色描边、名字和标签是信号红；有的打绿勾，免费版没有的是红叉，一眼看出差别。
// 还是不用品牌红渐变和实心红按钮（用户觉得向导里亮红按钮太跳）：“现在升级”是红色描边。
// 只在 Pro 试用中显示（OnboardingModel.planStepApplies）；已付费、后台没开收费的，“试一次”之后直接完成。

extension OnboardingModel {
    /// 最后一屏要不要出现：登录功能开着、后台给了套餐、现在是 Pro 试用
    static var planStepApplies: Bool {
        Features.account && Account.shared.plan?.isTrial == true
    }
}

struct OnboardingPlanView: View {
    @ObservedObject private var account = Account.shared
    @State private var interval = "year"

    var body: some View {
        let p = account.plan
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                // 按月 / 按年放在标题右边（整页的选择；放进 Pro 卡片会把价格挤成两行）
                HStack(alignment: .center, spacing: 12) {
                    Text(p?.isTrial == true ? L.t("onb.plan.title") : L.t("onb.plan.titleOther"))
                        .font(.system(size: 24, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    IntervalToggle(interval: $interval)
                }
                if let p, p.isTrial {
                    let first = L.t("onb.plan.trialLine", 14, Fmt.number(p.trialWordsLimit ?? 5000))
                    Text(first + (first.hasSuffix("。") ? "" : " ") + L.t("onb.plan.after"))   // 中文、日文句号后面不加空格
                        .font(.system(size: 13.5)).foregroundStyle(Palette.muted).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(L.t("onb.plan.after")).font(.system(size: 14)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 16)
            HStack(alignment: .top, spacing: 16) {
                // 两边列同样的功能：免费版没有的打叉（不写成“没有 AI 整理”再打叉，双重否定）；时长上限用中性的时钟
                card(name: L.t("onb.plan.free"), tag: L.t("onb.plan.freeTag"), strong: false, rows: [
                    (.yes, L.t("onb.plan.point")), (.yes, L.t("onb.plan.local")),
                    (.no, L.t("onb.plan.cloud")), (.no, L.t("onb.plan.cleanup")),
                    (.limit, L.t("limit.freeRow", RecordingLimit.text(p?.freeLimitSeconds ?? RecordingLimit.defaultFreeSeconds))),
                ]) { freePrice }
                card(name: L.t("plan.pro"), tag: p?.isTrial == true ? L.t("onb.plan.proTag") : nil, strong: true, rows: [
                    (.yes, L.t("onb.plan.point")), (.yes, L.t("onb.plan.cloud")),
                    (.yes, L.t("onb.plan.cleanup")),
                    (.yes, L.t("limit.proRow", RecordingLimit.text(p.map(RecordingLimit.proSeconds) ?? RecordingLimit.defaultProSeconds))),
                ]) { upgrade(p) }
            }
            .fixedSize(horizontal: false, vertical: true)
            if let e = account.billingError {
                Text(e).font(.system(size: 12.5)).foregroundStyle(Palette.red).padding(.top, 10)
            }
        }
        .foregroundStyle(Palette.ink)
    }

    /// 一张卡片：名字、右上角小标签、一列有（绿勾）/ 没有（红叉）；strong：Pro（淡红底、红色描边、名字和标签是红的）
    private func card<Extra: View>(name: String, tag: String?, strong: Bool, rows: [(PlanMark, String)],
                                   @ViewBuilder extra: () -> Extra) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    if strong { Image(systemName: "sparkles").font(.system(size: 13, weight: .semibold)) }
                    Text(name).font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(strong ? Palette.red : Palette.ink)
                Spacer(minLength: 0)
                if let tag {
                    Text(tag).font(.system(size: 11.5, weight: strong ? .semibold : .medium))
                        .foregroundStyle(strong ? Palette.red : Palette.muted)
                        .padding(.horizontal, 8).frame(height: 20)
                        .background(Capsule().fill(strong ? Palette.red.opacity(0.12) : Palette.soft))
                }
            }
            .padding(.bottom, 12)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(rows.indices, id: \.self) { i in
                    let (mark, text) = rows[i]
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        mark.icon(size: 10.5, check: Palette.check, cross: Palette.cross, muted: Palette.muted).frame(width: 12)
                        Text(text).font(.system(size: 12.5)).foregroundStyle(mark == .no ? Palette.muted : Palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Spacer(minLength: 0)
            extra()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ZStack {
            shape.fill(Palette.surface)
            if strong { shape.fill(Palette.red.opacity(0.05)) }   // 白底上叠一层很淡的红
        })
        .overlay(shape.strokeBorder(strong ? Palette.red.opacity(0.6) : Palette.line, lineWidth: strong ? 1.5 : 1))
        .shadow(color: Palette.red.opacity(strong ? 0.1 : 0), radius: 14, y: 6)
    }

    /// 免费版卡片底下：$0 / 月、一直免费（和 Pro 那边的价格对齐）
    private var freePrice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(Palette.line).frame(height: 1).padding(.top, 14)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("$0").font(.system(size: 20, weight: .semibold))
                    Text(L.t("upgrade.perMonth")).font(.system(size: 12)).foregroundStyle(Palette.muted)
                }
                Text(L.t("upgrade.freeForever")).font(.system(size: 11.5)).foregroundStyle(Palette.muted)
            }
        }
    }

    /// Pro 卡片底下：按月 / 按年、价格、“现在升级”（打开结账页；打开了就走完向导）
    private func upgrade(_ p: Account.Plan?) -> some View {
        let pct = PlanText.eduPercent(p?.discount)
        let year = interval == "year"
        return VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(Palette.line).frame(height: 1).padding(.top, 14)
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(PlanText.price(year ? PlanText.yearlyPerMonthCents : PlanText.monthlyCents, percent: pct))
                            .font(.system(size: 20, weight: .semibold))
                        Text(L.t("upgrade.perMonth")).font(.system(size: 12)).foregroundStyle(Palette.muted)
                    }
                    .fixedSize()
                    Text(year ? L.t("upgrade.billedYearly", PlanText.price(PlanText.yearlyCents, percent: pct)) : L.t("upgrade.billedMonthly"))
                        .font(.system(size: 11.5)).foregroundStyle(Palette.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button {
                    Task {
                        // 真打开了结账页（或客户中心）才算走完；401（要重新登录）、出错时向导留着
                        // 结账页开在浏览器里：不把 App 拉回前面（付完款回来会打开账户页）。
                        // 等结账页的时候用户可能已经点了“开始使用”或者关了向导：那就不再重复收尾
                        if await account.checkout(interval), Onboarding.shared.isShowing { Onboarding.shared.finish(openHome: false) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if account.billingBusy != nil { ProgressView().controlSize(.small) }
                        Text(L.t("onb.plan.upgrade")).lineLimit(1)
                    }
                }
                .buttonStyle(OutlineButton())
                .disabled(account.billingBusy != nil)
                .fixedSize()
            }
        }
    }
}

/// 描边的次要按钮（“现在升级”）：白底红字红边（和 Pro 卡片一个颜色；不用实心红，右下角“开始使用”才是主按钮），按下变淡
private struct OutlineButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(Palette.cross)   // 浅色时深一点的红：白底上的字对比度够
            .padding(.horizontal, 18).frame(height: 34)
            .background(Capsule().fill(Palette.surface))
            .overlay(Capsule().strokeBorder(Palette.cross.opacity(0.85), lineWidth: 1.2))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}
