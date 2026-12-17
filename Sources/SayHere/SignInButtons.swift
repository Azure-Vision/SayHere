import AppKit
import SwiftUI

/// Sign-in buttons: "Continue with Google" and "Continue with email", an equally sized,
/// equally neutral pair (the onboarding sign-in step, and Settings → Account when signed out).
/// The Google button follows the neutral style of Google's sign-in branding rules (Sign in with Google branding guidelines):
/// - the official colored G: Resources/SignIn/google-g*.png, taken from the images in Google's official GoogleSignIn SDK, not drawn ourselves
/// - light: white background #FFFFFF, 1px outline #747775, text #1F1F1F; dark: background #131314, outline #8E918F, text #E3E3E3; medium font weight
/// The email button uses the same style with an envelope icon. Signal red is kept for our own primary actions, not used for third-party sign-in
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

/// Colors from Google's guidelines (following light / dark mode)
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
            // Hover / pressed: a very faint layer of the text color (the state layer in Google's guidelines)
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

/// Google's colored G (official image, 18pt; @2x / @3x for high-res screens)
private struct GoogleG: View {
    private static let image: NSImage? = {
        if let i = Bundle.main.image(forResource: "google-g") { return i }
        // Running the built executable directly (screenshot preview) has no app bundle: read from the source folder
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/SignIn")
        return NSImage(contentsOf: dir.appendingPathComponent("google-g@3x.png"))
    }()

    var body: some View {
        if let i = Self.image { Image(nsImage: i).resizable().interpolation(.high).aspectRatio(contentMode: .fit) }
    }
}
