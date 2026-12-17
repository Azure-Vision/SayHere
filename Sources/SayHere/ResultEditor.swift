import AppKit
import SwiftUI

/// The editable content of the result card: session.md split into blocks (speech, and actions, mostly with screenshots), which can be edited,
/// deleted and dragged to reorder.
/// Each change (after a 0.4 s pause) is written back to session.md (the original is saved as session.orig.md before the first edit) and put on the
/// clipboard again:
/// whatever it's pasted into afterwards (an agent, Lark, Slack, WeChat…) gets the edited version (each one's format is regenerated from session.md).
@MainActor
final class ResultDraft: ObservableObject {
    enum Kind { case speech, action }
    struct Unit: Identifiable, Equatable {
        var id = UUID()
        var kind: Kind
        /// Speech: the text shown and edited on the card; actions: the original line from session.md ("> Click (00:01, App, screenshot `/…/1.jpg`)",
        /// older ones have no "screenshot"), written back as is
        var text: String
        var image: URL? = nil
        /// The action's caption on the card ("Click (Safari)"); actions without a screenshot show as a small tag
        var caption = ""
    }

    @Published var units: [Unit] { didSet { if units != oldValue { changed() } } }
    /// The user touched the card (clicked, dragged, edited): no longer auto-dismissed
    @Published var touched = false
    var edited: Bool { units != original }
    let dir: URL
    private let original: [Unit]
    private let footer: [String]
    private var saveWork: DispatchWorkItem?
    private var copyTask: Task<Void, Never>?

    init(session text: String, dir: URL) {
        self.dir = dir
        var units: [Unit] = [], footer: [String] = []
        for para in text.components(separatedBy: "\n\n").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !para.isEmpty {
            // The last line with the note for the agent: not shown, kept as is at the end
            if para.contains(Storage.guideReference) || para.contains(Storage.agentGuideURL.path) { footer.append(para); continue }
            var speech: [String] = []
            func flush() {
                if !speech.isEmpty { units.append(Unit(kind: .speech, text: speech.joined(separator: "\n"))); speech = [] }
            }
            for line in para.components(separatedBy: "\n") {
                if line.hasPrefix("> ") || line.hasPrefix("- ") {
                    flush()
                    let parsed = Clipboard.parse(line).first?.first
                    var caption = parsed?.text ?? line
                    if caption.hasPrefix("• ") { caption.removeFirst(2) }
                    units.append(Unit(kind: .action, text: line, image: parsed?.image, caption: caption))
                } else {
                    speech.append(line)
                }
            }
            flush()
        }
        self.units = units
        self.original = units
        self.footer = footer
    }

    /// The full edited session.md. If every screenshot was deleted, the last line gets the screen recording path (same as generated when there are no screenshots)
    func sessionText() -> String {
        var tail = footer
        // The line without the recording path (also recognized from older versions with no space after the URL)
        if !units.contains(where: { $0.image != nil }),
           let i = tail.firstIndex(where: { $0.contains(Storage.guideReference) && !$0.contains(".mp4") }) {
            tail[i] = Storage.footer(video: "`" + Storage.videoURL(in: dir).path + "`")
        }
        let body = units.compactMap { u -> String? in
            let t = u.kind == .speech ? u.text.trimmingCharacters(in: .whitespacesAndNewlines) : u.text
            return t.isEmpty ? nil : t
        }
        return (body + tail).joined(separator: "\n\n") + "\n"
    }

    func revert() { units = original }

    /// The paragraphs whose text was edited (original, edited): used to learn the words the user corrected (CorrectionLearner)
    func speechEdits() -> [(original: String, edited: String)] {
        original.compactMap { o in
            guard o.kind == .speech, let u = units.first(where: { $0.id == o.id }), u.text != o.text else { return nil }
            return (o.text, u.text)
        }
    }

    /// Deleted actions: in session.orig.md but not in session.md; those entries carry removed in the timeline uploaded by "Help improve"
    /// (Contribute.removedActions)
    func remove(_ id: UUID) {
        touched = true
        units.removeAll { $0.id == id }
    }

    func move(_ id: UUID, before target: UUID) {
        guard id != target, let from = units.firstIndex(where: { $0.id == id }),
              let to = units.firstIndex(where: { $0.id == target }) else { return }
        touched = true
        units.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }

