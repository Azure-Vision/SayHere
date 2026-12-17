import AppKit

/// Menu bar icon: the Say Here logo (a voice line landing on a red dot).
/// Normally a template image, so both the line and the dot follow the menu bar's light / dark
/// color; while recording, the line stays the same and the dot lights up red.
/// build.sh copies the images from Resources/StatusBar into the app bundle; with a plain
/// swift run they aren't found, and the caller falls back to a system symbol.
enum StatusIcon {
    static let idle: NSImage? = {
        let img = Bundle.main.image(forResource: "menubar-mark")
        img?.isTemplate = true
        img?.accessibilityDescription = "Say Here"
        return img
    }()

    private static let line = Bundle.main.image(forResource: "menubar-line")
    private static let dot = Bundle.main.image(forResource: "menubar-dot")

    /// While recording: the line uses the menu bar text color, the dot the laser pointer color
    /// the user chose (right-click menu → Mouse Pointing → Color, red by default).
    /// Created fresh each time, so it draws correctly after light / dark switches and color changes too
    static func recording() -> NSImage? {
        guard let line, let dot else { return nil }
        let dotColor = PointerColor.current.color
        let img = NSImage(size: line.size, flipped: false) { rect in
            draw(line, in: rect, color: .labelColor)
            draw(dot, in: rect, color: dotColor)
            return true
        }
        img.accessibilityDescription = "Say Here"
        return img
    }

    /// Draw the black template image in the given color
    private static func draw(_ image: NSImage, in rect: NSRect, color: NSColor) {
        NSImage(size: rect.size, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }.draw(in: rect)
    }
}
