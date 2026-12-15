import AppKit
import Carbon.HIToolbox

/// 录完时光标在哪，决定直接粘贴还是弹结果卡片（录完时 AppDelegate 调 InputFocus.decide）。分三种：
/// - input：在能打字的地方（输入框、文本区、网页里可编辑的地方、终端）→ 直接粘贴
/// - notInput：看得到焦点、而且肯定不在输入框里——按钮、列表、静态文字、只读文本、网页上没有可编辑的地方、画布 → 弹结果卡片
/// - unknown：看不出来——没有焦点元素、焦点只是窗口 / App / 分组这类“框”、网页树还是空的、读超时 →
///   先让它能读（打开网页辅助功能树、等它建好），还看不出来就照样按 ⌘V（BlindPaste 里那些按 ⌘V 会出事的 App 除外），贴完核对不了就提示自己按 ⌘V。
/// 以前只分“是 / 不是”，看不出来就当“不是”弹卡片：新版 ChatGPT（Electron，不认 AXManualAccessibility）、
/// 微信（界面什么都不暴露）这种 App，光标明明在输入框里也贴不进去，每出一个就要单独处理一次
enum InputFocusState: String {
    case input
    case notInput = "not_input"
    case unknown
}

/// 判断焦点用到的几样信息。真的从辅助功能接口按需读（AX.FocusElement，读过的记住），自检时用假的（FakeFocus）
protocol FocusFacts {
    /// 角色（AXTextArea、AXButton……）；nil：读不到（元素没了、超时）
    var role: String? { get }
    /// 子角色：密码框（原生的 NSSecureTextField、网页里的 <input type=password>）是 AXSecureTextField
    var subrole: String? { get }
    /// 标了“受保护内容”（AXProtectedContent，有的 App 给密码之类的输入框标）
    var protected: Bool { get }
    /// 值（文字内容）能改
    var valueSettable: Bool { get }
    /// 网页里（浏览器、Electron）可编辑区域（contenteditable）里的元素带 AXEditableAncestor
    var editableAncestor: Bool { get }
    /// 有插入点 / 选区
    var selectedRange: Bool { get }
    /// 能用“替换一段文字”的接口（AXReplaceRangeWithText）往里写字，而且是一段真的文字（也报读字的接口，见 InputFocus.writableText）：
    /// Word 的文档正文就是这样，不说自己是文本框，但能打字
    var replacesText: Bool { get }
    /// 往上有网页区域（AXWebArea）：在网页、Electron 的界面里
    var inWebArea: Bool { get }
    /// 子元素个数
    var childCount: Int { get }
    /// 元素所在的 App 是 Chromium / Electron 内核的（AX.isChromiumApp）
    var chromium: Bool { get }
}

/// 自检用：一个写好了各项的“焦点元素”
struct FakeFocus: FocusFacts {
    var role: String?
    var subrole: String? = nil
    var valueSettable = false
    var editableAncestor = false
    var selectedRange = false
    var replacesText = false
    var inWebArea = false
    var childCount = 0
    var protected = false
    var chromium = false
}

/// 录完时的判断结果
struct FocusDecision {
    enum Action: String {
        case paste            // 在输入框里：按 ⌘V
        case blindPaste = "blind"   // 看不出来，照样按 ⌘V
        case card             // 弹结果卡片
    }
    var action: Action
    var state: InputFocusState            // 最后一次判断
    var first: InputFocusState            // 第一次判断（等过、再读过时和 state 不同）
    var reason: String               // 为什么这么判断：text / editable / terminal / control / web_page / opaque / no_focus / timeout……
    var role: String? = nil          // 焦点元素的角色（统计用：哪种元素最常判成 unknown）
    var fallback = "none"            // 第一次看不出来时做了什么：none / warm_wait（等网页树建好）/ recheck（读超时，再读一次）；换了 App 再判断的加 +switched
    var blind: String? = nil         // unknown 时：allowed，或者不闭眼粘贴的原因（files / canvas / remote / system / category / timeout）；
                                     // 焦点在系统界面里的不管判成什么都是 system
    var waitMs: Int? = nil
    var appKind: String? = nil       // unknown 时：App 用什么做的（chromium / qt / flutter / java / uikit / native），不记 App 名
    var category: String? = nil      // unknown 时：App Store 分类（social-networking……），不记 App 名
    /// 贴完靠“剪贴板有没有被读走”来核对：闭眼粘贴；还有靠“替换文字”接口认出来的正文（Word）——读不到里面的字，没法用读回来的文字核对
    var verifiesByRead: Bool { action == .blindPaste || (action == .paste && reason == "replace_text") }
    var otherApp: String? = nil      // 焦点在另一个 App 的浮窗里（Spotlight、Alfred 这类不切到前台的搜索框）时，那个 App 的名字（胶囊上显示“已粘贴到 …”）
    /// 判断的是哪个 App：最前面的、焦点所在的（浮窗的 App；读不到焦点时 nil）。按 ⌘V 之前核对还是不是它（见 PasteController.autoPaste）：
    /// 判断完到按 ⌘V 之间换了 App 的话，⌘V 会发给没判断过的 App——不是输入框、被禁贴的也照样贴
    var frontPID: pid_t? = nil
    var focusPID: pid_t? = nil
    var moved = false                // 判断完、按 ⌘V 之前换了 App，改成弹卡片
    /// unknown 时：谁开着“安全输入”（front / other / none，见 InputFocus.secureInputHolder）。只记进诊断、不拿它判断：
    /// 微信的聊天输入框开着它（实测），焦点在聊天记录上时关不关还没实测过——关的话，它能分出微信里光标在不在输入框（界面什么都不暴露）
    var secureInput: String? = nil
    /// 焦点在通知横幅的“回复”框里（BlindPaste.isNotificationReply）
    var notificationReply = false

    /// 写进这次录制的诊断记录（.diag.json、匿名统计）。只有判断结果和元素类型，没有 App 名、窗口标题、内容
    func record(in diag: RecordingDiag) {
        diag.set("focus_state", state.rawValue)
        diag.set("focus_action", action.rawValue)
        diag.set("focus_reason", reason)
        if first != state { diag.set("focus_first", first.rawValue) }
        if let role { diag.set("focus_role", role) }
        if fallback != "none" { diag.set("focus_fallback", fallback) }
        if let blind { diag.set("focus_blind", blind) }
        if let waitMs { diag.set("focus_wait_ms", waitMs) }
        if let appKind { diag.set("focus_app_kind", appKind) }
        if let category { diag.set("focus_app_category", category) }
        if moved { diag.set("focus_moved", true) }
        if let secureInput { diag.set("focus_secure_input", secureInput) }
    }
}

enum InputFocus {
    /// 文字输入的角色：值能改（或在可编辑区域里）才算输入框，否则是只读的文本（聊天记录、代码块、日志……）
    /// 写字的参数化接口（见 FocusFacts.replacesText）
    static let replaceTextAttribute = Obf.s("Gv5DlBqtXuk85WmzESnFTj/eVYQCpQ==")  // AXReplaceRangeWithText
    /// 读字的参数化接口：真的文字元素（文本框、文本区）都报其中几个，窗口、App、按钮、列表一个都不报（macOS 26.3 实测）
    static let textReadAttributes: Set<String> = Set(Obf.list([
        "Gv5ChRioUe0f2HqPFyL1Qg==",  // AXStringForRange
        "Gv5QhR6zVugsw225JTjgTiXRR44Ig070LsI=",  // AXAttributedStringForRange
        "Gv5ChRioUe0f2HqJEzTmairEaoQIg070LsI=",  // AXStringForTextMarkerRange
        "Gv5DkASmWsw2xViyBSXmTiTY",  // AXRangeForPosition
    ]))

