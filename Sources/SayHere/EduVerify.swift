import SwiftUI

// Student / educator discount: school email + verification code.
// - Opened from "Student & Teacher Discount" at the bottom of the upgrade page: pick student (50% off)
//   or educator (40% off), enter the school email, send a code, then enter the 6-digit code;
// - once verified, the plan has discount: the Pro card on the upgrade page shows the discounted
//   price (regular price struck through), and the backend applies the coupon at checkout;
// - verification lasts a year. Once expired, edu stays and discount goes back to nil:
//   the upgrade and account pages prompt to verify again (with the email filled in).
// - The student / educator price lasts only 12 months (edu.price_until).
//   Subscribers verify again in place on the account page, and the price renews for 12 months from that day.

// MARK: - Discounted price

extension PlanText {
    /// Prices (cents, tax included): $15 monthly, $144 yearly (which is $12/month)
    static let monthlyCents = 1500, yearlyPerMonthCents = 1200, yearlyCents = 14400

    /// Students 50% off, educators 40% off: what percent of the regular price is paid. nil without a discount
    static func eduPercent(_ discount: String?) -> Int? {
        switch discount {
        case "student": return 50
        case "educator": return 60
        default: return nil
        }
    }

    /// The discounted price: whole dollars without decimals ($6), otherwise two decimals ($7.50)
    static func price(_ cents: Int, percent: Int? = nil) -> String {
        let c = percent.map { cents * $0 / 100 } ?? cents
        return c % 100 == 0 ? "$\(c / 100)" : String(format: "$%d.%02d", c / 100, c % 100)
    }

    /// The tag on the Pro card: "Student 50% Off" / "Teacher 40% Off"
    static func eduTag(_ discount: String?) -> String? {
        switch discount {
        case "student": return L.t("edu.tagStudent")
        case "educator": return L.t("edu.tagEducator")
        default: return nil
        }
    }
}

// MARK: - Bottom of the upgrade page: verified / verification form

