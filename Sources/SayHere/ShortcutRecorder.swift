import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 在设置里录新的快捷键：点一下按钮，按下想用的键。
/// - 按住说话：只按修饰键再全部松开 = 用修饰键（只按了一个就分左右，比如“右 ⌥”；几个一起就是 ⌃⌥）；
///   按下修饰键 + 普通键 = 组合键（⌥Space）
/// - 开始 / 结束：必须是带 ⌘⌥⌃ 的组合键（系统全局快捷键）
/// 录的时候两个快捷键都先停用（Shortcuts.capturing），按下的键不会传给别处；Esc 取消
@MainActor
final class ShortcutCapture: ObservableObject {
    static let shared = ShortcutCapture()
    enum Kind { case talk, toggle, pasteLast }

    @Published private(set) var active: Kind?
    @Published private(set) var live = ""          // 正在按着的修饰键
    @Published var error: (kind: Kind, text: String)?
    private var monitor: Any?
    private var resignObserver: Any?
    private var peak: NSEvent.ModifierFlags = []
    private var pressed: Set<UInt16> = []          // 这次按过的修饰键（keyCode）

    func start(_ kind: Kind) {
        stop()
        active = kind
        error = nil
        live = ""
        peak = []
        pressed = []
        Shortcuts.capturing = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) == true ? nil : e }
        }
        // 切到别的 App / 窗口：取消
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ShortcutCapture.shared.stop() }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        monitor = nil
        resignObserver = nil
        if active != nil { active = nil }
        live = ""
        Shortcuts.capturing = false
    }

    /// 返回 true：这个按键被录制框用掉了，不再往下传
    private func handle(_ e: NSEvent) -> Bool {
        guard let kind = active else { return false }
        switch e.type {
        case .keyDown:
            let flags = Shortcut.normalized(e.modifierFlags, keyCode: e.keyCode)
            if e.keyCode == UInt16(kVK_Escape), flags.isEmpty { stop(); return true }
            finish(Shortcut(modifiers: flags.rawValue, keyCode: e.keyCode), kind)
        case .flagsChanged:
            let flags = e.modifierFlags.intersection(Shortcut.mask)
            if Shortcut.isDown(e.keyCode, in: e.modifierFlags) { pressed.insert(e.keyCode) }
            if !flags.isEmpty {
                peak.formUnion(flags)
                live = pressed.count == 1 ? Shortcut(modifiers: peak.rawValue, side: pressed.first).display : Shortcut(modifiers: peak.rawValue).display
            } else if !peak.isEmpty {
                // 修饰键全部松开、中间没按别的键：用修饰键本身
                let s = pressed.count == 1 ? Shortcut(modifiers: peak.rawValue, side: pressed.first) : Shortcut(modifiers: peak.rawValue)
                peak = []
                pressed = []
                live = ""
                finish(s, kind)
            }
        default:
            break
        }
        return true
    }

    private func finish(_ s: Shortcut, _ kind: Kind) {
        error = nil
        switch kind {
        case .talk:
            guard s.validForTalk else { error = (kind, L.t("main.key.invalidTalk")); return }
            guard s != Shortcuts.toggle, s != Shortcuts.pasteLast else { error = (kind, L.t("main.key.same")); return }
            stop()
            Shortcuts.talk = s
            if !AX.isTrusted { Permissions.requestAX() }
        case .toggle, .pasteLast:
            // 都是系统全局快捷键：要有普通键、带 ⌘⌥⌃
            guard s.keyCode != nil else { error = (kind, L.t("main.key.needKey")); return }
            guard s.validForToggle else { error = (kind, L.t("main.key.invalidToggle")); return }
            let others = kind == .toggle ? [Shortcuts.talk, Shortcuts.pasteLast] : [Shortcuts.talk, Shortcuts.toggle]
            guard !others.contains(s) else { error = (kind, L.t("main.key.same")); return }
            stop()
            let ok = kind == .toggle ? Shortcuts.setToggle(s) : Shortcuts.setPasteLast(s)
            if !ok { error = (kind, L.t("main.key.taken")) }
        }
        Prefs.shared.changed()
    }

    func reset(_ kind: Kind) {
        stop()
        error = nil
        switch kind {
        case .talk: Shortcuts.talk = .fn
        case .toggle: _ = Shortcuts.setToggle(.optionCommandR)
        case .pasteLast:
            // 默认的 ⌃⌥V 也可能被别的 App 占着：照样记成默认，页面上会提示被占用
            if !Shortcuts.setPasteLast(.controlOptionV) { Shortcuts.pasteLast = .controlOptionV }
        }
        Prefs.shared.changed()
    }
}

/// 显示当前快捷键的按钮；点一下开始录新的
struct ShortcutField: View {
    var kind: ShortcutCapture.Kind
    var disabled = false
    /// 大一号（设置向导里用：那里的按键框偏小）；设置页用默认的
    var large = false
    @ObservedObject private var capture = ShortcutCapture.shared
    @ObservedObject private var prefs = Prefs.shared
    @State private var hover = false

    private var current: Shortcut {
        switch kind {
        case .talk: return Shortcuts.talk
        case .toggle: return Shortcuts.toggle
        case .pasteLast: return Shortcuts.pasteLast
        }
    }
    private var isDefault: Bool {
        switch kind {
        case .talk: return current == .fn
        case .toggle: return current == .optionCommandR
        case .pasteLast: return current == .controlOptionV
        }
    }

    private var radius: CGFloat { large ? 10 : 9 }

    var body: some View {
        let recording = capture.active == kind
        HStack(spacing: 6) {
            if !isDefault, !recording {
                Button { capture.reset(kind) } label: {
                    IconView(icon: .reset, size: large ? 15 : 14, color: MP.muted)
                        .frame(width: large ? 30 : 26, height: large ? 30 : 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(L.t("main.key.reset")).accessibilityLabel(L.t("main.key.reset"))
            }
            Button { recording ? capture.stop() : capture.start(kind) } label: {
                HStack(spacing: 8) {
                    if recording {
                        Circle().fill(MP.red).frame(width: 7, height: 7)
                            .phaseAnimator([1.0, 0.3]) { c, o in c.opacity(o) } animation: { _ in .easeInOut(duration: 0.6) }
                        Text(capture.live.isEmpty ? L.t("main.key.press") : capture.live)
                            .font(.system(size: large ? 14 : 13, weight: .medium)).foregroundStyle(capture.live.isEmpty ? MP.muted : MP.ink)
                    } else {
                        Text(current.display).font(.system(size: large ? 17 : 14, weight: .semibold, design: .rounded))
                    }
                }
                .lineLimit(1)
                .padding(.horizontal, large ? 16 : 14).frame(minWidth: large ? 128 : 112, minHeight: large ? 40 : 34)
                .background(RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(recording ? MP.red.opacity(0.08) : (hover ? MP.soft.opacity(0.6) : MP.panel)))
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(recording ? MP.red : MP.line, lineWidth: recording ? 1.5 : 1))
                .overlay(alignment: .bottom) {
                    if !recording {
                        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(MP.line).frame(height: 2).padding(.horizontal, 3)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .help(L.t("main.key.hint"))
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        }
        .opacity(disabled ? 0.45 : 1)
        .disabled(disabled)
        .animation(.easeOut(duration: 0.15), value: recording)
        .onDisappear { if capture.active == kind { capture.stop() } }
    }
}
