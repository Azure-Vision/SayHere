import AppKit
import SwiftUI

/// 一句话里的按键名（fn、⌥⌘R……）画成小键帽，和文字排在一起、一起换行。
/// - 认的是用户现在设的几个快捷键（按住说话、开始 / 结束、粘贴上一次）的写法；前后挨着英文字母或数字的不算（免得把单词里的 fn 也框起来）
/// - 键帽是一张小图（Text 里只能嵌图片，嵌了才能跟着文字换行），浅色 / 深色各一套颜色，跟着所在视图的配色走
///   （小胶囊强制深色，键帽也是深色的）；accent：信号红的实心键帽（大标题里用，和首页标题一样）
/// - 字号要传进来（键帽按字号定大小），字体、颜色、行距照常在外面加
/// - 读屏读的是原文
struct KeyText: View {
    var text: String
    var size: CGFloat
    var accent = false
    var keys: [String]? = nil   // 默认：现在设的几个快捷键
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Self.text(text, size: size, keys: keys ?? Self.currentKeys, dark: scheme == .dark, accent: accent)
            .accessibilityLabel(text)
    }

    @MainActor static var currentKeys: [String] {
        [Shortcuts.talk.display, Shortcuts.toggle.display, Shortcuts.pasteLast.display].filter { !$0.isEmpty }
    }

    /// 把 text 里的按键名换成键帽图，拼成一段 Text
    @MainActor static func text(_ text: String, size: CGFloat, keys: [String], dark: Bool, accent: Bool) -> Text {
        let parts = split(text, keys: keys)
        guard parts.contains(where: \.isKey) else { return Text(verbatim: text) }
        var out = Text(verbatim: "")
        for p in parts {
            if p.isKey {
                let img = KeyCapImage.make(p.text, size: size, dark: dark, accent: accent)
                // 图片底边落在基线上。键帽不比字的上沿高、几乎不往下挪：往下挪多少、比上沿高多少，这一行就被撑高多少
                // （以前按“中线对齐”往下挪了三分之一个字高，有键帽的行比别的行高出一截，勾选完任务那一行会跳）
                out = out + Text(Image(nsImage: img)).baselineOffset(KeyCapImage.baselineOffset(size))
            } else {
                out = out + Text(verbatim: p.text)
            }
        }
        return out
    }

    struct Part: Equatable { var text: String; var isKey: Bool }

    /// 按按键名切开（最长的先认，⌥⌘R 不会被拆成 ⌥⌘ 和 R）
    nonisolated static func split(_ text: String, keys: [String]) -> [Part] {
        let keys = Array(Set(keys.filter { !$0.isEmpty })).sorted { $0.count > $1.count }
        var out: [Part] = [], plain = "", i = text.startIndex
        func wordChar(_ c: Character?) -> Bool { c.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false }
        while i < text.endIndex {
            let before = i > text.startIndex ? text[text.index(before: i)] : nil
            if !wordChar(before), let k = keys.first(where: { k in
                guard text[i...].hasPrefix(k) else { return false }
                let end = text.index(i, offsetBy: k.count)
                return !wordChar(end < text.endIndex ? text[end] : nil)   // 最长的不合适就试短一点的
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

    /// 键帽比同样的字宽多少（小胶囊按文字量宽度定大小时要加上）
    nonisolated static func extraWidth(_ text: String, size: CGFloat, keys: [String]) -> CGFloat {
        CGFloat(split(text, keys: keys).filter(\.isKey).count) * (KeyCapImage.padding(size) * 2 + 2)
    }
}

/// 键帽图：圆角、细边，底下一道“厚度”；按字号定大小，不比字的上沿高（嵌在一行字里不把行撑高）。
/// 画好的按（键名、字号、深浅、实心）存起来；画图本身不绑主线程（系统可能在别的线程上画）
enum KeyCapImage {
    @MainActor private static var cache: [String: NSImage] = [:]

    nonisolated static func padding(_ size: CGFloat) -> CGFloat { max(3, (size * 0.3).rounded()) }
    /// 整张图的高（含底下的厚度）：和字的上沿差不多
    nonisolated static func height(_ size: CGFloat) -> CGFloat { (size * 0.98).rounded() }
    /// 往下挪一点点（每挪 1pt 行高多 1pt）：大标题挪 2，正文挪 1
    nonisolated static func baselineOffset(_ size: CGFloat) -> CGFloat { size >= 20 ? -2 : size >= 12 ? -1 : 0 }

    @MainActor static func make(_ key: String, size: CGFloat, dark: Bool, accent: Bool) -> NSImage {
        let id = "\(key)|\(size)|\(accent ? "accent" : dark ? "dark" : "light")"   // 实心红的深浅一样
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
        let labelY = depth + (h - ts.height) / 2   // 字在键面上居中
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
