import SwiftUI

/// 主窗口侧边栏底部的更新提示（Updater 查到新版后出现）：
/// - 下载中：“正在准备新版本…”
/// - 准备好了：“有新版本 x / 重启更新”，点一下装上并重启
/// - 正在录制时点了：“录完后自动更新”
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

/// 关于页的“检查”按钮：和菜单里的“检查更新…”同一个状态——Sparkle 正在查 / 下载时置灰，准备好了变成“重启更新”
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
