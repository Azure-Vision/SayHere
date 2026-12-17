import AppKit
import SwiftUI

// MARK: - Unified text field look
// Every text field in the main window and the feedback window (dictionary add field, search
// fields, feedback message / contact, dictionary bulk edit) uses this one style:
// - At rest: a light tint + thin border, so it reads as a place to type;
// - Hover: tint and border slightly darker, the cursor becomes an I-beam; clicking on the icon or the padding around also focuses it;
// - Focused: lighter background, a thin ink ring + a faint glow around it + a very light shadow (no signal red, so it doesn't look like an error);
// - With content: the icon on the left goes from light grey to ink (the dictionary's "+"
//   becomes a solid clickable button), and the placeholder fades when focused.

extension MP {
    static let field = dyn(0xF6F4F0, 0x19191B)          // at rest
    static let fieldHover = dyn(0xF0EDE7, 0x1F1F22)     // hover
    static let fieldFocus = dyn(0xFFFFFF, 0x1D1D20)     // focused
    static let fieldEdge = dyn(0xE3DFD7, 0x2D2D30)
    static let fieldEdgeHover = dyn(0xCDC8BE, 0x47474C)
    static let fieldRing = dyn(0x7A756C, 0x8E8A82)      // focus ring (pure black looks like a thick border, so warm grey + an outer glow)
}

/// Only for `--main-preview fields`: captures the hover / focus states without actually moving the mouse or clicking in
struct FieldPreview: Equatable {
    var hover = false
    var focused = false
}

private struct FieldPreviewKey: EnvironmentKey {
    static let defaultValue: FieldPreview? = nil
}

extension EnvironmentValues {
    var fieldPreview: FieldPreview? {
        get { self[FieldPreviewKey.self] }
        set { self[FieldPreviewKey.self] = newValue }
    }
}

extension View {
    /// A text field's background, border, focus ring, hover and I-beam cursor. `focus`: gives the field focus when the padding is clicked
    func fieldChrome(focused: Bool, radius: CGFloat = 10, focus: @escaping () -> Void) -> some View {
        modifier(FieldChrome(focused: focused, radius: radius, focus: focus))
    }
}

private struct FieldChrome: ViewModifier {
    var focused: Bool
    var radius: CGFloat
    var focus: () -> Void
    @State private var hover = false
    @Environment(\.fieldPreview) private var preview
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        let f = preview?.focused ?? focused
        let h = (preview?.hover ?? hover) && enabled
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(f ? MP.fieldFocus : h ? MP.fieldHover : MP.field)
                        .shadow(color: .black.opacity(f ? 0.06 : 0), radius: 5, y: 1.5)
                    FieldClickArea(action: focus)
                }
            }
            .overlay { shape.strokeBorder(f ? MP.fieldRing : h ? MP.fieldEdgeHover : MP.fieldEdge, lineWidth: 1).allowsHitTesting(false) }
            .background {
                // A faint glow around it when focused
                RoundedRectangle(cornerRadius: radius + 3.5, style: .continuous)
                    .strokeBorder(MP.ink.opacity(0.08), lineWidth: 3.5)
                    .padding(-3.5)
                    .opacity(f ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .pointerStyleIfAvailable(.text)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.15), value: f)
            .animation(.easeOut(duration: 0.12), value: h)
    }
}

