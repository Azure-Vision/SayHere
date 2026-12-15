import AppKit
import SwiftUI

/// 结果卡片里可以改的内容：session.md 拆成一块一块——说的话、操作（大多带截图），可以改字、删掉、拖动换顺序。
/// 每次改动（停 0.4 秒后）写回 session.md（第一次改之前把原样存成 session.orig.md），并重新放进剪贴板：
/// 之后粘到 Agent、Lark、Slack、微信……拿到的都是改过的版本（各家的格式都从 session.md 重新生成）。
@MainActor
final class ResultDraft: ObservableObject {
    enum Kind { case speech, action }
    struct Unit: Identifiable, Equatable {
        var id = UUID()
        var kind: Kind
        /// 说的话：卡片上显示和编辑的文字；操作：session.md 里的原行（“> 点击 (00:01, App, 截图 `/…/1.jpg`)”，旧的没有“截图”），原样写回
        var text: String
        var image: URL? = nil
        /// 操作在卡片上的说明（“点击（Safari）”），没有截图的操作显示成一个小标签
        var caption = ""
    }

    @Published var units: [Unit] { didSet { if units != oldValue { changed() } } }
    /// 用户动过卡片（点了、拖了、改了）：不再自动收起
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
            // 最后一行给 Agent 的说明：不显示，原样留在末尾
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

    /// 改过的 session.md 全文。截图全删光了的话，末尾那行补上录屏的路径（和没有截图时生成的一样）
    func sessionText() -> String {
        var tail = footer
        // 不带录屏路径的那句（旧版写的网址后面没有空格，也认）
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

    /// 改过字的那几段话（原来的, 改成的）：用来学用户改对的词（CorrectionLearner）
    func speechEdits() -> [(original: String, edited: String)] {
        original.compactMap { o in
            guard o.kind == .speech, let u = units.first(where: { $0.id == o.id }), u.text != o.text else { return nil }
            return (o.text, u.text)
        }
    }

    /// 删掉的操作：session.orig.md 里有、session.md 里没有——“帮助改进”上传的时间线里那几条带 removed（Contribute.removedActions）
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

    /// 卡片关掉时：还没保存的改动马上保存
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
        // 按顺序复制：前一次（生成 Lark 格式、录屏封面）慢的话，不能让它晚于后一次写进剪贴板
        let dir = dir, prev = copyTask
        copyTask = Task { await prev?.value; await Clipboard.copy(session: text, dir: dir) }
    }
}

/// 可以编辑的结果卡片：点文字修改（回车或点别处结束），拖动任意一块换位置，悬停出现删除按钮
struct ResultEditor: View {
    @ObservedObject var draft: ResultDraft
    /// false：画预览图用（ImageRenderer 画不了滚动视图和输入框）
    var interactive = true
    var onClose: () -> Void
    /// 整张卡片（含阴影留白）的大小变了：窗口跟着变
    var onSize: (CGSize) -> Void = { _ in }
    /// 内容区最高多少（超出滚动）：设置向导“试一次”的成功页里放得下就行
    var maxBodyHeight: CGFloat = ResultEditor.maxBody
    @State private var contentHeight: CGFloat = 0
    @State private var dragging: UUID?
    @State private var editing: UUID?
    @State private var hovered: UUID?
    @FocusState private var focused: UUID?
    @State private var shown = false
    @State private var canRetranscribe = false   // 录屏、原始事件都还在（卡片出来时查一次）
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
            FreePlanLine()   // 免费版：“本机转写 · 升级获得更快更准的云端转写”（DowngradeNotice.swift）；别的时候什么都不画
        }
        .frame(width: Self.width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 18, y: 6)
        .padding(20)   // 给阴影留地方
        .scaleEffect(shown || !interactive ? 1 : 0.92, anchor: .bottom)
        .opacity(shown || !interactive ? 1 : 0)
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) { shown = true }
            // 以前改过字的（session.orig.md 在）也不显示：会把改过的换掉（主窗口的录制详情里可以，会先问）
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
                // 用录屏重新转写、整理，换掉说的话，截图照旧（Retranscribe）。改过字时不显示（会把改的覆盖掉）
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

    /// 重新转写：新的结果放进剪贴板（卡片里的内容就是剪贴板里的），卡片还开着就换成新的内容
    private func retranscribe() {
        endEditing()
        draft.touched = true   // 别在转写的时候自动收起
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

    /// 连在一起的截图两张一行；说的话、没有截图的操作各占一行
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

    // MARK: 一块块内容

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
                    .pointerStyleIfAvailable(.text)   // 点文字就能改
                    .onTapGesture { beginEditing(u.id) }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(editing == u.id ? 0.07 : hovered == u.id ? 0.04 : 0)))
        // 正在改的这段：细描边，和主窗口输入框的焦点环一致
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

    // MARK: 编辑

    private func textBinding(_ id: UUID) -> Binding<String> {
        Binding(get: { draft.units.first { $0.id == id }?.text ?? "" },
                set: { v in if let i = draft.units.firstIndex(where: { $0.id == id }) { draft.units[i].text = v } })
    }

    private func beginEditing(_ id: UUID) {
        draft.touched = true
        // 卡片平时不抢焦点；要打字时才成为键盘窗口（不会把正在用的 App 切到后台）
        NSApp.windows.first { $0 is EditablePanel && $0.isVisible }?.makeKey()
        editing = id
        DispatchQueue.main.async { focused = id }
    }

    private func endEditing() {
        guard let id = editing else { return }
        editing = nil
        focused = nil
        // 整段删空了：这一块去掉
        if let u = draft.units.first(where: { $0.id == id }), u.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.remove(id)
        }
    }
}

/// 拖动换顺序：拖起一块，经过别的块时就挪到它的位置；同时记录鼠标悬停在哪一块（显示删除按钮）
private struct Reorderable: ViewModifier {
    let id: UUID
    let enabled: Bool
    let active: Bool            // false：画预览图（ImageRenderer 画不了拖放）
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

/// 结果卡片的窗口：平时不抢焦点（不激活本 App），要在卡片里打字时才成为键盘窗口
final class EditablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    // 改字时 ⌘C / ⌘V / ⌘A / ⌘Z 能用（本 App 没有主菜单，见 EditKeys）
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
