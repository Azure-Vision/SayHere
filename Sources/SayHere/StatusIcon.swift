import AppKit

/// 顶栏图标：Say Here 的标志（一道声线落在红点上）。
/// 平时是模板图，线和红点都跟随顶栏深浅色；录制时线照旧，红点亮成红色。
/// 图片由 build.sh 从 Resources/StatusBar 复制进 App 包；直接 swift run 时找不到，调用方退回系统符号。
enum StatusIcon {
    static let idle: NSImage? = {
        let img = Bundle.main.image(forResource: "menubar-mark")
        img?.isTemplate = true
        img?.accessibilityDescription = "Say Here"
        return img
    }()

    private static let line = Bundle.main.image(forResource: "menubar-line")
    private static let dot = Bundle.main.image(forResource: "menubar-dot")

    /// 录制中：线用顶栏文字的颜色，点用用户选的激光笔颜色（右键菜单 → 鼠标指示 → 颜色，默认红色）。
    /// 每次新建，深浅色切换、换了颜色后也画对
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

    /// 把黑色模板图按指定颜色画出来
    private static func draw(_ image: NSImage, in rect: NSRect, color: NSColor) {
        NSImage(size: rect.size, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }.draw(in: rect)
    }
}
