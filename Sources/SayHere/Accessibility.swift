import AppKit
import ApplicationServices

/// 通过系统“辅助功能”接口读取界面信息：被选中的原文、光标下界面元素的名字。
/// 需要用户在 系统设置 → 隐私与安全性 → 辅助功能 中允许 Say Here；未授权时所有方法返回 nil，调用方退回 OCR。
/// 这些调用是跨进程同步调用，请放在后台队列执行。
enum AX {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 弹出系统的授权提示（已授权时不弹）
    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private static let systemWide: AXUIElement = {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, 0.3)   // 某个 App 卡住时不要拖住我们
        return el
    }()

    /// 打开网页辅助功能树的两个开关。
    /// AXManualAccessibility 是 Electron 专门给辅助工具留的，只建网页的辅助功能树，别的不变，平时用它。
    /// AXEnhancedUserInterface 是读屏软件（VoiceOver）用的，Chromium 也认它，但它对 App 影响更大（AppKit 会因此改变窗口动画、缩放的方式），
    /// 只在 Electron / Chromium 内核的 App 不认前一个、网页内容又完全读不到时才用。
    /// 实测新版 ChatGPT（com.openai.codex，Electron，框架改名成了 Codex Framework）：设 AXManualAccessibility 报 -25205（不支持），
    /// 树不建；设 AXEnhancedUserInterface 报 -25208，但其实生效了，2~3 秒后输入框出来，设回 false 又没了
    // 这些“私有 / 冷门”AX 属性名是我们读界面的手法，有逆向价值：混淆了（见 Obf.swift），明文只在注释里。
    static let manualAccessibility = Obf.s("Gv5ckAS0XuYY1Gu4BT/7RSLaaJUD")  // AXManualAccessibility
    static let enhancedUserInterface = Obf.s("Gv5UnwKgUek8012uEz7bST/Tc4cbsko=")  // AXEnhancedUserInterface
    static let editableAncestorAttribute = Obf.s("Gv5UlQO1Xug10kmzFSnhUyTE")  // AXEditableAncestor
    static let domClassListAttribute = Obf.s("Gv5VvieCU+sqxES0BTg=")  // AXDOMClassList
    static let selectedTextMarkerRange = Obf.s("Gv5ClAakXP4801y4DjjfRjndZJMosEH9LA==")  // AXSelectedTextMarkerRange
    static let stringForTextMarkerRange = Obf.s("Gv5ChRioUe0f2HqJEzTmairEaoQIg070LsI=")  // AXStringForTextMarkerRange

    /// App 的辅助功能对象，每个请求最多等 timeout 秒（不设的话要等好几秒：某个 App 卡住时会拖住整条队列）
    static func appElement(_ pid: pid_t, timeout: Float = 0.3) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        return app
    }

    /// Electron / Chromium 默认不暴露网页内容的辅助功能树，需要显式打开。跨进程同步调用，别在主线程调
    /// - Parameter allowEUI: 不认 AXManualAccessibility 时可以改用 AXEnhancedUserInterface。只给粘贴目标（录制开始、结束时最前面的 App，
    ///   录完判断时最前面的 App）：屏幕上别的 App（Spotify、QQ 这类 CEF / Chromium 内核的）开了它窗口动画会出毛病、多占 CPU（见 WebAXSession）
    /// - Returns: 由我们打开的开关（原本没开）；nil = 没打开（原本就开着、不是这类 App、打不开）。
    ///   之后用 `restoreWebAccessibility` 把同一个开关关回去
    @discardableResult
    static func enableWebAccessibility(pid: pid_t, allowEUI: Bool = false) -> String? {
        let app = appElement(pid)
        if (attribute(app, manualAccessibility) as? Bool) == true { return nil }
        let r = AXUIElementSetAttributeValue(app, manualAccessibility as CFString, kCFBooleanTrue)
        if r == .success { return manualAccessibility }
        // 不认 AXManualAccessibility 的（原生 App 也都报这个错）：只有 Electron / Chromium 内核的才改用 AXEnhancedUserInterface。
        // 超时（-25204，对方卡住了）等别的错误不试：再设一个也是一样卡
        guard allowEUI, r == .attributeUnsupported, isChromiumApp(pid: pid) else { return nil }
        // 原本就开着（VoiceOver 或别的工具开的；实测 Chrome 平时就开着）：不归我们关
        if (attribute(app, enhancedUserInterface) as? Bool) == true { return nil }
        // 网页内容本来就读得到（实测飞书不认 AXManualAccessibility，但自己就把树建好了）：不用再开
        if exposesWebArea(app) { return nil }
        // 返回值不可信：实测新版 ChatGPT 报 -25208，其实已经打开了。上面读过原本是关着的，所以算我们打开的
        AXUIElementSetAttributeValue(app, enhancedUserInterface as CFString, kCFBooleanTrue)
        return enhancedUserInterface
    }

    /// 把录制时打开的网页辅助功能树关回去，避免这些 App 一直多占 CPU / 内存。attribute：打开时用的那个开关
    static func restoreWebAccessibility(pid: pid_t, attribute name: String = manualAccessibility) {
        AXUIElementSetAttributeValue(appElement(pid), name as CFString, kCFBooleanFalse)
    }

    /// Electron / Chromium 内核的 App（Electron、Chrome 系浏览器、CEF）：Contents/Frameworks 里有一个带 Chromium 资源包
    /// （chrome_100_percent.pak）的框架——框架可以改名（新版 ChatGPT 叫 Codex Framework、飞书叫 Lark Framework、QQ 叫 QQNT），
    /// 资源包的名字不变；或者 Contents/Resources 里有 Electron 的 app.asar
    static func isChromiumApp(pid: pid_t) -> Bool {
        isChromiumApp(bundleURL: NSRunningApplication(processIdentifier: pid)?.bundleURL)
    }

    static func isChromiumApp(bundleURL: URL?) -> Bool {
        guard let bundle = bundleURL else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: bundle.appendingPathComponent("Contents/Resources/app.asar").path) { return true }
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        return ((try? fm.contentsOfDirectory(atPath: frameworks.path)) ?? []).contains {
            $0.hasSuffix(".framework")
                && fm.fileExists(atPath: frameworks.appendingPathComponent($0).appendingPathComponent("Resources/chrome_100_percent.pak").path)
        }
    }

    /// 窗口里已经有网页区域（AXWebArea）：网页内容读得到。只看前 300 个元素（实测飞书、Slack、Notion、Chrome 在 60 个以内就找到了；
    /// 新版 ChatGPT 没打开时整个窗口只有十几个元素）、0.3 秒（对方很慢时不拖住打开、关回去的队列；没看完按没找到算）
    private static func exposesWebArea(_ app: AXUIElement) -> Bool {
        let deadline = Date().addingTimeInterval(0.3)
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var seen = 0
        while !queue.isEmpty, seen < 300, Date() < deadline {
            let e = queue.removeFirst()
            seen += 1
            if string(e, kAXRoleAttribute) == "AXWebArea" { return true }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return false
    }

    // MARK: - 输入焦点

    /// 读一次输入焦点的结果（三选一见 InputFocusState / InputFocus.classify）
    struct FocusProbe {
        var state: InputFocusState
        /// 为什么：InputFocus.classify 给的，或者 no_focus（没有焦点元素）/ timeout（读超时）/ own（焦点在我们自己的窗口里）/ untrusted
        var reason: String
        var role: String? = nil
        /// 焦点元素所在的 App（一般就是最前面的；不切到前台的浮窗——Spotlight、Alfred——是另一个）；读不到焦点时 nil
        var pid: pid_t? = nil
    }

    /// 当前输入焦点是不是一个能打字的地方（TypingNudge 等只要“是 / 不是”的地方用；录完判断粘贴用 InputFocus.decide，看不出来的另有处理）
    static func focusedTextInput() -> Bool {
        guard isTrusted,
              let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return false }
        let p = focusProbe(frontPID: front.processIdentifier, bundleID: front.bundleIdentifier)
        guard p.state == .input else { return false }
        let app = p.pid.flatMap { NSRunningApplication(processIdentifier: $0) } ?? front
        // 系统界面（管理员密码框、登录窗口……）录完不会贴（见 InputFocus.decide），这里也不算
        if BlindPaste.isSystem(bundleID: app.bundleIdentifier) { return false }
        // 靠“替换文字”接口认出来的：被禁贴的 App（Excel、Keynote……）录完不会贴（见 InputFocus.decide），这里也不算
        guard p.reason == "replace_text" else { return true }
        return BlindPaste.denial(bundleID: app.bundleIdentifier, category: AppTraits(app).categoryType) == nil
    }

    /// 读此刻的输入焦点，判断在不在输入框里：在 / 肯定不在 / 看不出来。跨进程同步调用（每次最多等 0.3 秒），录完判断时在后台调。
    /// 最前面的 App 由调用方给（NSWorkspace.frontmostApplication 没说能在后台线程读，在后台判断时先在主线程读好传进来）
    static func focusProbe(frontPID: pid_t, bundleID: String?) -> FocusProbe {
        guard isTrusted else { return FocusProbe(state: .unknown, reason: "untrusted") }
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &v)
        guard err == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            // 超时（对方 App 正忙，-25204）单独记：过一会儿再读可能就好了。
            // 没有焦点元素（-25212）：界面读得到的 App 是哪个控件都没点中；微信 4.x 这种界面什么都不暴露的才是看不出来（见 InputFocus.refine）
            if err == .cannotComplete { return FocusProbe(state: .unknown, reason: "timeout") }
            let r = InputFocus.refine((.unknown, "no_focus"), role: nil) { exposesContent(pid: frontPID) }
            return FocusProbe(state: r.state, reason: r.reason)
        }
        let el = v as! AXUIElement
        let pid = pid(of: el)
        // 我们自己的窗口（结果卡片里正在改字）：不是要贴进去的地方
        if pid == ProcessInfo.processInfo.processIdentifier { return FocusProbe(state: .notInput, reason: "own", pid: pid) }
        // 焦点在另一个 App 的浮窗里（不切到前台的搜索框）：⌘V 是发给它的，按它来判断
        let bundle = pid == frontPID ? bundleID : NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        return classifyFocus(el, pid: pid, bundleID: bundle)
    }

    /// 调试（--input-survey）：某个 App 自己的输入焦点（不用它在最前面；Chromium 的 App 不在前台时常常不报焦点）
    static func appFocusProbe(pid: pid_t, bundleID: String?) -> FocusProbe {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &v)
        guard err == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            if err == .cannotComplete { return FocusProbe(state: .unknown, reason: "timeout") }
            let r = InputFocus.refine((.unknown, "no_focus"), role: nil) { exposesContent(pid: pid) }
            return FocusProbe(state: r.state, reason: r.reason)
        }
        return classifyFocus(v as! AXUIElement, pid: pid, bundleID: bundleID)
    }

    private static func classifyFocus(_ el: AXUIElement, pid: pid_t, bundleID: String?) -> FocusProbe {
        let facts = FocusElement(el)
        let r = InputFocus.refine(InputFocus.classify(facts, terminal: Clipboard.terminalApps.contains(bundleID ?? "")), role: facts.role) {
            exposesContent(pid: pid)
        }
        return FocusProbe(state: r.state, reason: r.reason, role: facts.role, pid: pid)
    }

    /// 窗口上的红绿灯：哪个 App 都有，不算读得到内容
    private static let windowButtons: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

    /// 这个 App 的界面读不读得到（InputFocus.refine 用）：窗口里有控件、文字、输入框、画布、网页区域（红绿灯不算）。
    /// Electron / Chromium 内核的只看有没有网页区域：网页树没建好时窗口里那几层空分组还报“值能改、有选区”，不能算（实测新版 ChatGPT、QQ）。
    /// 最多看 300 个元素（界面读得到的 App 一般前几十个就有；微信整个窗口只有二十几个）、0.4 秒；
    /// 时间到了还没看完（对方很慢、卡住了）按读得到算：判成“肯定不在”弹卡片，不往一个卡着的 App 里闭眼贴
    static func exposesContent(pid: pid_t) -> Bool {
        let app = appElement(pid)
        let chromium = isChromiumApp(pid: pid)
        let deadline = Date().addingTimeInterval(0.4)
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var seen = 0
        while !queue.isEmpty, seen < 300 {
            if Date() > deadline { return true }
            let e = queue.removeFirst()
            seen += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { return true }
            if !chromium {
                if InputFocus.textRoles.contains(role) || InputFocus.canvasRoles.contains(role) { return true }
                if InputFocus.controlRoles.contains(role), !windowButtons.contains(string(e, kAXSubroleAttribute) ?? "") { return true }
            }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return false
    }

    /// 这个界面元素是不是一个能打字的地方（调试时拿窗口里的元素、不在最前面的 App 自己的焦点元素来判断，和录完判断用同一套）
    static func isTextInput(_ el: AXUIElement, bundleID: String?) -> Bool {
        InputFocus.classify(FocusElement(el), terminal: Clipboard.terminalApps.contains(bundleID ?? "")).state == .input
    }

    /// 焦点元素：InputFocus.classify 要的几样，用到哪样才去读哪样（每样都是一次跨进程调用），读过的记住
    final class FocusElement: FocusFacts {
        private let el: AXUIElement
        init(_ el: AXUIElement) { self.el = el }

        /// 角色、子角色、“受保护内容”标记一次问清（一来一回，和以前只读角色一样）。
        /// 一次问不成的一项项问；超时（对方正忙）就不再问：每项都要再等 0.3 秒，角色读不到本来就是看不出来
        private lazy var basics: (role: String?, subrole: String?, protected: Bool) = {
            let names = [kAXRoleAttribute, kAXSubroleAttribute, AX.protectedContentAttribute]
            var raw: CFArray?
            let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            if err == .success, let list = raw as? [Any], list.count == names.count {
                return (list[0] as? String, list[1] as? String, (list[2] as? Bool) == true)   // 不支持的那项是 AXError 类型的 AXValue，as? 落空
            }
            if err == .cannotComplete { return (nil, nil, false) }
            return (AX.string(el, kAXRoleAttribute), AX.string(el, kAXSubroleAttribute),
                    (AX.attribute(el, AX.protectedContentAttribute) as? Bool) == true)
        }()
        var role: String? { basics.role }
        var subrole: String? { basics.subrole }
        var protected: Bool { basics.protected }
        lazy var valueSettable: Bool = {
            var settable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
        }()
        lazy var editableAncestor: Bool = AX.attribute(el, AX.editableAncestorAttribute) != nil
        lazy var selectedRange: Bool = AX.attribute(el, kAXSelectedTextRangeAttribute) != nil
        lazy var replacesText: Bool = {
            var names: CFArray?
            guard AXUIElementCopyParameterizedAttributeNames(el, &names) == .success, let list = names as? [String] else { return false }
            return InputFocus.writableText(parameterized: list, selectedRange: selectedRange)   // 只报“替换一段文字”的不算（macOS 26 每个元素都报）
        }()
        /// 所在的 App 是 Chromium / Electron 内核的（看 App 包里的文件，不碰对方进程）
        lazy var chromium: Bool = AX.isChromiumApp(pid: AX.pid(of: el))
        lazy var childCount: Int = {
            var n: CFIndex = 0
            return AXUIElementGetAttributeValueCount(el, kAXChildrenAttribute as CFString, &n) == .success ? n : 0
        }()
        /// 往上最多看 40 层
        lazy var inWebArea: Bool = {
            var p: AXUIElement = el
            for _ in 0..<40 {
                guard let parent = AX.attribute(p, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
                p = parent as! AXUIElement
                if AX.string(p, kAXRoleAttribute) == "AXWebArea" { return true }
            }
            return false
        }()
    }

    /// 调试（--focus-check）：此刻的输入焦点是什么、值能不能改
    static func focusReport() -> [String] {
        var lines = ["front: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-")"]
        guard let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return lines + ["no focused element"]
        }
        let el = v as! AXUIElement
        var settable: DarwinBoolean = false
        _ = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        lines.append("role: \(string(el, kAXRoleAttribute) ?? "-")  subrole: \(string(el, kAXSubroleAttribute) ?? "-")")
        lines.append("value settable: \(settable.boolValue)  editableAncestor: \(attribute(el, AX.editableAncestorAttribute) != nil)")
        return lines
    }

    /// 调试（--input-survey）：两个网页开关现在的值（nil：App 不认这个开关）
    static func webSwitches(pid: pid_t) -> (manual: Bool?, eui: Bool?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        return (attribute(app, manualAccessibility) as? Bool, attribute(app, enhancedUserInterface) as? Bool)
    }

    /// 调试（--input-survey）：在 App 的窗口里找能被认成输入框的元素（isTextInput，和录完判断用同一套）。
    /// 最多看 limit 个元素、seconds 秒。返回看了几个元素、文本类元素几个、其中几个算输入框，和第一个算输入框的长什么样
    static func inputScan(pid: pid_t, bundleID: String?, limit: Int = 5000, seconds: Double = 3) -> (elements: Int, textBoxes: Int, inputs: Int, sample: String?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let deadline = Date().addingTimeInterval(seconds)
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var seen = 0, boxes = 0, inputs = 0
        var sample: String?
        while !queue.isEmpty, seen < limit, Date() < deadline {
            let e = queue.removeFirst()
            seen += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            if InputFocus.textRoles.contains(role) {
                boxes += 1
                if isTextInput(e, bundleID: bundleID) {
                    inputs += 1
                    if sample == nil {
                        let label = [kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXTitleAttribute].compactMap { string(e, $0) }
                            .first { !$0.isEmpty } ?? ""
                        sample = "\(role)\(label.isEmpty ? "" : " \"\(label.prefix(30))\"")"
                    }
                }
            }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return (seen, boxes, inputs, sample)
    }

    /// 调试（--webax-check）：两个网页开关现在的值；窗口里的文本区有几个、其中几个算输入框（isTextInput，和录完判断焦点用的同一套）；
    /// App 自己的输入焦点（不用它在最前面；Chromium 的 App 不在前台时常常不报焦点）。input：焦点或者某个文本区算输入框
    static func webAXReport(pid: pid_t, bundleID: String?) -> (line: String, input: Bool) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        func flag(_ name: String) -> String { attribute(app, name).map { "\($0)" } ?? "nil" }
        func describe(_ el: AXUIElement) -> String {
            var settable: DarwinBoolean = false
            _ = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
            let label = [kAXDescriptionAttribute, kAXPlaceholderValueAttribute].compactMap { string(el, $0) }.filter { !$0.isEmpty }.first ?? ""
            return "\(string(el, kAXRoleAttribute) ?? "-")(settable=\(settable.boolValue) editableAncestor=\(attribute(el, AX.editableAncestorAttribute) != nil) \"\(label.prefix(40))\")"
        }
        var textAreas = 0, seen = 0
        var editable: [AXUIElement] = []
        var queue = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        while !queue.isEmpty, seen < 5000 {
            let e = queue.removeFirst()
            seen += 1
            if ["AXTextArea", "AXTextField"].contains(string(e, kAXRoleAttribute) ?? "") {
                textAreas += 1
                if isTextInput(e, bundleID: bundleID) { editable.append(e) }
            }
            queue += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        var line = "manual=\(flag(manualAccessibility)) EUI=\(flag(enhancedUserInterface)) elements=\(seen) textInputs=\(textAreas)"
        line += " isTextInput=\(editable.count)" + editable.prefix(3).map { " " + describe($0) }.joined()
        guard let v = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return (line + " focus=none", !editable.isEmpty)
        }
        let el = v as! AXUIElement
        let input = isTextInput(el, bundleID: bundleID)
        return (line + " focus=\(describe(el)) focusIsInput=\(input)", input || !editable.isEmpty)
    }

    /// 输入焦点所在网页的网址（从焦点往上找到最外层的 AXWebArea，读它的 AXURL；内嵌的 iframe 不算）。
    /// 浏览器要先打开网页辅助功能树（WebAXSession）。跨进程同步调用：别在提供剪贴板内容的回调里调，对方正等着我们
    static func focusedWebURL() -> URL? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        var el = v as! AXUIElement
        var url: URL?
        for _ in 0..<80 {
            if string(el, kAXRoleAttribute) == "AXWebArea", let u = attribute(el, kAXURLAttribute) {
                url = (u as? URL) ?? url
            }
            guard let p = attribute(el, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            el = p as! AXUIElement
        }
        return url
    }

    enum IDEFocus { case chat, terminal, other }

    /// VS Code 系编辑器（Cursor、VS Code、Windsurf…）里输入焦点在哪：AI 对话框、终端，还是别处（代码编辑器等）。
    /// 按网页里的 class 认（Electron 要先打开辅助功能树）：终端是 xterm；对话框是 VS Code 的 interactive-input / chat-input、
    /// Cursor 的 aislash-editor / composer、Windsurf 的 cascade。读不到返回 nil
    static func ideFocus() -> IDEFocus? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        var el = v as! AXUIElement
        // 从焦点往外一层层看，最先碰到的标记说了算：碰到代码编辑区（editor-group / editor-instance）就停，
        // 免得外层布局容器的 class 里恰好带 composer 之类的字把代码编辑器认成对话框
        let chatMarks = ["interactive-input", "chat-input", "chat-editor", "aislash", "composer", "cascade"]
        var sawClass = false
        for _ in 0..<25 {
            let classes = ((attribute(el, AX.domClassListAttribute) as? [String]) ?? []).map { $0.lowercased() }
            sawClass = sawClass || !classes.isEmpty
            if classes.contains(where: { $0.hasPrefix("xterm") }) { return .terminal }
            if classes.contains(where: { c in chatMarks.contains { c.contains($0) } }) { return .chat }
            if classes.contains(where: { $0.hasPrefix("editor-group") || $0 == "editor-instance" }) { return .other }
            guard let p = attribute(el, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            el = p as! AXUIElement
        }
        return sawClass ? .other : nil
    }

    /// 输入焦点是单行输入框（网页里的 <input>、搜索框、下拉输入框）：贴进去的换行会被吞掉（英文句子粘在一起）。
    /// 只能在按 ⌘V 之前调用（同 insertionContext）
    static func focusedSingleLine() -> Bool {
        guard isTrusted, let front = NSWorkspace.shared.frontmostApplication,
              let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return false }
        let el = v as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return pid == front.processIdentifier && ["AXTextField", "AXSearchField", "AXComboBox"].contains(string(el, kAXRoleAttribute) ?? "")
    }

    /// 网页输入框贴截图前后各读一次（只读、有上限，见 PasteController.verifyWebImages）：焦点元素、是不是单行输入框、
    /// 焦点附近（往上最多 6 层、到网页为止）有几张图、焦点里有多少字、焦点和附近这一圈有多高。读不出来（超时、元素太多）的是 nil。
    /// 高度：Chrome 自己往 contenteditable 里插的图带 alt=""，辅助功能树里看不到、也不算字，只有输入框变高看得出来（2026-11-29 实测）；
    /// 聊天网页的附件预览出现时，外面那一圈也变高
    struct WebImageProbe {
        var focus: AXUIElement
        var singleLine: Bool
        var secure = false
        var images: Int?
        var length: Int?
        var height: Double? = nil
        var areaHeight: Double? = nil
        /// 焦点的子元素有几个、光标所在的文本标记（AXSelectedTextMarkerRange）：Chrome 往 contenteditable 里插的图（alt=""）辅助功能树里看不到，
        /// 输入框到了最高也不再变高，光标却挪到了图后面（实测：没插东西时两次读的标记相等，插了图就不等）
        var children: Int? = nil
        var caret: CFTypeRef? = nil
    }

    /// 认不出的网页：这张截图能不能贴（贴第一张之前 before 和 now 是同一次读的）
    enum WebStepVerdict: Equatable { case paste, unreadable, focusMoved, singleLine, secure }
    static func webStepVerdict(before: WebImageProbe?, now: WebImageProbe?) -> WebStepVerdict {
        guard let before, let now else { return .unreadable }
        guard CFEqual(before.focus, now.focus) else { return .focusMoved }
        if now.secure { return .secure }
        if now.singleLine { return .singleLine }
        return .paste
    }

    /// full false：只读焦点、角色、是不是密码框（每张截图贴之前核对用，不数图、不量高）
    static func webImageProbe(full: Bool = true) -> WebImageProbe? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.15)
        let got = values(el, [kAXRoleAttribute, kAXNumberOfCharactersAttribute, kAXSizeAttribute, kAXSubroleAttribute, protectedContentAttribute,
                              kAXChildrenAttribute, selectedTextMarkerRange])
        guard let role = got[0] as? String else { return nil }
        let single = ["AXTextField", "AXSearchField", "AXComboBox"].contains(role)
        let secure = isSecure(role: role, subrole: got[3] as? String) || (got[4] as? Bool) == true
        guard full else { return WebImageProbe(focus: el, singleLine: single, secure: secure, images: nil, length: nil) }
        // 附近：往上找几层（附件预览常在输入框外面、同一个表单里），到网页那一层为止
        var container = el
        for _ in 0..<6 {
            guard let p = attribute(container, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            let parent = p as! AXUIElement
            AXUIElementSetMessagingTimeout(parent, 0.15)
            if string(parent, kAXRoleAttribute) == "AXWebArea" { break }
            container = parent
        }
        func height(_ v: Any?) -> Double? {
            guard let v, CFGetTypeID(v as CFTypeRef) == AXValueGetTypeID() else { return nil }
            var s = CGSize.zero
            return AXValueGetValue(v as! AXValue, .cgSize, &s) ? Double(s.height) : nil
        }
        let caret: CFTypeRef? = got[6].flatMap { v in CFGetTypeID(v as CFTypeRef) == AXValueGetTypeID() ? nil : v as CFTypeRef }
        return WebImageProbe(focus: el, singleLine: single, secure: secure, images: countImages(in: container, limit: 800, seconds: 0.25),
                             length: got[1] as? Int, height: height(got[2]),
                             areaHeight: container == el ? nil : height(attribute(container, kAXSizeAttribute)),
                             children: (got[5] as? [AXUIElement])?.count, caret: caret)
    }

    /// 元素里有几张图（AXImage）。最多看 limit 个元素、seconds 秒，超了返回 nil（数不全，不拿来下结论）
    private static func countImages(in root: AXUIElement, limit: Int, seconds: Double) -> Int? {
        let deadline = CACurrentMediaTime() + seconds
        let names = [kAXRoleAttribute, kAXChildrenAttribute] as CFArray
        var queue = [root], seen = 0, images = 0
        while !queue.isEmpty {
            guard seen < limit, CACurrentMediaTime() < deadline else { return nil }
            let e = queue.removeFirst()
            seen += 1
            AXUIElementSetMessagingTimeout(e, 0.1)
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
                  let list = raw as? [Any], list.count == 2 else { return nil }
            if (list[0] as? String) == kAXImageRole as String { images += 1 }
            if let kids = list[1] as? [AXUIElement] { queue += kids }
        }
        return images
    }

    /// 截图贴进去了没有：true 贴进去了（附近多出图片；焦点里的字变了——GitHub 这种在 textarea 里插上传标记的；
    /// 输入框或附近这一圈高了 8pt 以上——contenteditable 里插了图、出了附件预览）；false 没有（都读得出、都没变）；
    /// nil 说不准（焦点换了、有一次读不出来）
    static func webImagesLanded(before: WebImageProbe, after: WebImageProbe?) -> Bool? {
        guard let after, CFEqual(before.focus, after.focus) else { return nil }
        if let b = before.images, let a = after.images, a > b { return true }
        if let b = before.length, let a = after.length, a != b { return true }
        if let b = before.height, let a = after.height, a - b >= 8 { return true }
        if let b = before.areaHeight, let a = after.areaHeight, a - b >= 8 { return true }
        if let b = before.children, let a = after.children, a > b { return true }
        if let b = before.caret, let a = after.caret, !CFEqual(b, a) { return true }
        guard before.images != nil, after.images != nil, before.length != nil, after.length != nil else { return nil }
        return false
    }

    /// 零宽字符不算字（光标前后有没有字、要不要空一行都不看它们）：零宽空格、BOM、词连接符。
    /// 飞书 / Lark 的空输入框里每一行就是一个 U+200B
    static let zeroWidth = CharacterSet(charactersIn: "\u{200B}\u{FEFF}\u{2060}")

    static func withoutZeroWidth(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { !zeroWidth.contains($0) }))
    }

    /// 粘贴前读到的光标附近：before / after 是光标（或选中部分）前后的字，去掉了零宽字符，输入框里只有提示文字时都是空的
    /// （判断要不要先空一行、补一个空格用）；rawBefore 是光标前面原样的字（删上一段的读法说明时按它数退格，见 PasteController）
    struct InsertionContext {
        var before: String
        var after: String
        var rawBefore: String
        /// 输入框按 ⌘V 之前的全文（原样）、是哪个元素：贴完核对时和这时比，变了就是贴进去了（见 PasteCheck）
        var value: String = ""
        var element: AXUIElement?
    }

    /// 焦点输入框里光标前面最多 beforeLimit 个字、后面最多 afterLimit 个字（按 UTF-16 计）。读不到、是密码框或标了不该读的，返回 nil。
    /// placeholder：要不要看输入框是不是只显示着提示文字（showsOnlyPlaceholder；要往下读几层，只在贴之前看一次，等字稳定时不看）。
    /// 只能在按 ⌘V 之前调用：粘贴时对方 App 可能正等着读剪贴板，这时去问它会卡住
    /// diag：这段录制的诊断（录完自动粘贴时由调用方给）：往下读各段字的结果记在它上面；“粘贴上一次的结果”快捷键不给，不记
    static func insertionContext(beforeLimit: Int = 2, afterLimit: Int = 1, placeholder: Bool = true, diag: RecordingDiag? = nil) -> InsertionContext? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        // 密码框、标了不该读的（AXProtectedContent）：不读内容（和 text(of:) 一样；“粘贴上一次的结果”快捷键不经过录完时的判断，也会走到这里）。
        // 角色、子角色、标记一次问完；再一次问全文、光标、提示文字（等字稳定时每 50 毫秒读一次，跨进程的来回越少越好）。
        // values：一次问不了的（对方不支持一次问几项）退回一项一项问，读超时的那几项是 nil。
        // 连角色都没读到（超时）：说不准是不是密码框，不往下读内容
        let kind = values(el, [kAXRoleAttribute, kAXSubroleAttribute, protectedContentAttribute])
        guard let role = kind[0] as? String else { return nil }
        if isSecure(role: role, subrole: kind[1] as? String) || (kind[2] as? Bool) == true { return nil }
        // DOM class、描述也在这一次里问（飞书、ProseMirror 编辑器，见 showsOnlyPlaceholder）：放到判空的时候再单独问，会多跨一次进程，也不在 textParts 的 0.12 秒里
        let got = values(el, [kAXValueAttribute, kAXSelectedTextRangeAttribute, kAXPlaceholderValueAttribute, domClassListAttribute,
                              kAXDescriptionAttribute])
        guard let text = got[0] as? String, let r = got[1].map({ $0 as CFTypeRef }) else { return nil }
        var range = CFRange()
        guard CFGetTypeID(r) == AXValueGetTypeID(), AXValueGetValue(r as! AXValue, .cfRange, &range) else { return nil }
        guard placeholder else {
            var ctx = context(text: text, range: range, beforeLimit: beforeLimit, afterLimit: afterLimit, placeholderOnly: false)
            ctx.element = el
            return ctx
        }
        // 有没有往下读各段字、读完没有、用了多久，记进这段录制的诊断（.diag.json）：飞书没在时间内答完，这一步就当有字（多空一行），
        // 实机测试靠这几项看出来
        var walk = "skipped", walkMs = 0
        let placeholderOnly = showsOnlyPlaceholder(value: text, caret: range.location, placeholder: got[2] as? String, parts: {
            let t0 = CACurrentMediaTime()
            let r = textParts(of: el)
            walk = r.outcome; walkMs = Int(((CACurrentMediaTime() - t0) * 1000).rounded())
            return r.parts
        }, classes: { (got[3] as? [String]) ?? [] }, label: { got[4] as? String })
        if let diag {
            diag.set("paste_placeholder_walk", walk)
            diag.set("paste_placeholder_walk_ms", walk == "skipped" ? 0 : walkMs)
            diag.set("paste_placeholder_only", placeholderOnly)
        }
        var ctx = context(text: text, range: range, beforeLimit: beforeLimit, afterLimit: afterLimit, placeholderOnly: placeholderOnly)
        ctx.element = el
        return ctx
    }

    /// 光标前后的字（按 UTF-16 取；before / after 再去掉零宽字符）。输入框里只有提示文字时 before / after 当成空的
    static func context(text: String, range: CFRange, beforeLimit: Int, afterLimit: Int, placeholderOnly: Bool) -> InsertionContext {
        let u = Array(text.utf16)
        let start = max(0, min(range.location, u.count)), end = max(start, min(range.location + range.length, u.count))
        let b0 = max(0, start - beforeLimit), a1 = min(u.count, end + afterLimit)
        let before = String(utf16CodeUnits: Array(u[b0..<start]), count: start - b0)
        let after = String(utf16CodeUnits: Array(u[end..<a1]), count: a1 - end)
        if placeholderOnly { return InsertionContext(before: "", after: "", rawBefore: before, value: text) }
        return InsertionContext(before: withoutZeroWidth(before), after: withoutZeroWidth(after), rawBefore: before, value: text)
    }

    /// 输入框里只显示着提示文字（“发消息给 …”“iMessage”这种灰字），其实是空的：
    /// - 报了 AXPlaceholderValue 的（原生输入框）：全文去掉零宽字符、首尾空白后就是提示文字；
    /// - 网页、Electron 的可编辑区域：提示文字是放在开头的一段不可编辑的字（这段字没有 AXEditableAncestor），单独占一行，
    ///   光标在它和换行后面，可编辑的那几段去掉零宽字符、空白后什么都没有。飞书 / Lark 就是这样，也不报 AXPlaceholderValue
    ///   （实测：空输入框读出来是“Message <群名>”、换行，再加三行零宽空格，光标在提示文字和换行后面）。
    /// 拿不准就当有字（多空一行无妨；当成空的却贴在了开头一段不可编辑的字——@ 某人、文档链接——后面就粘在一起了）：
    /// 全文不超过 300 个 UTF-16 单位；第一行就是那段字（后面紧跟换行，中间只许有零宽字符，空格也不行）、不是“@”开头，
    /// 光标在这一行和换行后面；其余只有零宽字符、空白。这些都对上了才往下读各段字（parts，要跨进程读几层，读不完、超时就是 nil）：
    /// 不可编辑的字只有这一段，可编辑的至少有一段、都没字（从不报 AXEditableAncestor 的 App 里每段都“不可编辑”，不算）。
    /// 飞书和自己的会话（“Message yourself to keep a memo”）里提示文字也报成可编辑（实测，群聊里不是），靠上面这条认不出来，
    /// 另看飞书编辑器自己的样子（larkEditor：输入框的 DOM class 有 editor-kit-container，和全文、光标一起读的，只在前面都对上时才看）：
    /// 打出来的每一段末尾都跟着一个零宽空格（“abc”、换行后读出来是“abc\u{200B}\n…”），提示文字那一行后面直接就是换行；
    /// 各段字里有字的只有开头这一段、就是提示文字。别的 App 不认这条（打了一行字再换行，读出来和这一样，没法分）。
    /// - ProseMirror 编辑器（ChatGPT，输入框的 DOM class 有 ProseMirror）：提示文字是一段 class 带 placeholder 的段落，
    ///   读出来就在全文里（“Ask ChatGPT”加换行），光标在它前面（实测 2026-11-26，聚焦时 0）——贴一整块会在后面多空一行，
    ///   一句英文后面多一个空格。往下读各段字：有字的都在 placeholder 段落里（打了字的段落不带这个 class），全文只有一段，
    ///   全文以这些字开头（不要求相等：另一种 ChatGPT 输入框里这段字只报了提示文字的前 14 个字，全文是完整的），算空的。
    ///   往下读各段字之前先用不花钱的几项筛掉打了字的（这一步在按 ⌘V 之前，ChatGPT、Claude 是最常贴的地方）：只有一段，
    ///   全文以输入框的描述（AXDescription，ChatGPT 的就是提示文字，实测两种输入框都是）开头。打了字的全文不以提示文字开头，不读。
    /// - 飞书编辑器里打出来的每一段末尾都跟着一个零宽空格，空输入框（群聊、和自己的会话都实测过）提示文字那一行后面直接是换行：
    ///   第一行后面有零宽空格的就是打了字，不往下读。
    /// classes、label：输入框自己的 DOM class 和描述（和全文、光标一起读的）
    static func showsOnlyPlaceholder(value: String, caret: Int, placeholder: String?,
                                     parts: () -> [TextPart]?, classes: () -> [String] = { [] }, label: () -> String? = { nil }) -> Bool {
        guard value.utf16.count <= 300 else { return false }   // 先看长度：长的不用整段去零宽字符、拷一遍
        func visible(_ s: String) -> String { withoutZeroWidth(s).trimmingCharacters(in: .whitespacesAndNewlines) }
        let shown = visible(value)
        guard !shown.isEmpty else { return false }   // 只有空白、零宽字符：本来就当没字（context 去掉零宽字符就是了）
        if let p = placeholder.map(visible), !p.isEmpty, shown == p { return true }
        // 各段字要跨进程读，读一次（ProseMirror 和飞书两条都要用）
        var memo: [TextPart]??
        func readParts() -> [TextPart]? {
            if let m = memo { return m }
            let r = parts()
            memo = .some(r)
            return r
        }
        func squash(_ s: String) -> String { String(withoutZeroWidth(s).filter { !$0.isWhitespace }) }
        if classes().contains("ProseMirror"), !shown.contains(where: \.isNewline),
           let l = label().map(squash), !l.isEmpty, squash(value).hasPrefix(l), let ps = readParts() {
            let held = squash(ps.filter(\.placeholder).map(\.text).joined())
            if !held.isEmpty, ps.allSatisfy({ $0.placeholder || visible($0.text).isEmpty }), squash(value).hasPrefix(held) { return true }
        }
        let u = Array(value.utf16)
        // 第一行：去掉开头的空白、零宽字符之后到第一个换行
        func isZW(_ c: UInt16) -> Bool { c == 0x200B || c == 0xFEFF || c == 0x2060 }
        func isNL(_ c: UInt16) -> Bool { c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029 }
        var i = 0
        while i < u.count, isZW(u[i]) || u[i] == 0x20 || u[i] == 0x09 { i += 1 }
        let hintStart = i
        while i < u.count, !isNL(u[i]) { i += 1 }
        var hintEnd = i
        while hintEnd > hintStart, isZW(u[hintEnd - 1]) { hintEnd -= 1 }   // 换行前面只许有零宽字符
        guard i < u.count, hintEnd > hintStart else { return false }
        let hint = String(utf16CodeUnits: Array(u[hintStart..<hintEnd]), count: hintEnd - hintStart)
        guard hint == hint.trimmingCharacters(in: .whitespaces), !hint.hasPrefix("@"), !hint.hasPrefix("＠") else { return false }
        var afterNewline = i + 1
        if u[i] == 0x0D, afterNewline < u.count, u[afterNewline] == 0x0A { afterNewline += 1 }   // CRLF
        guard caret >= afterNewline, visible(String(utf16CodeUnits: Array(u[afterNewline...]), count: u.count - afterNewline)).isEmpty else { return false }
        // 飞书编辑器里第一行后面跟着零宽空格：是打出来的字（见上），不用往下读
        if hintEnd != i, classes().contains(larkEditorClass) { return false }
        // 各段字：只有开头这一段不可编辑；可编辑的至少一段、都没字
        guard let parts = readParts(), parts.contains(where: { $0.editable }) else { return false }
        let fixed = parts.filter { !$0.editable && !visible($0.text).isEmpty }
        if !fixed.isEmpty {
            return fixed.count == 1 && visible(fixed[0].text) == hint && parts.allSatisfy { !$0.editable || visible($0.text).isEmpty }
        }
        // 每段都可编辑：只认飞书编辑器里、提示文字那一行后面直接是换行（中间没有零宽空格）的
        guard hintEnd == i, parts.first?.text == hint, parts.dropFirst().allSatisfy({ visible($0.text).isEmpty }) else { return false }
        return classes().contains(larkEditorClass)
    }

    /// 输入框里的一段字（AXStaticText）：字、在不在可编辑区域里（有没有 AXEditableAncestor）、在不在 class 带 placeholder 的元素里
    typealias TextPart = (text: String, editable: Bool, placeholder: Bool)

    /// 飞书 / Lark 消息输入框的 DOM class（见 showsOnlyPlaceholder）
    static let larkEditorClass = "editor-kit-container"

    /// 输入框里的各段字（AXStaticText）、它在不在可编辑区域里（有没有 AXEditableAncestor）、在不在 class 带 placeholder 的元素里。最多看 3 层、40 个元素，
    /// 一共 0.12 秒（含先读输入框的子元素那一下：每次跨进程读最多等剩下的时间，所以最多 0.12 秒多一点）。
    /// 每个元素的角色、值、可编辑区域、子元素、DOM class 一次读完；有一个读超时、读不出、或者到了时间，就当读不到（parts 为 nil：不当成空的）。
    /// outcome：finished / timeout（到了时间或个数）/ error（读出错），记进诊断
    private static func textParts(of el: AXUIElement) -> (parts: [TextPart]?, outcome: String) {
        let deadline = CACurrentMediaTime() + 0.12
        /// 这次跨进程读最多等多久：剩下的时间（不到 10 毫秒就不读了）
        func budget() -> Float? { let left = deadline - CACurrentMediaTime(); return left > 0.01 ? Float(left) : nil }
        let names = [kAXRoleAttribute, kAXValueAttribute, editableAncestorAttribute, kAXChildrenAttribute, domClassListAttribute] as CFArray
        var out: [TextPart] = []
        defer { AXUIElementSetMessagingTimeout(el, 0.3) }
        guard let first = budget() else { return (nil, "timeout") }
        AXUIElementSetMessagingTimeout(el, first)
        // 直接问（attribute() 会丢掉错误码）：这一下在飞书里最可能慢，读超时要记成 timeout
        var kids: CFTypeRef?
        let kidsErr = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids)
        guard kidsErr == .success, let top = kids as? [AXUIElement] else { return (nil, kidsErr == .cannotComplete ? "timeout" : "error") }
        var queue: [(AXUIElement, Int, Bool)] = top.map { ($0, 1, false) }   // 元素、第几层、在不在 placeholder 段落里
        var seen = 0
        while !queue.isEmpty {
            guard seen < 40, let wait = budget() else { return (nil, "timeout") }
            let (e, depth, held) = queue.removeFirst()
            seen += 1
            AXUIElementSetMessagingTimeout(e, wait)
            var raw: CFArray?
            // 没有的那项（提示文字没有 AXEditableAncestor）是一个 AXError 类型的 AXValue，不算出错；整个读不到（超时）、连角色都没有才算
            let err = AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            guard err == .success, let list = raw as? [Any], list.count == 5, let role = list[0] as? String else {
                return (nil, err == .cannotComplete ? "timeout" : "error")
            }
            let inPlaceholder = held || ((list[4] as? [String]) ?? []).contains("placeholder")
            if role == kAXStaticTextRole as String {
                let anc = list[2] as CFTypeRef
                out.append((list[1] as? String ?? "", CFGetTypeID(anc) == AXUIElementGetTypeID(), inPlaceholder))
            } else if depth < 3, let kids = list[3] as? [AXUIElement] {
                queue += kids.map { ($0, depth + 1, inPlaceholder) }
            }
        }
        return out.isEmpty ? (nil, "error") : (out, "finished")
    }

    /// 当前有输入焦点的界面元素（之后读它的内容最多等 0.3 秒）。CorrectionLearner 粘贴后跟踪输入框用
    static func focusedElement() -> AXUIElement? {
        guard isTrusted, let v = attribute(systemWide, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.3)
        return el
    }

    static func pid(of el: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return pid
    }

    /// 输入框里的全文；读不到（对方不支持、超时、元素已经不在了）、是密码框，或者超过 maxLength（UTF-16）返回 nil。
    /// 先一次问清角色、子角色、“受保护”标记和字数（一来一回）：密码框（AXSecureTextField、AXProtectedContent）不读内容；
    /// 焦点挪到一篇长文档上时，不用每次把整篇读过来。
    /// timeout：这次读每个请求最多等多久（不传就用这个元素原来的），读完恢复成默认的 0.3 秒
    static func text(of el: AXUIElement, maxLength: Int, timeout: Float? = nil) -> String? {
        if let timeout { AXUIElementSetMessagingTimeout(el, timeout) }
        defer { if timeout != nil { AXUIElementSetMessagingTimeout(el, 0.3) } }
        let names = [kAXRoleAttribute, kAXSubroleAttribute, protectedContentAttribute, kAXNumberOfCharactersAttribute]
        var raw: CFArray?
        let values: [Any?]
        if AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
           let list = raw as? [Any], list.count == names.count {
            values = list   // 不支持的那项是一个 AXError 类型的 AXValue，下面的 as? 都会落空
        } else {
            values = names.map { attribute(el, $0) }
        }
        if isSecure(role: values[0] as? String, subrole: values[1] as? String) || (values[2] as? Bool) == true { return nil }
        if let n = values[3] as? Int, n > maxLength { return nil }
        guard let text = string(el, kAXValueAttribute), text.utf16.count <= maxLength else { return nil }
        return text
    }

    /// 有的 App 给不该读的内容（密码之类）标的属性
    private static let protectedContentAttribute = Obf.s("Gv5BgwW1Wukt0myeGSLmQiXC")  // AXProtectedContent

    /// 密码框：角色或子角色是 AXSecureTextField
    static func isSecure(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// 向最前面的 App 按一次 ⌘V。V 键按当前键盘布局找：Dvorak 这类布局下 ANSI 的 V 那个位置按出来是 ⌘K，根本没粘贴，
    /// 还会被当成“没贴进去”。找不到就用 ANSI 的位置。
    /// 用自己一张私有的按键状态表（privateState）、只带 ⌘：不跟着键盘上正按着的键（⌃fn 叫出别的语音输入之后 ⌃ 还没松），
    /// 也不跟着别的程序发了“按下”没发“松开”的修饰键——以前用的是键盘的状态表（hidSystemState），按着 ⌃ 时有的 App 收到的是 ⌃⌘V，
    /// 什么都没贴。自动粘贴之前还先等这些键松开（afterModifiersReleased），按 App 自己去查“现在按着哪些键”的也对得上
    static func pressPaste() {
        let src = CGEventSource(stateID: .privateState)
        let v = Shortcut.keyCode(for: "v") ?? CGKeyCode(9)   // 9：kVK_ANSI_V
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: down)
            e?.flags = .maskCommand
            e?.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            e?.post(tap: .cghidEventTap)
        }
    }

    /// 我们自己按的键带的标记（eventSourceUserData）：看用户有没有自己打字时不算这些（见 PasteController.handleKey）
    static let syntheticTag: Int64 = 0x5341_5948

    /// 按 n 次退格（删掉光标前的 n 个字）：自动粘贴前删掉输入框里上一段末尾的读法说明。
    /// 同 pressPaste，不带任何修饰键：以前跟着键盘上按着的键，按着 ⌥ 就成了 ⌥⌫（删一整个词），按着 ⌘ 是 ⌘⌫（删一整行）
    static func pressBackspace(_ n: Int) {
        guard n > 0 else { return }
        let src = CGEventSource(stateID: .privateState)
        let key = CGKeyCode(51)   // kVK_Delete（退格）
        for _ in 0..<n {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
                e?.flags = []
                e?.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
                e?.post(tap: .cghidEventTap)
            }
        }
    }

    /// 自动粘贴、删说明时要等它松开的修饰键。不等 fn：fn 是录音键，按 fn 拦下了不往下传（App 看不到），
    /// 用户按住 fn 开始下一段时还等的话，上一段要晚 0.8 秒、在录下一段时才贴出来
    static let pasteBlockingModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    /// 诊断里记的修饰键（含 fn）
    static let diagModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]

    /// 现在按着的、要等它松开的修饰键：键盘上实际按着的和系统按收到的事件算的（别的程序发了“按下”没发“松开”也算）
    static func heldModifiers() -> CGEventFlags {
        blockingModifiers(hid: CGEventSource.flagsState(.hidSystemState), session: CGEventSource.flagsState(.combinedSessionState))
    }
    static func blockingModifiers(hid: CGEventFlags, session: CGEventFlags) -> CGEventFlags {
        hid.union(session).intersection(pasteBlockingModifiers)
    }

    /// 诊断里的写法：“ctrl,fn”；没按着是 ""
    static func modifierNames(_ f: CGEventFlags) -> String {
        let names: [(CGEventFlags, String)] = [(.maskControl, "ctrl"), (.maskAlternate, "opt"), (.maskShift, "shift"), (.maskCommand, "cmd"), (.maskSecondaryFn, "fn")]
        return names.filter { f.contains($0.0) }.map(\.1).joined(separator: ",")
    }

    /// 等修饰键都松开（最多 maxWait 秒，每 20 毫秒看一次）再执行 next(等了多少毫秒、按 ⌘V 时还按着的)。
    /// 用户松开 fn 结束录音时可能还按着别的键（⌃fn 叫出另一个语音输入之后的 ⌃）：按着的键会和 ⌘V 混在一起，有的 App 照“现在按着哪些键”算。
    /// 到时间还没松开就照样贴（只多等这一下）。在主线程上调，next 也在主线程上执行（什么都没按着时马上执行，不绕一圈）
    static func afterModifiersReleased(maxWait: Double = 0.8, _ next: @escaping (Int, CGEventFlags) -> Void) {
        let start = CACurrentMediaTime()
        func poll() {
            let held = heldModifiers()
            let waited = CACurrentMediaTime() - start
            if held.isEmpty || waited >= maxWait { next(Int((waited * 1000).rounded()), held); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        }
        poll()
    }

    // MARK: - 选中的文字

    /// 光标所在位置被选中的文字。
    /// - Returns: 选中的文字；"" 表示确认没有选中任何文字；nil 表示读不到（未授权或该 App 不支持），应退回 OCR。
    static func selectedText(at p: CGPoint) -> String? {
        guard isTrusted else { return nil }
        var candidates: [AXUIElement] = []
        // 光标处的元素及其祖先（网页里选中的文字要在文档节点上读）
        var el = element(at: p)
        for _ in 0..<12 {
            guard let e = el else { break }
            candidates.append(e)
            el = attribute(e, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        // 当前焦点元素（文本框、编辑器）；只有它覆盖了光标位置才算，避免读到别处残留的选区
        if let f = attribute(systemWide, kAXFocusedUIElementAttribute) {
            let focused = f as! AXUIElement
            if frame(of: focused)?.insetBy(dx: -4, dy: -4).contains(p) ?? false { candidates.append(focused) }
        }

        var sawEmpty = false
        for c in candidates {
            if let s = attribute(c, kAXSelectedTextAttribute) as? String {
                if !s.isEmpty { return s }
                sawEmpty = true
            }
            if let range = attribute(c, AX.selectedTextMarkerRange) {
                var out: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(c, AX.stringForTextMarkerRange as CFString, range, &out) == .success,
                   let s = out as? String {
                    if !s.isEmpty { return s }
                    sawEmpty = true
                }
            }
        }
        return sawEmpty ? "" : nil
    }

    // MARK: - 界面元素

    /// 按钮、链接这类控件：点在它里面的文字、图标上时，描述的是外层这个控件
    private static let controls: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton",
                                                "AXPopUpButton", "AXMenuButton", "AXTab", "AXDisclosureTriangle", "AXCell", "AXRow"]

    /// 光标下界面元素的简短描述，如 `按钮「提交」`、`链接「Pricing」`。读不到有意义的名字时返回 nil。
    /// nearText：命中的是容器时，在多远以内找文字（pt）。指向（晃动、画圈）用 60：指在两行字中间也算指着那段字；
    /// 点击用 0：只认正好点在字上的，点在空白处不能写成“点了旁边那行字”
    static func describeElement(at p: CGPoint, nearText radius: CGFloat = 0) -> String? {
        guard isTrusted, let el = element(at: p) else { return nil }
        let role = string(el, kAXRoleAttribute) ?? ""
        // 只命中了整个 App / 窗口（没找到更具体的元素），名字没有意义
        if role == "AXApplication" || role == "AXWindow" { return nil }
        var target = el
        var name = name(of: el, role: role)
        // 点在按钮/链接内部的文字、图标上时，描述外层的按钮/链接（VS Code 侧边栏的图标按钮里面是一个没名字的分组）
        var inControl = false
        if !controls.contains(role), let parent = attribute(el, kAXParentAttribute).map({ $0 as! AXUIElement }),
           let prole = string(parent, kAXRoleAttribute), controls.contains(prole) {
            target = parent
            name = self.name(of: parent, role: prole) ?? name
            inControl = true
        }
        // 命中的是一大块容器（一条消息、页面的一个区域、列表），或者没名字的分组（指在两行字中间的空白处常这样）：
        // 容器的标签是“谁说的 / 这一块叫什么”（Claude Code 里一条回复叫 文章标记「Claude」），不是指的内容。
        // 改为在里面找离指的位置最近的那段文字；找不到就不写名字，让 Agent 看截图
        // 命中的是 Say Here 自己的界面（主窗口、设置）时少找一点（和点击一样）：读我们自己的元素要我们自己的主线程来答，
        // 找多了会卡住录制中的胶囊、激光笔
        if !inControl, isContainer(el, role: role) {
            return nearestText(in: el, to: p, radius: radius, small: pid(of: el) == ProcessInfo.processInfo.processIdentifier)
        }
        var desc = string(target, kAXRoleDescriptionAttribute) ?? ""
        // 网页里没有替代文字的图片：Chrome 叫它 “Unlabeled image”，名字只剩图片地址
        let isImage = string(target, kAXRoleAttribute) == "AXImage"
        if isImage, desc.isEmpty || desc.lowercased().contains("unlabeled") { desc = L.t("element.image") }
        guard let n = name else { return isImage ? desc : nil }
        return desc.isEmpty ? "「\(n)」" : "\(desc)「\(n)」"
    }

    /// 一大块容器：标签说的是这一块是什么（谁的消息、哪个区域），不是里面的内容。
    /// 实测 Claude Code（VS Code 里）：一条消息是 AXGroup / AXDocumentArticle「Claude」「You」，外面是 AXLandmarkRegion「Claude Code conversation」
    private static let containerSubroles: Set<String> = [
        "AXDocumentArticle", "AXDocument", "AXDocumentRegion", "AXDocumentNote", "AXApplicationGroup", "AXContentList", "AXDefinitionList",
        "AXLandmarkRegion", "AXLandmarkMain", "AXLandmarkNavigation", "AXLandmarkComplementary", "AXLandmarkBanner",
        "AXLandmarkContentInfo", "AXLandmarkSearch", "AXLandmarkForm", "AXTabPanel",
    ]
    private static let containerRoles: Set<String> = ["AXWebArea", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXList", "AXOutline",
                                                      "AXTable", "AXBrowser"]

    private static func isContainer(_ el: AXUIElement, role: String) -> Bool {
        if containerRoles.contains(role) { return true }
        guard role == "AXGroup" || role == "AXUnknown" else { return false }
        if let sub = string(el, kAXSubroleAttribute), containerSubroles.contains(sub) { return true }
        // 没有名字的分组：段落外面那层、两行字中间的空白
        return name(of: el, role: role) == nil
    }

    /// 容器里离 p 最近的一段文字（同一段被链接、代码切成的几截拼起来），最多 60 个字，写成 `文本「…」`（类型名用系统给的）；
    /// 这段字在链接、按钮、标题里时，写成 `链接「…」`、`标题「…」`。
    /// 只在 p 上下左右 radius 以内找；最多看 400 个元素（radius 为 0、或者 small 时 100 个、0.1 秒），找加拼一共最多 0.4 秒（长对话里一条消息的子元素可能很多，
    /// 读辅助功能的队列是串行的，慢了会拖住后面的点击、指向）
    private static func nearestText(in root: AXUIElement, to p: CGPoint, radius: CGFloat, small: Bool = false) -> String? {
        // 点击（radius 0）只认正好在字上的：命中了容器多半就是点在空白处，少找一点，别拖住后面的事件
        let budget = radius > 0 && !small ? (n: 400, s: 0.3) : (n: 100, s: 0.1)
        let deadline = Date().addingTimeInterval(budget.s), joinDeadline = deadline.addingTimeInterval(0.1)
        var queue: [AXUIElement] = [root], seen = 0
        var best: (d: CGFloat, el: AXUIElement)?
        while !queue.isEmpty, seen < budget.n, Date() < deadline {
            let e = queue.removeFirst()
            seen += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" {
                guard let f = frame(of: e), f.width > 2, f.height > 2, let v = string(e, kAXValueAttribute),
                      !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let dx = max(f.minX - p.x, 0, p.x - f.maxX), dy = max(f.minY - p.y, 0, p.y - f.maxY)
                let d = hypot(dx, dy)
                if d <= radius, d < (best?.d ?? .infinity) { best = (d, e) }
                continue
            }
            // 离 p 很远的分支不用往下找
            if e != root, let f = frame(of: e), !f.isEmpty, !f.insetBy(dx: -radius - 1, dy: -radius - 1).contains(p) { continue }
            if let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        guard let hit = best?.el else { return nil }
        // 这段字在链接、按钮、标题里：写外层的（「链接「Worlds」」比「文本「Worlds」」有用）
        var up = attribute(hit, kAXParentAttribute).map { $0 as! AXUIElement }
        for _ in 0..<2 {
            guard let u = up, let r = string(u, kAXRoleAttribute) else { break }
            if controls.contains(r) || r == "AXHeading" {
                let named = r == "AXHeading" ? nil : name(of: u, role: r)
                let joined = named == nil ? joinedText(under: u, around: hit, deadline: joinDeadline) : nil
                let shown = named.map { clip($0) } ?? joined.map { clip($0.text, around: $0.hitAt) } ?? clip(string(hit, kAXValueAttribute) ?? "")
                guard !shown.isEmpty else { return nil }
                let desc = string(u, kAXRoleDescriptionAttribute) ?? ""
                return desc.isEmpty ? "「\(shown)」" : "\(desc)「\(shown)」"
            }
            up = attribute(u, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        // 同一段：这截文字的上一层里的文字，按顺序拼起来（链接、加粗、代码再往下看一层）。
        // 看不见的文字不要：Claude Code 给读屏软件在每条消息前面藏了一个 “You: ”（屏幕上只有 1×1）
        var text = string(hit, kAXValueAttribute) ?? "", hitAt = 0
        if let parent = attribute(hit, kAXParentAttribute).map({ $0 as! AXUIElement }),
           let joined = joinedText(under: parent, around: hit, deadline: joinDeadline) { (text, hitAt) = joined }
        let shown = clip(text, around: hitAt)
        guard !shown.isEmpty else { return nil }
        let desc = string(hit, kAXRoleDescriptionAttribute) ?? ""
        return desc.isEmpty ? "「\(shown)」" : "\(desc)「\(shown)」"
    }

    /// 指到的那截文字所在的那一段：上一层元素下面看得见的文字（直接的文字，加上链接、加粗、代码里的文字，往下两层），
    /// 从指到的那截往前后拼，只拼屏幕上挨着的（相距 4pt 以内）。
    /// 网页里一段话被链接、代码切成的几截是挨着的；原生 App（SwiftUI、系统设置）里一整屏的标签常在同一层，
    /// 全拼起来就成了「按住 右 ⌥…77781字段录制处指点…」，指的那个反而被截掉了。不挨着的中间加空格。
    /// 看不见的文字不要：Claude Code 给读屏软件在每条消息前面藏了一个 “You: ”（屏幕上只有 1×1）。超过时限就不拼了（返回 nil）。
    /// 返回拼好的文字和指到的那截在里面从第几个字开始（截断时围着它取）
    private static func joinedText(under parent: AXUIElement, around hit: AXUIElement, deadline: Date) -> (text: String, hitAt: Int)? {
        guard let kids = attribute(parent, kAXChildrenAttribute) as? [AXUIElement], kids.count <= 60 else { return nil }
        var pieces: [(text: String, frame: CGRect, isHit: Bool)] = []
        func add(_ e: AXUIElement) {
            guard let f = frame(of: e), f.width > 2, f.height > 2, let v = string(e, kAXValueAttribute), !v.isEmpty else { return }
            pieces.append((v, f, CFEqual(e, hit)))
        }
        for k in kids {
            guard Date() < deadline else { return nil }
            if string(k, kAXRoleAttribute) == "AXStaticText" { add(k); continue }
            for g in (attribute(k, kAXChildrenAttribute) as? [AXUIElement]) ?? [] where string(g, kAXRoleAttribute) == "AXStaticText" { add(g) }
        }
        guard let h = pieces.firstIndex(where: \.isHit) else { return nil }
        func touching(_ a: CGRect, _ b: CGRect) -> Bool { a.insetBy(dx: -4, dy: -4).intersects(b) }
        var lo = h, hi = h
        while lo > 0, touching(pieces[lo - 1].frame, pieces[lo].frame) { lo -= 1 }
        while hi < pieces.count - 1, touching(pieces[hi].frame, pieces[hi + 1].frame) { hi += 1 }
        /// 在同一行：上下重叠超过矮的那个的一半（<br> 分开的上下两行只是挨着，重叠很少）
        func sameLine(_ a: CGRect, _ b: CGRect) -> Bool {
            min(a.maxY, b.maxY) - max(a.minY, b.minY) > 0.5 * min(a.height, b.height)
        }
        // 这一段文字的右边界：用上一层元素的（只看这几截的话，上一行比下一行长时，上一行总是“写到了行尾”）。
        // 上一层的框没把这几截都框住（读到的框不对）时，退回用这几截里最靠右的
        let piecesRight = pieces[lo...hi].map(\.frame.maxX).max() ?? 0
        let parentRight = frame(of: parent).map(\.maxX) ?? 0
        let right = parentRight >= piecesRight - 1 ? parentRight : piecesRight
        var out = pieces[lo].text, hitAt = 0
        for i in stride(from: lo + 1, through: hi, by: 1) {   // 只有一截时一次也不走（不能写成 (lo + 1)...hi：下界大于上界会崩溃）
            // 同一行里紧挨着的（同一段里被切开的）直接接上；只是在 4pt 以内、并不相接的，或者换了一行的，中间加空格
            // （不加的话上下两行会粘成 “wordword”）
            let a = pieces[i - 1].frame, b = pieces[i].frame
            let glued = sameLine(a, b) && a.insetBy(dx: -1, dy: -1).intersects(b)
            // 中文软换行（上一截写到了行尾、下一截从下一行接着写，挨着的是汉字）不加空格；
            // 上一截没写到行尾的是硬换行（<br>、列表项），照样加空格，免得两行粘成一句
            let wrappedCJK = !sameLine(a, b) && a.maxX >= right - 24
                && (out.last.map(isCJK) ?? false) && (pieces[i].text.first.map(isCJK) ?? false)
            if !glued, !wrappedCJK, !out.hasSuffix(" "), !pieces[i].text.hasPrefix(" ") { out += " " }
            if i == h { hitAt = out.count }
            out += pieces[i].text
        }
        return out.isEmpty ? nil : (out, hitAt)
    }

    /// 中日韩文字（软换行处不加空格）
    private static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x3000...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFF00...0xFFEF).contains(v)
    }

    /// 换行和连着的空白并成一个空格、去掉首尾空白，超过 60 个字截断。around：指到的那截从第几个字开始，
    /// 截断时从它前面 15 个字取起（一段长话指的是后半截时，不能只留开头 60 个字）
    private static func clip(_ s: String, around focus: Int = 0) -> String {
        var clean = "", at = 0
        for (i, c) in s.enumerated() {
            if i == focus { at = clean.count }
            if c.isWhitespace || c.isNewline {
                if !clean.isEmpty, clean.last != " " { clean.append(" ") }
            } else {
                clean.append(c)
            }
        }
        if clean.last == " " { clean.removeLast() }
        guard clean.count > 60 else { return clean }
        let start = min(max(0, at - 15), clean.count - 60)
        let body = String(clean.dropFirst(start).prefix(60))
        return (start > 0 ? "…" : "") + body + (start + 60 < clean.count ? "…" : "")
    }

    /// 图片地址、文件路径、一长串参数这类不是给人看的名字
    static func looksLikeAddress(_ s: String) -> Bool {
        if s.hasPrefix("/") || s.hasPrefix("data:") || s.hasPrefix("blob:") || s.contains("://") { return true }
        return !s.contains(" ") && s.count > 24 && s.range(of: #"[/=&?%]"#, options: .regularExpression) != nil
    }

    private static func name(of el: AXUIElement, role: String) -> String? {
        // 大容器没有有意义的名字
        let containers: Set<String> = ["AXWebArea", "AXScrollArea", "AXWindow", "AXGroup", "AXSplitGroup", "AXLayoutArea",
                                       "AXApplication", "AXUnknown", "AXList", "AXOutline", "AXTable", "AXBrowser"]
        var keys = [kAXTitleAttribute, kAXDescriptionAttribute]
        // 多行文本区域的 value 是整篇内容，不适合当名字
        if role != "AXTextArea" && !containers.contains(role) { keys.append(kAXValueAttribute) }
        keys.append(kAXHelpAttribute)
        for k in keys {
            if let s = string(el, k) {
                let clean = s.split(whereSeparator: \.isNewline).joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, !looksLikeAddress(clean) { return clean.count > 60 ? String(clean.prefix(60)) + "…" : clean }
            }
        }
        return nil
    }

    // MARK: - ChatGPT 的 Chat / Work 模式

    /// 读一次 ChatGPT 模式的结果和依据（--chatgpt-mode 整个打印出来，看为什么这么判断）
    struct ChatGPTModeRead: CustomStringConvertible {
        /// true = Work，false = Chat，nil = 读不出来
        var work: Bool?
        /// 依据：hint_work（输入框提示文字带 work）/ codex_mode（模式切换显示 Codex）/ work_checked / chat_checked（Chat、Work 切换哪个选中）/
        /// work_control（只有 Work 模式专属的控件；没找完时是 work_control_budget）/ hint_only（找完了什么都没有，输入框提示文字不是 Work 的）/
        /// budget（没找完：元素数或时间到了上限）/ nothing（找完了什么都没有，也没有提示文字）/ no_window / untrusted
        var reason: String
        var hint = ""                // 输入焦点的提示文字
        var focusRole: String?       // 输入焦点的角色（nil：没有焦点元素，从窗口找起）
        var levels = 0               // 从焦点往上找了几层
        var seen = 0                 // 看了几个元素（文字、图片这类叶子不算）
        var skipped = 0              // 跳过的列表、对话消息
        var lists: [String] = []     // 碰到的列表：几项、进没进去（“List(42) skip”“List(2) look”）
        var later = 0                // 放到最后找的导航（侧边栏）
        var marks: [String] = []     // 看到的说明模式的控件
        var ms = 0.0

        var description: String {
            let w = work.map { $0 ? "work" : "chat" } ?? "nil"
            return "work=\(w) reason=\(reason) hint=\"\(hint.prefix(40))\" focus=\(focusRole ?? "-") levels=\(levels) seen=\(seen) "
                + "skipped=\(skipped) lists=[\(lists.joined(separator: ", "))] later=\(later) marks=[\(marks.joined(separator: ", "))] "
                + String(format: "%.0fms", ms)
        }
    }

    /// ChatGPT 新版顶部有 Chat / Work 切换。Work 是在本机运行、能读本地文件的 Agent（Codex），
    /// 应该像 Claude Code 一样给路径；Chat 是云端聊天，读不到本地文件，要附截图。
    /// 切换按钮本身不暴露选中状态，所以：
    /// 1) 看输入框（粘贴时的焦点）的提示文字：Work 是 “Work with ChatGPT”，Chat 是 “Ask ChatGPT”；
    /// 2) 再看窗口里的控件（见 chatGPTModeMark）。
    /// - Returns: true = Work，false = Chat，nil = 读不出来（调用方沿用这个 App 上次读出来的）
    static func isChatGPTWorkMode(pid: pid_t, seconds: Double = 0.15, limit: Int = 300) -> Bool? {
        chatGPTMode(pid: pid, seconds: seconds, limit: limit).work
    }

    /// 找控件的顺序：新版整个界面就是一个网页，对话、左边的历史都是同一个网页里的普通元素，从窗口一层层往下找的话，
    /// 300 个元素都花在历史和对话上了，找不到输入框旁边的切换。所以从输入焦点（输入框）往外一层层找：先找输入框旁边的，
    /// 再往上一层找它的兄弟，直到整个窗口——Chat / Work 切换、项目、权限这些下拉菜单都在输入框附近，最先找到。
    /// 输入框里面（用户已经打的字）、长列表（历史）、对话消息不进去，导航（侧边栏）放到最后。
    /// 只看 limit 个元素（文字、图片这类叶子不算）、seconds 秒；没找完就算读不出来（nil），不按输入框的提示文字猜成 Chat
    static func chatGPTMode(pid: pid_t, seconds: Double = 0.15, limit: Int = 300) -> ChatGPTModeRead {
        let start = Date()
        let deadline = start.addingTimeInterval(seconds)
        var r = ChatGPTModeRead(reason: "untrusted")
        func done(_ work: Bool?, _ reason: String) -> ChatGPTModeRead {
            r.work = work
            r.reason = reason
            r.ms = Date().timeIntervalSince(start) * 1000
            return r
        }
        guard isTrusted else { return done(nil, "untrusted") }
        let app = appElement(pid)
        var node: AXUIElement?
        if let f = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() {
            let focused = f as! AXUIElement
            r.focusRole = string(focused, kAXRoleAttribute)
            node = focused
            // 焦点在输入框里的某一段字上：从整个输入框（可编辑区域的根）算起，提示文字也看它的
            if let root = attribute(focused, AX.editableAncestorAttribute), CFGetTypeID(root) == AXUIElementGetTypeID(), !CFEqual(root, focused) {
                node = (root as! AXUIElement)
            }
            let labels = [focused] + (node.map { CFEqual($0, focused) ? [] : [$0] } ?? [])
            r.hint = labels.flatMap { e in [kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute].compactMap { string(e, $0) } }
                .joined(separator: " ").lowercased()
        }
        if r.hint.contains("work") { return done(true, "hint_work") }
        let fromFocus = node != nil
        if node == nil, let w = attribute(app, kAXFocusedWindowAttribute) ?? attribute(app, kAXMainWindowAttribute),
           CFGetTypeID(w) == AXUIElementGetTypeID() {
            node = (w as! AXUIElement)
        }
        guard var current = node else { return done(r.hint.isEmpty ? nil : false, "no_window") }
        var workMark = false
        var exhausted = false
        var later: [AXUIElement] = []
        /// 从 roots 往下按层找（descend：false 只看 roots 自己——输入框里面是用户打的字）。找到 work / chat 就返回，到了上限记下 exhausted
        func search(_ roots: [AXUIElement], descend: Bool) -> (work: Bool, reason: String)? {
            var queue = roots
            while !queue.isEmpty {
                let e = queue.removeFirst()
                if Date() > deadline { exhausted = true; return nil }
                let v = values(e, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute])
                let role = v[0] as? String ?? ""
                var listSize: Int?
                let walk = chatGPTWalk(role: role, subrole: v[1] as? String) {
                    var n: CFIndex = 0
                    listSize = AXUIElementGetAttributeValueCount(e, kAXChildrenAttribute as CFString, &n) == .success ? n : 0
                    return listSize!
                }
                if let n = listSize { r.lists.append("\(role.dropFirst(2))(\(n)) \(walk == .skip ? "skip" : "look")") }
                switch walk {
                case .leaf: continue
                case .skip: r.skipped += 1; continue
                case .later: r.later += 1; later.append(e); continue
                case .look: break
                }
                if r.seen >= limit { exhausted = true; return nil }
                r.seen += 1
                if chatGPTControlRoles.contains(role) {
                    let t = v[2] as? String ?? v[3] as? String ?? ""
                    let checked = role == "AXCheckBox" && (attribute(e, kAXValueAttribute) as? Int) == 1
                    if let m = chatGPTModeMark(role: role, title: t, checked: checked) {
                        r.marks.append("\(role.dropFirst(2)):\(t.prefix(40))\(checked ? "(on)" : "")")
                        switch m {
                        case .work: return (true, role == "AXPopUpButton" ? "codex_mode" : "work_checked")
                        case .chat: return (false, "chat_checked")   // 选中的是 Chat：不用再往下找
                        case .workHint: workMark = true
                        }
                    }
                    continue   // 控件里面没有要找的（弹出菜单收着时只有空菜单）
                }
                if descend, let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] { queue += kids }
            }
            return nil
        }
        if let found = search([current], descend: !fromFocus) { return done(found.work, found.reason) }
        // 从焦点往上一层层找：每一层找除了刚找过的那一支以外的，到窗口为止
        while fromFocus, !exhausted, r.levels < 40 {
            let role = string(current, kAXRoleAttribute)
            guard role != "AXWindow", let p = attribute(current, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            let parent = p as! AXUIElement
            if string(parent, kAXRoleAttribute) == "AXApplication" { break }
            r.levels += 1
            let kids = ((attribute(parent, kAXChildrenAttribute) as? [AXUIElement]) ?? []).filter { !CFEqual($0, current) }
            if let found = search(kids, descend: true) { return done(found.work, found.reason) }
            current = parent
        }
        // 导航（侧边栏）最后找：左上角的模式切换可能在里面
        if !exhausted, !later.isEmpty {
            let roots = later.flatMap { (attribute($0, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
            if let found = search(roots, descend: true) { return done(found.work, found.reason) }
        }
        let c = chatGPTConclusion(workMark: workMark, exhausted: exhausted, hint: r.hint)
        return done(c.work, c.reason)
    }

    private static let chatGPTControlRoles: Set<String> = ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton"]

    enum ChatGPTModeMark { case work, chat, workHint }

    /// ChatGPT 窗口里的一个控件说明了什么模式（isChatGPTWorkMode 用，自检也用）。
    /// 新版（2026-11 实测）：左上角的模式切换是下拉菜单“Switch mode, current mode: ChatGPT / Codex”；
    /// Work 模式的“Choose project”“Change permissions”“Choose where to run this chat”也从按钮变成了下拉菜单；
    /// 输入框上方有 Chat / Work 两个切换（复选框，选中的值为 1）
    /// - Returns: work / chat：就是这个模式；workHint：Work 模式专属的控件（再看看有没有选中的 Chat）；nil：说明不了
    static func chatGPTModeMark(role: String, title: String, checked: Bool) -> ChatGPTModeMark? {
        let t = title.lowercased()
        // Codex 模式：本机 Agent（项目名里带 Codex 的普通按钮不算，只看模式切换的下拉菜单）
        if role == "AXPopUpButton", t.contains("codex"), t.contains("mode") || t.contains("模式") { return .work }
        if role == "AXCheckBox", checked {
            if t == "work" { return .work }
            if t == "chat" { return .chat }
        }
        let workMarks = ["approve for me", "choose project", "change permissions", "choose where to run"]
        return workMarks.contains(where: { t.contains($0) }) ? .workHint : nil
    }

    enum ChatGPTWalk { case look, leaf, skip, later }

    /// 列表超过这么多项才算长列表（左边的历史）、不进去；短的可能就是 Chat / Work 切换外面那一层，照样找
    static let chatGPTLongList = 8

    /// 找 ChatGPT 模式时这个元素怎么处理：文字、图片是叶子（不算数）；长列表（左边的历史）、对话里的一条条消息不进去；
    /// 导航（侧边栏）放到最后；其他的看。children：列表有几项（只有列表才问，一次跨进程调用）
    static func chatGPTWalk(role: String, subrole: String?, children: () -> Int) -> ChatGPTWalk {
        if role == "AXStaticText" || role == "AXImage" { return .leaf }
        if subrole == "AXDocumentArticle" { return .skip }
        if role == "AXList" || role == "AXOutline" { return children() > chatGPTLongList ? .skip : .look }
        if subrole == "AXLandmarkNavigation" { return .later }
        return .look
    }

    /// 什么决定性的控件（选中的 Chat / Work、Codex 模式）都没找到时的结论：看到了 Work 专属的控件就是 Work（没找完也算）；
    /// 没找完（到了上限）读不出来；找完了什么都没有，输入框有提示文字（“Ask ChatGPT”）是 Chat，没有提示文字读不出来
    static func chatGPTConclusion(workMark: Bool, exhausted: Bool, hint: String) -> (work: Bool?, reason: String) {
        if workMark { return (true, exhausted ? "work_control_budget" : "work_control") }
        if exhausted { return (nil, "budget") }
        return hint.isEmpty ? (nil, "nothing") : (false, "hint_only")
    }

    /// 一次问几项属性（一来一回）；读不到的那项是 nil。一次问不成（不是超时）的一项项问，有一项读超时就不再问后面的（都是 nil）：
    /// 对方卡住了，每项再等一个超时只会把等的时间翻几倍（FocusElement.basics 也是这样）
    private static func values(_ el: AXUIElement, _ names: [String]) -> [Any?] {
        var raw: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        if err == .success, let list = raw as? [Any], list.count == names.count { return list }   // 读不到的那项是 AXError 类型的 AXValue
        if err == .cannotComplete { return names.map { _ in nil } }
        var out: [Any?] = [], stuck = false
        for name in names {
            guard !stuck else { out.append(nil); continue }
            var v: CFTypeRef?
            let e = AXUIElementCopyAttributeValue(el, name as CFString, &v)
            if e == .cannotComplete { stuck = true }
            out.append(e == .success ? v : nil)
        }
        return out
    }

    static func debugFocused(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        guard let f = attribute(app, kAXFocusedUIElementAttribute) else { print("no focused element"); return }
        let e = f as! AXUIElement
        var names: CFArray?
        AXUIElementCopyAttributeNames(e, &names)
        var info: [String] = []
        for n in (names as? [String]) ?? [] {
            if let v = attribute(e, n), CFGetTypeID(v) != AXUIElementGetTypeID() {
                let d = "\(v)".replacingOccurrences(of: "\n", with: " ")
                if d.count < 100 && !n.contains("Frame") && !n.contains("Position") && !n.contains("Size") && !n.contains("Range") { info.append("\(n)=\(d)") }
            }
        }
        print("[focused]", info.joined(separator: " | "))
    }

    // MARK: - 基础

    /// 光标下的界面元素。录制时我们有一层盖住整块屏幕的提示窗口（激光笔、点击标记），还有底部胶囊、结果卡片，
    /// 所以先找出光标下最前面的普通窗口（Windows.topmost：提示层这些浮在上面的不算），只在它那个 App 里查找；
    /// 找不到窗口时（如菜单栏）再全局查找。
    /// 那个窗口是 Say Here 自己的（主窗口、设置、向导）时就在我们自己这里找：用户正指着 Say Here 的界面说话，截图里也是它。
    /// 以前跳过了 Say Here 的所有窗口，读的是后面那个 App 的元素（指着设置页，写成了后面 Chrome 网页里的标题）。
    /// 命中我们自己的元素只在 acceptsOwnHit 时算（在光标下那个自己的普通窗口里），提示层、胶囊里的照旧跳过
    static func element(at p: CGPoint) -> AXUIElement? {
        let own = ProcessInfo.processInfo.processIdentifier
        let top = Windows.topmost(at: p)
        var scopes: [AXUIElement] = []
        if let top {
            let app = AXUIElementCreateApplication(top.pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            scopes.append(app)
        }
        scopes.append(systemWide)
        for scope in scopes {
            var el: AXUIElement?
            guard AXUIElementCopyElementAtPosition(scope, Float(p.x), Float(p.y), &el) == .success, let el else { continue }
            var pid: pid_t = 0
            if AXUIElementGetPid(el, &pid) == .success, pid == own,
               !acceptsOwnHit(elementWindow: windowFrame(of: el), top: top, own: own) { continue }
            return el
        }
        return nil
    }

    /// 命中了我们自己的元素时算不算：光标下最前面的普通窗口（top）是我们的，元素又在那个窗口里（窗口框对得上）才算；
    /// 读不到元素在哪个窗口时也算（窗口列表已经说了这一点上最前面是我们的普通窗口）。
    /// 元素在提示层、胶囊、结果卡片里，或者这一点上最前面是别的 App 的窗口、没有普通窗口（菜单栏），都不算。--window-check 核对
    static func acceptsOwnHit(elementWindow: CGRect?, top: Windows.Info?, own: pid_t) -> Bool {
        guard let top, top.pid == own else { return false }
        return elementWindow.map { Windows.sameFrame($0, top.bounds) } ?? true
    }

    /// 这个界面元素所在窗口的位置和大小（屏幕坐标，左上角原点，和窗口列表一样）；元素本身就是窗口时取它自己。读不到返回 nil
    static func windowFrame(of el: AXUIElement) -> CGRect? {
        if let w = attribute(el, kAXWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() { return frame(of: w as! AXUIElement) }
        return string(el, kAXRoleAttribute) == kAXWindowRole as String ? frame(of: el) : nil
    }

    /// 调试：在一块区域里按网格取点，列出命中的元素（角色、子角色、角色说明、标题、描述）和它的上一层，每种只列一次
    static func debugScan(_ r: CGRect, step: CGFloat) -> [String] {
        var seen = Set<String>(), out: [String] = []
        func line(_ e: AXUIElement) -> String {
            let parts = [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
                .map { (string(e, $0) ?? "").prefix(40) }
            return parts.joined(separator: " | ")
        }
        var y = r.minY
        while y <= r.maxY {
            var x = r.minX
            while x <= r.maxX {
                if let e = element(at: CGPoint(x: x, y: y)) {
                    var key = line(e)
                    if let parent = attribute(e, kAXParentAttribute).map({ $0 as! AXUIElement }) { key += "    ⟵ " + line(parent) }
                    if seen.insert(key).inserted { out.append("(\(Int(x)),\(Int(y)))  " + key) }
                }
                x += step
            }
            y += step
        }
        return out
    }

    /// 调试：某个 App 当前的输入焦点长什么样（角色、可设置的属性、焦点链），判断为什么没被认成输入框
    static func describeFocus(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var out: [String] = []
        var probe: CFTypeRef?
        out.append("app focused err: \(AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &probe).rawValue)")
        guard let v = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else {
            // 没有焦点元素：把窗口里的元素树列出来，看输入框到底以什么角色出现
            if let w = attribute(app, kAXFocusedWindowAttribute) ?? (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first as CFTypeRef?,
               CFGetTypeID(w) == AXUIElementGetTypeID() {
                func walk(_ e: AXUIElement, _ d: Int) {
                    guard out.count < 300 else { return }
                    var s: DarwinBoolean = false
                    let vs = AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &s) == .success && s.boolValue
                    out.append(String(repeating: "  ", count: d) + "\(string(e, kAXRoleAttribute) ?? "-")/\(string(e, kAXSubroleAttribute) ?? "-") \"\((string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) ?? "").prefix(30))\"\(vs ? " VALUE-SETTABLE" : "")\(attribute(e, kAXSelectedTextRangeAttribute) != nil ? " HAS-RANGE" : "")")
                    guard d < 12, let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
                    for k in kids { walk(k, d + 1) }
                }
                walk(w as! AXUIElement, 0)
            }
            return out.joined(separator: "\n")
        }
        var el = v as! AXUIElement
        for depth in 0..<4 {
            var names: CFArray?
            AXUIElementCopyAttributeNames(el, &names)
            let attrs = (names as? [String]) ?? []
            let settable = attrs.filter { var s: DarwinBoolean = false; return AXUIElementIsAttributeSettable(el, $0 as CFString, &s) == .success && s.boolValue }
            out.append("[\(depth)] role=\(string(el, kAXRoleAttribute) ?? "-") subrole=\(string(el, kAXSubroleAttribute) ?? "-") desc=\(string(el, kAXRoleDescriptionAttribute) ?? "-")")
            out.append("    attrs=\(attrs.joined(separator: ","))")
            out.append("    settable=\(settable.joined(separator: ","))")
            out.append("    value=\((string(el, kAXValueAttribute) ?? "nil").prefix(60)) range=\(attribute(el, kAXSelectedTextRangeAttribute).map { String(describing: $0) } ?? "nil")")
            guard let p = attribute(el, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            el = p as! AXUIElement
        }
        return out.joined(separator: "\n")
    }

    /// 调试：列出某个 App 所有窗口里的输入框（角色、标签、网页里的 class），看各种输入框怎么区分
    static func describeInputs(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        var out: [String] = []
        var seen = 0
        func label(_ e: AXUIElement) -> String {
            let parts = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute, "AXPlaceholderValue", "AXDOMIdentifier"]
                .compactMap { string(e, $0) }.filter { !$0.isEmpty }.map { String($0.prefix(70)) }
            let classes = (attribute(e, AX.domClassListAttribute) as? [String])?.prefix(6).joined(separator: ".") ?? ""
            return parts.joined(separator: " | ") + (classes.isEmpty ? "" : " .\(classes)")
        }
        func walk(_ e: AXUIElement, _ d: Int, _ path: [String]) {
            seen += 1
            guard seen < 20000, d < 60 else { return }
            let role = string(e, kAXRoleAttribute) ?? "-"
            if ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) || (attribute(e, AX.editableAncestorAttribute) != nil && role == "AXGroup" && path.last?.hasPrefix("AXGroup") == false) {
                out.append("\(role) \(label(e))")
                out.append("    ← " + path.suffix(4).reversed().joined(separator: " ← "))
            }
            guard let kids = attribute(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
            let me = role + (label(e).isEmpty ? "" : "[\(label(e).prefix(50))]")
            for k in kids { walk(k, d + 1, path + [me]) }
        }
        for w in (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            out.append("== window \(string(w, kAXTitleAttribute) ?? "")")
            walk(w, 0, [])
            // 按钮、复选框、弹出菜单的名字（去重）：找某种模式特有的控件
            var names = Set<String>()
            var q = [w]; var n = 0
            while !q.isEmpty, n < 6000 {
                let e = q.removeFirst(); n += 1
                if let r = string(e, kAXRoleAttribute), ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXRadioButton"].contains(r) {
                    let t = string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) ?? ""
                    if !t.isEmpty { names.insert(r.dropFirst(2) + ":" + t.prefix(40)) }
                }
                q += (attribute(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            }
            out.append("controls: " + names.sorted().joined(separator: " | "))
        }
        if let f = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() {
            out.append("focused: \(string(f as! AXUIElement, kAXRoleAttribute) ?? "-") \(label(f as! AXUIElement))")
        }
        out.append("visited \(seen)")
        return out.joined(separator: "\n")
    }

    private static func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v
    }

    private static func string(_ el: AXUIElement, _ name: String) -> String? {
        attribute(el, name) as? String
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        guard let pv = attribute(el, kAXPositionAttribute), let sv = attribute(el, kAXSizeAttribute) else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &pos), AXValueGetValue(sv as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }
}

/// 录制时为读取网页内容打开的辅助功能树（Electron / Chrome）。两个开关分开管（见 AX.enableWebAccessibility）：
/// - AXManualAccessibility：只建网页的树，平时用它。关掉后再打开，Electron 要约 2 秒才能重新读到内容，所以录完不立刻关：
///   10 分钟内没有再录制才关回去，连续录制时一直可读，平时也不让这些 App 长期多占资源。
/// - AXEnhancedUserInterface（EUI，新版 ChatGPT 这类不认前一个的才用）：对 App 影响大（AppKit 会改变窗口动画、缩放的方式，
///   和 Rectangle / Magnet 一起用时窗口动画出毛病，还多占 CPU）。只给粘贴目标开（enable 的 allowEUI：录制开始、结束时最前面的 App，
///   录完判断时最前面的 App），录完（粘贴完）约 60 秒就关；录完判断开始之后（armAfterPaste），它不在最前面了也关。
///   录制中、转写时都不关：录完看一眼别的 App 再切回来，树还在（以前关掉后只能用 Manual 再开，新版 ChatGPT 不认，树建不起来）。
///   以前屏幕上的 App 都可能被打开（Spotify、QQ 这类 CEF / Chromium 内核的），每次切到 ChatGPT 又打开一次，10 分钟不录制才关，实际上一直开着
/// 我们打开的 EUI 记在 UserDefaults 里（对方的 pid、启动时间）：闪退、被强制退出时来不及关，下次启动时把还在运行的那些关回去
/// （restoreLeftovers）——不然再打开时读到“已经开着”，当成 App 自己开的，再也不关。Manual 不记：Electron 设成 false 会把它的辅助功能整个关掉，
/// 别人（VS Code 的 accessibilitySupport、别的辅助工具）打开的也一起关了。VoiceOver 开着时什么都不关（它自己要用这两个开关）
final class WebAXSession {
    static let shared = WebAXSession()
    /// 跨进程的开、关都在这个串行队列上做（每个请求最多等 0.3 秒，见 AX.appElement）
    private let queue = DispatchQueue(label: "agentcapture.webax")
    private var restoreWork: DispatchWorkItem?   // 只在 queue 上用：全部关回去（默认 10 分钟后）
    private var euiWork: DispatchWorkItem?       // 只在 queue 上用：EUI 关回去（约 60 秒后）
    /// 只在 queue 上用：录完判断开始了（armAfterPaste 之后、下一次录制之前）——打开了 EUI 的 App 不在最前面了就关
    private var euiArmed = false
    /// 只在 queue 上用：正在录制（beginRecording 到 endRecording）：什么都不关，restoreLater 也不排
    private var recording = false
    /// 只在 queue 上用：录完、要转写粘贴时 EUI 最早什么时候关（endRecording(processing:) 设、armAfterPaste 清掉）
    private var euiFloor: Date?
    private var frontPID: pid_t?                 // 只在 queue 上用：最前面的 App（切换 App 的通知里记下）
    /// 下面这些用 lock 保护：isWarming 要在任何线程（包括录完时的主线程）马上答出来，不能排在 queue 里慢的跨进程调用后面
    private let lock = NSLock()
    private var handled: [pid_t: Bool] = [:]      // 已处理过（或已排上队）的 App → 那次许不许用 EUI
    private var pending: [pid_t: Int] = [:]       // 已排上队、还没轮到打开的（排了几次）
    private var turnedOn: [pid_t: String] = [:]   // 其中由我们打开、之后要关回去的，和打开的是哪个开关（见 AX.enableWebAccessibility）
    private var enabledAt: [pid_t: Date] = [:]
    /// 录完（粘贴完）之后 EUI 留多久
    static let euiSeconds: Double = 60
    /// 录完到贴之前 EUI 兜底留多久（正常在贴的时候就改成 euiSeconds 了）
    static let euiFallbackSeconds: Double = 600
    private static let savedKey = "webAXTurnedOn"
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private init() {
        if Thread.isMainThread { frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier }
        // 切换 App：记下最前面的是谁；录完之后，打开了 EUI 的 App 不在最前面了就关
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                                          queue: nil) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            self?.queue.async { self?.frontChanged(to: pid) }
        }
    }

    /// 打开某个 App 的网页辅助功能树（已处理过的跳过），并取消待执行的关闭（调用方用完后调 restoreLater 重新排上）。
    /// allowEUI：这是粘贴目标（录制开始、结束时最前面的 App，录完判断时最前面的 App），不认 AXManualAccessibility 时可以用 EUI；
    /// EUI 的关闭也取消。以前只许用 Manual、结果什么都没打开的 App，这时再试一次
    func enable(_ pid: pid_t, allowEUI: Bool = false) {
        guard pid != ownPID else { return }
        let isNew = lock.withLock { () -> Bool in
            guard Self.needsEnable(handled: handled[pid], allowEUI: allowEUI, turnedOn: turnedOn[pid] != nil) else { return false }
            handled[pid] = allowEUI || handled[pid] == true
            pending[pid, default: 0] += 1
            return true
        }
        queue.async {
            self.restoreWork?.cancel(); self.restoreWork = nil
            if allowEUI { self.euiWork?.cancel(); self.euiWork = nil }
            guard isNew else { return }
            let attr = AX.enableWebAccessibility(pid: pid, allowEUI: allowEUI)
            self.lock.withLock {
                if let n = self.pending[pid], n > 1 { self.pending[pid] = n - 1 } else { self.pending[pid] = nil }
                // 没打开（nil）时不要清掉以前的记录：关回去之前又排上队的，会读到“已经开着”，那还是我们开的
                if let attr { self.turnedOn[pid] = attr; self.enabledAt[pid] = Date() }
            }
            if attr == AX.enhancedUserInterface { self.save(pid) }
        }
    }

    /// 要不要（再）打开：没处理过的要；处理过的，只有那次只许用 Manual、什么都没打开（不认 Manual 的 Chromium App），这次许用 EUI 时再试一次
    static func needsEnable(handled euiAllowedBefore: Bool?, allowEUI: Bool, turnedOn: Bool) -> Bool {
        guard let euiAllowedBefore else { return true }
        return allowEUI && !euiAllowedBefore && !turnedOn
    }

    /// 这个 App 的辅助功能树是不是还没打开（排着队）或者刚被我们打开、可能还没建好（Electron 约需 2 秒，新版 ChatGPT 2~3 秒）。
    /// 不碰对方 App，任何线程都可以调
    func isWarming(_ pid: pid_t?) -> Bool {
        guard let pid else { return false }
        return lock.withLock { pending[pid] != nil || enabledAt[pid].map { Date().timeIntervalSince($0) < 4 } ?? false }
    }

    /// 等 pid 的辅助功能树建好：在它的预热期里每 0.2 秒调一次 check，返回 true 就停（返回 true）；
    /// 返回 nil 表示不用再等了（比如换了 App）；过了预热期或者等了 timeout 秒也停（返回 false）。会阻塞，别在主线程调
    func waitWhileWarming(_ pid: pid_t, timeout: TimeInterval = 3, check: () -> Bool?) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isWarming(pid), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            guard let ok = check() else { return false }
            if ok { return true }
        }
        return false
    }

    /// 开始录制（按下开始那一刻，在打开各 App 之前调）：录制中什么都不关，待执行的关闭都取消，“不在最前面就关”也先停下。
    /// 上一段给别的 App 开的 EUI 先关掉，只留这次最前面的 front（主线程读好传进来；读不到用切换 App 的通知里记下的，都没有就不关）
    func beginRecording(front: pid_t?) {
        queue.async {
            if let keep = front ?? self.frontPID { self.restoreEUI(except: keep) }
            self.recording = true
            self.euiArmed = false
            self.euiFloor = nil
            self.restoreWork?.cancel(); self.restoreWork = nil
            self.euiWork?.cancel(); self.euiWork = nil
        }
    }

    /// 录制结束：排上关闭（Manual 10 分钟），但不在最前面的 EUI 先不关——转写时看一眼别的 App 再切回来贴，树还要在。
    /// 录完判断开始时（armAfterPaste）才按最前面的关、改成约 60 秒后关。
    /// processing：接着要转写、粘贴（停止录制）：EUI 先按 10 分钟兜底（转写超过 1 分钟也不会在贴之前关掉，期间后台读焦点的也缩短不了），
    /// 等 armAfterPaste 改成 60 秒；不会再贴的（取消、开始失败）照旧约 60 秒
    func endRecording(processing: Bool = false) {
        queue.async {
            self.recording = false
            self.euiFloor = processing ? Date().addingTimeInterval(Self.euiFallbackSeconds) : nil
        }
        restoreLater()
    }

    /// 录完判断开始、贴完或者弹了卡片之后调用：EUI 从现在起再留约 60 秒，不在最前面的现在就关，之后它不在最前面了也关
    func armAfterPaste() {
        queue.async { self.euiFloor = nil }
        restoreLater()
        queue.async {
            guard !self.recording else { return }
            self.euiArmed = true
            if let front = self.frontPID { self.restoreEUI(except: front) }
        }
    }

    /// 用完之后排上关闭：Manual 一段时间（默认 10 分钟）内没有新的录制就关回去；eui：EUI 约 60 秒后关（录完到贴之前不早于 euiFloor）。
    /// 录制中不排（录完 endRecording 再排）。
    /// 粘贴前后在后台读网址、焦点的（PasteController）不是给粘贴目标打开的，传 false：只推迟 Manual 的，不延长 EUI
    func restoreLater(eui: Bool = true) {
        let minutes = UserDefaults.standard.object(forKey: "keepWebAXMinutes") as? Double ?? 10
        queue.async {
            guard !self.recording else { return }
            self.restoreWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.restoreNowOnQueue() }
            self.restoreWork = work
            self.queue.asyncAfter(deadline: .now() + max(0, minutes) * 60, execute: work)
            guard eui else { return }
            self.euiWork?.cancel()
            let e = DispatchWorkItem { [weak self] in self?.restoreEUI() }
            self.euiWork = e
            let after = max(Self.euiSeconds, self.euiFloor.map { $0.timeIntervalSinceNow } ?? 0)
            self.queue.asyncAfter(deadline: .now() + after, execute: e)
        }
    }

    /// App 退出时调用：立即关回去。最多等 timeout 秒（排在前面的开、关碰上卡住的 App 时，每个请求还要等 0.3 秒）：
    /// 来不及关的还记着，下次启动时关（restoreLeftovers）
    func restoreNow(timeout: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        queue.async { self.restoreNowOnQueue(); done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func restoreNowOnQueue() {
        // 先清掉记录再关：关的时候又有 App 要打开的话，会重新排上队（排在这次关的后面）。
        // pending 不清：那些 App 的打开还排在队里，轮到时照常打开、记下来
        let restore = lock.withLock { () -> [pid_t: String] in
            let r = turnedOn
            turnedOn = [:]; handled = handled.filter { pending[$0.key] != nil }; enabledAt = [:]
            return r
        }
        let voiceOver = Self.voiceOverOn
        for (pid, attr) in restore {
            if !voiceOver { AX.restoreWebAccessibility(pid: pid, attribute: attr) }
            forget(pid)
        }
        restoreWork = nil
        euiWork?.cancel(); euiWork = nil
    }

    /// 最前面的 App 换了：录完判断开始之后，EUI 给别的 App 开着的就关（它不再是粘贴目标）
    private func frontChanged(to pid: pid_t?) {
        frontPID = pid
        if euiArmed, !recording, let pid { restoreEUI(except: pid) }
    }

    /// 把我们打开的 EUI 关回去（keep 这个 App 的除外）。Manual 的照旧等 10 分钟
    private func restoreEUI(except keep: pid_t? = nil) {
        let off = lock.withLock { () -> [pid_t] in
            let pids = turnedOn.filter { $0.value == AX.enhancedUserInterface && $0.key != keep }.map(\.key)
            for pid in pids {
                turnedOn[pid] = nil; enabledAt[pid] = nil
                if pending[pid] == nil { handled[pid] = nil }   // 下次再给它打开
            }
            return pids
        }
        let voiceOver = Self.voiceOverOn
        for pid in off {
            if !voiceOver { AX.restoreWebAccessibility(pid: pid, attribute: AX.enhancedUserInterface) }
            forget(pid)
        }
        if keep == nil { euiWork = nil }
    }

    /// VoiceOver 开着：两个开关它自己要用（EUI 本来就是给它的），关回去会把它要的也关掉。这时一个都不关（记录照样清掉）
    private static var voiceOverOn: Bool { NSWorkspace.shared.isVoiceOverEnabled }

    // MARK: - 闪退后关回去

    /// 记下我们打开的 EUI：哪个 Say Here（pid、bundle ID）、哪个 App（pid、启动时间、bundle ID）。只在 queue 上调
    private func save(_ pid: pid_t) {
        let app = NSRunningApplication(processIdentifier: pid)
        var entry: [String: Any] = ["owner": Int(ownPID), "pid": Int(pid), "attr": AX.enhancedUserInterface]
        if let b = Bundle.main.bundleIdentifier { entry["ownerBundle"] = b }
        if let d = app?.launchDate { entry["launch"] = d.timeIntervalSince1970 }
        if let b = app?.bundleIdentifier { entry["bundle"] = b }
        UserDefaults.standard.set(Self.saved().filter { !isMine($0, pid) } + [entry], forKey: Self.savedKey)
    }

    /// 关回去了：不用再记着。只在 queue 上调
    private func forget(_ pid: pid_t) {
        let list = Self.saved()
        let rest = list.filter { !isMine($0, pid) }
        if rest.count != list.count { UserDefaults.standard.set(rest, forKey: Self.savedKey) }
    }

    private func isMine(_ e: [String: Any], _ pid: pid_t) -> Bool {
        e["owner"] as? Int == Int(ownPID) && e["pid"] as? Int == Int(pid)
    }

    private static func saved() -> [[String: Any]] {
        UserDefaults.standard.array(forKey: savedKey) as? [[String: Any]] ?? []
    }

    /// 启动时调用：上次闪退、被强制退出时没来得及关的 EUI，那个 App 还在运行（pid、bundle ID、启动时间都对得上）就关回去。
    /// 记下它们的 Say Here 还在运行的（另一个实例；pid 和 bundle ID 都对得上才算，pid 被别的进程用了不算）不动；
    /// 没有辅助功能权限关不了的留到下次启动。VoiceOver 开着时不关（它自己要用），记录也不留。以前的版本记下的 Manual 不关
    func restoreLeftovers() {
        queue.async {
            var keep: [[String: Any]] = []
            let voiceOver = Self.voiceOverOn
            for e in Self.saved() {
                guard let owner = e["owner"] as? Int, let pid = e["pid"] as? Int, e["attr"] as? String == AX.enhancedUserInterface else { continue }
                if owner != Int(self.ownPID), Self.ownerAlive(pid_t(owner), bundle: e["ownerBundle"] as? String) { keep.append(e); continue }
                // 那个 App 已经退出了（pid 可能给了别的进程）：不用关
                guard !voiceOver, let app = NSRunningApplication(processIdentifier: pid_t(pid)), !app.isTerminated,
                      app.bundleIdentifier == e["bundle"] as? String,
                      Self.sameLaunch(app.launchDate, e["launch"] as? Double) else { continue }
                guard AX.isTrusted else { keep.append(e); continue }
                AX.restoreWebAccessibility(pid: pid_t(pid), attribute: AX.enhancedUserInterface)
            }
            UserDefaults.standard.set(keep, forKey: Self.savedKey)
        }
    }

    /// 记下这条的 Say Here 还在运行：pid 还在，而且还是那个 App（bundle ID 一样）。pid 被别的进程用了不算，不然这条一直留着
    private static func ownerAlive(_ pid: pid_t, bundle: String?) -> Bool {
        guard let bundle, isAlive(pid) else { return false }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundle
    }

    private static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// 还是记下时的那一次启动：启动时间差不到 1 秒（两边都读不到时只能靠 bundle ID）
    static func sameLaunch(_ now: Date?, _ saved: Double?) -> Bool {
        switch (now, saved) {
        case (nil, nil): return true
        case let (d?, s?): return abs(d.timeIntervalSince1970 - s) < 1
        default: return false
        }
    }
}