    /// 元素是一段能写的文字：参数化接口里有“替换一段文字”，而且还报读字的接口，或者有插入点 / 选区（selectedRange）。
    /// 只看“替换一段文字”不行：macOS 26 给几乎每个元素都报它——整个 App、每个窗口、窗口的关闭按钮、Finder 的列表都报，
    /// 而且窗口、App 只报这一个（26.3 实测）。以前只看它，焦点停在窗口、分组上的都当成了正文，按 ⌘V、提示“已粘贴”
    /// （0.6.1 用户反馈：系统提醒窗口 UserNotificationCenter 拿着焦点，胶囊写“已粘贴到 UserNotificationCenter”）。
    /// Word 的正文（打印版式、草稿都是版面区域 AXLayoutArea）只报“替换一段文字”、没有读字的接口，但有选区（26.3 实测），所以选区也算
    static func writableText(parameterized names: [String], selectedRange: Bool) -> Bool {
        names.contains(replaceTextAttribute) && (selectedRange || names.contains { textReadAttributes.contains($0) })
    }
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    /// 肯定不是打字的地方的控件、内容（不用再往上找网页）。Finder 的文件列表（列表、分栏、图标）也在这里
    static let controlRoles: Set<String> = [
        "AXStaticText", "AXButton", "AXLink", "AXImage", "AXMenuItem", "AXMenuBarItem", "AXMenu", "AXMenuBar", "AXMenuButton",
        "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXRadioGroup", "AXTabGroup", "AXSlider", "AXIncrementor", "AXScrollBar",
        "AXDisclosureTriangle", "AXRow", "AXCell", "AXColumn", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXToolbar",
        "AXHeading", "AXProgressIndicator", "AXBusyIndicator", "AXValueIndicator", "AXLevelIndicator", "AXColorWell", "AXSplitter",
        "AXDockItem", "AXRuler", "AXHandle",
    ]
    /// 画布：Keynote / Pages / Freeform 的版面、上面选中的图形。按 ⌘V 会把字贴成一个新文本框
    static let canvasRoles: Set<String> = ["AXLayoutArea", "AXLayoutItem"]
    /// 只是个“框”，本身说明不了光标在不在输入框里：自己画界面、不暴露内容的 App，焦点常停在窗口、App、分组上
    static let opaqueRoles: Set<String> = [
        "AXWindow", "AXApplication", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXUnknown", "AXSheet", "AXDrawer", "AXPopover",
        "AXMatte", "AXGrowArea",
    ]
    /// 整个窗口、整个 App、表单、抽屉、弹出框：再怎么报“值能改、有插入点”“能替换文字”也不是正文（下面两条宽松规则不看它们）。
    /// 第二道保险：“能替换文字”已经要求读得出字（writableText），这里连那样的窗口也不算
    static let frameRoles: Set<String> = ["AXWindow", "AXApplication", "AXSheet", "AXDrawer", "AXPopover", "AXMatte", "AXGrowArea"]

    /// 三选一。terminal：焦点所在的是终端 App（整屏文字报成一个值不可改的文本区，但能往里贴，实测）。
    /// 按顺序看，用得到的才读（每读一项都是一次跨进程调用）
    static func classify(_ f: FocusFacts, terminal: Bool) -> (state: InputFocusState, reason: String) {
        // 密码框（原生的 NSSecureTextField、网页里的 <input type=password>：子角色都是 AXSecureTextField；标了“受保护内容”的）：
        // 不往里贴。以前算输入框照样按 ⌘V，管理员密码框（SecurityAgent）里也是。最先看，终端也不例外
        if AX.isSecure(role: f.role, subrole: f.subrole) || f.protected { return (.notInput, "secure") }
        if terminal { return (.input, "terminal") }
        guard let role = f.role, !role.isEmpty else { return (.unknown, "no_role") }
        if textRoles.contains(role) {
            // 只读的文本区不算：以前只看类型，焦点停在 Claude 桌面版的只读区域时也当成输入框按了 ⌘V，提示“已粘贴”，其实什么都没贴进去（用户反馈）
            if f.valueSettable || f.editableAncestor { return (.input, "text") }
            return (.notInput, "read_only")
        }
        if f.editableAncestor { return (.input, "editable") }
        if controlRoles.contains(role) { return (.notInput, "control") }
        // 焦点就是网页本身：有内容的是一张没点进输入框的网页；空的是网页辅助功能树还没建好（新版 ChatGPT 没打开开关时就这样）
        if role == "AXWebArea" { return f.childCount > 0 ? (.notInput, "web_page") : (.unknown, "web_empty") }
        // 网页里的其他元素一律不算：Chrome 给几乎每个元素都报“值可改、有选区”（实测连工具栏按钮都是），
        // 下面那条宽松规则会把整张网页当成输入框——测试用户在没有输入框的网页上录完，提示“已粘贴”却什么也没贴进去。
        // 网页树建好了才有这些元素，所以没有可编辑的上层就是真的不在输入框里
        if f.inWebArea { return (.notInput, "web_page") }
        // 窗口、App 这类“框”：不看下面两条（看不出来，再按界面读不读得到细分，见 refine）
        if frameRoles.contains(role) { return (.unknown, "opaque") }
        // 原生 App 自己画的文字控件：能改文字内容、有插入点，也算。
        // Chromium / Electron 的网页区域外面不算（这条和下一条都不看）：窗口最外层那个分组报“值能改、有选区”，也报读字的接口
        // （Chrome、Claude、Slack、QQ 实测），焦点停在那里是网页树还没建好、哪儿都没点中；它们自己界面里的输入框是文本框角色，上面已经认过了
        if f.valueSettable, f.selectedRange, !f.chromium { return (.input, "custom_text") }
        // 能用“替换一段文字”的接口往里写字、也读得出字（Word 的文档正文：分组、版面区域这类角色，以前判成看不出来 / 画布）。
        // 网页里的上面已经排除了（Chrome 几乎每个元素都报这一类接口）。Willow 也是这样认 Word / OneNote 的正文。
        // 只报“替换一段文字”不算（writableText）：macOS 26 给窗口、App、按钮都报它，以前焦点停在窗口上也走到这里、按了 ⌘V
        if f.replacesText, !f.chromium { return (.input, "replace_text") }
        if canvasRoles.contains(role) { return (.notInput, "canvas") }
        if opaqueRoles.contains(role) { return (.unknown, "opaque") }
        // 其他有明确角色的控件（日期、颜色、以后新加的）：看得到，不是打字的地方
        return (.notInput, "other")
    }

    /// 焦点只是窗口 / App，或者没有焦点元素：要看这个 App 的界面读不读得到（exposesContent，用到才读）。
    /// 读得到的（窗口里有控件、文字，Electron 有网页内容）光标在输入框里时焦点就会是那个输入框，所以这是哪个控件都没点中
    /// （系统设置里没点搜索框时焦点就是窗口）→ 肯定不在；读不到的（微信、网页树没建起来的 Electron / QQ：窗口里只有红绿灯和几层空分组）才真是看不出来。
    /// 焦点停在某一个分组 / 分栏上（Word 的文档区就是这样）不在此列：是某个具体的视图拿着焦点，只是它不说自己是什么
    static func refine(_ r: (state: InputFocusState, reason: String), role: String?,
                       exposesContent: () -> Bool) -> (state: InputFocusState, reason: String) {
        guard r.state == .unknown, r.reason == "no_focus" || (r.reason == "opaque" && (role == "AXWindow" || role == "AXApplication")) else { return r }
        return exposesContent() ? (.notInput, "nothing_focused") : r
    }

    /// 判断结果 → 怎么做。denial：unknown 时这个 App 不闭眼粘贴的原因（BlindPaste.denial），nil = 可以。
    /// system：焦点在系统界面里（登录窗口、管理员密码框……，BlindPaste.isSystem）——看得到输入框也不贴，弹卡片
    static func action(for state: InputFocusState, denial: String?, system: Bool = false) -> FocusDecision.Action {
        if system { return .card }
        switch state {
        case .input: return .paste
        case .notInput: return .card
        case .unknown: return denial == nil ? .blindPaste : .card
        }
    }

    /// 录完时判断：跨进程的读取都在后台做（主线程只读最前面的 App），第一次就判成 input 的直接返回，不多等。
    /// retry：等的时候用户换了 App，按现在最前面的这个再判断一次（只再判断一次）
    @MainActor
    static func decide(retry: Bool = true) async -> FocusDecision {
        let own = ProcessInfo.processInfo.processIdentifier
        // 没有辅助功能权限：读不了焦点，也按不了 ⌘V
        guard AX.isTrusted else { return FocusDecision(action: .card, state: .unknown, first: .unknown, reason: "untrusted") }
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own else {
            return FocusDecision(action: .card, state: .notInput, first: .notInput, reason: "own")
        }
        var d = await Task.detached(priority: .userInitiated) { decide(front: front) }.value
        // 判断的时候用户换了 App（等网页树、再读的时候最常见；一下就判断出来的也可能）：按现在最前面的再判断一次。
        // 以前只在等过、再读过时才看，一下就判断完的照样按旧 App 的结果按 ⌘V，发给了新的 App
        if retry, let now = NSWorkspace.shared.frontmostApplication, now.processIdentifier != front.processIdentifier {
            d = await decide(retry: false)
            d.fallback += "+switched"
        }
        // 不看“安全输入”：微信自己的聊天输入框就开着它（实测），按它拦就再也贴不进微信了。
        // 读得到的密码框按子角色认（classify 的 secure）；系统授权框按 BlindPaste.system 弹卡片
        return d
    }

