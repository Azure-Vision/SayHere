import AppKit
import SwiftUI

/// When the trial ends and transcription goes on-device,
/// tell the user plainly that the experience changed:
/// a card floats in at the top right of the screen (not an error, not a modal,
/// but it stays until clicked): why it ended (5,000 words used / 14 days up),
/// on-device transcription from now on, no more cleanup, a bit slower and less accurate; "Upgrade to Pro" and "Got It".
/// When it appears (once per account, see Account.noteDowngrade): when the first recording that switched to
/// on-device finishes, or when "Continue with On-Device Transcription" is clicked on the trial-ended page.
/// If still on Free a few days later, remind once more (reminder), then never again
@MainActor
final class DowngradeNotice {
    static let shared = DowngradeNotice()
    private var panel: NSPanel?

    /// recordingLimit: this recording hit the per-recording limit (seconds),
    /// how long Pro can record at once, whether to include the upgrade button (Free, at most once a day)
    enum Kind: Equatable { case switched, reminder, recordingLimit(limit: Int, pro: Int, upsell: Bool) }
    private var hideWork: DispatchWorkItem?

    var isShowing: Bool { panel?.isVisible == true }

    /// autoHide: hides itself after a few seconds (the recording-limit note is a light one-liner, no click needed)
    func show(_ kind: Kind, plan: Account.Plan?, autoHide: Double? = nil) {
        close()
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false   // SwiftUI draws the shadow itself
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
        // Placed at the top right (where system notifications go): doesn't cover the bottom pill or the result card, and can appear right after recording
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

/// The card itself (also used by the screenshot preview)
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
                    // The user didn't stop it, and focus may have moved: offer "Paste Last Result" first; upgrade only on Free, at most once a day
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
        .padding(20)   // Room for the shadow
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

    /// Why: 5,000 words used / 14 days up (the general wording when the backend doesn't say); recording limit: Free's max minutes per recording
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

/// The line at the bottom of the result card (on Free): "Transcribed on this Mac · Upgrade for faster, more accurate cloud transcription"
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