/// Verified: a green "Student discount verified" line, with the email and validity below
struct EduVerifiedLine: View {
    var plan: Account.Plan

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "checkmark.seal.fill").font(.system(size: 13)).foregroundStyle(MP.green)
            VStack(alignment: .leading, spacing: 3) {
                Text(L.t(plan.discount == "educator" ? "edu.verified12Educator" : "edu.verified12Student"))
                    .font(.system(size: 13, weight: .semibold))
                if let edu = plan.edu {
                    Text(L.t("edu.rowDetail", edu.email, edu.until.map(PlanText.date) ?? "-"))
                        .font(.system(size: 12.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The verification form: first pick a role, enter the school email and send a code; once sent, enter the code (can resend, can change the email)
struct EduVerifyForm: View {
    /// Verifying again after expiry: the email used last time
    var previousEmail: String?
    /// Subscribed, renewing the student / educator price: until when the current price lasts (passed
    /// even if it has ended; the opening sentence then becomes "verify again to renew for 12 months")
    var renewUntil: Date? = nil
    /// Verified (the account page uses it to collapse the form)
    var done: (() -> Void)? = nil
    @ObservedObject private var account = Account.shared
    @State private var role = "student"
    @State private var email = ""
    @State private var code = ""
    @State private var sent: Account.EduSent?
    @State private var resendAt = Date.distantPast
    @State private var busy = false
    @State private var error: String?
    @FocusState private var emailFocused: Bool
    @FocusState private var codeFocused: Bool

    /// Screenshot check (--main-preview upgrade): SAYHERE_PREVIEW_EDU=form / sent / error
    private static let preview = ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_EDU"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if renewUntil != nil {
                Text(L.t("edu.introRenew"))
            } else if let previousEmail {
                Text(L.t("edu.introExpired", previousEmail))
            } else {
                Text(L.t("edu.intro12"))
            }
            if let sent {
                codeStep(sent)
            } else {
                emailStep
            }
            if let error {
                Text(error).font(.system(size: 12.5)).foregroundStyle(MP.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(MP.ink)
        .padding(18)
        .frame(maxWidth: 560, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MP.line))
        .onAppear(perform: start)
    }

    private var emailStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                RoleChip(title: L.t("edu.student"), on: role == "student") { role = "student" }
                RoleChip(title: L.t("edu.educator"), on: role == "educator") { role = "educator" }
            }
            HStack(spacing: 8) {
                InkTextField(placeholder: L.t("edu.emailPlaceholder"), text: $email, focus: $emailFocused,
                             size: 13, height: 34, radius: 9, submit: send)
                    .frame(maxWidth: 330)
                Button(action: send) {
                    if busy { ProgressView().controlSize(.small) } else { Text(L.t("edu.send")) }
                }
                .buttonStyle(InkButtonStyle(small: true))
                .disabled(busy || email.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func codeStep(_ s: Account.EduSent) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L.t("edu.sentTo", s.email, max(1, s.expiresIn / 60))).fixedSize(horizontal: false, vertical: true)
                Text(L.t("edu.sentHint")).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                InkTextField(placeholder: L.t("edu.codePlaceholder"), text: $code, focus: $codeFocused,
                             size: 15, height: 34, radius: 9, submit: verify)
                    .frame(width: 170)
                Button(action: verify) {
                    if busy { ProgressView().controlSize(.small) } else { Text(L.t("edu.verify")) }
                }
                .buttonStyle(InkButtonStyle(small: true))
                .disabled(busy || code.filter(\.isNumber).count < 6)
            }
            HStack(spacing: 16) {
                // Resending waits for the seconds the backend says: refresh the countdown every second
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let left = Int(resendAt.timeIntervalSince(ctx.date).rounded(.up))
                    TextLink(title: left > 0 ? L.t("edu.resendIn", left) : L.t("edu.resend"), enabled: left <= 0 && !busy) { send() }
                }
                TextLink(title: L.t("edu.changeEmail"), enabled: !busy) {
                    sent = nil; code = ""; error = nil
                    DispatchQueue.main.async { emailFocused = true }
                }
            }
        }
    }

    private func start() {
        if email.isEmpty, let previousEmail { email = previousEmail }
        if let d = account.plan?.discount, d == "student" || d == "educator" { role = d }   // Renewal: same role as before
        switch Self.preview {
        case "sent"?:
            sent = Account.EduSent(email: "alex@example.edu", resendIn: 60, expiresIn: 600); resendAt = Date().addingTimeInterval(42)
            code = "4821"
        case "error"?:
            email = "alex@gmail.com"; error = L.t("edu.err.notSchool")
        case "form"?:
            email = "alex@example.edu"
        default: break
        }
    }

    private func send() {
        guard !busy else { return }
        busy = true; error = nil
        Task {
            let r = await account.eduSendCode(email: email, role: role)
            busy = false
            switch r {
            case .success(let s):
                sent = s; code = ""
                resendAt = Date().addingTimeInterval(Double(s.resendIn))
                codeFocused = true
            case .failure(let f):
                error = f.message
                if let s = f.retryIn { resendAt = Date().addingTimeInterval(Double(s)) }
            }
        }
    }

    private func verify() {
        guard !busy else { return }
        busy = true; error = nil
        Task {
            let f = await account.eduVerify(code: code)
            busy = false
            guard let f else { done?(); return }   // Verified: the plan now has discount, so the upgrade page switches to "verified" and the discounted price; the account page collapses the form
            error = f.message
            if f.restart { code = ""; resendAt = .distantPast }   // The code is void: can resend right away
        }
    }
}

/// Student or educator, pick one: the selected one has an ink-colored outline
private struct RoleChip: View {
    var title: String
    var on: Bool
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                RadioDot(selected: on)
                Text(title).font(.system(size: 13, weight: on ? .semibold : .medium))
            }
            .padding(.horizontal, 12).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(on ? MP.soft.opacity(0.6) : (hover ? MP.soft.opacity(0.35) : .clear)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(on ? MP.ink : MP.line, lineWidth: on ? 1.3 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// A text button (Resend Code, Use a Different Email)
private struct TextLink: View {
    var title: String
    var enabled = true
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(enabled ? (hover ? MP.ink : MP.muted) : MP.faint)
                .underline(enabled && hover)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hover = $0 }
    }
}