    /// 后台判断 front（录完时最前面的 App）里的焦点。会阻塞（最多约 3 秒），别在主线程调
    static func decide(front: NSRunningApplication) -> FocusDecision {
        let pid = front.processIdentifier, bundleID = front.bundleIdentifier
        let t0 = CACurrentMediaTime()
        // 马上就要贴了：给粘贴目标开的 AXEnhancedUserInterface 从现在起再留约 60 秒（转写慢的话，录制结束时排上的那次可能快到了），
        // 别的 App 的现在就关，之后它不在最前面了也关（录制中、转写时不关，见 WebAXSession）
        WebAXSession.shared.armAfterPaste()
        var probe = AX.focusProbe(frontPID: pid, bundleID: bundleID)
        let first = probe.state
        var fallback = "none"
        if probe.state != .input {
            // 看不出来：先试着让它能读——打开网页辅助功能树（两个开关，见 AX.enableWebAccessibility；录制开始时多半已经开过，开过的不重复开）。
            // 它是粘贴目标：不认 AXManualAccessibility 的可以用 AXEnhancedUserInterface（录制中只许用前一个的，这时再试一次）。
            // enable 会取消待执行的“过一阵关回去”，所以紧接着重新排上
            if probe.state == .unknown, probe.pid == nil || probe.pid == pid {
                WebAXSession.shared.enable(pid, allowEUI: true)
                WebAXSession.shared.restoreLater()
            }
            if WebAXSession.shared.isWarming(pid) {
                // 网页树是这次录制才打开的、还没建好（录得很短时；新版 ChatGPT 要 2~3 秒）：这时读到的不算数，
                // 每 0.2 秒再读一次，读到输入框就贴，过了预热期（最多再等 3 秒）按最后一次读到的算
                fallback = "warm_wait"
                _ = WebAXSession.shared.waitWhileWarming(pid) {
                    guard front.isActive else { return nil }   // 换了 App 就不等了（NSRunningApplication 可以在后台线程读）
                    probe = AX.focusProbe(frontPID: pid, bundleID: bundleID)
                    return probe.state == .input
                }
            } else if probe.reason == "timeout" {
                // 读超时（对方 App 正忙）：过一会儿再读一次。别的“看不出来”（界面不暴露、焦点只是窗口）再读也一样，不白等
                fallback = "recheck"
                Thread.sleep(forTimeInterval: 0.15)
                if front.isActive { probe = AX.focusProbe(frontPID: pid, bundleID: bundleID) }
            }
        }
        var d = FocusDecision(action: .card, state: probe.state, first: first, reason: probe.reason, role: probe.role, fallback: fallback)
        d.frontPID = pid
        d.focusPID = probe.pid
        if fallback != "none" { d.waitMs = Int((CACurrentMediaTime() - t0) * 1000) }
        // 焦点在另一个 App 的浮窗里：⌘V 是发给它的，按它来判断、写它的名字。
        // Chrome 装的网页 App（com.google.Chrome.app.<id>）窗口归 Chrome 进程，名字还是写网页 App 自己的
        let owner = probe.pid.flatMap { $0 == pid ? nil : NSRunningApplication(processIdentifier: $0) }
        if let owner, let ownerID = owner.bundleIdentifier, !(bundleID ?? "").hasPrefix(ownerID + ".app.") { d.otherApp = owner.localizedName }
        // 焦点在系统界面里（管理员密码框 SecurityAgent、登录窗口……）：不管判成什么都弹卡片。
        // 以前只在看不出来时才查这张表，焦点在 SecurityAgent 的输入框里（浮窗，见 AX.focusProbe）就照样按了 ⌘V
        // 例外：通知横幅里点“回复”出来的小输入框（通知中心进程，读得到、能改的文本框）照常贴（
        // 微信来消息点“回复”，说完弹了卡片——以前整个通知中心都在这张表里）。焦点停在通知窗口、提醒窗口本身的照旧弹卡片
        // 安全输入正被通知进程开着（有密码框之类）时不算
        let focusApp = owner ?? front
        let reply = BlindPaste.isNotificationReply(bundleID: focusApp.bundleIdentifier, state: probe.state, reason: probe.reason,
                                                   secureHeld: secureInputHolder(front: focusApp.processIdentifier) == "front")
        if reply {
            // 胶囊上先写“已粘贴到 通知回复”（不写“通知中心”）；横幅是哪个 App 的在 ⌘V 之后再读，读得出改成“已粘贴到 微信 通知回复”（见 AppDelegate）
            d.otherApp = L.t("paste.notifReply")
            d.notificationReply = true
        }
        if BlindPaste.isSystem(bundleID: focusApp.bundleIdentifier), !reply {
            d.blind = "system"
            d.action = action(for: probe.state, denial: "system", system: true)
            return d
        }
        if probe.state == .unknown {
            let app = owner ?? front
            let traits = AppTraits(app)
            d.appKind = traits.kind
            d.category = traits.category
            // 再读还是超时的也不闭眼贴：对方 App 正卡着，⌘V 会排着队，等它缓过来不知道什么时候、贴到哪
            let denial = probe.reason == "timeout" ? "timeout" : BlindPaste.denial(bundleID: app.bundleIdentifier, category: traits.categoryType)
            d.blind = denial ?? "allowed"
            d.action = action(for: .unknown, denial: denial)
            d.secureInput = secureInputHolder(front: app.processIdentifier)
        } else if probe.reason == "replace_text" {
            // 能用“替换一段文字”的接口写字，可说不准是不是正文：Excel 的格子、Keynote 的文本框形状也可能报这个接口，
            // ⌘V 会盖掉格子、贴出新文本框——这些 App 看不出来时本来就不贴（BlindPaste），这里也照样不贴
            let app = owner ?? front
            let denial = BlindPaste.denial(bundleID: app.bundleIdentifier, category: AppTraits(app).categoryType)
            d.blind = denial ?? "allowed"
            d.action = denial == nil ? .paste : .card
        } else {
            d.action = action(for: probe.state, denial: nil)
        }
        return d
    }

