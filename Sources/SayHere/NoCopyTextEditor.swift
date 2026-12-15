import AppKit
import SwiftUI

// MARK: - 不能复制的多行输入框（词表的“以文本编辑”）

/// 词表批量编辑用：能打字、粘贴、删除、全选（全选是为了整段删掉、整段替换），单个词照样能改；
/// 但不能把里面的字拿出去：拷贝 / 剪切（⌘C ⌘X、菜单栏“编辑”、右键菜单）、拖出去、服务菜单、共享、写作工具都不行。
/// 不然“以文本编辑 → ⌘A → ⌘C”就能把整份词表拿走（Willow Voice 的词表也是这样防的）。
/// 辅助功能照常开着（VoiceOver 要读）：所以用辅助功能接口读窗口内容的软件还是读得到，这一点挡不住。
/// 外观和 InkTextEditor 一样（fieldChrome）
struct NoCopyTextEditor: View {
    @Binding var text: String
    var size: CGFloat = 14
    var radius: CGFloat = 12
    var accessibilityLabel = ""
    @State private var focused = false
    /// 点了留白处：加一，让输入框拿到焦点
    @State private var focusRequest = 0

    var body: some View {
        NoCopyTextArea(text: $text, size: size, accessibilityLabel: accessibilityLabel, focused: $focused, focusRequest: focusRequest)
            .padding(10)
            .fieldChrome(focused: focused, radius: radius) { focusRequest += 1 }
    }
}

private struct NoCopyTextArea: NSViewRepresentable {
    @Binding var text: String
    var size: CGFloat
    var accessibilityLabel: String
    @Binding var focused: Bool
    var focusRequest: Int

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NoCopyTextArea
        var lastFocusRequest = 0
        init(_ parent: NoCopyTextArea) { self.parent = parent }

        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            parent.text = tv.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true

        let tv = NoCopyTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 300, height: CGFloat.greatestFiniteMagnitude)
        tv.drawsBackground = false
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = false
        tv.font = .systemFont(ofSize: size)
        tv.textColor = .labelColor
        // 词表里多是人名、产品名：不自动改拼写、不换引号破折号
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        if #available(macOS 15.0, *) { tv.writingToolsBehavior = .none }   // 写作工具能把整段文字拿去改写、拷贝
        tv.string = text
        tv.delegate = context.coordinator
        if !accessibilityLabel.isEmpty { tv.setAccessibilityLabel(accessibilityLabel) }
        tv.onFocusChange = { [weak coordinator = context.coordinator] f in
            // 不在 SwiftUI 更新视图的过程中改状态
            DispatchQueue.main.async { if coordinator?.parent.focused != f { coordinator?.parent.focused = f } }
        }
        scroll.documentView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? NoCopyTextView else { return }
        if tv.string != text {
            let sel = tv.selectedRanges
            tv.string = text
            let len = (text as NSString).length
            tv.selectedRanges = sel.map { NSValue(range: NSIntersectionRange($0.rangeValue, NSRange(location: 0, length: len))) }
        }
        if tv.font?.pointSize != size { tv.font = .systemFont(ofSize: size) }
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            tv.window?.makeFirstResponder(tv)
        }
    }
}

/// 拿不出字的 NSTextView：拷贝、剪切、拖出去、服务、共享都走 writeSelection(to:types:)，一律不写；
/// copy: / cut: 本身也什么都不做（⌘C 由 EditKeys 直接发 copy:，不经过菜单的启用检查），菜单里的这两项灰掉
final class NoCopyTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?

    /// 右键菜单只留这些（粘贴、撤销这类不会把字带出去的）；查询、翻译、用 Google 搜索、共享、服务、朗读、字体等都去掉
    private static let menuActions: Set<Selector> = [
        #selector(NSText.paste(_:)), #selector(NSTextView.pasteAsPlainText(_:)), #selector(NSTextView.pasteAsRichText(_:)),
        #selector(NSText.selectAll(_:)), #selector(NSText.delete(_:)), Selector(("undo:")), Selector(("redo:")),
    ]
    private static let blocked: Set<Selector> = [#selector(NSText.copy(_:)), #selector(NSText.cut(_:))]

    override func copy(_ sender: Any?) { NSSound.beep() }
    override func cut(_ sender: Any?) { NSSound.beep() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let a = item.action, Self.blocked.contains(a) { return false }
        return super.validateMenuItem(item)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if let a = item.action, Self.blocked.contains(a) { return false }
        return super.validateUserInterfaceItem(item)
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }
    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool { false }
    override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool { false }

    /// 服务菜单：只接受把东西放进来的服务，不给把选中文字发出去的
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
        sendType == nil ? super.validRequestor(forSendType: sendType, returnType: returnType) : nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let full = super.menu(for: event) else { return nil }
        let menu = NSMenu(title: full.title)
        for item in full.items {
            guard item.submenu == nil, let a = item.action, Self.menuActions.contains(a) else { continue }
            full.removeItem(item)
            menu.addItem(item)
        }
        return menu.items.isEmpty ? nil : menu
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }
}
