import AppKit
import ApplicationServices
import NaturalLanguage
import ScreenCaptureKit

/// 按下快捷键那一刻，读用户多半要回应的屏幕文字，切成词交给语音识别（Soniox `context.terms`）。
///
/// 为什么：屏幕上明明写着的常用词会被听成同音的另一个词（内测→那一侧、问一下→炖一下、本机→本期、密钥→迷药）。
/// 根源是识别器不知道用户在回什么；评测里把输入框上面那条消息切词放进 terms，能复现的 4 个真实错例全改对，
/// 其余录音的错字也少了。
///
/// 读什么（只读光标所在的那一个窗口，只在按下的那一刻；没录音时从不读）：
/// - 辅助功能：从焦点输入框往上，一层层看前面的兄弟节点，收输入框上沿以上、和输入框同一栏的文字（聊天里就是正在回的那段对话），
///   ≤1,500 字、≤0.15 秒；窗口标题；选中的文字；输入框里光标前后的字（文档、终端里就是光标附近的内容）。
/// - 辅助功能读不到或不到 80 字（微信 4.x 什么都不暴露、Electron 的网页树还没建好）：截那一栏做 OCR（约 0.3–0.6 秒）。
///
/// 什么都不读的情况（和以前完全一样）：没有辅助功能权限（没法确认焦点不是密码框）、焦点是密码框或受保护内容、
/// 最前面是密码管理器、焦点在搜索框、焦点不是输入框、读不到能用的字。窗口里看到密码框时不截图（截图会带上“显示密码”后的明文）。
/// 每个词再过一遍 CorrectionRules.looksLikeSecret（像密钥、令牌、编号的不要）、长数字串、网址、邮箱都不要。
///
/// 词只发给语音识别服务商（App 直连，不经过我们的服务器）；本机在录制文件夹里存一份 .screen-context.json（拼音兜底、重新转写用）。
/// .diag.json 里只记数字：从哪读的、几个词、读了多久、开流等了多久。
enum ScreenContext {
    /// 开流的配置最多等到按下后这么久（音频在连上之前本来就缓存着，晚发配置不丢音，停止后出结果的时间不变）
    static let configDeadline: Double = 0.7
    /// 读屏整体的上限（OCR 晚于 configDeadline 才完的，只给停止后的拼音兜底用）
    static let readDeadline: Double = 1.6
    /// 停止后拼音兜底最多等读屏到按下后这么久（很短的录音不多等）
    static let stopWait: Double = 1.0
    static let axBudget: Double = 0.15
    static let maxColumnChars = 1_500
    static let minAXChars = 80
    static let caretBefore = 600, caretAfter = 300
    static let maxTerms = 100

    // MARK: - 结果

    /// 读的结果。读到的原文（标题、选中的、光标前后、上方那一栏、截图识别）只在内存里，用来切词；
    /// 存进录制文件夹（.screen-context.json）的只有筛过的词：发给识别器的 terms 和拼音兜底用的 2–4 字汉字词
    struct Read: Codable {
        var source = "none"        // ax / ocr / none（命令行的 --screen-text 是 file）
        var reason: String?        // none 的原因：no_ax / secure / password_manager / search / no_input / own_app / remote_screen / busy / timeout / nothing
        var title: String?
        var selected: String?
        var caret: String?
        var column: [String] = []  // 离输入框近的在前
        var ocr: [String] = []
        var readMs = 0
        var terms: [String] = []
        var backstopWords: [String] = []

        static let fileName = ".screen-context.json"
        private enum CodingKeys: String, CodingKey { case source, reason, readMs, terms, backstopWords }

        /// 切词用的文字，按重要程度排：选中的、光标前后、上面那一栏（近的在前）、截图识别、窗口标题
        var pieces: [String] {
            guard source != "none" else { return [] }
            return [selected, caret].compactMap { $0 } + column + ocr + [title].compactMap { $0 }
        }

        /// 切好词（terms、拼音兜底的词）；切不出词的算 none
        func finished() -> Read {
            var r = self
            r.terms = ScreenContext.terms(from: pieces)
            r.backstopWords = ScreenContext.backstopWords(from: pieces)
            if r.terms.isEmpty, r.backstopWords.isEmpty { return .none("nothing", ms: readMs) }
            return r
        }

        static func none(_ reason: String, ms: Int = 0) -> Read { Read(reason: reason, readMs: ms) }

