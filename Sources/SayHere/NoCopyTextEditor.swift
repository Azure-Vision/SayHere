import AppKit
import SwiftUI

// MARK: - Multi-line text field that can't be copied from (the dictionary's "Edit as Text")

/// For bulk-editing the dictionary: typing, pasting, deleting and Select All work (Select All is for deleting or replacing the whole thing),
/// single words can still be edited;
/// but the text can't be taken out: copy / cut (⌘C ⌘X, the menu bar's "Edit", the context menu), dragging out, the Services menu,
/// Share and Writing Tools are all blocked.
/// Otherwise "Edit as Text → ⌘A → ⌘C" would walk off with the whole dictionary (Willow Voice guards its dictionary the same way).
/// Accessibility stays on (VoiceOver needs to read it): so software that reads window contents through the Accessibility API can still read it;
/// that can't be blocked.
/// Looks the same as InkTextEditor (fieldChrome)
struct NoCopyTextEditor: View {
    @Binding var text: String
    var size: CGFloat = 14
    var radius: CGFloat = 12
    var accessibilityLabel = ""
    @State private var focused = false
    /// Clicked on empty space: increment, so the field gets focus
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
        // The dictionary is mostly names and product names: no automatic spelling correction, no smart quotes or dashes
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        if #available(macOS 15.0, *) { tv.writingToolsBehavior = .none }   // Writing Tools could take the whole text to rewrite or copy
        tv.string = text
        tv.delegate = context.coordinator
        if !accessibilityLabel.isEmpty { tv.setAccessibilityLabel(accessibilityLabel) }
        tv.onFocusChange = { [weak coordinator = context.coordinator] f in
            // Don't change state while SwiftUI is updating views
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

/// An NSTextView the text can't be taken out of: copy, cut, drag out, Services and Share all go through writeSelection(to:types:), which never writes;
/// copy: / cut: themselves do nothing either (EditKeys sends copy: for ⌘C directly, skipping the menu's validation), and those two menu items are grayed out
final class NoCopyTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?

    /// The context menu keeps only these (paste, undo and the like, which don't carry text out); Look Up, Translate, Search with Google, Share,
    /// Services, Speech, Font etc. are removed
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

    /// Services menu: only accept services that put things in, none that send the selected text out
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
