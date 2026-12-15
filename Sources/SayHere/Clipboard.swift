import AppKit
import AVFoundation

/// 把整理结果放进剪贴板。粘贴时按目标 App 给出不同内容：
/// - 终端、编辑器 / IDE（VS Code 系的编辑区、JetBrains、Xcode、Zed、Sublime Text 这类代码编辑器）、已知的 Agent App
///   （Claude 桌面版——故意给路径版，省 token；ChatGPT 的 Work 模式）：纯文本，给 Agent 的完整版，截图和录屏是可点开的绝对路径
///   （见 keepsAgentVersion）。
/// - 认不出的原生 App（下面哪张表都没有的：备忘录、Pages、Word、TextEdit、Bear、Obsidian……）：给人看的图文版，
///   和微信一样是 HTML + RTFD + 纯文本（产品决定，2026-12-01：“认不出的 App 应该默认粘贴图文混排”）。
///   只读纯文本的输入框拿到的是只有说的话的那一份（没有操作描述、没有路径、不标“图N”：图贴不进去，标了反而让人找图），
///   只有操作、没说话的录制给标了“图N”的操作描述（见 Rich.plainText）。以前给的是带路径的 Agent 版，人看不懂、别的电脑打不开。
/// - Lark 聊天框：读 Lark 输入框自己的格式（Chromium web custom data 里的 application/x-editor-kit-fragment），
///   得到给人看的图文版——只有说的话和截图（人看图就明白，不再写“点击（Lark）”这类操作描述），末尾是录屏视频。
///   图片/视频标为“待上传”（INITIAL）并给出本地路径，Lark 粘贴时会自己读取并上传。
/// - 微信、QQ、iMessage（实测输入框支持图文混排）：给人看的图文版，HTML（图片内嵌为 data URI）+ RTFD（图片作为附件），
///   一次 ⌘V 就是“话、图、话、图”。实测微信读 HTML，QQ 读 HTML / RTFD，iMessage 读 RTFD。
/// - 只支持“文字 + 附件”的（Slack、ChatGPT 等）：一次粘贴要么是文字要么是文件，图片只能作为附件。
///   所以第一次 ⌘V 给文字，随即把剪贴板换成附件文件，第二次 ⌘V 添加附件，之后剪贴板恢复原样。自动粘贴时两次都替用户按好。
///   （聊天软件：给人看的文字，句末标“（图N）” + 截图和录屏，录屏超过该软件的附件大小上限就不带；
///    ChatGPT：保留操作描述并标“图N” + 截图，它读不到本地文件、也看不了视频）
///
/// - 认不出的网页（浏览器里不是下面哪个已知网站、不是在线文档、不是本机网址）：网页读不到本机文件，不给路径——
///   文字和云端 AI 对话一样（操作标“图N”），截图在文字之后一张一张贴，贴完核对，没贴进去在胶囊上提示（见 webTargetName）。
///
/// HTML / RTFD 只在拿图文混排版的 App 在前台时才放进剪贴板（切换 App 时剪贴板跟着换，见 wantsRich）：
/// Claude 等输入框会优先读 HTML（就拿不到带路径的版本了），Lark 聊天框读 HTML 会丢掉所有图片。
enum Clipboard {
    /// - Parameter session: session.md 的内容；dir：会话目录（找截图、录屏）
    static func copy(session text: String, dir: URL) async {
        let c = await contents(session: text, dir: dir)
        await MainActor.run { PasteController.shared.set(agentText: c.agentText, larkData: c.lark, targets: c.targets, rich: c.rich) }
    }

