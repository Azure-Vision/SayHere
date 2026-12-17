import AppKit
import SwiftUI

/// The "Send Feedback" window: opened from the context menu's "Send Feedback…", the main window's sidebar and the "About" page.
/// Message (required) + contact (optional) + optionally the latest recording; diagnostics of the last 10 recordings are attached automatically
/// (only timings, transcription method and error reasons, no content).
/// When it can't be sent (offline, backend endpoint not live yet) it says so, with retry, or copy the diagnostics to send them to us another way.
@MainActor
final class FeedbackWindow: NSObject, NSWindowDelegate {
    static let shared = FeedbackWindow()
    private var window: NSWindow?

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = window { w.makeKeyAndOrderFront(nil); return }
        let w = MainNSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = L.t("fb.title")
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        switch MainWindow.appearance {
        case "light": w.appearance = NSAppearance(named: .aqua)
        case "dark": w.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        w.contentView = NSHostingView(rootView: FeedbackView(model: FeedbackModel(), close: { [weak w] in w?.close() }))
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil   // next time it opens as a blank new form
    }
}

@MainActor
final class FeedbackModel: ObservableObject {
    enum Phase: Equatable { case editing, sending, sent, failed }

    @Published var message = ""
    @Published var contact = ""
    @Published var attach = false
    @Published var phase = Phase.editing
    @Published var copied = false
    /// The latest recording (whether or not it processed successfully: the one stuck in transcription is exactly the one most worth seeing)
    let latest: (dir: URL, date: Date, preview: String?)?

    init() {
        latest = Self.latestSession()
    }

    var canSend: Bool { !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && phase != .sending }

    func send() {
        guard canSend else { return }
        phase = .sending
        let msg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let who = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = attach ? latest?.dir : nil
        Task {
            do {
                try await Feedback.send(message: msg, contact: who.isEmpty ? nil : who, attach: dir)
                phase = .sent
            } catch {
                phase = .failed
            }
        }
    }

    /// Fallback when it can't be sent: copy the message, contact and diagnostics as one block of text
    func copyDiagnostics() {
        var body: [String: Any] = ["message": message, "version": Telemetry.version,
                                   "os": ProcessInfo.processInfo.operatingSystemVersionString, "diagnostics": Feedback.recentDiagnostics()]
        if !contact.isEmpty { body["contact"] = contact }
        if let latest { body["latest_session"] = latest.dir.lastPathComponent }
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        Clipboard.copyPlain(String(decoding: data, as: UTF8.self))
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.copied = false }
    }

    private static func latestSession() -> (dir: URL, date: Date, preview: String?)? {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: Storage.sessionsRoot, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey],
                                                options: [.skipsHiddenFiles])) ?? []
        let latest = dirs.compactMap { d -> (URL, Date)? in
            guard (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            return (d, (try? d.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }.max { $0.1 < $1.1 }
        guard let (dir, date) = latest else { return nil }
        let speech = History.item(at: dir)?.speech
        return (dir, date, speech.flatMap { $0.isEmpty ? nil : History.joinSentences($0.components(separatedBy: .newlines)) })
    }
}

struct FeedbackView: View {
    @ObservedObject var model: FeedbackModel
    var close: () -> Void
    @FocusState private var messageFocused: Bool
    @FocusState private var contactFocused: Bool

    var body: some View {
        Group {
            if model.phase == .sent { sent } else { form }
        }
        .frame(width: 560, height: 640)
        .background(MP.panel)
        .foregroundStyle(MP.ink)
        .environment(\.layoutDirection, L.isRightToLeft ? .rightToLeft : .leftToRight)
        .onExitCommand(perform: close)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L.t("fb.title")).font(.system(size: 26, weight: .semibold)).kerning(-0.5)
                Text(L.t("fb.sub")).font(.system(size: 13.5)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 22)

            label(L.t("fb.message"))
            // Field appearance (hover, focus ring): see Fields.swift
            InkTextEditor(text: $model.message, placeholder: L.t("fb.messagePlaceholder"), focus: $messageFocused)
                .frame(height: 170)
                .padding(.bottom, 18)

            label(L.t("fb.contact"))
            InkTextField(placeholder: L.t("fb.contactPlaceholder"), text: $model.contact, focus: $contactFocused, size: 14)
                .padding(.bottom, 18)

            Toggle(isOn: $model.attach) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L.t("fb.attach")).font(.system(size: 13.5, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    Text(attachDetail).font(.system(size: 12)).foregroundStyle(MP.muted).lineLimit(1).truncationMode(.tail)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(model.latest == nil)
            .padding(.bottom, 14)

            Text(L.t("fb.diagNote")).font(.system(size: 12)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 16)

            if model.phase == .failed {
                HStack(alignment: .top, spacing: 10) {
                    Circle().fill(MP.red).frame(width: 7, height: 7).padding(.top, 5)
                    Text(L.t("fb.failed")).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(MP.red.opacity(0.07)))
                .padding(.bottom, 14)
            }

            HStack(spacing: 10) {
                if model.phase == .failed {
                    Button(model.copied ? L.t("fb.copied") : L.t("fb.copyDiag")) { model.copyDiagnostics() }.buttonStyle(SoftButtonStyle())
                }
                Spacer()
                Button(L.t("main.cancel"), action: close).buttonStyle(SoftButtonStyle()).disabled(model.phase == .sending)
                Button { model.send() } label: {
                    HStack(spacing: 7) {
                        if model.phase == .sending { ProgressView().controlSize(.small).tint(MP.panel) }
                        Text(model.phase == .sending ? L.t("fb.sending") : (model.phase == .failed ? L.t("fb.retry") : L.t("fb.send")))
                    }
                }
                .buttonStyle(InkButtonStyle())
                .disabled(!model.canSend)
                .opacity(model.canSend || model.phase == .sending ? 1 : 0.4)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.horizontal, 36).padding(.top, 48).padding(.bottom, 28)
        .onAppear { messageFocused = true }
    }

    private var sent: some View {
        VStack(spacing: 14) {
            Spacer()
            IconView(icon: .check, size: 26, color: MP.green, weight: 2.4)
                .frame(width: 58, height: 58).background(Circle().fill(MP.green.opacity(0.12)))
            Text(L.t("fb.sent")).font(.system(size: 22, weight: .semibold))
            Text(L.t(model.contact.trimmingCharacters(in: .whitespaces).isEmpty ? "fb.sentDetail" : "fb.sentDetailContact"))
                .font(.system(size: 13.5)).foregroundStyle(MP.muted).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L.t("fb.close"), action: close).buttonStyle(InkButtonStyle()).keyboardShortcut(.defaultAction)
        }
        .padding(40)
        .frame(maxWidth: .infinity)
    }

    private var attachDetail: String {
        guard let l = model.latest else { return L.t("fb.noRecording") }
        let when = Fmt.day(l.date) + " " + Fmt.time(l.date)
        return L.t("fb.attachWhich", l.preview.map { when + " · " + $0 } ?? when)
    }

    private func label(_ s: String) -> some View {
        Text(s).font(.system(size: 13, weight: .semibold)).foregroundStyle(MP.muted).padding(.bottom, 8)
    }
}
