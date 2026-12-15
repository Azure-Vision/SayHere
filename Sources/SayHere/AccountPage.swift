import SwiftUI

/// 设置 → 账户：没登录时一个“登录”按钮（在浏览器里选 Google 账号或用邮箱收验证码，见 Account），
/// 登录后显示头像、名字、邮箱和“退出登录”，下面是套餐（升级、管理订阅、付款失败）、推荐（PlanUI.swift），
/// 最后是“你的数据”：删除账户（AccountDataSection；下载数据、退出所有设备在网站的 say.here/account/）
struct AccountPage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    /// “帮助改进”那一行这次出现过（看到以后 needsNotice 就变了，这一行不能跟着消失）；退出登录时清掉
    @State private var contributeRow = false

    var body: some View {
        PageScroll(title: L.t("main.page.account"), subtitle: L.t("account.subRequired")) {
            if account.signedIn {
                SettingsGroup {
                    HStack(spacing: 14) {
                        Avatar(user: account.user, size: 44)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(account.user?.name ?? account.user?.email ?? L.t("account.signedIn"))
                                .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            if account.user?.name != nil, let email = account.user?.email {
                                Text(email).font(.system(size: 12.5)).foregroundStyle(MP.muted).lineLimit(1)
                            }
                            Text(L.t(account.user?.provider == "google" ? "account.google" : account.user?.provider == "email" ? "account.email" : "account.signedIn"))
                                .font(.system(size: 12)).foregroundStyle(MP.faint)
                        }
                        Spacer(minLength: 8)
                        Button(L.t("account.signOut")) { account.signOut() }.buttonStyle(SoftButtonStyle()).disabled(account.deletingAccount)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 18)
                }
                // 在这里登录的（向导没开着：登录完打开的是这一页）、默认开、还没告知过的账号：“帮助改进”那一行直接放在这里，
                // 看到就算告知过（source account；在这里打开记 settings）。不然要等用户自己点进“数据与隐私”才看得到（审查）
                if Features.contribute, contributeRow || Contribute.needsNotice {
                    SettingsGroup { ContributeSettingRow(source: "settings", divider: false, noticeSource: "account") }
                        .onAppear { contributeRow = true }
                }
                // 帮助改进、删除已分享的录制、匿名统计、存储都在“数据与隐私”那一页：这里一个链接过去
                Button { nav.page = .privacy } label: {
                    Text(L.t("main.page.privacy") + " →").font(.system(size: 13, weight: .medium)).foregroundStyle(MP.red)
                }
                .buttonStyle(.plain).padding(.horizontal, 4).padding(.bottom, 22)   // 和下面“套餐”那一组隔开
                PlanSection(nav: nav)
                ReferralSection()
                AccountDataSection()
            } else {
                SettingsGroup(footer: L.t("account.required")) {
                    if account.exchanging || account.waiting {
                        SettingRow(title: L.t("account.signInTitle"),
                                   detail: L.t(account.waiting ? "account.waiting" : "account.signInDetail"), divider: false) {
                            if account.exchanging {
                                ProgressView().controlSize(.small)
                            } else {
                                HStack(spacing: 8) {
                                    Button(L.t("account.cancel")) { account.cancelSignIn() }.buttonStyle(SoftButtonStyle())
                                    Button(L.t("account.reopen")) { account.signIn() }.buttonStyle(InkButtonStyle(small: true))
                                }
                            }
                        }
                    } else {
                        // 和设置向导里同一对按钮：Google（官方 G、中性样式）和邮箱
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L.t("account.signInTitle")).font(.system(size: 14, weight: .medium))
                            Text(L.t("account.signInDetail")).font(.system(size: 12.5)).foregroundStyle(MP.muted)
                                .fixedSize(horizontal: false, vertical: true)
                            SignInButtons(width: 230, height: 36, horizontal: true,
                                          google: { account.signIn(method: "google") }, email: { account.signIn(method: "email") })
                                .padding(.top, 14)
                        }
                        .padding(.horizontal, 20).padding(.vertical, 18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let e = account.error {
                Text(e).font(.system(size: 12.5)).foregroundStyle(MP.red).padding(.horizontal, 4)
            }
        }
        .onAppear { account.refresh(force: true) }
        .onChange(of: account.signedIn) { _, signedIn in if !signedIn { contributeRow = false } }
    }
}