    /// 一次录制要放进剪贴板的几样东西（copy 和调试的 --paste-preview 共用）
    struct Contents { var agentText: String; var lark: Data?; var targets: [PasteTarget]; var rich: Rich? }
    static func contents(session text: String, dir: URL) async -> Contents {
        // 文件末尾的换行不要：贴进输入框后光标后面会多出一个空行
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 纯语音（没有截图）就只给文字。按解析出的截图判断（新格式的路径不带反引号，不能按字面找 “.jpg`”）。
        // 也走 PasteController：自动粘贴进已经有字的输入框时，要按光标前后补空格 / 空行
        let blocks = parse(text)
        let images = blocks.flatMap { $0.compactMap(\.image) }
        guard !images.isEmpty else { return Contents(agentText: text, lark: nil, targets: [], rich: nil) }
        let lark = await larkFragment(blocks, dir: dir)
        return Contents(agentText: text, lark: lark, targets: pasteTargets(blocks, dir: dir), rich: Rich(blocks: blocks))
    }

    // MARK: - 图文混排（微信、QQ、iMessage、Outlook、邮件）

    /// 输入框支持图文混排、实测能用 HTML / RTFD 一次粘贴“话、图、话、图”的 App
    /// （Outlook、邮件、Superhuman 读 HTML：内嵌的图片能贴进来，本地文件路径的图片会被丢掉）
    static let richApps: Set<String> = Obf.set([
        "OMl83x6kUek82XzzDiX8cC71aYAO",  // com.tencent.xinWeChat
        "OMl83x6kUek82XzzBz0=",  // com.tencent.qq
        "OMl83wuxT+Y8mUWyFCX+Qhj7Ug==",  // com.apple.MobileSMS
        "OMl83weoXPg2xGe7AmLdUj/abo4R",  // com.microsoft.Outlook
        "OMl83wuxT+Y8mWW8HyA=",  // com.apple.mail
        "OMl83xm0T+8r332wFyK8QifTYpUIvkE=",  // com.superhuman.electron
    ])

    /// 已知的 Agent / 写代码的 App（终端、VS Code 系编辑器、ChatGPT 在别的表里）：Claude 桌面版、Xcode、Zed。
    /// Claude 桌面版故意给带路径的版本（它读得到本机文件，省 token）。语气分类也用这张表（ToneCategory.of → agent）
    static let agentApps: Set<String> = Obf.set([
        "OMl83wuvS+Ir2Hi0FWLxSyrDZYQcvl3+LNRzuQks",  // com.anthropic.claudefordesktop
        "OMl83wuxT+Y8mWypWBTxSC/T",  // com.apple.dt.Xcode
        "P8Nn3xCkW6QD0mw=",  // dev.zed.Zed
        "P8Nn3xCkW6QD0mzwJj73USLTdg==",  // dev.zed.Zed-Preview
    ])
    /// 代码编辑器、IDE、终端（ideApps / terminalApps 之外的）：写的多半是给 Agent 的提示、代码注释、命令，照旧给带路径的版本。
    /// 小写比较：完全一样，或者后面接着“.”“-”（com.google.android.studio-EAP 这种预览版也认）；以“.”结尾的是前缀。
    /// 没列进来的开发工具按 App Store 分类兜底（developer-tools，见 keepsAgentVersion）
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
    /// App Store 里的“开发工具”分类（Info.plist 的 LSApplicationCategoryType）：VS Code、Cursor、Claude、Codex、Xcode、Warp、Antigravity 都是
    static let developerToolsCategory = Obf.s("K9NznQOiEespxyW+Fzj3QCTEeM8etFn/JchoqBRx9lgU6kI=")  // public.app-category.developer-tools
    /// 装着的 App 的分类（读它包里的 Info.plist，不碰对方进程）。粘贴时（对方等着要内容）也要用，按 bundle ID 记住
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

    /// 认不出的 App（哪个粘贴目标都没认上，PasteController.target(for:) 是 nil）也照旧拿给 Agent 的完整版（带路径）的：
    /// 终端、VS Code 系编辑器（焦点在 AI 对话框时有自己的目标，在编辑区、集成终端里走到这里）、代码编辑器、已知的 Agent App、
    /// ChatGPT（Work 模式是本机 Agent，target(for:) 故意返回 nil）、浏览器（读不出网址、本机网址：说不准是哪个网页，可能是本机 Agent 的网页界面）、
    /// 飞书（聊天框读它自己的格式 larkData，云文档另有判断）、浏览器装成 App 的网页（Chrome / Safari 的网页 App，没实测过，先照旧）、
    /// Say Here 自己（向导、反馈窗口）、没有 bundle ID 的；App Store 分类是开发工具的（没列进表的 IDE、终端、Agent App 兜底；
    /// Loom、Wispr Flow 这类也报这个分类的只是保持旧行为）；画布、远程桌面（BlindPaste.canvas / remote：Keynote、Excel、Figma、
    /// 虚拟机……，以及设计、修图、剪辑、音乐分类的 App；HTML 里的图会贴成画布上的对象，远程桌面贴的是另一台电脑）。其余的（备忘录、Pages、Word、Obsidian……）给图文混排版。
    /// category：这个 App 的 LSApplicationCategoryType（nil：按 bundle ID 去读；自检传写好的）
    static func keepsAgentVersion(_ bundleID: String, category: String? = nil) -> Bool {
        let b = bundleID
        if b.isEmpty || b.hasPrefix("here.say.") || terminalApps.contains(b) || ideApps.contains(b) || agentApps.contains(b)
            || isCodeEditor(b) || chatGPTApps.contains(b) || browsers.contains(b) || ToneCategory.isWebApp(b) || larkApps.contains(b)
            || BlindPaste.isCanvasOrRemote(bundleID: b) { return true }
        let c = category ?? appCategory(b) ?? ""
        return c == developerToolsCategory || BlindPaste.deniedCategories.contains(c)
    }

    /// 最前面的 App 拿不拿图文混排版（HTML + RTFD + 纯文本）。hasRich：这次有截图（纯语音只有文字，不用）；
    /// target：PasteController.target(for:) 挑中的粘贴目标名（两步粘贴的聊天软件、AI、网页版……），nil = 哪个都没认上。
    /// 图文混排的 App（微信等）、焦点在在线文档里的（飞书云文档、浏览器里的 Google Docs）照旧；
    /// 认不出的原生 App 默认也给（产品决定，2026-12-01），终端、编辑器、Agent App 这些照旧给带路径的版本（keepsAgentVersion）
    static func wantsRich(bundleID b: String, hasRich: Bool, target: String?, focusKey: String?, category: String? = nil) -> Bool {
        guard hasRich else { return false }
        if richApps.contains(b) || (readsFocus(b) && focusKey == docKey) { return true }
        return target == nil && !keepsAgentVersion(b, category: category)
    }

    /// 给人看的图文版：说的话和截图按原顺序交错（不写“点击”这类操作描述，和 Lark 版一样）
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

        /// 说的话之外的退路：只有操作、一句话都没说的录制（只指了几处）。init(blocks:) 里填，没有就是空的
        var fallback = ""

        /// 只有文字（App 只读纯文本时）
        var plain: String {
            pieces.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined(separator: "\n\n")
        }

        /// 剪贴板里纯文本那一份（只读纯文本的输入框拿到的）：说的话；一句话都没说时是操作描述，后面标“（图N）”（见 actionsText），
        /// 不然贴进去是空的、什么都没有
        var plainText: String { let p = plain; return p.isEmpty ? fallback : p }

        /// 图片直接内嵌（data URI）：本地文件路径在大多数输入框里加载不了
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

        /// RTFD：图片作为附件（iMessage 读这个）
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

    /// 录完时光标在输入框里就直接粘贴进去（默认开）；关掉的话录完只弹出预览卡片、复制到剪贴板，由用户自己粘贴
    static var autoPasteIntoInput: Bool {
        get { UserDefaults.standard.object(forKey: "autoPasteIntoInput") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoPasteIntoInput") }
    }

    /// 粘贴给人看的版本（Slack、Telegram、Notion、Lark 等）时，除了截图，要不要把完整录屏也作为附件带上。
    /// 默认不带：录屏几 MB 到几十 MB，上传慢，多数时候截图就够了。给 Agent 的版本不受影响（录屏路径在读法说明里）
    static var attachVideo: Bool {
        get { UserDefaults.standard.bool(forKey: "attachVideo") }
        set { UserDefaults.standard.set(newValue, forKey: "attachVideo") }
    }

    /// 两步粘贴的目标和各自的内容（文字 + 附件）
    static func pasteTargets(_ blocks: [[Line]], dir: URL) -> [PasteTarget] {
        let images = blocks.flatMap { $0.compactMap(\.image) }
        let video = Storage.videoURL(in: dir)
        let hasVideo = attachVideo && FileManager.default.fileExists(atPath: video.path)
        let videoMB = hasVideo ? Double((try? FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int) ?? 0) / 1_048_576 : 0
        let readable = readableText(blocks)
        // 聊天 / 办公软件：给人看的文字，只有说的话、句子里标“（图N）”；附件 = 截图 + 录屏（不超过该软件的上限时）
        let chats = chatApps.map { app -> PasteTarget in
            let withVideo = hasVideo && videoMB <= app.maxVideoMB && images.count < app.maxFiles
            var t = PasteTarget(name: app.name, bundleIDs: app.bundleIDs,
                                text: readable + (withVideo ? "\n\n" + L.t("clip.withVideo") : ""),
                                files: Array(images.prefix(app.maxFiles)) + (withVideo ? [video] : []), hosts: app.hosts)
            if sequenceApps.contains(app.name) { t.steps = steps(Rich(blocks: blocks), video: withVideo ? video : nil) }
            return t
        }
        // 云端 AI 对话（ChatGPT、Claude、Gemini 等网页版，ChatGPT 桌面版，Cursor 等编辑器的 AI 对话框）：读不到本地文件，
        // 每个操作标出对应的“图N”；附件只放截图（多数模型看不了视频）。
        // ChatGPT 桌面版的 Work 模式是本机 Agent，按 Claude Code 处理（给路径），见 PasteController.target(for:)
        // 读法说明放在最后一句（和给 Agent 的版本一样），输入框里先看到的是自己说的话；连着贴好几次时只留一句，见 autoPaste
        let aiText = numberedText(blocks) + "\n\n" + L.t("clip.aiNote")
        let ais = aiApps.map { PasteTarget(name: $0.name, bundleIDs: $0.bundleIDs, text: aiText, files: Array(images.prefix($0.maxFiles)), hosts: $0.hosts) }
        // 认不出的网页：放在最后，前面哪个都没认上才轮到它（见 PasteController.matches）。截图给图片数据、不给文件地址：
        // 有的浏览器可能把文件地址当成字贴进去（file:///Users/…，正是这次要去掉的）；图片数据在 Chrome 里和文件一样（实测）
        let web = Array(images.prefix(webMaxFiles))
        // 网页版的操作行用“▸ ”开头（不是“> ”）：Linear 这类 Markdown 编辑器把粘贴进来的行首“> ”吞掉（2026-11-30 实测，也不变成引用块），
        // 结尾说明“> 开头的是鼠标操作”就对不上了。“▸”不是哪家编辑器的快捷语法，Linear、GitHub 的评论框都原样留着（同日实测）
        let webAIText = numberedText(blocks, marker: webActionMarker) + "\n\n" + L.t("clip.webNote")
        let webTarget = PasteTarget(name: webTargetName, bundleIDs: [], text: webAIText, files: web,
                                    steps: [.text(webAIText)] + web.map { PasteStep.image($0) })
        // 不标“图N”、结尾不说附了截图的文字：焦点在单行输入框（搜索框）里、这个网站上次截图没贴进去的（贴完说明截图没贴）；
        // 第一次在这个网站贴的也是这份文字，后面照样一张张贴截图，贴完记下能不能贴（见 WebImageMemory）
        let plain = blocks.map { $0.map { marked($0, webActionMarker) }.joined(separator: "\n") }.joined(separator: "\n\n") + "\n\n" + L.t("clip.webNoteNoImages")
        let webText = PasteTarget(name: webTextTargetName, bundleIDs: [], text: plain, files: [])
        let webTry = PasteTarget(name: webTryTargetName, bundleIDs: [], text: plain, files: web,
                                 steps: [.text(plain)] + web.map { PasteStep.image($0) })
        return chats + ais + [webText, webTry, webTarget]
    }

    /// 认不出的网页（以前贴进网页应用时，贴进去的是本机截图路径和“读法见 say.here/agent.md”，网页打不开）。
    /// 浏览器里的网页读不到本机文件，路径没用：文字和云端 AI 对话一样（操作标“图N”，结尾说明“图N 是按顺序附上的第 N 张截图”，人和网页里的 AI 都读得懂），
    /// 截图在文字之后一张一张贴（steps 第一段是文字，只是占位：文字照常走补空格、去掉重复说明那一套，见 PasteController）。
    /// 能不能贴图事先看不出来（2026-11-29 在 Chrome 里实测）：textarea、contenteditable 在辅助功能里都是 AXTextArea；
    /// textarea 收到图片文件什么都不插（网页自己处理粘贴的，比如 GitHub，会收下）；contenteditable 是 Chrome 自己插图，一次只插得进第一张，
    /// 所以一张一张贴。贴完看焦点附近有没有多出图片、焦点里的字有没有变（上传标记），都没有就提示（见 PasteController.verifyWebImages）。
    /// 每张截图贴之前都核对焦点还是同一个输入框（不是单行的、不是密码框），换了就停、提示（见 PasteController.autoStep）。
    /// 单行输入框（搜索框）用 webTextTargetName：不贴图、文字里不标“图N”。
    /// 能不能贴图按网站记在本机（WebImageMemory）：上次贴进去了用 webTargetName；上次没贴进去用 webTextTargetName（只贴文字，说清楚截图没贴）；
    /// 没记过（第一次）用 webTryTargetName：文字不标“图N”，截图照样一张张贴、贴完核对，记下结果
    static let webTargetName = "Web"
    static let webTextTargetName = "WebText"
    static let webTryTargetName = "WebTry"
    static let webMaxFiles = 20
    static func isWebTarget(_ name: String) -> Bool { name == webTargetName || name == webTextTargetName || name == webTryTargetName }
    /// 文字之后一张张贴截图的那两种（上次贴进去了的、第一次试的）
    static func pastesWebImages(_ name: String) -> Bool { name == webTargetName || name == webTryTargetName }

    /// 本机、局域网的地址：可能是本机或内网跑的 Agent 的网页界面，读得到这台 Mac 的文件，照旧给带路径的版本。
    /// localhost、*.localhost、*.local（Bonjour）、*.test、*.internal、*.lan、*.home.arpa，127.0.0.0/8、10/8、172.16/12、192.168/16、
    /// 169.254/16、100.64/10（Tailscale）、0.0.0.0，IPv6 的 ::1、fe80::/10、fc00::/7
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

    /// 浏览器：在这些 App 里按当前网页的域名认粘贴目标（网页版的 Slack、Notion、ChatGPT、Claude……）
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

    /// VS Code 系编辑器：输入焦点在 AI 对话框里时按云端 AI 对话处理（文字 + 截图附件）；在终端（里面可能跑着 Claude Code）、
    /// 代码编辑器里还是给 Agent 的完整版（带路径）。见 AX.ideFocus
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
    /// 终端：辅助功能读到的是整屏文字（光标前是提示符、后面是 Agent 的占位提示），不是一个输入框里的字。
    /// 贴进去时当作空输入框：不补空行、不去删上一段的读法说明（实测 Claude Code 里多出空行；Codex 这种把粘贴内容直接显示在输入框里的，
    /// 按退格删说明还可能删到别的字）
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

    /// 输入焦点在终端里：终端 App，或者编辑器（VS Code 系）里焦点在集成终端。编辑器要读辅助功能树（见 AX.ideFocus），
    /// 不要在按键拦截、开始录制这种不能等的地方调用
    static func focusInTerminal(bundleID: String) -> Bool {
        terminalApps.contains(bundleID) || (ideApps.contains(bundleID) && AX.ideFocus() == .terminal)
    }

    /// 编辑器里焦点在 AI 对话框时，当作“域名”的标记（和网页版共用按域名匹配的逻辑）
    static let ideChatKey = "ide-chat.local"
    /// ChatGPT 桌面版：Work / Codex 模式（本机 Agent，给带路径的版本）时的标记
    static let chatGPTWorkKey = "chatgpt-work.local"
    /// ChatGPT 桌面版，不管哪一版：老版 ChatGPT Classic（com.openai.chat，原生界面）、新版（com.openai.codex，Electron），
    /// 以及以后再换的 bundle ID（多半还在 com.openai. 下面）——OpenAI 的 App 除了浏览器（ChatGPT Atlas）都按 ChatGPT 认。
    /// 用法和集合一样（chatGPTApps.contains(id)）。要不要打开网页辅助功能树不按版本写死，按 App 是不是 Electron / Chromium 内核判断（AX.enableWebAccessibility）
    static let chatGPTApps = OpenAIApps()
    struct OpenAIApps {
        func contains(_ bundleID: String) -> Bool {
            bundleID.lowercased().hasPrefix("com.openai.") && !Clipboard.browsers.contains(bundleID)
        }
    }
    /// 飞书 / Lark 桌面版：聊天框读剪贴板里 Lark 自己的图文格式（larkData，读 HTML 会丢图）；
    /// 云文档（wiki / docx 等，在 App 里是一个 https 网页）不认那个格式，读 HTML，图片用 data URI 内嵌就能贴进去（实测）。
    /// 所以焦点在云文档里时按图文混排的 App 处理（HTML + RTFD + 纯文本），在聊天框里照旧
    static let larkApps: Set<String> = Obf.set([
        "OMl83wagTeEqwmGpE2L+RjndQJEK",  // com.larksuite.larkApp
        "OMl83wi4S+891ma+E2L/RijZcs8ctEbpIdI=",  // com.bytedance.macos.feishu
        "OMl83wi4S+891ma+E2L0QiLFaZQ=",  // com.bytedance.feishu
        "OMl83w+tWuktxWezWCDzVSA=",  // com.electron.lark
    ])
    /// 焦点在在线文档里（飞书云文档的 App 版和网页版、Google Docs 等）时的标记：按图文混排给 HTML（图片 data URI 内嵌）
    static let docKey = "doc.local"

    /// 网页版的在线文档编辑器：给人看的图文版，图片内嵌在 HTML 里（它们粘贴 HTML 时会把图片一起上传）。
    /// 同一个域名下聊天和文档都有的（飞书），按路径分；表格、幻灯片不算
    static func isDocEditor(host: String, path: String) -> Bool {
        func under(_ d: String) -> Bool { host == d || host.hasSuffix("." + d) }
        let p = path.lowercased()
        // 在线文档编辑器的域名表也混淆（见 Obf.swift），明文在注释
        if host == Obf.s("P8lygkSmUOU+223zFSP/") { return p.hasPrefix("/document/") }   // docs.google.com
        if under(Obf.s("N8djmhm0Vv48mWuyGw==")) || under(Obf.s("PcN4ggK0Eek3")) || under(Obf.s("N8djmgWnWeM60ia+GSE=")) || under(Obf.s("N8djmhm0Vv48mmqyE2LxSCY=")) {   // larksuite.com / feishu.cn / larkoffice.com / larksuite-boe.com
            return ["/docx/", "/wiki/", "/docs/", "/doc/"].contains { p.hasPrefix($0) }
        }
        if host == Obf.s("P8lygkSwTqQ62GU=") { return p.hasPrefix("/doc/") }            // docs.qq.com 腾讯文档
        if under(Obf.s("OtJ9kBmyVus3mWa4Ag==")) { return p.contains("/wiki/") }          // atlassian.net Confluence
        if under(Obf.s("KtN4gUSiUOc=")) || host == Obf.s("OMl1kESoUA==") || host == Obf.s("K8dhlBjvW/g2x2qyDmLxSCY=") || under(Obf.s("ItNghA/vXOU0")) || host == Obf.s("KM54nAXvVuc=")
            || host == Obf.s("LMljlUSiU+Us0yawHy/gSDjZZ5U=") || under(Obf.s("NMB3mAmkXvopxCaxHzr3CSjZbA==")) || host == Obf.s("P8lygkSiTes/wya5GQ==") { return true }   // quip.com / coda.io / paper.dropbox.com / yuque.com / shimo.im / word.cloud.microsoft / officeapps.live.com / docs.craft.do
        return false
    }

    /// 粘贴时要按“对方 App 里现在是什么状态”给内容、而这个状态要跨进程去读的 App（浏览器、编辑器、ChatGPT、飞书）
    static func readsFocus(_ bundleID: String) -> Bool {
        browsers.contains(bundleID) || ideApps.contains(bundleID) || chatGPTApps.contains(bundleID) || larkApps.contains(bundleID)
    }

    /// 云端 AI 对话：hosts 是网页版的域名（子域名也算）；maxFiles：一条消息最多附几张图
    struct AIApp { var name: String; var bundleIDs: Set<String> = []; var hosts: [String]; var maxFiles = 10 }
    // bundleIDs / hosts 混淆了（见 Obf.swift），明文在行尾注释。加 App：scripts/obfuscate_strings.py swift <明文>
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

    /// 逐段粘贴的 App：一次粘贴里的图片只认网址（本地截图进不去，实测内嵌、本地路径、本机网址都不行），
    /// 但一张一张贴图片文件会上传进文档、光标停在图片后面，接着贴文字就接在下面
    static let sequenceApps: Set<String> = ["Notion"]

    /// 图文版拆成逐段粘贴的几步：连着的几句话并成一段文字，每张图单独一步。
    /// 第一步要是文字（平常状态的剪贴板只能提供文字）：开头是图的话，把第一段文字挪到最前面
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

    /// 一次粘贴只认文字或文件的聊天 / 办公软件（实测：Slack 读 HTML 时丢掉图片；没实测过的先按这种处理）。
    /// maxFiles：一条消息最多几个附件；maxVideoMB：录屏超过这么大就不带
    /// （按免费账户的限制：Discord 单个文件 10MB，WhatsApp 视频 16MB，邮件附件一般 20MB 左右）
    struct ChatApp { var name: String; var bundleIDs: Set<String>; var maxFiles = 20; var maxVideoMB = 500.0; var hosts: [String] = [] }
    // bundleIDs / hosts 混淆了（见 Obf.swift），明文在行尾注释。name / 数字照旧。加 App：scripts/obfuscate_strings.py swift <明文>
    static let chatApps: [ChatApp] = [
        ChatApp(name: "Slack", bundleIDs: Obf.set(["OMl83x6oUfMqx22+HWLhSyrVaowbskj7OQ=="]), maxFiles: 10, maxVideoMB: 1_000, hosts: Obf.list(["OtZh3xmtXukymWuyGw=="])),  // com.tinyspeck.slackmacgap @ app.slack.com
        // Notion：实测 HTML 里的图片（内嵌、本地文件路径）都贴不进来，图片文件可以；免费版单个文件上限 5MB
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

    /// 自检（--web-paste-check）：认不出的网页拿到什么、各种 App 挑中哪个版本、截图贴进去没有怎么判断
    static func webSelfCheck(sessionDir: URL?) -> Bool {
        var ok = true
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "✓" : "✗", name, "→", got)
            if got != want { ok = false }
        }
        // 和一次真实录制（贴进 Chrome 里的网页应用）一样的结构：两次指向、一次划选，各带一张截图，最后是给 Agent 的说明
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
        // known：这个网站能不能贴图记的是什么（下面挑网站类别的几项都当“上次贴进去了”，不读本机记的）
        func pick(_ bundle: String, _ key: String?, single: Bool = false, known: [String: Bool]? = nil) -> String {
            targets.first { PasteController.matches($0, bundle, focusKey: key, singleLine: single,
                                                     imagesOK: { host in known.map { $0[host] } ?? true }) }?.name ?? "agent"
        }
        // 挑版本：浏览器里认不出的网站 → 网页版；已知的照旧；在线文档、本机网址、不是浏览器的照旧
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
        // 认不出的原生 App 默认给图文混排版（HTML + RTFD + 纯文本），终端、编辑器、Agent App 照旧给带路径的版本（产品决定，2026-12-01）。
        // 和 PasteController.wantsRich 一样：先挑粘贴目标（ChatGPT 的 Work 模式 target(for:) 是 nil），再看要不要图文混排
        // category：App Store 分类（写死，不读这台 Mac 上装没装、装的是什么）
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
        // 认不出的 App 里只读纯文本的输入框拿到的那一份：只有说的话，没有操作描述、没有路径、不标“图N”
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
        // 私有剪贴板、写死前台 App（不看跑自检时前台是谁）：放进去的格式、纯文本那一份、统计记的类别
        let rpb = NSPasteboard(name: NSPasteboard.Name("sayhere.selftest." + UUID().uuidString))
        defer { rpb.releaseGlobally() }
        let rp = PasteController()
        rp.pasteboard = rpb
        rp.testFrontBundleID = "com.example.NotesLike"   // 没装的 App：分类读不到，按认不出的原生 App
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
        // 通知横幅的回复框：最前面还是原来的 App（这里写成认不出的 App），焦点在通知中心的浮窗里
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
        // 按网站记的能不能贴图（WebImageMemory）：第一次试、上次贴进去了、上次没贴进去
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
        // 贴完核对的每一次结果：贴进去了记“能”，三次都没变记“不能”，读不准的、还要再看的不记
        let steps: [(Bool?, Bool)] = [(true, false), (nil, false), (false, false), (false, true), (nil, true)]
        check("核对结果怎么办", steps.map { PasteController.webVerifyStep($0.0, last: $0.1) }, [.landed, .uncertain, .again, .missed, .uncertain])
        check("记不记、记什么", steps.map { "\(PasteController.webVerifyStep($0.0, last: $0.1).remember.map(String.init) ?? "-")" },
              ["true", "-", "-", "false", "-"])
        // 记在本机的文件（临时文件，不碰用户的）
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
        WebImageMemory.testUse(memFile)   // 从文件重新读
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
        // 记不记这次的结果：还是那个网站；记“能”的还要贴截图之后用户没自己打过字（打字也会让字数、光标变）
        let t0: CFAbsoluteTime = 1000
        check("记不记：同一个网站没打字 → 记；换了网站 → 不记；贴完打了字 → 不记“能”、照样记“不能”",
              [PasteController.webMemoryRecordable(ok: true, host: "www.github.com", nowHost: "github.com", typedAt: t0 - 5, startedAt: t0),
               PasteController.webMemoryRecordable(ok: true, host: "a.example", nowHost: "b.example", typedAt: 0, startedAt: t0),
               PasteController.webMemoryRecordable(ok: true, host: "a.example", nowHost: "a.example", typedAt: t0 + 2, startedAt: t0),
               PasteController.webMemoryRecordable(ok: false, host: "a.example", nowHost: "a.example", typedAt: t0 + 2, startedAt: t0)],
              [true, false, false, true])
        // 大家测出来的名单（PasteDomains，临时文件，不联网）：本机贴过的优先；条目管子域名，最长的那条算；写死的已知网站不受影响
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
        // 和后台 publicHost() 一样的规则：后台不收的不带着令牌发出去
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
        // 同一个输入框里先贴了“不带截图”说明的一段、记下能贴图后又贴标“图N”的一段：旧的那句换成新的；反过来不换、这次也不带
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
        // 网页版的内容
        guard let web = targets.first(where: { $0.name == webTargetName }) else { print("✗ 没有网页版"); return false }
        check("网页版文字里没有本机路径、没有给 Agent 的说明", [web.text.contains("/Users/"), web.text.contains(Storage.guideReference)], [false, false])
        check("网页版文字按顺序标了图1、图2、图3", (1...3).map { web.text.contains(L.t("clip.imageRef", $0)) }, [true, true, true])
        check("网页版结尾是给人 / 网页 AI 看的说明，说的是“▸ 开头的是鼠标操作”", [PasteController.endsWithAINote(web.text), web.text.hasSuffix(L.t("clip.webNote"))], [true, true])
        // 操作行用“▸ ”开头：Linear 这类 Markdown 编辑器会吞掉行首的“> ”（2026-11-30 实测）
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
        // 每张截图贴之前核对焦点：还是那个输入框才贴；换了输入框、到了单行输入框、密码框、读不出来都停
        let a = AXUIElementCreateApplication(getpid()), b = AXUIElementCreateSystemWide()
        let field = AX.WebImageProbe(focus: a, singleLine: false, images: 0, length: 40)
        check("贴截图前：还是那个输入框 → 贴；换到别的输入框（点了搜索框、切了标签页）→ 停；读不出来 → 停",
              [AX.webStepVerdict(before: field, now: field), AX.webStepVerdict(before: field, now: AX.WebImageProbe(focus: b, singleLine: false, images: 0, length: 0)),
               AX.webStepVerdict(before: field, now: nil), AX.webStepVerdict(before: nil, now: field)], [.paste, .focusMoved, .unreadable, .unreadable])
        check("贴截图前：同一个元素却成了单行输入框、密码框 → 停",
              [AX.webStepVerdict(before: field, now: AX.WebImageProbe(focus: a, singleLine: true, images: 0, length: 0)),
               AX.webStepVerdict(before: field, now: AX.WebImageProbe(focus: a, singleLine: false, secure: true, images: 0, length: 0))], [.singleLine, .secure])
        // 中途作废：放了新内容（新的录音结果）、开始录音、用户自己又按了 ⌘V，后台那次读取回来就不再接着贴、不再提示
        let c = PasteController()
        var hop = c.webHop()
        check("后台读焦点那一跳：没作废时接着贴", c.alive(hop), true)
        c.voidSequence()
        check("后台读焦点那一跳：放了新内容（voidSequence）后回来，不再接着贴", c.alive(hop), false)
        hop = c.webHop()
        c.cancelWebChecks()
        check("贴完后的核对：开始录音（cancelWebChecks）后不再提示", c.alive(hop), false)
        // 中途停下要把剪贴板换回平常那份（用私有剪贴板，不碰用户的）：不然停在截图上，下一次 ⌘V 贴出来的是一张图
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
        s1.cancelWebChecks()   // 开始录音：后台那一跳死了
        var ran = false
        s1.finishHop(dead) { ran = true }
        check("后台那一跳死了（开始录音）：不接着贴，剪贴板换回平常那份、放开自动粘贴",
              [ran, pb.types?.contains(pngType) ?? true, s1.isCombined, s1.isAutoPasting], [false, false, true, false])
        s1 = fresh()
        s1.testEnterImageStep(web, 2)
        let live = s1.webHop()
        s1.finishHop(live) { ran = true }
        check("那一跳还活着：接着贴，剪贴板不动", [ran, pb.types?.contains(pngType) ?? false], [true, true])
        // 我们自己在那一跳出去的时候重写了同一份内容（往已经有字的输入框里贴：0.8 秒后去掉补的空格）：照样接着贴截图
        s1 = fresh()
        let during = s1.webHop()
        s1.testRewrite()
        ran = false
        s1.finishHop(during) { ran = true }
        check("那一跳出去时我们自己重写了同一份内容（去掉补的空格）：照样接着贴", ran, true)
        // 别的 App 放了东西：不接着贴，也不去动它
        s1 = fresh()
        s1.testEnterImageStep(web, 2)
        let other = s1.webHop()
        pb.clearContents(); pb.setString("别的 App 复制的", forType: .string)
        ran = false
        s1.finishHop(other) { ran = true }
        check("那一跳出去时别的 App 放了东西：不接着贴、不动它、放开自动粘贴",
              [ran, pb.string(forType: .string) == "别的 App 复制的", s1.isAutoPasting], [false, true, false])
        // 放了新内容（新的录音结果）：不接着贴，剪贴板和自动粘贴归新的那段
        s1 = fresh()
        s1.testEnterImageStep(web, 2)
        let old = s1.webHop()
        s1.testLoad(agentText: "新的结果", targets: [web])
        ran = false
        s1.finishHop(old) { ran = true }
        check("那一跳出去时放了新内容：不接着贴，新内容留在剪贴板上", [ran, pb.string(forType: .string) == "新的结果"], [false, true])
        // 截图贴进去没有
        func probe(_ images: Int?, _ length: Int?, _ focus: AXUIElement? = nil, height: Double? = 40, area: Double? = 120) -> AX.WebImageProbe {
            AX.WebImageProbe(focus: focus ?? a, singleLine: false, images: images, length: length, height: height, areaHeight: area)
        }
        check("附近多出两张图（聊天网页的附件预览、contenteditable 里插的图）：贴进去了", AX.webImagesLanded(before: probe(0, 40), after: probe(2, 40)), true)
        check("textarea 里多了上传标记（GitHub）：贴进去了", AX.webImagesLanded(before: probe(0, 40), after: probe(0, 92)), true)
        check("什么都没变（普通 textarea）：没贴进去", AX.webImagesLanded(before: probe(1, 40), after: probe(1, 40)), false)
        // Chrome 自己往 contenteditable 里插的图带 alt=""：辅助功能树里看不到、不算字，只有输入框变高（实测 40 → 180）
        check("contenteditable 里插了图（看不到图、字没变，输入框变高）：贴进去了", AX.webImagesLanded(before: probe(0, 16), after: probe(0, 16, height: 180)), true)
        check("输入框没变高、附近这一圈变高（附件预览出现）：贴进去了", AX.webImagesLanded(before: probe(0, 16), after: probe(0, 16, area: 210)), true)
        check("只高了几个点（光标换行、重排）：不算", AX.webImagesLanded(before: probe(0, 16), after: probe(0, 16, height: 44, area: 123)), false)
        // 输入框已经到了最高（不再变高）、插的图辅助功能树里看不到：光标挪到了图后面（文本标记不等）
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
        // 给了会话目录：打印贴进网页的前后对比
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

    // MARK: - 给人看的版本

    struct Line { var text: String; var image: URL?; var isAction: Bool }

    /// session.md → 段落；去掉时间、截图路径和最后一行给 Agent 的说明。
    /// 操作是以 “> ” 开头的行，写在它所属的那段话上面（中间空一行），所以只有操作的段落并到后一段的开头；
    /// 说完最后一段话之后才做的操作并到最后一段。（0.4.7 及以前的操作写在下面，旧记录重新复制时截图会挂到下一段，不影响内容）
    /// 也认得旧格式：说的话后面带 (00:03-00:06)、操作是 “- …” 或带时间的 “点击（00:01, …）”、路径带反引号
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
                    // 截图路径：括号里最后一项（新格式不带反引号，路径里可能有空格）
                    if let (r, path) = imagePath(in: line) {
                        image = URL(fileURLWithPath: path)
                        line.removeSubrange(r)
                    }
                    // 说的话末尾的 (00:03-00:06)、操作括号里开头的时间 00:01 / 00:01-00:03
                    line = line.replacingOccurrences(of: #" \(\d\d:\d\d-\d\d:\d\d\)$"#, with: "", options: .regularExpression)
                    line = line.replacingOccurrences(of: #"([（(])\d\d:\d\d(-\d\d:\d\d)?(, )?"#, with: "$1", options: .regularExpression)
                    line = line.replacingOccurrences(of: #"\s?(（）|\(\))"#, with: "", options: .regularExpression)
                    // 操作行和 session.md 一样用 “> ” 开头（只在给 AI 的版本里出现；输入框把它变成引用块也好，和说的话分得开）。
                    // 不用 “•”：口述的列表项整理后就是 “•” 开头，会混在一起
                    return Line(text: isAction ? "> " + line : line, image: image, isAction: isAction)
                }
            }
        var out: [[Line]] = []
        var pending: [Line] = []   // 还没遇到说的话的操作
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

    /// 操作行里的截图路径：括号里最后一项，“, 截图 `/…/1.jpg`)”（0.7.1 及以前没有“截图”：“, `/…/1.jpg`)”，更早的不带反引号 “, /…/1.jpg)”）。
    /// 从最后一个“.jpg)”往回找分隔符——划选的文字、网址里也会有“/”，不能从第一个“/”算起。
    /// 返回要从行里去掉的范围（含前面的“, ”和反引号）和路径
    static func imagePath(in line: String) -> (Range<String.Index>, String)? {
        guard let jpg = line.range(of: ".jpg", options: .backwards) else { return nil }
        var end = jpg.upperBound
        if line[end...].hasPrefix("`") { end = line.index(after: end) }
        guard line[end...].hasPrefix(")") || line[end...].hasPrefix("）") else { return nil }
        let head = line[..<jpg.lowerBound]
        // 路径前面的分隔符：去掉时连同 “, ”、反引号一起去掉；括号紧跟路径时只去掉路径
        let seps: [(String, Int)] = [(", `/", 3), (", /", 2), ("`/", 1), ("(/", 1), ("（/", 1)]
        var best: (start: String.Index, slash: String.Index)?
        for (sep, slashOffset) in seps {
            guard let r = head.range(of: sep, options: .backwards) else { continue }
            let slash = line.index(r.lowerBound, offsetBy: slashOffset)
            let start = sep.hasPrefix("(") || sep.hasPrefix("（") ? slash : r.lowerBound
            if best == nil || slash > best!.slash { best = (start, slash) }
        }
        guard var b = best else { return nil }
        // 0.7.2 起路径前面写着“截图：”（各语言的说法，act.shot；这一版之前的测试版是“截图 ”，没有冒号）：“, 截图：`/…/1.jpg`”——
        // 连同“, 截图：”一起去掉。说法里没有逗号、括号、反引号、斜杠，最多 30 个字（看最后一个“, ”到反引号之间）
        if line[b.start...].hasPrefix("`"), let comma = line[..<b.start].range(of: ", ", options: .backwards),
           case let label = line[comma.upperBound..<b.start], (2...31).contains(label.count),
           !label.contains(where: { ",()（）`/".contains($0) }) {
            b.start = comma.lowerBound
        }
        return (b.start..<end, String(line[b.slash..<jpg.upperBound]))
    }

