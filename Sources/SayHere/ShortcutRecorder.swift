import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Records a new shortcut in Settings: click the button, then press the keys you want.
/// - Hold to talk: pressing only modifiers and releasing them all = use the modifiers
///   (a single one keeps its side, e.g. "Right ⌥"; several together are ⌃⌥);
///   pressing modifiers + a regular key = a combination (⌥Space)
/// - Start / stop: must be a combination with ⌘⌥⌃ (a global system shortcut)
/// While recording, both shortcuts are paused (Shortcuts.capturing) and pressed keys go nowhere else; Esc cancels
@MainActor
final class ShortcutCapture: ObservableObject {
    static let shared = ShortcutCapture()
    enum Kind { case talk, toggle, pasteLast }

    @Published private(set) var active: Kind?
    @Published private(set) var live = ""          // modifiers held right now
    @Published var error: (kind: Kind, text: String)?
    private var monitor: Any?
    private var resignObserver: Any?
    private var peak: NSEvent.ModifierFlags = []
    private var pressed: Set<UInt16> = []          // modifiers pressed this time (keyCode)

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
        // Switched to another app / window: cancel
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

    /// Returns true: the recorder field used this key, so it isn't passed on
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
                // All modifiers released with no other key in between: use the modifiers themselves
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
            // Both are global system shortcuts: need a regular key with ⌘⌥⌃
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
            // The default ⌃⌥V may also be taken by another app: record it as the default anyway, and the page shows that it's taken
            if !Shortcuts.setPasteLast(.controlOptionV) { Shortcuts.pasteLast = .controlOptionV }
        }
        Prefs.shared.changed()
    }
}

/// The button showing the current shortcut; click it to record a new one
struct ShortcutField: View {
    var kind: ShortcutCapture.Kind
    var disabled = false
    /// One size larger (for the setup guide: the key boxes there were too small); the Settings page uses the default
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