        func save(in dir: URL) {
            if let data = try? JSONEncoder().encode(self) { try? data.write(to: dir.appendingPathComponent(Self.fileName)) }
        }
        static func load(in dir: URL) -> Read? {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)) else { return nil }
            return try? JSONDecoder().decode(Read.self, from: data)
        }
    }

    // MARK: - 不读的地方

    /// 密码管理器（bundle ID 前缀，小写比）：最前面是它们时不读也不截；截图时把它们的窗口排除掉
    static let passwordManagerPrefixes = [
        "com.1password", "com.agilebits", "com.bitwarden", "com.dashlane", "com.callpod.keeper", "com.keepersecurity",
        "com.lastpass", "in.sinew.enpass", "me.proton.pass", "ch.protonmail.pass", "org.keepassxc", "com.kpassapp",
        "com.nordsec.nordpass", "com.siber.roboform", "com.apple.passwords", "com.apple.keychainaccess", "com.strongbox",
        "com.markmcguill.strongbox", "com.remembear", "com.okta.passwordless",
    ]

    /// 虚拟机、远程桌面、屏幕共享（窗口里是另一台电脑的画面，辅助功能看不出里面有没有密码框）
    static let remoteScreenPrefixes = [
        "com.parallels", "com.vmware", "com.utmapp", "com.microsoft.rdc", "com.apple.screensharing", "com.realvnc", "com.teamviewer",
        "com.anydesk", "com.citrix", "com.oracle.virtualbox", "org.virtualbox", "com.jumpdesktop", "com.parsec", "com.splashtop",
        "com.nomachine", "com.google.chromeremotedesktop", "net.whatsapp.whatsapp-remote",
    ]
    static func isRemoteScreen(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return remoteScreenPrefixes.contains { id.hasPrefix($0) }
    }

    /// 标题像登录、输密码的窗口
    static func looksLikeSignIn(_ title: String) -> Bool {
        let t = title.lowercased()
        return ["password", "passcode", "sign in", "sign-in", "log in", "login", "密码", "登录", "登入", "パスワード", "ログイン", "비밀번호", "로그인"]
            .contains { t.contains($0) }
    }

    /// 辅助功能什么都不暴露、只能截图的聊天 App（没有焦点元素时只对它们截图，猜聊天那一栏）。Chromium / Electron 的不算：
    /// 网页树没建好时也是“什么都看不到”，里面可能是网页版的密码库、远程桌面
    static let blindChatApps: Set<String> = ["com.tencent.xinwechat"]
    static func noFocusOCRAllowed(bundleID: String?, chromium: Bool) -> Bool {
        guard let id = bundleID?.lowercased(), !chromium else { return false }
        return blindChatApps.contains(id)
    }

    /// 能不能截图识别：有输入框位置、往上走完了一遍（没被时间或节点数截断）、没看到密码框或别的输入框、标题不像登录页
    static func ocrAllowed(inputKnown: Bool, walkComplete: Bool, sawSecure: Bool, signInTitle: Bool) -> Bool {
        inputKnown && walkComplete && !sawSecure && !signInTitle
    }

    static func isPasswordManager(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return passwordManagerPrefixes.contains { id.hasPrefix($0) }
    }

    /// 搜索框：角色 / 子角色是 AXSearchField，或者说明、占位字、标识里写着“搜索”
    static func isSearchField(role: String?, subrole: String?, labels: [String]) -> Bool {
        if role == "AXSearchField" || subrole == "AXSearchField" { return true }
        let words = ["search", "搜索", "搜尋", "検索", "검색", "find in", "查找", "rechercher", "suchen", "buscar"]
        return labels.contains { l in let s = l.lowercased(); return words.contains { s.contains($0) } }
    }

    static func isSecure(role: String?, subrole: String?, protected: Bool) -> Bool {
        AX.isSecure(role: role, subrole: subrole) || protected
    }

    // MARK: - 读（在后台线程调用；按下快捷键时由 ScreenContextRead 开始）

    /// 上一次读还没完（对方 App 卡住了）：这次不读，免得每按一次就多压一个线程
    private static let busyLock = NSLock()
    nonisolated(unsafe) private static var busy = false

    static func read(front: NSRunningApplication?, started t0: CFTimeInterval) -> Read {
        func ms() -> Int { Int((CACurrentMediaTime() - t0) * 1000) }
        guard busyLock.withLock({ () -> Bool in if busy { return false }; busy = true; return true }) else { return .none("busy") }
        defer { busyLock.withLock { busy = false } }
        let deadline = t0 + readDeadline
        func late() -> Bool { CACurrentMediaTime() > deadline }
        guard let front else { return .none("no_app", ms: ms()) }
        let pid = front.processIdentifier
        if pid == ProcessInfo.processInfo.processIdentifier { return .none("own_app", ms: ms()) }
        if isPasswordManager(front.bundleIdentifier) { return .none("password_manager", ms: ms()) }
        // 虚拟机、远程桌面、屏幕共享：窗口里是另一台电脑的画面，看不出里面有没有密码框
        if isRemoteScreen(front.bundleIdentifier) { return .none("remote_screen", ms: ms()) }
        // 没有辅助功能权限：没法确认焦点不是密码框，一个字都不读
        guard AX.isTrusted else { return .none("no_ax", ms: ms()) }

        var r = Read()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var inputFrame: CGRect?
        var windowFrame: CGRect?
        var mayOCR = false
        if let v = attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() {
            let el = v as! AXUIElement
            let n = node(el, labels: true)
            if n.secure { return .none("secure", ms: ms()) }
            // 焦点是不是密码框没问清（超时）：不读。别的几项出错只是不截图
            if n.failed { return .none(n.reason, ms: ms()) }
            var incomplete = n.partial
            if isSearchField(role: n.role, subrole: n.subrole, labels: n.labels) { return .none("search", ms: ms()) }
            guard AX.isTextInput(el, bundleID: front.bundleIdentifier) else { return .none("no_input", ms: ms()) }
            if late() { return .none("timeout", ms: ms()) }
            inputFrame = n.frame
            // 可编辑的外层（网页里的输入框）：它是不是密码框也要问清；问它的时候超时同样不读
            let (rootValue, rootErr) = attrResult(el, AX.editableAncestorAttribute)
            if let rootErr { return .none("timeout:\(rootErr.rawValue)", ms: ms()) }
            if let root = rootValue, CFGetTypeID(root) == AXUIElementGetTypeID() {
                let rn = node(root as! AXUIElement)
                if rn.secure { return .none("secure", ms: ms()) }
                if rn.failed { return .none(rn.reason, ms: ms()) }
                if rn.partial { incomplete = true }
                inputFrame = rn.frame ?? inputFrame
            }
            // 窗口：问不清只是不知道位置、标题，不截图
            let (winValue, winErr) = attrResult(el, kAXWindowAttribute)
            if winErr != nil { incomplete = true }
            if let w = winValue, CFGetTypeID(w) == AXUIElementGetTypeID() {
                let wn = node(w as! AXUIElement)
                if wn.failed || wn.partial { incomplete = true }
                windowFrame = wn.frame
                r.title = clip(attr(w as! AXUIElement, kAXTitleAttribute) as? String, 200)
            }
            r.selected = selectedText(el)
            r.caret = caretText(el)
            var walkComplete = false, sawSecure = false
            if let input = inputFrame, !late() {
                let walk = column(from: el, input: input, window: windowFrame, deadline: min(deadline, CACurrentMediaTime() + axBudget))
                r.column = walk.texts
                sawSecure = walk.sawSecure
                walkComplete = walk.complete
            }
            mayOCR = ocrAllowed(inputKnown: inputFrame != nil, walkComplete: walkComplete && !incomplete, sawSecure: sawSecure,
                                signInTitle: r.title.map(looksLikeSignIn) ?? false)
        } else {
            // 没有焦点元素：界面读得到的 App 是哪个控件都没点中（不读，照旧）。只有名单里的、什么都不暴露的聊天 App（微信 4.x）才截图
            guard noFocusOCRAllowed(bundleID: front.bundleIdentifier, chromium: AX.isChromiumApp(pid: pid)) else { return .none("no_input", ms: ms()) }
            if AX.exposesContent(pid: pid) { return .none("no_input", ms: ms()) }
            if let w = attr(app, kAXFocusedWindowAttribute) ?? attr(app, kAXMainWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() {
                let wn = node(w as! AXUIElement)
                if wn.failed || wn.partial { return .none(wn.reason, ms: ms()) }   // 这一支只靠截图：窗口问不清就不截
                windowFrame = wn.frame
                r.title = clip(attr(w as! AXUIElement, kAXTitleAttribute) as? String, 200)
            }
            // 窗口标题像登录、输密码的地方：不截
            if let t = r.title, looksLikeSignIn(t) { return .none("secure", ms: ms()) }
            mayOCR = true
        }

        let axChars = ([r.selected, r.caret].compactMap { $0 } + r.column).reduce(0) { $0 + $1.count }
        if axChars >= minAXChars {
            r.source = "ax"
        } else if mayOCR, !late(), let region = ocrRegion(input: inputFrame, window: windowFrame) {
            r.ocr = ocr(region, exclude: pid, deadline: deadline)
            if r.ocr.joined().count >= 10 { r.source = "ocr" }
        }
        if r.source == "none", axChars + (r.title?.count ?? 0) >= 20 { r.source = "ax" }
        r.readMs = ms()
        guard r.source != "none" else { return .none("nothing", ms: r.readMs) }
        return r.finished()
    }

    // MARK: - 辅助功能

    /// 每个元素每次问最多等 0.1 秒（卡住的 App 不能把读屏拖上好几秒）
    private static let timeout: Float = 0.1

    /// 同 attr，但分得清“没有这一项”（nil, nil）和“问的时候超时、出错”（nil, 错误）
    private static func attrResult(_ el: AXUIElement, _ name: String) -> (AnyObject?, AXError?) {
        AXUIElementSetMessagingTimeout(el, timeout)
        var v: AnyObject?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        if err == .success { return (v, nil) }
        return (nil, notSupported.contains(err) ? nil : err)
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        AXUIElementSetMessagingTimeout(el, timeout)
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private static func clip(_ s: String?, _ n: Int) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s.count > n ? String(s.prefix(n)) : s
    }

    struct Node {
        var role = "", subrole: String?
        var texts: [String] = []      // 值、标题、描述（分组只要描述）；密码框、受保护的没有
        var labels: [String] = []     // 说明、占位字、标识（认搜索框用）
        var frame: CGRect?
        var kids: [AXUIElement] = []
        var secure = false
        /// 角色、子角色、受保护标记没问清（超时、出错）：不知道它是不是密码框
        var failed = false
        /// 别的几项（子节点、位置大小、字数、标题…）出错：它是不是密码框知道，但底下、位置不全——不截图，这一枝当没走完
        var partial = false
        var error: AXError?           // 出的是哪种错（诊断里记代码）
        var protectedAnswer: AXError? // AXProtectedContent 那一项答的错（-25205 不支持 = 正常；别的会让这个 App 读不了，--survey 里数）
        /// failed 或 partial 时诊断里记的原因：timeout:-25204 这种
        var reason: String { "timeout:\(error?.rawValue ?? 0)" }
    }

    /// 这些错表示“不支持这一项、没有值”，不算出错（各家 App 答法不一样）
    private static let notSupported: Set<AXError> = [.attributeUnsupported, .noValue, .notImplemented, .illegalArgument,
                                                     .parameterizedAttributeUnsupported]

    private static let protectedContent = "AXProtectedContent"
    /// 值（AXValue）不在里面：输入框、编辑器、终端的值可能有几 MB，先看角色，静态文字才去要值
    private static let nodeNames = [kAXRoleAttribute, kAXSubroleAttribute, kAXNumberOfCharactersAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                    kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, protectedContent] as CFArray
    private static let valueRoles: Set<String> = ["AXStaticText", "AXHeading"]

    /// 一个节点要的几样一次问清（一来一回；静态文字再要一次值）
    static func node(_ el: AXUIElement, labels: Bool = false) -> Node {
        AXUIElementSetMessagingTimeout(el, timeout)
        var raw: CFArray?
        var v: [Any?] = Array(repeating: nil, count: 9)
        var n = Node()
        let r = AXUIElementCopyMultipleAttributeValues(el, nodeNames, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        if r == .success, let list = raw as? [Any], list.count == 9 {
            // 不支持、没有值、出错的那项是一个 AXError 类型的 AXValue
            v = list.enumerated().map { i, x -> Any? in
                guard CFGetTypeID(x as CFTypeRef) == AXValueGetTypeID(), AXValueGetType(x as! AXValue) == .axError else { return x }
                var err = AXError.success
                AXValueGetValue(x as! AXValue, .axError, &err)
                if i == 8 { n.protectedAnswer = err }
                // 角色、子角色、受保护标记（决定是不是密码框）：只认“不支持”“没有值”，别的回答（包括 -25208 没实现、-25201 参数不对）都算没问清；
                // 别的几项：各家 App 答法不一样，notSupported 里的都不算错，其余的只是不全
                let secureSlot = [0, 1, 8].contains(i)
                if secureSlot ? (err == .attributeUnsupported || err == .noValue) : notSupported.contains(err) { return nil }
                if secureSlot { n.failed = true } else { n.partial = true }
                n.error = n.error ?? err
                return nil
            }
            // 连角色都没答：和没问成一样
            if v[0] == nil { n.failed = true }
        } else {
            n.failed = true
            n.error = r == .success ? .failure : r
        }
        n.role = v[0] as? String ?? ""
        n.subrole = v[1] as? String
        n.secure = isSecure(role: n.role, subrole: n.subrole, protected: (v[8] as? Bool) == true)
        if !n.secure {
            if valueRoles.contains(n.role), (v[2] as? Int).map({ $0 <= 5_000 }) ?? true, let value = attr(el, kAXValueAttribute) as? String {
                v[2] = value
            } else {
                v[2] = nil
            }
            for i in (n.role == "AXGroup" ? 4...4 : 2...4) {
                if let s = v[i] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { n.texts.append(String(s.prefix(500))) }
            }
        }
        n.frame = frame(v[5], v[6])
        n.kids = v[7] as? [AXUIElement] ?? []
        if labels {
            n.labels = [kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXTitleAttribute, kAXIdentifierAttribute]
                .compactMap { attr(el, $0) as? String }
        }
        return n
    }

    private static func frame(_ p: Any?, _ s: Any?) -> CGRect? {
        guard let p, let s, CFGetTypeID(p as CFTypeRef) == AXValueGetTypeID(), CFGetTypeID(s as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private static let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXLink", "AXGroup"]
    /// 别的输入框（草稿、搜索框）不收、也不往里看
    private static let editableRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField", "AXSecureTextField"]

    /// 这个框在不在“输入框上方那一栏”：输入框上沿以上（最多往上 900pt），和输入框横向有重叠，在窗口里
    static func isAbove(_ f: CGRect?, input: CGRect, window: CGRect?) -> Bool {
        guard let f, f.width > 0, f.height > 0 else { return false }
        if let window, !window.intersects(f) { return false }
        let col = input.insetBy(dx: -40, dy: 0)
        return f.maxY <= input.minY + 6 && f.maxX > col.minX && f.minX < col.maxX && f.minY > input.minY - 900
    }

    /// 从焦点往上，一层层看兄弟节点（前面的先，倒着看；再看后面的），收“上方那一栏”的文字，离输入框近的在前
    /// sawSecure：看到了密码框、受保护内容，或者上方那一栏里有别的输入框（这时不截图）。
    /// complete：一直走到窗口这一层，没被时间、节点数、字数截断（截断了就不知道没走到的地方有没有密码框，不截图）
    static func column(from focused: AXUIElement, input: CGRect, window: CGRect?, deadline: CFTimeInterval)
        -> (texts: [String], sawSecure: Bool, complete: Bool) {
        var items: [(text: String, frame: CGRect)] = []
        var visited = 0
        var sawSecure = false
        var cut = false
        var chars = 0
        func walk(_ el: AXUIElement, _ depth: Int) {
            guard depth < 40, visited < 4_000, CACurrentMediaTime() < deadline else { cut = true; return }
            visited += 1
            let n = node(el)
            if n.failed || n.partial { cut = true; if n.failed { return } }   // 没问清：当作没走完，不截图（是不是密码框都没问清的不往下看）
            if n.secure { sawSecure = true; return }
            if editableRoles.contains(n.role) {
                // 上方那一栏里还有别的输入框（注册表单里“显示密码”后的密码框就是普通输入框）：不截图，免得把明文截进去
                if isAbove(n.frame, input: input, window: window) { sawSecure = true }
                return
            }
            if textRoles.contains(n.role), let f = n.frame, isAbove(f, input: input, window: window) {
                for t in n.texts { items.append((t, f)); chars += t.count }
            }
            for k in n.kids { walk(k, depth + 1) }
        }
        var cur = focused
        var level = 0
        var reachedWindow = false
        outer: while level < 30 {
            guard CACurrentMediaTime() < deadline else { cut = true; break }
            // 没有上一层了才算走到顶；问上一层时超时、出错算没走完
            var pv: AnyObject?
            AXUIElementSetMessagingTimeout(cur, timeout)
            let err = AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &pv)
            guard err == .success, let p = pv, CFGetTypeID(p) == AXUIElementGetTypeID() else {
                if err == .noValue || err == .attributeUnsupported { reachedWindow = true } else { cut = true }
                break
            }
            let parent = p as! AXUIElement
            let pn = node(parent)
            if pn.failed { cut = true; break }
            if pn.partial { cut = true }
            if pn.role == "AXWindow" || pn.role == "AXApplication" { reachedWindow = true; break }
            let idx = pn.kids.firstIndex { CFEqual($0, cur) } ?? pn.kids.count
            let order = Array(pn.kids[..<idx].reversed()) + Array(pn.kids[min(idx + 1, pn.kids.count)...])
            for k in order {
                walk(k, 0)
                if chars >= maxColumnChars * 2 { cut = true; break outer }
                if CACurrentMediaTime() >= deadline { cut = true; break outer }
            }
            cur = parent
            level += 1
        }
        // 离输入框近的在前；一样的字只留一次；合计 ≤1,500 字
        let sorted = items.sorted { ($0.frame.maxY, -$0.frame.minX) > ($1.frame.maxY, -$1.frame.minX) }
        var seen = Set<String>(), out: [String] = [], total = 0
        for it in sorted where !seen.contains(it.text) {
            if total + it.text.count > maxColumnChars { break }
            seen.insert(it.text)
            out.append(it.text)
            total += it.text.count
        }
        return (out, sawSecure, reachedWindow && !cut)
    }

    /// 选中的字（选了一大片的不读：只看前 1,000 字也要先把整片拿过来）
    private static func selectedText(_ el: AXUIElement) -> String? {
        guard let sel = attr(el, kAXSelectedTextRangeAttribute), CFGetTypeID(sel) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(sel as! AXValue, .cfRange, &range), range.length > 0, range.length <= 5_000 else { return nil }
        return clip(attr(el, kAXSelectedTextAttribute) as? String, 1_000)
    }

    /// 输入框里光标前后的字（文档、终端里就是光标附近；聊天输入框里是草稿）
    private static func caretText(_ el: AXUIElement) -> String? {
        guard let sel = attr(el, kAXSelectedTextRangeAttribute), CFGetTypeID(sel) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(sel as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        let total = attr(el, kAXNumberOfCharactersAttribute) as? Int
        let lo = max(0, range.location - caretBefore)
        var r = CFRange(location: lo, length: range.location + range.length - lo + caretAfter)
        if let total { r.length = max(0, min(r.length, total - lo)) }
        guard r.length > 0, let v = AXValueCreate(.cfRange, &r) else { return nil }
        var out: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, v, &out) == .success else { return nil }
        return clip(out as? String, caretBefore + caretAfter + 200)
    }

    // MARK: - 截图识别

    /// 截哪一块（全局坐标，左上原点）：
    /// - 文档类（输入框很高）：输入框看得见的部分；
    /// - 聊天类：输入框上方那一栏（左右各放 40pt，往上最多 600pt）；
    /// - 没有输入框位置（微信 4.x）：猜聊天那一栏——窗口右边 68%，标题栏下到窗口高度的 75%（输入框在下面）
    static func ocrRegion(input: CGRect?, window: CGRect?) -> CGRect? {
        var region: CGRect
        if let input {
            if input.height > 220 {
                region = window.map { input.intersection($0) } ?? input
            } else {
                let top = max(window?.minY ?? -.greatestFiniteMagnitude, input.minY - 600)
                region = CGRect(x: input.minX - 40, y: top, width: input.width + 80, height: input.minY - top)
                if let window { region = region.intersection(window) }
            }
        } else if let w = window {
            region = CGRect(x: w.minX + w.width * 0.32, y: w.minY + 60, width: w.width * 0.68, height: w.height * 0.75 - 60)
        } else {
            return nil
        }
        guard !region.isNull, region.width >= 80, region.height >= 40 else { return nil }
        return region
    }

    /// 截屏幕上这一块（排除自己和密码管理器的窗口），做 OCR，返回一行行的字
    private static func ocr(_ region: CGRect, exclude pid: pid_t, deadline: CFTimeInterval) -> [String] {
        // 还没给录屏权限（第一次录，开始录制时才会问）：不截，免得在这里先弹出系统的授权框
        guard CGPreflightScreenCaptureAccess() else { return [] }
        guard let content: SCShareableContent = wait(deadline, { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }),
              let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: region.midX, y: region.midY)) }) ?? content.displays.first
        else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter { $0.processID == own || isPasswordManager($0.bundleIdentifier) }
        let rect = region.intersection(display.frame)
        guard !rect.isNull, rect.width >= 40, rect.height >= 20 else { return [] }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        // 视网膜屏按实际像素截（CGDisplayPixelsWide 在缩放模式下给的是点数）
        let scale = CGDisplayCopyDisplayMode(display.displayID).map { Double($0.pixelWidth) / max(1, Double($0.width)) } ?? 2
        cfg.sourceRect = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        cfg.width = Int(rect.width * max(1, scale))
        cfg.height = Int(rect.height * max(1, scale))
        cfg.showsCursor = false
        guard let img: CGImage = wait(deadline, { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) }) else { return [] }
        guard CACurrentMediaTime() < deadline else { return [] }
        return PostProcessor.recognizeText(img).map(\.text)
    }

    /// 在后台线程上等一个异步调用，最多等到 deadline
    private final class Box<T>: @unchecked Sendable {
        var value: T?
        let lock = NSLock()
    }
    private static func wait<T>(_ deadline: CFTimeInterval, _ op: @escaping @Sendable () async throws -> T) -> T? {
        guard CACurrentMediaTime() < deadline else { return nil }
        let box = Box<T>(), sem = DispatchSemaphore(value: 0)
        Task.detached {
            let v = try? await op()
            box.lock.withLock { box.value = v }
            sem.signal()
        }
        let left = deadline - CACurrentMediaTime()
        guard left > 0, sem.wait(timeout: .now() + left) == .success else { return nil }
        return box.lock.withLock { box.value }
    }

    // MARK: - 切词

    /// 最常见的虚词、代词、界面字（中文、英文、日文）：到处都有，放进 terms 只会把别的词往它们身上拉
    static let stopWords: Set<String> = Set(("""
        的 了 是 在 我 你 他 她 它 我们 你们 他们 咱们 这 那 这个 那个 这里 那里 这儿 那儿 就 都 也 和 跟 与 及 以及 或 或者 有 没 没有 不 不是
        吗 呢 吧 啊 呀 嘛 哦 嗯 呃 一 一个 一些 一下 一样 么 着 过 会 能 要 想 说 到 把 被 让 给 对 还 很 更 最 太 为 为了 上 下 中 里 后 前 来 去 个
        可以 也可以 可能 应该 需要 什么 怎么 怎样 如果 因为 所以 但是 但 然后 还是 就是 这样 那样 现在 已经 自己 时候 直接 这些 那些 先 再 又 才 而
        从 向 比 等 等等 只 只是 每 各 其 其他 之 之后 之前 以后 以前 时 地 得 着呢 一点 有点 比较 非常 其实 而且 并且 然而 另外 不过 只要 只有 还有
        以 用 让我 给我 我的 你的 他的 它的 能不能 是不是 有没有 会不会 要不要 这么 那么 多少 几 次 种 些 将 并 该 很多 一直 一定 一般
        the a an and or of to in on at for with is are was were be been it this that you your we our i my he she they them as by from not no
        yes do does did can will would should could have has had
        file edit view go window help new search select point click scroll type open close save cancel done copy paste undo redo settings
        preferences share reply send more show hide back next previous home menu today yesterday tomorrow what how why when where here there
        but all any its it's use using used add added remove fix update updated run running test tests read write
        mon tue wed thu fri sat sun jan feb mar apr may jun jul aug sep oct nov dec am pm ok
        です ます した して いる ある から まで など この その あの こと もの ため よう ない なる れる られる
        """).split(whereSeparator: \.isWhitespace).map { $0.lowercased() })

    private static func isHan(_ u: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(u.value) || (0x4E00...0x9FFF).contains(u.value) || (0xF900...0xFAFF).contains(u.value)
    }
    private static func isKana(_ u: Unicode.Scalar) -> Bool { (0x3040...0x30FF).contains(u.value) || (0x31F0...0x31FF).contains(u.value) }
    private static func isHangul(_ u: Unicode.Scalar) -> Bool { (0xAC00...0xD7AF).contains(u.value) || (0x1100...0x11FF).contains(u.value) }
    static func allHan(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy(isHan) }
    /// 中日韩这种不靠空格分词的字（汉字、假名、韩文）
    private static func compact(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy { isHan($0) || isKana($0) || isHangul($0) || $0 == "ー" } }

    /// 去掉网址、文件路径、邮箱这种整块的东西，以及像密钥、令牌、密码的整串（在分词之前整串去掉：
    /// 分词会在 / + - _ 处切开，切开的碎片单看都不像密钥）
    static func scrub(_ line: String) -> String {
        let cleaned = line.replacingOccurrences(of: #"https?://\S+|www\.\S+|\S+@\S+\.\S+|(?:~|/Users|/private|/var|/tmp)/\S+"#, with: " ",
                                                options: .regularExpression)
        guard let re = try? NSRegularExpression(pattern: #"[A-Za-z0-9_+/=.:\-]+"#) else { return cleaned }
        var out = cleaned
        let ns = cleaned as NSString
        for m in re.matches(in: cleaned, range: NSRange(location: 0, length: ns.length)).reversed() {
            let run = ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".:-_"))
            if looksLikeKey(run), let r = Range(m.range, in: out) { out.replaceSubrange(r, with: " ") }
        }
        return out
    }

    /// 一整串（中间没有空格、汉字）像不像密钥、令牌、密码：
    /// - CorrectionRules.looksLikeSecret（带数字的那几种）；
    /// - 20 个字以上、不全是小写字母（sk-proj-…、长令牌、哈希）；带 + / = 的 12 个字以上（base64）；
    /// - 三段以上、每段 4 个以上字母或数字、用 - 或 _ 连起来（abcd-efgh-ijkl 这种恢复码）；
    /// - 8 个字母以上、大小写乱跳（kXpQrTzW；驼峰词 GitHub、iPhone、OpenAI 不算）
    static func looksLikeKey(_ run: String) -> Bool {
        guard run.count >= 8 else { return false }
        if CorrectionRules.looksLikeSecret(run) { return true }
        if run.count >= 20, !run.allSatisfy({ $0.isLowercase }) { return true }
        if run.count >= 12, run.contains(where: { "+/=".contains($0) }) { return true }
        if run.range(of: #"^[A-Za-z0-9]{4,}(?:[-_][A-Za-z0-9]{4,}){2,}$"#, options: .regularExpression) != nil { return true }
        let letters = run.filter(\.isLetter)
        guard letters.count >= 8, letters.contains(where: \.isUppercase), letters.contains(where: \.isLowercase) else { return false }
        // 按大小写切成小段（小写→大写处、大写串→“大写+小写”处），两个字母以内的小段有两个以上就是乱跳
        var humps: [Int] = [], len = 0
        let chars = Array(letters)
        for (i, c) in chars.enumerated() {
            let prev = i > 0 ? chars[i - 1] : nil, next = i + 1 < chars.count ? chars[i + 1] : nil
            let boundary = i > 0 && c.isUppercase && (prev!.isLowercase || (next?.isLowercase ?? false))
            if boundary { humps.append(len); len = 0 }
            len += 1
        }
        humps.append(len)
        return humps.filter { $0 <= 2 }.count >= 2
    }

    /// 一行切成词：系统分词（NLTokenizer），中日文按这一行的文字设语言
    static func tokens(_ line: String) -> [(word: String, range: Range<String.Index>)] {
        let tok = NLTokenizer(unit: .word)
        tok.string = line
        if line.unicodeScalars.contains(where: isKana) { tok.setLanguage(.japanese) } else if line.unicodeScalars.contains(where: isHan) { tok.setLanguage(.simplifiedChinese) }
        var out: [(String, Range<String.Index>)] = []
        tok.enumerateTokens(in: line.startIndex..<line.endIndex) { r, _ in
            let w = String(line[r])
            if w.contains(where: { $0.isLetter }) { out.append((w, r)) }
            return true
        }
        return out
    }

    /// 一个词能不能放进 terms：不是虚词；不是纯数字、不带 4 位以上连着的数字；不像密钥、令牌、编号；不带 @；长度合适
    static func acceptable(_ w: String) -> Bool {
        let w = w.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !w.isEmpty, !stopWords.contains(w.lowercased()), !w.contains("@") else { return false }
        var run = 0, longest = 0
        for c in w { run = c.isASCII && c.isNumber ? run + 1 : 0; longest = max(longest, run) }
        if longest >= 4 || w.allSatisfy({ $0.isNumber || $0.isPunctuation || $0.isWhitespace }) { return false }
        if CorrectionRules.looksLikeSecret(w) { return false }
        if allHan(w) { return (2...6).contains(w.count) }
        if compact(w) { return (2...8).contains(w.count) }
        return w.count >= 2 && w.count <= 30 && w.contains(where: { $0.isLetter })
    }

    /// 屏幕文字 → 词：系统分词，把被拆成单字的两字词拼回来（本|机、内|测、问|一下），去掉不要的，
    /// 出现多的在前（一样多的按先出现的，pieces 里近的、重要的在前），一样的（不分大小写）只留一个，≤limit 个
    static func terms(from pieces: [String], limit: Int = maxTerms) -> [String] {
        var count: [String: Int] = [:]
        var first: [String: Int] = [:]
        var spelled: [String: String] = [:]
        func add(_ raw: String) {
            let w = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard acceptable(w) else { return }
            let key = w.lowercased()
            count[key, default: 0] += 1
            if first[key] == nil { first[key] = first.count; spelled[key] = w }
        }
        for piece in pieces {
            for line in piece.split(whereSeparator: \.isNewline) { words(String(line)).forEach(add) }
        }
        let keys = count.keys.sorted { (count[$0]!, -first[$0]!) > (count[$1]!, -first[$1]!) }
        var out: [String] = [], chars = 0
        for k in keys.prefix(limit) {
            let w = spelled[k]!
            chars += w.count
            if chars > 2_000 { break }
            out.append(w)
        }
        return out
    }

    /// 拼音兜底用的屏幕词：2–4 个汉字（系统分词，拆开的单字拼回来），繁体写法的折成简体（本来就是简体的照原样，见 PinyinBackstop.spelling）；带假名的行（日文）不要；
    /// 常用词、带多音字的不要（见 PinyinBackstop）。最多 300 个
    static func backstopWords(from pieces: [String]) -> [String] {
        var out: [String] = [], seen = Set<String>()
        for piece in pieces {
            for line in piece.split(whereSeparator: \.isNewline) where !line.unicodeScalars.contains(where: isKana) {
                for w in words(String(line)) where allHan(w) && (2...4).contains(w.count) {
                    let f = PinyinBackstop.fold(w), spelled = PinyinBackstop.spelling(w)
                    guard !seen.contains(f), PinyinBackstop.eligible(spelled) else { continue }
                    seen.insert(f)
                    out.append(spelled)
                    if out.count >= 300 { return out }
                }
            }
        }
        return out
    }

    /// 虚字：两个单字拼词时有一个是这些就不拼（系统分词把一整句拆成单字时，“里的”“个字”“这句”这种跨词的两个字到处都是）
    static let functionChars = Set("的了是一不有在和也就都还这那个我你他她它们吗呢吧啊呀把被给让要会能可以后前上下里中多少来去到说好很么着过得地再又才对与及或而")

    /// 一行里的词（没筛过）：系统分词；它常把两字词拆成单字（本|机、密|钥、问|一下），单字和后面一个（≤2 字）、前面一个单字拼回来。
    /// 打头的单字是虚字不拼（了|是否、在|临时）；两个单字相拼时有一个是虚字也不拼。去掉网址、路径、邮箱
    static func words(_ line: String) -> [String] {
        let segs = tokens(scrub(line)).map(\.word)
        var out: [String] = []
        for (i, w) in segs.enumerated() {
            guard allHan(w) else { out.append(w); continue }
            if w.count >= 2 { out.append(w); continue }
            if i + 1 < segs.count, allHan(segs[i + 1]), segs[i + 1].count <= 2,
               !functionChars.contains(w.first!), segs[i + 1].count == 2 || !functionChars.contains(segs[i + 1].first!) {
                out.append(w + segs[i + 1])
            }
            if i > 0, allHan(segs[i - 1]), segs[i - 1].count == 1, !(functionChars.contains(w.first!) || functionChars.contains(segs[i - 1].first!)) {
                out.append(segs[i - 1] + w)
            }
        }
        return out
    }

    /// terms 合计最多这么多字：Soniox 的 context 上限 8,000 token（约 1 万字），超了整个会话报错。词表本身照旧全发，屏幕词按这个上限截
    static let maxContextChars = 6_000

    /// 用户词表在前（照旧），屏幕上的词接在后面（不分大小写去重；合计字数到上限就不再加屏幕词）
    static func merged(vocabulary: [String], screen: [String]) -> [String] {
        var seen = Set(vocabulary.map { $0.lowercased() })
        var out = vocabulary
        var chars = vocabulary.reduce(0) { $0 + $1.count + 3 }
        for w in screen where !seen.contains(w.lowercased()) {
            chars += w.count + 3
            if chars > maxContextChars { break }
            seen.insert(w.lowercased())
            out.append(w)
        }
        return out
    }
}