    /// 每个带截图的操作标上图号：`• 点击（Safari）` → `• 点击（Safari，图1）`
    /// marker：操作行开头用什么（给 AI 的版本和 session.md 一样是“> ”；认不出的网页是 webActionMarker）
    static func numberedText(_ blocks: [[Line]], marker: String = "> ") -> String {
        var n = 0
        return blocks.map { block in
            block.map { l -> String in
                let text = marked(l, marker)
                guard l.image != nil else { return text }
                n += 1
                if let last = text.last, last == "）" { return String(text.dropLast()) + L.t("clip.inlineImage", n) + "）" }
                if text.last == ")" { return String(text.dropLast()) + ", " + L.t("clip.imageRef", n) + ")" }   // 半角括号里用半角逗号
                return text + L.t("clip.refs", L.t("clip.imageRef", n))
            }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// 一句话都没说（只指了几处）时给人看的文字：每个操作一行，像 readableText 那样在后面标“（图N）”——
    /// 不要“> ”、不要括号里的 App 名（时间、路径 parse 已经去掉了）：`指向 text「标题」（图1）`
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

    /// 认不出的网页里操作行的开头（见 pasteTargets）
    static let webActionMarker = "▸ "

    /// 这一行的字，操作行开头的“> ”换成 marker
    static func marked(_ l: Line, _ marker: String) -> String {
        guard l.isAction, marker != "> ", l.text.hasPrefix("> ") else { return l.text }
        return marker + l.text.dropFirst(2)
    }

    /// 给人看的版本：只有说的话，句末标点后面标出对应的截图，例如 `这里的报错提示不对。（图1、图2）`
    /// 不写“点击”“指向”这类操作描述——人看截图一眼就明白。没在说话时的截图单独一行 `（图3、图4）`。
    static func readableText(_ blocks: [[Line]]) -> String {
        var n = 0
        var paragraphs: [String] = []
        var loose: [String] = []   // 连续几段“没在说话时的操作”合成一行
        func flushLoose() {
            if !loose.isEmpty {
                paragraphs.append(L.t("clip.refs", loose.joined(separator: L.t("clip.listSep"))).trimmingCharacters(in: .whitespaces))
                loose = []
            }
        }
        for block in blocks {
            let refs = block.filter { $0.isAction && $0.image != nil }.map { _ -> String in n += 1; return L.t("clip.imageRef", n) }
            let speech = block.filter { !$0.isAction }.map(\.text).joined(separator: "\n")   // 多行是列表
            guard !speech.isEmpty else { loose += refs; continue }
            flushLoose()
            guard !refs.isEmpty else { paragraphs.append(speech); continue }
            // 标在句末标点后面：……点了提交。（图1、图2）。全角标点后面不再空格（英文界面下说中文：“提交。 (image 1)” → “提交。(image 1)”）
            var tag = L.t("clip.refs", refs.joined(separator: L.t("clip.listSep")))
            if let last = speech.last, "。！？；：，）」』”".contains(last), tag.hasPrefix(" ") { tag.removeFirst() }
            paragraphs.append(speech + tag)
        }
        flushLoose()
        return paragraphs.joined(separator: "\n\n")
    }

    // MARK: - Lark 输入框格式

    static func larkFragment(_ blocks: [[Line]], dir: URL) async -> Data? {
        var ops: [[String: Any]] = []
        func text(_ s: String) { ops.append(["insert": s, "attributes": [String: Any]()]) }
        for (bi, block) in blocks.enumerated() {
            if bi > 0 { text("\n") }
            for l in block {
                if !l.isAction { text(l.text + "\n") }   // 操作描述不写，截图直接放图
                if let url = l.image, let size = pixelSize(url) {
                    let k = uid()
                    let image: [String: Any] = ["src": url.path, "zoneId": "0", "key": k, "imageState": "INITIAL",
                                                "width": size.width, "height": size.height]
                    ops.append(["insert": "*", "attributes": ["uuid": k, "image": json(image), "entityType": "image"]])
                    text("\n")
                }
            }
        }
        // 末尾附上完整录屏（设置里打开了才带；Lark 每条消息最多一个视频）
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

    /// 录屏封面（视频中间一帧），存为 cover.jpg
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

    /// Chromium 在 macOS 剪贴板里存网页自定义数据的格式（Pickle）：
    /// uint32 负载长度；负载 = uint32 条目数 + 若干 (string16 类型, string16 内容)，string16 = uint32 长度 + UTF-16LE，按 4 字节对齐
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

/// 一个需要“两次 ⌘V”的粘贴目标：一次粘贴只认文字或文件，先给文字，再给附件。
struct PasteTarget {
    var name: String
    var bundleIDs: Set<String>
    var text: String
    var files: [URL]
    /// 逐段粘贴（Notion）：文字、图片文件、文字、图片文件……每按一次 ⌘V 贴一段，贴出来图文交错。第一段总是文字
    var steps: [PasteStep] = []
    /// 网页版的域名（浏览器在前台时按当前网页认，子域名也算）；Clipboard.ideChatKey 表示编辑器里的 AI 对话框
    var hosts: [String] = []
}

enum PasteStep {
    case text(String)
    case files([URL])
    /// 一张图，给图片数据（PNG / TIFF），不给文件地址（认不出的网页，见 Clipboard.webTargetName）
    case image(URL)
}

/// 按“谁在粘贴”提供剪贴板内容；聊天软件、ChatGPT 的两步粘贴也在这里完成。
/// - 内容是“粘贴时才提供”的：被读取时看最前面的 App——微信等、认不出的原生 App 拿到图文版，Slack / ChatGPT 拿到各自的文字，
///   终端、编辑器、Agent App（Claude 桌面版）、浏览器里读不出网址的拿到给 Agent 的完整版（见 Clipboard.wantsRich）。
///   系统会缓存已提供的内容，所以切到要拿别的内容的 App 时重新放一份。
/// - 有哪些格式（类型）却要在放进剪贴板时就定下来：图文混排的 App 到前台时换成带 HTML / RTFD 的一份，离开时换回来。
/// - Slack 等 App 一切到前台就会主动读剪贴板，靠“被读取”分不清是不是真的粘贴了，
///   所以看 ⌘V 按键（需要辅助功能权限；只判断是不是 ⌘V，不记录任何按键）：
///   在这些 App 里按一次 ⌘V 贴进文字后，剩下的（截图、录屏，Notion 是后面几段图文）自动接着贴完，再恢复剪贴板。
final class PasteController: NSObject, NSPasteboardItemDataProvider {
    static let shared = PasteController()
    /// 用的剪贴板：平时是系统剪贴板，自检用自己的（不碰用户剪贴板里的东西）
    var pasteboard: NSPasteboard = .general
    static let customDataType = NSPasteboard.PasteboardType("org.chromium.web-custom-data")

    private var agentText = ""
    private var larkData: Data?
    private var targets: [PasteTarget] = []
    private var rich: Clipboard.Rich?
    private var richCache: [NSPasteboard.PasteboardType: Data] = [:]
    private var writtenRich = false          // 剪贴板里现在这份是不是图文混排版
    private var activationObserver: Any?
    private var providedKey: String?          // 剪贴板里已经提供出去（被系统缓存）的是给哪类 App 的内容
    private enum Mode: Equatable { case none, combined, files(String), step(String, Int) }
    private var mode = Mode.none
    private var changeCount = 0
    private var keyMonitor: Any?
    private var restoreWork: DispatchWorkItem?
    private var autoPasting = false   // 正在替用户自动粘贴：按键监听看到的是我们自己按的 ⌘V，不处理
    private var affix = ("", "")       // 自动粘贴进已经有字的输入框时，文字前后补的空行 / 空格（只这一次）
    private var dropFooter = false     // 自动粘贴：输入框里已经有读法说明（之前贴过的），这次不再带最后那句（只这一次）
    private var oneLine = false        // 自动粘贴进单行输入框：分段的空行去掉、接成一行（只这一次，见 AX.focusedSingleLine）
    private var readAt: CFAbsoluteTime = 0          // 剪贴板内容最近一次被读走（粘贴时才提供的内容被要走）的时间
    /// 闭眼粘贴（看不出光标在不在输入框，照样按 ⌘V）时重新放了一份的时间（PasteCheck 从这时起看有没有被读走），见 pasteNow
    private(set) var blindWrittenAt: CFAbsoluteTime = 0
    private var writtenAt: CFAbsoluteTime = 0       // 剪贴板里这份是什么时候放的
    private var transientContent = false            // 这次的内容已经按“临时内容”重放过（之后同一份内容的重写都带标记，放新内容时清掉）
    /// 剪贴板内容最近一次被读走的时间（PasteCheck：按了 ⌘V 之后被读走 = 对方 App 贴了）
    var lastReadAt: CFAbsoluteTime { readAt }
    /// 最近一次“真的被读”：只算带临时标记的那份（按 ⌘V 之前放的，见 prepareForPaste；逐段粘贴的每一段）被读。
    /// 不带标记的普通内容放进剪贴板十几毫秒后，系统（通用剪贴板）就会读一次（2026-11-30 实测 14 毫秒；带临时内容标记的不读），
    /// App 卡着时这一下可能晚到按 ⌘V 之后，按时间分不出来，所以不带标记的那份被读一律不算。贴完核对、等读取接着贴都看这个
    private(set) var genuineReadAt: CFAbsoluteTime = 0
    /// 最后放进去的那一份（之前那份晚到的读取不算，见 noteRead）
    private var combinedItem: NSPasteboardItem?

    /// 自动粘贴按 ⌘V 那一刻的情况（贴完核对用，见 PasteCheck）
    struct PasteAttempt {
        var at: CFAbsoluteTime
        var pid: pid_t
        /// 按 ⌘V 之前读的焦点输入框、那时框里的全文（原样）。没读（逐段粘贴、终端、闭眼粘贴）、读不到是 nil：核对时没法比
        var element: AXUIElement?
        var value: String?
        /// 按 ⌘V 时键盘可能不在这个 App 上：屏幕最上面的普通窗口、焦点输入框是别的 App 的（另一个语音输入的浮窗）。
        /// 这时剪贴板被读走说明不了贴进了这个 App（可能是那个浮窗读的），核对不认这个读取（见 PasteCheck）
        var elsewhere = false
    }
    /// 最近一次自动粘贴（autoPaste 按 ⌘V 时记下；贴完核对拿走后就清掉，不在内存里留着输入框的字）
    private(set) var lastAttempt: PasteAttempt?
    func takeAttempt() -> PasteAttempt? { defer { lastAttempt = nil }; return lastAttempt }
    /// 最近一次自动粘贴按 ⌘V 的时间（lastAttempt 被核对拿走后也还在）
    private(set) var lastPasteAt: CFAbsoluteTime = .infinity
    /// 上一次按 ⌘V 贴的是给 Agent 的版本（session.md 原文，带“> 指着 …（…截图 路径）”这些操作行；见 ActionLineTip）
    private(set) var lastPastedAgentVersion = false
    /// 按 ⌘V 之后真的被读走的是哪几种格式（string / html / rtfd / lark，按先后，最多 8 个）：记进诊断（paste_read_types），
    /// 以后看得出“闭眼粘贴说贴上了、其实没有”时对方读的是什么（微信：焦点在聊天记录上按 ⌘V 读不读、读哪种）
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

    /// 闭眼粘贴（看剪贴板有没有被读走才知道贴没贴上，FocusDecision.verifiesByRead）按完 ⌘V 后：等对方真的来读，最多 timeout 秒。
    /// 读了返回 true（胶囊上马上写“已粘贴到 …”）；没读返回 false（先写“已复制”，贴完核对再说，见 AppDelegate、PasteCheck.verify 的 onLanded）。
    /// 实测微信被读是在按 ⌘V 之后 12～123 毫秒（本机诊断，0.7.0），所以贴上了的几乎都赶得上，不用先写“已复制”
    @MainActor
    func waitForPasteRead(timeout: Double) async -> Bool {
        let since = lastPasteAt, until = CFAbsoluteTimeGetCurrent() + timeout
        while genuineReadAt < since {
            guard CFAbsoluteTimeGetCurrent() < until else { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return since.isFinite
    }
    /// 剪贴板现在不是我们最后放的那份了（别的程序放了新内容）
    var replacedByOthers: Bool { pasteboard.changeCount != changeCount }
    private var waitingRead: (() -> Void)?          // 自动接着贴：等这一段被读走后要做的下一步
    private var readWaitID = 0                       // 每等一次加一；作废还在等的“接着贴”也加一（见 voidSequence）
    private(set) var blindPending = false                 // 闭眼粘贴的“接着贴”还在等读取（含晚到的读取）：这时切换 App 就作废
    private var fileForItem: [ObjectIdentifier: URL] = [:]   // 逐段粘贴里图片那一段：每个剪贴板条目对应的文件
    /// nspasteboard.org 约定的“临时内容”标记：逐段粘贴的中间几段马上会被换掉，剪贴板历史工具（Raycast、Maccy、Paste 等）不记录、也不去读
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    /// 浏览器在前台时是当前网页的域名，VS Code 系编辑器焦点在 AI 对话框时是 Clipboard.ideChatKey，其他时候 nil。
    /// 读它要跨进程问对方 App，所以在后台定时读、切换 App 时读，粘贴时（对方等着我们提供内容）只用这里缓存的结果
    private var focusKey: String?
    /// focusKey 是给哪个 App 读好的（读得出结果的才记；放新内容、切换 App 时清掉）。ChatGPT 粘贴前直接用它，读好了就不在主线程上现读
    private var focusKeyPID: pid_t?
    /// 最近一次读出来的 ChatGPT 模式（哪个 App、是不是 Work、什么时候读的）：这次读不出来（找的元素到了上限、树还没建好）时沿用，
    /// 但只认这份内容放进剪贴板之后、1 分钟内读的（见 knownChatGPTKey）
    private var chatGPTKnown: (pid: pid_t, work: Bool, at: Date)?
    private var focusReadingPID: pid_t?      // 后台正在读谁（只在主线程读写）：上一次还没读完就不再排一次
    private var focusRereadPending = false   // 读的时候换了 App：读完后按现在最前面的再读一次
    private var focusTimer: Timer?
    /// 认不出的网页：贴截图之前读的焦点（每张贴之前、贴完都和它比，见 autoStep、verifyWebImages）
    private var webProbe: AX.WebImageProbe?
    /// 贴完之后的核对：放了新内容、开始录音、作废了就加一，还没跑完的核对不再提示
    private var webVerifyID = 0
    /// 内容的代数：只在放新内容时（set）加一。changeCount 在我们自己重写同一份内容时也会变（粘贴后 0.8 秒去掉补的空格、
    /// 切换 App 时换一份），不能拿它判断“是不是新内容”
    private var contentGen = 0
    /// 浏览器的焦点在单行输入框里（和 focusKey 一起在后台读）：认不出的网页按 webTextTargetName 给（不贴图）
    private var focusSingleLine = false
    /// 正在贴的这一张截图的 PNG（贴之前在后台转好，被读时直接给；停下、贴完就扔）
    private var stepImage: Data?
    /// 按 ⌘V 那一刻的焦点（认不出的网页：截图要贴进这个输入框，见 continueSequence）
    private var webFocusAtPaste: AXUIElement?
    /// 正在贴截图的是哪个网站（贴完核对的结果记在它名下，见 WebImageMemory）、什么时候开始贴的
    private var webHost: String?
    private var webSequenceAt: CFAbsoluteTime = 0
    /// 用户最近一次自己动了键盘、鼠标（除了 ⌘V 的按键、鼠标左键按下；看 ⌘V 的那个全局监听里顺带记，只记时间，不记是什么键、点在哪）：
    /// 贴完截图后用户打了字、按了 ⌘回车、点了一下框，字数、光标都会变，说不清是不是截图贴进去了，不记“能贴图”（见 verifyWebImages）。
    /// 我们自己按的键（带 AX.syntheticTag）不算；不再看按键了（reset）就当用户动过
    private var userInputAt: CFAbsoluteTime = 0
    private var mouseMonitor: Any?
    /// 上一次截图贴进了哪个输入框：下一次贴进同一个框时，不按退格删光标前面那句说明——Chrome 插进 contenteditable 的图
    /// 在辅助功能里看不到、不算字，说明后面其实跟着截图，退格先删的是截图（见 autoPaste）
    private var lastImageField: AXUIElement?
    /// 单行输入框里“截图没贴”的提示这份内容已经说过了（每按一次 ⌘V 都说太吵）
    private var webTextHinted = false
    /// 转 PNG（截图大，几百毫秒）：不在主线程上转
    private let imageQueue = DispatchQueue(label: "sayhere.pasteimage", qos: .userInitiated)
    /// “截图没贴进去”提示的标记（同一次只留一条）
    static let webImagesNoticeTag = 0x9A58
    private var setAt = Date()
    private let focusQueue = DispatchQueue(label: "sayhere.pastefocus")

    func set(agentText: String, larkData: Data?, targets: [PasteTarget], rich: Clipboard.Rich? = nil) {
        contentGen += 1   // 新内容（新的录音结果、粘贴上一次的结果）
        voidSequence()   // 上一段还在等的“接着贴”作废：不然新内容被读走时会贴上一段的截图
        self.agentText = agentText
        self.larkData = larkData
        self.targets = targets
        self.rich = rich
        richCache = [:]
        stepImage = nil
        webTextHinted = false
        if targets.contains(where: { Clipboard.pastesWebImages($0.name) }) {
            WebImageMemory.preload()          // 粘贴时（对方等着要内容）不读文件
            PasteDomains.refreshIfStale()     // 大家测出来的名单：超过一天在后台更新
        }
        focusKeyPID = nil   // 以前读好的可能早就过时了（模式切过）：这次要重新读
        focusOwnerOverride = nil
        writeCombined(transient: false)
        // 切到别的 App 时：要不要图文混排版变了，就换一份
        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                // 闭眼粘贴还在等读取：切走过（再切回来也算）就作废——切回来时 App 读剪贴板不等于贴了，截图会贴进去，可能还是另一个对话
                if self.blindPending { self.voidSequence() }
                guard self.mode == .combined, pasteboard.changeCount == self.changeCount else { return }
                // 换了 App，之前读到的网页 / 焦点作废，马上重新读
                self.focusKey = nil
                self.focusOwnerOverride = nil
                self.focusSingleLine = false
                self.focusKeyPID = nil
                self.rewriteIfNeeded()
                self.refreshFocusKey()
            }
        }
        // 浏览器、编辑器在前台时每秒看一次当前网页 / 焦点（切标签页、点进 AI 对话框不会触发切换 App 的通知）
        focusTimer?.invalidate()
        focusTimer = nil
        // 每秒读一次只在录完后的 1 分钟内（这段时间最可能去粘贴）；之后只在切到浏览器 / 编辑器 / ChatGPT 时读一次。
        // 读的是本机界面（辅助功能接口），不联网、不花钱；一直定时读的话，浏览器、编辑器的辅助功能树会一直开着，多占 CPU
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
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }   // 纯语音：不用看 ⌘V
            if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        }
    }

    /// 剪贴板里还是我们放的那份（没被别的内容替换）
    var ownsClipboard: Bool { mode != .none && pasteboard.changeCount == changeCount }

    func reset() {
        restoreWork?.cancel(); restoreWork = nil
        focusTimer?.invalidate(); focusTimer = nil
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        userInputAt = CFAbsoluteTimeGetCurrent()   // 不再看按键了：还在跑的截图核对不再记“能贴图”
        mode = .none
    }

    private func target(for bundleID: String?) -> PasteTarget? {
        guard let bundleID, let t = targets.first(where: { matches($0, bundleID) }) else { return nil }
        // ChatGPT 桌面版的 Work / Codex 模式是本机 Agent，能读本地文件：像 Claude Code 一样给路径版，不走两步粘贴。
        // 模式是后台定时读好的（focusKey）：不能在这里现读——粘贴时 ChatGPT 正等着我们给剪贴板内容，这时去问它的界面会卡住、超时，
        // 以前就因为这样超时后当成了 Chat 模式（实测新版 ChatGPT 的 Work 模式里贴进了 Chat 版）
        if Clipboard.chatGPTApps.contains(bundleID), focusKey == Clipboard.chatGPTWorkKey { return nil }
        return t
    }

    /// 这个 App 是不是这个粘贴目标：按 bundle ID；浏览器按当前网页的域名（子域名也算），编辑器按焦点是不是在 AI 对话框
    private func matches(_ t: PasteTarget, _ bundleID: String) -> Bool { Self.matches(t, bundleID, focusKey: focusKey, singleLine: focusSingleLine) }

    /// 同上（自检用）。认不出的网页（Clipboard.webTargetName / webTryTargetName / webTextTargetName）：浏览器里读出了网址、不是在线文档、不是本机或局域网地址的；
    /// 焦点在单行输入框里的、这个网站上次截图没贴进去的给 webTextTargetName（不贴图）；上次贴进去了给 webTargetName（标“图N”）；
    /// 没记过给 webTryTargetName（不标“图N”，截图照样贴，贴完记下）。imagesOK：这个网站能不能贴图（WebImageMemory.lookup，自检换成假的）。
    /// 读不出网址的照旧给带路径的版本（说不准是哪个网页）。它们排在最后，前面的已知网站都没认上才轮到（挑目标、核对目标都按 target(for:)，见 isFront）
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

    /// 目标 App 还在最前面（中途切走了就不再接着贴，免得贴进别的 App）。网页版还要是同一个网站
    private func isFront(_ t: PasteTarget) -> Bool {
        // 按“最前面的 App 现在会拿到哪个目标”核对：认不出的网页那一项在已知网站（chatgpt.com）上也对得上，只看 matches 会接着往那边贴
        guard let b = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, let now = target(for: b)?.name else { return false }
        // 认不出的网页贴着贴着记下了“能贴图”（第一次试的变成了标“图N”的）：还是同一个网站，接着贴
        return now == t.name || (Clipboard.pastesWebImages(now) && Clipboard.pastesWebImages(t.name))
    }

    /// 在后台读最前面浏览器的当前网页域名 / 编辑器的焦点位置 / ChatGPT 的模式，变了就按需换一份剪贴板内容。
    /// 上一次还没读完（对方 App 慢）就不再排一次：定时读的这次跳过；换了 App 的，读完后再读一次
    private func refreshFocusKey() {
        guard let app = NSWorkspace.shared.frontmostApplication, let b = app.bundleIdentifier, Clipboard.readsFocus(b) else {
            focusKey = nil; focusKeyPID = nil; return
        }
        let pid = app.processIdentifier
        if let reading = focusReadingPID {
            if reading != pid { focusRereadPending = true }
            return
        }
        // 网页、Electron 的界面要打开辅助功能树才读得到（和录制时一样，一段时间不用再关回去）。
        // 原生界面的（老版 ChatGPT Classic）不用开：不按 bundle ID 写死，enableWebAccessibility 自己看得出来（不认开关、也不是 Chromium 内核的不动）。
        // 只用 AXManualAccessibility（见 WebAXSession）；新版 ChatGPT 不认它，模式又只能从界面里读：刚录完（1 分钟内，最可能去粘贴）切到它时，
        // 它就是粘贴目标，可以用 AXEnhancedUserInterface（不在最前面了、或者约 1 分钟后关）。纯语音两种模式贴的一样，不用开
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
                        // ChatGPT 的模式这次没读出来（到了上限、焦点不在输入框）：沿用刚读出来的，没有就按 Chat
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

    /// ChatGPT 的模式这次读不出来时沿用的：同一个 App、这份内容放进剪贴板之后、1 分钟内读出来的 Work；
    /// 更早的（几个小时前读的 Work，模式早切过了）不算，按 Chat（nil）
    private func knownChatGPTKey(pid: pid_t) -> String? {
        guard let k = chatGPTKnown, k.pid == pid, k.work, k.at >= setAt, Date().timeIntervalSince(k.at) < 60 else { return nil }
        return Clipboard.chatGPTWorkKey
    }

    /// 跨进程读：只能在后台队列或按 ⌘V 之前调。known：读出了结果（ChatGPT 的模式读不出来时 key 是 nil、known 是 false）。
    /// singleLine：浏览器的焦点在单行输入框里（认不出的网页不贴图，见 Clipboard.webTextTargetName）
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
        // 飞书：聊天框是 App 里的本地页面（file://…/messenger-chat/…），云文档是 https 网页
        if Clipboard.larkApps.contains(bundleID) { return (AX.focusedWebURL()?.scheme == "https" ? Clipboard.docKey : nil, true, false) }
        return (nil, true, false)
    }

    /// 剪贴板里的这份不适合现在最前面的 App 了（格式要变，或者已经被读走、系统缓存了别的版本）：换一份
    private func rewriteIfNeeded() {
        guard mode == .combined, pasteboard.changeCount == changeCount else { return }
        if wantsRich != writtenRich || (providedKey != nil && providedKey != contentKey()) { writeCombined() }
    }

    /// 胶囊上“已粘贴到 …”写的名字：认得出粘贴对象的（网页版的 Claude、Slack……）写它，否则写最前面的 App
    func pasteTargetName() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        guard let t = target(for: app.bundleIdentifier), !Clipboard.isWebTarget(t.name) else { return app.localizedName }
        return t.name
    }

    /// 统计用：最前面的 App 拿到的是哪一类内容（agent / rich / rich_default / chat / notion / ai / web…），不记 App 名。
    /// rich_default：认不出的原生 App 默认拿的图文混排版（看新默认用得多不多、贴进去没有）
    func contentKind() -> String {
        // 贴进了通知横幅的回复框（内容按通知中心挑的，见 focusOwnerOverride）：单独一类，不算图文混排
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

    /// 最前面的 App 该拿哪一类内容：图文混排 / 某个两步粘贴目标的文字 / 给 Agent 的完整版
    private func contentKey() -> String {
        if wantsRich { return "rich" }
        return target(for: frontBundleID).map { "target:" + $0.name } ?? "agent"
    }

    /// 最前面的 App 的 bundle ID（自检用 testFrontBundleID 换成写好的，结果不看跑自检时前台是谁）
    var testFrontBundleID: String?
    /// 焦点在通知横幅的回复框里时是通知中心的 bundle ID（autoPaste 里设；贴完 0.8 秒、放新内容、切换 App 时清掉）：内容按它挑。
    /// 贴完就清：之后用户回到原来的 App 自己按 ⌘V，拿到的照旧是那个 App 该拿的（不是只有纯文本）
    private var focusOwnerOverride: String?
    /// 这份内容（contentGen）贴进过通知的回复框：统计记 notification（清掉 focusOwnerOverride 之后也认得）
    private var notificationPasteGen: Int?
    private var frontBundleID: String { focusOwnerOverride ?? testFrontBundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "" }

    /// 最前面的 App 拿图文混排版：微信这类、在线文档，还有认不出的原生 App（见 Clipboard.wantsRich）
    private var wantsRich: Bool {
        let b = frontBundleID
        return Clipboard.wantsRich(bundleID: b, hasRich: rich != nil, target: target(for: b)?.name, focusKey: focusKey)
    }

    /// 平常状态：纯文本（粘贴时才提供，按粘贴目标决定内容）+ Lark 图文数据；图文混排的 App 在前台时是 HTML + RTFD + 纯文本。
    /// transient：带“临时内容”标记（闭眼粘贴前重放那一份时传 true，见 pasteNow）。之后同一份内容的重写（去掉前后补的空格、
    /// 两步粘贴贴完恢复、切换 App 换一份）都沿用：不带的话剪贴板工具又会去读，闭眼粘贴的核对就被它盖住了。set() 放新内容时清掉
    private func writeCombined(transient: Bool? = nil) {
        if let transient { transientContent = transient }
        stepImage = nil
        restoreWork?.cancel(); restoreWork = nil
        let item = NSPasteboardItem()
        writtenRich = wantsRich
        providedKey = nil
        if writtenRich {
            // 通知横幅的回复框：只给纯文本（只有说的话的那份）——回复发出去的只能是字，HTML / RTFD 里的图贴进去也发不出去
            item.setDataProvider(self, forTypes: BlindPaste.isNotificationUI(bundleID: frontBundleID) ? [.string] : [.html, .rtfd, .string])
        } else {
            // Lark 的图文格式也在被读时才给：飞书聊天框只读这一种，被读走才知道贴了（闭眼粘贴的核对要用）
            item.setDataProvider(self, forTypes: larkData == nil ? [.string] : [.string, Self.customDataType])
        }
        // 临时标记放在最后：只拿第一种格式的 App 拿到的是内容，不是这个空的标记
        if transientContent { item.setData(Data(), forType: Self.transientType) }
        let pb = pasteboard
        pb.clearContents()
        pb.writeObjects([item])
        combinedItem = item
        mode = .combined
        changeCount = pb.changeCount
        writtenAt = CFAbsoluteTimeGetCurrent()
    }

    /// 判断时的粘贴目标：最前面的 App，焦点在另一个 App 的浮窗里（Spotlight、Alfred）时还有那个 App（见 FocusDecision.frontPID）
    struct Expected {
        var front: pid_t
        var focus: pid_t?
    }

    /// 还是判断时的那个目标：中途换了 App 的话，⌘V 会发给没判断过的 App（不是输入框、被禁贴的也照样贴）。nil：不用核对（粘贴上一次的结果）
    private static func stillTarget(_ e: Expected?) -> Bool {
        guard let e else { return true }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == e.front else { return false }
        // 焦点在另一个 App 的浮窗里：浮窗还在才贴（关掉了 ⌘V 就发给了后面的 App）。只在按 ⌘V 之前问（同 AX.insertionContext）
        if let f = e.focus, f != e.front { return AX.focusedElement().map(AX.pid(of:)) == f }
        return true
    }

    /// 同 autoPaste，等到真按了 ⌘V（true）或者没贴（false，换了 App）再返回。删上一段的说明要等它删完（最多约 1 秒）才知道
    @MainActor
    func autoPasted(blind: Bool, expectedPID: pid_t?, focusPID: pid_t?, diag: RecordingDiag? = nil) async -> Bool {
        await withCheckedContinuation { c in
            autoPaste(blind: blind, expectedPID: expectedPID, focusPID: focusPID, diag: diag) { c.resume(returning: $0) }
        }
    }

    /// 贴进了通知的回复框：delay 秒后把内容换回按最前面的 App 挑的（对方 ⌘V 读剪贴板是几毫秒内的事，0.8 秒后早就读完了）
    func notificationPasted(after delay: Double) {
        notificationPasteGen = contentGen
        let gen = contentGen
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.contentGen == gen, self.focusOwnerOverride != nil else { return }
            self.focusOwnerOverride = nil
            if self.mode == .combined, self.pasteboard.changeCount == self.changeCount { self.writeCombined() }
        }
    }
    /// 自检用：当作焦点在这个进程的浮窗里（通知的回复框），按它挑内容
    func testFocusOwner(_ bundleID: String?) { focusOwnerOverride = bundleID; writeCombined() }

    /// 自动粘贴（光标在输入框里）：按一次 ⌘V；两步粘贴的 App 等文字贴进去后换成附件、再按一次，然后恢复剪贴板。
    /// blind：看不出光标在不在输入框，照样按（按之前重新放一份，见 blindWrittenAt）。
    /// expectedPID / focusPID：判断的是哪个 App（FocusDecision.frontPID / focusPID），按 ⌘V 之前核对；不是它了就不贴。
    /// done：最后贴没贴（true = 按了 ⌘V；false = 换了 App 没贴，调用方改弹卡片），每次调用正好一次。
    /// diag：录完自动粘贴时是这段录制的诊断（读输入框时的情况记在上面，见 AX.insertionContext）；快捷键粘贴不给
    func autoPaste(blind: Bool = false, expectedPID: pid_t? = nil, focusPID: pid_t? = nil, diag: RecordingDiag? = nil, done: ((Bool) -> Void)? = nil) {
        let expected = expectedPID.map { Expected(front: $0, focus: focusPID) }
        guard Self.stillTarget(expected) else { done?(false); return }
        // 焦点在通知横幅的回复框里（通知中心进程，不是最前面的 App，见 InputFocus.decide）：内容按它挑（只有说的话的纯文本），不按后面那个 App
        let owner = focusPID.flatMap { $0 == expectedPID ? nil : NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        let override = owner.flatMap { BlindPaste.isNotificationUI(bundleID: $0) ? $0 : nil }
        if override != focusOwnerOverride {
            focusOwnerOverride = override
            if mode == .combined, ownsClipboard { writeCombined() }
        }
        // 浏览器 / 编辑器：按 ⌘V 之前现读一次网页域名、焦点位置（这时对方没在等剪贴板，可以同步问）
        if let app = NSWorkspace.shared.frontmostApplication, let b = app.bundleIdentifier, Clipboard.readsFocus(b) {
            let pid = app.processIdentifier
            if Clipboard.chatGPTApps.contains(b) {
                // ChatGPT 的模式：后台这次已经读好了就用它；还没读好再现读，最多 0.15 秒、300 个元素（以前在主线程上把整棵树走一遍）。
                // 读不出来（超时、辅助功能树还没建好）时按 Chat 模式（nil）。纯语音（没有两步粘贴的目标）两种模式贴的一样，不用读
                if !targets.isEmpty, focusKeyPID != pid {
                    let r = Self.readFocusKey(bundleID: b, pid: pid)
                    if r.known {
                        focusKeyPID = pid
                        chatGPTKnown = (pid, r.key == Clipboard.chatGPTWorkKey, Date())
                        focusKey = r.key
                    } else {
                        // 读不出来：沿用刚读出来的，没有就按 Chat
                        focusKey = knownChatGPTKey(pid: pid)
                    }
                }
                rewriteIfNeeded()
            } else {
                let r = Self.readFocusKey(bundleID: b, pid: pid)
                // 读失败（超时、辅助功能树还没建好）时保留定时读到的结果，别把它清掉
                if let key = r.key { focusKey = key; focusSingleLine = r.singleLine; rewriteIfNeeded() }
            }
        }
        let t = target(for: frontBundleID)
        autoPasting = true
        // 输入框里已经有字：一整块（有截图、操作或分了段）前后各空一行；只是一句话的话按需补空格。
        // 给 Agent 和给 AI 的版本：输入框里已经有上一段的读法说明（最后那句）、而且就在光标前面（接着往下贴）：
        // 先把那句删掉，这次的结尾照常带上——整个输入框只在最后留一句。说明在别处（光标前面还有别的字）时不去删，
        // 这次就不再带（免得重复）。逐段粘贴（Notion）是一块一块插的，不用补。光标前后的字要在按 ⌘V 之前读（见 AX.insertionContext）
        var removeOld = 0
        var oldNote = ""
        var baseline: AX.InsertionContext?   // 按 ⌘V 之前输入框里的全文（贴完和它比，见 PasteCheck）
        let front = frontBundleID
        let inTerminal = Clipboard.focusInTerminal(bundleID: front)
        if inTerminal, affix != ("", "") || dropFooter { affix = ("", ""); dropFooter = false; writeCombined() }
        // 单行输入框（网页里的 <input>、搜索框）：只有说的话时把分段接成一行，免得空行被吞掉、英文句子粘在一起
        // 认不出的网页里的单行输入框（不贴图的版本）、拿图文混排版的 App 里的单行输入框（只读纯文本那一份：备忘录的搜索框、邮件的主题）也接成一行
        let single = mode == .combined && Self.joinsLines(inTerminal: inTerminal, pureVoice: targets.isEmpty && rich == nil, target: t?.name, wantsRich: wantsRich)
            && AX.focusedSingleLine()
        if single != oneLine { oneLine = single; writeCombined() }
        let blockwise = (t?.steps.count ?? 0) > 1 && !Clipboard.pastesWebImages(t?.name ?? "")   // 逐段粘贴（Notion）；认不出的网页只是截图一张张贴，文字照常
        if mode == .combined, !inTerminal, !blockwise, let ctx = AX.insertionContext(beforeLimit: 4000, afterLimit: 4000, diag: diag) {
            baseline = ctx
            // 这次贴的内容自己结尾带着说明，才去删上一段的（只有一句话、没有操作的录制不带说明：删了旧的就一句都没了）
            let newHasNote = t == nil ? Self.lastParagraph(agentText).contains(Storage.guideReference) : Self.endsWithAINote(t!.text)
            let mine = t.flatMap { Self.aiNote(endingOf: $0.text) }
            // 能删的旧说明：给 Agent 的版本是那句链接；给 AI / 网页的是这一版的说明，或者被它包含的那句（这次标了“图N”、上次没标的
            // “不带截图”的那句，见 notes(replacedBy:)——同一个网站第一次没标、记下能贴图之后标了）
            let markers: [String] = wantsRich || !newHasNote ? [] : (t == nil ? [Storage.guideReference] : mine.map(Self.notes(replacedBy:)) ?? [])
            // 只删认得出的那句（和这一版的说明一字不差，空白不算），带录屏路径的长版、用户自己写的含链接的话都不删；
            // 有组合字符的文字（印地语、泰语的元音符号）不删：有的输入框按码位退格，按字数删会删不干净。
            // 按原样的字找、数退格（rawBefore）：说明那段里、后面夹着零宽字符的认不出来，就不删（去掉零宽字符再数会和输入框对不上）
            for marker in markers where removeOld == 0 {
                if let note = Self.trailingNote(ctx.rawBefore, marker: marker), Self.isKnownNote(note),
                   note.count == note.unicodeScalars.count { removeOld = note.count; oldNote = note }
            }
            // 上一次的截图贴在这个框里：说明后面可能跟着辅助功能里看不到的截图，按退格先删掉的是截图。不删，这次照下面的规则带不带说明
            if removeOld > 0, let last = lastImageField, let el = ctx.element, CFEqual(last, el) { removeOld = 0; oldNote = "" }
            let before = removeOld > 0 ? AX.withoutZeroWidth(String(ctx.rawBefore.trimmingTrailingWhitespace().dropLast(removeOld))) : ctx.before
            let around = before + ctx.after
            // 输入框里别处已经有说得一样多（或更多）的说明：这次不再带。只有“不带截图”那句时，标了“图N”的这次照样带上自己的
            let drop = removeOld == 0 && !wantsRich
                && (t == nil ? around.contains(Storage.guideReference) : mine.map { Self.notes(covering: $0).contains { around.contains($0) } } ?? false)
            let full = wantsRich ? (rich?.plainText ?? "") : t.map { drop ? Self.withoutAINote($0.text) : $0.text } ?? (drop ? Self.withoutFooter(agentText) : agentText)
            let text = oneLine ? SessionWriter.oneLine(full) : full
            let block = text.contains("\n") || rich?.pieces.contains { if case .image = $0 { return true }; return false } == true
            let a = Self.affix(text: text, before: String(before.suffix(2)), after: String(ctx.after.prefix(1)), block: block)
            if a != affix || drop != dropFooter { affix = a; dropFooter = drop; writeCombined() }
        }
        // 按退格、⌘V 之前先等修饰键松开（最多 0.8 秒）：用户松开 fn 结束录音时可能还按着别的键（⌃fn 叫出另一个语音输入之后的 ⌃），
        // 有的 App 照“现在按着哪些键”算，收到的就成了 ⌃⌘V，什么都没贴（见 AX.pressPaste）。平时什么都没按着，不多等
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
                // 等过修饰键（用户可能在这段时间里打了字）：按 ⌘V 之前的全文重新读一次
                let base = waited > 0 && baseline != nil ? AX.insertionContext(beforeLimit: 0, afterLimit: 0, placeholder: false) : baseline
                done?(self.pasteNow(t, blind: blind, expected: expected, baseline: base, diag: diag))
                return
            }
            // 上一段末尾那句说明（这次结尾会带上新的）：按退格删掉。有的输入框读到的文字和实际差一点（末尾多一个并不存在的换行），
            // 删完等输入框里的字不再变化（Chrome / Electron 的退格是排队处理的，读早了会以为还剩、多删用户的字）再读一次光标前面：
            // 还剩说明开头的一两个字（比如“（”）就补删，最多补 2 个，然后再粘贴。中途换了 App：不再往那边删、也不贴
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { self.abortPaste(); done?(false); return }
            AX.pressBackspace(removeOld)
            Self.waitForStableText(until: CACurrentMediaTime() + 0.8, last: nil) { [weak self] before in
                guard let self else { done?(false); return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { self.abortPaste(); done?(false); return }
                let extra = before.map { min(2, Self.leftoverPrefix($0, of: oldNote)) } ?? 0
                // 删过字：按 ⌘V 之前的全文重新读一次（这时对方没在等剪贴板，可以问）。补删过的等字再稳下来才读：
                // 退格是排队处理的，读早了，⌘V 没贴上时晚到的补删会被当成“输入框变了”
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

    /// 焦点在单行输入框里时要不要把分段接成一行（真的是不是单行另读 AX.focusedSingleLine）：只有说的话的、认不出的网页里不贴图的版本、
    /// 拿图文混排版的 App（纯文本那一份）。给 Agent 的、给 AI 的版本不接（操作、说明要分行），终端里不接
    static func joinsLines(inTerminal: Bool, pureVoice: Bool, target: String?, wantsRich: Bool) -> Bool {
        !inTerminal && (pureVoice || target == Clipboard.webTextTargetName || wantsRich)
    }

    /// 没按 ⌘V（中途换了 App）：这次为它补的空格、去掉的说明都不要了，剪贴板换回平常那份
    private func abortPaste() {
        autoPasting = false
        guard affix != ("", "") || dropFooter || oneLine else { return }
        affix = ("", ""); dropFooter = false; oneLine = false
        if mode == .combined, pasteboard.changeCount == changeCount { writeCombined() }
    }

    @discardableResult
    private func pasteNow(_ t: PasteTarget?, blind: Bool = false, expected: Expected? = nil, baseline: AX.InsertionContext? = nil,
                          diag: RecordingDiag? = nil) -> Bool {
        // 按 ⌘V 之前最后核对一次（读 ChatGPT 的模式、删上一段的说明都要等一会儿）
        guard Self.stillTarget(expected) else { abortPaste(); return false }
        let owned = prepareForPaste(blind: blind)
        // 认不出的网页：记下按 ⌘V 那一刻的焦点，截图只贴进这个输入框（这时对方还没在等剪贴板，可以同步问）
        webFocusAtPaste = Clipboard.pastesWebImages(t?.name ?? "") ? AX.focusedElement() : nil
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let mods = (hid: CGEventSource.flagsState(.hidSystemState), session: CGEventSource.flagsState(.combinedSessionState))
        lastAttempt = PasteAttempt(at: CFAbsoluteTimeGetCurrent(), pid: front, element: baseline?.element,
                                   value: baseline?.element == nil ? nil : baseline?.value)
        lastPasteAt = lastAttempt!.at
        lastPastedAgentVersion = contentKey() == "agent"
        readTypesSincePaste = []
        AX.pressPaste()
        // 按完再看屏幕最上面的窗口、焦点是谁的（查窗口列表要几毫秒到几十毫秒，不拖慢 ⌘V；焦点只用按之前已经读好的，不再问对方 App）
        let focus = baseline?.element ?? webFocusAtPaste
        // 焦点是判断时认定的那个浮窗（Spotlight、通知的回复框）的也算：⌘V 本来就是发给它的
        let focusOwner = focus.map { AX.pid(of: $0) == front || AX.pid(of: $0) == expected?.focus ? "front" : "other" } ?? "unknown"
        let topOwner = Self.topWindowOwner().map { $0 == front ? "front" : "other" } ?? "none"
        lastAttempt?.elsewhere = focusOwner == "other" || topOwner == "other"
        if let diag { Self.recordPasteMoment(diag, focusOwner: focusOwner, topOwner: topOwner, mods: mods, owned: owned) }
        if t?.name == Clipboard.webTextTargetName { webTextNotice() }   // 单行输入框：截图没贴，说清楚
        if focusOwnerOverride != nil { notificationPasted(after: 0.8) }
        if affix != ("", "") || dropFooter || oneLine {
            // 只这一次：之后手动再贴不带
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

    /// 按 ⌘V 之前：剪贴板放进去之后又被别的内容换掉了（别的语音输入贴完把剪贴板“恢复”成它开始时的内容、剪贴板工具……），
    /// 照样按 ⌘V 贴出去的是别人的东西。自动粘贴贴的一定是这次的结果，重新放一份（闭眼粘贴的照样带临时标记）。
    /// 返回按之前剪贴板还是不是我们的。我们已经不管剪贴板了（mode == .none：放的是录制目录的路径之类）就不动
    @discardableResult
    func ensureOwned(blind: Bool) -> Bool {
        guard replacedByOthers else { return true }
        if mode == .combined { rewriteForCheck(blind: blind) }
        return false
    }

    /// 按 ⌘V 之前：剪贴板被别人换掉了就放回这次的结果（ensureOwned）。剪贴板里这份不带临时标记（系统的通用剪贴板放进去十几毫秒后就读、
    /// 剪贴板历史工具、一切到前台就读剪贴板的 App），或者带标记的已经被读过：
    /// 系统缓存了它，对方贴的时候直接用缓存、不来问我们，就看不出贴没贴上——以前录完马上被 Raycast 这类工具读过，闭眼粘贴几乎从不提示没贴进去；
    /// 输入框收下了字却不显示的（claude.ai 把长段粘贴变成附件）只能靠“被读走”看出贴上了（见 PasteCheck）。
    /// 这时重新放一份带“临时内容”标记的：缓存作废，对方要贴一定来问；系统和历史工具不读这一份。
    /// 核对完再放回不带标记的同一份，历史工具照常记下（restorePlainLater）。带标记的、还没人读过就不用重放：对方要贴一定会来问。
    /// 返回按之前剪贴板还是不是我们的
    @discardableResult
    func prepareForPaste(blind: Bool) -> Bool {
        let owned = ensureOwned(blind: blind)
        // 不带标记的一律重放（被读的那一下可能还在路上：App 卡着时系统那一下晚到，按时间分不出来）；带标记的被读过才重放
        if mode == .combined, ownsClipboard, !transientContent || readAt >= writtenAt { rewriteForCheck(blind: blind) }
        return owned
    }

    /// 按 ⌘V 之前重新放一份带临时标记的（见 prepareForPaste）：闭眼粘贴记下放的时间（之后被读走才算贴了）；
    /// 本来不带标记的，核对完放回不带标记的（restorePlainLater）
    private func rewriteForCheck(blind: Bool) {
        let wasPlain = !transientContent
        writeCombined(transient: true)
        if blind { blindWrittenAt = CFAbsoluteTimeGetCurrent() } else if wasPlain { restorePlainLater() }
    }

    /// 贴完核对完了（PasteCheck 最晚约 11 秒，见 PasteCheck.lateWatch）：剪贴板还是这一份、没在接着贴，就放回不带临时标记的同一份，
    /// 剪贴板历史工具照常记下这次的结果（放进去时它们可能还没来得及读：系统十几毫秒就读走了，历史工具一般半秒才看一次）
    private func restorePlainLater(after delay: Double = 12, tries: Int = 10) {
        let gen = contentGen
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.contentGen == gen, self.transientContent, self.pasteboard.changeCount == self.changeCount else { return }
            // 还在接着贴（截图、附件）：过一会儿再看
            guard self.mode == .combined, !self.autoPasting else {
                if tries > 1 { self.restorePlainLater(after: 3, tries: tries - 1) }
                return
            }
            self.writeCombined(transient: false)
        }
    }

    /// 按 ⌘V 那一刻的情况记进这段录制的诊断（只记有没有、是不是同一个 App，不记 App 名字和内容）：
    /// 那时还按着哪些修饰键（键盘上实际的、系统按事件算的）、焦点输入框是不是最前面那个 App 的、
    /// 屏幕最上面的普通窗口是不是它的（别的 App 的浮窗抢了键盘时不是）、剪贴板是不是还是我们放的那份
    private static func recordPasteMoment(_ diag: RecordingDiag, focusOwner: String, topOwner: String, mods: (hid: CGEventFlags, session: CGEventFlags),
                                          owned: Bool) {
        diag.set("paste_mods_hid", AX.modifierNames(mods.hid.intersection(AX.diagModifiers)))
        diag.set("paste_mods_session", AX.modifierNames(mods.session.intersection(AX.diagModifiers)))
        diag.set("paste_focus_app", focusOwner)
        diag.set("paste_top_window", topOwner)
        diag.set("paste_owned", owned)
    }

    /// 屏幕上最上面的普通窗口（第 0 层，不算菜单栏、浮在上面的面板）是哪个进程的
    static func topWindowOwner() -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return topWindowOwner(in: list, me: getpid())
    }

    /// 同上（自检用）：不算 Say Here 自己的窗口（设置向导用 orderFrontRegardless 放到最前，不抢键盘）、
    /// 看不见的（透明度 0）、很小的（不到 40×40 点：别的 App 放在屏幕上的隐形小窗口、拖拽占位）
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

    /// 第一段文字已经贴进去了（自动粘贴，或者用户自己按了一次 ⌘V）：剩下的几段接着替他贴完，不用一次次按。
    /// 逐段粘贴（Notion）：图、文字、图……；两步粘贴（Slack、Telegram 等）：截图和录屏。贴完恢复剪贴板
    /// lookBack：用户自己按的 ⌘V，我们收到按键时 App 可能已经读完了，往前多看一点；我们自己按的不往前看
    /// （刚写进剪贴板就被剪贴板历史工具读走的那一下，不能当成目标 App 读了）。
    /// requireRead：闭眼粘贴的——文字真被读走了才接着贴附件 / 下一段（最多等 1.8 秒，和 PasteCheck 下结论同时）；一直没被读走就什么都不做。
    /// 以前到时间照样贴附件：文字没贴进去、附件贴进去了，用户照“没贴进去”的提示再按一次 ⌘V，附件又贴一遍
    private func continueSequence(_ t: PasteTarget, lookBack: Double = 0, requireRead: Bool = false) {
        autoPasting = true
        let pressed = CFAbsoluteTimeGetCurrent() - lookBack
        let maxWait = requireRead ? 1.8 : 0.6
        // 闭眼粘贴：接着贴之前核对剪贴板还是按 ⌘V 时那一份（我们自己也没换过：放了新内容的不算）、最前面还是那个 App（按 pid，不按 bundle ID）。
        // 闭眼粘贴的焦点读不到，不会为它补空格、去说明，按 ⌘V 之后不会再自己改写剪贴板
        let count = changeCount, front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let unchanged = { [weak self] () -> Bool in
            guard let self else { return false }
            return !requireRead || (self.changeCount == count && NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
        }
        if t.steps.count > 1 {
            let web = Clipboard.pastesWebImages(t.name)
            let host = focusKey   // 截图贴完核对的结果记在这个网站名下（WebImageMemory）
            // 又贴了一次：上一次贴完还在跑的核对作废（不然它把这一次的变化当成上一次贴进去了，记错、提示错）
            if web { webVerifyID += 1; webSequenceAt = CFAbsoluteTimeGetCurrent() }
            afterRead(since: pressed, margin: web ? 0.3 : 0.2, maxWait: maxWait, requireRead: requireRead) { [weak self] in
                guard let self, unchanged() else { self?.autoPasting = false; return }
                guard web else { self.autoStep(t, 1); return }
                self.webHost = host
                // 认不出的网页：贴图之前先看一眼焦点（文字已经贴进去了，对方没在等剪贴板，可以问；在后台读，浏览器卡住也不拖住主线程）。
                // 读不出来、单行输入框、密码框：不贴图，说清楚截图没贴
                self.webProbe = nil
                self.probeWeb { probe in
                    guard self.mode == .combined, self.isFront(t) else { self.stopWebSequence(); return }
                    // 按 ⌘V 之后焦点换了（文字贴进去之前就点了别处）：截图不贴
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
        // 等 App 读走文字、放进输入框（Electron 类的 App 是异步读剪贴板的），再换成附件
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

    /// 给 AI 的版本最后那句读法说明（“以上是我边操作屏幕边说的话……”）
    static func endsWithAINote(_ text: String) -> Bool { aiNote(endingOf: text) != nil }

    /// 给 AI 的两种结尾：带截图的（“图N 是按顺序附上的第 N 张截图”）、不带截图的（认不出的网页里的单行输入框）
    /// 网页版的两句（“▸ 开头的是鼠标操作”，见 Clipboard.webActionMarker）也在里面：去掉、认出旧说明时几种一起认
    static var aiNotes: [String] { [L.t("clip.aiNote"), L.t("clip.aiNoteNoImages"), L.t("clip.webNote"), L.t("clip.webNoteNoImages")] }
    /// 带“图N”那句的两种写法（操作行“> ”开头的、“▸”开头的）；不带截图的两种
    static var notesWithImages: [String] { [L.t("clip.aiNote"), L.t("clip.webNote")] }
    static var notesNoImages: [String] { [L.t("clip.aiNoteNoImages"), L.t("clip.webNoteNoImages")] }
    static func aiNote(endingOf text: String) -> String? { aiNotes.first { text.hasSuffix($0) } }
    /// 这句说明可以替换掉的旧说明（输入框末尾的，见 autoPaste）：标了“图N”的那句也说了“不带截图”那句的内容，两种都能换；
    /// “不带截图”的只换同一句（换掉“图N”那句，上一段里的“图N”就没人解释了）
    /// 末尾的旧说明不管是“> ”还是“▸”写法都换成这一句（升级前贴的“> ”那句换成新的）
    static func notes(replacedBy note: String) -> [String] { notesWithImages.contains(note) ? aiNotes : notesNoImages }
    /// 输入框里已经有哪几句时，这句就不用再带：说得一样多或更多的（“不带截图”的那句被“图N”那句包含）
    /// 只认同一种写法的：框里别处只有“> ”那句时，“▸”开头的这几行没人解释，这次照样带上自己的（换不掉别处那句，只能两句都在）
    static func notes(covering note: String) -> [String] {
        let sameStyle = [L.t("clip.webNote"), L.t("clip.webNoteNoImages")].contains(note)
            ? [L.t("clip.webNote"), L.t("clip.webNoteNoImages")] : [L.t("clip.aiNote"), L.t("clip.aiNoteNoImages")]
        return notesWithImages.contains(note) ? [note] : sameStyle
    }

    /// 光标前面最后一段是读法说明（含 marker 的那一段，后面只剩空白）：返回这一段的文字（要往回删的就是它，不含后面的空白——
    /// 有的输入框读出来末尾多一个并不存在的换行，算进去会少删一个字）；不是（说明不在光标前，或者后面还有别的字）返回 nil
    static func trailingNote(_ before: String, marker: String) -> String? {
        let b = before.trimmingTrailingWhitespace()
        guard let r = b.range(of: marker, options: .backwards) else { return nil }
        guard b[r.upperBound...].firstIndex(of: "\n") == nil else { return nil }   // 说明后面还有别的行
        let paraStart = b[..<r.lowerBound].lastIndex(of: "\n").map { b.index(after: $0) } ?? b.startIndex
        guard paraStart > b.startIndex else { return nil }   // 整个输入框只有这一句：不是接着上一段贴，不删
        return String(b[paraStart...])
    }

    /// 认得出的读法说明：给 AI 的那句、给 Agent 的短结尾（不比空白：有的输入框会把空格换掉）
    static func isKnownNote(_ s: String) -> Bool {
        func squash(_ x: String) -> String { x.filter { !$0.isWhitespace } }
        let p = squash(s)
        return (aiNotes + [Storage.footer(video: nil), L.t("out.footerShort", Storage.guideReference)]).contains { squash($0) == p }
    }

    /// 每 50 毫秒读一次光标前面的字，连续两次一样（或者到了 until）就交给 done；读不到时给 nil
    static func waitForStableText(until: Double, last: String?, _ done: @escaping (String?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let now = AX.insertionContext(beforeLimit: 200, afterLimit: 0, placeholder: false)?.rawBefore   // 原样的字，和删的时候数的一致
            if (now != nil && now == last) || CACurrentMediaTime() >= until { done(now); return }
            waitForStableText(until: until, last: now, done)
        }
    }

    /// 光标前面还剩说明开头的几个字（退格少删了）：返回还要删几个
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

    /// 去掉最后那句读法说明（“（以上用户一边操作一边口述，读法见 …）”）。带录屏路径的那种（一张截图都没有时）留着：路径别处没有
    static func withoutFooter(_ text: String) -> String {
        guard let r = text.range(of: "\n\n", options: .backwards) else { return text }
        let last = text[r.upperBound...]
        guard last.contains(Storage.guideReference), !last.contains(".mp4") else { return text }
        return String(text[..<r.lowerBound])
    }

    /// 粘贴进已经有字的输入框时前后补什么。before：光标前最多两个字；after：光标后一个字
    static func affix(text: String, before: String, after: String, block: Bool) -> (String, String) {
        guard !text.isEmpty else { return ("", "") }
        if block {
            // 一整块：和前后的字之间空一行
            var pre = ""
            // 换行按任何一种算（\r\n 是一个字符，和 "\n" 不相等）
            if let last = before.last, !last.isNewline { pre = "\n\n" } else if before.count == 2, before.first?.isNewline == false, before.last?.isNewline == true { pre = "\n" }
            let post = after.isEmpty || after.first?.isNewline == true ? "" : "\n\n"
            return (pre, post)
        }
        // 一句话：拉丁文字之间补空格，中日韩文字、括号引号旁边不补
        func cjk(_ c: Character) -> Bool {
            c.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
        }
        var pre = "", post = ""
        if let b = before.last, let f = text.first, !b.isWhitespace, !cjk(b), !cjk(f), !"([{\"'“‘/".contains(b) { pre = " " }
        if let a = after.first, let l = text.last, (a.isLetter || a.isNumber), !cjk(a), !cjk(l) { post = " " }
        return (pre, post)
    }

    /// 自检（--paste-context-check）：光标前后的字（AX.context、AX.showsOnlyPlaceholder）和前后补什么（affix）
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
        /// 读到这样的输入框（全文、光标、提示文字、各段字）时，整块 / 一句话贴进去前后补什么
        func pasted(_ value: String, at loc: Int, length: Int = 0, placeholder: String? = nil, parts: [(String, Bool)]? = nil, lark: Bool = false,
                    block: Bool = true, text: String = "第一段\n\n第二段") -> Pair {
            let ctx = AX.context(text: value, range: CFRange(location: loc, length: length), beforeLimit: 4000, afterLimit: 4000,
                                 placeholderOnly: empty(value, at: loc, placeholder: placeholder, parts: parts, lark: lark))
            let (a, b) = affix(text: text, before: String(ctx.before.suffix(2)), after: String(ctx.after.prefix(1)), block: block)
            return Pair(a: a, b: b)
        }
        let none = Pair(a: "", b: "")
        // 几段话贴进飞书空的输入框，上面多出空行。实测空输入框读出来是提示文字“Message <群名>”（不可编辑）、
        // 换行，再加三行零宽空格（可编辑），光标在提示文字和换行后面（23）
        let larkEmpty = "Message Design Reviews\n\u{200B}\n\u{200B}\n\u{200B}"
        let larkParts: [(String, Bool)] = [("Message Design Reviews", false), ("\u{200B}", true), ("\u{200B}", true), ("\u{200B}", true)]
        check("飞书空输入框（只有提示文字）：整块前后什么都不补", pasted(larkEmpty, at: 23, parts: larkParts), none)
        check("飞书空输入框：一句话前后什么都不补", pasted(larkEmpty, at: 23, parts: larkParts, block: false, text: "好的"), none)
        check("飞书空输入框：算只有提示文字", empty(larkEmpty, at: 23, parts: larkParts), true)
        check("中文提示文字、单独一行：算空的", empty("发送给 Design Reviews\n\u{200B}", at: 19, parts: [("发送给 Design Reviews", false), ("\u{200B}", true)]), true)
        check("提示文字后面是 \\r\\n：算空的", empty("Message Design Reviews\r\n\u{200B}", at: 24, parts: [("Message Design Reviews", false), ("\u{200B}", true)]), true)
        // 拿不准就当有字（多空一行无妨，粘在一起不行）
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
        // 只有对上了提示文字的样子才往下读各段字（跨进程、要花时间）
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
        // 飞书和自己的会话（实测 2026-11-25）：空输入框读出来的样子和群聊一样，但提示文字也报成可编辑（四段都可编辑，同在一组里）。
        // 打出来的字每段末尾跟着一个零宽空格：打了“abc”是“abc\u{200B}\n\u{200B}\n\u{200B}”（光标 3），
        // 再按 Shift+Enter 是“abc\u{200B}\n\u{200B}\n\u{200B}\n\u{200B}”（光标 5，分成两组），只插一个 @ 是“\u{200B}\n@Sophia \n…”（光标 9）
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
        // ChatGPT（ProseMirror，实测 2026-11-26）：空输入框读出来是提示文字“Ask ChatGPT”加换行，这段字在 class 带 placeholder 的段落里，
        // 聚焦时光标在 0（提示文字前面）。以前当成后面有字：整块后面多空一行，一句英文后面多一个空格
        /// label：输入框的描述（ChatGPT 的就是提示文字）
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
        // 另一种 ChatGPT 输入框（实测）：placeholder 段落里只报了提示文字的前 14 个字，全文是完整的
        check("placeholder 段落只报了提示文字的开头（描述也一样）：算空的",
              gpt("Where should we start today?\n", at: 0, parts: [("Where should w", true, true)], label: "Where should w"), true)
        check("输入框没有描述、或者全文不以描述开头：不往下读，照旧当有字",
              [gpt(gptEmpty, at: 0, parts: gptParts, label: nil), gpt(gptEmpty, at: 0, parts: gptParts, label: "Message ChatGPT")], [false, false])
        check("全文有两段（中间换行）：不算空的", gpt("Ask ChatGPT\nabc\n", at: 0, parts: gptParts), false)
        check("读不到各段字（超时）：不算空的", gpt(gptEmpty, at: 0, parts: nil), false)
        // 往下读各段字（跨进程，最多 0.12 秒，在按 ⌘V 之前）：只给看着像空输入框的读，打了字的不读；各段字只读一次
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
        // 飞书里已经有字：照常
        check("飞书里已经有字：整块照常空一行", pasted("看一下这个\n\u{200B}", at: 5, parts: [("看一下这个", true), ("\u{200B}", true)]), Pair(a: "\n\n", b: ""))
        check("飞书里已经有中文：一句话不补空格", pasted("看一下这个\n\u{200B}", at: 5, parts: [("看一下这个", true), ("\u{200B}", true)], block: false, text: "好的"), none)
        check("飞书里已经有英文：一句话补一个空格", pasted("Hello\n\u{200B}", at: 5, parts: [("Hello", true), ("\u{200B}", true)], block: false, text: "world"),
              Pair(a: " ", b: ""))
        // 零宽字符不算字
        check("只有零宽空格：前后都不补", pasted("\u{200B}", at: 1), none)
        check("BOM、词连接符：前后都不补", pasted("\u{FEFF}\u{2060}", at: 1), none)
        check("光标后面是零宽空格加换行：后面不补", pasted("你好\n\n\u{200B}", at: 4), none)
        check("光标后面是零宽空格加字：后面空一行", pasted("\u{200B}后面的字", at: 0), Pair(a: "", b: "\n\n"))
        check("光标前面是字加零宽空格：前面空一行", pasted("前面的字\u{200B}", at: 5), Pair(a: "\n\n", b: ""))
        check("一句话：零宽空格不挡着补空格", pasted("Hello\u{200B}", at: 6, block: false, text: "world"), Pair(a: " ", b: ""))
        // 换行：\r\n 和 \n 一样
        check("光标前面是字加 \\n：补一个换行", pasted("abc\n", at: 4), Pair(a: "\n", b: ""))
        check("光标前面是字加 \\r\\n：一样补一个换行", pasted("abc\r\n", at: 5), Pair(a: "\n", b: ""))
        check("光标后面是 \\r\\n：后面不补", pasted("abc\r\ndef", at: 3), Pair(a: "\n\n", b: ""))
        // 报了 AXPlaceholderValue 的原生输入框
        check("提示文字就是全文（iMessage）：当成空的", pasted("iMessage", at: 8, placeholder: "iMessage"), none)
        check("有提示文字、全文是别的：照常", pasted("在吗", at: 2, placeholder: "iMessage"), Pair(a: "\n\n", b: ""))
        check("空的输入框（全文是空的）：前后都不补", pasted("", at: 0, placeholder: "iMessage"), none)
        // 删上一段的读法说明：按原样的字找（rawBefore），说明里、后面夹着零宽字符就认不出来、不删（去掉零宽字符再数退格会和输入框对不上）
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

    /// 后台读一次焦点（认不出的网页贴截图前后），读完回主线程。读的这段时间里作废了（放了新内容、开始录音、用户自己又按了 ⌘V）、
    /// 剪贴板换了：什么都不做（不然卡住的一次读取回来，会把上一段录制的截图贴到新结果上）
    private func probeWeb(_ next: @escaping (AX.WebImageProbe?) -> Void) {
        let hop = webHop()
        focusQueue.async {
            let probe = AX.webImageProbe()
            DispatchQueue.main.async { [weak self] in self?.finishHop(hop) { next(probe) } }
        }
    }

    /// 一跳回来：还活着（没作废、剪贴板还是这一份）就接着做；死了就停下、把剪贴板换回平常那份（不然停在截图上，
    /// 用户下一次 ⌘V 贴出来的是一张图）。放了新内容的（新的录音结果）不动：剪贴板、autoPasting 归新的那段管
    /// 剪贴板“还是我们的”看 pasteboard.changeCount == changeCount：我们自己重写同一份内容会跟着更新 changeCount，只有别的 App 放了东西才对不上
    func finishHop(_ hop: WebHop, _ next: () -> Void) {
        if alive(hop), pasteboard.changeCount == changeCount { next(); return }
        if hop.gen == contentGen { stopWebSequence() }
    }

    /// 认不出的网页的截图不贴了（焦点换了、作废了、开始录音了）：放开自动粘贴，剪贴板还是我们的、停在某一张截图上的话换回平常那份
    func stopWebSequence() {
        autoPasting = false
        webProbe = nil
        stepImage = nil
        if mode != .combined, mode != .none, pasteboard.changeCount == changeCount { writeCombined() }
    }

    /// 一次跨线程的“接着贴”：出发时的作废编号和剪贴板版本，回来时还一样才接着做
    /// 出发时的作废编号、内容代数、核对编号（不带 changeCount：我们自己重写同一份内容时它也变，见 contentGen）
    struct WebHop: Equatable { let id: Int; let gen: Int; let verify: Int }
    func webHop() -> WebHop { WebHop(id: readWaitID, gen: contentGen, verify: webVerifyID) }
    func alive(_ h: WebHop) -> Bool { h.id == readWaitID && h.gen == contentGen && h.verify == webVerifyID }

    /// 认不出的网页贴完截图：过一会儿（上传预览要一点时间，慢的要好几秒）读焦点附近，和贴之前比。多出图片、焦点里的字变了（GitHub 的上传标记）、
    /// 输入框或附近一圈变高、光标挪了（Chrome 往 contenteditable 里插的图辅助功能树里看不到，输入框到了最高也不再变高）：贴进去了；
    /// 1.5、3.5、6.5 秒三次都没变：提示“可能没贴进去”。读不准的（焦点换了、读超时）、作废了（新内容、开始录音）不提示。
    /// 看出贴进去了 / 三次都没变：记在这个网站名下（WebImageMemory，下次照它挑标不标“图N”、贴不贴图）；读不准的、作废了不记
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
                    // 记结果之前核对还是那个网站（过了 1 分钟不再定时读网址，切了标签页再按 ⌘V 的话，host 可能是上一个网站的）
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

    /// 截图贴完核对的一次结果怎么办（纯函数，自检用）
    enum WebVerifyStep: Equatable {
        case landed, uncertain, again, missed
        /// 记进 WebImageMemory 的：贴进去了 true、三次都没变 false；读不准的、还要再看的不记
        var remember: Bool? { self == .landed ? true : self == .missed ? false : nil }
    }
    /// 这次核对的结果能不能记下（纯函数，自检用）：还是那个网站；记“能”的还要贴截图之后用户没自己打过字——
    /// 看出“贴进去了”靠的有字数、光标变了，用户打字也会让它们变（贴不了图的网站会被记成能贴）。“不能”是三次都没变，打字不影响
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

    /// 这个网站能不能贴截图：本机自己贴过的结果（WebImageMemory）优先，没贴过再看大家测出来的名单（PasteDomains），都没有 nil（第一次试）
    static func knownImages(_ host: String) -> Bool? { WebImageMemory.lookup(host) ?? PasteDomains.lookup(host) }

    /// 记下这个网站能不能贴图。剪贴板还是这一份、前台还是这个网站的话，按新的结果换一份（再按 ⌘V 就是对的版本：
    /// 能贴的标“图N”，不能贴的只贴文字。不换的话系统缓存着第一次给出去的文字）
    private func rememberWebImages(_ host: String, ok: Bool) {
        WebImageMemory.record(host, ok: ok)
        PasteDomains.report(host, landed: ok)   // 开着“帮助改进”才报，见 PasteDomains
        if focusKey == host { rewriteIfNeeded() }
    }

    /// 单行输入框（不贴图的版本）：截图没贴，这份内容只说一次
    private func webTextNotice() {
        guard !webTextHinted else { return }
        webTextHinted = true
        webImagesNotPasted()
    }

    /// 截图确实没贴（单行输入框、读不出焦点、中途换了输入框）：说清楚，按钮在访达里选中这几张截图（拖进输入框就行）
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

    /// 开始录音：还没跑完的“截图贴进去没有”的核对、还在后台跑的那一跳作废（PasteCheck.cancel 调；那一跳回来时停下、把剪贴板换回来）
    func cancelWebChecks() { webVerifyID += 1 }

    // 自检用（--web-paste-check，配一个私有剪贴板）：放进内容、停在第 k 张截图上、现在是什么状态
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
    /// 我们自己把同一份内容重写一遍（粘贴后去掉补的空格、切换 App 时换一份都是这样）
    func testRewrite() { writeCombined() }
    /// 调试（--paste-preview）：放进一次录制的内容，当作 front 在最前面（focusKey：浏览器的域名 / 在线文档 / 编辑器的 AI 对话框）。
    /// 不装监听、不定时读焦点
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
    /// 最前面的 App 现在会拿到的粘贴目标名（nil：给 Agent 的版本 / 图文混排）
    var currentTargetName: String? { target(for: frontBundleID)?.name }
    /// 当作焦点在单行输入框里（不读 AX）：剪贴板里的文字接成一行
    func testOneLine(_ on: Bool) { oneLine = on; writeCombined() }
    /// 当作刚按了 ⌘V（不真的按）：之后被读走的才算这次的
    func testMarkPaste() { lastPasteAt = CFAbsoluteTimeGetCurrent(); readTypesSincePaste = [] }
    /// 放进带截图的内容（图文混排版也有）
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

    /// 自动逐段粘贴第 k 段：上一段已经被读走、贴好了，换成这一段再按 ⌘V；等它被读走后接着下一段
    /// （文字读走后 0.15 秒；图片文件读走后 App 还要读文件、建图片块，等 0.5 秒。一直没收到被读的信号就按原来的固定时长：文字 0.6 秒、图片 1.2 秒）。
    /// 认不出的网页：第 2 张起每张贴之前在后台核对焦点还是贴第一张时那个输入框（不是单行、不是密码框），换了就停、提示剩下的没贴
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
        // 认不出的网页的一张截图：在后台把图转成 PNG、第 2 张起再核对焦点（只读角色、焦点，不数图），回来再贴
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

    /// 截图转成 PNG（ImageIO，不经过 NSImage / TIFF：一张截图的 TIFF 有二十多 MB）。在后台调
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

    /// 等剪贴板内容在 since 之后被读走，再过 margin 秒执行 next；最多等 maxWait 秒。
    /// 收不到信号的情况（内容早被读过、系统直接用了缓存）就退回原来的固定等待，不会比原来慢。
    /// requireRead：到时间还没被读走就先不执行 next（闭眼粘贴，见 continueSequence），自动接着贴先停下（autoPasting 放开，
    /// 用户自己按 ⌘V 照常两步贴完，见 handleKey）。App 慢、在 PasteCheck 还在看的那段时间里才读走的（它会把“没贴进去”收回）：
    /// 那时还是这个 App 在最前面、剪贴板还是这份（next 里自己核对），就接着贴——不然字贴上了、截图没贴，也不提示。
    /// 用户自己按了 ⌘V（handleKey 另起一次 afterRead，readWaitID 变了）就不管了
    private func afterRead(since: CFAbsoluteTime, margin: Double, maxWait: Double, requireRead: Bool = false, _ next: @escaping () -> Void) {
        readWaitID += 1
        let id = readWaitID
        blindPending = requireRead
        var fired = false, read = false
        // 作废了（voidSequence：放了新内容、开始录音、闭眼粘贴后切换了 App）就不再接着贴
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

    /// 作废还在等的“接着贴”（两步粘贴的附件、逐段粘贴的下一段，包括闭眼粘贴晚到的读取）：放了新内容（set）、开始新的录音（PasteCheck.cancel）、
    /// 闭眼粘贴后切换了 App。以前只靠 readWaitID，放了新内容后被剪贴板工具读一下，就把上一段的截图贴了出去
    func voidSequence() {
        readWaitID += 1
        webVerifyID += 1
        waitingRead = nil
        blindPending = false
        autoPasting = false
    }

    /// item：被读的是哪一份（平常状态下的；逐段粘贴的一段传 nil）
    private func noteRead(_ item: NSPasteboardItem? = nil, type: NSPasteboard.PasteboardType? = nil) {
        let now = CFAbsoluteTimeGetCurrent()
        readAt = now   // 不管谁读的：读过就被系统缓存了（见 prepareForPaste）
        // 平常状态下：不带标记的那份、已经换掉的旧的那份被读都不算（见 genuineReadAt）
        if mode == .combined, !transientContent || item !== combinedItem { return }
        genuineReadAt = now
        if let type, now >= lastPasteAt, readTypesSincePaste.count < 8 { readTypesSincePaste.append(Self.readTypeName(type)) }
        if let w = waitingRead { waitingRead = nil; w() }
    }

    /// 逐段粘贴的第 k 段（k ≥ 1；第 0 段是平常状态里提供的文字）
    /// 内容粘贴时才提供（被读走的那一刻就知道这段贴进去了，见 afterRead），并标成临时内容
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
            // 只给 PNG（实测 Chrome 认）：TIFF 要现转、二十多 MB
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

    /// 第二步：附件文件
    private func writeFiles(_ t: PasteTarget) {
        affix = ("", "")
        let pb = pasteboard
        pb.clearContents()
        pb.writeObjects(t.files as [NSURL])
        mode = .files(t.name)
        changeCount = pb.changeCount
        scheduleRestore()
    }

    /// 万一自动接着贴的过程断了（中途切走了 App 等），一分钟后恢复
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

    /// 只在两步粘贴的目标 App 在前台、按下的是 ⌘V 时动作
    private func handleKey(_ e: NSEvent) {
        let isPaste = e.charactersIgnoringModifiers?.lowercased() == "v" && e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        if !isPaste, e.cgEvent?.getIntegerValueField(.eventSourceUserData) != AX.syntheticTag { userInputAt = CFAbsoluteTimeGetCurrent() }
        guard !autoPasting else { return }
        guard pasteboard.changeCount == changeCount else {
            reset()   // 剪贴板已经被别的内容替换，不再跟踪
            return
        }
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard e.charactersIgnoringModifiers?.lowercased() == "v", mods == .command,
              let t = target(for: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else { return }
        if t.name == Clipboard.webTextTargetName, mode == .combined { webTextNotice(); return }   // 单行输入框：截图没贴，说清楚
        guard !t.files.isEmpty else { return }
        if Clipboard.pastesWebImages(t.name) {
            // 按 ⌘V 那一刻的焦点：在后台读（对方正要来要剪贴板内容，在主线程上问它会卡住）。和之后读焦点用同一个队列，先读的先回来
            webFocusAtPaste = nil
            focusQueue.async { [weak self] in
                let f = AX.focusedElement()
                DispatchQueue.main.async { self?.webFocusAtPaste = f }
            }
        }
        // 用户按了一次 ⌘V，贴进去的是第一段文字：剩下的（图片、后面几段）接着自动贴完
        if mode == .combined { continueSequence(t, lookBack: 0.3) }
    }

    // MARK: - NSPasteboardItemDataProvider

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if case .step(let name, let k) = mode {
            // 逐段粘贴的第 k 段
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
            // Chromium / Electron 的 App 每次列“剪贴板里有哪些格式”都会读这一项（不等于贴了）：只有飞书在前台时才算被读走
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
                    item.setString(first, forType: .string)       // 逐段粘贴：第一段文字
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
        // 系统会缓存已提供的内容：切到要拿别的内容的 App 时再换一份（见 activationObserver）。
        // 不在每次被读后定时重放——剪贴板管理器、一直在读剪贴板的 App 会读个不停，变成每秒改写一次剪贴板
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

/// 第一次往 Agent 里粘出带操作行的文字（给 Agent 的版本：Claude、ChatGPT、Cursor、终端里的 Claude Code……）时，胶囊上说一次那几行是什么：
/// “文字里的「指着…」是你刚才指的地方，AI 会打开截图看”+“了解”。真显示出来就记下（不用等点“了解”），之后不再说。
/// 向导里看过演示（“边说边指”那一步）的照样说这一次：演示是在练习时看的，可能是几天前，真在自己的文字里看到这几行、
/// 不知道是什么的时候才是要解释的时候；只说一次，打扰很小（粘进 Claude 的文字里有“> 指向 …”不知道是什么）
enum ActionLineTip {
    static let key = "actionLineTipShown"
    static let tag = 7_310
    /// 自检换成只在内存里的设置
    nonisolated(unsafe) static var settings: UserDefaults = .standard

    /// 文字里有操作行（“> ” 开头、括号里带时间的那种，见 Contribute.actionKey）
    static func hasActionLines(_ text: String) -> Bool {
        text.components(separatedBy: "\n").contains { line in
            guard line.hasPrefix("> ") else { return false }
            let k = Contribute.actionKey(line)
            return k.shot != nil || k.time != nil
        }
    }

    /// 核对粘贴的结论（PasteCheck）是这几种才说：贴上了（text / changed / read）、终端里（读不了、贴进去了就是贴进去了）、
    /// 按了回车发出去了（sent）。没贴进去（missed）、读不到、焦点换了、App 换了：不说，也不记成说过，下次再说
    static let shownVerdicts: Set<String> = PasteCheck.landedVerdicts.union(["terminal", "sent"])

    /// 自动粘贴、核对出贴进去了之后调（AppDelegate）：agentVersion 是按 ⌘V 时的 PasteController.lastPastedAgentVersion
    @MainActor static func pasted(_ text: String, agentVersion: Bool) {
        guard agentVersion, !settings.bool(forKey: key), hasActionLines(text) else { return }
        // 排在“已粘贴到 Claude”后面显示；鼠标停在上面时先不收（undoable 的 hold）。点“了解”什么都不用做
        PillController.shared.undoable(L.t("tip.actionLine"), tag: tag, action: L.t("tip.gotIt"), icon: "camera.fill", seconds: 10,
                                       onShow: { settings.set(true, forKey: key) }, wrap: true) { "" }
    }
}