    private func changed() {
        touched = true
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// When the card closes: save unsaved changes right away
    func flush() {
        guard let work = saveWork else { return }
        work.cancel()
        saveWork = nil
        save()
    }

    private func save() {
        saveWork = nil
        let text = sessionText()
        let md = dir.appendingPathComponent("session.md"), backup = dir.appendingPathComponent("session.orig.md")
        if !FileManager.default.fileExists(atPath: backup.path) { try? FileManager.default.copyItem(at: md, to: backup) }
        try? text.write(to: md, atomically: true, encoding: .utf8)
        // Copy in order: if the previous one is slow (generating the Lark format, the recording cover), it mustn't hit the clipboard after the next one
        let dir = dir, prev = copyTask
        copyTask = Task { await prev?.value; await Clipboard.copy(session: text, dir: dir) }
    }
}

/// The editable result card: click text to edit (Return or clicking elsewhere ends it), drag any block to move it, hover to show the delete button
struct ResultEditor: View {
    @ObservedObject var draft: ResultDraft
    /// false: for rendering preview images (ImageRenderer can't draw scroll views and text fields)
    var interactive = true
    var onClose: () -> Void
    /// The size of the whole card (including the shadow margin) changed: the window follows
    var onSize: (CGSize) -> Void = { _ in }
    /// Max height of the content area (scrolls beyond it): just enough to fit the setup assistant's "Try it once" success page
    var maxBodyHeight: CGFloat = ResultEditor.maxBody
    @State private var contentHeight: CGFloat = 0
    @State private var dragging: UUID?
    @State private var editing: UUID?
    @State private var hovered: UUID?
    @FocusState private var focused: UUID?
    @State private var shown = false
    @State private var canRetranscribe = false   // the screen recording and raw events are still there (checked once when the card appears)
    @State private var retranscribing = false
    @State private var retranscribeError: String?
    static let width: CGFloat = 420
    static let maxBody: CGFloat = 460

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().opacity(0.6)
            if interactive {
                ScrollView {
                    content.background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
                }
                .frame(height: min(max(contentHeight, 44), maxBodyHeight))
                .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
            } else {
                content
            }
            FreePlanLine()   // Free plan: "Transcribed on this Mac · upgrade for faster, more accurate cloud transcription" (DowngradeNotice.swift); draws nothing otherwise
        }
        .frame(width: Self.width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 18, y: 6)
        .padding(20)   // room for the shadow
        .scaleEffect(shown || !interactive ? 1 : 0.92, anchor: .bottom)
        .opacity(shown || !interactive ? 1 : 0)
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) { shown = true }
            // Also hidden if the text was edited before (session.orig.md exists): it would replace the edits (the recording details in the main window allow it,
            // asking first)
            if interactive { canRetranscribe = Retranscribe.canRun(draft.dir) && !Retranscribe.edited(draft.dir) }
        }
        .onGeometryChange(for: CGSize.self, of: { $0.size }, action: onSize)
        .onExitCommand { if editing != nil { endEditing() } else { onClose() } }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.t("card.copied")).font(.system(size: 13, weight: .semibold))
                Text(L.t("card.editHint")).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let e = retranscribeError {
                    Text(e).font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if draft.edited {
                Button(L.t("card.revert")) { endEditing(); draft.revert() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).frame(height: 20)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            } else if canRetranscribe {
                // Re-transcribe and clean up from the screen recording, replacing the speech, screenshots unchanged (Retranscribe). Hidden when the text was edited
                // (it would overwrite the edits)
                Button(retranscribing ? L.t("retx.running") : L.t("retx.button")) { retranscribe() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).frame(height: 20)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .disabled(retranscribing)
                    .help(L.t("retx.help"))
            }
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
    }

    /// Re-transcribe: the new result goes on the clipboard (the card's content is what's on the clipboard);
    /// if the card is still open it switches to the new content
    private func retranscribe() {
        endEditing()
        draft.touched = true   // don't auto-dismiss while transcribing
        retranscribing = true
        retranscribeError = nil
        let dir = draft.dir
        Task { @MainActor in
            do {
                let text = try await Retranscribe.run(dir: dir)
                await Clipboard.copy(session: text, dir: dir)
                History.shared.reload()
                if PillController.shared.shownResultDir == dir { PillController.shared.showResult(session: text, dir: dir) }
            } catch {
                retranscribeError = error.localizedDescription
            }
            retranscribing = false
        }
    }

    /// Consecutive screenshots two per row; speech and actions without a screenshot one row each
    private var groups: [[ResultDraft.Unit]] {
        var out: [[ResultDraft.Unit]] = []
        for u in draft.units {
            if u.image != nil, let last = out.last?.last, last.image != nil { out[out.count - 1].append(u) } else { out.append([u]) }
        }
        return out
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if draft.units.isEmpty {
                Text(L.t("card.empty")).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            ForEach(groups, id: \.first!.id) { g in
                if g[0].image != nil {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(g) { imageCell($0) }
                    }
                } else if g[0].kind == .speech {
                    speechRow(g[0])
                } else {
                    actionChip(g[0])
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Blocks

    private func speechRow(_ u: ResultDraft.Unit) -> some View {
        Group {
            if editing == u.id {
                TextField("", text: textBinding(u.id), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .focused($focused, equals: u.id)
                    .onSubmit { endEditing() }
            } else {
                Text(u.text).font(.system(size: 13)).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .pointerStyleIfAvailable(.text)   // click the text to edit it
                    .onTapGesture { beginEditing(u.id) }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(editing == u.id ? 0.07 : hovered == u.id ? 0.04 : 0)))
        // The block being edited: thin outline, matching the focus ring of the main window's text fields
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(Color.primary.opacity(editing == u.id ? 0.32 : 0), lineWidth: 1).allowsHitTesting(false))
        .overlay(alignment: .topTrailing) { if hovered == u.id && editing != u.id { deleteButton(u.id).offset(x: 6, y: -6) } }
        .padding(.horizontal, -6)
        .modifier(Reorderable(id: u.id, enabled: editing != u.id, active: interactive, draft: draft, dragging: $dragging, hovered: $hovered))
    }

    private func imageCell(_ u: ResultDraft.Unit) -> some View {
        Thumbnail(url: u.image!)
            .onTapGesture { NSWorkspace.shared.open(u.image!) }
            .overlay(alignment: .topTrailing) { if hovered == u.id { deleteButton(u.id).padding(5) } }
            .opacity(dragging == u.id ? 0.4 : 1)
            .modifier(Reorderable(id: u.id, enabled: true, active: interactive, draft: draft, dragging: $dragging, hovered: $hovered))
    }

    private func actionChip(_ u: ResultDraft.Unit) -> some View {
        HStack(spacing: 4) {
            Text(u.caption).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            if hovered == u.id { deleteButton(u.id, small: true) }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .modifier(Reorderable(id: u.id, enabled: true, active: interactive, draft: draft, dragging: $dragging, hovered: $hovered))
    }

    private func deleteButton(_ id: UUID, small: Bool = false) -> some View {
        Button { endEditing(); withAnimation(.easeInOut(duration: 0.15)) { draft.remove(id) } } label: {
            Image(systemName: "xmark").font(.system(size: small ? 8 : 9, weight: .bold)).foregroundStyle(.white)
                .frame(width: small ? 14 : 18, height: small ? 14 : 18)
                .background(Circle().fill(Color.black.opacity(0.6)))
        }
        .buttonStyle(.plain)
        .help(L.t("card.delete"))
    }

    // MARK: Editing

    private func textBinding(_ id: UUID) -> Binding<String> {
        Binding(get: { draft.units.first { $0.id == id }?.text ?? "" },
                set: { v in if let i = draft.units.firstIndex(where: { $0.id == id }) { draft.units[i].text = v } })
    }

    private func beginEditing(_ id: UUID) {
        draft.touched = true
        // The card normally doesn't take focus; it becomes the key window only when typing (so the app in use isn't sent to the background)
        NSApp.windows.first { $0 is EditablePanel && $0.isVisible }?.makeKey()
        editing = id
        DispatchQueue.main.async { focused = id }
    }

    private func endEditing() {
        guard let id = editing else { return }
        editing = nil
        focused = nil
        // The whole block was emptied: remove it
        if let u = draft.units.first(where: { $0.id == id }), u.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.remove(id)
        }
    }
}

/// Drag to reorder: pick up a block, and passing over another block moves it to that position; also tracks which block the mouse hovers over
/// (shows the delete button)
private struct Reorderable: ViewModifier {
    let id: UUID
    let enabled: Bool
    let active: Bool            // false: rendering a preview image (ImageRenderer can't draw drag and drop)
    let draft: ResultDraft
    @Binding var dragging: UUID?
    @Binding var hovered: UUID?

    @ViewBuilder func body(content: Content) -> some View {
        if !active { content } else { interactive(content) }
    }

    private func interactive(_ content: Content) -> some View {
        content
            .onHover { inside in
                if inside { hovered = id } else if hovered == id { hovered = nil }
            }
            .onDrag {
                if enabled { dragging = id; draft.touched = true }
                return NSItemProvider(object: id.uuidString as NSString)
            }
            .onDrop(of: [.text], delegate: ReorderDrop(target: id, draft: draft, dragging: $dragging))
    }
}

private struct ReorderDrop: DropDelegate {
    let target: UUID
    let draft: ResultDraft
    @Binding var dragging: UUID?

    func dropEntered(info: DropInfo) {
        guard let d = dragging, d != target else { return }
        MainActor.assumeIsolated { withAnimation(.easeInOut(duration: 0.15)) { draft.move(d, before: target) } }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { dragging = nil; return true }
}

private struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The result card's window: normally doesn't take focus (doesn't activate this app); becomes the key window only when typing in the card
final class EditablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    // ⌘C / ⌘V / ⌘A / ⌘Z work while editing text (this app has no main menu, see EditKeys)
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        (isKeyWindow && EditKeys.handle(e, from: self)) || super.performKeyEquivalent(with: e)
    }
}

struct Thumbnail: View {
    var url: URL
    var body: some View {
        if let img = NSImage(contentsOf: url) {
            Image(nsImage: img)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                .help(L.t("card.openImage"))
        }
    }
}
