import AppKit
import SwiftUI

/// Draws key names in a sentence (fn, ⌥⌘R…) as small keycaps, inline with the text and wrapping with it.
/// - Recognizes how the user's current shortcuts (hold to talk, start / stop, paste last) are written;
///   not when directly next to English letters or digits (so an fn inside a word isn't boxed)
/// - The keycap is a small image (Text can only embed images, and only embedded ones wrap with the
///   text), with one color set for light and one for dark, following the enclosing view's scheme
///   (the small pill is forced dark, so its keycaps are dark too); accent: a solid
///   signal-red keycap (used in big headings, matching the Home heading)
/// - The font size has to be passed in (the keycap is sized from it); font, color and line spacing are applied outside as usual
/// - Screen readers read the original text
struct KeyText: View {
    var text: String
    var size: CGFloat
    var accent = false
    var keys: [String]? = nil   // default: the current shortcuts
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Self.text(text, size: size, keys: keys ?? Self.currentKeys, dark: scheme == .dark, accent: accent)
            .accessibilityLabel(text)
    }

    @MainActor static var currentKeys: [String] {
        [Shortcuts.talk.display, Shortcuts.toggle.display, Shortcuts.pasteLast.display].filter { !$0.isEmpty }
    }

    /// Replaces the key names in text with keycap images and joins everything into one Text
    @MainActor static func text(_ text: String, size: CGFloat, keys: [String], dark: Bool, accent: Bool) -> Text {
        let parts = split(text, keys: keys)
        guard parts.contains(where: \.isKey) else { return Text(verbatim: text) }
        var out = Text(verbatim: "")
        for p in parts {
            if p.isKey {
                let img = KeyCapImage.make(p.text, size: size, dark: dark, accent: accent)
                // The image's bottom edge sits on the baseline. The keycap is no taller than the top of the text and barely
                // shifts down: however far it shifts down or rises above the top of the text, the line grows by that much
                // (it used to shift down by a third of the text height for "center alignment", so lines with keycaps
                // were noticeably taller than others, and the line jumped when a task was checked off)
                out = out + Text(Image(nsImage: img)).baselineOffset(KeyCapImage.baselineOffset(size))
            } else {
                out = out + Text(verbatim: p.text)
            }
        }
        return out
    }

    struct Part: Equatable { var text: String; var isKey: Bool }

    /// Splits by key name (longest first, so ⌥⌘R isn't split into ⌥⌘ and R)
    nonisolated static func split(_ text: String, keys: [String]) -> [Part] {
        let keys = Array(Set(keys.filter { !$0.isEmpty })).sorted { $0.count > $1.count }
        var out: [Part] = [], plain = "", i = text.startIndex
        func wordChar(_ c: Character?) -> Bool { c.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false }
        while i < text.endIndex {
            let before = i > text.startIndex ? text[text.index(before: i)] : nil
            if !wordChar(before), let k = keys.first(where: { k in
                guard text[i...].hasPrefix(k) else { return false }
                let end = text.index(i, offsetBy: k.count)
                return !wordChar(end < text.endIndex ? text[end] : nil)   // if the longest doesn't fit, try a shorter one
            }) {
                if !plain.isEmpty { out.append(Part(text: plain, isKey: false)); plain = "" }
                out.append(Part(text: k, isKey: true))
                i = text.index(i, offsetBy: k.count)
                continue
            }
            plain.append(text[i])
            i = text.index(after: i)
        }
        if !plain.isEmpty { out.append(Part(text: plain, isKey: false)) }
        return out
    }

    /// How much wider the keycaps are than the same text (the small pill adds this when sizing itself to the amount of text)
    nonisolated static func extraWidth(_ text: String, size: CGFloat, keys: [String]) -> CGFloat {
        CGFloat(split(text, keys: keys).filter(\.isKey).count) * (KeyCapImage.padding(size) * 2 + 2)
    }
}

/// Keycap image: rounded corners, thin border, a strip of "depth" underneath; sized from the font size
/// and no taller than the top of the text (so it doesn't make the line taller when inline).
/// Drawn images are cached by (key name, font size, light / dark, solid); drawing
/// itself isn't tied to the main thread (the system may draw on another thread)
enum KeyCapImage {
    @MainActor private static var cache: [String: NSImage] = [:]

    nonisolated static func padding(_ size: CGFloat) -> CGFloat { max(3, (size * 0.3).rounded()) }
    /// Height of the whole image (depth included): about the top of the text
    nonisolated static func height(_ size: CGFloat) -> CGFloat { (size * 0.98).rounded() }
    /// Shift down a little (each 1pt shifted adds 1pt to the line height): 2 for big headings, 1 for body text
    nonisolated static func baselineOffset(_ size: CGFloat) -> CGFloat { size >= 20 ? -2 : size >= 12 ? -1 : 0 }

    @MainActor static func make(_ key: String, size: CGFloat, dark: Bool, accent: Bool) -> NSImage {
        let id = "\(key)|\(size)|\(accent ? "accent" : dark ? "dark" : "light")"   // solid red looks the same in light and dark
        if let img = cache[id] { return img }
        let img = draw(key, size: size, dark: dark, accent: accent)
        cache[id] = img
        return img
    }

    nonisolated static func draw(_ key: String, size: CGFloat, dark: Bool, accent: Bool) -> NSImage {
        let base = NSFont.systemFont(ofSize: (size * 0.7).rounded(), weight: accent ? .bold : .semibold)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: base.pointSize) } ?? base
        func rgb(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        let fill = accent ? rgb(0xFF4B2B) : dark ? rgb(0x34343A) : rgb(0xFFFFFF)
        let edge = accent ? nil : dark ? rgb(0x4A4A52) : rgb(0xD6D1C8)
        let depthColor = accent ? rgb(0xC7331A) : dark ? rgb(0x18181B) : rgb(0xD6D1C8)
        let ink = accent ? NSColor.white : dark ? rgb(0xF4F0E8) : rgb(0x141414)
        let label = NSAttributedString(string: key, attributes: [.font: font, .foregroundColor: ink])
        let ts = label.size()
        let depth = max(1, (size * 0.07).rounded())
        let total = height(size), h = total - depth, w = ceil(ts.width) + padding(size) * 2
        let r = (size * 0.24).rounded()
        let labelY = depth + (h - ts.height) / 2   // the label is centered on the key face
        return NSImage(size: NSSize(width: w, height: total), flipped: false) { _ in
            let keyRect = NSRect(x: 0, y: depth, width: w, height: h)
            depthColor.setFill()
            NSBezierPath(roundedRect: keyRect.offsetBy(dx: 0, dy: -depth), xRadius: r, yRadius: r).fill()
            fill.setFill()
            NSBezierPath(roundedRect: keyRect, xRadius: r, yRadius: r).fill()
            if let edge {
                edge.setStroke()
                let line = NSBezierPath(roundedRect: keyRect.insetBy(dx: 0.5, dy: 0.5), xRadius: r - 0.5, yRadius: r - 0.5)
                line.lineWidth = 1
                line.stroke()
            }
            label.draw(at: NSPoint(x: (w - ts.width) / 2, y: labelY))
            return true
        }
    }
}
