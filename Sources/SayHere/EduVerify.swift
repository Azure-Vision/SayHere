import SwiftUI

// 学生 / 教师优惠：学校邮箱 + 验证码。
// - 升级页底部“学生 / 教师优惠”点开：选学生（5 折）或教师（6 折）、填学校邮箱、发验证码，再填 6 位验证码；
// - 认证好了套餐里有 discount，升级页 Pro 卡片直接显示折后价（原价划掉），结账时后台自动用优惠券；
// - 认证有效一年。过期了 edu 还在、discount 变回 nil：升级页和账户页提示重新认证（邮箱先填好）。
// - 学生 / 教师价只给 12 个月（edu.price_until）。已订阅的在账户页就地再认证，价格从当天续 12 个月。

// MARK: - 折后价

extension PlanText {
    /// 价格（美分，含税）：月付 $15，年付 $144（合 $12/月）
    static let monthlyCents = 1500, yearlyPerMonthCents = 1200, yearlyCents = 14400

    /// 学生 5 折、教师 6 折：付原价的百分之几。没有优惠时 nil
    static func eduPercent(_ discount: String?) -> Int? {
        switch discount {
        case "student": return 50
        case "educator": return 60
        default: return nil
        }
    }

    /// 打折后的价格：整数美元不带小数（$6），否则两位小数（$7.50）
    static func price(_ cents: Int, percent: Int? = nil) -> String {
        let c = percent.map { cents * $0 / 100 } ?? cents
        return c % 100 == 0 ? "$\(c / 100)" : String(format: "$%d.%02d", c / 100, c % 100)
    }

    /// Pro 卡片上的标签：“学生 5 折” / “教师 6 折”
    static func eduTag(_ discount: String?) -> String? {
        switch discount {
        case "student": return L.t("edu.tagStudent")
        case "educator": return L.t("edu.tagEducator")
        default: return nil
        }
    }
}

// MARK: - 升级页底部：已认证 / 认证表单

/// 认证好了：一行绿色的“已认证学生优惠”，下面是邮箱和有效期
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

/// 认证表单：先选身份、填学校邮箱、发验证码；发出去以后填验证码（能重发、能换邮箱）
struct EduVerifyForm: View {
    /// 过期了重新认证：上次用的邮箱
    var previousEmail: String?
    /// 已订阅、续学生 / 教师价：现在的价格到哪天（已经结束也传，开头的话换成“再认证续 12 个月”）
    var renewUntil: Date? = nil
    /// 认证好了（账户页用来收起表单）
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

    /// 截图核对（--main-preview upgrade）：SAYHERE_PREVIEW_EDU=form / sent / error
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
                // 重发要等后台说的秒数：每秒刷新一次倒计时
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
        if let d = account.plan?.discount, d == "student" || d == "educator" { role = d }   // 续期：身份照旧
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
            guard let f else { done?(); return }   // 认证好了：套餐里有了 discount，升级页换成“已认证”和折后价；账户页收起表单
            error = f.message
            if f.restart { code = ""; resendAt = .distantPast }   // 验证码作废了：可以马上重发
        }
    }
}

/// 学生 / 教师二选一：选中的是墨色描边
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

/// 一行文字按钮（重新发送、换个邮箱）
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
