import AppKit
import SwiftUI

/// 登录按钮：“用 Google 继续”“用邮箱继续”，一样大、一样中性的一对（设置向导的登录这一步、设置 → 账户没登录时）。
/// Google 按钮照 Google 的登录品牌规范（Sign in with Google branding guidelines）的中性样式：
/// - 官方的彩色 G：Resources/SignIn/google-g*.png，取自 Google 官方 GoogleSignIn SDK 的图，不自己画
/// - 浅色：白底 #FFFFFF、1px 描边 #747775、字 #1F1F1F；深色：底 #131314、描边 #8E918F、字 #E3E3E3；字重 medium
/// 邮箱按钮同一个样式，配信封图标。信号红留给我们自己的主要操作，第三方登录不用
struct SignInButtons: View {
    var width: CGFloat = 250
    var height: CGFloat = 38
    var horizontal = false
    var google: () -> Void
    var email: () -> Void

    var body: some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        layout {
            ProviderButton(title: L.t("onb.signin.google"), width: width, height: height, action: google) { GoogleG() }
            ProviderButton(title: L.t("onb.signin.email"), width: width, height: height, action: email) {
                Image(systemName: "envelope").font(.system(size: 15, weight: .regular))
            }
        }
    }
}

/// Google 规范里的颜色（跟着深浅色变）
private enum ProviderColors {
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    static let fill = dyn(0xFFFFFF, 0x131314)
    static let border = dyn(0x747775, 0x8E918F)
    static let text = dyn(0x1F1F1F, 0xE3E3E3)
}

private struct ProviderButton<Icon: View>: View {
    var title: String
    var width: CGFloat
    var height: CGFloat
    var action: () -> Void
    @ViewBuilder var icon: Icon
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                icon.frame(width: 18, height: 18)
                Text(title).font(.system(size: 14, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 12)
            .frame(width: width, height: height)
            .foregroundStyle(ProviderColors.text)
            .background(Capsule().fill(ProviderColors.fill))
            // 悬停 / 按下：盖一层很淡的字色（Google 规范里的 state layer）
            .overlay(Capsule().fill(ProviderColors.text.opacity(hover ? 0.08 : 0)))
            .overlay(Capsule().strokeBorder(ProviderColors.border, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PressFade())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

private struct PressFade: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// Google 的彩色 G（官方图，18pt；@2x / @3x 给高分屏）
private struct GoogleG: View {
    private static let image: NSImage? = {
        if let i = Bundle.main.image(forResource: "google-g") { return i }
        // 直接跑编译出来的可执行文件（截图预览）时没有 App 包：从源码目录读
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/SignIn")
        return NSImage(contentsOf: dir.appendingPathComponent("google-g@3x.png"))
    }()

    var body: some View {
        if let i = Self.image { Image(nsImage: i).resizable().interpolation(.high).aspectRatio(contentMode: .fit) }
    }
}
