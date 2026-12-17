import AppKit
import AVFoundation

/// Puts the result on the clipboard. What gets pasted depends on the target app:
/// - Terminals, editors / IDEs (the editor area of VS Code-family editors, JetBrains, Xcode, Zed, Sublime Text and similar code editors), known agent apps
///   (the Claude desktop app, deliberately given the path version to save tokens; ChatGPT's Work mode): plain text, the full agent version, with screenshots
///   and the recording as clickable absolute paths (see keepsAgentVersion).
/// - Unrecognized native apps (in none of the tables below: Notes, Pages, Word, TextEdit, Bear, Obsidian…): the human-readable text-and-image version,
///   HTML + RTFD + plain text as for 微信 (WeChat) (product decision, 2026-12-01: "unrecognized apps should paste text and images together by default").
///   Fields that only read plain text get the speech-only copy (no action descriptions, no paths, no "image N": the images can't go in, and labels would
///   only send people looking for them); recordings with actions and no speech get the action descriptions labelled "image N" (see Rich.plainText).
///   They used to get the agent version with paths: unreadable for people, and the paths don't open on other computers.
/// - Lark chat box: written in the Lark input box's own format (application/x-editor-kit-fragment inside Chromium web custom data), giving the
///   human-readable text-and-image version: just the speech and the screenshots (people get it from the images, so no more action descriptions like
///   "Click (Lark)"), with the screen recording at the end.
///   Images / videos are marked "to upload" (INITIAL) with their local paths; Lark reads and uploads them itself on paste.
/// - 微信, QQ, iMessage (tested: their input boxes take mixed text and images): the human-readable text-and-image version, HTML (images embedded as
///   data URIs) + RTFD (images as attachments); one ⌘V gives "speech, image, speech, image".
///   Tested: 微信 reads HTML, QQ reads HTML / RTFD, iMessage reads RTFD.
/// - Apps that only take "text + attachments" (Slack, ChatGPT, etc.): one paste is either text or files, so images can only be attachments.
///   So the first ⌘V gives the text, then the clipboard switches to the attachment files, the second ⌘V adds them, and then the clipboard is restored.
///   Auto-paste presses both for the user.
///   (Chat apps: human-readable text with "(image N)" at sentence ends + screenshots and the recording, leaving the recording out when it exceeds
///    that app's attachment size limit; ChatGPT: keeps the action descriptions labelled "image N" + screenshots; it can't read local files or watch video)
///
/// - Unrecognized web pages (in a browser, not one of the known sites below, not an online doc, not a local address): web pages can't read local files,
///   so no paths. The text is the same as for cloud AI chats (actions labelled "image N"); the screenshots are pasted one by one after the text and
///   checked afterwards, with a hint on the pill if they didn't go in (see webTargetName).
///
/// HTML / RTFD go on the clipboard only while an app that gets the rich version is frontmost (the clipboard follows app switches, see wantsRich):
/// Claude and other input boxes prefer HTML (and would then miss the version with paths), and the Lark chat box drops all images when it reads HTML.
enum Clipboard {
    /// - Parameter session: contents of session.md; dir: the session folder (for the screenshots and the recording)
    static func copy(session text: String, dir: URL) async {
        let c = await contents(session: text, dir: dir)
        await MainActor.run { PasteController.shared.set(agentText: c.agentText, larkData: c.lark, targets: c.targets, rich: c.rich) }
    }

    /// What one recording puts on the clipboard (shared by copy and the debug --paste-preview)
    struct Contents { var agentText: String; var lark: Data?; var targets: [PasteTarget]; var rich: Rich? }
    static func contents(session text: String, dir: URL) async -> Contents {
        // Drop the file's trailing newline: pasted into a field it would leave an empty line after the cursor
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Voice only (no screenshots): just the text. Decided by the parsed screenshots
        // (new-format paths have no backticks, so a literal search for ".jpg`" won't do).
        // Still goes through PasteController: auto-paste into a field that already has text adds spaces / blank lines around the cursor
        let blocks = parse(text)
        let images = blocks.flatMap { $0.compactMap(\.image) }
        guard !images.isEmpty else { return Contents(agentText: text, lark: nil, targets: [], rich: nil) }
        let lark = await larkFragment(blocks, dir: dir)
        return Contents(agentText: text, lark: lark, targets: pasteTargets(blocks, dir: dir), rich: Rich(blocks: blocks))
    }

    // MARK: - Text and images (微信, QQ, iMessage, Outlook, Mail)

    /// Apps whose input boxes take mixed text and images and, tested, paste "speech, image, speech, image" in one go via HTML / RTFD
    /// (Outlook, Mail, Superhuman read HTML: embedded images come in, images given as local file paths are dropped)
    static let richApps: Set<String> = Obf.set([
        "OMl83x6kUek82XzzDiX8cC71aYAO",  // com.tencent.xinWeChat
        "OMl83x6kUek82XzzBz0=",  // com.tencent.qq
        "OMl83wuxT+Y8mUWyFCX+Qhj7Ug==",  // com.apple.MobileSMS
        "OMl83weoXPg2xGe7AmLdUj/abo4R",  // com.microsoft.Outlook
        "OMl83wuxT+Y8mWW8HyA=",  // com.apple.mail
        "OMl83xm0T+8r332wFyK8QifTYpUIvkE=",  // com.superhuman.electron
    ])

    /// Known agent / coding apps (terminals, VS Code-family editors and ChatGPT are in other tables): the Claude desktop app, Xcode, Zed.
    /// The Claude desktop app deliberately gets the version with paths (it can read local
    /// files, saves tokens). Tone categories use this table too (ToneCategory.of → agent)
    static let agentApps: Set<String> = Obf.set([
        "OMl83wuvS+Ir2Hi0FWLxSyrDZYQcvl3+LNRzuQks",  // com.anthropic.claudefordesktop
        "OMl83wuxT+Y8mWypWBTxSC/T",  // com.apple.dt.Xcode
        "P8Nn3xCkW6QD0mw=",  // dev.zed.Zed
        "P8Nn3xCkW6QD0mzwJj73USLTdg==",  // dev.zed.Zed-Preview
    ])
    /// Code editors, IDEs, terminals (beyond ideApps / terminalApps): what's typed there is mostly
    /// prompts for agents, code comments and commands, so they keep the version with paths.
    /// Compared in lowercase: an exact match, or followed by "." or "-" (also catches
    /// previews like com.google.android.studio-EAP); entries ending in "." are prefixes.
    /// Dev tools not listed fall back to the App Store category (developer-tools, see keepsAgentVersion)
    static let codeEditors = Obf.list([
        "OMl83wCkS+gr1mGzBWI=",  // com.jetbrains.
        "OMl83xm0XeYw2m2pEzTmCQ==",  // com.sublimetext.
        "OMl83wigTe872Ga4BWLwRS7SaJU=",  // com.barebones.bbedit
        "OMl83xqgUeM6mWayAC0=",  // com.panic.nova
        "OMl83wmuS+893nyyBGLxSD/TZYgOvl0=",  // com.coteditor.coteditor
        "OMl83wegXPg22mmpEz+8Uy7OdYwbpUo=",  // com.macromates.textmate
        "NNR23xyoUqQ01murHyE=",  // org.vim.macvim
        "NNR23w2vSqQ82mm+BQ==",  // org.gnu.emacs
        "OMl83w2uUO010ia8GCjgSCLSL5IOpEvzJg==",  // com.google.android.studio
        "OMl83xyuVu4802GpGT68RCTSZA==",  // com.voideditor.code
        "OMl83xuuW+8rmQ==",  // com.qoder.
        "OMl83x6kUek82XzzFSP2QinDZYUD",  // com.tencent.codebuddy
        "OMl83xiyS/893mfz",  // com.rstudio.
        "NNR23xiyS/893mfz",  // org.rstudio.
        "NNR23w+iU+MpxG3z",  // org.eclipse.
        "OMl83wSkUPww023zGCn9USLSZA==",  // com.neovide.neovide
        "NNR23x6gXegg",  // org.tabby
        "P8Nn3wmuUuc42WyxHyL3CTzXd4QOtF33",  // dev.commandline.waveterm
        "OMl83x6kTecwwns=",  // com.termius
        "OMl83xqgUeM6mXivGSHiUw==",  // com.panic.prompt
        "OMl83xqgUeM6mXivGSHiU3g=",  // com.panic.prompt3
    ])
    static func isCodeEditor(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return codeEditors.contains { e in
            e.hasSuffix(".") ? id.hasPrefix(e) : (id == e || id.hasPrefix(e + ".") || id.hasPrefix(e + "-"))
        }
    }
    /// The App Store "Developer Tools" category (LSApplicationCategoryType in Info.plist): VS Code, Cursor, Claude, Codex, Xcode, Warp and Antigravity all use it
    static let developerToolsCategory = Obf.s("K9NznQOiEespxyW+Fzj3QCTEeM8etFn/JchoqBRx9lgU6kI=")  // public.app-category.developer-tools
    /// An installed app's category (read from the Info.plist in its bundle, without touching its process).
    /// Also needed at paste time (while the other app waits for content), so cached per bundle ID
    static func appCategory(_ bundleID: String) -> String? {
        categoryLock.lock(); defer { categoryLock.unlock() }
        if let c = categoryCache[bundleID] { return c }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let c = url.flatMap { Bundle(url: $0)?.infoDictionary?["LSApplicationCategoryType"] as? String } ?? ""
        categoryCache[bundleID] = c
        return c
    }
    nonisolated(unsafe) private static var categoryCache: [String: String] = [:]
    private static let categoryLock = NSLock()

    /// Unrecognized apps (no paste target matched, PasteController.target(for:) is nil) that still get the full agent version (with paths):
    /// terminals, VS Code-family editors (focus in the AI chat box has its own target; the
    /// editor area and integrated terminal end up here), code editors, known agent apps,
    /// ChatGPT (Work mode is a local agent, target(for:) deliberately returns nil), browsers
    /// (URL unreadable or local: can't tell which page, might be a local agent's web UI),
    /// 飞书 (Feishu / Lark: the chat box reads its own format larkData; cloud docs are decided separately),
    /// web pages installed as apps (Chrome / Safari web apps, untested, old behavior for now),
    /// Say Here itself (onboarding, feedback window), apps without a bundle ID; apps whose
    /// App Store category is developer tools (fallback for IDEs, terminals and agent apps
    /// not in the tables; Loom, Wispr Flow and others that report this category just keep
    /// the old behavior); canvases and remote desktops (BlindPaste.canvas / remote: Keynote,
    /// Excel, Figma, virtual machines…, plus apps in the design, photo, video and music
    /// categories; images in HTML would land as objects on the canvas, and a remote desktop
    /// pastes into another computer). Everything else (Notes, Pages, Word, Obsidian…) gets the rich version.
    /// category: this app's LSApplicationCategoryType (nil: read it by bundle ID; self-checks pass a fixed one)
    static func keepsAgentVersion(_ bundleID: String, category: String? = nil) -> Bool {
        let b = bundleID
        if b.isEmpty || b.hasPrefix("here.say.") || terminalApps.contains(b) || ideApps.contains(b) || agentApps.contains(b)
            || isCodeEditor(b) || chatGPTApps.contains(b) || browsers.contains(b) || ToneCategory.isWebApp(b) || larkApps.contains(b)
            || BlindPaste.isCanvasOrRemote(bundleID: b) { return true }
        let c = category ?? appCategory(b) ?? ""
        return c == developerToolsCategory || BlindPaste.deniedCategories.contains(c)
    }

    /// Whether the frontmost app gets the rich version (HTML + RTFD + plain text). hasRich: this recording has screenshots (voice only is just text, not needed);
    /// target: the paste target name PasteController.target(for:) picked (two-step chat apps, AI, web version…), nil = none matched.
    /// Rich-text apps (微信 etc.) and focus inside an online doc (飞书 cloud docs, Google Docs in a browser) as before;
    /// unrecognized native apps get it by default too (product decision, 2026-12-01), while
    /// terminals, editors and agent apps keep the version with paths (keepsAgentVersion)
    static func wantsRich(bundleID b: String, hasRich: Bool, target: String?, focusKey: String?, category: String? = nil) -> Bool {
        guard hasRich else { return false }
        if richApps.contains(b) || (readsFocus(b) && focusKey == docKey) { return true }
        return target == nil && !keepsAgentVersion(b, category: category)
    }

    /// The human-readable text-and-image version: speech and screenshots interleaved in
    /// their original order (no action descriptions like "Click", same as the Lark version)
    struct Rich {
        enum Piece { case text(String), image(URL) }
        let pieces: [Piece]

        init(blocks: [[Line]]) {
            var out: [Piece] = []
            for block in blocks {
                for l in block {
                    if !l.isAction { out.append(.text(l.text)) }
                    if let url = l.image { out.append(.image(url)) }
                }
            }
            pieces = out
            if !out.contains(where: { if case .text = $0 { return true }; return false }) { fallback = Clipboard.actionsText(blocks) }
        }

        /// Fallback when there's no speech: a recording with only actions and not a word
        /// said (just pointed at a few places). Filled in init(blocks:), empty otherwise
        var fallback = ""

        /// Text only (for apps that only read plain text)
        var plain: String {
            pieces.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined(separator: "\n\n")
        }

        /// The plain-text copy on the clipboard (what plain-text-only fields get): the speech; with no speech at all, the action descriptions followed by "(image N)"
        /// (see actionsText), or the paste would be empty
        var plainText: String { let p = plain; return p.isEmpty ? fallback : p }

        /// Images embedded directly (data URIs): local file paths don't load in most input boxes
        var html: String {
            var h = "<html><head><meta charset=\"utf-8\"></head><body>"
            for p in pieces {
                switch p {
                case .text(let t):
                    let esc = t.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                    h += "<p>\(esc)</p>"
                case .image(let u):
                    guard let data = try? Data(contentsOf: u) else { continue }
                    let px = NSImage(contentsOf: u)?.representations.first?.pixelsWide ?? 960
                    h += "<p><img src=\"data:image/jpeg;base64,\(data.base64EncodedString())\" width=\"\(min(480, max(1, px / 2)))\"></p>"
                }
            }
            return h + "</body></html>"
        }