    /// 通知横幅是哪个 App 的（只为胶囊上写“已粘贴到 微信 通知回复”）：在 ⌘V 之后、和粘贴并行地读（AppDelegate），不拖住粘贴。
    /// 只看横幅开头那一两段：往上几层的说明 / 标题的第一段（“微信, 张三, …”的“微信”）、横幅里头两行静态文字（App 名、标题那一行），
    /// 正文里提到的“信息”“邮件”这类不看。总共最多 budget 秒，每次读最多 0.05 秒，第一次读出错、超时就停（通知中心卡住时不等）。
    /// 只在本机读来比对名字，不记、不传
    static func notificationSourceApp(_ focus: AXUIElement, budget: Double = 0.1) -> String? {
        let deadline = CFAbsoluteTimeGetCurrent() + budget
        var stopped = false
        func attr(_ e: AXUIElement, _ n: String) -> CFTypeRef? {
            guard !stopped else { return nil }
            guard CFAbsoluteTimeGetCurrent() < deadline else { stopped = true; return nil }
            AXUIElementSetMessagingTimeout(e, 0.05)
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(e, n as CFString, &v)
            if err == .success { return v }
            if err != .noValue && err != .attributeUnsupported { stopped = true }   // 超时、出错：不再读
            return nil
        }
        var heads: [String] = []
        var top = focus
        var node: AXUIElement? = focus
        for _ in 0..<6 {
            guard let e = node, !stopped else { break }
            if !CFEqual(e, focus) {
                for n in [kAXDescriptionAttribute, kAXTitleAttribute] { if let s = attr(e, n as String) as? String { heads.append(headSegment(s)) } }
                top = e
            }
            if (attr(e, kAXRoleAttribute) as? String) == "AXWindow" { break }
            node = attr(e, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        // 横幅里头两行静态文字，最多看 30 个元素
        var lines: [String] = []
        var queue = [top], seen = 0
        while !queue.isEmpty, seen < 30, lines.count < 2, !stopped {
            let e = queue.removeFirst(); seen += 1
            if CFEqual(e, focus) { continue }   // 回复框里是用户自己的字
            if (attr(e, kAXRoleAttribute) as? String) == "AXStaticText", let s = attr(e, kAXValueAttribute) as? String { lines.append(headSegment(s)) }
            queue += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != own }.compactMap(\.localizedName)
        return matchSourceApp(texts: (heads + lines).filter { !$0.isEmpty }, apps: apps)
    }

    /// 一段文字的头一截：到第一个逗号、换行为止（“WeChat, 张三, 晚上吃饭吗”→“WeChat”）
    static func headSegment(_ s: String) -> String {
        String(s.split(whereSeparator: { ",，、\n".contains($0) }).first ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// 同上（自检用）：按读到的先后，第一段里面含着某个 App 名字的；同一段里取出现得最早的，一样早取名字长的（“QQ音乐”不当成“QQ”）。
    /// 一个字的名字不算
    static func matchSourceApp(texts: [String], apps: [String]) -> String? {
        let names = Set(apps.filter { $0.count >= 2 })
        for t in texts {
            let hits = names.compactMap { n in t.range(of: n).map { (n, t.distance(from: t.startIndex, to: $0.lowerBound)) } }
            if let best = hits.min(by: { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.count > $1.0.count }) { return best.0 }
        }
        return nil
    }

    /// 谁开着“安全输入”（Secure Event Input：密码框、微信的聊天输入框开着它时，别的程序收不到按键）：
    /// "front"（判断的这个 App）、"other"（别的进程）、"none"。读的是当前登录会话的信息（不问对方 App，很快），诊断用
    static func secureInputHolder(front: pid_t) -> String {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return secureInputHolder(pid: (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, front: front)
    }
    static func secureInputHolder(pid: pid_t?, front: pid_t) -> String {
        guard let pid, pid > 0 else { return "none" }
        return pid == front ? "front" : "other"
    }

    // MARK: - 自检

    /// 自检（--focus-decision-check）：假的焦点元素进去，三选一的结果出来；闭眼粘贴的规则；认 ChatGPT 的规则。全对返回 true
    static func selfCheck() -> Bool {
        var failed = false
        func check(_ what: String, _ f: FakeFocus, terminal: Bool = false, _ want: InputFocusState, _ reason: String? = nil) {
            let got = classify(f, terminal: terminal)
            let ok = got.state == want && (reason == nil || got.reason == reason)
            print(ok ? "✓" : "✗", what, "→", got.state.rawValue, got.reason)
            if !ok { failed = true }
        }
        // 在输入框里
        check("文本编辑的正文（AXTextArea，值能改）", FakeFocus(role: "AXTextArea", valueSettable: true, selectedRange: true), .input, "text")
        check("搜索框", FakeFocus(role: "AXSearchField", valueSettable: true), .input, "text")
        check("网页里的输入框（值不能改，但在可编辑区域里）", FakeFocus(role: "AXTextArea", editableAncestor: true, inWebArea: true), .input, "text")
        check("ChatGPT 网页版 / 新版的输入框里的一段字（contenteditable 里的文字）",
              FakeFocus(role: "AXStaticText", editableAncestor: true, inWebArea: true), .input, "editable")
        check("可编辑区域里的分组", FakeFocus(role: "AXGroup", editableAncestor: true, inWebArea: true, childCount: 3), .input, "editable")
        check("终端（整屏文字，值不能改）", FakeFocus(role: "AXTextArea"), terminal: true, .input, "terminal")
        check("原生 App 自己画的文字控件（值能改、有插入点）", FakeFocus(role: "AXGroup", valueSettable: true, selectedRange: true, childCount: 2),
              .input, "custom_text")
        check("Word 的文档正文（分组，能用“替换一段文字”的接口写字）", FakeFocus(role: "AXSplitGroup", replacesText: true, childCount: 3), .input, "replace_text")
        check("能写字的版面区域（以前当成画布）", FakeFocus(role: "AXLayoutArea", replacesText: true), .input, "replace_text")
        check("网页里报能替换文字的按钮（Chrome）：还是不算", FakeFocus(role: "AXButton", replacesText: true, inWebArea: true), .notInput, "control")
        check("网页里报能替换文字的普通元素：还是不算", FakeFocus(role: "AXGroup", replacesText: true, inWebArea: true, childCount: 2), .notInput, "web_page")
        // 肯定不在
        check("Claude 桌面版的只读区域（AXTextArea，值不能改）", FakeFocus(role: "AXTextArea", inWebArea: true), .notInput, "read_only")
        check("原生只读文本框", FakeFocus(role: "AXTextField"), .notInput, "read_only")
        check("按钮", FakeFocus(role: "AXButton"), .notInput, "control")
        check("网页里的按钮（Chrome 报值能改、有选区）", FakeFocus(role: "AXButton", valueSettable: true, selectedRange: true, inWebArea: true),
              .notInput, "control")
        check("静态文字", FakeFocus(role: "AXStaticText"), .notInput, "control")
        check("Finder 列表视图（AXOutline）", FakeFocus(role: "AXOutline", childCount: 20), .notInput, "control")
        check("Finder 分栏视图（AXBrowser）", FakeFocus(role: "AXBrowser", childCount: 3), .notInput, "control")
        check("Finder 图标视图（AXList）", FakeFocus(role: "AXList", childCount: 30), .notInput, "control")
        check("表格里选中的格子", FakeFocus(role: "AXCell", valueSettable: true), .notInput, "control")
        check("一张网页（焦点在网页本身，有内容）", FakeFocus(role: "AXWebArea", childCount: 12), .notInput, "web_page")
        check("网页里可聚焦的 div（Chrome 报值能改、有选区）",
              FakeFocus(role: "AXGroup", valueSettable: true, selectedRange: true, inWebArea: true, childCount: 4), .notInput, "web_page")
        check("Keynote 的版面（画布）", FakeFocus(role: "AXLayoutArea", childCount: 5), .notInput, "canvas")
        check("画布上选中的图形", FakeFocus(role: "AXLayoutItem"), .notInput, "canvas")
        check("没见过的角色（日期选择器之类）", FakeFocus(role: "AXDateField"), .notInput, "other")
        // 密码框：不贴
        check("密码框（NSSecureTextField：文本框，子角色 AXSecureTextField，值能改）",
              FakeFocus(role: "AXTextField", subrole: "AXSecureTextField", valueSettable: true, selectedRange: true), .notInput, "secure")
        check("网页里的 <input type=password>（在可编辑区域里也不算）",
              FakeFocus(role: "AXTextField", subrole: "AXSecureTextField", editableAncestor: true, inWebArea: true), .notInput, "secure")
        check("角色就是 AXSecureTextField", FakeFocus(role: "AXSecureTextField", valueSettable: true), .notInput, "secure")
        check("标了“受保护内容”的文本区", FakeFocus(role: "AXTextArea", valueSettable: true, protected: true), .notInput, "secure")
        check("终端里的密码框：先看密码框", FakeFocus(role: "AXTextField", subrole: "AXSecureTextField"), terminal: true, .notInput, "secure")
        check("搜索框（子角色不是密码框）：照样是输入框", FakeFocus(role: "AXTextField", subrole: "AXSearchField", valueSettable: true), .input, "text")
        // 看不出来
        check("读不到角色（元素没了、超时）", FakeFocus(role: nil), .unknown, "no_role")
        check("焦点只是窗口（自己画界面的 App）", FakeFocus(role: "AXWindow", childCount: 3), .unknown, "opaque")
        check("焦点是整个 App", FakeFocus(role: "AXApplication"), .unknown, "opaque")
        check("空分组（Flutter / 游戏这类自己画的视图）", FakeFocus(role: "AXGroup"), .unknown, "opaque")
        check("原生 App 里的分组（不在网页里）", FakeFocus(role: "AXGroup", childCount: 4), .unknown, "opaque")
        check("滚动区（不在网页里）", FakeFocus(role: "AXScrollArea", childCount: 1), .unknown, "opaque")
        check("空的网页区域（网页辅助功能树还没建好，新版 ChatGPT 没打开开关时）", FakeFocus(role: "AXWebArea"), .unknown, "web_empty")
        // 窗口、App 报能替换文字 / 值能改、有插入点：不是正文（0.6.1 用户反馈：系统提醒窗口被当成输入框贴了进去）。
        // 先看读出来的“能替换文字”：macOS 26.3 上各种元素实际报的参数化接口
        let r = "AXReplaceRangeWithText"
        let lists: [(String, [String], Bool, Bool)] = [
            ("整个 App（只报替换）", [r], false, false),
            ("窗口、提醒窗口、对话框（只报替换，没有选区）", [r], false, false),
            ("Finder 的列表（替换 + 按行列取格子）", ["AXCellForColumnAndRow", r], false, false),
            ("什么都不报", [], false, false),
            ("只能读、不能替换的静态文字", ["AXStringForRange", "AXBoundsForRange"], false, false),
            ("信息的输入框（文本框）", ["AXAttributedStringForRange", "AXBoundsForRange", "AXRangeForLine", r, "AXStringForRange"], true, true),
            ("便笺的正文（文本区）", ["AXAttributedStringForRange", "AXRangeForPosition", r, "AXStringForRange"], true, true),
            ("飞书的输入框（还带文字标记）", ["AXStringForTextMarkerRange", "AXTextMarkerForPosition", r, "AXStringForRange"], true, true),
            ("只有文字标记的正文", ["AXStringForTextMarkerRange", r], false, true),
            // Word（26.3、Word 16.x 实测）：正文在打印版式、草稿里都是版面区域，只报替换、有选区
            ("Word 正文（打印版式、草稿：只报替换，有选区）", [r], true, true),
            // Pages 正文：焦点是滚动区，只报替换和“滚到某个子元素”，没有选区（正文不暴露成文字元素）
            ("Pages 正文（焦点是滚动区）", [r, "AXScrollToShowDescendant"], false, false),
            // OneNote：焦点在分区列表（大纲）；页面本身是 AXUnknown，只报替换
            ("OneNote 的分区列表", ["AXCellForColumnAndRow", r], false, false),
            ("OneNote 的页面（AXUnknown，只报替换）", [r], false, false),
            // Chromium / Electron 窗口最外层的分组：替换、读字的接口都有（另看 chromium，见 classify）
            ("Chrome / Claude / Slack / QQ 窗口最外层的分组",
             ["AXAttributedStringForRange", "AXAttributedStringForTextMarkerRange", "AXLineForIndex", r, "AXStringForRange", "AXStyleRangeForIndex"], true, true),
        ]
        for (what, names, selected, want) in lists {
            let got = writableText(parameterized: names, selectedRange: selected)
            print(got == want ? "✓" : "✗", "能写的文字：\(what)", "→", got)
            if got != want { failed = true }
        }
        // 各种不是正文的焦点（macOS 26 上它们都报替换，读出来 replacesText 是 false）：
        check("提醒窗口 / 对话框（焦点是窗口）", FakeFocus(role: "AXWindow", childCount: 3), .unknown, "opaque")
        check("表单（AXSheet）", FakeFocus(role: "AXSheet", childCount: 4), .unknown, "opaque")
        check("菜单", FakeFocus(role: "AXMenu", childCount: 8), .notInput, "control")
        check("菜单项", FakeFocus(role: "AXMenuItem"), .notInput, "control")
        check("程序坞的图标", FakeFocus(role: "AXDockItem"), .notInput, "control")
        check("程序坞（列表）", FakeFocus(role: "AXList", childCount: 20), .notInput, "control")
        check("Spotlight 的搜索框：照样是输入框", FakeFocus(role: "AXTextField", valueSettable: true, selectedRange: true, replacesText: true), .input, "text")
        check("全屏视频（焦点是窗口）", FakeFocus(role: "AXWindow", childCount: 1), .unknown, "opaque")
        check("全屏视频的播放区域（空分组）", FakeFocus(role: "AXGroup"), .unknown, "opaque")
        check("游戏（自己画的视图，角色 AXUnknown）", FakeFocus(role: "AXUnknown"), .unknown, "opaque")
        check("画布（Keynote 的版面）：还是画布，不是正文", FakeFocus(role: "AXLayoutArea", childCount: 5), .notInput, "canvas")
        check("没见过的角色（日期选择器）：还是“别的控件”", FakeFocus(role: "AXDateField"), .notInput, "other")
        // 实测的几种正文、页面（26.3）：Word 照样贴；Pages、OneNote 的正文看不出来（不闭眼贴的名单里没有它们，照样按 ⌘V、贴完核对）
        check("Word 正文（版面区域，只报替换、有选区）", FakeFocus(role: "AXLayoutArea", selectedRange: true, replacesText: true, childCount: 3), .input, "replace_text")
        check("Pages 正文（焦点是滚动区）", FakeFocus(role: "AXScrollArea", childCount: 1), .unknown, "opaque")
        check("OneNote 的页面（AXUnknown）", FakeFocus(role: "AXUnknown"), .unknown, "opaque")
        check("OneNote 的分区列表（大纲）", FakeFocus(role: "AXOutline", childCount: 6), .notInput, "control")
        // Chromium / Electron 网页区域外面：窗口最外层的分组不是输入框（网页树没建好、哪儿都没点中）
        check("Chrome / Electron 窗口最外层的分组（值能改、有选区、能替换文字）",
              FakeFocus(role: "AXGroup", valueSettable: true, selectedRange: true, replacesText: true, childCount: 1, chromium: true), .unknown, "opaque")
        check("Chromium App 里的输入框（文本框角色）：照样是输入框",
              FakeFocus(role: "AXTextField", valueSettable: true, selectedRange: true, replacesText: true, chromium: true), .input, "text")
        check("Chromium 网页里的输入框：照样是输入框",
              FakeFocus(role: "AXTextArea", editableAncestor: true, replacesText: true, inWebArea: true, chromium: true), .input, "text")
        // 第二道保险：就算读出来能替换文字，窗口、App 这类“框”也不算
        check("系统提醒窗口（焦点是窗口，报能替换文字）：不算输入框", FakeFocus(role: "AXWindow", replacesText: true, childCount: 3), .unknown, "opaque")
        check("窗口报值能改、有插入点：不算输入框", FakeFocus(role: "AXWindow", valueSettable: true, selectedRange: true, childCount: 2), .unknown, "opaque")
        check("整个 App 报能替换文字：不算输入框", FakeFocus(role: "AXApplication", replacesText: true), .unknown, "opaque")
        check("表单（AXSheet）报能替换文字：不算输入框", FakeFocus(role: "AXSheet", replacesText: true, childCount: 4), .unknown, "opaque")
        check("弹出框报值能改、有插入点：不算输入框", FakeFocus(role: "AXPopover", valueSettable: true, selectedRange: true), .unknown, "opaque")

        // 焦点只是窗口 / 没有焦点元素：App 的界面读不读得到
        let refines: [(String, (state: InputFocusState, reason: String), String?, Bool, InputFocusState, String)] = [
            ("系统设置没点中任何控件（焦点是窗口，界面读得到）", (.unknown, "opaque"), "AXWindow", true, .notInput, "nothing_focused"),
            ("微信（没有焦点元素，窗口里只有红绿灯）", (.unknown, "no_focus"), nil, false, .unknown, "no_focus"),
            ("网页树没建起来的 Electron（焦点是窗口，没有网页内容）", (.unknown, "opaque"), "AXWindow", false, .unknown, "opaque"),
            ("界面读得到的 App 没有焦点元素", (.unknown, "no_focus"), nil, true, .notInput, "nothing_focused"),
            ("Word 的文档区（焦点是分栏，界面别处读得到）：不看界面，照样看不出来", (.unknown, "opaque"), "AXSplitGroup", true, .unknown, "opaque"),
            ("读超时：不看界面", (.unknown, "timeout"), nil, true, .unknown, "timeout"),
            ("已经判成输入框的：不看界面", (.input, "text"), "AXTextArea", true, .input, "text"),
        ]
        for (what, r, role, content, want, reason) in refines {
            var asked = false
            let got = refine(r, role: role) { asked = true; return content }
            let ok = got.state == want && got.reason == reason && (asked == (r.reason == "no_focus" || role == "AXWindow"))
            print(ok ? "✓" : "✗", what, "→", got.state.rawValue, got.reason, asked ? "（看了界面）" : "")
            if !ok { failed = true }
        }

        // 怎么做
        let actions: [(InputFocusState, String?, Bool, FocusDecision.Action)] = [
            (.input, nil, false, .paste), (.input, "files", false, .paste),          // 在输入框里就贴，Finder 里改名的输入框也一样
            (.notInput, nil, false, .card), (.unknown, nil, false, .blindPaste), (.unknown, "files", false, .card), (.unknown, "canvas", false, .card),
            (.input, "system", true, .card), (.unknown, "system", true, .card),   // 系统界面（管理员密码框）：看得到输入框也不贴
        ]
        for (state, denial, system, want) in actions {
            let got = action(for: state, denial: denial, system: system)
            let ok = got == want
            print(ok ? "✓" : "✗", "动作：\(state.rawValue) + \(denial ?? "可以闭眼贴")\(system ? "（系统界面）" : "")", "→", got.rawValue)
            if !ok { failed = true }
        }

        // 闭眼粘贴：哪些 App 不行
        let apps: [(String?, String?, String?, String)] = [
            ("com.tencent.xinWeChat", "public.app-category.social-networking", nil, "微信（界面不暴露，以前单独写死“总是粘贴”，现在按通用规则）"),
            ("com.openai.codex", "public.app-category.developer-tools", nil, "新版 ChatGPT"),
            ("com.openai.chatgpt.next", nil, nil, "以后改了 bundle ID 的 ChatGPT"),
            ("com.example.SomeChat", "public.app-category.productivity", nil, "没见过的 App"),
            (nil, nil, nil, "没有 bundle ID 的 App"),
            ("com.apple.finder", nil, "files", "Finder（剪贴板里可能带截图文件，⌘V 会放进文件夹）"),
            ("com.binarynights.ForkLift", "public.app-category.utilities", "files", "ForkLift"),
            ("com.panic.Transmit", nil, "files", "Transmit（传文件）"),
            ("com.figma.Desktop", "public.app-category.graphics-design", "canvas", "Figma"),
            ("com.adobe.Photoshop", nil, "canvas", "Photoshop（com.adobe. 开头的都算）"),
            ("com.bohemiancoding.sketch3", nil, "canvas", "Sketch"),
            ("com.apple.iWork.Keynote", "public.app-category.productivity", "canvas", "Keynote（大小写不同也认）"),
            ("com.microsoft.Excel", "public.app-category.productivity", "canvas", "Excel（⌘V 会盖掉选中的格子）"),
            ("com.apple.Preview", nil, "canvas", "预览"),
            ("com.example.PaintPro", "public.app-category.graphics-design", "category", "没列出来的设计类 App（按分类）"),
            ("com.example.Cutter", "public.app-category.video", "category", "没列出来的剪辑类 App（按分类）"),
            ("com.microsoft.rdc.macos", nil, "remote", "远程桌面（字会原样打进另一台电脑）"),
            ("com.parallels.desktop.console", nil, "remote", "Parallels 虚拟机"),
            ("com.apple.loginwindow", nil, "system", "登录窗口"),
            ("org.virtualbox.app.VirtualBoxVM", nil, "remote", "VirtualBox 虚拟机窗口"),
            ("com.carriez.rustdesk", nil, "remote", "RustDesk"),
            ("tv.parsec.www", nil, "remote", "Parsec"),
            ("com.splashtop.business", nil, "remote", "Splashtop"),
            ("com.edovia.screens.mac", nil, "remote", "Screens"),
            ("com.lemonmojo.RoyalTSX.App", nil, "remote", "Royal TSX"),
            ("com.devolutions.remotedesktopmanager", nil, "remote", "Devolutions Remote Desktop Manager"),
            ("com.moonlight-stream.Moonlight", nil, "remote", "Moonlight"),
            ("com.example.SomeGame", "public.app-category.games", "games", "游戏（全屏时焦点常是窗口、看不出来）"),
            ("com.example.Racer", "public.app-category.racing-games", "games", "游戏的子分类（赛车）"),
            ("com.example.Words", "public.app-category.word-games", "games", "游戏的子分类（文字游戏）"),
            ("com.example.Studio", "public.app-category.developer-tools", nil, "开发工具：照样可以"),
        ]
        for (id, category, want, what) in apps {
            let got = BlindPaste.denial(bundleID: id, category: category)
            let ok = got == want
            print(ok ? "✓" : "✗", "闭眼粘贴：\(what)", "→", got ?? "可以")
            if !ok { failed = true }
        }

        // 系统界面：焦点在这里时看得到输入框也不贴
        let systemUI: [(String?, Bool, String)] = [
            ("com.apple.SecurityAgent", true, "管理员密码框（SecurityAgent，大小写不同也认）"), ("com.apple.loginwindow", true, "登录窗口"),
            ("com.apple.Spotlight", false, "Spotlight（照样贴）"), ("com.apple.finder", false, "Finder"), (nil, false, "没有 bundle ID 的 App"),
            ("com.apple.UserNotificationCenter", true, "系统提醒窗口（UserNotificationCenter，0.6.1 用户反馈“已粘贴到”它）"),
            ("com.apple.notificationcenterui", true, "通知中心、通知横幅"), ("com.apple.controlcenter", true, "控制中心"),
            ("com.apple.dock", true, "程序坞"), ("com.apple.systemuiserver", true, "菜单栏右边的系统图标"),
            ("com.apple.WindowManager", true, "台前调度、桌面小组件"),
        ]
        for (id, want, what) in systemUI {
            let got = BlindPaste.isSystem(bundleID: id)
            let ok = got == want
            print(ok ? "✓" : "✗", "系统界面：\(what)", "→", got)
            if !ok { failed = true }
        }

        // 通知横幅的“回复”框（本机诊断 7shz，2026-12-01：焦点是通知中心进程里能改的 AXTextArea，判成 input，却因为是系统界面弹了卡片）
        let replies: [(String?, InputFocusState, String, Bool, Bool, String)] = [
            ("com.apple.notificationcenterui", .input, "text", false, true, "通知横幅里点“回复”出来的输入框：照常贴"),
            ("com.apple.NotificationCenterUI", .input, "text", false, true, "大小写不同也认"),
            ("com.apple.notificationcenterui", .input, "text", true, false, "安全输入正被通知进程开着：不贴"),
            ("com.apple.UserNotificationCenter", .input, "text", false, false, "旧式提醒窗口（CFUserNotification）：照旧弹卡片"),
            ("com.apple.UserNotificationCenter", .input, "replace_text", false, false, "提醒窗口报“能替换文字”（0.6.1 那次）：照旧弹卡片"),
            ("com.apple.notificationcenterui", .unknown, "opaque", false, false, "焦点停在通知窗口本身：照旧弹卡片"),
            ("com.apple.notificationcenterui", .notInput, "secure", false, false, "通知里的密码框：不贴"),
            ("com.apple.SecurityAgent", .input, "text", false, false, "管理员密码框所在的系统界面：照旧不贴"),
            ("com.apple.controlcenter", .input, "text", false, false, "控制中心：照旧不贴"),
        ]
        for (id, state, reason, secure, want, what) in replies {
            let got = BlindPaste.isNotificationReply(bundleID: id, state: state, reason: reason, secureHeld: secure)
            let ok = got == want
            print(ok ? "✓" : "✗", "通知回复：\(what)", "→", got)
            if !ok { failed = true }
        }
        // 横幅是哪个 App 的：胶囊上写“已粘贴到 微信 通知回复”
        let sources: [([String], [String], String?, String)] = [
            (["微信", "张三", "晚上一起吃饭吗"], ["微信", "QQ", "Safari浏览器"], "微信", "横幅里第一行是 App 名"),
            ([headSegment("WeChat, 张三, 晚上一起吃饭吗")], ["WeChat", "Notes"], "WeChat", "说明里写着“App 名, 发件人, 内容”：只看第一段"),
            ([headSegment("张三, 用信息发我")], ["信息", "微信"], nil, "第一段之后（正文）提到的“信息”不算"),
            (["QQ音乐", "正在播放"], ["QQ", "QQ音乐"], "QQ音乐", "名字一个包含另一个：取长的"),
            (["Slack", "用 Notes 记一下"], ["Notes", "Slack"], "Slack", "按读到的先后：消息内容里提到的别的 App 不算"),
            (["某某", "一条消息"], ["微信"], nil, "认不出：写“已粘贴到 通知回复”"),
            (["X 说：好"], ["X"], nil, "一个字的名字不算"),
        ]
        for (texts, apps, want, what) in sources {
            let got = matchSourceApp(texts: texts, apps: apps)
            let ok = got == want
            print(ok ? "✓" : "✗", "通知来自哪个 App：\(what)", "→", got ?? "nil")
            if !ok { failed = true }
        }

        // 认 ChatGPT 桌面版：bundle ID 改了也认，浏览器（ChatGPT Atlas）不算
        let chatGPT: [(String, Bool)] = [
            ("com.openai.chat", true), ("com.openai.codex", true), ("com.openai.chatgpt", true), ("com.openai.chat.beta", true),
            ("com.openai.atlas", false), ("com.openai", false), (ToneTarget.claudeDesktop, false), ("com.google.Chrome", false),
        ]
        for (id, want) in chatGPT {
            let got = Clipboard.chatGPTApps.contains(id)
            let ok = got == want
            print(ok ? "✓" : "✗", "ChatGPT 桌面版：\(id)", "→", got)
            if !ok { failed = true }
        }

        // ChatGPT 的 Chat / Work 模式：窗口里的一个控件说明了什么（选中的 Chat 马上停，不再往下找）
        let marks: [(String, String, Bool, AX.ChatGPTModeMark?, String)] = [
            ("AXPopUpButton", "Switch mode, current mode: Codex", false, .work, "模式切换显示 Codex"),
            ("AXPopUpButton", "Switch mode, current mode: ChatGPT", false, nil, "模式切换显示 ChatGPT"),
            ("AXButton", "Codex project", false, nil, "项目名里带 Codex 的普通按钮"),
            ("AXCheckBox", "Work", true, .work, "选中的 Work"),
            ("AXCheckBox", "Chat", true, .chat, "选中的 Chat"),
            ("AXCheckBox", "Chat", false, nil, "没选中的 Chat"),
            ("AXPopUpButton", "Choose project", false, .workHint, "Work 模式专属的下拉菜单"),
        ]
        for (role, title, checked, want, what) in marks {
            let got = AX.chatGPTModeMark(role: role, title: title, checked: checked)
            let ok = got == want
            print(ok ? "✓" : "✗", "ChatGPT 模式：\(what)", "→", got.map { "\($0)" } ?? "说明不了")
            if !ok { failed = true }
        }
        // 找 ChatGPT 模式时哪些元素不进去：文字、图片是叶子（不算数），长列表（左边的历史）、对话消息不进去，短列表照样找，侧边栏放到最后
        let walks: [(String, String?, Int, AX.ChatGPTWalk, String)] = [
            ("AXStaticText", nil, 0, .leaf, "文字（叶子，不算数）"), ("AXImage", nil, 0, .leaf, "图片（叶子，不算数）"),
            ("AXList", nil, 40, .skip, "长列表（左边的历史）"), ("AXOutline", nil, 25, .skip, "长的大纲列表"),
            ("AXList", nil, 2, .look, "短列表（可能就是 Chat / Work 切换外面那一层）：照样找"),
            ("AXGroup", "AXDocumentArticle", 0, .skip, "对话里的一条消息"), ("AXGroup", "AXLandmarkNavigation", 0, .later, "侧边栏（导航）：最后找"),
            ("AXGroup", nil, 0, .look, "普通分组"), ("AXWebArea", nil, 0, .look, "新版整个界面的网页：往里找"), ("AXCheckBox", "AXSwitch", 0, .look, "开关"),
        ]
        for (role, subrole, children, want, what) in walks {
            var asked = false
            let got = AX.chatGPTWalk(role: role, subrole: subrole) { asked = true; return children }
            let ok = got == want && asked == (role == "AXList" || role == "AXOutline")   // 只有列表才问有几项
            print(ok ? "✓" : "✗", "ChatGPT 模式：\(what)", "→", got, asked ? "（问了几项）" : "")
            if !ok { failed = true }
        }
        // 什么决定性的控件都没找到时：看到了 Work 专属控件就是 Work；没找完读不出来（不按输入框的提示文字猜成 Chat）；找完了才按提示文字算
        let conclusions: [(Bool, Bool, String, Bool?, String)] = [
            (false, true, "ask chatgpt", nil, "没找完（到了上限），输入框是 Ask ChatGPT：读不出来"),
            (true, true, "", true, "没找完，但已经看到 Work 专属控件：Work"),
            (true, false, "ask chatgpt", true, "找完了，有 Work 专属控件、没有选中的 Chat：Work"),
            (false, false, "ask chatgpt", false, "找完了什么都没有，输入框是 Ask ChatGPT：Chat"),
            (false, false, "", nil, "找完了什么都没有，也没有提示文字：读不出来"),
        ]
        for (workMark, exhausted, hint, want, what) in conclusions {
            let got = AX.chatGPTConclusion(workMark: workMark, exhausted: exhausted, hint: hint)
            let ok = got.work == want
            print(ok ? "✓" : "✗", "ChatGPT 模式：\(what)", "→", got.work.map { "\($0)" } ?? "nil", got.reason)
            if !ok { failed = true }
        }

        // 网页辅助功能树：要不要（再）打开。EUI 只给粘贴目标；以前只许用 Manual、什么都没打开的，成了粘贴目标再试一次
        let enables: [(Bool?, Bool, Bool, Bool, String)] = [
            (nil, false, false, true, "没处理过：打开"),
            (false, false, false, false, "只许 Manual 处理过：不重复"),
            (false, true, false, true, "只许 Manual、什么都没打开，成了粘贴目标：许用 EUI 再试一次"),
            (false, true, true, false, "只许 Manual、已经打开了 Manual：不用 EUI"),
            (true, true, false, false, "许用 EUI 处理过：不重复"),
            (true, false, false, false, "许用 EUI 处理过，这次只许 Manual：不动"),
        ]
        for (before, allowEUI, on, want, what) in enables {
            let got = WebAXSession.needsEnable(handled: before, allowEUI: allowEUI, turnedOn: on)
            let ok = got == want
            print(ok ? "✓" : "✗", "网页树：\(what)", "→", got)
            if !ok { failed = true }
        }
        // 闪退后关回去：还是记下时的那一次启动
        let t = Date().timeIntervalSince1970
        let launches: [(Date?, Double?, Bool, String)] = [
            (Date(timeIntervalSince1970: t), t + 0.2, true, "启动时间对得上"), (Date(timeIntervalSince1970: t + 30), t, false, "重新启动过（pid 一样也不关）"),
            (nil, nil, true, "两边都读不到启动时间（只看 bundle ID）"), (Date(timeIntervalSince1970: t), nil, false, "只有一边读得到"),
        ]
        for (now, saved, want, what) in launches {
            let got = WebAXSession.sameLaunch(now, saved)
            let ok = got == want
            print(ok ? "✓" : "✗", "闪退后关回去：\(what)", "→", got)
            if !ok { failed = true }
        }
        return !failed
    }
}

/// 看不出光标在哪（unknown）时能不能闭着眼按 ⌘V。
/// 用“不行的列一张表”而不是“行的列一张表”：后者就是以前的毛病——没列进去的 App（以后的新版 ChatGPT、新的 Electron App、
/// 微信这种自己画界面的聊天软件）光标在输入框里也贴不进去。⌘V 会出事的 App 集中在几类，按 App Store 分类加一张短表就能认出来：
/// - files：文件管理器、传文件——剪贴板里可能带截图文件（两步粘贴的第二步），⌘V 会把文件放进当前文件夹 / 传上服务器
/// - canvas：设计、修图、剪辑、音乐、演示、白板、表格、预览、照片——⌘V 会在画布 / 时间线上放一个新对象、盖掉选中的格子、往图库里加东西
/// - remote：远程桌面、虚拟机、iPhone 镜像——字会原样打进另一台电脑，对面焦点在终端里的话换行就是回车
/// - system：登录、授权、屏保这类系统界面。这一类看得到输入框也不贴（见 isSystem、InputFocus.decide）
/// 只在看不出来时用：看得到焦点就按看到的来（Finder 里改名的输入框、Figma 里正在编辑的文字照样直接粘贴）。不行的就和以前一样弹卡片。
/// 再读还是超时的也不闭眼贴（见 InputFocus.decide）。两步粘贴的 App（聊天软件、ChatGPT）文字没被读走也会接着贴截图文件：
/// 在这些 App 里贴文件是加成输入框里的附件，不会发出去，不算出事
enum BlindPaste {
    // 下面几张表是闭眼粘贴的核心规则，有逆向价值：字符串都混淆了（见 Obf.swift），明文只在注释里（不进二进制）。
    // 加 / 改 App：填明文，跑 `scripts/obfuscate_strings.py swift <明文>` 拿 blob 粘进来，注释写上明文。`--obf-check` 核对。
    /// 这些 App Store 分类的 App 都不闭眼粘贴（没列在下面的设计、修图、剪辑、音乐软件也认得出来）
    static let deniedCategories: Set<String> = Obf.set([
        "K9NznQOiEespxyW+Fzj3QCTEeM8do07qIc57vks450QS4V8=",  // public.app-category.graphics-design
        "K9NznQOiEespxyW+Fzj3QCTEeM8KuUDuJsBqrBY0+w==",  // public.app-category.photography
        "K9NznQOiEespxyW+Fzj3QCTEeM8MuEv/Jg==",  // public.app-category.video
        "K9NznQOiEespxyW+Fzj3QCTEeM8XpFzzKg==",  // public.app-category.music
    ])
    /// bundle ID（小写比较）：完全一样，或者以带点的前缀开头
    static let files = Obf.list([
        "OMl83wuxT+Y8mW60GCj3VQ==",  // com.apple.finder
        "OMl83wmuXOU4w22+HmI=",  // com.cocoatech.
        "OMl83wioUesrzma0ESTmVGU=",  // com.binarynights.
        "OMl83w+tS+M01ia+Gyij",  // com.eltima.cmd1
        "NNR23xOgUe8hmWW8BDjz",  // org.yanex.marta
        "OMl83xqgUeM6mXyvFyLhSiLC",  // com.panic.transmit
        "OM4/gh+lUKQ6zmq4BCjnRCA=",  // ch.sudo.cyberduck
        "OMl83wuxT+Y8mWmvFST7US7DdYgWuFvj",  // com.apple.archiveutility
    ])
    static let canvas = Obf.list([
        "OMl83wuxT+Y8mWGqGT75CSDTeI8VpUo=",  // com.apple.iwork.keynote
        "OMl83wuxT+Y8mWGqGT75CSXDbIMfo1w=",  // com.apple.iwork.numbers
        "OMl83wuxT+Y8mW6vEyn0SDnb",  // com.apple.freeform
        "OMl83wuxT+Y8mXivEzr7Qjw=",  // com.apple.preview
        "OMl83wuxT+Y8mXi1GTj9VA==",  // com.apple.photos
        "OMl83wuxT+Y8mW60GC3+RD7C",  // com.apple.finalcut
        "OMl83wuxT+Y8mWGwGTr7QirGcQ==",  // com.apple.imovieapp
        "OMl83wuxT+Y8mWSyESXxFns=",  // com.apple.logic10
        "OMl83wuxT+Y8mW+8BC31QinXb4VL4Q==",  // com.apple.garageband10
        "OMl83wuxT+Y8mWWyAiX9SSrGcQ==",  // com.apple.motionapp
        "OMl83wuxT+Y8mWW8HyLhUyrRZNI=",  // com.apple.mainstage3
        "OMl83weoXPg2xGe7AmL3XyjTbQ==",  // com.microsoft.excel
        "OMl83weoXPg2xGe7AmLiSDzTc5EVuEHu",  // com.microsoft.powerpoint
        "OMl83wiuV+803mmzFSP2TiXRLw==",  // com.bohemiancoding.
        "OMl83wyoWOc4mQ==",  // com.figma.
        "OMl83wulUOg8mQ==",  // com.adobe.
        "OMl83xmkTeM/22m/BWI=",  // com.seriflabs.
        "OMl83wmgUfw4mQ==",  // com.canva.
        "OMl83xqoR+812mmpGT7mQirbLw==",  // com.pixelmatorteam.
        "OMl83wWsUeM+xWeoBmL9SiXfZpMbt0n2LA==",  // com.omnigroup.omnigraffle
        "OMl83w+tWuktxWezWD73RifCaIwfs0D7O8M=",  // com.electron.realtimeboard
        "OMl83waoUe84xWGpD2I=",  // com.linearity.
        "NNR23witWuQ90nq7GTn8QyrCaI4U/w==",  // org.blenderfoundation.
        "NNR23wOvVPk61ni4WA==",  // org.inkscape.
        "NNR23w2oUvp3",  // org.gimp.
        "OMl83wu0S+U90nu2WA==",  // com.autodesk.
        "OMl83wegR+U3mQ==",  // com.maxon.
        "NcNl3wegR+U3mQ==",  // net.maxon.
        "OMl83witXuky2mm6Hy+/Qy7FaIYU/w==",  // com.blackmagic-design.
        "OMl83wujU+8t2Gbz",  // com.ableton.
        "OMl83wmuXOE2xCavEy3iQjk=",  // com.cockos.reaper
        "OMl83wioS/0w0CY=",  // com.bitwig.
        "OMl83wOsXu08mmS0GCm8",  // com.image-line.
        "OMl83wu3Vu53",  // com.avid.
        "OMl83x6kXOIq2mGpHmLxRibCYJITsA==",  // com.techsmith.camtasia
        "NcNl3x6kU+8qw3q4FyG8VCjEZIQUt0P1Pg==",  // net.telestream.screenflow
    ])
    static let remote = Obf.list([
        "OMl83wuxT+Y8mXu+BCn3STjeYJMTv0g=",  // com.apple.screensharing
        "OMl83wuxT+Y8mXq4GyPmQi/TcooOvl8=",  // com.apple.remotedesktop
        "OMl83wuxT+Y8mXu+BCn3SSjZb5UTv1rzPd4=",  // com.apple.screencontinuity
        "OMl83weoXPg2xGe7AmLgQyiY",  // com.microsoft.rdc.
        "OMl83xqgTes1222xBWI=",  // com.parallels.
        "OMl83xysSOsr0iY=",  // com.vmware.
        "OMl83x+1UuspxyY=",  // com.utmapp.
        "OMl83x6kXucv3m2qEz68",  // com.teamviewer.
        "OMl83xqpVuY42WyvGWLzSTLSZJIR",  // com.philandro.anydesk
        "OMl83xr0TPMqmWKoGzw=",  // com.p5sys.jump
        "OMl83xikXuYv2Wvz",  // com.realvnc.
        "OMl83wmoS/gwzyY=",  // com.citrix.
        "OMl83wWsUeMqxGnz",  // com.omnissa.
        "OMl83wSuUus632GzE2I=",  // com.nomachine.
        // VirtualBox（虚拟机窗口 org.virtualbox.app.VirtualBoxVM）、RustDesk、Parsec、Splashtop、Screens、Royal TSX、
        // Devolutions Remote Desktop Manager、Moonlight（串流，键盘照样发过去）
        "NNR23xyoTf4s1mS/GTS8",  // org.virtualbox.
        "OMl83wmgTfgw0nLz",  // com.carriez.
        "L9A/gQuzTO86mQ==",  // tv.parsec.
        "OMl83xmxU+sq33yyBmI=",  // com.splashtop.
        "OMl83w+lUPww1iY=",  // com.edovia.
        "OMl83wakUuU32me3GWI=",  // com.lemonmojo.
        "OMl83w6kSeU1wny0GSLhCQ==",  // com.devolutions.
        "OMl83weuUOQ13m+1AmHhUznTYIxU",  // com.moonlight-stream.
    ])
    static let system = Obf.list([
        "OMl83wuxT+Y8mWSyESX8UCLYZY4N",  // com.apple.loginwindow
        "OMl83wuxT+Y8mXu4FTngTj/PYIYfv1s=",  // com.apple.securityagent
        "OMl83wuxT+Y8mWSyFS3+Rj7CaYQUpUb5KNNxoghy",  // com.apple.localauthentication.
        "OMl83wuxT+Y8mXu+BCn3STjXd4QI/w==",  // com.apple.screensaver.
        "OMl83wuxT+Y8mWyyFSc=",  // com.apple.dock
        "OMl83wuxT+Y8mXukBTj3Sj7fcoQIp0ro",  // com.apple.systemuiserver
        "OMl83wuxT+Y8mWuyGDjgSCfVZI8OtF0=",  // com.apple.controlcenter
        "OMl83wuxT+Y8mWayAiX0TijXdYgVv0z/J9N9vxM1",  // com.apple.notificationcenterui
        "OMl83wuxT+Y8mWuyBCnhQjnAaIIfogHvIMZ/qAgo",  // com.apple.coreservices.uiagent
        // 系统提醒窗口（“磁盘没有正常推出”这类，不切到前台、拿着焦点：⌘V 会发给它）、台前调度和桌面小组件
        "OMl83wuxT+Y8mX2uEz78SD/fZ4gZsFvzJsl7qAgo50U=",  // com.apple.usernotificationcenter
        "OMl83wuxT+Y8mX+0GCj9UCbXb4AdtF0=",  // com.apple.windowmanager
    ])

    /// 不能闭眼粘贴的原因；nil = 可以。category：Info.plist 里的 LSApplicationCategoryType
    static func denial(bundleID: String?, category: String?) -> String? {
        if listed(bundleID, files) { return "files" }
        if listed(bundleID, canvas) { return "canvas" }
        if listed(bundleID, remote) { return "remote" }
        if listed(bundleID, system) { return "system" }
        if let category, deniedCategories.contains(category) { return "category" }
        // 游戏（public.app-category.games 和 action-games、puzzle-games 这些子分类）：⌘V 发进去可能变成游戏里的操作，看不出来时不闭眼贴
        if let category, category.hasPrefix("public.app-category."), category.hasSuffix("games") { return "games" }
        return nil
    }

    /// 画布、远程桌面这两张表里的 App（粘贴时不给它们图文混排版：HTML 里的图会贴成画布上的对象，远程桌面贴的是另一台电脑，见 Clipboard.keepsAgentVersion）
    static func isCanvasOrRemote(bundleID: String?) -> Bool { listed(bundleID, canvas) || listed(bundleID, remote) }

    /// 通知横幅、通知中心的进程（旧式提醒窗口 UserNotificationCenter 不在这里：它不是回复框，照旧算系统界面）
    static let notificationUI = Obf.list([
        "OMl83wuxT+Y8mWayAiX0TijXdYgVv0z/J9N9vxM1",  // com.apple.notificationcenterui
    ])
    static func isNotificationUI(bundleID: String?) -> Bool { listed(bundleID, notificationUI) }
    /// 焦点在通知的“回复”输入框里：通知进程里一个读得到、能改的文本框（classify 的 "text"；密码框是 secure，不算），
    /// 而且安全输入不是这个进程开着的（secureHeld）。焦点停在通知窗口本身的照旧不贴
    static func isNotificationReply(bundleID: String?, state: InputFocusState, reason: String, secureHeld: Bool) -> Bool {
        listed(bundleID, notificationUI) && state == .input && reason == "text" && !secureHeld
    }

    /// 系统界面（登录窗口、管理员密码框 SecurityAgent、程序坞、控制中心……）：焦点在这里时看得到输入框也不贴
    static func isSystem(bundleID: String?) -> Bool { listed(bundleID, system) }

    /// bundle ID（小写比较）在表里：完全一样，或者以带点的前缀开头
    private static func listed(_ bundleID: String?, _ list: [String]) -> Bool {
        let id = (bundleID ?? "").lowercased()
        return !id.isEmpty && list.contains { $0.hasSuffix(".") ? id.hasPrefix($0) : (id == $0 || id.hasPrefix($0 + ".")) }
    }
}

/// 统计、调试用：App 是用什么做的、App Store 里是哪一类（不记 App 名）。只看 App 包里的文件，不碰对方进程
struct AppTraits {
    /// chromium（Electron、CEF、Chrome 系浏览器）/ qt / flutter / java / uikit（iPad App、Catalyst）/ native；读不到包时 nil
    let kind: String?
    /// LSApplicationCategoryType，原样
    let categoryType: String?
    /// 去掉 public.app-category. 前缀
    var category: String? { categoryType.map { $0.replacingOccurrences(of: "public.app-category.", with: "") } }

    init(_ app: NSRunningApplication) { self.init(bundleURL: app.bundleURL) }

    init(bundleURL: URL?) {
        guard let url = bundleURL else { kind = nil; categoryType = nil; return }
        let info = Bundle(url: url)?.infoDictionary ?? [:]
        categoryType = info["LSApplicationCategoryType"] as? String
        let fm = FileManager.default
        func has(_ path: String) -> Bool { fm.fileExists(atPath: url.appendingPathComponent(path).path) }
        if AX.isChromiumApp(bundleURL: url) { kind = "chromium" }
        else if has("Contents/Frameworks/QtCore.framework") || has("Contents/Frameworks/QtGui.framework") { kind = "qt" }
        else if has("Contents/Frameworks/FlutterMacOS.framework") { kind = "flutter" }
        else if has("Contents/jbr") || has("Contents/runtime") || has("Contents/Java") || has("Contents/PlugIns/jdk") { kind = "java" }
        else if info["UIDeviceFamily"] != nil { kind = "uikit" }
        else { kind = "native" }
    }
}
