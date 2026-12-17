import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The panel opened by "Import…" on the dictionary page: pick a source (dictation apps found on this Mac, system text replacements, a file,
/// pasting) → preview, check → merge into the dictionary.
/// The reading logic is in VocabularyImport.swift; other apps' data is only read, never written.
struct VocabImportSheet: View {
    /// Close the panel: number of words actually added to the dictionary (0 = nothing imported)
    var close: (Int) -> Void
    /// true for off-screen snapshots (the scroll area becomes a plain vertical stack)
    nonisolated(unsafe) static var snapshot = false
    /// For screenshot previews: open straight at a given step (--vocab-import-preview)
    var initial: PreviewStart? = nil
    var env: VocabImport.Env = .real

    enum PreviewStart { case sources, open(VocabImport.App), textReplacements, paste(String), file(URL), guide(VocabImport.App, String?)
        case guideRead(VocabImport.App, preview: Bool)   // screenshot: open the guide page and read once right away (preview: go straight to the preview after reading)
    }

    /// guided: apps whose dictionary is only online (Willow Voice, Typeless); guide the user to copy from its dictionary page and paste here
    private enum Step { case sources, paste, preview, message, guided }

    enum RowState {
        case loading
        case ready(VocabImport.Scan)
        case needsAccess
        case noAccess   // can't be read even after clicking: the system won't allow it (not authorized)
        case cloud
        case notFound
        case failed(String)
    }

    struct SourceRow: Identifiable {
        var id: String
        var app: VocabImport.App?   // nil = system text replacements
        var name: String
        var icon: NSImage?
        var state: RowState
    }

    private struct Message {
        var title: String
        var text: String
        var detail: String? = nil
        var offerPaste = false
        var reading: UUID? = nil   // reading the file in the background (results are shown only if still on this notice when reading finishes)
    }

    @State private var step: Step = .sources
    @State private var rows: [SourceRow] = []
    @State private var started = false
    @State private var pasteText = ""
    @State private var pasteOwner = ""   // which source the paste box's text belongs to ("" = plain paste; for guided import, the app's rawValue)
    @State private var guidedApp: VocabImport.App?
    @State private var windowWords: [String] = []   // words read from its open dictionary page (accumulates over several reads)
    @State private var readingWindow = false
    @State private var readNote: String?
    @State private var guidedInstalled = false   // check once whether it's installed when the guide page opens (not in body: body is recomputed on every keystroke in the paste box)
    @FocusState private var pasteFocused: Bool
    @State private var previewTitle = ""
    @State private var prepared = VocabImport.Prepared()
    @State private var selected: Set<Int> = []
    @State private var backTo: Step = .sources
    @State private var message: Message?

    var body: some View {
        Group {
            switch step {
            case .sources: sourcesView
            case .paste: pasteView
            case .preview: previewView
            case .message: messageView
            case .guided: guidedView
            }
        }
        .frame(width: 540, height: 620)
        .background(MP.panel)
        .foregroundStyle(MP.ink)
        .onAppear(perform: start)
    }

    // MARK: - Step one: sources

    private var sourcesView: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(L.t("imp.title"), L.t("imp.sub"))
            line
            Scroller {
                VStack(alignment: .leading, spacing: 10) {
                    GroupLabel(text: L.t("imp.found"))
                    card {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { n, row in
                            ChoiceRow(title: row.name, detail: status(row), dim: dim(row), last: n == rows.count - 1) {
                                rowIcon(row)
                            } action: { open(row) }
                        }
                    }
                    if !rows.contains(where: { $0.app != nil }) {
                        Text(L.t("imp.noApps")).font(.system(size: 12)).foregroundStyle(MP.muted).padding(.horizontal, 4)
                    }

                    GroupLabel(text: L.t("imp.other")).padding(.top, 14)
                    card {
                        ChoiceRow(title: L.t("imp.file"), detail: L.t("imp.fileDetail"), last: false) {
                            symbolTile(.folder)
                        } action: { pickFile() }
                        ChoiceRow(title: L.t("imp.paste"), detail: L.t("imp.pasteDetail"), last: true) {
                            symbolTile(.copy)
                        } action: { beginPaste(nil); backTo = .sources; step = .paste }
                    }
                }
                .padding(20)
            }
            line
            HStack {
                Spacer()
                Button(L.t("main.cancel")) { close(0) }.buttonStyle(SoftButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
    }

    private func status(_ row: SourceRow) -> String {
        switch row.state {
        case .loading: return L.t("imp.status.reading")
        case .ready(let scan):
            let p = VocabImport.prepare(scan, existing: Vocabulary.terms, sourceName: row.app?.name)
            if !p.candidates.isEmpty { return p.candidates.count == 1 ? L.t("imp.status.newOne") : L.t("imp.status.new", p.candidates.count) }
            return p.already > 0 ? L.t("imp.status.allIn") : L.t("imp.status.empty")
        case .needsAccess: return L.t("imp.status.tap")
        case .noAccess: return L.t("imp.status.noAccess")
        case .cloud: return row.app?.readsWindow == true ? L.t("imp.status.readPage") : L.t("imp.status.online")   // words stored online: clicking leads through the guide
        case .notFound: return L.t("imp.status.notFound")
        case .failed: return L.t("imp.status.failed")
        }
    }

    private func dim(_ row: SourceRow) -> Bool {
        switch row.state {
        case .ready(let scan): return VocabImport.prepare(scan, existing: Vocabulary.terms, sourceName: row.app?.name).candidates.isEmpty
        case .notFound, .failed: return true
        default: return false
        }
    }

    @ViewBuilder private func rowIcon(_ row: SourceRow) -> some View {
        if let icon = row.icon {
            Image(nsImage: icon).resizable().interpolation(.high).frame(width: 30, height: 30)
        } else if row.app == nil {
            symbolTile(.shortcuts)   // system text replacements: keyboard
        } else {
            symbolTile(.dictionary)
        }
    }

    // MARK: - Paste

    private var pasteView: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(L.t("imp.paste"), L.t("imp.pasteDetail"))
            line
            InkTextEditor(text: $pasteText, placeholder: "Kubernetes\nPostgreSQL\nFigma", focus: $pasteFocused, size: 13)
                .padding(20)
            line
            HStack {
                Button(L.t("imp.back")) { step = .sources }.buttonStyle(SoftButtonStyle())
                Spacer()
                Button(L.t("imp.preview")) {
                    showPreview(title: L.t("imp.fromPaste"), scan: VocabImport.parsePasted(pasteText, from: nil), source: nil, from: .paste)
                }
                .buttonStyle(InkButtonStyle(small: true))
                .disabled(pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .onAppear { pasteFocused = true }
    }

    // MARK: - Preview, checking

    private var previewView: some View {
        let list = prepared.candidates
        let room = VocabImport.room   // same as adding by hand: auto-learned words get pushed out and don't take a spot
        let count = selected.count
        let adding = min(count, room)
        return VStack(alignment: .leading, spacing: 0) {
            header(previewTitle, list.isEmpty ? L.t("imp.nothingNew") : L.t("imp.selected", count, list.count))
            line
            if list.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    BrandMark(height: 22).opacity(0.7)
                    Text(L.t("imp.nothingNew")).font(.system(size: 14, weight: .medium))
                    notes(centered: true)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 30)
            } else {
                HStack {
                    let all = count == list.count
                    Button(all ? L.t("imp.selectNone") : L.t("imp.selectAll")) {
                        selected = all ? [] : Set(list.map(\.id))
                    }
                    .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).foregroundStyle(MP.ink)
                    .pointerStyleIfAvailable(.arrow)
                    Spacer()
                }
                .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 8)
                Scroller {
                    LazyVStack(spacing: 0) {
                        ForEach(list) { c in
                            CandidateRow(candidate: c, on: selected.contains(c.id), last: c.id == list.last?.id) {
                                if selected.contains(c.id) { selected.remove(c.id) } else { selected.insert(c.id) }
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.card))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 20).padding(.bottom, 12)
                }
                VStack(alignment: .leading, spacing: 6) {
                    notes(centered: false)
                    if count > room {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Circle().fill(MP.red).frame(width: 6, height: 6)
                            Text(L.t("imp.full", Vocabulary.maxTerms, room)).font(.system(size: 12)).foregroundStyle(MP.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 12)
            }
            line
            HStack {
                Button(L.t("imp.back")) { step = backTo }.buttonStyle(SoftButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                if !list.isEmpty {
                    Button(adding == 1 ? L.t("imp.importOne") : L.t("imp.importN", adding)) { commit() }
                        .buttonStyle(InkButtonStyle(small: true))
                        .disabled(adding == 0).opacity(adding == 0 ? 0.4 : 1)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
    }

    /// What was skipped and how replacement rules are handled
    private func notes(centered: Bool) -> some View {
        var parts: [String] = []
        if prepared.already > 0 { parts.append(L.t("imp.skipped.already", prepared.already)) }
        if prepared.snippets > 0 { parts.append(L.t("imp.skipped.snippets", prepared.snippets)) }
        if prepared.tooLong > 0 { parts.append(L.t("imp.skipped.tooLong", prepared.tooLong)) }
        if prepared.more > 0 { parts.append(L.t("imp.skipped.more", prepared.more)) }
        let align: TextAlignment = centered ? .center : .leading
        return VStack(alignment: centered ? .center : .leading, spacing: 4) {
            if !parts.isEmpty {
                Text(L.t("imp.skipped", parts.joined(separator: " · "))).multilineTextAlignment(align)
            }
            if prepared.hasReplacements { Text(L.t("imp.replaceNote")).multilineTextAlignment(align) }
            if prepared.hasUnchecked { Text(L.t("imp.longNote")).multilineTextAlignment(align) }
            if prepared.total == 0 { Text(L.t("imp.emptySource")).multilineTextAlignment(align) }
        }
        .font(.system(size: 12)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Guide: apps whose dictionary is only online

    private var guidedView: some View {
        let app = guidedApp ?? .willowVoice
        let installed = guidedInstalled
        let empty = pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && windowWords.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            header(L.t("imp.from", app.name), L.t("imp.guide.sub", app.name))
            line
            VStack(alignment: .leading, spacing: 12) {
                guideStep(1, installed ? L.t("imp.guide.open", app.name) : L.t("imp.guide.openElsewhere", app.name)) {
                    if installed {
                        Button(L.t("imp.guide.openButton", app.name)) { VocabImport.openApp(app) }.buttonStyle(SoftButtonStyle())
                    }
                }
                if app.readsWindow {
                    // Copying not allowed: the user stays on its dictionary page and we read the words on the page (read-only, never clicking its buttons)
                    guideStep(2, L.t("imp.read.step", app.name)) {
                        Button(readingWindow ? L.t("imp.status.reading") : L.t("imp.read.button")) { readWindow(app) }
                            .buttonStyle(InkButtonStyle(small: true)).disabled(readingWindow || !installed)
                            .opacity(readingWindow || !installed ? 0.5 : 1)
                    }
                    guideStep(3, L.t("imp.read.tabs")) { EmptyView() }
                    VStack(alignment: .leading, spacing: 3) {
                        if !windowWords.isEmpty {
                            Text(L.t("imp.read.total", windowWords.count)).font(.system(size: 12.5, weight: .semibold))
                        }
                        if let n = readNote { Text(n).font(.system(size: 12)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true) }
                    }
                    .padding(.leading, 30)
                    Text(L.t("imp.read.manual")).font(.system(size: 12)).foregroundStyle(MP.muted).padding(.top, 2)
                } else {
                    guideStep(2, L.t("imp.guide.copy")) { EmptyView() }
                    guideStep(3, L.t("imp.guide.paste")) { EmptyView() }
                }
                InkTextEditor(text: $pasteText, placeholder: "Kubernetes\nPostgreSQL\nFigma", focus: $pasteFocused, size: 13)
                    .padding(.top, 4)
            }
            .padding(20)
            line
            HStack {
                Button(L.t("imp.back")) { step = .sources }.buttonStyle(SoftButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                Button(L.t("imp.preview")) {
                    // Words read + ones typed / pasted by the user
                    var scan = VocabImport.parsePasted(pasteText, from: app)
                    scan.entries = windowWords.map { VocabImport.Entry(term: $0) } + scan.entries
                    showPreview(title: L.t("imp.from", app.name), scan: scan, source: app.name, from: .guided)
                }
                .buttonStyle(InkButtonStyle(small: true))
                .disabled(empty).opacity(empty ? 0.4 : 1)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .onAppear { pasteFocused = true }
    }

    /// One guide step: number in a circle, a sentence, room for a button on the right
    private func guideStep<Trailing: View>(_ n: Int, _ text: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text("\(n)").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MP.panel)
                .frame(width: 20, height: 20).background(Circle().fill(MP.ink))
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing()
        }
    }

    // MARK: - Notices (cloud, not found, unreadable)

    private var messageView: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(message?.title ?? "", nil)
            line
            VStack(alignment: .leading, spacing: 12) {
                Text(message?.text ?? "").font(.system(size: 13.5)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                if let d = message?.detail {
                    Text(d).font(.system(size: 11, design: .monospaced)).foregroundStyle(MP.faint).textSelection(.enabled)
                }
                Spacer()
            }
            .padding(20)
            line
            HStack {
                Button(L.t("imp.back")) { step = .sources }.buttonStyle(SoftButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                if message?.offerPaste == true {
                    Button(L.t("imp.paste")) { beginPaste(nil); backTo = .message; step = .paste }.buttonStyle(InkButtonStyle(small: true))
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
    }

    // MARK: - Small components

    private func header(_ title: String, _ sub: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 17, weight: .semibold)).lineLimit(2)
            if let sub { Text(sub).font(.system(size: 12)).foregroundStyle(MP.muted).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private var line: some View { Rectangle().fill(MP.line).frame(height: 1) }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(spacing: 0) { c() }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MP.card))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MP.line, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func symbolTile(_ icon: Icon) -> some View {
        IconView(icon: icon, size: 16, color: MP.ink)
            .frame(width: 30, height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(MP.soft))
    }

    // MARK: - Actions

    private func start() {
        guard !started else { return }
        started = true
        let env = self.env
        let apps = VocabImport.detect(env)
        rows = apps.map { SourceRow(id: $0.rawValue, app: $0, name: $0.name, icon: env.isReal ? VocabImport.icon($0) : nil, state: .loading) }
        rows.append(SourceRow(id: "textReplacements", app: nil, name: L.t("imp.textReplacements"), icon: nil,
                              state: .ready(VocabImport.textReplacements(env))))
        // Each app is read in the background (databases need copying); protected folders like Documents aren't touched until the user clicks
        for app in apps {
            Task.detached(priority: .userInitiated) {
                let state = Self.load(app, env: env, allowProtected: false)
                await MainActor.run {
                    set(app, state)
                    if case .open(let a)? = initial, a == app, let r = rows.first(where: { $0.app == a }) { open(r) }
                }
            }
        }
        switch initial {
        case .paste(let text)?:
            pasteText = text
            showPreview(title: L.t("imp.fromPaste"), scan: VocabImport.parsePasted(text, from: nil), source: nil, from: .paste)
        case .textReplacements?:
            if let r = rows.last { open(r) }
        case .file(let url)?:
            openFile(url)
        case .guideRead(let app, let preview)?:
            guide(app)
            readWindow(app) {
                guard preview else { return }
                showPreview(title: L.t("imp.from", app.name), scan: VocabImport.Scan(entries: windowWords.map { VocabImport.Entry(term: $0) }),
                            source: app.name, from: .guided)
            }
        case .guide(let app, let text)?:
            guide(app)
            if let text {
                pasteText = text
                showPreview(title: L.t("imp.from", app.name), scan: VocabImport.parsePasted(text, from: app), source: app.name, from: .guided)
            }
        default: break
        }
    }

    nonisolated private static func load(_ app: VocabImport.App, env: VocabImport.Env, allowProtected: Bool) -> RowState {
        do {
            return .ready(try VocabImport.read(app, env: env, allowProtected: allowProtected))
        } catch is VocabImport.NeedsAccess {
            return .needsAccess
        } catch let f as VocabImport.Failure {
            switch f {
            case .notFound: return .notFound
            case .cloudOnly: return .cloud
            case .noAccess: return .noAccess
            case .unreadable(let d): return .failed(d)
            case .tooBig: return .failed("settings file is larger than \(VocabImport.maxFileSize / 1024 / 1024) MB")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func set(_ app: VocabImport.App, _ state: RowState) {
        if let i = rows.firstIndex(where: { $0.app == app }) { rows[i].state = state }
    }

    /// retry: clicking a row without permission first reads once more (the user may have just allowed it in System Settings), and only then shows the notice
    private func open(_ row: SourceRow, retry: Bool = true) {
        let name = row.name
        switch row.state {
        case .loading: break
        case .ready(let scan):
            showPreview(title: L.t("imp.from", name), scan: scan, source: row.app?.name, from: .sources)
        case .needsAccess:
            if let app = row.app { reload(app) }
        case .noAccess where retry:
            if let app = row.app { reload(app) }
        case .noAccess:
            show(Message(title: L.t("imp.failed.title", name), text: L.t("imp.noAccess.text", name), offerPaste: true))
        case .cloud:
            if let app = row.app { guide(app) }
        case .notFound:
            show(Message(title: L.t("imp.notFound.title", name), text: L.t("imp.notFound.text", name), offerPaste: true))
        case .failed(let detail):
            show(Message(title: L.t("imp.failed.title", name), text: L.t("imp.failed.text"), detail: detail, offerPaste: true))
        }
    }

    /// Read only after the user clicks (protected folders): then go on to open that row (preview, or why it can't be read)
    private func reload(_ app: VocabImport.App) {
        set(app, .loading)
        let env = self.env
        Task.detached(priority: .userInitiated) {
            let state = Self.load(app, env: env, allowProtected: true)
            await MainActor.run {
                set(app, state)
                if step == .sources, let r = rows.first(where: { $0.app == app }) { open(r, retry: false) }
            }
        }
    }

    /// Guided import: open its dictionary page → copy → paste here
    private func guide(_ app: VocabImport.App) {
        beginPaste(app)
        guidedApp = app
        guidedInstalled = env.isReal && VocabImport.installedURL(app) != nil
        step = .guided
    }

    /// Clear the paste box when the source changes (so one app's words aren't carried over to another source)
    private func beginPaste(_ app: VocabImport.App?) {
        let owner = app?.rawValue ?? ""
        if owner != pasteOwner { pasteText = ""; pasteOwner = owner; windowWords = []; readNote = nil }
    }

    /// Read its open dictionary page (in the background: every Accessibility round trip may take a while;
    /// long lists have to be scrolled through). Accumulates over several reads (switch tabs and read again)
    private func readWindow(_ app: VocabImport.App, then: (@MainActor () -> Void)? = nil) {
        readingWindow = true
        readNote = nil
        Task.detached(priority: .userInitiated) {
            let r = await WindowWordReader.read(app)
            await MainActor.run {
                readingWindow = false
                switch r {
                case .success(let read):
                    let before = windowWords.count
                    for w in read.words where !windowWords.contains(w) { windowWords.append(w) }
                    let added = windowWords.count - before
                    readNote = read.byOCR ? L.t("imp.read.ocr", added) : L.t("imp.read.new", added)
                case .failure(.notRunning): readNote = L.t("imp.read.notRunning", app.name)
                case .failure(.notOnPage): readNote = L.t("imp.read.notOnPage", app.name)
                case .failure: readNote = L.t("imp.read.failed")
                }
                then?()
            }
        }
    }

    private func show(_ m: Message) {
        message = m
        step = .message
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .commaSeparatedText, .tabSeparatedText, .plainText, .propertyList, .xml]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = L.t("imp.fileDetail")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openFile(url)
    }

    /// Read files in the background (big files, or files not yet downloaded from iCloud, can take long); files over maxFileSize aren't read
    private func openFile(_ url: URL) {
        let token = UUID()
        show(Message(title: L.t("imp.from", url.lastPathComponent), text: L.t("imp.status.reading"), reading: token))
        Task.detached(priority: .userInitiated) {
            let outcome: FileOutcome
            do {
                let scan = try VocabImport.readFile(url)
                outcome = scan.entries.isEmpty && scan.snippets == 0 ? .failed("no words found") : .scan(scan)
            } catch VocabImport.Failure.tooBig {
                outcome = .tooBig
            } catch VocabImport.Failure.unreadable(let d) {
                outcome = .failed(d)
            } catch {
                outcome = .failed(nil)
            }
            await MainActor.run {
                guard step == .message, message?.reading == token else { return }   // the user already went back
                switch outcome {
                case .scan(let scan):
                    showPreview(title: L.t("imp.from", url.lastPathComponent), scan: scan, source: nil, from: .sources)
                case .tooBig:
                    show(Message(title: L.t("imp.fileFailed.title"), text: L.t("imp.tooBig.text", VocabImport.maxFileSize / 1024 / 1024), offerPaste: true))
                case .failed(let detail):
                    show(Message(title: L.t("imp.fileFailed.title"), text: L.t("imp.fileFailed.text"), detail: detail, offerPaste: true))
                }
            }
        }
    }

    private enum FileOutcome: Sendable {
        case scan(VocabImport.Scan)
        case tooBig
        case failed(String?)
    }

    private func showPreview(title: String, scan: VocabImport.Scan, source: String?, from: Step) {
        prepared = VocabImport.prepare(scan, existing: Vocabulary.terms, sourceName: source)
        selected = Set(prepared.candidates.filter(\.suggested).map(\.id))
        previewTitle = title
        backTo = from
        step = .preview
    }

    private func commit() {
        // Same rules as adding by hand (when full, push out auto-learned words first; deleted ones no longer count as deleted); ones that don't fit aren't added
        let added = VocabImport.merge(prepared.candidates.filter { selected.contains($0.id) }.map(\.term))
        Prefs.shared.changed()
        close(added)
    }
}

/// The panel's scroll area. For off-screen snapshots (--vocab-import-preview) it becomes a plain vertical stack:
/// cacheDisplay can't draw content inside a ScrollView
private struct Scroller<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if VocabImportSheet.snapshot {
            // Fill the remaining height, content pinned to the top, overflow clipped (otherwise a long list would stretch the whole panel and center it)
            VStack(spacing: 0) { content }.frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top).clipped()
        } else {
            ScrollView { content }
        }
    }
}

/// A row in the source list: icon, name, a status line, arrow on the right
private struct ChoiceRow<Leading: View>: View {
    var title: String
    var detail: String
    var dim = false
    var last: Bool
    @ViewBuilder var leading: Leading
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 12) {
                    leading
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 14, weight: .medium))
                        Text(detail).font(.system(size: 12)).foregroundStyle(dim ? MP.faint : MP.muted).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    IconView(icon: .next, size: 11, color: hover ? MP.ink : MP.faint, weight: 1.5)
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(hover ? MP.hover : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyleIfAvailable(.arrow)
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
            if !last { Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 56) }
        }
    }
}

/// An entry in the preview: checkbox, word, and for replacement rules a line "replaces xxx"
private struct CandidateRow: View {
    var candidate: VocabImport.Candidate
    var on: Bool
    var last: Bool
    var toggle: () -> Void
    @State private var hover = false

    var body: some View {
        VStack(spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 12) {
                    CheckSquare(on: on)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidate.term).font(.system(size: 13.5)).lineLimit(2)
                        if let o = candidate.original {
                            Text(L.t("imp.replaces", o)).font(.system(size: 11.5)).foregroundStyle(MP.muted).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14).padding(.vertical, candidate.original == nil ? 11 : 8)
                .frame(minHeight: 42)
                .background(hover ? MP.hover : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyleIfAvailable(.arrow)
            .onHover { hover = $0 }
            if !last { Rectangle().fill(MP.line).frame(height: 1).padding(.leading, 42) }
        }
    }
}

/// Square checkbox: checked is an ink background + white check mark
struct CheckSquare: View {
    var on: Bool
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(on ? MP.ink : MP.card)
            RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(on ? MP.ink : MP.faint, lineWidth: 1.2)
            if on { IconView(icon: .check, size: 11, color: MP.panel, weight: 1.8) }
        }
        .frame(width: 17, height: 17)
        .animation(.easeOut(duration: 0.1), value: on)
    }
}

// MARK: - Debugging / screenshots

/// Command line:
///   SayHere --vocab-import-scan [fake home]          list the apps found and what each one reads (writes nothing)
///   SayHere --vocab-import-file <file>              read one file the way file import does
///   SayHere --vocab-import-preview <output.png> <step> [fake home | real] [dark]
///       steps: sources, open:<app, e.g. wisprFlow>, text (system text replacements), paste:<text, \n for newlines>, file:<path>,
///             guide:<app>[:<pasted text>] (the guide page for apps whose dictionary is only online; with text, go straight to the preview)
///   With a fake home, every app's data and preferences are read from there (for testing with sample data)
enum VocabImportDebug {
    /// Called by main.swift at launch. Also clears, in the background, database copies left in $TMPDIR by earlier crashes mid-read (without delaying launch)
    static func run(_ args: [String]) {
        DispatchQueue.global(qos: .utility).async { SQLiteRead.removeLeftovers() }
        VocabularyStoreDebug.run(args)   // --vocab-store-test: self-test of the encrypted dictionary storage (see VocabularyStore)
        guard args.count >= 2 else { return }
        switch args[1] {
        case "--vocab-import-scan":
            let env = args.count >= 3 ? VocabImport.Env.fake(URL(fileURLWithPath: args[2])) : .real
            MainActor.assumeIsolated {
                for app in VocabImport.detect(env) {
                    printScan(app.name, Result { try VocabImport.read(app, env: env) }, source: app.name)
                }
                printScan("Text Replacements", .success(VocabImport.textReplacements(env)), source: nil)
            }
            exit(0)
        case "--vocab-import-merge":
            // Read one source, merge the ones checked by default into the dictionary (same as clicking "Import" in the panel),
            // print before and after. Only run it with .build/debug/SayHere:
            // that writes the command-line program's own preferences domain (SayHere), not the installed app's (here.say.mac)
            guard args.count >= 3 else { exit(2) }
            let env = args.count >= 4 ? VocabImport.Env.fake(URL(fileURLWithPath: args[3])) : .real
            MainActor.assumeIsolated {
                let src = args[2]
                let scan: VocabImport.Scan?
                if src == "text" { scan = VocabImport.textReplacements(env) }
                else if src.hasPrefix("file:") { scan = try? VocabImport.readFile(URL(fileURLWithPath: String(src.dropFirst(5)))) }
                else { scan = VocabImport.App(rawValue: src).flatMap { try? VocabImport.read($0, env: env) } }
                guard let scan else { print("can't read", src); exit(1) }
                let p = VocabImport.prepare(scan, existing: Vocabulary.terms, sourceName: VocabImport.App(rawValue: src)?.name)
                print("before:", Vocabulary.terms)
                let added = VocabImport.merge(p.candidates.filter(\.suggested).map(\.term))
                print("added \(added):", Vocabulary.terms)
            }
            exit(0)
        case "--retranscribe":
            // Re-transcribe a session folder (Retranscribe, same as "Re-transcribe" in the main window). Rewrites session.md in that folder:
            // only test on a copied folder, never run it directly on recordings in ~/.sayhere
            guard args.count >= 3 else { exit(2) }
            let dir = URL(fileURLWithPath: args[2])
            print("canRun:", Retranscribe.canRun(dir))
            Task { @MainActor in
                do { print(try await Retranscribe.run(dir: dir)) } catch { print("error:", error.localizedDescription) }
                exit(0)
            }
            RunLoop.main.run()
        case "--read-window":
            // Read an app's open dictionary page (same as clicking "Read This Page" in the import panel, read-only). Needs Accessibility permission,
            // so launch the .app with open:
            //   open -n -W "build/Say Here.app" --args --read-window willowVoice <output.txt> [ocr]
            guard args.count >= 4, let app = VocabImport.App(rawValue: args[2]) else { exit(2) }
            let forceOCR = args.count >= 5 && args[4] == "ocr"
            NSApplication.shared.setActivationPolicy(.accessory)   // screenshot recognition needs a connection to the window server (which the app has anyway)
            Task {
                var out = "trusted: \(AX.isTrusted)\n"
                if forceOCR {
                    let pid = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIDs[0]).first?.processIdentifier ?? 0
                    out += "ocr: \(await WindowWordReader.ocrDebug(pid: pid, app: app))\n"
                } else {
                    switch await WindowWordReader.read(app) {
                    case .success(let r): out += "ok ocr=\(r.byOCR) scrolled=\(r.scrolled)\n" + r.words.joined(separator: "\n") + "\n"
                    case .failure(let f): out += "failed: \(f)\n"
                    }
                }
                try? out.write(toFile: args[3], atomically: true, encoding: .utf8)
                exit(0)
            }
            RunLoop.main.run()
        case "--ax-dump":
            // Write an app window's accessibility tree to a file (to see what another app's dictionary page looks like). Read-only. Needs Accessibility
            // permission, so launch the .app with open:
            //   open -n -W -a "build/Say Here.app" --args --ax-dump <bundle id> <output.txt>
            guard args.count >= 4 else { exit(2) }
            var out = "trusted: \(AX.isTrusted)\n"
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[2]).first {
                out += WindowWordReader.dump(pid: app.processIdentifier)
            } else {
                out += "not running\n"
            }
            try? out.write(toFile: args[3], atomically: true, encoding: .utf8)
            exit(0)
        case "--recover-preview":
            // Screenshots: "Recording cancelled · Restore" and "Didn't paste? … press ⌘V" on the pill, and "Re-transcribe" in the result card and recording details
            //   SayHere --recover-preview <output prefix> <session folder (needs the screen recording and raw events, e.g. a copied recording)>
            guard args.count >= 4 else { exit(2) }
            recoverPreview(out: args[2], dir: URL(fileURLWithPath: args[3]))
        case "--vocab-import-file":
            guard args.count >= 3 else { exit(2) }
            printScan(args[2], Result { try VocabImport.readFile(URL(fileURLWithPath: args[2])) }, source: nil)
            exit(0)
        case "--vocab-import-preview":
            guard args.count >= 4 else { exit(2) }
            // 5th argument: path of a fake home; real or dark reads the actual data on this Mac
            preview(out: args[2], step: args[3], home: args.count >= 5 && !["dark", "real"].contains(args[4]) ? args[4] : nil, dark: args.contains("dark"))
        default: return
        }
    }

    private static func printScan(_ title: String, _ r: Result<VocabImport.Scan, Error>, source: String?) {
        print("== \(title)")
        switch r {
        case .failure(let e): print("   error:", e)
        case .success(let scan):
            let p = VocabImport.prepare(scan, existing: Vocabulary.terms, sourceName: source)
            print("   read \(scan.entries.count) entries, \(scan.snippets) snippets → \(p.candidates.count) new, \(p.already) already in, \(p.tooLong) too long")
            for c in p.candidates { print("   [\(c.suggested ? "x" : " ")] \(c.term)\(c.original.map { "   ← \($0)" } ?? "")") }
        }
    }

    private static func recoverPreview(out: String, dir: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        MainActor.assumeIsolated {
            func pill(_ text: String, action: String, icon: String, dock: PillDock) -> some View {
                let m = PillModel()
                m.phase = .notice(text); m.noticeAction = action; m.noticeIcon = icon; m.dock = dock
                return PillView(model: m).frame(width: dock == .bottom ? 600 : 380, height: dock == .bottom ? 100 : 320)
            }
            let pills = HStack(alignment: .bottom, spacing: 24) {
                VStack(spacing: 0) {
                    pill(L.t("cancel.notice"), action: L.t("cancel.restore"), icon: "arrow.uturn.backward.circle.fill", dock: .bottom)
                    pill(L.t("paste.missed"), action: "", icon: "doc.on.clipboard", dock: .bottom)
                }
                pill(L.t("cancel.notice"), action: L.t("cancel.restore"), icon: "arrow.uturn.backward.circle.fill", dock: .right)
            }
            .padding(20)
            .background(LinearGradient(colors: [Color(white: 0.93), Color(white: 0.78)], startPoint: .top, endPoint: .bottom))
            let r = ImageRenderer(content: pills)
            r.scale = 2
            if let img = r.cgImage {
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + "-pill.png"))
            }
            // Result card, recording details: the buttons only render in a real window (ImageRenderer can't draw text fields or scroll views)
            let text = (try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8)) ?? ""
            let card = NSHostingView(rootView: ResultEditor(draft: ResultDraft(session: text, dir: dir), onClose: {}).fixedSize())
            var views: [(String, NSView, NSSize)] = [("card", card, NSSize(width: 460, height: 360))]
            if let item = History.item(at: dir) {
                views.append(("detail", NSHostingView(rootView: HistoryDetail(item: item, close: {})), NSSize(width: 680, height: 620)))
            }
            var windows: [NSWindow] = []
            for (_, v, size) in views {
                let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height), styleMask: [.borderless],
                                 backing: .buffered, defer: false)
                w.contentView = v
                w.orderFrontRegardless()
                windows.append(w)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                for (name, v, _) in views {
                    v.layoutSubtreeIfNeeded()
                    if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + "-\(name).png"))
                    }
                }
                _ = windows
                print("ok", out)
                exit(0)
            }
        }
        app.run()
    }

    private static func preview(out: String, step: String, home: String?, dark: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        VocabImportSheet.snapshot = true
        MainActor.assumeIsolated {
            let start: VocabImportSheet.PreviewStart
            if step.hasPrefix("open:"), let a = VocabImport.App(rawValue: String(step.dropFirst(5))) { start = .open(a) }
            else if step == "text" { start = .textReplacements }
            else if step.hasPrefix("paste:") { start = .paste(String(step.dropFirst(6)).replacingOccurrences(of: "\\n", with: "\n")) }
            else if step.hasPrefix("file:") { start = .file(URL(fileURLWithPath: String(step.dropFirst(5)))) }
            else if step.hasPrefix("guide-read:") || step.hasPrefix("guide-preview:") {
                let name = String(step.split(separator: ":", maxSplits: 1).last ?? "")
                start = VocabImport.App(rawValue: name).map { .guideRead($0, preview: step.hasPrefix("guide-preview:")) } ?? .sources
            }
            else if step.hasPrefix("guide:") {
                let parts = step.dropFirst(6).split(separator: ":", maxSplits: 1).map(String.init)
                let text = parts.count > 1 ? parts[1].replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t") : nil
                start = VocabImport.App(rawValue: parts.first ?? "").map { .guide($0, text) } ?? .sources
            }
            else { start = .sources }
            let env = home.map { VocabImport.Env.fake(URL(fileURLWithPath: $0)) } ?? .real
            let host = NSHostingView(rootView: VocabImportSheet(close: { _ in }, initial: start, env: env))
            let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 540, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
            if dark { win.appearance = NSAppearance(named: .darkAqua) }
            win.contentView = host
            win.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                }
                print("ok", out)
                exit(0)
            }
        }
        app.run()
    }
}