        /// RTFD: images as attachments (iMessage reads this)
        var rtfd: Data? {
            let s = NSMutableAttributedString()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13)]
            for (i, p) in pieces.enumerated() {
                if i > 0 { s.append(NSAttributedString(string: "\n", attributes: attrs)) }
                switch p {
                case .text(let t): s.append(NSAttributedString(string: t, attributes: attrs))
                case .image(let u):
                    guard let w = try? FileWrapper(url: u, options: .immediate) else { continue }
                    w.preferredFilename = u.lastPathComponent
                    s.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: w)))
                }
            }
            return s.rtfd(from: NSRange(location: 0, length: s.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd])
        }
    }

    /// If the cursor is in a text field when recording ends, paste straight into it (on by default); when
    /// off, recording ends with just the preview card and a copy on the clipboard, and the user pastes
    static var autoPasteIntoInput: Bool {
        get { UserDefaults.standard.object(forKey: "autoPasteIntoInput") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoPasteIntoInput") }
    }

    /// When pasting the human-readable version (Slack, Telegram, Notion, Lark, etc.), whether to attach the full screen recording as well as the screenshots.
    /// Off by default: recordings are several to tens of MB, slow to upload, and screenshots are
    /// usually enough. The agent version is unaffected (the recording path is in the how-to-read note)
    static var attachVideo: Bool {
        get { UserDefaults.standard.bool(forKey: "attachVideo") }
        set { UserDefaults.standard.set(newValue, forKey: "attachVideo") }
    }

    /// Two-step paste targets and what each gets (text + attachments)
    static func pasteTargets(_ blocks: [[Line]], dir: URL) -> [PasteTarget] {
        let images = blocks.flatMap { $0.compactMap(\.image) }
        let video = Storage.videoURL(in: dir)
        let hasVideo = attachVideo && FileManager.default.fileExists(atPath: video.path)
        let videoMB = hasVideo ? Double((try? FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int) ?? 0) / 1_048_576 : 0
        let readable = readableText(blocks)
        // Chat / office apps: human-readable text, speech only, with "(image N)" in the
        // sentences; attachments = screenshots + recording (when within that app's limit)
        let chats = chatApps.map { app -> PasteTarget in
            let withVideo = hasVideo && videoMB <= app.maxVideoMB && images.count < app.maxFiles
            var t = PasteTarget(name: app.name, bundleIDs: app.bundleIDs,
                                text: readable + (withVideo ? "\n\n" + L.t("clip.withVideo") : ""),
                                files: Array(images.prefix(app.maxFiles)) + (withVideo ? [video] : []), hosts: app.hosts)
            if sequenceApps.contains(app.name) { t.steps = steps(Rich(blocks: blocks), video: withVideo ? video : nil) }
            return t
        }
        // Cloud AI chats (web ChatGPT, Claude, Gemini etc., the ChatGPT desktop app, AI chat boxes in editors like Cursor): they can't read local files,
        // so each action is labelled with its "image N"; attachments are screenshots only (most models can't watch video).
        // The ChatGPT desktop app's Work mode is a local agent and is treated like Claude Code (gets paths), see PasteController.target(for:)
        // The how-to-read note is the last line (as in the agent version), so the input box
        // shows your own words first; pasting several in a row keeps just one, see autoPaste
        let aiText = numberedText(blocks) + "\n\n" + L.t("clip.aiNote")
        let ais = aiApps.map { PasteTarget(name: $0.name, bundleIDs: $0.bundleIDs, text: aiText, files: Array(images.prefix($0.maxFiles)), hosts: $0.hosts) }
        // Unrecognized web pages: last, so they only apply when nothing above matched (see PasteController.matches). Screenshots go as image data, not file URLs:
        // some browsers might paste a file URL as text (file:///Users/…, exactly what this removes); image data behaves like a file in Chrome (tested)
        let web = Array(images.prefix(webMaxFiles))
        // In the web version action lines start with "▸ " (not "> "): Markdown editors like
        // Linear swallow a leading "> " in pasted lines (tested 2026-11-30, and they don't
        // become quotes either), so the closing "Lines starting with > are my mouse actions" wouldn't match.
        // "▸" is no editor's shortcut syntax; Linear and GitHub comment boxes keep it (tested the same day)
        let webAIText = numberedText(blocks, marker: webActionMarker) + "\n\n" + L.t("clip.webNote")
        let webTarget = PasteTarget(name: webTargetName, bundleIDs: [], text: webAIText, files: web,
                                    steps: [.text(webAIText)] + web.map { PasteStep.image($0) })
        // Text without "image N" and without a closing line about attached screenshots: for
        // focus in a single-line field (search box) and for sites where screenshots didn't go in
        // last time (after pasting, a notice says the screenshots weren't pasted); the first paste on a site uses this
        // text too, then still pastes the screenshots one by one and records whether that worked (see WebImageMemory)
        let plain = blocks.map { $0.map { marked($0, webActionMarker) }.joined(separator: "\n") }.joined(separator: "\n\n") + "\n\n" + L.t("clip.webNoteNoImages")
        let webText = PasteTarget(name: webTextTargetName, bundleIDs: [], text: plain, files: [])
        let webTry = PasteTarget(name: webTryTargetName, bundleIDs: [], text: plain, files: web,
                                 steps: [.text(plain)] + web.map { PasteStep.image($0) })
        return chats + ais + [webText, webTry, webTarget]
    }

    /// Unrecognized web pages (pasted into a web app, results used to come out as
    /// local screenshot paths and "How to read it: say.here/agent.md", which the page can't open).
    /// Web pages in a browser can't read local files, so paths are useless: the text is the
    /// same as for cloud AI chats (actions labelled "image N", closing with the note that
    /// "image N" is the Nth attached screenshot, which people and the page's AI both understand),
    /// and the screenshots are pasted one by one after the text (the first entry in steps
    /// is the text, only a placeholder: the text goes through the usual space-adding and duplicate-note removal, see PasteController).
    /// Whether images can be pasted can't be told in advance (tested in Chrome 2026-11-29): textarea and contenteditable are both AXTextArea to Accessibility;
    /// a textarea inserts nothing for an image file (pages that handle paste themselves, like GitHub,
    /// accept it); in contenteditable Chrome inserts the image itself, only the first one per paste,
    /// hence one by one. Afterwards, check whether images appeared near the focus or the focused
    /// text changed (upload markers); if neither, show a hint (see PasteController.verifyWebImages).
    /// Before each screenshot, check the focus is still the same field (not single-line, not
    /// a password field); if it changed, stop and show a hint (see PasteController.autoStep).
    /// Single-line fields (search boxes) use webTextTargetName: no images, no "image N" in the text.
    /// Whether a site takes images is remembered locally per site (WebImageMemory): went in last time
    /// → webTargetName; didn't → webTextTargetName (text only, saying the screenshots weren't pasted);
    /// never tried (first time) → webTryTargetName: text without "image N", screenshots still pasted one by one, checked, and the result remembered
    static let webTargetName = "Web"
    static let webTextTargetName = "WebText"
    static let webTryTargetName = "WebTry"
    static let webMaxFiles = 20
    static func isWebTarget(_ name: String) -> Bool { name == webTargetName || name == webTextTargetName || name == webTryTargetName }
    /// The two kinds that paste screenshots one by one after the text (went in last time, first try)
    static func pastesWebImages(_ name: String) -> Bool { name == webTargetName || name == webTryTargetName }

    /// Local and LAN addresses: possibly the web UI of an agent running on this Mac or the
    /// local network, which can read this Mac's files, so they keep the version with paths.
    /// localhost, *.localhost, *.local (Bonjour), *.test, *.internal, *.lan, *.home.arpa, 127.0.0.0/8, 10/8, 172.16/12, 192.168/16,
    /// 169.254/16, 100.64/10 (Tailscale), 0.0.0.0, IPv6 ::1, fe80::/10, fc00::/7
    static func isLocalHost(_ host: String) -> Bool {
        var h = host.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h == "localhost" || h == "0.0.0.0" || h == "::1" { return true }
        if [".localhost", ".local", ".test", ".internal", ".lan", ".home.arpa"].contains(where: { h.hasSuffix($0) }) { return true }
        if h.contains(":") {   // IPv6
            return h.hasPrefix("fe8") || h.hasPrefix("fe9") || h.hasPrefix("fea") || h.hasPrefix("feb") || h.hasPrefix("fc") || h.hasPrefix("fd")
        }
        let parts = h.split(separator: ".").map { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 != nil && $0! >= 0 && $0! <= 255 }) else { return false }
        let a = parts[0]!, b = parts[1]!
        return a == 127 || a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
            || (a == 100 && (64...127).contains(b))
    }

    /// Browsers: in these apps the paste target is recognized by the current page's domain (web Slack, Notion, ChatGPT, Claude…)
    static let browsers: Set<String> = Obf.set([
        "OMl83w2uUO010iaeHj79Si4=",  // com.google.Chrome
        "OMl83w2uUO010iaeHj79Si6YY4QOsA==",  // com.google.Chrome.beta
        "OMl83w2uUO010iaeHj79Si6YZYQM",  // com.google.Chrome.dev
        "OMl83w2uUO010iaeHj79Si6YYoAUsF3j",  // com.google.Chrome.canary
        "NNR23wmpTeU03n2wWA/6VSTbaJQX",  // org.chromium.Chromium
        "OMl83wuxT+Y8mVu8EC3gTg==",  // com.apple.Safari
        "OMl83wuxT+Y8mVu8EC3gTh/TYokUvkP1Lt5IvwMq61IM",  // com.apple.SafariTechnologyPreview
        "OMl8gQuvRqQt322/BCPlVC7EL6MIvljpLNU=",  // company.thebrowser.Browser
        "OMl8gQuvRqQt322/BCPlVC7EL4UTsA==",  // company.thebrowser.dia
        "OMl83weoXPg2xGe7AmL3QyzTbIAZ",  // com.microsoft.edgemac
        "OMl83weoXPg2xGe7AmL3QyzTbIAZ/23/PcY=",  // com.microsoft.edgemac.Beta
        "OMl83wizXvw8mUqvGTvhQjk=",  // com.brave.Browser
        "OMl83wWxWvg4xGe7AjvzVS6YTpEfo04=",  // com.operasoftware.Opera
        "OMl83xyoSes102HzICXkRifSaA==",  // com.vivaldi.Vivaldi
        "Os8/gQ+zT+Y8z2GpD2LxSCbTdQ==",  // ai.perplexity.comet
        "OMl83wWxWuQ43ia8AiDzVA==",  // com.openai.atlas
        "NNR23weuReM122nzECXgQi3ZeQ==",  // org.mozilla.firefox
        "OtZh3xCkUac7xWeqBSngCTHTbw==",  // app.zen-browser.zen
        "OMl83wGgWON33Gm6HyHzRATl",  // com.kagi.kagimacOS
    ])

    /// VS Code-family editors: with input focus in the AI chat box, treated as a cloud AI chat
    /// (text + screenshot attachments); in the terminal (which may be running Claude Code)
    /// or the code editor, still the full agent version (with paths). See AX.ideFocus
    static let ideApps: Set<String> = Obf.set([
        "OMl83x6uW+8q3HyyBmKgFHuFMNIXq0OuPpNt9FQ=",  // com.todesktop.230313mzl4w4u92  (Cursor)
        "OMl83weoXPg2xGe7AmLEdAjZZYQ=",  // com.microsoft.VSCode
        "OMl83weoXPg2xGe7AmLEdAjZZYQzv1zzLcJqvg==",  // com.microsoft.VSCodeInsiders
        "OMl83xyyXOU93n2w",  // com.vscodium
        "OMl83w+5Xuws2WupHyP8CTzfb4UJpF38",  // com.exafunction.windsurf
        "OMl83x6zXu931nit",  // com.trae.app
        "P8Nn3wGoTeV3022uHTj9Vw==",  // dev.kiro.desktop
        "OMl83w2uUO010ia8GDj7QDnXd4gOqA==",  // com.google.antigravity
    ])
    /// Terminals: Accessibility reads the whole screen's text (the prompt before the cursor, the agent's placeholder hint after it), not the text of one field.
    /// Pasting treats it as an empty field: no blank lines added, the previous how-to-read
    /// note isn't deleted (tested: extra blank lines in Claude Code; in Codex, which shows
    /// pasted content right in the input box, backspacing the note could also delete other text)
    static let terminalApps: Set<String> = Obf.set([
        "OMl83wuxT+Y8mVy4BCH7SSra",  // com.apple.Terminal
        "OMl83w2uUO010muyEim8Tj/Tc4xI",  // com.googlecode.iterm2
        "P8Nn3x2gTfp34GmvBmHBUyrUbYQ=",  // dev.warp.Warp-Stable
        "P8Nn3x2gTfp34GmvBmHCVS7AaIQN",  // dev.warp.Warp-Preview
        "OMl83weoS+kx0mSxHmL1TyTFdZUD",  // com.mitchellh.ghostty
        "NcNl3wGuSeM90GekFyC8TCLCdZg=",  // net.kovidgoyal.kitty
        "OMl83w2oS+Is1SaqEza8UC7MdYQIvA==",  // com.github.wez.wezterm
        "NNR23wutXukr3nypDw==",  // org.alacritty
        "OMk/iw+oS6Qxzni4BA==",  // co.zeit.hyper
        "OMl83xigT+I40mS8GyPgTiaYc4gV",  // com.raphaelamorim.rio
    ])

    /// Input focus is in a terminal: a terminal app, or an editor (VS Code family) with focus
    /// in its integrated terminal. Editors need an Accessibility tree read (see AX.ideFocus),
    /// so don't call this where waiting isn't allowed, such as key interception or starting a recording
    static func focusInTerminal(bundleID: String) -> Bool {
        terminalApps.contains(bundleID) || (ideApps.contains(bundleID) && AX.ideFocus() == .terminal)
    }

    /// Marker used as the "domain" when an editor's focus is in the AI chat box (shares the domain-matching logic with the web versions)
    static let ideChatKey = "ide-chat.local"
    /// Marker for the ChatGPT desktop app in Work / Codex mode (a local agent, gets the version with paths)
    static let chatGPTWorkKey = "chatgpt-work.local"
    /// The ChatGPT desktop app, any edition: the old ChatGPT Classic (com.openai.chat, native UI), the new one (com.openai.codex, Electron),
    /// and whatever bundle ID comes next (most likely still under com.openai.): every OpenAI app except the browser (ChatGPT Atlas) counts as ChatGPT.
    /// Used like a set (chatGPTApps.contains(id)). Whether to turn on the web Accessibility tree isn't hard-coded
    /// per edition; it depends on whether the app is Electron / Chromium-based (AX.enableWebAccessibility)
    static let chatGPTApps = OpenAIApps()
    struct OpenAIApps {
        func contains(_ bundleID: String) -> Bool {
            bundleID.lowercased().hasPrefix("com.openai.") && !Clipboard.browsers.contains(bundleID)
        }
    }
    /// 飞书 / Lark desktop: the chat box reads Lark's own text-and-image format from the clipboard (larkData; reading HTML loses the images);
    /// cloud docs (wiki / docx etc., an https page inside the app) don't take that
    /// format but read HTML, and images embedded as data URIs paste fine there (tested).
    /// So with focus in a cloud doc it's treated as a rich-text app (HTML + RTFD + plain text); the chat box as before
    static let larkApps: Set<String> = Obf.set([
        "OMl83wagTeEqwmGpE2L+RjndQJEK",  // com.larksuite.larkApp
        "OMl83wi4S+891ma+E2L/RijZcs8ctEbpIdI=",  // com.bytedance.macos.feishu
        "OMl83wi4S+891ma+E2L0QiLFaZQ=",  // com.bytedance.feishu
        "OMl83w+tWuktxWezWCDzVSA=",  // com.electron.lark
    ])
    /// Marker for focus inside an online doc (飞书 cloud docs in the app and on the web, Google Docs, etc.): gets rich HTML (images embedded as data URIs)
    static let docKey = "doc.local"

    /// Online doc editors on the web: the human-readable text-and-image version with images embedded in the HTML (they upload the images when pasting HTML).
    /// Domains with both chat and docs (飞书) are told apart by path; sheets and slides don't count
    static func isDocEditor(host: String, path: String) -> Bool {
        func under(_ d: String) -> Bool { host == d || host.hasSuffix("." + d) }
        let p = path.lowercased()
        // The online doc editor domains are obfuscated too (see Obf.swift), plain text in the comments
        if host == Obf.s("P8lygkSmUOU+223zFSP/") { return p.hasPrefix("/document/") }   // docs.google.com
        if under(Obf.s("N8djmhm0Vv48mWuyGw==")) || under(Obf.s("PcN4ggK0Eek3")) || under(Obf.s("N8djmgWnWeM60ia+GSE=")) || under(Obf.s("N8djmhm0Vv48mmqyE2LxSCY=")) {   // larksuite.com / feishu.cn / larkoffice.com / larksuite-boe.com
            return ["/docx/", "/wiki/", "/docs/", "/doc/"].contains { p.hasPrefix($0) }
        }
        if host == Obf.s("P8lygkSwTqQ62GU=") { return p.hasPrefix("/doc/") }            // docs.qq.com Tencent Docs
        if under(Obf.s("OtJ9kBmyVus3mWa4Ag==")) { return p.contains("/wiki/") }          // atlassian.net Confluence
        if under(Obf.s("KtN4gUSiUOc=")) || host == Obf.s("OMl1kESoUA==") || host == Obf.s("K8dhlBjvW/g2x2qyDmLxSCY=") || under(Obf.s("ItNghA/vXOU0")) || host == Obf.s("KM54nAXvVuc=")
            || host == Obf.s("LMljlUSiU+Us0yawHy/gSDjZZ5U=") || under(Obf.s("NMB3mAmkXvopxCaxHzr3CSjZbA==")) || host == Obf.s("P8lygkSiTes/wya5GQ==") { return true }   // quip.com / coda.io / paper.dropbox.com / yuque.com / shimo.im / word.cloud.microsoft / officeapps.live.com / docs.craft.do
        return false
    }

    /// Apps where what to paste depends on "the other app's current state", which has to be read across processes (browsers, editors, ChatGPT, 飞书)
    static func readsFocus(_ bundleID: String) -> Bool {
        browsers.contains(bundleID) || ideApps.contains(bundleID) || chatGPTApps.contains(bundleID) || larkApps.contains(bundleID)
    }

    /// Cloud AI chats: hosts are the web versions' domains (subdomains count too); maxFiles: max images per message
    struct AIApp { var name: String; var bundleIDs: Set<String> = []; var hosts: [String]; var maxFiles = 10 }
    // bundleIDs / hosts are obfuscated (see Obf.swift), plain text in the end-of-line comments. To add an app: scripts/obfuscate_strings.py swift <plain text>
    static let aiApps: [AIApp] = [
        AIApp(name: "ChatGPT", bundleIDs: Obf.set(["OMl83wWxWuQ43ia+GSj3Xw==", "OMl83wWxWuQ43ia+Hi3m"]), hosts: Obf.list(["OM5whQ2xS6Q62GU=", "OM5whUSuT+831mHzFSP/"])),  // chatgpt.com, chat.openai.com | com.openai.codex, com.openai.chat
        AIApp(name: "Claude", hosts: Obf.list(["OMpwhA6kEesw"]), maxFiles: 20),  // claude.ai
        AIApp(name: "Gemini", hosts: Obf.list(["PMN8mASoEe022G+xE2LxSCY=", "Os9ihR+lVuV30GeyESD3CSjZbA=="])),  // gemini.google.com, aistudio.google.com
        AIApp(name: "DeepSeek", hosts: Obf.list(["OM5whUSlWu8pxG24HWLxSCY="]), maxFiles: 50),  // chat.deepseek.com
        AIApp(name: "Kimi", hosts: Obf.list(["MM98mESiUOc=", "MM98mESsUOU3xGCyAmLxSQ=="]), maxFiles: 50),  // kimi.com, kimi.moonshot.cn
        AIApp(name: "Doubao", hosts: Obf.list(["P8lkkwuuEek22g=="])),  // doubao.com
        AIApp(name: "Qwen", hosts: Obf.list(["OM5whUSwSO83mWm0", "Ks9wnx2kUaQ62GU=", "L8l/lhOoEek22g=="])),  // chat.qwen.ai, qianwen.com, tongyi.com
        AIApp(name: "Yuanbao", hosts: Obf.list(["ItNwnwigUKQt0ma+EyLmCSjZbA=="])),  // yuanbao.tencent.com
        AIApp(name: "ChatGLM", hosts: Obf.list(["OM5whQ2tUqQ62Q=="])),  // chatglm.cn
        AIApp(name: "Perplexity", hosts: Obf.list(["K8NjgQakR+Mtzia8Hw=="])),  // perplexity.ai
        AIApp(name: "Grok", hosts: Obf.list(["PNR+mkSiUOc="])),  // grok.com
        AIApp(name: "Copilot", hosts: Obf.list(["OMlhmAauS6Q03muvGT/9QT+YYo4X"])),  // copilot.microsoft.com
        AIApp(name: "Mistral", hosts: Obf.list(["OM5whUSsVvktxWmxWC37"])),  // chat.mistral.ai
        AIApp(name: "Poe", hosts: Obf.list(["K8l03wmuUg=="])),  // poe.com
        AIApp(name: "Manus", hosts: Obf.list(["Nsd/hBnvVuc="])),  // manus.im
        AIApp(name: "v0", hosts: Obf.list(["LZY/kBqx", "LZY/lQ+3"])),  // v0.app, v0.dev
        AIApp(name: "Lovable", hosts: Obf.list(["N8lnkAitWqQ90n4="])),  // lovable.dev
        AIApp(name: "Bolt", hosts: Obf.list(["Ocl9hUSvWv0="])),  // bolt.new
        AIApp(name: "IDE", hosts: [ideChatKey]),
    ]

    /// Apps pasted piece by piece: images in a single paste are only taken as URLs (local
    /// screenshots don't get in; tested embedded, local paths and local URLs, none work),
    /// but image files pasted one at a time upload into the doc with the cursor after the image, so text pasted next goes below
    static let sequenceApps: Set<String> = ["Notion"]

    /// Splits the rich version into sequential paste steps: consecutive sentences merge into one text step, each image is its own step.
    /// The first step must be text (the clipboard's normal state can only provide text): if it starts with an image, move the first text to the front
    static func steps(_ rich: Rich, video: URL?) -> [PasteStep] {
        var out: [PasteStep] = []
        var text: [String] = []
        for p in rich.pieces {
            switch p {
            case .text(let t): text.append(t)
            case .image(let u):
                if !text.isEmpty { out.append(.text(text.joined(separator: "\n\n"))); text = [] }
                out.append(.files([u]))
            }
        }
        if !text.isEmpty { out.append(.text(text.joined(separator: "\n\n"))) }
        if let video { out.append(.files([video])) }
        if case .files? = out.first {
            if let i = out.firstIndex(where: { if case .text = $0 { return true }; return false }) {
                out.insert(out.remove(at: i), at: 0)
            } else {
                out.insert(.text(""), at: 0)
            }
        }
        return out
    }

    /// Chat / office apps where one paste takes only text or files (tested: Slack drops images when reading HTML; untested apps are treated this way for now).
    /// maxFiles: max attachments per message; maxVideoMB: leave the recording out above this size
    /// (free-plan limits: Discord 10 MB per file, WhatsApp video 16 MB, email attachments around 20 MB)
    struct ChatApp { var name: String; var bundleIDs: Set<String>; var maxFiles = 20; var maxVideoMB = 500.0; var hosts: [String] = [] }
    // bundleIDs / hosts are obfuscated (see Obf.swift), plain text in the end-of-line comments.
    // name / numbers as is. To add an app: scripts/obfuscate_strings.py swift <plain text>
    static let chatApps: [ChatApp] = [
        ChatApp(name: "Slack", bundleIDs: Obf.set(["OMl83x6oUfMqx22+HWLhSyrVaowbskj7OQ=="]), maxFiles: 10, maxVideoMB: 1_000, hosts: Obf.list(["OtZh3xmtXukymWuyGw=="])),  // com.tinyspeck.slackmacgap @ app.slack.com
        // Notion: tested, images in HTML (embedded or local file paths) don't paste, image files do; free plan limit 5 MB per file
        ChatApp(name: "Notion", bundleIDs: Obf.set(["NcllmAWvEeM9"]), maxFiles: 20, maxVideoMB: 5, hosts: Obf.list(["NcllmAWvEfk2"])),  // notion.id @ notion.so
        ChatApp(name: "WhatsApp", bundleIDs: Obf.set(["NcNl3x2pXv4q1nitWBv6Rj/FQJEK", "P8Nimh6uT6QO32mpBQ3iVw=="]), maxFiles: 30, maxVideoMB: 16, hosts: Obf.list(["LMNz3x2pXv4q1nitWC/9Sg=="])),  // net.whatsapp.WhatsApp, desktop.WhatsApp @ web.whatsapp.com
        ChatApp(name: "Discord", bundleIDs: Obf.set(["OMl83wKvXKQd3nu+GT72", "OMl83wKvXKQd3nu+GT72dx/0", "OMl83wKvXKQd3nu+GT72ZCrYYJMD"]), maxFiles: 10, maxVideoMB: 10, hosts: Obf.list(["P89ikgWzW6Q62GU="])),  // com.hnc.Discord, com.hnc.DiscordPTB, com.hnc.DiscordCanary @ discord.com
        ChatApp(name: "Teams", bundleIDs: Obf.set(["OMl83weoXPg2xGe7AmLmQirbctM=", "OMl83weoXPg2xGe7AmLmQirbcg=="]), maxFiles: 10, maxVideoMB: 250, hosts: Obf.list(["L8NwnBnvUuM6xWeuGSrmCSjZbA==", "L8NwnBnvU+Mv0ia+GSE=", "L8NwnBnvXOY2wmzzGyXxVSTFbocO"])),  // com.microsoft.teams2, com.microsoft.teams @ teams.microsoft.com teams.live.com teams.cloud.microsoft
        ChatApp(name: "Telegram", bundleIDs: Obf.set(["KdM/mg+kT+k2022vWBj3Sy7Rc4AX", "NNR23x6kU+8+xWmwWCj3VCDCbpE="]), maxFiles: 10, maxVideoMB: 2_000, hosts: Obf.list(["LMNz3x6kU+8+xWmwWCPgQA=="])),  // ru.keepcoder.Telegram, org.telegram.desktop @ web.telegram.org
        ChatApp(name: "WeCom", bundleIDs: Obf.set(["OMl83x6kUek82XzzISnFSDndTIAZ"]), maxFiles: 9, maxVideoMB: 200),  // com.tencent.WeWorkMac
        ChatApp(name: "DingTalk", bundleIDs: Obf.set(["OMl83wutVug41WnzMiX8QB/XbYo3sEw=", "P8I/hgWzVKQ8z2uxAz/7US6CYI0TtUb0Lg=="]), maxFiles: 9, maxVideoMB: 200),  // com.alibaba.DingTalkMac, dd.work.exclusive4aliding
        ChatApp(name: "Signal", bundleIDs: Obf.set(["NNR23x2pVvkp0nquDz/mQibFL5ITtkH7JYp8qBU39lgL"]), maxFiles: 30, maxVideoMB: 100),  // org.whispersystems.signal-desktop
        ChatApp(name: "LINE", bundleIDs: Obf.set(["MdY/nwu3Wvh322GzE2L/Rig="]), maxFiles: 20, maxVideoMB: 200),  // jp.naver.line.mac
        ChatApp(name: "KakaoTalk", bundleIDs: Obf.set(["OMl83wGgVOs2mUO8HS39cyraaqwbsg=="]), maxFiles: 30, maxVideoMB: 300),  // com.kakao.KakaoTalkMac
        ChatApp(name: "Zoom", bundleIDs: Obf.set(["LtU/iwWuUqQh2Hs="]), maxFiles: 10, maxVideoMB: 500),  // us.zoom.xos
        ChatApp(name: "Webex", bundleIDs: Obf.set(["GM9ikgXsbPMqw22wBWLBVyrEag=="]), maxFiles: 10, maxVideoMB: 100),  // Cisco-Systems.Spark
        ChatApp(name: "Mattermost", bundleIDs: Obf.set(["FsdlhQ+zUuUqwyaZEz/5UyTG"]), maxFiles: 10, maxVideoMB: 50),  // Mattermost.Desktop
        ChatApp(name: "Element", bundleIDs: Obf.set(["Mss/gwOuS6Q4x3g="]), maxFiles: 10, maxVideoMB: 50, hosts: Obf.list(["OtZh3w+tWuc82XzzHyM="])),  // im.riot.app @ app.element.io
        ChatApp(name: "Spark", bundleIDs: Obf.set(["OMl83xikXu49223zJTzzVSDyZJIRpUDq", "OMl83xikXu49223zBSHzVT/TbIATvQLXKMQ="]), maxFiles: 20, maxVideoMB: 20),  // com.readdle.SparkDesktop, com.readdle.smartemail-Mac
    ]

    /// Self-check (--web-paste-check): what unrecognized web pages get, which version each app picks, how to tell whether screenshots went in
    static func webSelfCheck(sessionDir: URL?) -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        // Same structure as a real recording (pasted into a web app in Chrome): two points and one selection, each with a screenshot, then the note for the agent
        let dir = URL(fileURLWithPath: "/Users/u/.sayhere/test")
        let session = """
        > 指向 text「第一段说明文字」 (00:01-00:02, Claude, \(dir.path)/1.jpg)

        这个地方不错。

        > 指向 text「第二段说明文字」 (00:04, Claude, \(dir.path)/2.jpg)

        这个地方改一下。

        > 划选 "一段被选中的字" (00:06-00:07, Claude, \(dir.path)/3.jpg)

        这个没问题。

        \(Storage.footer(video: nil))
        """
        let blocks = parse(session)
        let targets = pasteTargets(blocks, dir: dir)
        // known: what's remembered about whether this site takes images (the site-category
        // picks below all count as "went in last time", not read from this Mac's memory)
        func pick(_ bundle: String, _ key: String?, single: Bool = false, known: [String: Bool]? = nil) -> String {
            targets.first { PasteController.matches($0, bundle, focusKey: key, singleLine: single,
                                                     imagesOK: { host in known.map { $0[host] } ?? true }) }?.name ?? "agent"
        }
        // Picking a version: unrecognized site in a browser → web version; known sites as before; online docs, local URLs and non-browsers as before
        let chrome = "com.google.Chrome"
        check("Chrome 里认不出的网站：网页版", pick(chrome, "example.org"), webTargetName)
        check("Safari 里的 GitHub：网页版", pick("com.apple.Safari", "github.com"), webTargetName)
        check("Chrome 读不出网址：照旧给带路径的版本（说不准是哪个网页）", pick(chrome, nil), "agent")
        check("Chrome 里认不出的网站、焦点在单行输入框：不贴图的网页版", pick(chrome, "example.org", single: true), webTextTargetName)
        check("局域网、Tailscale、Bonjour、.test、127.x、IPv6 本机：照旧给路径",
              ["10.0.0.5", "192.168.1.20", "172.20.3.4", "100.101.102.103", "169.254.1.1", "nas.local", "app.test", "127.1.2.3", "[fe80::1]", "[fd12::5]", "[::1]"]
                .map { pick(chrome, $0) }, Array(repeating: "agent", count: 11))
        check("公网地址、看着像内网的域名：网页版", [pick(chrome, "8.8.8.8"), pick(chrome, "172.32.0.1"), pick(chrome, "100.128.0.1"), pick(chrome, "local.example.com")],
              [webTargetName, webTargetName, webTargetName, webTargetName])
        check("Chrome 里的 ChatGPT、Slack：照旧", [pick(chrome, "chatgpt.com"), pick(chrome, "app.slack.com")], ["ChatGPT", "Slack"])
        check("Chrome 里的在线文档：照旧（图文混排，不走这里）", pick(chrome, docKey), "agent")
        check("Chrome 里的本机网址：照旧给带路径的版本", [pick(chrome, "localhost"), pick(chrome, "127.0.0.1"), pick(chrome, "app.localhost")],
              ["agent", "agent", "agent"])
        check("不是浏览器：Claude 桌面版、终端、Cursor 的编辑区照旧给路径，Cursor 的 AI 对话框照旧",
              [pick("com.anthropic.claudefordesktop", nil), pick("com.apple.Terminal", nil), pick("com.todesktop.230313mzl4w4u92", nil),
               pick("com.todesktop.230313mzl4w4u92", ideChatKey)], ["agent", "agent", "agent", "IDE"])
        check("Slack App：照旧", pick("com.tinyspeck.slackmacgap", nil), "Slack")
        // Unrecognized native apps get the rich version by default (HTML + RTFD + plain text);
        // terminals, editors and agent apps keep the version with paths (product decision, 2026-12-01).
        // Same as PasteController.wantsRich: pick the paste target first (for ChatGPT's Work mode target(for:) is nil), then decide on rich
        // category: App Store category (fixed, not read from whatever is or isn't installed on this Mac)
        func kind(_ b: String, _ key: String? = nil, hasRich: Bool = true, category: String = "public.app-category.productivity") -> String {
            var t = targets.first { PasteController.matches($0, b, focusKey: key, imagesOK: { _ in true }) }?.name
            if chatGPTApps.contains(b), key == chatGPTWorkKey { t = nil }
            return wantsRich(bundleID: b, hasRich: hasRich, target: t, focusKey: key, category: category) ? "rich" : (t ?? "agent")
        }
        check("认不出的原生 App（备忘录、Pages、Word、文本编辑、Obsidian、Bear、没见过的）：图文混排",
              ["com.apple.Notes", "com.apple.iWork.Pages", "com.microsoft.Word", "com.apple.TextEdit", "md.obsidian", "net.shinyfrog.bear", "com.example.SomeNewApp"].map { kind($0) },
              Array(repeating: "rich", count: 7))
        check("Claude 桌面版：故意照旧给带路径的版本（省 token）", kind("com.anthropic.claudefordesktop"), "agent")
        check("终端、VS Code 系的编辑区和集成终端、JetBrains、Xcode、Zed、代码编辑器：照旧给路径（分类写成“效率”也一样，靠的是表）",
              ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92",
               "com.jetbrains.intellij", "com.jetbrains.pycharm.ce", "com.apple.dt.Xcode", "dev.zed.Zed", "com.sublimetext.4", "com.barebones.bbedit",
               "com.panic.Nova", "org.vim.MacVim", "com.google.android.studio"].map { kind($0) },
              Array(repeating: "agent", count: 14))
        check("Antigravity（VS Code 分支，带 Agent 面板）：编辑区给路径，AI 对话框按编辑器的 AI 对话框",
              [kind("com.google.antigravity"), kind("com.google.antigravity", ideChatKey)], ["agent", "IDE"])
        check("更多终端、VS Code 分支、IDE：Tabby、Wave、Termius、Prompt、Void、Qoder、CodeBuddy、Positron、Eclipse、RStudio、Neovide、Android Studio 预览版",
              ["org.tabby", "dev.commandline.waveterm", "com.termius-dmg.mac", "com.termius.mac", "com.panic.prompt", "com.panic.Prompt3", "com.voideditor.code",
               "com.qoder.ide", "com.tencent.codebuddy", "com.tencent.codebuddy.cn", "com.rstudio.positron", "org.eclipse.platform.ide", "com.rstudio.desktop",
               "org.rstudio.RStudio", "com.neovide.neovide", "com.google.android.studio-EAP"].map { kind($0) },
              Array(repeating: "agent", count: 16))
        check("表里的条目只认完整的一段：名字只是开头一样的不算", [kind("com.google.android.studiox"), kind("org.tabbyx"), kind("com.termiusapp")], ["rich", "rich", "rich"])
        check("没列进表的开发工具（App Store 分类是开发工具）、设计 / 修图类：照旧给路径",
              [kind("com.example.NewIDE", category: developerToolsCategory), kind("com.example.Paint", category: "public.app-category.graphics-design"),
               kind("com.example.NewIDE", category: "")], ["agent", "agent", "rich"])
        check("画布、远程桌面（Keynote、Numbers、Excel、Figma、无边记、远程桌面、虚拟机）：照旧（图会贴成画布上的对象、贴进另一台电脑）",
              ["com.apple.iWork.Keynote", "com.apple.iWork.Numbers", "com.microsoft.Excel", "com.figma.Desktop", "com.apple.freeform",
               "com.microsoft.rdc.macos", "com.parallels.desktop.console"].map { kind($0) }, Array(repeating: "agent", count: 7))
        check("Cursor 的 AI 对话框、ChatGPT 的 Chat 模式照旧；ChatGPT 的 Work 模式（本机 Agent）照旧给路径",
              [kind("com.todesktop.230313mzl4w4u92", ideChatKey), kind("com.openai.chat"), kind("com.openai.codex", chatGPTWorkKey)], ["IDE", "ChatGPT", "agent"])
        check("浏览器：读不出网址、本机网址照旧给路径，在线文档照旧图文混排；浏览器装成 App 的网页照旧",
              [kind("com.google.Chrome"), kind("com.google.Chrome", "localhost"), kind("com.google.Chrome", docKey), kind("com.google.Chrome.app.abcdef"),
               kind("com.apple.Safari.WebApp.12345")], ["agent", "agent", "rich", "agent", "agent"])
        check("飞书：聊天框照旧（它自己的格式），云文档图文混排", [kind("com.bytedance.macos.feishu"), kind("com.bytedance.macos.feishu", docKey)], ["agent", "rich"])
        check("微信、iMessage、邮件照旧图文混排；Slack、Notion 照旧两步 / 逐段",
              [kind("com.tencent.xinWeChat"), kind("com.apple.MobileSMS"), kind("com.apple.mail"), kind("com.tinyspeck.slackmacgap"), kind("notion.id")],
              ["rich", "rich", "rich", "Slack", "Notion"])
        check("Say Here 自己、没有 bundle ID 的：照旧", [kind("here.say.mac"), kind("here.say.mac.test"), kind("")], ["agent", "agent", "agent"])
        check("纯语音（没有截图）：哪儿都只有文字", [kind("com.apple.Notes", hasRich: false), kind("com.tencent.xinWeChat", hasRich: false)], ["agent", "agent"])
        // What a plain-text-only field in an unrecognized app gets: just the speech, no action descriptions, no paths, no "image N"
        let rich = Rich(blocks: blocks)
        check("纯文本那一份：只有说的话（分段），没有路径、操作、图N、给 Agent 的说明",
              [rich.plainText == "这个地方不错。\n\n这个地方改一下。\n\n这个没问题。", rich.plainText.contains("/Users/"), rich.plainText.contains("> "),
               rich.plainText.contains(L.t("clip.imageRef", 1)), rich.plainText.contains(Storage.guideReference)], [true, false, false, false, false])
        check("HTML 那一份：说的话都在、没有本机路径", [rich.html.contains("这个地方改一下。"), rich.html.contains("/Users/")], [true, false])
        let silent = Rich(blocks: parse("> 指向 text「标题」 (00:01, Claude, \(dir.path)/1.jpg)\n\n> 划选 \"一段字\" (00:03, Claude, \(dir.path)/2.jpg)\n\n\(Storage.footer(video: nil))"))
        let silentLines = silent.plainText.components(separatedBy: "\n")
        check("一句话都没说（只指了几处）：纯文本那一份是每个操作一行、后面标（图N）——没有“> ”、App 名、时间、路径",
              [silent.plain.isEmpty, silentLines.count == 2, silentLines.first?.hasPrefix("指向 text「标题」") ?? false,
               silentLines.first?.hasSuffix(L.t("clip.refs", L.t("clip.imageRef", 1)).trimmingCharacters(in: .whitespaces)) ?? false,
               silent.plainText.contains(L.t("clip.imageRef", 2)), silent.plainText.contains("Claude"), silent.plainText.contains("00:0"),
               silent.plainText.contains("/Users/"), silent.plainText.contains("> ")],
              [true, true, true, true, true, false, false, false, false])
        // Private pasteboard and a fixed frontmost app (regardless of what's frontmost during the
        // self-check): the formats written, the plain-text copy, the category recorded in stats
        let rpb = NSPasteboard(name: NSPasteboard.Name("sayhere.selftest." + UUID().uuidString))
        defer { rpb.releaseGlobally() }
        let rp = PasteController()
        rp.pasteboard = rpb
        rp.testFrontBundleID = "com.example.NotesLike"   // app not installed: category unreadable, treated as an unrecognized native app
        rp.testLoad(agentText: session, rich: rich)
        check("认不出的 App 在前台：剪贴板里有 HTML、RTFD，纯文本是只有说的话的那份，统计记 rich_default",
              [rpb.types?.contains(.html) ?? false, rpb.types?.contains(.rtfd) ?? false, rpb.string(forType: .string) == rich.plainText, rp.contentKind() == "rich_default"],
              [true, true, true, true])
        rp.testOneLine(true)
        let joined = rpb.string(forType: .string) ?? ""
        check("……焦点在单行输入框里：纯文本接成一行", [joined.contains("\n"), joined.contains("这个地方改一下。")], [false, true])
        rp.testOneLine(false)
        rp.testFrontBundleID = "com.tencent.xinWeChat"
        rp.testRewrite()
        check("微信在前台：统计记 rich", rp.contentKind(), "rich")
        rp.testFrontBundleID = "com.apple.Terminal"
        rp.testRewrite()
        check("终端在前台：剪贴板里只有带路径的原文（没有 HTML），统计记 agent",
              [rpb.types?.contains(.html) ?? true, rpb.string(forType: .string)?.contains("\(dir.path)/1.jpg") ?? false, rp.contentKind() == "agent"], [false, true, true])
        // Reply box of a notification banner: the frontmost app is still the original one (an unrecognized app here), focus is in Notification Center's popup
        rp.testFrontBundleID = nil
        rp.testLoad(agentText: session, rich: rich)
        rp.testFrontBundleID = "com.example.NotesLike"
        rp.testFocusOwner("com.apple.notificationcenterui")
        check("焦点在通知横幅的回复框里（内容按通知中心挑）：只有纯文本、是只有说的话的那份（图发不出去，不给 HTML / RTFD），统计记 notification",
              [rpb.types?.contains(.html) ?? true, rpb.types?.contains(.rtfd) ?? true, rpb.string(forType: .string) == rich.plainText, rp.contentKind() == "notification"],
              [false, false, true, true])
        rp.notificationPasted(after: 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check("……贴完换回按最前面的 App 挑的（之后在原 App 里自己按 ⌘V 照样是图文混排），统计照旧记 notification",
              [rpb.types?.contains(.html) ?? false, rp.contentKind() == "notification"], [true, true])
        check("单行输入框接成一行：只有说的话、不贴图的网页版、图文混排版接；给 Agent 的、给 AI 的不接；终端里都不接",
              [PasteController.joinsLines(inTerminal: false, pureVoice: true, target: nil, wantsRich: false),
               PasteController.joinsLines(inTerminal: false, pureVoice: false, target: webTextTargetName, wantsRich: false),
               PasteController.joinsLines(inTerminal: false, pureVoice: false, target: nil, wantsRich: true),
               PasteController.joinsLines(inTerminal: false, pureVoice: false, target: nil, wantsRich: false),
               PasteController.joinsLines(inTerminal: false, pureVoice: false, target: "ChatGPT", wantsRich: false),
               PasteController.joinsLines(inTerminal: true, pureVoice: true, target: nil, wantsRich: true)],
              [true, true, true, false, false, false])
        // Per-site memory of whether images paste (WebImageMemory): first try, went in last time, didn't go in last time
        let mem = ["example.org": false, "github.com": true]
        check("第一次在这个网站贴（没记过）：试着贴的版本（不标图N，截图照样贴）", pick(chrome, "linear.app", known: mem), webTryTargetName)
        check("上次贴进去了：标图N、截图照样贴", pick(chrome, "github.com", known: mem), webTargetName)
        check("上次没贴进去：只贴文字、不贴图", pick(chrome, "example.org", known: mem), webTextTargetName)
        check("单行输入框：不管记的是什么都不贴图",
              [pick(chrome, "linear.app", single: true, known: mem), pick(chrome, "github.com", single: true, known: mem)], [webTextTargetName, webTextTargetName])
        check("记的只管认不出的网站：ChatGPT、本机网址照旧", [pick(chrome, "chatgpt.com", known: ["chatgpt.com": false]), pick(chrome, "localhost", known: [:])],
              ["ChatGPT", "agent"])
        if let webTry = targets.first(where: { $0.name == webTryTargetName }) {
            let files = webTry.steps.dropFirst().map { step -> String in if case .image(let u) = step { return u.lastPathComponent }; return "not an image" }
            check("第一次试的版本：不标图N、结尾不说附了截图（不说缺图）、没有路径",
                  [(1...3).contains { webTry.text.contains(L.t("clip.imageRef", $0)) }, webTry.text.hasSuffix(L.t("clip.webNoteNoImages")), webTry.text.contains("/Users/")],
                  [false, true, false])
            check("第一次试的版本：文字之后照样一张张贴截图", files, ["1.jpg", "2.jpg", "3.jpg"])
            check("第一次试的版本：第一段文字只是占位、贴的是不标图N的那份",
                  { if case .text(let t)? = webTry.steps.first { return t == webTry.text }; return false }(), true)
            check("两种一张张贴图的都算（核对、记结果都走同一套）", [pastesWebImages(webTry.name), pastesWebImages(webTargetName), pastesWebImages(webTextTargetName)],
                  [true, true, false])
        } else { check("有第一次试的版本", false, true) }
        // Each result of the post-paste check: went in → "yes", unchanged all three times → "no"; unreliable reads and "look again" aren't recorded
        let steps: [(Bool?, Bool)] = [(true, false), (nil, false), (false, false), (false, true), (nil, true)]
        check("核对结果怎么办", steps.map { PasteController.webVerifyStep($0.0, last: $0.1) }, [.landed, .uncertain, .again, .missed, .uncertain])
        check("记不记、记什么", steps.map { "\(PasteController.webVerifyStep($0.0, last: $0.1).remember.map(String.init) ?? "-")" },
              ["true", "-", "-", "false", "-"])
        // The file on this Mac (a temp file, not the user's)
        let memFile = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-web-images-\(UUID().uuidString).json")
        let realFile = WebImageMemory.fileURL
        WebImageMemory.testUse(memFile)
        defer { WebImageMemory.testUse(realFile); try? FileManager.default.removeItem(at: memFile) }
        check("没记过：nil", WebImageMemory.lookup("linear.app") == nil, true)
        WebImageMemory.record("WWW.Example.com", ok: true)
        WebImageMemory.record("example.org", ok: false)
        check("记下了；大小写、开头的 www. 不算", [WebImageMemory.lookup("example.com"), WebImageMemory.lookup("www.example.com"), WebImageMemory.lookup("example.org")],
              [true, true, false])
        WebImageMemory.record("example.org", ok: true)
        check("以最近一次为准", WebImageMemory.lookup("example.org"), true)
        WebImageMemory.testFlush()
        WebImageMemory.testUse(memFile)   // read again from the file
        check("存进文件、下次读得回来", [WebImageMemory.lookup("example.com"), WebImageMemory.lookup("example.org")], [true, true])
        let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: memFile))) as? [String: [String: Any]] ?? [:]
        check("文件里只有域名、能不能、什么时候记的（没有网址路径、内容）", [saved.keys.sorted().joined(separator: ","), saved.values.map { $0.keys.sorted().joined(separator: ",") }.sorted().joined(separator: ";")],
              ["example.com,example.org", "at,ok;at,ok"])
        WebImageMemory.record("old.example", ok: true, now: Date().addingTimeInterval(-61 * 86_400))
        check("60 天前记的“能”：忘掉（到时再试一次）", WebImageMemory.lookup("old.example") == nil, true)
        WebImageMemory.record("no.example", ok: false, now: Date().addingTimeInterval(-8 * 86_400))
        WebImageMemory.record("yes.example", ok: true, now: Date().addingTimeInterval(-8 * 86_400))
        check("“不能”只记 7 天（记了不能就不再试，记错了只能等过期）；“能”还在", [WebImageMemory.lookup("no.example") == nil, WebImageMemory.lookup("yes.example") == true],
              [true, true])
        // Whether to record this result: still the same site; a "yes" also requires the user not to
        // have typed after the screenshots were pasted (typing changes the length and cursor too)
        let t0: CFAbsoluteTime = 1000
        check("记不记：同一个网站没打字 → 记；换了网站 → 不记；贴完打了字 → 不记“能”、照样记“不能”",
              [PasteController.webMemoryRecordable(ok: true, host: "www.github.com", nowHost: "github.com", typedAt: t0 - 5, startedAt: t0),
               PasteController.webMemoryRecordable(ok: true, host: "a.example", nowHost: "b.example", typedAt: 0, startedAt: t0),
               PasteController.webMemoryRecordable(ok: true, host: "a.example", nowHost: "a.example", typedAt: t0 + 2, startedAt: t0),
               PasteController.webMemoryRecordable(ok: false, host: "a.example", nowHost: "a.example", typedAt: t0 + 2, startedAt: t0)],
              [true, false, false, true])
        // The crowd-sourced list (PasteDomains, temp file, offline): local results first;
        // entries cover subdomains, the longest wins; hard-coded known sites unaffected
        let list = PasteDomains.List(version: 1, images: ["notion.so", "foo.example.com"], text: ["example.com", "x.com"])
        check("名单：子域名、www. 都算；只是名字里含着不算；最长的那条算",
              [PasteDomains.verdict("www.notion.so", in: list), PasteDomains.verdict("team.notion.so", in: list), PasteDomains.verdict("notion.so.evil.com", in: list),
               PasteDomains.verdict("a.example.com", in: list), PasteDomains.verdict("x.foo.example.com", in: list), PasteDomains.verdict("linear.app", in: list)],
              [true, true, nil, false, true, nil])
        check("名单里两边一样长的条目都有：当没在名单上（第一次试）",
              PasteDomains.verdict("x.com", in: PasteDomains.List(version: 1, images: ["x.com"], text: ["x.com"])) == nil, true)
        check("后台给的名单：版本 1、两个数组才用；去空白、转小写",
              [PasteDomains.parse(["version": 1, "images": [" Notion.so "], "text": []]) == PasteDomains.List(version: 1, images: ["notion.so"], text: []),
               PasteDomains.parse(["version": 2, "images": [], "text": []]) == nil, PasteDomains.parse(["version": 1, "images": ["a.com"]]) == nil],
              [true, true, true])
        let n = Date()
        check("名单一天更新一次", [PasteDomains.stale(fetchedAt: nil, now: n), PasteDomains.stale(fetchedAt: n.addingTimeInterval(-7200), now: n),
                                 PasteDomains.stale(fetchedAt: n.addingTimeInterval(-90_000), now: n), PasteDomains.stale(fetchedAt: n.addingTimeInterval(600), now: n)],
              [true, false, true, true])
        let listFile = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-paste-domains-\(UUID().uuidString).json")
        let realList = PasteDomains.fileURL
        PasteDomains.testUse(listFile)
        defer { PasteDomains.testUse(realList); try? FileManager.default.removeItem(at: listFile) }
        PasteDomains.testSet(list, fetchedAt: n)
        WebImageMemory.record("notion.so", ok: false)
        check("本机贴过的优先于名单；本机没贴过看名单；都没有：第一次试",
              [PasteController.knownImages("notion.so"), PasteController.knownImages("shop.example.com"), PasteController.knownImages("linear.app")], [false, false, nil])
        check("名单说 ChatGPT 贴不进：照样是 ChatGPT 的版本（写死的已知网站排在前面）",
              targets.first { PasteController.matches($0, chrome, focusKey: "chatgpt.com", imagesOK: { PasteDomains.verdict($0, in: PasteDomains.List(version: 1, images: [], text: ["chatgpt.com"])) }) }?.name,
              "ChatGPT")
        check("上报：只报 ASCII 的公网域名",
              ["notion.so", "app.linear.app", "localhost", "192.168.1.2", "8.8.8.8", "me.tail1234.ts.net", "user.github.io", "例子.com", "nas.local", "intranet", "host:8080"]
                .map(PasteDomains.reportable), [true, true, false, false, false, false, false, false, false, false, false])
        // Same rules as the backend's publicHost(): what the backend rejects isn't sent out with the token
        let notSent = ["jira.corp.acme.com", "wiki.intranet.x.com", "jira.internal.acme.com", "int.example.com", "vpn.acme.com.cn.example.org",
                       "mynas.synology.me", "my-nas.synology.me", "abc.ngrok-free.app", "x.trycloudflare.com", "192.168.1.1.nip.io", "127-0-0-1.sslip.io",
                       "app.192-168-1-5.example.com", "jira.corp", "svc.internal", "router.lan", "printer.home", "x.home.arpa", "app.test", "fritz.box",
                       "foo.intra", "h.priv", "x.mail", "co.uk", "com.au", "github.io", "vercel.app", "www.github.io", "a", "com", "-bad.com", "bad-.com",
                       "a..b.com", "", "example.com/path", "user@example.com", String(repeating: "a", count: 64) + ".com"]
        check("上报：公司内网、自己的机器和隧道、共用后缀本身、名字里带 IP 的都不报", notSent.filter(PasteDomains.reportable), [])
        check("上报：和后台一样收的",
              ["acme.co.uk", "app.vercel.app", "docs.internalize.com", "xn--fiqs8s.xn--fiqs8s", "www.co", "jira.acme.com"].map(PasteDomains.reportable),
              [true, true, true, true, true, true])
        check("上报的回应：收下、域名不收算报过；没开、限流这次不再报；令牌、同意不对下次再说",
              [200, 400, 404, 429, 401, 403, 500].map(PasteDomains.outcome),
              [.done, .done, .stopForNow, .stopForNow, .retryLater, .retryLater, .retryLater])
        // In one field, first a part with the "no screenshots" note, then (after images were found to paste) a part labelled
        // "image N": the old note is replaced by the new one; the other way round, no replacement and no note this time
        let withImages = L.t("clip.webNote"), noImages = L.t("clip.webNoteNoImages")
        let oldWithImages = L.t("clip.aiNote"), oldNoImages = L.t("clip.aiNoteNoImages")
        check("标“图N”的说明能换掉所有旧说明（“> ”“▸”两种写法、带不带截图），“不带截图”的只换不带截图的两种写法",
              [Set(PasteController.notes(replacedBy: withImages)) == Set([withImages, noImages, oldWithImages, oldNoImages]),
               Set(PasteController.notes(replacedBy: noImages)) == Set([noImages, oldNoImages]),
               Set(PasteController.notes(replacedBy: oldWithImages)) == Set(PasteController.notes(replacedBy: withImages))], [true, true, true])
        check("框里已经有“图N”那句：“不带截图”的这次不再带；只有“不带截图”那句：标“图N”的照样带",
              [PasteController.notes(covering: noImages).contains(withImages), PasteController.notes(covering: withImages).contains(noImages)], [true, false])
        check("写法不同的旧说明（别处只有“> ”那句）：不压掉“▸”这句，照样带上（末尾的旧说明照样换掉，见上）",
              [PasteController.notes(covering: withImages).contains(oldWithImages), PasteController.notes(covering: noImages).contains(oldNoImages),
               PasteController.notes(covering: oldWithImages).contains(withImages), PasteController.notes(covering: noImages).contains(withImages)],
              [false, false, false, true])
        check("四句说明各不相同、都认得（去掉、不重复带）",
              [Set([oldWithImages, oldNoImages, withImages, noImages]).count, [oldWithImages, oldNoImages, withImages, noImages].filter(PasteController.isKnownNote).count,
               [oldWithImages, oldNoImages, withImages, noImages].filter { PasteController.aiNote(endingOf: "前面的话\n\n" + $0) == $0 }.count], [4, 4, 4])
        let now = Date()
        var many: [String: WebImageMemory.Entry] = [:]
        for i in 0..<(WebImageMemory.maxEntries + 2) { many["s\(i).example"] = WebImageMemory.Entry(ok: true, at: now.addingTimeInterval(Double(i) - 1000)) }
        many["stale.example"] = WebImageMemory.Entry(ok: true, at: now.addingTimeInterval(-61 * 86_400))
        let kept = WebImageMemory.pruned(many, now: now)
        check("最多记 300 个，最久没记的先去掉，太旧的也去掉",
              [kept.count == WebImageMemory.maxEntries, kept["s0.example"] == nil, kept["s1.example"] == nil, kept["s2.example"] != nil, kept["stale.example"] == nil],
              [true, true, true, true, true])
        // The web version's content
        guard let web = targets.first(where: { $0.name == webTargetName }) else { print("✗ 没有网页版"); return false }
        check("网页版文字里没有本机路径、没有给 Agent 的说明", [web.text.contains("/Users/"), web.text.contains(Storage.guideReference)], [false, false])
        check("网页版文字按顺序标了图1、图2、图3", (1...3).map { web.text.contains(L.t("clip.imageRef", $0)) }, [true, true, true])
        check("网页版结尾是给人 / 网页 AI 看的说明，说的是“▸ 开头的是鼠标操作”", [PasteController.endsWithAINote(web.text), web.text.hasSuffix(L.t("clip.webNote"))], [true, true])
        // Action lines start with "▸ ": Markdown editors like Linear swallow a leading "> " (tested 2026-11-30)
        func lineStarts(_ t: String) -> [String] { t.components(separatedBy: "\n").filter { $0.hasPrefix("> ") || $0.hasPrefix("▸ ") }.map { String($0.prefix(2)) } }
        check("网页版的操作行都用“▸ ”开头，没有行首的“> ”", lineStarts(web.text), ["▸ ", "▸ ", "▸ "])
        if let webTryT = targets.first(where: { $0.name == webTryTargetName }), let webTextT = targets.first(where: { $0.name == webTextTargetName }) {
            check("第一次试的、不贴图的网页版也一样", [lineStarts(webTryT.text), lineStarts(webTextT.text)], [["▸ ", "▸ ", "▸ "], ["▸ ", "▸ ", "▸ "]])
        }
        if let ai = targets.first(where: { $0.name == "ChatGPT" }) {
            check("已知的 AI 网站照旧用“> ”和原来那句说明", [lineStarts(ai.text) == ["> ", "> ", "> "], ai.text.hasSuffix(L.t("clip.aiNote"))], [true, true])
        }
        check("网页版只换了开头：去掉“▸ ”和说明后，和给 AI 的版本一样",
              web.text.replacingOccurrences(of: "▸ ", with: "> ").replacingOccurrences(of: L.t("clip.webNote"), with: L.t("clip.aiNote"))
                == (targets.first { $0.name == "ChatGPT" }?.text ?? ""), true)
        let stepFiles = web.steps.dropFirst().map { step -> String in
            if case .image(let u) = step { return u.lastPathComponent }
            return "not an image"
        }
        check("网页版截图在文字之后一张一张贴（给图片数据，不给文件地址）", stepFiles, ["1.jpg", "2.jpg", "3.jpg"])
        guard let webText = targets.first(where: { $0.name == webTextTargetName }) else { print("✗ 没有不贴图的网页版"); return false }
        check("不贴图的网页版：没有路径、不标图N、结尾不说附了截图、没有附件",
              [webText.text.contains("/Users/"), (1...3).contains { webText.text.contains(L.t("clip.imageRef", $0)) },
               webText.text.hasSuffix(L.t("clip.webNoteNoImages")), webText.files.isEmpty && webText.steps.isEmpty], [false, false, true, true])
        check("两种结尾都认得（连着贴时去掉重复的那句）",
              [PasteController.endsWithAINote(webText.text), PasteController.withoutAINote(webText.text).hasSuffix(L.t("clip.webNoteNoImages")),
               PasteController.isKnownNote(L.t("clip.webNoteNoImages"))], [true, false, true])
        check("网页版第一段文字只是占位（文字照常补空格、去重复说明）", { if case .text(let t)? = web.steps.first { return t == web.text }; return false }(), true)
        // Check the focus before each screenshot: paste only into the same field; stop on
        // a different field, a single-line field, a password field, or when unreadable
        let a = AXUIElementCreateApplication(getpid()), b = AXUIElementCreateSystemWide()
        let field = AX.WebImageProbe(focus: a, singleLine: false, images: 0, length: 40)
        check("贴截图前：还是那个输入框 → 贴；换到别的输入框（点了搜索框、切了标签页）→ 停；读不出来 → 停",
              [AX.webStepVerdict(before: field, now: field), AX.webStepVerdict(before: field, now: AX.WebImageProbe(focus: b, singleLine: false, images: 0, length: 0)),
               AX.webStepVerdict(before: field, now: nil), AX.webStepVerdict(before: nil, now: field)], [.paste, .focusMoved, .unreadable, .unreadable])
        check("贴截图前：同一个元素却成了单行输入框、密码框 → 停",
              [AX.webStepVerdict(before: field, now: AX.WebImageProbe(focus: a, singleLine: true, images: 0, length: 0)),
               AX.webStepVerdict(before: field, now: AX.WebImageProbe(focus: a, singleLine: false, secure: true, images: 0, length: 0))], [.singleLine, .secure])
        // Voided midway: new content (a new recording result), a recording started, or the user
        // pressed ⌘V again; the background read that comes back no longer continues pasting or hints
        let c = PasteController()
        var hop = c.webHop()
        check("后台读焦点那一跳：没作废时接着贴", c.alive(hop), true)
        c.voidSequence()
        check("后台读焦点那一跳：放了新内容（voidSequence）后回来，不再接着贴", c.alive(hop), false)
        hop = c.webHop()
        c.cancelWebChecks()
        check("贴完后的核对：开始录音（cancelWebChecks）后不再提示", c.alive(hop), false)
        // Stopping midway must switch the clipboard back to the normal copy (private pasteboard,
        // not the user's): otherwise it stays on a screenshot and the next ⌘V pastes an image
        let pb = NSPasteboard(name: NSPasteboard.Name("sayhere.selftest." + UUID().uuidString))
        defer { pb.releaseGlobally() }
        func fresh() -> PasteController {
            let p = PasteController()
            p.pasteboard = pb
            p.testLoad(agentText: "结果文字", targets: [web])
            return p
        }
        let pngType = NSPasteboard.PasteboardType.png
        var s1 = fresh()
        s1.testEnterImageStep(web, 2)
        check("停在第 2 张截图上：剪贴板里是 PNG", [pb.types?.contains(pngType) ?? false, s1.isCombined, s1.isAutoPasting], [true, false, true])
        s1.stopWebSequence()
        check("中途停下（换了输入框、切走了）：剪贴板换回平常那份、放开自动粘贴",
              [pb.types?.contains(pngType) ?? true, pb.types?.contains(.string) ?? false, s1.isCombined, s1.isAutoPasting], [false, true, true, false])
        check("停下后用户自己按 ⌘V：贴出来的是文字", pb.string(forType: .string)?.isEmpty == false, true)
        s1 = fresh()
        s1.testEnterImageStep(web, 2)
        let dead = s1.webHop()
        s1.cancelWebChecks()   // recording started: the background hop is dead
        var ran = false
        s1.finishHop(dead) { ran = true }
        check("后台那一跳死了（开始录音）：不接着贴，剪贴板换回平常那份、放开自动粘贴",
              [ran, pb.types?.contains(pngType) ?? true, s1.isCombined, s1.isAutoPasting], [false, false, true, false])
        s1 = fresh()
        s1.testEnterImageStep(web, 2)
        let live = s1.webHop()
        s1.finishHop(live) { ran = true }
        check("那一跳还活着：接着贴，剪贴板不动", [ran, pb.types?.contains(pngType) ?? false], [true, true])
        // We rewrote the same content ourselves while the hop was out (pasting into a field
        // with text: the added spaces are removed after 0.8 s): keep pasting screenshots
        s1 = fresh()
        let during = s1.webHop()
        s1.testRewrite()
        ran = false
        s1.finishHop(during) { ran = true }
        check("那一跳出去时我们自己重写了同一份内容（去掉补的空格）：照样接着贴", ran, true)
        // Another app put something on the clipboard: don't continue, and leave it alone
        s1 = fresh()
        s1.testEnterImageStep(web, 2)
        let other = s1.webHop()
        pb.clearContents(); pb.setString("别的 App 复制的", forType: .string)
        ran = false
        s1.finishHop(other) { ran = true }
        check("那一跳出去时别的 App 放了东西：不接着贴、不动它、放开自动粘贴",
              [ran, pb.string(forType: .string) == "别的 App 复制的", s1.isAutoPasting], [false, true, false])
        // New content (a new recording result): don't continue; the clipboard and auto-paste belong to the new one
        s1 = fresh()
        s1.testEnterImageStep(web, 2)
        let old = s1.webHop()
        s1.testLoad(agentText: "新的结果", targets: [web])
        ran = false
        s1.finishHop(old) { ran = true }
        check("那一跳出去时放了新内容：不接着贴，新内容留在剪贴板上", [ran, pb.string(forType: .string) == "新的结果"], [false, true])
        // Whether the screenshots went in
        func probe(_ images: Int?, _ length: Int?, _ focus: AXUIElement? = nil, height: Double? = 40, area: Double? = 120) -> AX.WebImageProbe {
            AX.WebImageProbe(focus: focus ?? a, singleLine: false, images: images, length: length, height: height, areaHeight: area)
        }
        check("附近多出两张图（聊天网页的附件预览、contenteditable 里插的图）：贴进去了", AX.webImagesLanded(before: probe(0, 40), after: probe(2, 40)), true)
        check("textarea 里多了上传标记（GitHub）：贴进去了", AX.webImagesLanded(before: probe(0, 40), after: probe(0, 92)), true)
        check("什么都没变（普通 textarea）：没贴进去", AX.webImagesLanded(before: probe(1, 40), after: probe(1, 40)), false)
        // Images Chrome inserts into contenteditable have alt="": invisible in the Accessibility
        // tree and not counted as text; only the field grows taller (tested 40 → 180)
        check("contenteditable 里插了图（看不到图、字没变，输入框变高）：贴进去了", AX.webImagesLanded(before: probe(0, 16), after: probe(0, 16, height: 180)), true)
        check("输入框没变高、附近这一圈变高（附件预览出现）：贴进去了", AX.webImagesLanded(before: probe(0, 16), after: probe(0, 16, area: 210)), true)
        check("只高了几个点（光标换行、重排）：不算", AX.webImagesLanded(before: probe(0, 16), after: probe(0, 16, height: 44, area: 123)), false)
        // Field already at max height (no longer grows) and the inserted image invisible
        // in the Accessibility tree: the cursor moved past the image (text markers differ)
        let m1 = "marker-1" as CFString, m2 = "marker-2" as CFString
        var p1 = probe(0, 36, height: 95), p2 = probe(0, 36, height: 95)
        p1.caret = m1; p2.caret = m2
        check("输入框到了最高、看不到图：光标挪了 → 贴进去了", AX.webImagesLanded(before: p1, after: p2), true)
        p2.caret = m1
        check("光标没挪、什么都没变（textarea）：没贴进去", AX.webImagesLanded(before: p1, after: p2), false)
        var c1 = probe(0, 36), c2 = probe(0, 36)
        c1.children = 1; c2.children = 3
        check("输入框里多了子元素：贴进去了", AX.webImagesLanded(before: c1, after: c2), true)
        check("读不出来、焦点换了、贴完读不到：说不准，不提示",
              [AX.webImagesLanded(before: probe(nil, 40), after: probe(nil, 40)), AX.webImagesLanded(before: probe(0, 40), after: probe(0, 40, b)),
               AX.webImagesLanded(before: probe(0, 40), after: nil)], [Bool?.none, nil, nil])
        // Given a session folder: print before / after of what's pasted into web pages
        if let sessionDir, let md = try? String(contentsOf: sessionDir.appendingPathComponent("session.md"), encoding: .utf8) {
            let text = md.trimmingCharacters(in: .whitespacesAndNewlines)
            let all = pasteTargets(parse(text), dir: sessionDir)
            let real = all.first { $0.name == webTargetName }, first = all.first { $0.name == webTryTargetName }
            print("\n—— 以前（贴进认不出的网页拿到的是给 Agent 的原文）——\n" + text)
            print("\n—— 现在，第一次在这个网站贴：先贴这段文字（不标图N）——\n" + (first?.text ?? "（纯语音：没有截图，照旧）"))
            print("\n—— 这个网站上次截图贴进去了：先贴这段文字 ——\n" + (real?.text ?? "（纯语音：没有截图，照旧）"))
            if let real { print("\n—— 两种都接着一张一张贴截图（上次没贴进去的网站只贴第一种文字、不贴图）——\n" + real.files.map(\.lastPathComponent).joined(separator: "、")) }
        }
        return ok
    }

    @MainActor static func copyPlain(_ text: String) {
        PasteController.shared.reset()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Human-readable version

    struct Line { var text: String; var image: URL?; var isAction: Bool }

    /// session.md → paragraphs; drops times, screenshot paths and the last line (the note for the agent).
    /// Actions are lines starting with "> ", written above the paragraph they belong to (with
    /// a blank line between), so action-only paragraphs merge into the start of the next one;
    /// actions after the last bit of speech merge into the last paragraph. (In 0.4.7 and earlier actions were
    /// written below; re-copying old records hangs screenshots on the next paragraph, content unaffected)
    /// Also reads the old format: speech followed by (00:03-00:06), actions as "- …" or timed "点击（00:01, …）" (click), paths in backticks
    static func parse(_ text: String) -> [[Line]] {
        let paragraphs: [[Line]] = text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains(Storage.guideReference) && !$0.contains(Storage.agentGuideURL.path) }
            .map { para in
                para.components(separatedBy: "\n").map { raw in
                    var line = raw
                    let quoted = line.hasPrefix("> "), attached = line.hasPrefix("- ")
                    let isAction = quoted || attached || line.range(of: #"[（(]\d\d:\d\d(, |[）)])"#, options: .regularExpression) != nil
                    if quoted || attached { line.removeFirst(2) }
                    var image: URL? = nil
                    // Screenshot path: the last item in the parentheses (no backticks in the new format, paths may contain spaces)
                    if let (r, path) = imagePath(in: line) {
                        image = URL(fileURLWithPath: path)
                        line.removeSubrange(r)
                    }
                    // (00:03-00:06) at the end of speech, and a leading time 00:01 / 00:01-00:03 inside an action's parentheses
                    line = line.replacingOccurrences(of: #" \(\d\d:\d\d-\d\d:\d\d\)$"#, with: "", options: .regularExpression)
                    line = line.replacingOccurrences(of: #"([（(])\d\d:\d\d(-\d\d:\d\d)?(, )?"#, with: "$1", options: .regularExpression)
                    line = line.replacingOccurrences(of: #"\s?(（）|\(\))"#, with: "", options: .regularExpression)
                    // Action lines start with "> " as in session.md (they only appear in the AI version; if
                    // the input box turns them into quotes, all the better, they stay apart from the speech).
                    // Not "•": dictated lists come out of clean-up starting with "•" and would get mixed up
                    return Line(text: isAction ? "> " + line : line, image: image, isAction: isAction)
                }
            }
        var out: [[Line]] = []
        var pending: [Line] = []   // actions not yet followed by speech
        for p in paragraphs {
            if p.allSatisfy(\.isAction) { pending += p; continue }
            out.append(pending + p)
            pending = []
        }
        if !pending.isEmpty {
            if out.isEmpty { out.append(pending) } else { out[out.count - 1] += pending }
        }
        return out
    }

    /// The screenshot path in an action line: the last item in the parentheses, ", 截图 `/…/1.jpg`)" (0.7.1 and earlier had no "截图" (screenshot): ", `/…/1.jpg`)",
    /// even older ones no backticks: ", /…/1.jpg)"). Searches back from the last ".jpg)" for the
    /// separator: selected text and URLs contain "/" too, so counting from the first "/" won't do.
    /// Returns the range to remove from the line (including the preceding ", " and backtick) and the path
    static func imagePath(in line: String) -> (Range<String.Index>, String)? {
        guard let jpg = line.range(of: ".jpg", options: .backwards) else { return nil }
        var end = jpg.upperBound
        if line[end...].hasPrefix("`") { end = line.index(after: end) }
        guard line[end...].hasPrefix(")") || line[end...].hasPrefix("）") else { return nil }
        let head = line[..<jpg.lowerBound]
        // Separator before the path: removed together with ", " and the backtick; when the path directly follows the parenthesis, only the path is removed
        let seps: [(String, Int)] = [(", `/", 3), (", /", 2), ("`/", 1), ("(/", 1), ("（/", 1)]
        var best: (start: String.Index, slash: String.Index)?
        for (sep, slashOffset) in seps {
            guard let r = head.range(of: sep, options: .backwards) else { continue }
            let slash = line.index(r.lowerBound, offsetBy: slashOffset)
            let start = sep.hasPrefix("(") || sep.hasPrefix("（") ? slash : r.lowerBound
            if best == nil || slash > best!.slash { best = (start, slash) }
        }
        guard var b = best else { return nil }
        // Since 0.7.2 the path is preceded by "截图：" (screenshot:, in each language, act.shot;
        // test builds before that wrote "截图 " without the colon): ", 截图：`/…/1.jpg`" —
        // remove it together with ", 截图：". The label has no commas, parentheses, backticks or
        // slashes and is at most 30 characters (looking between the last ", " and the backtick)
        if line[b.start...].hasPrefix("`"), let comma = line[..<b.start].range(of: ", ", options: .backwards),
           case let label = line[comma.upperBound..<b.start], (2...31).contains(label.count),
           !label.contains(where: { ",()（）`/".contains($0) }) {
            b.start = comma.lowerBound
        }
        return (b.start..<end, String(line[b.slash..<jpg.upperBound]))
    }

    /// Labels every action with a screenshot with its image number: `• 点击（Safari）` → `• 点击（Safari，图1）`
    /// marker: what action lines start with (the AI version uses "> " as in session.md; unrecognized web pages use webActionMarker)
    static func numberedText(_ blocks: [[Line]], marker: String = "> ") -> String {
        var n = 0
        return blocks.map { block in
            block.map { l -> String in
                let text = marked(l, marker)
                guard l.image != nil else { return text }
                n += 1
                if let last = text.last, last == "）" { return String(text.dropLast()) + L.t("clip.inlineImage", n) + "）" }
                if text.last == ")" { return String(text.dropLast()) + ", " + L.t("clip.imageRef", n) + ")" }   // half-width comma inside half-width parentheses
                return text + L.t("clip.refs", L.t("clip.imageRef", n))
            }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// Human-readable text when nothing was said (just pointed at a few places): one action per line, with "(image N)" after it as readableText does —
    /// no "> ", no app name in parentheses (parse already removed times and paths): `指向 text「标题」（图1）`
    static func actionsText(_ blocks: [[Line]]) -> String {
        var n = 0
        return blocks.flatMap { $0 }.filter(\.isAction).map { l -> String in
            var t = l.text.hasPrefix("> ") ? String(l.text.dropFirst(2)) : l.text
            t = t.replacingOccurrences(of: #"\s*[（(][^（()）]*[）)]$"#, with: "", options: .regularExpression)
            guard l.image != nil else { return t }
            n += 1
            var tag = L.t("clip.refs", L.t("clip.imageRef", n))
            if let last = t.last, "。！？；：，）」』”".contains(last), tag.hasPrefix(" ") { tag.removeFirst() }
            return t + tag
        }.joined(separator: "\n")
    }

    /// How action lines start in unrecognized web pages (see pasteTargets)
    static let webActionMarker = "▸ "

    /// This line's text, with the leading "> " of action lines replaced by marker
    static func marked(_ l: Line, _ marker: String) -> String {
        guard l.isAction, marker != "> ", l.text.hasPrefix("> ") else { return l.text }
        return marker + l.text.dropFirst(2)
    }

    /// The human-readable version: speech only, with the matching screenshots after the sentence's punctuation, e.g. `这里的报错提示不对。（图1、图2）`
    /// No action descriptions like "Click" or "Pointing at": people get it at a glance from
    /// the screenshots. Screenshots taken while not speaking go on their own line `（图3、图4）`.
    static func readableText(_ blocks: [[Line]]) -> String {
        var n = 0
        var paragraphs: [String] = []
        var loose: [String] = []   // several consecutive "actions while not speaking" merge into one line
        func flushLoose() {
            if !loose.isEmpty {
                paragraphs.append(L.t("clip.refs", loose.joined(separator: L.t("clip.listSep"))).trimmingCharacters(in: .whitespaces))
                loose = []
            }
        }
        for block in blocks {
            let refs = block.filter { $0.isAction && $0.image != nil }.map { _ -> String in n += 1; return L.t("clip.imageRef", n) }
            let speech = block.filter { !$0.isAction }.map(\.text).joined(separator: "\n")   // multiple lines are a list
            guard !speech.isEmpty else { loose += refs; continue }
            flushLoose()
            guard !refs.isEmpty else { paragraphs.append(speech); continue }
            // After the sentence-final punctuation: ……点了提交。（图1、图2）. No space after full-width
            // punctuation (Chinese speech with an English UI: "提交。 (image 1)" → "提交。(image 1)")
            var tag = L.t("clip.refs", refs.joined(separator: L.t("clip.listSep")))
            if let last = speech.last, "。！？；：，）」』”".contains(last), tag.hasPrefix(" ") { tag.removeFirst() }
            paragraphs.append(speech + tag)
        }
        flushLoose()
        return paragraphs.joined(separator: "\n\n")
    }

    // MARK: - Lark input box format

    static func larkFragment(_ blocks: [[Line]], dir: URL) async -> Data? {
        var ops: [[String: Any]] = []
        func text(_ s: String) { ops.append(["insert": s, "attributes": [String: Any]()]) }
        for (bi, block) in blocks.enumerated() {
            if bi > 0 { text("\n") }
            for l in block {
                if !l.isAction { text(l.text + "\n") }   // no action descriptions, screenshots go in as images
                if let url = l.image, let size = pixelSize(url) {
                    let k = uid()
                    let image: [String: Any] = ["src": url.path, "zoneId": "0", "key": k, "imageState": "INITIAL",
                                                "width": size.width, "height": size.height]
                    ops.append(["insert": "*", "attributes": ["uuid": k, "image": json(image), "entityType": "image"]])
                    text("\n")
                }
            }
        }
        // Attach the full screen recording at the end (only when turned on in Settings; Lark allows at most one video per message)
        let video = Storage.videoURL(in: dir)
        if attachVideo, FileManager.default.fileExists(atPath: video.path),
           let seconds = try? await AVURLAsset(url: video).load(.duration).seconds, seconds > 0,
           let cover = await coverImage(video: video, dir: dir) {
            let k = uid()
            let bytes = (try? FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int) ?? 0
            let media: [String: Any] = ["path": video.path, "keyframePath": cover.path, "duration": Int(seconds * 1000),
                                        "mediaKey": k, "imageKey": uid(), "mediaStatus": "INITIAL",
                                        "name": video.lastPathComponent, "size": bytes, "type": "video/mp4", "zoneId": "0"]
            text("\n")
            ops.append(["insert": "*", "attributes": ["uuid": k, "media": json(media), "entityType": "media"]])
            text("\n")
        }
        let fragment = json(["deltas": ["0": ["ops": ops, "zoneId": "0", "zoneType": "Z"]], "editorUniqueId": uid()])
        return chromiumCustomData([("application/x-editor-kit-business-key", "IM_CHAT"),
                                   ("application/x-editor-kit-fragment", fragment)])
    }

    /// Recording cover (a frame from the middle of the video), saved as cover.jpg
    static func coverImage(video: URL, dir: URL) async -> URL? {
        let url = dir.appendingPathComponent("cover.jpg")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let asset = AVURLAsset(url: video)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        let mid = ((try? await asset.load(.duration).seconds) ?? 0) / 2
        guard let img = try? await gen.image(at: CMTime(seconds: mid, preferredTimescale: 600)).image else { return nil }
        PostProcessor.writeJPEG(img, to: url)
        return url
    }

    /// The format Chromium uses for web custom data on the macOS clipboard (Pickle):
    /// uint32 payload length; payload = uint32 entry count + (string16 type, string16 content) pairs, string16 = uint32 length + UTF-16LE, 4-byte aligned
    static func chromiumCustomData(_ entries: [(String, String)]) -> Data {
        var payload = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; payload.append(Data(bytes: &x, count: 4)) }
        func s16(_ s: String) {
            let units = Array(s.utf16)
            u32(units.count)
            for u in units { var x = u.littleEndian; payload.append(Data(bytes: &x, count: 2)) }
            while payload.count % 4 != 0 { payload.append(0) }
        }
        u32(entries.count)
        for (k, v) in entries { s16(k); s16(v) }
        var size = UInt32(payload.count).littleEndian
        return Data(bytes: &size, count: 4) + payload
    }

    private static func pixelSize(_ url: URL) -> (width: Int, height: Int)? {
        guard let rep = NSImage(contentsOf: url)?.representations.first, rep.pixelsWide > 0 else { return nil }
        return (rep.pixelsWide, rep.pixelsHigh)
    }

    private static func uid() -> String {
        String((0..<10).map { _ in "abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789".randomElement()! })
    }

    private static func json(_ o: Any) -> String {
        String(data: (try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes])) ?? Data(), encoding: .utf8) ?? "{}"
    }
}

/// A paste target that needs "two ⌘Vs": one paste takes only text or files, so text first, then the attachments.
struct PasteTarget {
    var name: String
    var bundleIDs: Set<String>
    var text: String
    var files: [URL]
    /// Sequential paste (Notion): text, image file, text, image file… one piece per ⌘V, interleaving text and images. The first piece is always text
    var steps: [PasteStep] = []
    /// Domains of the web version (recognized by the current page while a browser is
    /// frontmost, subdomains count too); Clipboard.ideChatKey means an editor's AI chat box
    var hosts: [String] = []
}

enum PasteStep {
    case text(String)
    case files([URL])
    /// One image, given as image data (PNG / TIFF), not a file URL (unrecognized web pages, see Clipboard.webTargetName)
    case image(URL)
}

/// Provides clipboard content according to "who is pasting"; the two-step paste for chat apps and ChatGPT also happens here.
/// - Content is "provided at paste time": when read, it looks at the frontmost app. 微信 and similar apps and unrecognized native apps get the rich version,
///   Slack / ChatGPT their own text, and terminals, editors, agent apps (the Claude desktop app)
///   and browsers with no readable URL get the full agent version (see Clipboard.wantsRich).
///   The system caches what was provided, so switching to an app that needs different content writes a fresh copy.
/// - Which formats (types) exist, though, must be fixed when writing to the clipboard:
///   when a rich-text app comes to the front the copy is swapped for one with HTML / RTFD,
///   and swapped back when it leaves.
/// - Slack and similar apps read the clipboard as soon as they come to the front, so "was read" can't tell whether a paste really happened;
///   hence it watches for the ⌘V keystroke (needs Accessibility permission; only checks whether it's ⌘V, records no keys):
///   after one ⌘V pastes the text in these apps, the rest (screenshots, recording; for Notion the
///   remaining text and image pieces) is pasted automatically, then the clipboard is restored.
final class PasteController: NSObject, NSPasteboardItemDataProvider {
    static let shared = PasteController()
    /// The pasteboard used: normally the system one; self-checks use their own (leaving the user's clipboard alone)
    var pasteboard: NSPasteboard = .general
    static let customDataType = NSPasteboard.PasteboardType("org.chromium.web-custom-data")

    private var agentText = ""
    private var larkData: Data?
    private var targets: [PasteTarget] = []
    private var rich: Clipboard.Rich?
    private var richCache: [NSPasteboard.PasteboardType: Data] = [:]
    private var writtenRich = false          // whether the clipboard currently holds the rich version
    private var activationObserver: Any?
    private var providedKey: String?          // which kind of app the content already provided (and cached by the system) was for
    private enum Mode: Equatable { case none, combined, files(String), step(String, Int) }
    private var mode = Mode.none
    private var changeCount = 0
    private var keyMonitor: Any?
    private var restoreWork: DispatchWorkItem?
    private var autoPasting = false   // auto-pasting for the user: the key monitor sees our own ⌘V, ignore it
    private var affix = ("", "")       // blank lines / spaces added around the text when auto-pasting into a field that has text (this time only)
    private var dropFooter = false     // auto-paste: the field already has the how-to-read note (from an earlier paste), so leave out the closing line this time (this time only)
    private var oneLine = false        // auto-paste into a single-line field: drop the blank lines between paragraphs, join into one line (this time only, see AX.focusedSingleLine)
    private var readAt: CFAbsoluteTime = 0          // when the clipboard content was last read (content provided at paste time was requested)
    /// When a blind paste (can't tell whether the cursor is in a field, presses ⌘V anyway)
    /// wrote a fresh copy (PasteCheck watches for reads from then on), see pasteNow
    private(set) var blindWrittenAt: CFAbsoluteTime = 0
    private var writtenAt: CFAbsoluteTime = 0       // when the current clipboard copy was written
    private var transientContent = false            // this content was already rewritten as "transient" (later rewrites of the same content keep the marker; cleared when new content is set)
    /// When the clipboard content was last read (PasteCheck: read after ⌘V = the other app pasted)
    var lastReadAt: CFAbsoluteTime { readAt }
    /// The last "genuine read": only reads of the copy with the transient marker
    /// (written before ⌘V, see prepareForPaste; each piece of a sequential paste) count.
    /// Ordinary content without the marker is read by the system (Universal Clipboard) a dozen or so
    /// ms after it's written (tested 2026-11-30: 14 ms; content with the transient marker isn't read),
    /// and when the app is stalled that read can arrive after ⌘V, indistinguishable by time, so reads of the
    /// unmarked copy never count. The post-paste check and waiting for a read to continue pasting both use this
    private(set) var genuineReadAt: CFAbsoluteTime = 0
    /// The copy written last (late reads of the previous copy don't count, see noteRead)
    private var combinedItem: NSPasteboardItem?

    /// The situation at the moment auto-paste pressed ⌘V (for the post-paste check, see PasteCheck)
    struct PasteAttempt {
        var at: CFAbsoluteTime
        var pid: pid_t
        /// The focused field read before ⌘V and its full text at that time (verbatim). nil when not
        /// read (sequential paste, terminal, blind paste) or unreadable: the check can't compare
        var element: AXUIElement?
        var value: String?
        /// When ⌘V is pressed the keyboard may not be on this app: the topmost normal window or
        /// the focused field belongs to another app (another dictation app's floating window).
        /// Then a clipboard read doesn't show it was pasted into this app (that window may have read it), so the check ignores the read (see PasteCheck)
        var elsewhere = false
    }
    /// The last auto-paste (recorded when autoPaste presses ⌘V; cleared once the post-paste check takes it, so the field's text isn't kept in memory)
    private(set) var lastAttempt: PasteAttempt?
    func takeAttempt() -> PasteAttempt? { defer { lastAttempt = nil }; return lastAttempt }
    /// When the last auto-paste pressed ⌘V (still there after lastAttempt is taken by the check)
    private(set) var lastPasteAt: CFAbsoluteTime = .infinity
    /// The last ⌘V pasted the agent version (the session.md text, with action lines like "> Pointing at … (… screenshot: path)"; see ActionLineTip)
    private(set) var lastPastedAgentVersion = false
    /// Which formats were genuinely read after ⌘V (string / html / rtfd / lark, in order,
    /// at most 8): recorded in diagnostics (paste_read_types), so later it shows what the
    /// other app read when "blind paste said pasted but it wasn't" (微信: whether a ⌘V with focus on the chat history reads at all, and which format)
    private(set) var readTypesSincePaste: [String] = []
    static func readTypeName(_ t: NSPasteboard.PasteboardType) -> String {
        switch t {
        case .string: return "string"
        case .html: return "html"
        case .rtfd: return "rtfd"
        case customDataType: return "lark"
        default: return "other"
        }
    }

    /// After a blind paste (whether it landed is known only from whether the clipboard was read,
    /// FocusDecision.verifiesByRead) pressed ⌘V: wait for the other app to really read, at most timeout seconds.
    /// Read → true (the pill says "Pasted into …" right away); not read → false (says "Copied" first,
    /// the post-paste check decides later, see AppDelegate and onLanded in PasteCheck.verify).
    /// Tested: 微信 reads 12–123 ms after ⌘V (local diagnostics, 0.7.0), so successful pastes almost always make it in time and don't need "Copied" first
    @MainActor
    func waitForPasteRead(timeout: Double) async -> Bool {
        let since = lastPasteAt, until = CFAbsoluteTimeGetCurrent() + timeout
        while genuineReadAt < since {
            guard CFAbsoluteTimeGetCurrent() < until else { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return since.isFinite
    }
    /// The clipboard is no longer the copy we wrote last (another program put new content there)
    var replacedByOthers: Bool { pasteboard.changeCount != changeCount }
    private var waitingRead: (() -> Void)?          // auto-continue: what to do once this piece has been read
    private var readWaitID = 0                       // +1 per wait; voiding a pending continuation also adds one (see voidSequence)
    private(set) var blindPending = false                 // a blind paste's continuation is still waiting for a read (late reads included): switching apps now voids it
    private var fileForItem: [ObjectIdentifier: URL] = [:]   // image pieces of a sequential paste: the file behind each pasteboard item
    /// The "transient" marker from the nspasteboard.org convention: the middle pieces of a sequential paste are
    /// replaced right away, so clipboard history tools (Raycast, Maccy, Paste, etc.) neither record nor read them
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    /// The current page's domain while a browser is frontmost, Clipboard.ideChatKey while a VS Code-family editor has focus in its AI chat box, nil otherwise.
    /// Reading it means asking the other app across processes, so it's read on a background timer and on app
    /// switches; at paste time (while the other app waits for our content) only this cached value is used
    private var focusKey: String?
    /// Which app focusKey was read for (recorded only when the read gave a result; cleared on new content and app
    /// switches). ChatGPT uses it right before pasting, so when it's ready nothing is read on the main thread
    private var focusKeyPID: pid_t?
    /// The last ChatGPT mode read (which app, Work or not, when): reused when this read fails (element limit reached, tree not built yet),
    /// but only if read after this content went on the clipboard and within 1 minute (see knownChatGPTKey)
    private var chatGPTKnown: (pid: pid_t, work: Bool, at: Date)?
    private var focusReadingPID: pid_t?      // which app is being read in the background (main thread only): don't queue another while the last read hasn't finished
    private var focusRereadPending = false   // the app changed during the read: read again for the current frontmost app afterwards
    private var focusTimer: Timer?
    /// Unrecognized web pages: the focus read before pasting screenshots (compared before each one and after, see autoStep, verifyWebImages)
    private var webProbe: AX.WebImageProbe?
    /// Post-paste check: incremented on new content, a recording start, or voiding; checks still running no longer show hints
    private var webVerifyID = 0
    /// Content generation: incremented only when new content is set (set). changeCount also
    /// changes when we rewrite the same content (removing the added spaces 0.8 s after pasting,
    /// swapping copies on app switches), so it can't tell whether the content is new
    private var contentGen = 0
    /// The browser's focus is in a single-line field (read in the background together with focusKey): unrecognized web pages get webTextTargetName (no images)
    private var focusSingleLine = false
    /// PNG of the screenshot being pasted (converted in the background beforehand and handed over when read; dropped when stopped or done)
    private var stepImage: Data?
    /// The focus at the moment ⌘V was pressed (unrecognized web pages: screenshots go into this field, see continueSequence)
    private var webFocusAtPaste: AXUIElement?
    /// Which site the screenshots are being pasted into (the check's result is remembered under it, see WebImageMemory) and when pasting started
    private var webHost: String?
    private var webSequenceAt: CFAbsoluteTime = 0
    /// The user's last own keyboard / mouse input (other than the ⌘V keystroke and left mouse
    /// down; noted along the way by the global ⌘V monitor, time only, not which key or where):
    /// if the user types, presses ⌘Return or clicks the field after the screenshots are pasted, length and cursor change
    /// too, so it's unclear whether the screenshots went in and "images paste" isn't recorded (see verifyWebImages).
    /// Our own keystrokes (tagged AX.syntheticTag) don't count; once keys are no longer watched (reset) the user counts as having acted
    private var userInputAt: CFAbsoluteTime = 0
    private var mouseMonitor: Any?
    /// The field the last screenshots were pasted into: when pasting into the same field again,
    /// don't backspace over the note before the cursor. Images Chrome inserts into contenteditable
    /// are invisible to Accessibility and don't count as text, so the note is really
    /// followed by screenshots and backspace would delete a screenshot first (see autoPaste)
    private var lastImageField: AXUIElement?
    /// The "screenshots not pasted" hint for single-line fields was already shown for this content (once per ⌘V is too noisy)
    private var webTextHinted = false
    /// PNG conversion (screenshots are large, a few hundred ms): not on the main thread
    private let imageQueue = DispatchQueue(label: "sayhere.pasteimage", qos: .userInitiated)
    /// Tag of the "screenshots weren't pasted" notice (only one at a time)
    static let webImagesNoticeTag = 0x9A58
    private var setAt = Date()
    private let focusQueue = DispatchQueue(label: "sayhere.pastefocus")

    func set(agentText: String, larkData: Data?, targets: [PasteTarget], rich: Clipboard.Rich? = nil) {
        contentGen += 1   // new content (a new recording result, or pasting the previous result)
        voidSequence()   // void the previous content's pending continuation: otherwise reading the new content would paste the previous screenshots
        self.agentText = agentText
        self.larkData = larkData
        self.targets = targets
        self.rich = rich
        richCache = [:]
        stepImage = nil
        webTextHinted = false
        if targets.contains(where: { Clipboard.pastesWebImages($0.name) }) {
            WebImageMemory.preload()          // no file reads at paste time (while the other app waits for content)
            PasteDomains.refreshIfStale()     // the crowd-sourced list: refreshed in the background when older than a day
        }
        focusKeyPID = nil   // what was read before may be long stale (mode switched): read again this time
        focusOwnerOverride = nil
        writeCombined(transient: false)
        // On a switch to another app: if whether it wants the rich version changed, swap the copy
        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                // A blind paste still waiting for a read: switching away voids it (even if the user has switched back since). On switching back,
                // the app reading the clipboard doesn't mean it pasted; screenshots would go in, maybe into another conversation
                if self.blindPending { self.voidSequence() }
                guard self.mode == .combined, pasteboard.changeCount == self.changeCount else { return }
                // App changed: the page / focus read before is void, read again right away
                self.focusKey = nil
                self.focusOwnerOverride = nil
                self.focusSingleLine = false
                self.focusKeyPID = nil
                self.rewriteIfNeeded()
                self.refreshFocusKey()
            }
        }
        // While a browser or editor is frontmost, check the current page / focus every second
        // (switching tabs or clicking into the AI chat box doesn't trigger an app-switch notification)
        focusTimer?.invalidate()
        focusTimer = nil
        // Read every second only within 1 minute after a recording (when a paste is most likely); after that, only once on switching to a browser / editor / ChatGPT.
        // It reads local UI (the Accessibility API), no network, no cost; reading on a timer
        // all the time would keep browsers' and editors' Accessibility trees on, using more CPU
        setAt = Date()
        if !targets.isEmpty {
            focusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let self else { return }
                guard self.ownsClipboard, Date().timeIntervalSince(self.setAt) < 60 else {
                    self.focusTimer?.invalidate(); self.focusTimer = nil; return
                }
                self.refreshFocusKey()
            }
            refreshFocusKey()
        }
        if targets.contains(where: { !$0.files.isEmpty }) {
            if AX.isTrusted, keyMonitor == nil {
                keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.handleKey(e) }
            }
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in self?.userInputAt = CFAbsoluteTimeGetCurrent() }
            }
        } else {
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }   // voice only: no need to watch ⌘V
            if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        }
    }

    /// The clipboard still holds our copy (not replaced by other content)
    var ownsClipboard: Bool { mode != .none && pasteboard.changeCount == changeCount }

    func reset() {
        restoreWork?.cancel(); restoreWork = nil
        focusTimer?.invalidate(); focusTimer = nil
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        userInputAt = CFAbsoluteTimeGetCurrent()   // no longer watching keys: checks still running won't record "images paste"
        mode = .none
    }

    private func target(for bundleID: String?) -> PasteTarget? {
        guard let bundleID, let t = targets.first(where: { matches($0, bundleID) }) else { return nil }
        // The ChatGPT desktop app's Work / Codex mode is a local agent that can read local files: give it the path version like Claude Code, no two-step paste.
        // The mode is read on the background timer (focusKey); it can't be read here: at paste time
        // ChatGPT is waiting for our clipboard content, and asking its UI would hang and time out.
        // That used to time out and fall back to Chat mode (tested: in the new ChatGPT's Work mode, the Chat version got pasted)
        if Clipboard.chatGPTApps.contains(bundleID), focusKey == Clipboard.chatGPTWorkKey { return nil }
        return t
    }

    /// Whether this app is this paste target: by bundle ID; browsers by the current page's
    /// domain (subdomains count too), editors by whether focus is in the AI chat box
    private func matches(_ t: PasteTarget, _ bundleID: String) -> Bool { Self.matches(t, bundleID, focusKey: focusKey, singleLine: focusSingleLine) }

    /// Same as above (for self-checks). Unrecognized web pages (Clipboard.webTargetName / webTryTargetName /
    /// webTextTargetName): a browser with a readable URL that isn't an online doc or a local / LAN address;
    /// focus in a single-line field, or the site's screenshots didn't go in last time →
    /// webTextTargetName (no images); went in last time → webTargetName ("image N" labels);
    /// never tried → webTryTargetName (no "image N", screenshots still pasted, result recorded).
    /// imagesOK: whether this site takes images (WebImageMemory.lookup, faked in self-checks).
    /// No readable URL keeps the version with paths (can't tell which page). These come last, only when
    /// no known site above matched (picking and checking targets both use target(for:), see isFront)
    static func matches(_ t: PasteTarget, _ bundleID: String, focusKey: String?, singleLine: Bool = false,
                        imagesOK: (String) -> Bool? = PasteController.knownImages) -> Bool {
        if Clipboard.isWebTarget(t.name) {
            guard Clipboard.browsers.contains(bundleID), let key = focusKey, key != Clipboard.docKey, !Clipboard.isLocalHost(key) else { return false }
            let ok = singleLine ? false : imagesOK(key)
            switch t.name {
            case Clipboard.webTextTargetName: return ok == false
            case Clipboard.webTryTargetName: return ok == nil
            default: return ok == true
            }
        }
        if t.bundleIDs.contains(bundleID) { return true }
        guard !t.hosts.isEmpty, Clipboard.browsers.contains(bundleID) || Clipboard.ideApps.contains(bundleID), let key = focusKey else { return false }
        return t.hosts.contains { key == $0 || key.hasSuffix("." + $0) }
    }

    /// The target app is still frontmost (if the user switched away midway, stop so nothing
    /// gets pasted into another app). For the web version it must also be the same site
    private func isFront(_ t: PasteTarget) -> Bool {
        // Check against "which target the frontmost app would get now": the unrecognized-web-page entry
        // also matches known sites (chatgpt.com), and checking only matches would keep pasting there
        guard let b = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, let now = target(for: b)?.name else { return false }
        // While pasting into an unrecognized page it was recorded that images paste (the
        // first-try target became the "image N" one): still the same site, keep pasting
        return now == t.name || (Clipboard.pastesWebImages(now) && Clipboard.pastesWebImages(t.name))
    }

    /// Reads the frontmost browser's current domain / editor's focus location / ChatGPT's
    /// mode in the background, and swaps the clipboard content if needed when it changed.
    /// If the last read hasn't finished (slow app), don't queue another: a timer read is skipped; after an app switch, read again once the current read finishes
    private func refreshFocusKey() {
        guard let app = NSWorkspace.shared.frontmostApplication, let b = app.bundleIdentifier, Clipboard.readsFocus(b) else {
            focusKey = nil; focusKeyPID = nil; return
        }
        let pid = app.processIdentifier
        if let reading = focusReadingPID {
            if reading != pid { focusRereadPending = true }
            return
        }
        // Web and Electron UIs need the Accessibility tree turned on to be readable (as during recording; it stays on for a while before being turned back off).
        // Native UIs (the old ChatGPT Classic) don't need it: not hard-coded by bundle ID, enableWebAccessibility
        // can tell by itself (apps that ignore the switch or aren't Chromium-based are left alone).
        // Only AXManualAccessibility is used (see WebAXSession); the new ChatGPT ignores it, and its mode
        // can only be read from its UI: when switching to it right after a recording (within 1 minute,
        // when a paste is most likely) it's the paste target, so AXEnhancedUserInterface may be used (turned off once it's
        // no longer frontmost, or after about 1 minute). Voice only pastes the same in both modes, no need to turn it on
        let eui = Clipboard.chatGPTApps.contains(b) && !targets.isEmpty && Date().timeIntervalSince(setAt) < 60
        WebAXSession.shared.enable(pid, allowEUI: eui)
        WebAXSession.shared.restoreLater(eui: eui)
        focusReadingPID = pid
        focusQueue.async { [weak self] in
            let r = Self.readFocusKey(bundleID: b, pid: pid)
            DispatchQueue.main.async {
                guard let self else { return }
                self.focusReadingPID = nil
                defer {
                    if self.focusRereadPending { self.focusRereadPending = false; self.refreshFocusKey() }
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                var key = r.key
                if Clipboard.chatGPTApps.contains(b) {
                    if r.known {
                        self.chatGPTKnown = (pid, key == Clipboard.chatGPTWorkKey, Date())
                    } else {
                        // ChatGPT's mode couldn't be read this time (limit reached, focus not in the input box): reuse the one just read, or Chat if none
                        key = self.knownChatGPTKey(pid: pid)
                    }
                }
                if r.known { self.focusKeyPID = pid }
                guard key != self.focusKey || r.singleLine != self.focusSingleLine else { return }
                self.focusKey = key
                self.focusSingleLine = r.singleLine
                self.rewriteIfNeeded()
            }
        }
    }

    /// What's reused when ChatGPT's mode can't be read this time: a Work read from the same app, after this content went on the clipboard, within 1 minute;
    /// older ones (Work read hours ago, the mode has long since changed) don't count, so Chat (nil)
    private func knownChatGPTKey(pid: pid_t) -> String? {
        guard let k = chatGPTKnown, k.pid == pid, k.work, k.at >= setAt, Date().timeIntervalSince(k.at) < 60 else { return nil }
        return Clipboard.chatGPTWorkKey
    }

    /// Cross-process read: only on a background queue or before pressing ⌘V. known: the read
    /// produced a result (when ChatGPT's mode can't be read, key is nil and known false).
    /// singleLine: the browser's focus is in a single-line field (unrecognized web pages get no images, see Clipboard.webTextTargetName)
    private static func readFocusKey(bundleID: String, pid: pid_t) -> (key: String?, known: Bool, singleLine: Bool) {
        if Clipboard.chatGPTApps.contains(bundleID) {
            let work = AX.isChatGPTWorkMode(pid: pid)
            return (work == true ? Clipboard.chatGPTWorkKey : nil, work != nil, false)
        }
        if Clipboard.browsers.contains(bundleID) {
            guard let url = AX.focusedWebURL(), let host = url.host?.lowercased() else { return (nil, false, false) }
            return (Clipboard.isDocEditor(host: host, path: url.path) ? Clipboard.docKey : host, true, AX.focusedSingleLine())
        }
        if Clipboard.ideApps.contains(bundleID) { return (AX.ideFocus() == .chat ? Clipboard.ideChatKey : nil, true, false) }
        // 飞书: the chat box is a local page in the app (file://…/messenger-chat/…), cloud docs are https pages
        if Clipboard.larkApps.contains(bundleID) { return (AX.focusedWebURL()?.scheme == "https" ? Clipboard.docKey : nil, true, false) }
        return (nil, true, false)
    }

    /// The clipboard copy no longer suits the current frontmost app (formats must change,
    /// or it was read and the system cached another version): swap in a fresh one
    private func rewriteIfNeeded() {
        guard mode == .combined, pasteboard.changeCount == changeCount else { return }
        if wantsRich != writtenRich || (providedKey != nil && providedKey != contentKey()) { writeCombined() }
    }

    /// The name in the pill's "Pasted into …": the paste target if recognized (web Claude, Slack…), else the frontmost app
    func pasteTargetName() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        guard let t = target(for: app.bundleIdentifier), !Clipboard.isWebTarget(t.name) else { return app.localizedName }
        return t.name
    }

    /// For stats: which kind of content the frontmost app gets (agent / rich / rich_default / chat / notion / ai / web…), no app names.
    /// rich_default: the rich version unrecognized native apps get by default (to see whether the new default is used much and whether it lands)
    func contentKind() -> String {
        // Pasted into a notification banner's reply box (content picked for Notification Center, see focusOwnerOverride): its own kind, not rich
        if focusOwnerOverride != nil || notificationPasteGen == contentGen { return "notification" }
        if wantsRich {
            let b = frontBundleID
            return Clipboard.richApps.contains(b) || focusKey == Clipboard.docKey ? "rich" : "rich_default"
        }
        guard let t = target(for: frontBundleID) else { return "agent" }
        if t.name == Clipboard.webTargetName { return "web" }
        if t.name == Clipboard.webTryTargetName { return "web_try" }
        if t.name == Clipboard.webTextTargetName { return "web_text" }
        if Clipboard.aiApps.contains(where: { $0.name == t.name }) { return "ai" }
        return Clipboard.sequenceApps.contains(t.name) ? "notion" : "chat"
    }

    /// Which kind of content the frontmost app should get: rich / a two-step target's text / the full agent version
    private func contentKey() -> String {
        if wantsRich { return "rich" }
        return target(for: frontBundleID).map { "target:" + $0.name } ?? "agent"
    }

    /// Bundle ID of the frontmost app (self-checks swap in a fixed testFrontBundleID, so results don't depend on what's frontmost while they run)
    var testFrontBundleID: String?
    /// While focus is in a notification banner's reply box: Notification Center's bundle ID (set in
    /// autoPaste; cleared 0.8 s after pasting, on new content and app switches); content is picked for it.
    /// Cleared after pasting: if the user then goes back to the original app and presses ⌘V, they still get what that app should get (not just plain text)
    private var focusOwnerOverride: String?
    /// This content (contentGen) was pasted into a notification's reply box: stats record notification (recognized even after focusOwnerOverride is cleared)
    private var notificationPasteGen: Int?
    private var frontBundleID: String { focusOwnerOverride ?? testFrontBundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "" }

    /// The frontmost app gets the rich version: 微信 and similar, online docs, and unrecognized native apps (see Clipboard.wantsRich)
    private var wantsRich: Bool {
        let b = frontBundleID
        return Clipboard.wantsRich(bundleID: b, hasRich: rich != nil, target: target(for: b)?.name, focusKey: focusKey)
    }

    /// Normal state: plain text (provided at paste time, content per paste target) + Lark
    /// text-and-image data; while a rich-text app is frontmost, HTML + RTFD + plain text.
    /// transient: carries the "transient" marker (true when a blind paste rewrites the copy
    /// before ⌘V, see pasteNow). Later rewrites of the same content (removing the added spaces,
    /// restoring after a two-step paste, swapping copies on app switches) keep it: without it clipboard
    /// tools would read again and mask the blind paste's check. Cleared when set() puts new content
    private func writeCombined(transient: Bool? = nil) {
        if let transient { transientContent = transient }
        stepImage = nil
        restoreWork?.cancel(); restoreWork = nil
        let item = NSPasteboardItem()
        writtenRich = wantsRich
        providedKey = nil
        if writtenRich {
            // A notification banner's reply box: plain text only (the speech-only copy).
            // A reply can only send text; images in HTML / RTFD wouldn't be sent even if pasted
            item.setDataProvider(self, forTypes: BlindPaste.isNotificationUI(bundleID: frontBundleID) ? [.string] : [.html, .rtfd, .string])
        } else {
            // Lark's text-and-image format is also provided only when read: the 飞书 chat box reads
            // only this one, so a read is how we know it pasted (the blind paste's check needs this)
            item.setDataProvider(self, forTypes: larkData == nil ? [.string] : [.string, Self.customDataType])
        }
        // The transient marker goes last: apps that take only the first format get the content, not this empty marker
        if transientContent { item.setData(Data(), forType: Self.transientType) }
        let pb = pasteboard
        pb.clearContents()
        pb.writeObjects([item])
        combinedItem = item
        mode = .combined
        changeCount = pb.changeCount
        writtenAt = CFAbsoluteTimeGetCurrent()
    }

    /// The paste target at decision time: the frontmost app, plus another app when
    /// focus is in its floating window (Spotlight, Alfred) (see FocusDecision.frontPID)
    struct Expected {
        var front: pid_t
        var focus: pid_t?
    }

    /// Still the target from decision time: if the app changed midway, ⌘V would go to an app never checked (pasting
    /// even into non-fields or apps that block pasting). nil: no check needed (pasting the previous result)
    private static func stillTarget(_ e: Expected?) -> Bool {
        guard let e else { return true }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == e.front else { return false }
        // Focus in another app's floating window: paste only if the window is still there (once it's
        // closed ⌘V goes to the app behind). Only asked before pressing ⌘V (as with AX.insertionContext)
        if let f = e.focus, f != e.front { return AX.focusedElement().map(AX.pid(of:)) == f }
        return true
    }

    /// Like autoPaste, but returns once ⌘V was really pressed (true) or not pasted (false, app
    /// changed). Deleting the previous note has to finish first (up to about 1 s) before that's known
    @MainActor
    func autoPasted(blind: Bool, expectedPID: pid_t?, focusPID: pid_t?, diag: RecordingDiag? = nil) async -> Bool {
        await withCheckedContinuation { c in
            autoPaste(blind: blind, expectedPID: expectedPID, focusPID: focusPID, diag: diag) { c.resume(returning: $0) }
        }
    }

    /// Pasted into a notification's reply box: after delay seconds, switch the content back to what the frontmost
    /// app should get (the other app's ⌘V reads the clipboard within milliseconds, long done after 0.8 s)
    func notificationPasted(after delay: Double) {
        notificationPasteGen = contentGen
        let gen = contentGen
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.contentGen == gen, self.focusOwnerOverride != nil else { return }
            self.focusOwnerOverride = nil
            if self.mode == .combined, self.pasteboard.changeCount == self.changeCount { self.writeCombined() }
        }
    }
    /// For self-checks: act as if focus were in this process's floating window (a notification's reply box) and pick content for it
    func testFocusOwner(_ bundleID: String?) { focusOwnerOverride = bundleID; writeCombined() }

    /// Auto-paste (cursor in a text field): presses ⌘V once; for two-step apps, once the
    /// text is in, switches to the attachments, presses again, then restores the clipboard.
    /// blind: can't tell whether the cursor is in a field, press anyway (writes a fresh copy first, see blindWrittenAt).
    /// expectedPID / focusPID: which app the decision was about (FocusDecision.frontPID / focusPID), checked before ⌘V; if it's no longer that app, don't paste.
    /// done: whether it pasted in the end (true = ⌘V pressed; false = app changed, not
    /// pasted, so the caller shows the card instead), called exactly once per call.
    /// diag: the recording's diagnostics when auto-pasting after a recording (the field-reading
    /// situation is recorded there, see AX.insertionContext); not given for paste-by-shortcut
    func autoPaste(blind: Bool = false, expectedPID: pid_t? = nil, focusPID: pid_t? = nil, diag: RecordingDiag? = nil, done: ((Bool) -> Void)? = nil) {
        let expected = expectedPID.map { Expected(front: $0, focus: focusPID) }
        guard Self.stillTarget(expected) else { done?(false); return }
        // Focus in a notification banner's reply box (the Notification Center process, not the frontmost
        // app, see InputFocus.decide): pick content for it (speech-only plain text), not for the app behind
        let owner = focusPID.flatMap { $0 == expectedPID ? nil : NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        let override = owner.flatMap { BlindPaste.isNotificationUI(bundleID: $0) ? $0 : nil }
        if override != focusOwnerOverride {
            focusOwnerOverride = override
            if mode == .combined, ownsClipboard { writeCombined() }
        }
        // Browser / editor: read the page domain and focus location once more right before ⌘V
        // (the other app isn't waiting for the clipboard now, so a synchronous ask is fine)
        if let app = NSWorkspace.shared.frontmostApplication, let b = app.bundleIdentifier, Clipboard.readsFocus(b) {
            let pid = app.processIdentifier
            if Clipboard.chatGPTApps.contains(b) {
                // ChatGPT's mode: use it if the background read already has it; otherwise read now, at
                // most 0.15 s and 300 elements (it used to walk the whole tree on the main thread).
                // If unreadable (timeout, Accessibility tree not built yet), assume Chat mode (nil).
                // Voice only (no two-step targets) pastes the same in both modes, no need to read
                if !targets.isEmpty, focusKeyPID != pid {
                    let r = Self.readFocusKey(bundleID: b, pid: pid)
                    if r.known {
                        focusKeyPID = pid
                        chatGPTKnown = (pid, r.key == Clipboard.chatGPTWorkKey, Date())
                        focusKey = r.key
                    } else {
                        // Unreadable: reuse the one just read, or Chat if none
                        focusKey = knownChatGPTKey(pid: pid)
                    }
                }
                rewriteIfNeeded()
            } else {
                let r = Self.readFocusKey(bundleID: b, pid: pid)
                // On a failed read (timeout, Accessibility tree not built yet) keep what the timer read, don't clear it
                if let key = r.key { focusKey = key; focusSingleLine = r.singleLine; rewriteIfNeeded() }
            }
        }
        let t = target(for: frontBundleID)
        autoPasting = true
        // The field already has text: a whole block (with screenshots, actions or paragraphs) gets
        // a blank line before and after; a single sentence gets spaces as needed.
        // Agent and AI versions: if the field already has the previous paste's how-to-read note (the closing line) right before the cursor (continuing below it):
        // delete that line first and include this paste's ending as usual, so the whole field ends with
        // just one note. If the note is elsewhere (other text before the cursor), don't delete it,
        // and leave it out this time (no duplicates). Sequential paste (Notion) inserts block by block,
        // nothing to add. The text around the cursor must be read before ⌘V (see AX.insertionContext)
        var removeOld = 0
        var oldNote = ""
        var baseline: AX.InsertionContext?   // the field's full text before ⌘V (compared after pasting, see PasteCheck)
        let front = frontBundleID
        let inTerminal = Clipboard.focusInTerminal(bundleID: front)
        if inTerminal, affix != ("", "") || dropFooter { affix = ("", ""); dropFooter = false; writeCombined() }
        // Single-line fields (an <input> on a web page, search boxes): for speech only, join the paragraphs
        // into one line so blank lines aren't swallowed and English sentences don't run together
        // Single-line fields on unrecognized web pages (the no-images version) and in apps getting the
        // rich version (the plain-text copy only: Notes' search box, Mail's subject) are joined too
        let single = mode == .combined && Self.joinsLines(inTerminal: inTerminal, pureVoice: targets.isEmpty && rich == nil, target: t?.name, wantsRich: wantsRich)
            && AX.focusedSingleLine()
        if single != oneLine { oneLine = single; writeCombined() }
        let blockwise = (t?.steps.count ?? 0) > 1 && !Clipboard.pastesWebImages(t?.name ?? "")   // sequential paste (Notion); on unrecognized web pages only the screenshots go one by one, the text as usual
        if mode == .combined, !inTerminal, !blockwise, let ctx = AX.insertionContext(beforeLimit: 4000, afterLimit: 4000, diag: diag) {
            baseline = ctx
            // Delete the previous note only if this content ends with its own note (recordings with
            // one sentence and no actions have none: deleting the old one would leave no note at all)
            let newHasNote = t == nil ? Self.lastParagraph(agentText).contains(Storage.guideReference) : Self.endsWithAINote(t!.text)
            let mine = t.flatMap { Self.aiNote(endingOf: $0.text) }
            // Old notes that may be deleted: for the agent version, the link line; for the AI / web
            // versions, this version's note or one it covers (this one labelled "image N", the previous
            // "no screenshots" one not, see notes(replacedBy:): the same site's first paste had no labels, after images were found to paste it does)
            let markers: [String] = wantsRich || !newHasNote ? [] : (t == nil ? [Storage.guideReference] : mine.map(Self.notes(replacedBy:)) ?? [])
            // Only delete a recognized note (identical to this version's note, ignoring whitespace);
            // never the long one with the recording path, nor the user's own text with links;
            // not with combining characters (Hindi or Thai vowel signs): some fields backspace by code point, so deleting by character count would leave remnants.
            // Search and count backspaces on the verbatim text (rawBefore): a note with zero-width characters inside or
            // after it isn't recognized and isn't deleted (stripping them before counting would no longer match the field)
            for marker in markers where removeOld == 0 {
                if let note = Self.trailingNote(ctx.rawBefore, marker: marker), Self.isKnownNote(note),
                   note.count == note.unicodeScalars.count { removeOld = note.count; oldNote = note }
            }
            // The last screenshots were pasted into this field: the note may be followed by screenshots invisible to
            // Accessibility, and backspace would delete those first. Don't delete; include the note or not by the rules below
            if removeOld > 0, let last = lastImageField, let el = ctx.element, CFEqual(last, el) { removeOld = 0; oldNote = "" }
            let before = removeOld > 0 ? AX.withoutZeroWidth(String(ctx.rawBefore.trimmingTrailingWhitespace().dropLast(removeOld))) : ctx.before
            let around = before + ctx.after
            // The field already has a note elsewhere that says as much (or more): leave it out this time.
            // If only the "no screenshots" line is there, a paste labelled "image N" still includes its own
            let drop = removeOld == 0 && !wantsRich
                && (t == nil ? around.contains(Storage.guideReference) : mine.map { Self.notes(covering: $0).contains { around.contains($0) } } ?? false)
            let full = wantsRich ? (rich?.plainText ?? "") : t.map { drop ? Self.withoutAINote($0.text) : $0.text } ?? (drop ? Self.withoutFooter(agentText) : agentText)
            let text = oneLine ? SessionWriter.oneLine(full) : full
            let block = text.contains("\n") || rich?.pieces.contains { if case .image = $0 { return true }; return false } == true
            let a = Self.affix(text: text, before: String(before.suffix(2)), after: String(ctx.after.prefix(1)), block: block)
            if a != affix || drop != dropFooter { affix = a; dropFooter = drop; writeCombined() }
        }
        // Before backspacing and ⌘V, wait for modifier keys to be released (at most 0.8 s): when the user releases
        // fn to end the recording, another key may still be down (the ⌃ after ⌃fn summoned another dictation app),
        // and some apps go by "which keys are held now", so they'd get ⌃⌘V and paste nothing (see AX.pressPaste). Usually nothing is held, no extra wait
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let heldAtStart = AX.heldModifiers()
        AX.afterModifiersReleased { [weak self] waited, held in
            guard let self else { done?(false); return }
            if let diag, !heldAtStart.isEmpty {
                diag.set("paste_mods", AX.modifierNames(heldAtStart))
                diag.set("paste_mods_wait_ms", waited)
                if !held.isEmpty { diag.set("paste_mods_left", AX.modifierNames(held)) }
            }
            guard removeOld > 0 else {
                // Waited for modifiers (the user may have typed meanwhile): re-read the full text right before ⌘V
                let base = waited > 0 && baseline != nil ? AX.insertionContext(beforeLimit: 0, afterLimit: 0, placeholder: false) : baseline
                done?(self.pasteNow(t, blind: blind, expected: expected, baseline: base, diag: diag))
                return
            }
            // The previous paste's closing note (this paste ends with a new one): backspace over it. Some
            // fields read slightly differently from the real text (an extra trailing newline that isn't there),
            // so after deleting, wait for the field's text to stop changing (Chrome / Electron queue backspaces;
            // reading too early looks like leftovers and deletes the user's text), then read before the cursor again:
            // if the first character or two of the note remain (e.g. the opening "（"), delete them too,
            // at most 2 more, then paste. If the app changed midway: no more deleting there, and no paste
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { self.abortPaste(); done?(false); return }
            AX.pressBackspace(removeOld)
            Self.waitForStableText(until: CACurrentMediaTime() + 0.8, last: nil) { [weak self] before in
                guard let self else { done?(false); return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { self.abortPaste(); done?(false); return }
                let extra = before.map { min(2, Self.leftoverPrefix($0, of: oldNote)) } ?? 0
                // After deleting: re-read the full text right before ⌘V (the other app isn't waiting for the clipboard
                // now, so asking is fine). After extra deletions, wait for the text to settle before reading:
                // backspaces are queued, and if read too early, a late extra deletion would look like "the field changed" when ⌘V didn't paste
                let paste = { [weak self] in
                    guard let self else { done?(false); return }
                    let now = AX.insertionContext(beforeLimit: 0, afterLimit: 0, placeholder: false)
                    done?(self.pasteNow(t, blind: blind, expected: expected, baseline: now, diag: diag))
                }
                guard extra > 0 else { paste(); return }
                AX.pressBackspace(extra)
                Self.waitForStableText(until: CACurrentMediaTime() + 0.5, last: nil) { _ in
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { self.abortPaste(); done?(false); return }
                    paste()
                }
            }
        }
    }

    /// Whether to join paragraphs into one line when focus is in a single-line field (whether it
    /// really is one is read separately, AX.focusedSingleLine): speech only, the no-images version
    /// on unrecognized web pages, and apps getting the rich version (the plain-text copy). Not
    /// for the agent or AI versions (actions and notes need their own lines), not in terminals
    static func joinsLines(inTerminal: Bool, pureVoice: Bool, target: String?, wantsRich: Bool) -> Bool {
        !inTerminal && (pureVoice || target == Clipboard.webTextTargetName || wantsRich)
    }

    /// ⌘V wasn't pressed (app changed midway): drop the spaces added and the note removed for it, switch the clipboard back to the normal copy
    private func abortPaste() {
        autoPasting = false
        guard affix != ("", "") || dropFooter || oneLine else { return }
        affix = ("", ""); dropFooter = false; oneLine = false
        if mode == .combined, pasteboard.changeCount == changeCount { writeCombined() }
    }

    @discardableResult
    private func pasteNow(_ t: PasteTarget?, blind: Bool = false, expected: Expected? = nil, baseline: AX.InsertionContext? = nil,
                          diag: RecordingDiag? = nil) -> Bool {
        // One last check before ⌘V (reading ChatGPT's mode and deleting the previous note both take a moment)
        guard Self.stillTarget(expected) else { abortPaste(); return false }
        let owned = prepareForPaste(blind: blind)
        // Unrecognized web pages: remember the focus at the moment of ⌘V; screenshots go only into
        // this field (the other app isn't waiting for the clipboard yet, so a synchronous ask is fine)
        webFocusAtPaste = Clipboard.pastesWebImages(t?.name ?? "") ? AX.focusedElement() : nil
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let mods = (hid: CGEventSource.flagsState(.hidSystemState), session: CGEventSource.flagsState(.combinedSessionState))
        lastAttempt = PasteAttempt(at: CFAbsoluteTimeGetCurrent(), pid: front, element: baseline?.element,
                                   value: baseline?.element == nil ? nil : baseline?.value)
        lastPasteAt = lastAttempt!.at
        lastPastedAgentVersion = contentKey() == "agent"
        readTypesSincePaste = []
        AX.pressPaste()
        // After pressing, check who owns the topmost window and the focus (the window list takes a few to tens of ms,
        // without slowing ⌘V; for focus only what was read before pressing is used, the other app isn't asked again)
        let focus = baseline?.element ?? webFocusAtPaste
        // Focus in the floating window identified at decision time (Spotlight, a notification's reply box) counts too: ⌘V was meant for it
        let focusOwner = focus.map { AX.pid(of: $0) == front || AX.pid(of: $0) == expected?.focus ? "front" : "other" } ?? "unknown"
        let topOwner = Self.topWindowOwner().map { $0 == front ? "front" : "other" } ?? "none"
        lastAttempt?.elsewhere = focusOwner == "other" || topOwner == "other"
        if let diag { Self.recordPasteMoment(diag, focusOwner: focusOwner, topOwner: topOwner, mods: mods, owned: owned) }
        if t?.name == Clipboard.webTextTargetName { webTextNotice() }   // single-line field: screenshots not pasted, say so
        if focusOwnerOverride != nil { notificationPasted(after: 0.8) }
        if affix != ("", "") || dropFooter || oneLine {
            // This time only: later manual pastes don't include it
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                self.affix = ("", ""); self.dropFooter = false; self.oneLine = false
                if self.mode == .combined, pasteboard.changeCount == self.changeCount { self.writeCombined() }
            }
        }
        guard let t, mode == .combined, t.steps.count > 1 || !t.files.isEmpty else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.autoPasting = false }
            return true
        }
        continueSequence(t, requireRead: blind)
        return true
    }

    /// Before ⌘V: the clipboard was replaced by other content after we wrote it (another dictation
    /// app "restoring" the clipboard to what it held when it started, clipboard tools…),
    /// so ⌘V would paste someone else's stuff. Auto-paste must paste this result, so write a fresh copy (with the transient marker for a blind paste).
    /// Returns whether the clipboard was still ours before this. Once we no longer manage the
    /// clipboard (mode == .none: holding a recording folder path or similar), leave it alone
    @discardableResult
    func ensureOwned(blind: Bool) -> Bool {
        guard replacedByOthers else { return true }
        if mode == .combined { rewriteForCheck(blind: blind) }
        return false
    }

    /// Before ⌘V: if someone replaced the clipboard, put this result back (ensureOwned). If the copy
    /// has no transient marker (Universal Clipboard reads it a dozen or so ms after it's written,
    /// as do clipboard history tools and apps that read the clipboard whenever they come to the front), or the marked copy was already read:
    /// the system has cached it, the other app pastes from the cache without asking us, and there's no telling whether it
    /// landed. Since tools like Raycast read it right after recording, blind paste used to almost never warn that it hadn't gone in;
    /// fields that accept text without showing it (claude.ai turns long pastes into attachments) can only be confirmed by "was read" (see PasteCheck).
    /// So write a fresh copy with the "transient" marker: the cache is invalidated and the other app must ask
    /// when pasting; the system and history tools don't read this copy.
    /// After the check, put back the same copy without the marker so history tools record it as usual
    /// (restorePlainLater). A marked copy nobody has read yet needs no rewrite: the other app will ask anyway.
    /// Returns whether the clipboard was still ours before this
    @discardableResult
    func prepareForPaste(blind: Bool) -> Bool {
        let owned = ensureOwned(blind: blind)
        // Always rewrite an unmarked copy (the read may still be in flight: when the app is stalled
        // the system's read arrives late, indistinguishable by time); a marked one only if it was read
        if mode == .combined, ownsClipboard, !transientContent || readAt >= writtenAt { rewriteForCheck(blind: blind) }
        return owned
    }

    /// Before ⌘V, write a fresh marked copy (see prepareForPaste): a blind paste records when it was written (only a read after that counts as pasted);
    /// if the copy was unmarked before, put back an unmarked one after the check (restorePlainLater)
    private func rewriteForCheck(blind: Bool) {
        let wasPlain = !transientContent
        writeCombined(transient: true)
        if blind { blindWrittenAt = CFAbsoluteTimeGetCurrent() } else if wasPlain { restorePlainLater() }
    }

    /// After the post-paste check (PasteCheck takes at most about 11 s, see PasteCheck.lateWatch): if the clipboard
    /// still holds this copy and no continuation is running, put back the same copy without the transient marker,
    /// so clipboard history tools record this result as usual (they may have missed it when written:
    /// the system reads within a dozen or so ms, history tools usually look every half second)
    private func restorePlainLater(after delay: Double = 12, tries: Int = 10) {
        let gen = contentGen
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.contentGen == gen, self.transientContent, self.pasteboard.changeCount == self.changeCount else { return }
            // Still continuing (screenshots, attachments): look again in a while
            guard self.mode == .combined, !self.autoPasting else {
                if tries > 1 { self.restorePlainLater(after: 3, tries: tries - 1) }
                return
            }
            self.writeCombined(transient: false)
        }
    }

    /// Records the moment of ⌘V in this recording's diagnostics (only yes / no and same-app-or-not, no app names or content):
    /// which modifiers were held (physically on the keyboard and as the system computes from events), whether the focused field belongs to the frontmost app,
    /// whether the topmost normal window is its own (not when another app's floating window took the keyboard), and whether the clipboard still holds our copy
    private static func recordPasteMoment(_ diag: RecordingDiag, focusOwner: String, topOwner: String, mods: (hid: CGEventFlags, session: CGEventFlags),
                                          owned: Bool) {
        diag.set("paste_mods_hid", AX.modifierNames(mods.hid.intersection(AX.diagModifiers)))
        diag.set("paste_mods_session", AX.modifierNames(mods.session.intersection(AX.diagModifiers)))
        diag.set("paste_focus_app", focusOwner)
        diag.set("paste_top_window", topOwner)
        diag.set("paste_owned", owned)
    }

    /// Which process owns the topmost normal window on screen (layer 0, excluding the menu bar and floating panels)
    static func topWindowOwner() -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return topWindowOwner(in: list, me: getpid())
    }

    /// Same as above (for self-checks): ignores Say Here's own windows (onboarding is put in front with orderFrontRegardless and doesn't take the keyboard),
    /// invisible ones (alpha 0) and tiny ones (under 40×40 pt: invisible little windows other apps keep on screen, drag placeholders)
    static func topWindowOwner(in list: [[String: Any]], me: pid_t) -> pid_t? {
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init), pid != me else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            if let b = w[kCGWindowBounds as String] as? [String: Any], let r = CGRect(dictionaryRepresentation: b as CFDictionary),
               r.width < 40 || r.height < 40 { continue }
            return pid
        }
        return nil
    }

    /// The first text piece is already pasted (auto-paste, or the user pressed ⌘V once): paste the remaining pieces for them, no repeated presses.
    /// Sequential paste (Notion): image, text, image…; two-step paste (Slack, Telegram, etc.): screenshots and recording. Restores the clipboard when done
    /// lookBack: for the user's own ⌘V the app may have finished reading by the time we see the key, so look back a little; not for our own ⌘V
    /// (a clipboard history tool reading right after the write must not be taken as the target app's read).
    /// requireRead: blind paste: continue with attachments / the next piece only if the text was
    /// really read (wait at most 1.8 s, when PasteCheck decides); if it's never read, do nothing.
    /// It used to paste the attachments when time ran out: the text hadn't gone in but the attachments had,
    /// the user followed the "didn't paste" hint and pressed ⌘V again, and the attachments were pasted twice
    private func continueSequence(_ t: PasteTarget, lookBack: Double = 0, requireRead: Bool = false) {
        autoPasting = true
        let pressed = CFAbsoluteTimeGetCurrent() - lookBack
        let maxWait = requireRead ? 1.8 : 0.6
        // Blind paste: before continuing, check the clipboard is still the copy from ⌘V (not changed by
        // us either; new content doesn't count) and the same app is frontmost (by pid, not bundle ID).
        // Blind paste can't read the focus, so no spaces or note removal for it, and we don't rewrite the clipboard after ⌘V
        let count = changeCount, front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let unchanged = { [weak self] () -> Bool in
            guard let self else { return false }
            return !requireRead || (self.changeCount == count && NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
        }
        if t.steps.count > 1 {
            let web = Clipboard.pastesWebImages(t.name)
            let host = focusKey   // the screenshot check's result is recorded under this site (WebImageMemory)
            // Pasted again: the previous paste's check still running is void (else it would take this paste's changes for the previous one and record / warn wrongly)
            if web { webVerifyID += 1; webSequenceAt = CFAbsoluteTimeGetCurrent() }
            afterRead(since: pressed, margin: web ? 0.3 : 0.2, maxWait: maxWait, requireRead: requireRead) { [weak self] in
                guard let self, unchanged() else { self?.autoPasting = false; return }
                guard web else { self.autoStep(t, 1); return }
                self.webHost = host
                // Unrecognized web pages: before pasting images, take a look at the focus (the text is already in and the other app isn't
                // waiting for the clipboard, so asking is fine; read in the background so a stuck browser doesn't hold up the main thread).
                // Unreadable, a single-line field, a password field: no images, say the screenshots weren't pasted
                self.webProbe = nil
                self.probeWeb { probe in
                    guard self.mode == .combined, self.isFront(t) else { self.stopWebSequence(); return }
                    // Focus moved after ⌘V (clicked elsewhere before the text went in): no screenshots
                    let moved = self.webFocusAtPaste.map { f in probe.map { !CFEqual(f, $0.focus) } ?? true } ?? false
                    guard !moved, AX.webStepVerdict(before: probe, now: probe) == .paste else {
                        self.stopWebSequence()
                        self.webImagesNotPasted()
                        return
                    }
                    self.webProbe = probe
                    self.autoStep(t, 1)
                }
            }
            return
        }
        // Wait for the app to read the text and put it in the field (Electron-type apps read the clipboard asynchronously), then switch to the attachments
        afterRead(since: pressed, margin: 0.25, maxWait: maxWait, requireRead: requireRead) { [weak self] in
            guard let self, unchanged(), self.mode == .combined, pasteboard.changeCount == self.changeCount, isFront(t) else {
                self?.autoPasting = false; return
            }
            self.writeFiles(t)
            AX.pressPaste()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                self.autoPasting = false
                if self.mode == .files(t.name), pasteboard.changeCount == self.changeCount { self.writeCombined() }
            }
        }
    }

    /// The closing how-to-read line of the AI version ("Above is what I said while working on my screen…")
    static func endsWithAINote(_ text: String) -> Bool { aiNote(endingOf: text) != nil }

    /// The two endings for AI: with screenshots ('"image N" is the Nth attached screenshot, in order') and without (single-line fields on unrecognized web pages)
    /// The web version's two ("Lines starting with ▸ are my mouse actions", see
    /// Clipboard.webActionMarker) are included: removing and recognizing old notes covers all of them
    static var aiNotes: [String] { [L.t("clip.aiNote"), L.t("clip.aiNoteNoImages"), L.t("clip.webNote"), L.t("clip.webNoteNoImages")] }
    /// The two forms of the "image N" note (action lines starting with "> " or with "▸"); likewise two without screenshots
    static var notesWithImages: [String] { [L.t("clip.aiNote"), L.t("clip.webNote")] }
    static var notesNoImages: [String] { [L.t("clip.aiNoteNoImages"), L.t("clip.webNoteNoImages")] }
    static func aiNote(endingOf text: String) -> String? { aiNotes.first { text.hasSuffix($0) } }
    /// Old notes this note may replace (at the end of the field, see autoPaste): the "image N"
    /// note also says what the "no screenshots" one says, so it replaces both kinds;
    /// the "no screenshots" one replaces only the same line (replacing an "image N" line would leave the previous paste's "image N" unexplained)
    /// An old note at the end, whether in the "> " or the "▸" form, is replaced with this one (a "> " note pasted before the upgrade becomes the new one)
    static func notes(replacedBy note: String) -> [String] { notesWithImages.contains(note) ? aiNotes : notesNoImages }
    /// Notes already in the field that make this one unnecessary: those that say as much or more (the "no screenshots" note is covered by the "image N" one)
    /// Same form only: if the field has only the "> " note elsewhere, the "▸" lines are
    /// unexplained, so this paste includes its own (it can't replace the other one, so both stay)
    static func notes(covering note: String) -> [String] {
        let sameStyle = [L.t("clip.webNote"), L.t("clip.webNoteNoImages")].contains(note)
            ? [L.t("clip.webNote"), L.t("clip.webNoteNoImages")] : [L.t("clip.aiNote"), L.t("clip.aiNoteNoImages")]
        return notesWithImages.contains(note) ? [note] : sameStyle
    }

    /// If the last paragraph before the cursor is a how-to-read note (the paragraph containing marker, followed
    /// only by whitespace): returns its text (what to backspace over, without the trailing whitespace:
    /// some fields read an extra trailing newline that isn't there, and counting it would delete
    /// one character too few); otherwise (note not before the cursor, or other text after it) nil
    static func trailingNote(_ before: String, marker: String) -> String? {
        let b = before.trimmingTrailingWhitespace()
        guard let r = b.range(of: marker, options: .backwards) else { return nil }
        guard b[r.upperBound...].firstIndex(of: "\n") == nil else { return nil }   // more lines after the note
        let paraStart = b[..<r.lowerBound].lastIndex(of: "\n").map { b.index(after: $0) } ?? b.startIndex
        guard paraStart > b.startIndex else { return nil }   // the note is all the field holds: not continuing a previous paste, don't delete
        return String(b[paraStart...])
    }

    /// Recognized how-to-read notes: the AI one and the agent version's short ending (ignoring whitespace: some fields replace spaces)
    static func isKnownNote(_ s: String) -> Bool {
        func squash(_ x: String) -> String { x.filter { !$0.isWhitespace } }
        let p = squash(s)
        return (aiNotes + [Storage.footer(video: nil), L.t("out.footerShort", Storage.guideReference)]).contains { squash($0) == p }
    }

    /// Reads the text before the cursor every 50 ms; when two reads in a row match (or until is reached) hands it to done; nil if unreadable
    static func waitForStableText(until: Double, last: String?, _ done: @escaping (String?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let now = AX.insertionContext(beforeLimit: 200, afterLimit: 0, placeholder: false)?.rawBefore   // verbatim text, same as what was counted when deleting
            if (now != nil && now == last) || CACurrentMediaTime() >= until { done(now); return }
            waitForStableText(until: until, last: now, done)
        }
    }

    /// The first few characters of the note left before the cursor (backspace deleted too few): returns how many more to delete
    static func leftoverPrefix(_ before: String, of note: String) -> Int {
        let b = before.trimmingTrailingWhitespace()
        for k in stride(from: min(note.count, 12), through: 1, by: -1) where b.hasSuffix(String(note.prefix(k))) { return k }
        return 0
    }

    static func lastParagraph(_ text: String) -> String {
        let t = text.trimmingTrailingWhitespace()
        return t.range(of: "\n\n", options: .backwards).map { String(t[$0.upperBound...]) } ?? t
    }
    static func withoutAINote(_ text: String) -> String {
        guard let note = aiNote(endingOf: text) else { return text }
        return String(text.dropLast(note.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes the closing how-to-read note ("(Above: what the user said while operating the screen. How to read it: …)").
    /// The one with the recording path (when there are no screenshots at all) stays: the path appears nowhere else
    static func withoutFooter(_ text: String) -> String {
        guard let r = text.range(of: "\n\n", options: .backwards) else { return text }
        let last = text[r.upperBound...]
        guard last.contains(Storage.guideReference), !last.contains(".mp4") else { return text }
        return String(text[..<r.lowerBound])
    }

    /// What to add around a paste into a field that already has text. before: up to two characters before the cursor; after: one character after it
    static func affix(text: String, before: String, after: String, block: Bool) -> (String, String) {
        guard !text.isEmpty else { return ("", "") }
        if block {
            // A whole block: a blank line between it and the text around it
            var pre = ""
            // Any kind of newline counts (\r\n is a single Character and not equal to "\n")
            if let last = before.last, !last.isNewline { pre = "\n\n" } else if before.count == 2, before.first?.isNewline == false, before.last?.isNewline == true { pre = "\n" }
            let post = after.isEmpty || after.first?.isNewline == true ? "" : "\n\n"
            return (pre, post)
        }
        // A sentence: spaces between Latin letters; none next to CJK characters, brackets or quotes
        func cjk(_ c: Character) -> Bool {
            c.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
        }
        var pre = "", post = ""
        if let b = before.last, let f = text.first, !b.isWhitespace, !cjk(b), !cjk(f), !"([{\"'“‘/".contains(b) { pre = " " }
        if let a = after.first, let l = text.last, (a.isLetter || a.isNumber), !cjk(a), !cjk(l) { post = " " }
        return (pre, post)
    }

    /// Self-check (--paste-context-check): the text around the cursor (AX.context, AX.showsOnlyPlaceholder) and what gets added around a paste (affix)
    static func contextSelfCheck() -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        struct Pair: Equatable, CustomStringConvertible {
            var a: String, b: String
            var description: String { "(\(a.debugDescription), \(b.debugDescription))" }
        }
        func empty(_ value: String, at caret: Int, placeholder: String? = nil, parts: [(String, Bool)]?, lark: Bool = false) -> Bool {
            AX.showsOnlyPlaceholder(value: value, caret: caret, placeholder: placeholder, parts: { parts?.map { (text: $0.0, editable: $0.1, placeholder: false) } },
                                    classes: { lark ? [AX.larkEditorClass] : [] })
        }
        /// For a field read like this (full text, cursor, placeholder, text runs): what to add around a pasted block / sentence
        func pasted(_ value: String, at loc: Int, length: Int = 0, placeholder: String? = nil, parts: [(String, Bool)]? = nil, lark: Bool = false,
                    block: Bool = true, text: String = "第一段\n\n第二段") -> Pair {
            let ctx = AX.context(text: value, range: CFRange(location: loc, length: length), beforeLimit: 4000, afterLimit: 4000,
                                 placeholderOnly: empty(value, at: loc, placeholder: placeholder, parts: parts, lark: lark))
            let (a, b) = affix(text: text, before: String(ctx.before.suffix(2)), after: String(ctx.after.prefix(1)), block: block)
            return Pair(a: a, b: b)
        }
        let none = Pair(a: "", b: "")
        // Paragraphs pasted into an empty 飞书 input box got blank
        // lines above. Tested: the empty box reads as the placeholder "Message <group name>" (not editable),
        // a newline, then three lines of zero-width spaces (editable), with the cursor after the placeholder and newline (23)
        let larkEmpty = "Message Design Reviews\n\u{200B}\n\u{200B}\n\u{200B}"
        let larkParts: [(String, Bool)] = [("Message Design Reviews", false), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true)]
        check("飞书空输入框（只有提示文字）：整块前后什么都不补", pasted(larkEmpty, at: 23, parts: larkParts), none)
        check("飞书空输入框：一句话前后什么都不补", pasted(larkEmpty, at: 23, parts: larkParts, block: false, text: "好的"), none)
        check("飞书空输入框：算只有提示文字", empty(larkEmpty, at: 23, parts: larkParts), true)
        check("中文提示文字、单独一行：算空的", empty("发送给 Design Reviews\n\u{200B}", at: 19, parts: [("发送给 Design Reviews", false), ("\u{200B}", true)]), true)
        check("提示文字后面是 \\r\\n：算空的", empty("Message Design Reviews\r\n\u{200B}", at: 24, parts: [("Message Design Reviews", false), ("\u{200B}", true)]), true)
        // When in doubt, assume there's text (an extra blank line is fine, text running together isn't)
        check("读不到各段字（读超时）：不当成空的，前面补一个换行（零宽字符不算，后面不补）", pasted(larkEmpty, at: 23), Pair(a: "\n", b: ""))
        check("光标在提示文字前面：不算空的", empty(larkEmpty, at: 0, parts: larkParts), false)
        check("光标在提示文字那一行末尾（换行前面）：不算空的", empty(larkEmpty, at: 22, parts: larkParts), false)
        check("开头一段不可编辑的字（不带 @ 的人名、文档链接）、光标紧跟在它后面：不算空的，照常空一行",
              pasted("张三\n\u{200B}", at: 2, parts: [("张三", false), ("\u{200B}", true)]), Pair(a: "\n\n", b: ""))
        check("没有一段是可编辑的（从不报 AXEditableAncestor 的 App）：不算空的", empty("Hello\n", at: 6, parts: [("Hello", false)]), false)
        check("提示文字后面跟着空格再换行：不算空的",
              empty("Message Design Reviews \n\u{200B}", at: 24, parts: [("Message Design Reviews ", false), ("\u{200B}", true)]), false)
        let long = "Message " + String(repeating: "x", count: 300) + "\n\u{200B}"
        check("全文超过 300 个单位：不算空的（各段字都不读）", empty(long, at: long.utf16.count, parts: [(String(long.dropLast(2)), false), ("\u{200B}", true)]), false)
        // Only read the text runs (cross-process, takes time) when the field looks like a placeholder
        func walked(_ value: String, at caret: Int) -> Bool {
            var asked = false
            _ = AX.showsOnlyPlaceholder(value: value, caret: caret, placeholder: nil, parts: { asked = true; return nil })
            return asked
        }
        check("要不要往下读各段字：飞书空输入框读，超长、光标在前面、第一行后面没换行、@ 开头、已经有字的都不读",
              [walked(larkEmpty, at: 23), walked(long, at: long.utf16.count), walked(larkEmpty, at: 0), walked("Message Design Reviews", at: 22),
               walked("@张三\n\u{200B}", at: 4), walked("Message Design Reviews\nabc", at: 26)], [true, false, false, false, false, false])
        check("只有一个 @ 某人：不算空的", empty("@张三\u{200B}", at: 3, parts: [("@张三", false), ("\u{200B}", true)]), false)
        check("只有一个 @ 某人、后面换了行：也不算空的", empty("@张三\n\u{200B}", at: 4, parts: [("@张三", false), ("\u{200B}", true)]), false)
        check("全角＠开头：不算空的", empty("＠张三\n\u{200B}", at: 4, parts: [("＠张三", false), ("\u{200B}", true)]), false)
        check("不可编辑的字后面没换行：不算空的", empty("Message Design Reviews\u{200B}", at: 23, parts: [("Message Design Reviews", false), ("\u{200B}", true)]), false)
        check("两段不可编辑的字：不算空的", empty("Message\nHello\n\u{200B}", at: 14, parts: [("Message", false), ("Hello", false), ("\u{200B}", true)]), false)
        check("有字、也有一段不可编辑的字：不算空的", empty("@张三 看一下", at: 7, parts: [("@张三", false), (" 看一下", true)]), false)
        check("飞书里已经打了字（可编辑的那段有字）：不算空的", empty("Message Design Reviews\nabc", at: 26, parts: [("Message Design Reviews", false), ("abc", true)]), false)
        // 飞书 chat with yourself (tested 2026-11-25): an empty box reads the same as a group chat,
        // but the placeholder is also reported as editable (all four runs editable, in one group).
        // Typed text has a zero-width space after each run: typing "abc" gives "abc\u{200B}\n\u{200B}\n\u{200B}" (cursor 3),
        // then Shift+Enter gives "abc\u{200B}\n\u{200B}\n\u{200B}\n\u{200B}" (cursor 5, split
        // into two groups), and inserting just an @ gives "\u{200B}\n@Sophia \n…" (cursor 9)
        let memo = "Message yourself to keep a memo"
        let selfEmpty = memo + "\n\u{200B}\n\u{200B}\n\u{200B}"
        let selfParts: [(String, Bool)] = [(memo, true), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true)]
        check("飞书和自己的会话、空输入框：整块前后什么都不补（以前当成有字，前面多一个换行）", pasted(selfEmpty, at: 32, parts: selfParts, lark: true), none)
        check("飞书和自己的会话、空输入框：一句话前后什么都不补", pasted(selfEmpty, at: 32, parts: selfParts, lark: true, block: false, text: "好的"), none)
        check("飞书和自己的会话、空输入框（飞书编辑器）：算空的", empty(selfEmpty, at: 32, parts: selfParts, lark: true), true)
        check("同样的样子、不是飞书编辑器（别的网页编辑器里打了一行字再换行也是这样）：不算空的", empty(selfEmpty, at: 32, parts: selfParts), false)
        check("飞书编辑器里打了一行字再 Shift+Enter（字后面有零宽空格）：不算空的",
              empty("abc\u{200B}\n\u{200B}\n\u{200B}\n\u{200B}", at: 5, parts: [("abc", true), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true)], lark: true), false)
        check("飞书编辑器里打的正好是提示文字那几个字、再换行：不算空的",
              empty(memo + "\u{200B}\n\u{200B}\n\u{200B}\n\u{200B}", at: 33, parts: [(memo, true), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true)], lark: true), false)
        check("飞书编辑器里打了“abc”（光标在字后面）：不算空的",
              empty("abc\u{200B}\n\u{200B}\n\u{200B}", at: 3, parts: [("abc", true), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true)], lark: true), false)
        check("飞书编辑器里只插了一个 @：不算空的",
              empty("\u{200B}\n@Sophia \n\u{200B}\n\u{200B}\n\u{200B}", at: 9, parts: [("\u{200B}", true), ("@Sophia", true), (" ", true), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true)], lark: true), false)
        check("飞书编辑器、可编辑的后几段里有字：不算空的", empty(memo + "\n\u{200B}\nabc", at: 32, parts: [(memo, true), ("\u{200B}", true), ("abc", true)], lark: true), false)
        // ChatGPT (ProseMirror, tested 2026-11-26): an empty input box reads as the placeholder
        // "Ask ChatGPT" plus a newline, in a paragraph whose class contains placeholder;
        // when focused the cursor is at 0 (before the placeholder). It used to count as text after
        // the cursor: an extra blank line after a block, an extra space after an English sentence
        /// label: the field's description (for ChatGPT, the placeholder)
        func gpt(_ value: String, at caret: Int, parts: [(String, Bool, Bool)]?, prose: Bool = true, label: String? = "Ask ChatGPT") -> Bool {
            AX.showsOnlyPlaceholder(value: value, caret: caret, placeholder: nil, parts: { parts?.map { (text: $0.0, editable: $0.1, placeholder: $0.2) } },
                                    classes: { prose ? ["ProseMirror", "ProseMirror-focused"] : [] }, label: { label })
        }
        func gptPasted(_ value: String, at loc: Int, parts: [(String, Bool, Bool)]?, prose: Bool = true, block: Bool = true, text: String = "第一段\n\n第二段") -> Pair {
            let ctx = AX.context(text: value, range: CFRange(location: loc, length: 0), beforeLimit: 4000, afterLimit: 4000,
                                 placeholderOnly: gpt(value, at: loc, parts: parts, prose: prose))
            let (a, b) = affix(text: text, before: String(ctx.before.suffix(2)), after: String(ctx.after.prefix(1)), block: block)
            return Pair(a: a, b: b)
        }
        let gptEmpty = "Ask ChatGPT\n"
        let gptParts: [(String, Bool, Bool)] = [("Ask ChatGPT", true, true)]
        check("ChatGPT 空输入框（提示文字在 placeholder 段落里、光标在前面）：整块前后什么都不补", gptPasted(gptEmpty, at: 0, parts: gptParts), none)
        check("ChatGPT 空输入框：一句英文前后什么都不补", gptPasted(gptEmpty, at: 0, parts: gptParts, block: false, text: "hello"), none)
        check("ChatGPT 空输入框：光标在提示文字后面也一样", gptPasted(gptEmpty, at: 11, parts: gptParts), none)
        check("同样的样子、输入框不是 ProseMirror：照旧当有字（整块后面空一行）", gptPasted(gptEmpty, at: 0, parts: gptParts, prose: false), Pair(a: "", b: "\n\n"))
        check("ChatGPT 里自己打了“Ask ChatGPT”（不在 placeholder 段落里）：不算空的", gpt(gptEmpty, at: 11, parts: [("Ask ChatGPT", true, false)]), false)
        check("ChatGPT 里打了 hello：不算空的，一句话前面补空格", gptPasted("hello\n", at: 5, parts: [("hello", true, false)], block: false, text: "world"), Pair(a: " ", b: ""))
        check("ProseMirror 里提示段落之外还有字：不算空的", gpt("Ask ChatGPT\nabc\n", at: 0, parts: [("Ask ChatGPT", true, true), ("abc", true, false)]), false)
        check("placeholder 段落的字和全文开头就对不上：不算空的", gpt("Hello\n", at: 0, parts: gptParts), false)
        // Another ChatGPT input box (tested): the placeholder paragraph reports only the first 14 characters of the placeholder, the full text is complete
        check("placeholder 段落只报了提示文字的开头（描述也一样）：算空的",
              gpt("Where should we start today?\n", at: 0, parts: [("Where should w", true, true)], label: "Where should w"), true)
        check("输入框没有描述、或者全文不以描述开头：不往下读，照旧当有字",
              [gpt(gptEmpty, at: 0, parts: gptParts, label: nil), gpt(gptEmpty, at: 0, parts: gptParts, label: "Message ChatGPT")], [false, false])
        check("全文有两段（中间换行）：不算空的", gpt("Ask ChatGPT\nabc\n", at: 0, parts: gptParts), false)
        check("读不到各段字（超时）：不算空的", gpt(gptEmpty, at: 0, parts: nil), false)
        // Reading the text runs (cross-process, at most 0.12 s, before ⌘V): only for fields that look empty, not ones with typed text; runs are read only once
        func walks(_ value: String, at caret: Int = 0, classes: [String], label: String? = "Ask ChatGPT") -> Int {
            var n = 0
            _ = AX.showsOnlyPlaceholder(value: value, caret: caret, placeholder: nil, parts: { n += 1; return nil },
                                        classes: { classes }, label: { label })
            return n
        }
        let prose = ["ProseMirror"], larkClass = [AX.larkEditorClass]
        check("要不要往下读各段字：ChatGPT 空输入框读一次；ChatGPT 打了字（一行、几行）、空的、别的输入框一行字都不读",
              [walks(gptEmpty, classes: prose), walks("hello\n", at: 5, classes: prose), walks("Ask ChatGPT\nabc\n", classes: prose),
               walks("\n", classes: prose), walks("hello", classes: []), walks("hello\n", at: 5, classes: ["tiptap", "ProseMirror"], label: "Prompt")],
              [1, 0, 0, 0, 0, 0])
        check("要不要往下读各段字：飞书空输入框（群聊、和自己的会话）读一次，打了字再换行的（字后面有零宽空格）不读",
              [walks(larkEmpty, at: 23, classes: larkClass), walks(selfEmpty, at: 32, classes: larkClass),
               walks("abc\u{200B}\n\u{200B}\n\u{200B}\n\u{200B}", at: 5, classes: larkClass)], [1, 1, 0])
        // 飞书 with text already: as usual
        check("飞书里已经有字：整块照常空一行", pasted("看一下这个\n\u{200B}", at: 5, parts: [("看一下这个", true), ("\u{200B}", true)]), Pair(a: "\n\n", b: ""))
        check("飞书里已经有中文：一句话不补空格", pasted("看一下这个\n\u{200B}", at: 5, parts: [("看一下这个", true), ("\u{200B}", true)], block: false, text: "好的"), none)
        check("飞书里已经有英文：一句话补一个空格", pasted("Hello\n\u{200B}", at: 5, parts: [("Hello", true), ("\u{200B}", true)], block: false, text: "world"),
              Pair(a: " ", b: ""))
        // Zero-width characters aren't text
        check("只有零宽空格：前后都不补", pasted("\u{200B}", at: 1), none)
        check("BOM、词连接符：前后都不补", pasted("\u{FEFF}\u{2060}", at: 1), none)
        check("光标后面是零宽空格加换行：后面不补", pasted("你好\n\n\u{200B}", at: 4), none)
        check("光标后面是零宽空格加字：后面空一行", pasted("\u{200B}后面的字", at: 0), Pair(a: "", b: "\n\n"))
        check("光标前面是字加零宽空格：前面空一行", pasted("前面的字\u{200B}", at: 5), Pair(a: "\n\n", b: ""))
        check("一句话：零宽空格不挡着补空格", pasted("Hello\u{200B}", at: 6, block: false, text: "world"), Pair(a: " ", b: ""))
        // Newlines: \r\n same as \n
        check("光标前面是字加 \\n：补一个换行", pasted("abc\n", at: 4), Pair(a: "\n", b: ""))
        check("光标前面是字加 \\r\\n：一样补一个换行", pasted("abc\r\n", at: 5), Pair(a: "\n", b: ""))
        check("光标后面是 \\r\\n：后面不补", pasted("abc\r\ndef", at: 3), Pair(a: "\n\n", b: ""))
        // Native fields that report AXPlaceholderValue
        check("提示文字就是全文（iMessage）：当成空的", pasted("iMessage", at: 8, placeholder: "iMessage"), none)
        check("有提示文字、全文是别的：照常", pasted("在吗", at: 2, placeholder: "iMessage"), Pair(a: "\n\n", b: ""))
        check("空的输入框（全文是空的）：前后都不补", pasted("", at: 0, placeholder: "iMessage"), none)
        // Deleting the previous how-to-read note: search the verbatim text (rawBefore); a note with zero-width characters inside
        // or after it isn't recognized and isn't deleted (stripping them and then counting backspaces wouldn't match the field)
        let note = L.t("clip.aiNote")
        let prev = "上一段说的话\n\n" + note
        check("读法说明在光标前面：认得出", trailingNote(prev, marker: note).map(isKnownNote) ?? false, true)
        check("读法说明后面夹着零宽空格：不删", trailingNote(prev + "\u{200B}", marker: note).map(isKnownNote) ?? false, false)
        let half = note.count / 2
        let split = String(note.prefix(half)) + "\u{200B}" + String(note.dropFirst(half))
        check("读法说明中间夹着零宽空格：不删", trailingNote("上一段说的话\n\n" + split, marker: note).map(isKnownNote) ?? false, false)
        check("退格后还剩说明开头两个字：补删 2 个", leftoverPrefix("上一段说的话\n\n" + String(note.prefix(2)), of: note), 2)
        check("剩下的字后面夹着零宽空格：不补删", leftoverPrefix("上一段说的话\n\n" + String(note.prefix(2)) + "\u{200B}", of: note), 0)
        let raw = AX.context(text: prev + "\u{200B}", range: CFRange(location: (prev + "\u{200B}").utf16.count, length: 0),
                             beforeLimit: 4000, afterLimit: 0, placeholderOnly: false)
        check("光标前面原样的字留着零宽字符（数退格用）、判断补什么时去掉", [raw.rawBefore.hasSuffix("\u{200B}"), raw.before.hasSuffix("\u{200B}")], [true, false])
        return ok
    }

    /// Reads the focus once in the background (before / after pasting screenshots into unrecognized
    /// web pages), then returns to the main thread. If voided during the read (new content,
    /// a recording started, the user pressed ⌘V again) or the clipboard changed: do nothing (otherwise
    /// a stuck read coming back would paste the previous recording's screenshots onto the new result)
    private func probeWeb(_ next: @escaping (AX.WebImageProbe?) -> Void) {
        let hop = webHop()
        focusQueue.async {
            let probe = AX.webImageProbe()
            DispatchQueue.main.async { [weak self] in self?.finishHop(hop) { next(probe) } }
        }
    }

    /// A hop returns: if it's still alive (not voided, clipboard still this copy) continue; if dead,
    /// stop and switch the clipboard back to the normal copy (otherwise it stays on a screenshot
    /// and the user's next ⌘V pastes an image). New content (a new recording result) is left alone: the clipboard and autoPasting belong to the new one
    /// "Still ours" is pasteboard.changeCount == changeCount: our own rewrites of the
    /// same content update changeCount too, so only another app writing makes them differ
    func finishHop(_ hop: WebHop, _ next: () -> Void) {
        if alive(hop), pasteboard.changeCount == changeCount { next(); return }
        if hop.gen == contentGen { stopWebSequence() }
    }

    /// Screenshots for an unrecognized web page aren't pasted after all (focus changed, voided, recording started):
    /// release auto-paste; if the clipboard is still ours and stopped on a screenshot, switch back to the normal copy
    func stopWebSequence() {
        autoPasting = false
        webProbe = nil
        stepImage = nil
        if mode != .combined, mode != .none, pasteboard.changeCount == changeCount { writeCombined() }
    }

    /// One cross-thread "continue pasting": the void ID and clipboard version at departure; continue only if they're the same on return
    /// The void ID, content generation and check ID at departure (no changeCount: it also changes when we rewrite the same content, see contentGen)
    struct WebHop: Equatable { let id: Int; let gen: Int; let verify: Int }
    func webHop() -> WebHop { WebHop(id: readWaitID, gen: contentGen, verify: webVerifyID) }
    func alive(_ h: WebHop) -> Bool { h.id == readWaitID && h.gen == contentGen && h.verify == webVerifyID }

    /// After pasting screenshots into an unrecognized web page: after a while (upload previews take time, slow ones several
    /// seconds) read around the focus and compare with before. More images, changed focused text (GitHub's upload markers),
    /// a taller field or surroundings, a moved cursor (images Chrome inserts into contenteditable
    /// are invisible in the Accessibility tree, and a field at max height doesn't grow): it went in;
    /// no change at 1.5, 3.5 and 6.5 s: hint "may not have pasted". Unreliable reads (focus
    /// changed, read timeout) and voided checks (new content, recording started) don't hint.
    /// Went in / no change all three times: remembered for this site (WebImageMemory decides from
    /// it next time whether to label "image N" and paste images); unreliable or voided ones aren't
    private func verifyWebImages(_ t: PasteTarget) {
        guard let before = webProbe else { return }
        webProbe = nil
        let files = t.files
        let id = webVerifyID
        let host = webHost, started = webSequenceAt
        let delays = [1.5, 2.0, 3.0]
        func check(_ attempt: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
                guard let self, self.webVerifyID == id else { return }
                self.focusQueue.async {
                    let after = AX.webImageProbe()
                    // Before recording the result, check it's still the same site (after 1 minute the URL is no
                    // longer read on a timer; after switching tabs and pressing ⌘V, host may be the previous site)
                    let nowHost = AX.focusedWebURL()?.host
                    DispatchQueue.main.async {
                        guard self.webVerifyID == id else { return }
                        let step = Self.webVerifyStep(AX.webImagesLanded(before: before, after: after), last: attempt + 1 >= delays.count)
                        if let ok = step.remember, let host, let nowHost,
                           Self.webMemoryRecordable(ok: ok, host: host, nowHost: nowHost, typedAt: self.userInputAt, startedAt: started) {
                            self.rememberWebImages(host, ok: ok)
                        }
                        switch step {
                        case .landed, .uncertain: return
                        case .again: check(attempt + 1)
                        case .missed: self.webImagesHint(L.t("paste.imagesMissed"), files)
                        }
                    }
                }
            }
        }
        check(0)
    }

    /// What to do with one result of the post-paste screenshot check (pure function, for self-checks)
    enum WebVerifyStep: Equatable {
        case landed, uncertain, again, missed
        /// What goes into WebImageMemory: went in true, no change all three times false; unreliable reads and "look again" aren't recorded
        var remember: Bool? { self == .landed ? true : self == .missed ? false : nil }
    }
    /// Whether this check's result may be recorded (pure function, for self-checks): still the same
    /// site; a "yes" also requires that the user didn't type after the screenshots were pasted —
    /// "went in" is judged partly from length and cursor changes, which typing also causes (a site that can't
    /// take images would be recorded as able). "No" means no change all three times, typing doesn't affect it
    static func webMemoryRecordable(ok: Bool, host: String, nowHost: String, typedAt: CFAbsoluteTime, startedAt: CFAbsoluteTime) -> Bool {
        guard WebImageMemory.key(host) == WebImageMemory.key(nowHost) else { return false }
        return !ok || typedAt < startedAt
    }

    static func webVerifyStep(_ landed: Bool?, last: Bool) -> WebVerifyStep {
        switch landed {
        case .some(true): return .landed
        case .none: return .uncertain
        case .some(false): return last ? .missed : .again
        }
    }

    /// Whether this site takes screenshots: this Mac's own results (WebImageMemory) first, then the crowd-sourced list (PasteDomains); nil if neither (first try)
    static func knownImages(_ host: String) -> Bool? { WebImageMemory.lookup(host) ?? PasteDomains.lookup(host) }

    /// Remembers whether this site takes images. If the clipboard still holds this copy and the site
    /// is still in front, swap in a copy per the new result (so the next ⌘V gets the right version:
    /// "image N" labels where images paste, text only where they don't; otherwise the system keeps serving the text it cached the first time)
    private func rememberWebImages(_ host: String, ok: Bool) {
        WebImageMemory.record(host, ok: ok)
        PasteDomains.report(host, landed: ok)   // reported only with "Help improve" on, see PasteDomains
        if focusKey == host { rewriteIfNeeded() }
    }

    /// Single-line fields (the no-images version): screenshots not pasted, said only once per content
    private func webTextNotice() {
        guard !webTextHinted else { return }
        webTextHinted = true
        webImagesNotPasted()
    }

    /// Screenshots really weren't pasted (single-line field, focus unreadable, field changed midway):
    /// say so, with a button that selects these screenshots in Finder (just drag them into the field)
    private func webImagesNotPasted() {
        webImagesHint(L.t("paste.imagesNotPasted"), targets.first { $0.name == Clipboard.webTargetName }?.files ?? [])
    }

    private func webImagesHint(_ text: String, _ files: [URL]) {
        guard !files.isEmpty else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                PillController.shared.notice(text, tag: Self.webImagesNoticeTag, action: L.t("paste.showImages"),
                                             icon: "photo.on.rectangle", seconds: 10, urgent: true) {
                    NSWorkspace.shared.activateFileViewerSelecting(files)
                }
            }
        }
    }

    /// Recording started: void the unfinished "did the screenshots go in" checks and the hop still running in
    /// the background (called by PasteCheck.cancel; the hop stops on return and switches the clipboard back)
    func cancelWebChecks() { webVerifyID += 1 }

    // For self-checks (--web-paste-check, with a private pasteboard): load content, stop on the k-th screenshot, report the current state
    func testLoad(agentText: String, targets: [PasteTarget]) {
        contentGen += 1
        voidSequence()
        self.agentText = agentText
        self.targets = targets
        writeCombined(transient: false)
    }
    func testEnterImageStep(_ t: PasteTarget, _ k: Int) {
        autoPasting = true
        writeStep(t, k, image: Data([0x89, 0x50, 0x4E, 0x47]))
    }
    /// We rewrite the same content ourselves (removing the added spaces after pasting and swapping copies on app switches both work this way)
    func testRewrite() { writeCombined() }
    /// Debugging (--paste-preview): load one recording's content as if front were frontmost
    /// (focusKey: the browser's domain / an online doc / an editor's AI chat box).
    /// No monitors, no focus timer
    func previewLoad(agentText: String, larkData: Data?, targets: [PasteTarget], rich: Clipboard.Rich?, front: String, focusKey: String?) {
        contentGen += 1
        voidSequence()
        testFrontBundleID = front
        self.focusKey = focusKey
        self.agentText = agentText
        self.larkData = larkData
        self.targets = targets
        self.rich = rich
        richCache = [:]
        writeCombined(transient: false)
    }
    /// The paste target name the frontmost app would get now (nil: the agent version / rich)
    var currentTargetName: String? { target(for: frontBundleID)?.name }
    /// Act as if focus were in a single-line field (without reading AX): the clipboard text is joined into one line
    func testOneLine(_ on: Bool) { oneLine = on; writeCombined() }
    /// Act as if ⌘V was just pressed (without pressing it): only reads after this count for this paste
    func testMarkPaste() { lastPasteAt = CFAbsoluteTimeGetCurrent(); readTypesSincePaste = [] }
    /// Loads content with screenshots (including a rich version)
    func testLoad(agentText: String, rich: Clipboard.Rich) {
        contentGen += 1
        voidSequence()
        self.agentText = agentText
        self.targets = []
        self.rich = rich
        richCache = [:]
        writeCombined(transient: false)
    }
    var isCombined: Bool { mode == .combined }
    var isAutoPasting: Bool { autoPasting }

    /// Auto sequential paste of piece k: the previous piece was read and pasted, so switch to this one and press ⌘V again; once it's read, go on to the next
    /// (0.15 s after text is read; after an image file is read the app still has to read the file and build an
    /// image block, so 0.5 s. With no read signal, the old fixed delays: 0.6 s for text, 1.2 s for images).
    /// Unrecognized web pages: from the 2nd screenshot on, check in the background before each one that focus is still the
    /// field the first went into (not single-line, not a password field); if it changed, stop and say the rest weren't pasted
    private func autoStep(_ t: PasteTarget, _ k: Int) {
        guard pasteboard.changeCount == changeCount,
              mode == (k == 1 ? .combined : .step(t.name, k - 1)) else { autoPasting = false; return }
        guard k < t.steps.count, isFront(t) else {
            autoPasting = false
            writeCombined()
            if k >= t.steps.count, Clipboard.pastesWebImages(t.name) { verifyWebImages(t) }
            return
        }
        guard case .image(let url) = t.steps[k] else { pasteStep(t, k); return }
        // One screenshot for an unrecognized web page: convert it to PNG in the background and, from
        // the 2nd on, check the focus (role and focus only, no image counting), then paste on return
        let hop = webHop()
        let checkFocus = k > 1
        let expected: Mode = k == 1 ? .combined : .step(t.name, k - 1)
        imageQueue.async {
            let now = checkFocus ? AX.webImageProbe(full: false) : nil
            let png = Self.pngData(url)
            DispatchQueue.main.async { [weak self] in
                self?.finishHop(hop) {
                    guard let self else { return }
                    guard self.mode == expected, self.isFront(t) else { self.stopWebSequence(); return }
                    guard let png, !checkFocus || AX.webStepVerdict(before: self.webProbe, now: now) == .paste else {
                        self.stopWebSequence()
                        self.webImagesNotPasted()
                        return
                    }
                    self.pasteStep(t, k, image: png)
                }
            }
        }
    }

    /// Converts a screenshot to PNG (ImageIO, not via NSImage / TIFF: one screenshot as TIFF is over 20 MB). Call in the background
    static func pngData(_ url: URL) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, image, nil)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }

    private func pasteStep(_ t: PasteTarget, _ k: Int, image: Data? = nil) {
        if image != nil { lastImageField = webProbe?.focus ?? webFocusAtPaste }
        writeStep(t, k, image: image)
        let pressed = CFAbsoluteTimeGetCurrent()
        AX.pressPaste()
        let isFiles: Bool
        switch t.steps[k] { case .files, .image: isFiles = true; case .text: isFiles = false }
        afterRead(since: pressed, margin: isFiles ? 0.5 : 0.15, maxWait: isFiles ? 1.2 : 0.6) { [weak self] in
            self?.autoStep(t, k + 1)
        }
    }

    /// Waits for the clipboard content to be read after since, then runs next margin seconds later; waits at most maxWait seconds.
    /// If no signal comes (content already read earlier, the system used its cache) falls back to the old fixed wait, so never slower than before.
    /// requireRead: if not read by the deadline, don't run next yet (blind paste, see continueSequence); auto-continue pauses (autoPasting released,
    /// the user's own ⌘V still completes both steps, see handleKey). A slow app that reads
    /// while PasteCheck is still watching (which takes back the "didn't paste" hint):
    /// if the same app is still frontmost and the clipboard still holds this copy (next checks
    /// itself), keep pasting; otherwise the text would be in and the screenshots not, with no hint.
    /// If the user pressed ⌘V themselves (handleKey starts another afterRead, readWaitID changes), leave it
    private func afterRead(since: CFAbsoluteTime, margin: Double, maxWait: Double, requireRead: Bool = false, _ next: @escaping () -> Void) {
        readWaitID += 1
        let id = readWaitID
        blindPending = requireRead
        var fired = false, read = false
        // Voided (voidSequence: new content, a recording started, or an app switch after a blind paste): don't continue
        let fire = { [weak self] in
            guard let self, !fired, self.readWaitID == id else { return }
            fired = true
            if requireRead { self.blindPending = false }
            next()
        }
        if genuineReadAt >= since {
            DispatchQueue.main.asyncAfter(deadline: .now() + margin, execute: fire)
            return
        }
        waitingRead = { read = true; DispatchQueue.main.asyncAfter(deadline: .now() + margin, execute: fire) }
        DispatchQueue.main.asyncAfter(deadline: .now() + maxWait) { [weak self] in
            guard let self else { return }
            guard requireRead, !read else {
                if self.readWaitID == id { self.waitingRead = nil }
                fire()
                return
            }
            guard self.readWaitID == id else { return }
            self.autoPasting = false
            let lateUntil = since + PasteCheck.blindWatchSeconds
            self.waitingRead = { [weak self] in
                guard let self, self.readWaitID == id, CFAbsoluteTimeGetCurrent() < lateUntil else { return }
                read = true
                self.autoPasting = true
                DispatchQueue.main.asyncAfter(deadline: .now() + margin, execute: fire)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, lateUntil - CFAbsoluteTimeGetCurrent())) { [weak self] in
                if self?.readWaitID == id, !read { self?.waitingRead = nil; self?.blindPending = false }
            }
        }
    }

    /// Voids pending continuations (a two-step paste's attachments, a sequential paste's next piece,
    /// including late reads after a blind paste): on new content (set), a new recording (PasteCheck.cancel),
    /// or an app switch after a blind paste. It used to rely on readWaitID alone, and
    /// after new content a clipboard tool's read would paste the previous screenshots
    func voidSequence() {
        readWaitID += 1
        webVerifyID += 1
        waitingRead = nil
        blindPending = false
        autoPasting = false
    }

    /// item: which copy was read (the normal-state one; nil for a piece of a sequential paste)
    private func noteRead(_ item: NSPasteboardItem? = nil, type: NSPasteboard.PasteboardType? = nil) {
        let now = CFAbsoluteTimeGetCurrent()
        readAt = now   // whoever read it: once read, the system has cached it (see prepareForPaste)
        // Normal state: reads of the unmarked copy or of an old, replaced copy don't count (see genuineReadAt)
        if mode == .combined, !transientContent || item !== combinedItem { return }
        genuineReadAt = now
        if let type, now >= lastPasteAt, readTypesSincePaste.count < 8 { readTypesSincePaste.append(Self.readTypeName(type)) }
        if let w = waitingRead { waitingRead = nil; w() }
    }

    /// Piece k of a sequential paste (k ≥ 1; piece 0 is the text provided in the normal state)
    /// Content is provided at paste time (the moment it's read we know this piece went in, see afterRead) and marked as transient
    private func writeStep(_ t: PasteTarget, _ k: Int, image: Data? = nil) {
        let pb = pasteboard
        pb.clearContents()
        fileForItem = [:]
        var items: [NSPasteboardItem] = []
        switch t.steps[k] {
        case .text:
            let item = NSPasteboardItem()
            item.setDataProvider(self, forTypes: [.string])
            items = [item]
        case .files(let urls):
            for url in urls {
                let item = NSPasteboardItem()
                item.setDataProvider(self, forTypes: [.fileURL])
                fileForItem[ObjectIdentifier(item)] = url
                items.append(item)
            }
        case .image:
            // PNG only (tested, Chrome takes it): TIFF would need converting on the spot and is over 20 MB
            stepImage = image
            let item = NSPasteboardItem()
            item.setDataProvider(self, forTypes: [.png])
            items = [item]
        }
        for item in items { item.setData(Data(), forType: Self.transientType) }
        pb.writeObjects(items)
        mode = .step(t.name, k)
        changeCount = pb.changeCount
        scheduleRestore()
    }

    /// Step two: the attachment files
    private func writeFiles(_ t: PasteTarget) {
        affix = ("", "")
        let pb = pasteboard
        pb.clearContents()
        pb.writeObjects(t.files as [NSURL])
        mode = .files(t.name)
        changeCount = pb.changeCount
        scheduleRestore()
    }

    /// In case auto-continue breaks off (app switched midway, etc.), restore after one minute
    private func scheduleRestore() {
        restoreWork?.cancel()
        let mode = self.mode
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mode == mode, pasteboard.changeCount == self.changeCount else { return }
            self.writeCombined()
        }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    /// Acts only when a two-step paste target is frontmost and the key pressed is ⌘V
    private func handleKey(_ e: NSEvent) {
        let isPaste = e.charactersIgnoringModifiers?.lowercased() == "v" && e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        if !isPaste, e.cgEvent?.getIntegerValueField(.eventSourceUserData) != AX.syntheticTag { userInputAt = CFAbsoluteTimeGetCurrent() }
        guard !autoPasting else { return }
        guard pasteboard.changeCount == changeCount else {
            reset()   // clipboard replaced by other content, stop tracking
            return
        }
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard e.charactersIgnoringModifiers?.lowercased() == "v", mods == .command,
              let t = target(for: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else { return }
        if t.name == Clipboard.webTextTargetName, mode == .combined { webTextNotice(); return }   // single-line field: screenshots not pasted, say so
        guard !t.files.isEmpty else { return }
        if Clipboard.pastesWebImages(t.name) {
            // The focus at the moment of ⌘V: read in the background (the other app is about to ask for the clipboard,
            // asking it on the main thread would hang). Same queue as later focus reads, so the first read returns first
            webFocusAtPaste = nil
            focusQueue.async { [weak self] in
                let f = AX.focusedElement()
                DispatchQueue.main.async { self?.webFocusAtPaste = f }
            }
        }
        // The user pressed ⌘V once, which pasted the first text piece: paste the rest (images, later pieces) automatically
        if mode == .combined { continueSequence(t, lookBack: 0.3) }
    }

    // MARK: - NSPasteboardItemDataProvider

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if case .step(let name, let k) = mode {
            // Piece k of a sequential paste
            guard let t = targets.first(where: { $0.name == name }), k < t.steps.count else { return }
            switch t.steps[k] {
            case .text(let s): item.setString(s, forType: .string)
            case .files: if let url = fileForItem[ObjectIdentifier(item)] { item.setString(url.absoluteString, forType: .fileURL) }
            case .image: if let data = stepImage { item.setData(data, forType: .png) }
            }
            noteRead()
            return
        }
        guard mode == .combined else { return }
        switch type {
        case Self.customDataType:
            item.setData(larkData ?? Data(), forType: type)
            // Chromium / Electron apps read this type every time they list "which formats are on the clipboard" (not a paste): only counts as read while 飞书 is frontmost
            guard Clipboard.larkApps.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "") else { return }
        case .html, .rtfd:
            if richCache[type] == nil { richCache[type] = type == .html ? rich?.html.data(using: .utf8) : rich?.rtfd }
            item.setData(richCache[type] ?? Data(), forType: type)
        case .string:
            if writtenRich, let rich {
                item.setString(affix.0 + (oneLine ? SessionWriter.oneLine(rich.plainText) : rich.plainText) + affix.1, forType: .string)
                providedKey = "rich"
            } else {
                let t = target(for: frontBundleID)
                if let t, !Clipboard.pastesWebImages(t.name), case .text(let first)? = t.steps.first {
                    item.setString(first, forType: .string)       // sequential paste: the first text piece
                } else {
                    let text = t.map { dropFooter ? Self.withoutAINote($0.text) : $0.text } ?? (dropFooter ? Self.withoutFooter(agentText) : agentText)
                    item.setString(affix.0 + (oneLine ? SessionWriter.oneLine(text) : text) + affix.1, forType: .string)
                }
                providedKey = t.map { "target:" + $0.name } ?? "agent"
            }
        default:
            return
        }
        noteRead(item, type: type)
        // The system caches provided content: switching to an app that needs different content swaps in a new copy (see activationObserver).
        // No timed rewrites after each read: clipboard managers and apps that keep reading
        // the clipboard would read nonstop, turning it into a clipboard rewrite every second
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}
}