/// “你的数据”：删除账户。要先在弹窗里确认（立即生效、不能撤销、订阅当场结束不退款）。
/// 下载数据、退出所有设备只在网站的账户页（say.here/account/）：法律不要求 App 里有，隐私政策也指向网站
private struct AccountDataSection: View {
    @ObservedObject private var account = Account.shared
    @State private var busy: String?           // "delete"：正在删
    @State private var confirmDelete = false

    var body: some View {
        // 删除账户要几分钟：这期间离开这一页再回来，busy（这个视图自己的状态）已经没了，
        // 所以“正在删”看 Account 上的 deletingAccount——按钮不能点，一直转圈
        let deleting = account.deletingAccount
        let off = busy != nil || deleting
        // 没删成的那句话看 Account 上的 deleteFailed：删除期间离开这一页再回来也还在
        SettingsGroup(title: L.t("account.data.title"), footer: account.deleteFailed && !deleting ? L.t("account.deleteFailed") : nil) {
            SettingRow(title: L.t("account.delete"), detail: L.t("account.deleteDetail"), divider: false) {
                if busy == "delete" || deleting { ProgressView().controlSize(.small) }
                else { Button(L.t("account.deleteButton")) { confirmDelete = true }.buttonStyle(SoftButtonStyle(destructive: true)).disabled(off) }
            }
        }
        .alert(L.t("account.deleteConfirmTitle"), isPresented: $confirmDelete) {
            Button(L.t("account.deleteConfirmButton"), role: .destructive) { delete() }
            Button(L.t("main.cancel"), role: .cancel) {}
        // renews 不是 nil：有订阅（续不续都算，付过钱的那段不退）
        } message: { Text(L.t(account.plan?.renews != nil ? "account.deleteConfirmBodySubscribed" : "account.deleteConfirmBody")) }
    }

    /// 删除账户。删成了、说不准（请求发出去了没等到回复，之后这台 Mac 的登录也失效了）：这台 Mac 都已经退出登录，
    /// 这一栏不在了，没地方显示，各弹一句话；说不准时不能说“已删除”。没删成：账户还在，留一句话，可以再试
    private func delete() {
        busy = "delete"
        let email = account.user?.email   // 说的是哪个账户：结果出来时这台 Mac 可能已经换了人登录
        Task {
            let outcome = await account.deleteAccount()
            busy = nil
            if outcome == .failed { return }   // 那句“没删成”由 account.deleteFailed 显示（见上面的 footer）
            let alert = NSAlert()
            alert.messageText = L.t(outcome == .deleted ? "account.deleted" : "account.deleteUnknown")
            if let email { alert.informativeText = email }
            alert.addButton(withTitle: L.t("downgrade.gotIt"))
            alert.runModal()
        }
    }
}

/// 头像：Google 账户有头像图；没有的话用名字或邮箱的第一个字。pro：右下角一个小“Pro”标（标题栏右上角的头像）
struct Avatar: View {
    var user: Account.User?
    var size: CGFloat
    var pro = false

    var body: some View {
        let initial = String((user?.name ?? user?.email ?? "?").prefix(1)).uppercased()
        ZStack {
            Circle().fill(MP.soft)
            Text(initial).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(MP.muted)
            if let s = user?.avatarURL, let url = URL(string: s) {
                AsyncImage(url: url) { img in img.resizable().scaledToFill() } placeholder: { Color.clear }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(MP.line, lineWidth: 1))
        .overlay(alignment: .bottomTrailing) {
            if pro {
                Text(L.t("plan.pro")).font(.system(size: max(7.5, size * 0.27), weight: .heavy)).kerning(0.2)
                    .foregroundStyle(.white)
                    .padding(.horizontal, size * 0.11).frame(height: max(11, size * 0.38))
                    .background(Capsule().fill(MP.brand))
                    .overlay(Capsule().strokeBorder(MP.panel, lineWidth: 1.5))
                    .fixedSize()
                    .offset(x: size * 0.22, y: size * 0.14)
            }
        }
    }
}
