import SwiftUI

/// Settings → Plan Simulator (admin accounts / test builds only, see Features.planSimulator):
/// pretends locally that the backend's /me returned some plan, to see how the app looks in each
/// payment situation and when the allowance is nearly or fully used up (Account.simulate).
/// - Only the plan seen locally changes; the backend stays the same. "Back to Real State" swaps the backend's plan back in.
/// - A recording finished while simulating: its words are counted locally (not reported to the backend);
///   at 5,000 words it becomes Free just as the backend would (ended by words).
///   So choosing "1 word left" and recording once is "the allowance runs out mid-recording": that recording still
///   finishes with cloud transcription and cleanup, and from the next one it's on-device with the downgrade notice.
/// - While simulating, cloud transcription and cleanup go to the production site say.here (preview deployments
///   don't have the transcription service's keys; production hasn't turned billing on, so plans don't matter)
@MainActor
enum PlanSimulator {
    static var cloudViaSite: Bool {
        get { UserDefaults.standard.object(forKey: "simCloudViaSite") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "simCloudViaSite"); SimRouting.cloudViaSite = newValue && Account.shared.simulation != nil }
    }

    static func title(_ s: Account.Simulation) -> String { L.t("sim." + s.rawValue) }
    static func detail(_ s: Account.Simulation) -> String { L.t("sim." + s.rawValue + ".detail") }
}

struct PlanSimulatorPage: View {
    @ObservedObject private var account = Account.shared
    @State private var viaSite = PlanSimulator.cloudViaSite
    @State private var freeLimit = RecordingLimit.simFreeOverride ?? 0

    var body: some View {
        PageScroll(title: L.t("main.page.simulator"), subtitle: L.t("sim.sub")) {
            // The current state
            HStack(spacing: 12) {
                Circle().fill(account.simulation == nil ? MP.green : MP.red).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.simulation.map { L.t("sim.now", PlanSimulator.title($0)) } ?? L.t("sim.real"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(PlanText.short(account.plan) ?? "-").font(.system(size: 12.5)).foregroundStyle(MP.muted)
                }
                Spacer()
                if account.simulation != nil {
                    Button(L.t("sim.reset")) { account.endSimulation() }.buttonStyle(InkButtonStyle(small: true))
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.soft.opacity(0.7)))
            .padding(.bottom, 26)

            group(L.t("sim.groupTrial"), [.trialFull, .trial80, .trialLastWord, .trialTwoDays])
            group(L.t("sim.groupEnded"), [.endedWords, .endedTime, .free])
            group(L.t("sim.groupPaid"), [.proMonth, .proYear, .paymentFailed])
            group(L.t("sim.groupOther"), [.referralCredit, .updateRequired])

            // The Free per-recording limit (only while simulating): set it a bit shorter to try the
            // automatic stop and the "Pro can talk longer" note without really talking for 3 minutes
            SettingsGroup(footer: L.t("sim.limitFooter2")) {
                SettingRow(title: L.t("sim.limit"), detail: L.t("sim.limitDetail"), divider: false) {
                    Picker("", selection: Binding(get: { freeLimit }, set: { freeLimit = $0; RecordingLimit.simFreeOverride = $0 })) {
                        Text(L.t("sim.limitServer")).tag(0)
                        Text(RecordingLimit.text(20)).tag(20)
                        Text(RecordingLimit.text(120)).tag(120)
                        Text(RecordingLimit.text(180)).tag(180)
                        Text(RecordingLimit.text(300)).tag(300)
                    }
                    .labelsHidden().frame(width: 130)
                }
            }
            SettingsGroup(footer: L.t("sim.viaSiteFooter")) {
                SettingRow(title: L.t("sim.viaSite"), detail: L.t("sim.viaSiteDetail"), divider: false) {
                    InkToggle(isOn: Binding(get: { viaSite }, set: { viaSite = $0; PlanSimulator.cloudViaSite = $0 }))
                }
            }
        }
    }

    private func group(_ title: String, _ items: [Account.Simulation]) -> some View {
        SettingsGroup(title: title) {
            ForEach(Array(items.enumerated()), id: \.element) { n, s in
                SettingRow(title: PlanSimulator.title(s), detail: PlanSimulator.detail(s), divider: n < items.count - 1) {
                    if account.simulation == s {
                        Text(L.t("sim.active")).font(.system(size: 12, weight: .semibold)).foregroundStyle(MP.red)
                            .padding(.horizontal, 10).frame(height: 26).background(Capsule().fill(MP.red.opacity(0.1)))
                    } else {
                        Button(L.t("sim.try")) { account.simulate(s) }.buttonStyle(SoftButtonStyle())
                    }
                }
            }
        }
    }
}

/// Sidebar: while simulating, a red line "Plan simulation · Back to Real State" above the plan card, so nobody forgets that what's shown isn't real
struct SimulationTag: View {
    @ObservedObject private var account = Account.shared
    var body: some View {
        if account.simulation != nil {
            Button { account.endSimulation() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "flask").font(.system(size: 11, weight: .semibold))
                    Text(L.t("sim.tag")).font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    Text(L.t("sim.reset")).font(.system(size: 11.5, weight: .medium)).underline()
                }
                .foregroundStyle(MP.red)
                .padding(.horizontal, 12).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(MP.red.opacity(0.1)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 6)
        }
    }
}
