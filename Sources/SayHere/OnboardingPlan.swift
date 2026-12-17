import SwiftUI

// The setup wizard's last screen:
// - Top: you're on the Pro trial (14 days or 5,000 words, whichever comes first, no card needed); after the trial it moves to Free automatically, every feature stays,
//   just slower and less accurate;
// - Two cards compared: Free (on-device transcription, Talk & point and screenshots included, no AI cleanup) / Pro (cloud transcription as you talk, AI cleanup, longer recordings);
// - Below the Pro card: monthly / yearly (save 20%), price, "Upgrade Now" (opens the checkout page); bottom-right primary button "Start Using Say Here" (keeps the trial going).
// Colors:
// the Pro card has a light-red background, a red outline, and its name and tag in signal red; included features get a green check, what Free lacks a red cross, so the difference is obvious.
// Still no brand red gradient or solid red button (bright red buttons are too loud in the wizard): "Upgrade Now" has a red outline.
// Shown only during the Pro trial (OnboardingModel.planStepApplies); for paid users, or when the backend hasn't turned billing on, the wizard finishes right after "Try it once".

extension OnboardingModel {
    /// Whether the last screen appears: sign-in is on, the backend sent a plan, and it's currently the Pro trial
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
                // Monthly / yearly sits right of the title (a choice for the whole page; inside the Pro card it would squeeze the price onto two lines)
                HStack(alignment: .center, spacing: 12) {
                    Text(p?.isTrial == true ? L.t("onb.plan.title") : L.t("onb.plan.titleOther"))
                        .font(.system(size: 24, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    IntervalToggle(interval: $interval)
                }
                if let p, p.isTrial {
                    let first = L.t("onb.plan.trialLine", 14, Fmt.number(p.trialWordsLimit ?? 5000))
                    Text(first + (first.hasSuffix("。") ? "" : " ") + L.t("onb.plan.after"))   // No space after a Chinese or Japanese full stop
                        .font(.system(size: 13.5)).foregroundStyle(Palette.muted).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(L.t("onb.plan.after")).font(.system(size: 14)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 16)
            HStack(alignment: .top, spacing: 16) {
                // Both sides list the same features: what Free lacks gets a cross (not "no AI cleanup" plus a cross, a double negative); the length limit gets a neutral clock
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

    /// One card: name, small tag at the top right, a list of included (green check) / not included (red cross); strong: Pro (light-red background, red outline, red name and tag)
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
            if strong { shape.fill(Palette.red.opacity(0.05)) }   // A very faint red over the white background
        })
        .overlay(shape.strokeBorder(strong ? Palette.red.opacity(0.6) : Palette.line, lineWidth: strong ? 1.5 : 1))
        .shadow(color: Palette.red.opacity(strong ? 0.1 : 0), radius: 14, y: 6)
    }

    /// Below the Free card: $0 / month, free forever (aligned with the price on the Pro side)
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

    /// Below the Pro card: monthly / yearly, price, "Upgrade Now" (opens the checkout page; once it's open, the wizard is finished)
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
                        // Only counts as finished if the checkout page (or customer portal) really opened; on 401 (sign in again) or an error the wizard stays
                        // The checkout page opens in the browser: don't pull the app back to the front (coming back after paying opens the Account page).
                        // While waiting for the checkout page the user may already have clicked "Start Using Say Here" or closed the wizard: then don't wrap up a second time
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

/// Outlined secondary button ("Upgrade Now"): red text and red border on white (the Pro card's color; not solid red, since "Start Using Say Here" at the bottom right is the primary button), fades when pressed
private struct OutlineButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(Palette.cross)   // A darker red in light mode: enough contrast for text on white
            .padding(.horizontal, 18).frame(height: 34)
            .background(Capsule().fill(Palette.surface))
            .overlay(Capsule().strokeBorder(Palette.cross.opacity(0.85), lineWidth: 1.2))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}
