import AppKit
import SwiftUI

/// 试用结束、改用本机转写时，明明白白告诉用户体验变了：
/// 屏幕右上角浮出一张卡片（不是报错、不是模态框，但不点不会走）：为什么结束（用完 5,000 字 / 14 天到了）、
/// 现在起本机转写、不再整理、会慢一些准确率低一些；“升级 Pro”和“知道了”。
/// 什么时候出（每个账户一次，见 Account.noteDowngrade）：第一段改用本机转写的录制录完时，或者在试用结束页点了“继续用本机转写”。
/// 几天后还是免费版，再提醒一次（reminder），之后不再弹
@MainActor
final class DowngradeNotice {
    static let shared = DowngradeNotice()
    private var panel: NSPanel?

    /// recordingLimit：这段录到了单次上限（几秒）、Pro 单次能录多久、要不要带升级按钮（免费版每天最多一次）
    enum Kind: Equatable { case switched, reminder, recordingLimit(limit: Int, pro: Int, upsell: Bool) }
    private var hideWork: DispatchWorkItem?

    var isShowing: Bool { panel?.isVisible == true }

    /// autoHide：几秒后自己收起（录音上限的提示是轻轻一句，不用点）
    func show(_ kind: Kind, plan: Account.Plan?, autoHide: Double? = nil) {
        close()
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false   // 阴影 SwiftUI 自己画
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: DowngradeCard(kind: kind, plan: plan,
                                                         upgrade: { DowngradeNotice.shared.close(); MainWindow.shared.show(.upgrade) },
                                                         dismiss: { DowngradeNotice.shared.close() }))
        p.contentView = host
        let size = host.fittingSize
        p.setContentSize(size)
        // 放在右上角（系统通知的位置）：不挡底部的胶囊和结果卡片，录完马上就能出
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.maxX - size.width + 8, y: f.maxY - size.height + 8))
        }
        panel = p
        p.orderFrontRegardless()
        if let autoHide {
            let w = DispatchWorkItem { [weak self] in if self?.panel === p { self?.close() } }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHide, execute: w)
        }
    }

    func close() {
        hideWork?.cancel(); hideWork = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

/// 卡片本身（截图预览也用它）
struct DowngradeCard: View {
    var kind: DowngradeNotice.Kind
    var plan: Account.Plan?
    var upgrade: () -> Void
    var dismiss: () -> Void
    @ObservedObject private var model = LocalModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(MP.red).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                Text(title).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            }
            KeyText(text: bodyText, size: 13)
                .font(.system(size: 13)).foregroundStyle(MP.muted).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 15)
            if let f = model.fraction, kind == .switched || kind == .reminder {
                Text(L.t("plan.downloadingModel", "\(Int((f * 100).rounded(.down)))%")).font(.system(size: 12)).foregroundStyle(MP.muted)
                    .padding(.leading, 15)
            }
            HStack(spacing: 8) {
                Spacer()
                if case .recordingLimit(_, let pro, let upsell) = kind {
                    // 不是用户自己停的，焦点可能已经换了：先给“粘贴上一次的结果”；升级只在免费版、每天最多一次
                    Button(L.t("menu.pasteLast")) { dismiss(); RecordingLimit.pasteLast?() }.buttonStyle(SoftButtonStyle())
                    if upsell {
                        Button(L.t("limit.upsell", RecordingLimit.text(pro)), action: upgrade).buttonStyle(InkButtonStyle(small: true))
                    } else {
                        Button(L.t("downgrade.gotIt"), action: dismiss).buttonStyle(SoftButtonStyle())
                    }
                } else {
                    Button(L.t("downgrade.gotIt"), action: dismiss).buttonStyle(SoftButtonStyle())
                    Button(L.t("downgrade.upgrade"), action: upgrade).buttonStyle(InkButtonStyle(small: true))
                }
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(width: 400, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MP.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 5)
        .padding(20)   // 给阴影留地方
        .foregroundStyle(MP.ink)
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
    }

    private var bodyText: String {
        switch kind {
        case .switched: return L.t("downgrade.body")
        case .reminder: return L.t("downgrade.reminderBody")
        case .recordingLimit: return L.t("limit.reachedBody", FnKey.enabled ? Shortcuts.talk.display : Shortcuts.toggle.display)
        }
    }

    /// 为什么：用完 5,000 字 / 14 天到了（后台没说时用通用的说法）；录音上限：免费版单次最长几分钟
    private var title: String {
        if kind == .reminder { return L.t("downgrade.reminderTitle") }
        if case .recordingLimit(let limit, _, _) = kind { return L.t("limit.reached", RecordingLimit.text(limit)) }
        switch plan?.trialEnded {
        case "words": return L.t("upgrade.endedWords", Fmt.number(plan?.trialWordsLimit ?? 5000))
        case "time": return L.t("upgrade.endedTime")
        default: return L.t("downgrade.title")
        }
    }
}

/// 结果卡片底部一行（免费版时）：“本机转写 · 升级获得更快更准的云端转写”
struct FreePlanLine: View {
    @ObservedObject private var account = Account.shared

    var body: some View {
        if Features.account, account.signedIn, account.plan?.isFree == true || account.cloudDenied {
            HStack(spacing: 4) {
                Text(L.t("card.localLine")).foregroundStyle(.secondary)
                Button(L.t("card.localUpgrade")) { MainWindow.shared.show(.upgrade) }
                    .buttonStyle(.plain).foregroundStyle(MP.red)
            }
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1).minimumScaleFactor(0.85)
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
}
