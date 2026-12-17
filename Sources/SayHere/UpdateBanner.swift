import SwiftUI

/// The update notice at the bottom of the main window's sidebar (appears once Updater finds a new version):
/// - Downloading: "Preparing new version…"
/// - Ready: "New version x / Restart to update"; one click installs it and restarts
/// - Clicked while recording: "Will update after recording"
struct UpdateBanner: View {
    @ObservedObject private var updater = Updater.shared
    @State private var hover = false

    var body: some View {
        if updater.phase != .none {
            let ready = updater.phase == .ready
            Button { updater.installNow() } label: {
                HStack(spacing: 10) {
                    Group {
                        if updater.phase == .preparing || updater.phase == .installing {
                            ProgressView().controlSize(.small).scaleEffect(0.8)
                        } else {
                            Circle().fill(ready ? MP.red : MP.faint).frame(width: 8, height: 8)
                        }
                    }
                    .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        if updater.phase == .preparing {
                            Text(L.t("update.preparing")).font(.system(size: 13)).foregroundStyle(MP.muted)
                        } else {
                            Text(L.t("update.available", updater.version)).font(.system(size: 13, weight: .semibold)).foregroundStyle(MP.ink)
                            Text(detail).font(.system(size: 12, weight: ready ? .medium : .regular)).foregroundStyle(ready ? MP.red : MP.muted)
                        }
                    }
                    .lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(ready && hover ? MP.hover : MP.card))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(MP.line))
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .disabled(!ready)
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
            .padding(.bottom, 8)
        }
    }

    private var detail: String {
        switch updater.phase {
        case .queued: return L.t("update.queued")
        case .installing: return L.t("update.installing")
        default: return L.t("update.restart")
        }
    }
}

/// The "Check Now" button on the About page: the same state as "Check for Updates…" in the menu; grayed
/// out while Sparkle is checking / downloading, becomes "Restart to update" when ready
struct UpdateCheckButton: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        let enabled = updater.action.enabled
        Button(updater.phase == .ready ? L.t("update.restart") : L.t("main.about.check")) { updater.checkForUpdates(nil) }
            .buttonStyle(SoftButtonStyle())
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.5)
    }
}
