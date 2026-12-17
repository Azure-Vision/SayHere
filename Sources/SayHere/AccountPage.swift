import SwiftUI

/// Settings → Account: signed out, a "Sign In" button (pick a Google account in the browser or get a code by email, see Account);
/// signed in, the avatar, name, email and "Sign Out", followed by the plan (upgrade,
/// manage subscription, payment failed) and referrals (PlanUI.swift),
/// and last "Your data": delete account (AccountDataSection; downloading data and signing out of all devices are on the website at say.here/account/)
struct AccountPage: View {
    @ObservedObject var nav: MainNav
    @ObservedObject private var account = Account.shared
    /// The "Help improve" row has appeared this time (once seen, needsNotice changes, and the row mustn't disappear with it); cleared on sign-out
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
                // Accounts that signed in here (onboarding not open: this page opens after sign-in),
                // default on, not yet notified: put the "Help improve" row right here,
                // and seeing it counts as the notice (source account; turning it on here records settings).
                // Otherwise it's only seen once the user goes into "Data and Privacy" (review)
                if Features.contribute, contributeRow || Contribute.needsNotice {
                    SettingsGroup { ContributeSettingRow(source: "settings", divider: false, noticeSource: "account") }
                        .onAppear { contributeRow = true }
                }
                // Help improve, delete shared recordings, anonymous stats and storage are all on the "Data and Privacy" page: a link to it here
                Button { nav.page = .privacy } label: {
                    Text(L.t("main.page.privacy") + " →").font(.system(size: 13, weight: .medium)).foregroundStyle(MP.red)
                }
                .buttonStyle(.plain).padding(.horizontal, 4).padding(.bottom, 22)   // Spacing from the "Plan" group below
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
                        // The same pair of buttons as in onboarding: Google (official G, neutral style) and email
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

/// "Your data": delete account. Confirmed first in a dialog (takes effect immediately,
/// can't be undone, the subscription ends on the spot without a refund).
/// Downloading data and signing out of all devices are only on the website's account page (say.here/account/):
/// the law doesn't require them in the app, and the privacy policy points to the website too
private struct AccountDataSection: View {
    @ObservedObject private var account = Account.shared
    @State private var busy: String?           // "delete": deleting
    @State private var confirmDelete = false

    var body: some View {
        // Deleting the account takes minutes: after leaving this page and coming back, busy (this view's own state) is gone,
        // so "deleting" comes from Account's deletingAccount — the button stays disabled with a spinner
        let deleting = account.deletingAccount
        let off = busy != nil || deleting
        // The "couldn't delete" note comes from Account's deleteFailed: still there after leaving this page and coming back during the deletion
        SettingsGroup(title: L.t("account.data.title"), footer: account.deleteFailed && !deleting ? L.t("account.deleteFailed") : nil) {
            SettingRow(title: L.t("account.delete"), detail: L.t("account.deleteDetail"), divider: false) {
                if busy == "delete" || deleting { ProgressView().controlSize(.small) }
                else { Button(L.t("account.deleteButton")) { confirmDelete = true }.buttonStyle(SoftButtonStyle(destructive: true)).disabled(off) }
            }
        }
        .alert(L.t("account.deleteConfirmTitle"), isPresented: $confirmDelete) {
            Button(L.t("account.deleteConfirmButton"), role: .destructive) { delete() }
            Button(L.t("main.cancel"), role: .cancel) {}
        // renews isn't nil: has a subscription (renewing or not; the paid period isn't refunded)
        } message: { Text(L.t(account.plan?.renews != nil ? "account.deleteConfirmBodySubscribed" : "account.deleteConfirmBody")) }
    }

    /// Deletes the account. Deleted, or unknown (the request went out but no reply came,
    /// and this Mac's sign-in has since become invalid): this Mac is signed out already,
    /// this section is gone with nowhere to show anything, so each pops up a one-line alert; when unknown,
    /// never say "deleted". Not deleted: the account is still there; leave a note, can try again
    private func delete() {
        busy = "delete"
        let email = account.user?.email   // Which account it was: by the time the result comes, someone else may be signed in on this Mac
        Task {
            let outcome = await account.deleteAccount()
            busy = nil
            if outcome == .failed { return }   // The "couldn't delete" note is shown via account.deleteFailed (see the footer above)
            let alert = NSAlert()
            alert.messageText = L.t(outcome == .deleted ? "account.deleted" : "account.deleteUnknown")
            if let email { alert.informativeText = email }
            alert.addButton(withTitle: L.t("downgrade.gotIt"))
            alert.runModal()
        }
    }
}

/// Avatar: the picture for Google accounts; otherwise the first letter of the name or email.
/// pro: a small "Pro" badge at the bottom right (the avatar at the top right of the title bar)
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
