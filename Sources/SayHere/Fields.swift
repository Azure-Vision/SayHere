import AppKit
import SwiftUI

// MARK: - 输入框统一外观
// 主窗口和反馈窗口里所有输入框（词表添加框、搜索框、反馈留言 / 联系方式、词表批量编辑）都用这一套：
// - 平时：浅浅的底色 + 细描边，看得出是能输入的地方；
// - 鼠标移上去：底色、描边略加深，光标变成文本光标；点到图标、四周留白处也能点进去；
// - 点进去：底变亮、墨色细环 + 外面一圈淡淡的光晕 + 很轻的投影（不用信号红，免得像出错）；
// - 有内容时左边的图标从淡灰变成墨色（词表的“＋”变成可以点的实心按钮），占位文字在点进去时变淡。

extension MP {
    static let field = dyn(0xF6F4F0, 0x19191B)          // 平时的底
    static let fieldHover = dyn(0xF0EDE7, 0x1F1F22)     // 悬停
    static let fieldFocus = dyn(0xFFFFFF, 0x1D1D20)     // 点进去
    static let fieldEdge = dyn(0xE3DFD7, 0x2D2D30)
    static let fieldEdgeHover = dyn(0xCDC8BE, 0x47474C)
    static let fieldRing = dyn(0x7A756C, 0x8E8A82)      // 焦点细环（太黑像粗边框，用暖灰 + 外圈光晕）
}

/// 只给 `--main-preview fields` 用：不用真的移鼠标、点进去，就能截出悬停 / 焦点状态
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
    /// 输入框的底、描边、焦点环、悬停和文本光标。`focus`：点到留白处时把焦点给输入框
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
                // 焦点时外面一圈淡淡的光晕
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

/// 输入框的留白处：点了把焦点给输入框。
/// 主窗口点“输入框以外”的地方会让输入框失去焦点（MainNSWindow.sendEvent），这块算输入框的一部分，所以已经点进去时再点留白，光标不会丢。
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

// MARK: - 单行输入框

/// 单行输入框：左边可以放图标，右边可以放按钮。占位文字自己画（系统的占位颜色在深色下太淡，也不能随焦点变化）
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

/// 输入框左边的图标：平时淡灰，点进去或有内容时变成墨色
struct FieldIcon: View {
    var icon: Icon
    var active: Bool
    var size: CGFloat = 14
    var body: some View {
        IconView(icon: icon, size: size, color: active ? MP.ink : MP.faint)
            .allowsHitTesting(false)
    }
}

/// 输入框里的小按钮（清空、关闭）：光标是普通箭头，悬停变深
struct FieldInlineButton: View {
    var icon: Icon = .close
    var help: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            // 实心小圆里一个 ×（和图标同一套线条）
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

// MARK: - 多行输入框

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

// MARK: - 状态一览（--main-preview fields 截图核对用）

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