/// A text field's padding: clicking it gives the field focus.
/// In the main window, clicking "outside a text field" makes it lose focus (MainNSWindow.sendEvent); this
/// counts as part of the field, so clicking the padding when already focused doesn't lose the caret.
final class FieldClickView: NSView {
    var action: () -> Void = {}
    override func mouseDown(with event: NSEvent) { action() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct FieldClickArea: NSViewRepresentable {
    var action: () -> Void
    func makeNSView(context: Context) -> FieldClickView {
        let v = FieldClickView()
        v.action = action
        return v
    }
    func updateNSView(_ v: FieldClickView, context: Context) { v.action = action }
}

// MARK: - Single-line text field

/// Single-line text field: optional icon on the left and buttons on the right. Draws its own
/// placeholder (the system placeholder color is too faint in dark mode and can't change with focus)
struct InkTextField<Leading: View, Trailing: View>: View {
    var placeholder: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    var size: CGFloat = 13.5
    var height: CGFloat = 38
    var radius: CGFloat = 10
    var submit: () -> Void = {}
    @ViewBuilder var leading: (_ focused: Bool) -> Leading
    @ViewBuilder var trailing: (_ focused: Bool) -> Trailing
    @Environment(\.fieldPreview) private var preview

    var body: some View {
        let f = preview?.focused ?? focus.wrappedValue
        HStack(spacing: 8) {
            leading(f)
            TextField(placeholder, text: $text, prompt: Text(""))
                .textFieldStyle(.plain).font(.system(size: size))
                .focused(focus)
                .onSubmit(submit)
                .overlay(alignment: .leading) {
                    if text.isEmpty {
                        Text(placeholder).font(.system(size: size)).foregroundStyle(MP.faint).lineLimit(1)
                            .opacity(f ? 0.65 : 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            trailing(f)
        }
        .padding(.horizontal, 12).frame(height: height)
        .fieldChrome(focused: f, radius: radius) { focus.wrappedValue = true }
    }
}

extension InkTextField where Leading == EmptyView, Trailing == EmptyView {
    init(placeholder: String, text: Binding<String>, focus: FocusState<Bool>.Binding,
         size: CGFloat = 13.5, height: CGFloat = 38, radius: CGFloat = 10, submit: @escaping () -> Void = {}) {
        self.init(placeholder: placeholder, text: text, focus: focus, size: size, height: height, radius: radius, submit: submit,
                  leading: { _ in EmptyView() }, trailing: { _ in EmptyView() })
    }
}

/// The icon on the left of a text field: light grey at rest, ink when focused or with content
struct FieldIcon: View {
    var icon: Icon
    var active: Bool
    var size: CGFloat = 14
    var body: some View {
        IconView(icon: icon, size: size, color: active ? MP.ink : MP.faint)
            .allowsHitTesting(false)
    }
}

/// Small button inside a text field (clear, close): normal arrow cursor, darker on hover
struct FieldInlineButton: View {
    var icon: Icon = .close
    var help: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            // An × in a small solid circle (same strokes as the icons)
            IconView(icon: icon, size: 8, color: MP.fieldFocus, weight: 1.4)
                .frame(width: 15, height: 15)
                .background(Circle().fill(hover ? MP.muted : MP.faint))
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyleIfAvailable(.arrow)
        .onHover { hover = $0 }
        .help(help).accessibilityLabel(help)
    }
}

// MARK: - Multi-line text field

struct InkTextEditor: View {
    @Binding var text: String
    var placeholder = ""
    var focus: FocusState<Bool>.Binding
    var size: CGFloat = 14
    var radius: CGFloat = 12
    @Environment(\.fieldPreview) private var preview

    var body: some View {
        let f = preview?.focused ?? focus.wrappedValue
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.system(size: size)).scrollContentBackground(.hidden)
                .focused(focus)
                .padding(10)
            if text.isEmpty && !placeholder.isEmpty {
                Text(placeholder).font(.system(size: size)).foregroundStyle(MP.faint)
                    .opacity(f ? 0.65 : 1)
                    .padding(.horizontal, 15).padding(.vertical, 10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .fieldChrome(focused: f, radius: radius) { focus.wrappedValue = true }
    }
}

// MARK: - State overview (for checking screenshots with --main-preview fields)

struct FieldGallery: View {
    @State private var empty = ""
    @State private var filled = "Kubernetes"
    @FocusState private var a: Bool
    @FocusState private var b: Bool

    private let states: [(String, FieldPreview)] = [
        ("rest", FieldPreview()), ("hover", FieldPreview(hover: true)), ("focus", FieldPreview(focused: true)),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(states, id: \.0) { name, state in
                VStack(alignment: .leading, spacing: 10) {
                    Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(MP.faint)
                    HStack(alignment: .top, spacing: 16) {
                        DictionaryAddField(text: $empty, focus: $a, add: {})
                        DictionaryAddField(text: $filled, focus: $b, add: {})
                    }
                    HStack(alignment: .top, spacing: 16) {
                        SearchField(text: $empty, placeholder: L.t("main.home.search")).frame(width: 240)
                        SearchField(text: $filled, placeholder: L.t("main.home.search")).frame(width: 240)
                        InkTextField(placeholder: L.t("fb.contactPlaceholder"), text: $empty, focus: $a)
                    }
                }
                .environment(\.fieldPreview, state)
            }
            InkTextEditor(text: $empty, placeholder: L.t("fb.messagePlaceholder"), focus: $a)
                .frame(height: 90)
                .environment(\.fieldPreview, FieldPreview(focused: true))
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MP.panel)
        .foregroundStyle(MP.ink)
    }
}