extension String {
    func trimmingTrailingWhitespace() -> String {
        var s = self
        while let c = s.last, c.isWhitespace { s.removeLast() }
        return s
    }
}

/// The first time text with action lines is pasted into an agent (the agent version: Claude,
/// ChatGPT, Cursor, Claude Code in a terminal…), the pill explains once what those lines are:
/// "'Pointing at…' in the text is where you just pointed; the AI will open the screenshot" + "Got it".
/// Recorded once actually shown (no need to wait for "Got it"), never again after that.
/// Shown once even to people who saw the demo in onboarding (the "Talk and point"
/// step): they watched it while practicing, maybe days ago, and the time to explain is
/// when they see these lines in their own text and don't know what they are; said only once, very little disruption
/// (pasted into Claude, the text had "> Pointing at …" lines and it wasn't clear what they were)
enum ActionLineTip {
    static let key = "actionLineTipShown"
    static let tag = 7_310
    /// Self-checks swap in in-memory settings
    nonisolated(unsafe) static var settings: UserDefaults = .standard

    /// The text has action lines (starting with "> ", with times in parentheses, see Contribute.actionKey)
    static func hasActionLines(_ text: String) -> Bool {
        text.components(separatedBy: "\n").contains { line in
            guard line.hasPrefix("> ") else { return false }
            let k = Contribute.actionKey(line)
            return k.shot != nil || k.time != nil
        }
    }

    /// Only said for these verdicts of the paste check (PasteCheck): pasted (text / changed / read), in a terminal (unreadable; if it pasted, it pasted),
    /// sent with Return (sent). Didn't go in (missed), unreadable, focus moved, app switched: not said and not recorded as said, try again next time
    static let shownVerdicts: Set<String> = PasteCheck.landedVerdicts.union(["terminal", "sent"])

    /// Called after an auto-paste once the check finds it went in (AppDelegate): agentVersion is PasteController.lastPastedAgentVersion at the time of ⌘V
    @MainActor static func pasted(_ text: String, agentVersion: Bool) {
        guard agentVersion, !settings.bool(forKey: key), hasActionLines(text) else { return }
        // Shown after "Pasted into Claude"; not dismissed while the mouse is over it (undoable's hold). Tapping "Got it" needs no action
        PillController.shared.undoable(L.t("tip.actionLine"), tag: tag, action: L.t("tip.gotIt"), icon: "camera.fill", seconds: 10,
                                       onShow: { settings.set(true, forKey: key) }, wrap: true) { "" }
    }
}