/// 一次录制的读屏：按下快捷键时在后台开始，开流的配置最多等到 ScreenContext.configDeadline，停止后拼音兜底再拿一次
final class ScreenContextRead: @unchecked Sendable {
    let keyDown: CFTimeInterval
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var value: ScreenContext.Read?

    /// 按下快捷键那一刻（主线程）：在后台读最前面的 App
    static func start(front: NSRunningApplication?) -> ScreenContextRead {
        let t0 = CACurrentMediaTime()
        return ScreenContextRead(keyDown: t0) { ScreenContext.read(front: front, started: t0) }
    }

    /// 已经有结果的（命令行 --screen-text、自检）
    init(ready: ScreenContext.Read, keyDown: CFTimeInterval = CACurrentMediaTime()) {
        self.keyDown = keyDown
        value = ready
    }

    /// work 在后台线程上跑（自检用来模拟读得慢）
    init(keyDown: CFTimeInterval, work: @escaping () -> ScreenContext.Read) {
        self.keyDown = keyDown
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let r = work()
            lock.withLock { value = r }
            group.leave()
        }
    }

    /// 等结果，最多等到 deadline（CACurrentMediaTime 的时刻）；到点还没读完返回 nil（不在主线程调）
    func wait(until deadline: CFTimeInterval) -> ScreenContext.Read? {
        if let v = lock.withLock({ value }) { return v }
        let left = deadline - CACurrentMediaTime()
        guard left > 0, group.wait(timeout: .now() + left) == .success else { return lock.withLock { value } }
        return lock.withLock { value }
    }

    var result: ScreenContext.Read? { lock.withLock { value } }

    /// 同上，异步等（不占着 Swift 并发的线程）
    func value(until deadline: CFTimeInterval) async -> ScreenContext.Read? {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: self.wait(until: deadline)) }
        }
    }
}
