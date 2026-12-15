import SwiftUI

/// 设置 → 套餐模拟（只给管理员账户 / 测试版，见 Features.planSimulator）：
/// 在本机假装后台的 /me 返回了某种套餐，看 App 在各种付费情况、额度快用完 / 用完时的样子（Account.simulate）。
/// - 只改本机看到的套餐，后台不变；“回到真实状态”换回后台的套餐。
/// - 模拟中录完一段：字数在本机记（不报给后台），用满 5,000 字就和后台一样变成 Free（因为字数结束）。
///   所以选“试用还剩 1 个字”再录一段，就是“额度在录制中途用完”：这段照样云端转写、整理完，下一段起改用本机、弹降级提示。
/// - 模拟中云端转写、整理走正式站 say.here（预览部署上没有转写服务的 Key；正式站没开收费、不看套餐）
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
            // 现在是什么状态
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

            // 免费版单次上限（只在模拟时生效）：改短一点，不用真说 3 分钟也能试到点自动停、提示 Pro 可以说更久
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

/// 侧边栏：模拟中时在套餐卡片上面一条红字“套餐模拟中 · 回到真实状态”，免得忘了现在看到的不是真的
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
