import AppKit
import AVFoundation
import Foundation

/// “帮助改进 Say Here”：用户同意后，把录制内容传到 say.here，用来做评测、训练我们自己的模型、查出错的原因。
/// 和匿名统计（Telemetry）是两个开关：那个只有数字、不含内容；这个含内容。
/// - 在哪里选（一个开关，哪里都不单独问）：
///   新手引导登录那一步底下一行（标题、一句说明、开关、“了解详情”，见 Onboarding 的 ImproveRow），不单独占一步、不弹同意窗口；
///   设置 → 通用 里是同一个开关，打开、关掉都直接生效。
/// - 开关一开始的样子：后台在 /api/auth/me 给 contrib_default（"on" | "ask"，后台按请求所在国家、州和这个账号去过哪些地区算），
///   **而且**这台 Mac 的系统地区在默认开的那几个地方（defaultOnRegions：美国、日本、香港、新西兰），才开着（defaultOn）；
///   拿不到、对不上一律关着。后台随时能把某个地方改成关（不用发版）；要多开一个地方，后台和 defaultOnRegions 都要加。
///   那一行开着、在屏幕上露出来了（rowShown）：记下告知过，时间是露出来的时候——引导登录那一步（新用户、只为登录打开的、换了账号），
///   或者 设置 → 数据与隐私 那一页上的同一行（source settings；在 设置 → 账户 里登录的，账户页只有一个链接到那一页）；
///   之后点“继续”还是直接关窗口都算。开着没关就按默认开（default_on）传。
///   自己打开（引导里、账户页、设置里）：按同意记（文案版本、时间、在哪儿打开的）；关着：不传。
///   老用户（更新到这一版时这台 Mac 上已经登录着的账号，markExistingAccount）不用告知，
///   默认开的直接传；别的账号（这一版里才登录的、换的账号）都要告知过才按默认开传（needsNotice；首页“准备好了”卡片上那一行也算）。
///   每段上传记下凭什么收的（finish 的 meta：basis consent / default_on 和对应的版本、时间）。
/// - 本机转写的录制不传（开始录制时就定了）：选了本机转写、或者云端用不了，声音本来就不离开这台 Mac，说过的话要算数。
/// - 同意按账号记，带文案的版本（consentVersion）：没选过、换了个没选过的账号、同意时的文案比 oldestConsent 旧，都算没选过，一律不传。
///   没登录时不记（记在空账号下会算到下一个登录的人头上）。
/// - 要登录、要拿得到令牌（Features.account 开着时）：没令牌传的东西后台记不上账号，删账号、点“删除”都删不到它。
///   钥匙串一时读不出令牌（锁着、重新签名后访问规则对不上），App 还算登录着：这时不传、不删，排着的留着等读得到。
/// - 一段录制归谁：开始录制时记下（.contribute.json：账号、贡献编号、同意的文案版本、当时开没开），处理完时还一样才排队——
///   处理要几十秒，期间退出登录换了人、点了删除、关掉了，这段都不传。排队的每一段也记着这些，传之前、传的每一步都再核对。
/// - 传什么：录音（从录屏里抽出声音，不传整段视频）、转写原文、最终文字（含用户在结果卡片里改过的）、
///   截图（局部和整屏）、截图里认出的文字、指点 / 点击 / 划选的时间线（只有列出来的操作：被筛掉的滚动、以前的版本录的悬停不传，
///   本机的 events.jsonl 照旧全留着；用户删掉的那几条带 "removed"：结果卡片里删的是 "card"（最终文字里本来就少了它们）、
///   粘贴之后在输入框里删的是 "field"（只从同样会上传的 corrections.json 里看得出来的那些，范围见 fieldRemovedActions）——
///   只是标明是哪几条，不多采集什么，后台拿来做“误判的指向”评测集，见 removedActions）、诊断信息（各步耗时、用的模型、粘贴到哪类 App）、
///   整理时截图文字留了哪些行（screen-filter.json），以及贴进去之后用户改了什么（corrections.json，见 CorrectionRecord：
///   贴进去的那段话改前改后、每处改动和学词规则的判断；用户在那段话中间自己打的字会一起记进去，像密码、密钥的词不记）。
/// - 身份：录制按一个随机的“贡献编号”存（和设备号无关），上传时带登录令牌、不带设备号：后台记下账号，删除账号时一起删。
///   退出登录、换了账号就换一个新编号，还没传的也不传了、正在传的停下（不能记到下一个账号名下）。
/// - 删除（“删除已分享的录制”）：用点的那一刻的账号和令牌，后台删这个编号的，再删这个账号以前用别的编号（别的 Mac、重装之前）分享的；
///   一次删不完（done: false）用同一个编号接着删，中途换了账号就停（下次那个账号点了再接着删）。一点删除，这个编号就不再用来传
///   （队列里它的拿掉、正在传的停下），换新编号；没删完的编号按账号记着。后台说这个编号删过了（start 回 accept: false,
///   reason: deleted，别的 Mac 上删的）：换新编号，队列里这个编号的拿掉。
/// - 不传：用过密码管理器、钥匙串访问的录制（按事件里记的 bundle id 认；以前的录制没有 bundle id，按 App 名，含各语言系统里的叫法）；
///   录音超过 30 MB 的整段不传（不传少了录音的半段）。
/// - 录完 200 秒后再传（等用户在结果卡片里改完字，也等贴进去之后的修改跟踪结束：最长 3 分钟）；断网、后台出错就留着下次再传，最多留 50 段；
///   退出 App 也不丢（队列存在本机，按 bundle id 分开：测试版和正式版不混）。再传时用同一个 session（后台接着收，不另起一段）。
///   排着的、传到一半的不要了（关掉、换账号、点删除、文案版本变了）：已经开始的那段记进“要丢掉”的单子（存在本机），
///   让后台丢掉（finish 带 abort）；断网、限流、App 退出时没丢成的，下次接着丢。正在传的文件刚取消的，等 5 秒再丢（让发出去的那个 PUT 先落地）。
/// 后台接口：
///   POST /api/contrib/start  {contributor, session, files:[{name,type,size}]} → {accept, uploads:[{name,url,path}]}
///     （accept=false：这段不要；reason：deleted 这个编号删过了 / sampled / daily_cap / finished）
///   PUT 每个 url（直传存储）
///   POST /api/contrib/finish {contributor, session, files:[path], meta}（meta 带同意的文案版本和时间）；
///     {contributor, session, abort: true}：丢掉这一段已经传上去的和它的记录
///   POST /api/contrib/delete {contributor} → {ok, deleted, done, account}（done=false：没删完，用同一个编号再调一次；502：再试；
///     account=false：令牌没认出来，只删了这个编号的）
enum Contribute {
    /// 同意文案的版本（自己打开时记下、随上传报给后台）。5：引导里、账户页、设置里那一行开关和那一句
    /// “允许用你的录音、截图和文字来评估和改进我们的 AI 模型，内容存放在美国。了解详情 →”（2026-11-30）；
    /// 4：“分享录音和截图，帮我们测试和训练模型（存放在美国）。”、3：更长的一句（都只在测试版里）；
    /// 2：以前的同意窗口，审定的全文加“分享录制”按钮（2026-11-25）
    static let consentVersion = 5
    /// 最旧的还算数的同意。2 的全文比 3 那一句说得多、还要点按钮，照样算；以后文案实质改了（要重新问）就把这里改成新的版本
    static let oldestConsent = 2

    /// 当前登录的账号（Account 告诉的，见 accountChanged；没登录是 ""）
    static var account: String { settings.string(forKey: accountKey) ?? "" }

    /// 告知的版本（默认开：引导里、账户页开着的那一行，首页那一行——都是同一句——设置里那一行和隐私页那一节）。文字实质改了就加 1：要再告知一次。
    /// 4：“允许用你的录音、截图和文字…”那一句（和 consentVersion 5 同一句，2026-11-30）。3、2：以前那几句（测试版）；
    /// 早先的测试版在通知窗口一出现就记了“告知过”（版本 1）
    static let noticeVersion = 4
    /// 默认开的新用户：告知过才传。**一行开关**：false 就不等告知、默认开的直接传
    nonisolated(unsafe) static var noticeRequired = true
    /// 测试用：换掉系统地区
    nonisolated(unsafe) static var regionOverride: String?

    /// 后台说这个账号能不能默认开（/api/auth/me、/api/auth/exchange 的 contrib_default；没有这个字段按 "ask"）
    static func serverDefaultChanged(_ value: String?) {
        guard !account.isEmpty else { return }
        var all = settings.dictionary(forKey: serverDefaultKey) ?? [:]
        all[account] = value == "on" ? "on" : "ask"
        settings.set(all, forKey: serverDefaultKey)
    }
    private static let serverDefaultKey = "contributeServerDefault"

    /// 系统地区在这几个地方，后台说 on 时才默认开。和后台的名单（DEFAULT_ON）对应：
    /// 美国（伊利诺伊、华盛顿除外，后台按州管）、日本、香港、新西兰；新加坡先按关（后台名单里有它，这里没有就是关）。
    /// 后台看的是请求从哪来（可能挂着代理），系统地区是第二道保险：欧盟、英国、中国这些要先同意的地方的 Mac 不会因为在美国连上来就默认开
    static let defaultOnRegions: Set<String> = ["US", "JP", "HK", "NZ"]

    /// 这个账号默认开：后台说 on，而且这台 Mac 的系统地区在 defaultOnRegions 里（两个都满足才算，见文件开头）
    static var defaultOn: Bool {
        feature && settings.dictionary(forKey: serverDefaultKey)?[account] as? String == "on"
            && defaultOnRegions.contains(regionOverride ?? Locale.current.region?.identifier ?? "")
    }

    /// 这个账号什么时候被告知过（默认开）：引导里那一行露出来的时间（kind row）、数据与隐私那一页（kind settings；测试版里还有账户页的 kind account）、首页那一行（kind new）；
    /// 以前的测试版里老用户点了通知的时间（kind upgrade）
    static var notice: (version: Int, at: Double, kind: String)? {
        guard let rec = settings.dictionary(forKey: noticeKey)?[account] as? [String: Any] else { return nil }
        return (rec["version"] as? Int ?? 0, rec["at"] as? Double ?? 0, rec["kind"] as? String ?? "upgrade")
    }
    private static let noticeKey = "contributeNotice"

    /// 更新到这一版后第一次启动时调（Account 初始化时，带着那时登录着的账号）：这个账号是老用户，不用告知。
    /// 只记这一次：之后登录的账号（新用户、换的账号、退出后在 设置 → 账户 里登录的）都要告知过才按默认开传。
    /// （以前按“在这一版里走完向导”认新用户：走完向导以后才登录、换账号的就成了老用户，不用告知——审查发现）
    static func markExistingAccount(_ user: String?) {
        guard !settings.bool(forKey: existingCheckedKey) else { return }
        settings.set(true, forKey: existingCheckedKey)
        guard let user, !user.isEmpty else { return }
        settings.set([user: true], forKey: existingKey)
    }
    private static let existingCheckedKey = "contributeExistingChecked"
    private static let existingKey = "contributeExisting"
    /// 这个账号是更新前就登录着的老用户
    static var isExistingAccount: Bool { settings.dictionary(forKey: existingKey)?[account] as? Bool == true }

    /// 告知过了：引导里、账户页那一行开着露出来了（rowShown），或者看到了首页那一行。已经告知过这一版的不再记（时间要的是第一次）。
    /// 后台的 contrib_default 后来变成 ask、又变回 on：以前的告知照样算（同一版文字，用户已经知道了），不再弹一次
    static func noticeShown(kind: String, at time: Date = Date()) {
        guard signedIn, (notice?.version ?? 0) < noticeVersion else { return }
        var all = settings.dictionary(forKey: noticeKey) ?? [:]
        all[account] = ["version": noticeVersion, "at": time.timeIntervalSince1970, "kind": kind]
        settings.set(all, forKey: noticeKey)
    }

    /// “帮助改进”那一行开着、在屏幕上露出来了（默认开、这个账号没选过）：记下告知过（时间就是现在）。
    /// source：row 引导登录那一步 / settings 设置 → 数据与隐私（以前的测试版还有 account：账户页上那一行）。
    /// 调的地方先看窗口在不在屏幕上（被挡住、在后面的不算）。
    /// 哪种打开方式都算（新用户、只为登录打开的、换了账号），之后点“继续”还是直接关窗口也都算：看到了就是告知过（审查：
    /// 只在“继续”时记的话，在只为登录打开的窗口里看了就关，传上去的没有告知时间）
    static func rowShown(source: String = "row", at time: Date = Date()) {
        guard choice == nil, defaultOn else { return }
        noticeShown(kind: source, at: time)
    }
    /// 那一行算不算露出来了：所在的窗口看得见、没被整个挡住（测试用 onScreenOverride 换掉，--contrib-row-check），
    /// 而且这一行自己大半在可见范围里（在滚动区里被滚到上面、下面去的不算：数据与隐私那一页上“隐私”在最下面）
    @MainActor static func onScreen(_ view: NSView?) -> Bool {
        guard let view, let window = view.window else { return false }
        let windowShown = onScreenOverride.map { $0(window) } ?? (window.isVisible && window.occlusionState.contains(.visible))
        guard windowShown else { return false }
        // 这一行在窗口里的位置，和窗口内容、外面那层滚动区的可见范围取交集（不用 visibleRect：不裁边的视图它会算到自己外面去）
        // 还没排版（高度是 0）：不知道在哪，不算看到（审查：.task、刚放进窗口时的那一下可能在第一次排版之前就跑了）
        let h = view.bounds.height
        guard h > 0 else { return false }
        var shown = view.convert(view.bounds, to: nil)
        if let content = window.contentView { shown = shown.intersection(content.convert(content.bounds, to: nil)) }
        if let clip = view.enclosingScrollView?.contentView { shown = shown.intersection(clip.convert(clip.bounds, to: nil)) }
        return !shown.isNull && shown.height >= h * 0.6
    }
    nonisolated(unsafe) static var onScreenOverride: ((NSWindow) -> Bool)?

    /// 告知过这一版；老用户（markExistingAccount）、不要求告知时直接算好了
    private static var noticeReady: Bool {
        guard noticeRequired, !isExistingAccount else { return true }
        guard let n = notice, n.version >= noticeVersion else { return false }
        return true
    }

    /// 开关显示开没开（引导里那一行、设置里）：默认开的账号没选过也是开着的
    static var switchOn: Bool { choice == true || (choice == nil && defaultOn) }

    /// 这个账号现在凭什么传：“consent:版本”（自己打开的，版本是当时的文案）/ “default_on:版本”（默认开、告知过）；不传：nil。
    /// 排队的每一段、开始录制时的记录都记着它：变了（关掉又打开、换了文案重新同意）就不按原来的传
    static var terms: String? {
        guard feature, signedIn else { return nil }
        if choice == true { return "consent:\(consentRecord?.version ?? consentVersion)" }
        if choice == nil, defaultOn, noticeReady { return "default_on:\(noticeVersion)" }
        return nil
    }

    /// 这个账号自己选的（引导里、设置里那个开关）；没选过、同意时的文案比 oldestConsent 旧：nil
    static var choice: Bool? {
        guard let rec = settings.dictionary(forKey: consentKey)?[account] as? [String: Any] else { return nil }
        // 明确说过“不”：哪一版文案都算（文案改了不能把“不”变成没选过、又按默认开传）；说过“好”的要是还算数的版本
        if rec["share"] as? Bool == false { return false }
        return (rec["version"] as? Int ?? 0) >= oldestConsent ? rec["share"] as? Bool : nil
    }

    /// 这个账号同意的是哪一版文案、什么时候点的、在哪儿打开的（随每段录制报给后台：出了争议时能证明同意过、当时看到的是哪段文字）。
    /// source：row 引导里那一行（那一句说明）/ settings 设置里（设置里那段长说明）；以前的同意窗口（版本 2）没记：nil
    static var consentRecord: (version: Int, at: Double, source: String?)? {
        guard choice == true, let rec = settings.dictionary(forKey: consentKey)?[account] as? [String: Any] else { return nil }
        return (rec["version"] as? Int ?? 0, rec["at"] as? Double ?? 0, rec["source"] as? String)
    }

    /// 记下这个账号的选择（和文案版本、时间、在哪儿选的：row / settings）。没登录时不记（只能关：排着的、正在传的照样停）。
    /// 不分享：还没传的不传了，正在传的停下
    static func choose(_ share: Bool, source: String? = nil) {
        if signedIn {
            var all = settings.dictionary(forKey: consentKey) ?? [:]
            var rec: [String: Any] = ["share": share, "version": consentVersion, "at": Date().timeIntervalSince1970]
            if let source { rec["source"] = source }
            all[account] = rec
            settings.set(all, forKey: consentKey)
        }
        if !share {
            dropQueued { _ in true }
            stopUploads { _ in true }
        }
    }

    /// 要登录才传（Features.account 开着时）
    static var signedIn: Bool { !accountRequired || !account.isEmpty }
    private static var accountRequired: Bool { accountRequiredOverride ?? Features.account }

    /// 现在传不传（有凭据：自己打开的，或者默认开、告知过）
    static var enabled: Bool {
        get { terms != nil }
        set { choose(newValue) }
    }

    /// 默认开、不是老用户、没选过、还没被告知过这一版：先不传，等看到那一行（引导登录那一步、账户页、首页“准备好了”卡片上那一行）
    static var needsNotice: Bool {
        noticeRequired && !isExistingAccount && feature && signedIn && choice == nil && defaultOn && (notice?.version ?? 0) < noticeVersion
    }

    private static var feature: Bool { featureOverride ?? Features.contribute }
    private static let consentKey = "contributeConsent"

    /// 随机的贡献编号（和设备号无关）；还没有就建一个
    static var contributorID: String {
        if let id = settings.string(forKey: "contributorID") { return id }
        let id = newID()
        settings.set(id, forKey: "contributorID")
        return id
    }
    private static func newID() -> String { "c_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// 登录的账号变了（Account：启动时、登录、核对账户时传账户 ID，退出登录时传 nil）。退出登录、换了账号：换一个新编号，
    /// 还没传的不传了、正在传的停下（那是上一个账号录的）。更新到这一版后第一次只记下当前账号，不换
    static func accountChanged(to user: String?) {
        let now = user ?? ""
        let was = settings.string(forKey: accountKey)
        guard was != now else { return }
        settings.set(now, forKey: accountKey)
        guard was != nil else { return }
        settings.removeObject(forKey: "contributorID")
        dropQueued { _ in true }
        stopUploads { _ in true }
    }
    private static let accountKey = "contributorAccount"

    /// 登录令牌：Features.account 开着时一定要拿到（钥匙串读不出来就不传、不删）；没开账号功能时不用（token 是 nil，ok 是 true）
    static func token() -> (ok: Bool, token: String?) {
        guard accountRequired else { return (true, nil) }
        if let tokenOverride { let t = tokenOverride(); return (t != nil, t) }
        if case .token(let t) = AuthToken.load() { return (true, t) }
        return (false, nil)
    }

    // MARK: 一段录制归谁

    static let stampFile = ".contribute.json"

    /// 开始录制时调（AppDelegate）：记下这段录制归哪个账号、用哪个编号、凭什么传（terms）、当时传不传。
    /// local：这段用本机转写（选了本机转写，或者云端用不了）——声音不离开这台 Mac，这段不传
    static func recordingStarted(dir: URL, local: Bool = false) {
        let t = terms
        let on = t != nil && !local
        let stamp: [String: Any] = ["account": account, "contributor": on ? contributorID : "", "terms": t ?? "", "local": local, "share": on]
        if let data = try? JSONSerialization.data(withJSONObject: stamp) { try? data.write(to: dir.appendingPathComponent(stampFile)) }
    }

    /// 开始录制时记下的，现在还一样（传、不是本机转写、同一个账号、同一个编号、同样的凭据）。看完就删掉这个记录（里面有账号 ID）
    private static func stampStillHolds(_ dir: URL) -> Bool {
        let url = dir.appendingPathComponent(stampFile)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONSerialization.jsonObject(with: data) as? [String: Any], s["share"] as? Bool == true, s["local"] as? Bool != true
        else { return false }
        return s["account"] as? String == account && s["contributor"] as? String == settings.string(forKey: "contributorID")
            && s["terms"] as? String == terms
    }

    /// 处理完没走到 recorded() 的（出错、转写失败又没有要列出的操作）：把这个记录删掉（里面有账号 ID）
    static func discardStamp(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(stampFile))
    }

    /// 启动时：闪退、强制退出留下的记录（1 天以前写的）删掉。1 天以内的不动：可能是另一个正在跑的 Say Here 正在录的那一段
    static func sweepStamps(in root: URL, olderThan age: TimeInterval = 86_400) {
        let fm = FileManager.default, cutoff = Date().addingTimeInterval(-age)
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let url = root.appendingPathComponent(name).appendingPathComponent(stampFile)
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: 密码管理器

    /// 用过这些 App 的录制不传（按事件里记的 bundle id，不分大小写，前缀一样就算）。Keeper 的两个前缀没核实过（老版本 / 新版本）
    static let excludedBundles = [
        "com.apple.keychainaccess", "com.apple.passwords", "com.agilebits.onepassword", "com.1password.", "com.bitwarden.",
        "com.dashlane.", "com.lastpass.", "org.keepassxc.", "com.keepassium.", "in.sinew.enpass", "me.proton.pass", "com.nordsec.nordpass",
        "com.siber.roboform", "com.callpod.keeper", "com.keepersecurity.", "com.markmcguill.strongbox", "com.hicknhacksoftware.macpass",
    ]
    /// macOS 14 没有“密码”这个 App：苹果的密码在“系统设置”的“密码”那一页和 Safari（含技术预览版）设置的“密码”那一栏；
    /// 系统设置的“钱包与 Apple Pay”那一页有卡片信息。这些 App 的窗口标题是这一页的名字（跟着系统语言），是这些之一就算。
    /// 名字取自系统自己的翻译（macOS 26 的“密码”App 和“钱包与 Apple Pay”设置页的 InfoPlist.loctable，全部语言），
    /// 比较前统一成小写、普通空格和连字符（系统的写法里有不换行空格、不换行连字符、阿拉伯语的方向符）。
    /// 没覆盖到的（知道，先不做）：Safari 的“自动填充”一栏（卡号；这台 Mac 上找不到 Safari 自己的翻译）、
    /// 浏览器自带的密码管理（Chrome、Edge、Firefox 的设置页）。反过来，Safari 里标题正好是这些词之一的网页
    /// （比如意大利语的 “Password”、“Parole”）也会被当成密码页，这一段不传——只是少传一段，不改
    static let passwordWindowApps: Set<String> = ["com.apple.systempreferences", "com.apple.safari", "com.apple.safaritechnologypreview"]
    static let passwordTitles: Set<String> = [
        "adgangskoder", "contrasenyes", "contraseñas", "gesla", "hasła", "hesla", "heslá", "jelszavak", "kata laluan", "kata sandi",
        "lozinke", "lösenord", "mots de passe", "mật khẩu", "palavras-passe", "parolalar", "parole", "passord", "password", "passwords",
        "passwörter", "salasanat", "senhas", "wachtwoorden", "συνθηματικά", "пароли", "паролі", "סיסמאות", "كلمات السر", "पासवर्ड",
        "รหัสผ่าน", "パスワード", "密码", "密碼", "암호",
    ]
    static let walletTitles: Set<String> = [
        "carteira e apple pay", "cartera i apple pay", "cartera y apple pay", "cartes et apple pay", "cüzdan ve apple pay",
        "denarnica in apple pay", "dompet & apple pay", "lommebok og apple pay", "lompakko ja apple pay", "novčanik i apple pay",
        "peněženka a apple pay", "peňaženka a apple pay", "plånbok och apple pay", "portefeuille et apple pay", "portfel i apple pay",
        "portofel și apple pay", "tárca és apple pay", "ví & apple pay", "wallet & apple pay", "wallet e apple pay", "wallet en apple pay",
        "wallet y apple pay", "wallet и apple pay", "πορτοφόλι και apple pay", "гаманець і apple pay", "ארנק ו-apple pay",
        "المحفظة و apple pay", "वॉलेट और apple pay", "กระเป๋าสตางค์และ apple pay", "ウォレットとapple pay", "銀包與apple pay", "錢包與apple pay",
        "钱包与apple pay", "지갑 및 apple pay",
    ]
    static func normalizedTitle(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{2011}", with: "-")
            .replacingOccurrences(of: "\u{200F}", with: "").replacingOccurrences(of: "\u{200E}", with: "").lowercased()
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    /// 以前的录制没记 bundle id：按 App 名（小写）。只列确定的叫法，再加上这台 Mac 上现在的叫法（localNames）。
    /// 现在上传的录制都是记了 bundle id 的（开始录制时要有记录才排队），这只是兜底
    static let excludedApps: Set<String> = [
        "1password", "1password 7", "1password 8", "bitwarden", "dashlane", "lastpass", "keepassxc", "keepassium", "enpass",
        "proton pass", "nordpass", "roboform", "keeper password manager", "strongbox", "macpass",
        "passwords", "密码", "keychain access", "钥匙串访问", "鑰匙圈存取", "キーチェーンアクセス", "키체인 접근", "schlüsselbundverwaltung",
    ]
    private static let localNames: Set<String> = {
        var out = Set<String>()
        for id in ["com.apple.keychainaccess", "com.apple.Passwords"] {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                out.insert(FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "").lowercased())
            }
        }
        return out
    }()

    /// 这一段录制里用过密码管理器之类：整段不传（events.jsonl 里全部的事件，被筛掉的也算）
    static func inExcludedApp(_ dir: URL) -> Bool {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return false }
        for line in text.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let b = (obj["bundle"] as? String)?.lowercased()
            if let b, excludedBundles.contains(where: { b.hasPrefix($0) }) { return true }
            if let b, passwordWindowApps.contains(b), let w = (obj["window"] as? String).map(normalizedTitle),
               passwordTitles.contains(w) || (b == "com.apple.systempreferences" && walletTitles.contains(w)) { return true }
            if let app = (obj["app"] as? String)?.lowercased(), excludedApps.contains(app) || localNames.contains(app) { return true }
        }
        return false
    }

    // MARK: 队列

    private static let delay: TimeInterval = 200   // 比修改跟踪最长的 3 分钟多一点，corrections.json 才赶得上
    private static let maxQueued = 50
    /// 一个文件最大多少（后台的上限）。录音超过的：整段不传
    nonisolated(unsafe) static var maxFileBytes = 30_000_000
    private static let queue = DispatchQueue(label: "sayhere.contribute")
    nonisolated(unsafe) private static var pending: [[String: Any]] = load()
    nonisolated(unsafe) private static var running = false
    /// 正在传的那一段（关掉、换账号、点删除时停下它：取消正在传的文件）
    nonisolated(unsafe) private static var current: (task: Task<UploadOutcome, Error>, dir: String, contributor: String)?

    // 自检（--contrib-check）用：换掉设置、队列文件、功能开关、要不要登录、令牌、发给后台的请求、传文件和抽录音
    nonisolated(unsafe) private static var settings = UserDefaults.standard
    nonisolated(unsafe) private static var queueFile: URL?
    nonisolated(unsafe) static var featureOverride: Bool?
    nonisolated(unsafe) static var accountRequiredOverride: Bool?
    nonisolated(unsafe) static var tokenOverride: (() -> String?)?
    nonisolated(unsafe) static var call: ((_ path: String, _ body: [String: Any], _ token: String?) async throws -> [String: Any])?
    nonisolated(unsafe) static var put: ((_ request: URLRequest, _ file: URL) async throws -> Int)?
    nonisolated(unsafe) static var extractOverride: ((URL) async -> URL?)?
    /// 删除时后台出错（5xx）隔多久再试（秒，第 n 次乘 n）
    nonisolated(unsafe) static var deleteRetryDelay: Double = 3
    /// 删除没删完（done: false）时，隔多久接着调（秒）
    nonisolated(unsafe) static var deleteSpacing: Double = 1
    /// 正在传的文件被取消后，隔多久再让后台丢掉这一段（秒）
    nonisolated(unsafe) static var abortDelayAfterCancel: Double = 5
    /// 临时副本（截图、录音、events.jsonl）放哪：自检放自己的文件夹，数“有没有留下”时不数别的进程的
    nonisolated(unsafe) static var tempDirOverride: URL?
    static var tempDir: URL { tempDirOverride ?? FileManager.default.temporaryDirectory }
    /// 正在录制、整理（AppDelegate 设）：这时不重新编码截图、不开始传（编 HEIC 会和录屏抢编码器），过一会儿再看
    @MainActor static var isBusy: () -> Bool = { false }
    nonisolated(unsafe) static var busyOverride: (() -> Bool)?
    /// 忙着时隔多久再看（秒）
    nonisolated(unsafe) static var busyRetry: Double = 60
    nonisolated(unsafe) private static var busyRetryScheduled = false
    private static func busy() async -> Bool {
        if let busyOverride { return busyOverride() }
        return await MainActor.run { isBusy() }
    }
    static func useForTesting(settings d: UserDefaults, queueFile url: URL) {
        settings = d
        queueFile = url
        queue.sync { pending = load() }
    }
    /// 测试用：队列里排着的（录制文件夹、贡献编号、session）
    static var queuedForTesting: [(dir: String, contributor: String?, session: String?)] {
        queue.sync { pending.map { ($0["dir"] as? String ?? "", $0["contributor"] as? String, $0["session"] as? String) } }
    }

    /// 队列文件的名字：按 bundle id 分开（测试版、正式版的设置、钥匙串、后台都不一样，队列也不能混）
    static func queueFileName(bundleID: String?) -> String { "contribute-queue.\(bundleID.flatMap { $0.isEmpty ? nil : $0 } ?? "debug").json" }
    private static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SayHere")
    }
    private static var queueURL: URL {
        if let queueFile { return queueFile }
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        return supportDir.appendingPathComponent(queueFileName(bundleID: Bundle.main.bundleIdentifier))
    }

    /// 一段录制处理完了：开着“帮助改进”、开始录制时记下的还一样，就排进队列，200 秒后上传
    static func recorded(dir: URL, now: Date = Date()) {
        let holds = stampStillHolds(dir)   // 先看（看完记录就删掉），再判断
        guard let t = terms, holds else { return }
        let contributor = contributorID, who = account
        queue.async {
            pending.removeAll { $0["dir"] as? String == dir.path }
            pending.append(["dir": dir.path, "at": now.timeIntervalSince1970 + delay, "contributor": contributor, "account": who, "terms": t])
            save()
            // 排满了（几乎一直在录、录制中又一直传不了）：最早的拿掉。开始传过的照样让后台丢掉，正在传的停下
            let overflow = Set(pending.prefix(max(0, pending.count - maxQueued)).compactMap { $0["dir"] as? String })
            guard !overflow.isEmpty else { return }
            DispatchQueue.global(qos: .utility).async {
                dropQueued { overflow.contains($0["dir"] as? String ?? "") }
                if let c = queue.sync(execute: { current }), overflow.contains(c.dir) { c.task.cancel() }
            }
        }
        queue.asyncAfter(deadline: .now() + delay + 1) { Task(priority: .utility) { await flush() } }
    }

    /// 启动时：以前的版本留下的清掉，上次没丢成的接着丢，1 分钟后接着传
    static func start() {
        migrateLegacy(in: supportDir)
        DispatchQueue.global(qos: .utility).async { sweepStamps(in: Storage.sessionsRoot) }
        Task { await processAborts() }
        queue.asyncAfter(deadline: .now() + 60) { Task(priority: .utility) { await flush() } }
    }

    /// 以前的版本留下的：共用的队列文件、只记了开没开的选择
    static func migrateLegacy(in dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("contribute-queue.json"))
        settings.removeObject(forKey: "contributeData")
    }

    /// 这一段现在还该不该传：还开着、还是排队时的账号、同样的凭据、编号没在删、还在队列里
    private static func stillWanted(_ e: [String: Any]) -> Bool {
        guard let dir = e["dir"] as? String, let c = e["contributor"] as? String, let t = terms else { return false }
        return account == e["account"] as? String && e["terms"] as? String == t && !allDeleting.contains(c)
            && queue.sync { pending.contains { $0["dir"] as? String == dir } }
    }

    /// 停下正在传的那一段（which：按它的贡献编号挑）
    private static func stopUploads(_ which: (String) -> Bool) {
        let c = queue.sync { current }
        if let c, which(c.contributor) { c.task.cancel() }
    }

    /// 从队列里拿掉（which 挑的那些）。已经开始传的（记着 session）记进“要丢掉”的单子：让后台丢掉传上去的那部分。
    /// abort: false——这个编号整个在删，不用一段段丢
    /// abort: false——这个编号整个在删，不用一段段丢；但正在传的那一段（flying）照样过一会儿再丢：取消前发出去的 PUT
    /// 可能在删除之后才落地，那个文件没有记录，删除和清理都找不到它。flying: false——不是从外面停下正在传的（传的那一方自己拿掉）
    private static func dropQueued(abort: Bool = true, flying abortFlying: Bool = true, _ which: ([String: Any]) -> Bool) {
        // 拿掉和记进“要丢掉”的单子在同一个队列上做：和 abortPass 改单子不会互相覆盖
        let wait: Double? = queue.sync {
            let gone = pending.filter(which)
            guard !gone.isEmpty else { return nil }
            pending.removeAll(where: which)
            save()
            let inFlight = current?.dir
            let started: [[String: Any]] = gone.compactMap { e in
                guard let s = e["session"] as? String, let c = e["contributor"] as? String else { return nil }
                let flying = abortFlying && e["dir"] as? String == inFlight
                guard abort || flying else { return nil }
                // 正在传的那一段：文件刚被取消，等一会儿再丢（让已经发出去的 PUT 先落地）
                var a: [String: Any] = ["contributor": c, "session": s, "after": Date().timeIntervalSince1970 + (flying ? abortDelayAfterCancel : 0)]
                if e["finishing"] as? Bool == true { a["keep"] = true }   // 发过 finish：可能已经收完了，丢不成就一直留着
                return a
            }
            guard !started.isEmpty else { return nil }
            addAborts(started)
            return started.compactMap { $0["after"] as? Double }.max().map { max(0, $0 - Date().timeIntervalSince1970) } ?? 0
        }
        if let wait { queue.asyncAfter(deadline: .now() + wait + 0.2) { Task { await processAborts() } } }
    }

    /// 记进“要丢掉”的单子（在 queue 上调）。最多 200 段；3 天以前的不要了（后台的清理任务 2 天后就删没完成的那段）——
    /// 发过 finish 的（keep）除外：那一段可能已经收完了，清理任务不会删，丢不成就一直留着；超过 200 段时先挤掉会过期的
    private static func addAborts(_ list: [[String: Any]]) {
        let cutoff = Date().timeIntervalSince1970 - 3 * 86_400
        var all = ((settings.array(forKey: abortKey) as? [[String: Any]] ?? []) + list)
            .filter { $0["keep"] as? Bool == true || ($0["after"] as? Double ?? 0) >= cutoff }
        while all.count > 200 { all.remove(at: all.firstIndex { $0["keep"] as? Bool != true } ?? 0) }
        settings.set(all, forKey: abortKey)
    }

    private static let abortKey = "contributeAborts"
    /// 还要让后台丢掉的那几段（测试用）
    static var abortsForTesting: [[String: Any]] { settings.array(forKey: abortKey) as? [[String: Any]] ?? [] }

    nonisolated(unsafe) private static var abortsRunning = false, abortsAgain = false

    /// 让后台丢掉单子上的那几段（到时间了的）：成功了、或者后台说这个请求不对（4xx）就划掉；断网、5xx、限流留着下次。
    /// 同一时间只跑一个：别处又要丢时，跑完这一遍再看一遍（这一遍里没丢成的不马上重试）
    static func processAborts() async {
        let mine: Bool = queue.sync {
            if abortsRunning { abortsAgain = true; return false }
            abortsRunning = true
            return true
        }
        guard mine else { return }
        var tried = Set<String>()
        repeat {
            queue.sync { abortsAgain = false }
            await abortPass(skipping: &tried)
        } while queue.sync(execute: { abortsAgain })
        queue.sync { abortsRunning = false }
    }

    private static func abortPass(skipping tried: inout Set<String>) async {
        let now = Date().timeIntervalSince1970
        for a in settings.array(forKey: abortKey) as? [[String: Any]] ?? [] where (a["after"] as? Double ?? 0) <= now {
            guard let c = a["contributor"] as? String, let s = a["session"] as? String, tried.insert(s).inserted else { continue }
            var finished = true
            do { _ = try await post("api/contrib/finish", ["contributor": c, "session": s, "abort": true], timeout: 15, token: token().token) }
            catch let e as Backend.Failure where (400..<500).contains(e.status) && e.status != 429 { finished = true }
            catch { finished = false }
            if finished {
                queue.sync {   // 和 dropQueued 加单子在同一个队列上：不会把刚加进来的覆盖掉
                    let left = (settings.array(forKey: abortKey) as? [[String: Any]] ?? []).filter { !($0["session"] as? String == s && $0["contributor"] as? String == c) }
                    settings.set(left, forKey: abortKey)
                }
            }
        }
    }

    /// 把到时间了的一段段传出去；失败的留着下次（下次录完或下次启动）。再传时用同一个 session
    /// aborts: false——忙着时隔一会儿再试的那一次不跑“丢掉”那一遍（断网时一直录，每分钟一轮 15 秒的超时没必要）
    static func flush(now: Date = Date(), aborts: Bool = true) async {
        if aborts { await processAborts() }
        guard enabled else { return }
        // 凭据变了的（按旧文案、关掉又打开、默认开改成了同意）：不传了
        let t = terms
        dropQueued { $0["terms"] as? String != t }
        // 钥匙串读不出令牌：先不传，排着的留着
        let tok = token()
        guard tok.ok else { return }
        let due: [[String: Any]] = queue.sync {
            guard !running else { return [] }
            let list = pending.filter { ($0["at"] as? Double ?? 0) <= now.timeIntervalSince1970 }
            if !list.isEmpty { running = true }
            return list
        }
        guard !due.isEmpty else { return }
        var later = false   // 录制开始了：没传的留着，过一会儿再传
        for e in due {
            guard let path = e["dir"] as? String, let contributor = e["contributor"] as? String else { continue }
            if await busy() { later = true; break }
            // 期间删了已分享的录制、换了账号、关掉了：不再传
            guard stillWanted(e) else { dropQueued { $0["dir"] as? String == path }; continue }
            // 这一段的 session：第一次问后台（start）之前存进队列（upload 里），再传时接着用（后台接着收，不另起一段）。
            // 没问过后台就停下的（录制开始了、没内容）不存：后台没见过的 session 不用丢
            let triedBefore = e["session"] != nil   // 以前问过一次（后台可能已经有它的一部分）
            let session = e["session"] as? String ?? UUID().uuidString.lowercased()
            let entry = e
            let task = Task(priority: .utility) {   // 重新编码截图挺费 CPU：让着前台
                try await upload(dir: URL(fileURLWithPath: path), contributor: contributor, session: session, token: tok.token,
                                 terms: entry["terms"] as? String) { stillWanted(entry) }
            }
            queue.sync { current = (task, path, contributor) }
            var done = false, abort = false, stop = false
            do {
                let outcome = try await task.value
                done = true
                switch outcome {
                case .finished, .stopped: break   // 传完了 / 停下了（清队列的那一方已经把传上去的记进了要丢掉的单子）
                // 编截图时开始录制了：还没开始传，留着，过一会儿再传
                case .deferred: done = false; later = true
                // 这次没开始传：以前传过一次的，后台那一部分丢掉
                case .skipped: abort = triedBefore
                // 后台不要：以前传过一次的也丢掉——除了已经收完了的（finished，丢了就把收好的删了）和整个编号删了的
                case .refused(let r): abort = triedBefore && r != "finished" && r != "deleted"
                }
            } catch {
                Diag.log("SayHere contribute: \(error.localizedDescription)")
                if task.isCancelled {
                    done = true   // 停下了：队列已经被清掉的那一方拿掉，传上去的记进了要丢掉的单子
                } else if let f = error as? Backend.Failure, case .http(let c, _) = f {
                    if c == 401 {
                        // 令牌不认了：留着，等重新登录（Account 那边会处理退出）。没开账号功能（开发时）：后台一律不收，拿掉
                        if accountRequired { stop = true } else { done = true }
                    } else if c == 403 {
                        done = true   // 这个编号、session 是别的账号的：拿掉，不丢（丢就把别人的删了）
                    } else if (400..<500).contains(c) && c != 429 {
                        done = true; abort = true   // 这一段后台不收：拿掉，传上去的丢掉
                    }
                }
            }
            queue.sync { current = nil }
            // 发过 finish 的（回答可能丢在半路，其实已经收完了）：自己拿掉时不让后台丢——再传时录制被自动清理了（skipped）、
            // 后台先查同意（consent）都会走到这里，丢了就把用户分享了的删了。没收完的后台 2 天后自己清理。
            // 只有用户关掉、退出登录、点删除（那几处自己记“要丢掉”）才丢
            if abort, queue.sync(execute: { pending.first { $0["dir"] as? String == path }?["finishing"] as? Bool == true }) { abort = false }
            // 传完了、这段本来就不传、后台不要（accept=false）、后台说这一段不对（4xx）：从队列里拿掉；断网、5xx、限流：留着
            if done { dropQueued(abort: abort, flying: false) { $0["dir"] as? String == path } }
            if stop || later { break }
        }
        queue.sync { running = false }
        if later { retryWhenIdle() }
    }

    /// 忙着（录制、整理中）没传的：过 busyRetry 秒再试（只排一个）
    private static func retryWhenIdle() {
        let first: Bool = queue.sync {
            if busyRetryScheduled { return false }
            busyRetryScheduled = true
            return true
        }
        guard first else { return }
        queue.asyncAfter(deadline: .now() + busyRetry) {
            busyRetryScheduled = false
            Task(priority: .utility) { await flush(aborts: false) }
        }
    }

    /// 传一段的结果
    enum UploadOutcome: Equatable {
        /// 传完了（finish 成功）
        case finished
        /// 这次没开始传（录制没了、用过密码管理器、没有内容、录音太大）
        case skipped
        /// 后台不要（accept=false 和它说的原因）
        case refused(String)
        /// 编截图时开始录制了：这次先不传（还没开始传），排着的留着
        case deferred
        /// 半路不该传了（关掉、换账号、点删除）：清队列的那一方已经把传上去的记进了要丢掉的单子
        case stopped
    }

    /// 传一段。contributor、session：排队时定下的；token：登录令牌（显式带上，不在半路重读）；
    /// terms：凭什么传（自己打开的，start 带上同意的文案版本）；wanted：每一步之前核对还该不该传
    static func upload(dir: URL, contributor: String? = nil, session: String? = nil, token: String? = nil, terms entryTerms: String? = nil,
                       wanted: @escaping () -> Bool = { enabled }) async throws -> UploadOutcome {
        let fm = FileManager.default
        guard wanted() else { return .stopped }
        guard fm.fileExists(atPath: dir.appendingPathComponent("session.md").path), !inExcludedApp(dir) else { return .skipped }
        // 要传的文件：上传时的名字 → 本机文件
        var files: [(name: String, url: URL, type: String)] = []
        // 传完删掉的临时副本
        var temps: [URL] = []
        defer { for t in temps { try? fm.removeItem(at: t) } }
        // transcript.json 传去掉“我的要求”（用户自己写的话）的副本，传完删掉
        let transcriptURL = dir.appendingPathComponent("transcript.json")
        let transcriptCopy = fm.fileExists(atPath: transcriptURL.path) ? TranscriptOutput.shareableCopy(of: transcriptURL) : nil
        defer { if let transcriptCopy { TranscriptOutput.removeShareableCopy(transcriptCopy, original: transcriptURL) } }
        if let transcriptCopy { files.append(("transcript.json", transcriptCopy, "application/json")) }
        files.append(("session.md", dir.appendingPathComponent("session.md"), "text/markdown"))
        // events.jsonl：只传列出来的操作（shown 不是 false 的）。滚动（以前的版本录的）、以前的版本录的悬停
        // 连同它们的元素名、窗口标题、选中的字都不传；本机的照旧全留着
        if let events = shownEventsCopy(dir) { files.append(("events.jsonl", events, "application/x-ndjson")); temps.append(events) }
        for (local, name, type) in [(".diag.json", "diag.json", "application/json"), (".meta.json", "meta.json", "application/json")] {
            let u = dir.appendingPathComponent(local)
            if fm.fileExists(atPath: u.path) { files.append((name, u, type)) }
        }
        // 录音：从录屏里抽出声音（AAC），放在临时目录，传完删掉。太大的（超过后台一个文件的上限）整段不传：不传缺了录音的半段
        if fm.fileExists(atPath: dir.appendingPathComponent("rec.mp4").path) {
            let rec = dir.appendingPathComponent("rec.mp4")
            if let audio = await (extractOverride ?? extractAudio)(rec) {
                temps.append(audio)
                let size = (try? fm.attributesOfItem(atPath: audio.path)[.size] as? Int) ?? 0
                if size > maxFileBytes {
                    Diag.log("SayHere contribute: 录音 \(size / 1_000_000) MB，超过上限，这段不传")
                    return .skipped
                }
                files.append(("audio.m4a", audio, "audio/mp4"))
            }
        }
        // 截图按顺序：每张的局部图、认出的文字、整屏图（后台一段最多收 60 个文件，截图太多时后面的不传）
        let all = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
        let listedShots = PostProcessor.shownShots(in: dir)   // 重新转写时筛掉的操作的截图不传
        let indices = all.compactMap { n -> Int? in
            guard n.range(of: #"^\d{1,4}\.jpg$"#, options: .regularExpression) != nil, let i = Int(n.dropLast(4)) else { return nil }
            if let listedShots, !listedShots.contains(i) { return nil }
            return i
        }.sorted()
        // 截图传的是重新编码的副本：HEIC 0.5（这台 Mac 编不了 HEIC 时 JPEG 0.6），本机录制文件夹里的原图不动、不缩小。
        // 实测 16 段录制：HEIC 0.5 约是原图（JPEG 0.82）的 37%，截图识别出的文字和原图差不到 2 个百分点
        // 一张一张编（每张用完就放掉内存），编之前看一眼：开始录制了就先不传，过一会儿再来（别和录屏抢编码器）；
        // 一段最多传 60 个文件，够了就不再编
        var originals: [String: URL] = [:]   // 上传时的名字 → 本机原图（后台不收 .heic 时改传 JPEG 用）
        var encodingOf: [String: String] = [:]   // 上传时的名字 → 怎么编的（meta 里只记真传了的）
        let heic = canEncodeHEIC && !heicRejected
        shots: for i in indices {
            for n in ["\(i).jpg", "\(i).txt", "\(i)-full.jpg"] where all.contains(n) {
                if files.count >= 60 { break shots }
                let u = dir.appendingPathComponent(n)
                guard n.hasSuffix(".jpg") else { files.append((n, u, "text/plain")); continue }
                if await busy() { return .deferred }
                if let copy = reencode(u, heic: heic) {
                    temps.append(copy.url)
                    let name = String(n.dropLast(4)) + "." + copy.ext
                    originals[name] = u
                    encodingOf[name] = copy.encoding
                    files.append((name, copy.url, copy.type))
                } else {
                    files.append((n, u, "image/jpeg"))   // 编不出来（图坏了）：传原图
                    encodingOf[n] = "original"
                }
            }
        }
        // 整理时截图文字留了哪些行、去掉了哪些（ScreenFilter），贴进去之后用户改了什么（CorrectionRecord）：复查规则用。
        // 放在截图后面：一段最多 60 个文件，不能挤掉截图
        for (local, name) in [(".screen-filter.json", "screen-filter.json"), (CorrectionRecord.fileName, CorrectionRecord.uploadName)]
            where all.contains(local) {
            files.append((name, dir.appendingPathComponent(local), "application/json"))
        }
        let sizes = files.map { ((try? fm.attributesOfItem(atPath: $0.url.path)[.size] as? Int) ?? 0) }
        var list = Array(zip(files, sizes).filter { $1 > 0 && $1 <= maxFileBytes }.prefix(60))
        guard !list.isEmpty else { return .skipped }
        guard wanted() else { return .stopped }
        func size(_ u: URL) -> Int { (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0 }
        /// 时间线里的 "removed":"field" 是从 corrections.json 推出来的：它不传（截图多、挤出了 60 个；后台不认得、去掉了）就不带，
        /// 换成不带 field 的副本（大小跟着变，下面问后台时按新的报）
        func dropFieldMarksUnlessRecordSent() {
            guard !list.contains(where: { $0.0.name == CorrectionRecord.uploadName }),
                  let i = list.firstIndex(where: { $0.0.name == "events.jsonl" }), let plain = shownEventsCopy(dir, field: false) else { return }
            temps.append(plain)
            list[i] = (("events.jsonl", plain, "application/x-ndjson"), size(plain))
        }
        dropFieldMarksUnlessRecordSent()

        let fromQueue = session != nil   // 队列里排着的（flush 传进来的）；--contrib-test 直接传的没有队列
        let session = session ?? UUID().uuidString.lowercased()
        let contributor = contributor ?? contributorID
        let consented = (entryTerms ?? terms)?.hasPrefix("consent") == true
        func begin(_ list: [((name: String, url: URL, type: String), Int)]) async throws -> [String: Any] {
            var body: [String: Any] = ["contributor": contributor, "session": session,
                                       "files": list.map { ["name": $0.0.name, "type": $0.0.type, "size": $0.1] }]
            // 自己打开的：带上同意的文案版本（后台没看到它，又不能默认开的地区，回 reason consent）
            if consented, let c = consentRecord { body["consent_version"] = c.version }
            return try await post("api/contrib/start", body, timeout: 15, token: token)
        }
        // 后台还不认得新加的文件（网站还没部署到收它们的那一版）：先把 .heic 截图换成 JPEG 0.6 再试，还不行就去掉新加的那几个文件，
        // 别因为它们整段都传不上
        var answer: [String: Any]?
        var triedJPEG = false, triedNewer = false
        // 刚才核对过还要传之后，这一段可能刚被拿掉（主线程上关掉了分享）：那就不问后台了——不然后台多一段开了头、没人丢的记录
        if fromQueue, !noteSession(dir.path, session) { return .stopped }
        while answer == nil {
            do {
                answer = try await begin(list)
            } catch let e as Backend.Failure where e.status == 400 && e.code == "bad_files" {
                if !triedJPEG, list.contains(where: { $0.0.name.hasSuffix(".heic") }) {
                    triedJPEG = true
                    // 每张 .heic 换成 JPEG 0.6 的副本；JPEG 也编不出来、编出来的太大或是空的：传原图（原图也不行就不传这张）
                    list = list.compactMap { item in
                        guard item.0.name.hasSuffix(".heic") else { return item }
                        guard let orig = originals[item.0.name] else { return nil }
                        let name = String(item.0.name.dropLast(5)) + ".jpg"
                        if let copy = reencode(orig, heic: false) {
                            temps.append(copy.url)
                            let n = size(copy.url)
                            if n > 0, n <= maxFileBytes {
                                encodingOf[name] = copy.encoding
                                return ((name, copy.url, copy.type), n)
                            }
                        }
                        let n = size(orig)
                        guard n > 0, n <= maxFileBytes else { return nil }
                        encodingOf[name] = "original"
                        return ((name, orig, "image/jpeg"), n)
                    }
                } else if !triedNewer, list.contains(where: { newerFiles.contains($0.0.name) }) {
                    triedNewer = true
                    list.removeAll { newerFiles.contains($0.0.name) }
                    dropFieldMarksUnlessRecordSent()
                } else {
                    throw e
                }
            }
        }
        // 换成 JPEG 才收的：这次运行里后台就是不收 .heic（网站还没部署到收它的那一版），之后的直接编 JPEG，不用每段编两遍
        // （又去掉了新加的文件才收的：分不清 .heic 是不是也不收，也按不收算——不然每段都要问三次）
        if triedJPEG { heicRejected = true }
        let start = answer ?? [:]
        guard start["accept"] as? Bool == true, let uploads = start["uploads"] as? [[String: Any]] else {
            let reason = start["reason"] as? String ?? ""
            // 这个编号删过了（在别的 Mac 上点了删除，或者删了账号）：换新编号，队列里这个编号的都不传了
            if reason == "deleted" { forget(contributor) }
            // 后台说这里不能默认开（比如人到了要先问的地方）：这个账号改成先问（开关显示成关着，要传得自己打开），默认开排着的都不传了
            if reason == "consent" { serverDefaultChanged("ask") }
            return .refused(reason)
        }
        // 中途不该传了（关掉、换账号、点删除）：停下就行——让后台丢掉传上去的那部分，由清队列的那一方记进“要丢掉”的单子
        var done: [String] = []
        for (f, _) in list {
            guard wanted(), !Task.isCancelled else { return .stopped }
            guard let u = uploads.first(where: { $0["name"] as? String == f.name }),
                  let s = u["url"] as? String, let url = URL(string: s), let path = u["path"] as? String else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "PUT"
            req.timeoutInterval = 120
            req.setValue(f.type, forHTTPHeaderField: "Content-Type")
            let code: Int
            do {
                if let put { code = try await put(req, f.url) } else {
                    let (_, resp) = try await URLSession.shared.upload(for: req, fromFile: f.url)
                    code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                }
            } catch {
                if Task.isCancelled || !wanted() { return .stopped }   // 正在传的文件被停下了
                throw error
            }
            if (200..<300).contains(code) { done.append(path) }
            // 传得久（慢网、文件多）：临时副本的修改时间刷新一下，别被另一个刚启动的 Say Here 当成“1 小时以前留下的”清掉
            let now = Date()
            for t in temps { try? fm.setAttributes([.modificationDate: now], ofItemAtPath: t.path) }
        }
        guard wanted(), !Task.isCancelled else { return .stopped }
        var meta: [String: Any] = ["version": Telemetry.version, "locale": L.code, "os": ProcessInfo.processInfo.operatingSystemVersionString]
        // 截图是怎么编码的（评测时分得清）：heic-0.5 / jpeg-0.6 / original（没重新编码）；几种都有时用逗号连起来
        let encodings = Set(list.compactMap { encodingOf[$0.0.name] })
        if !encodings.isEmpty { meta["screenshot_encoding"] = encodings.sorted().joined(separator: ",") }
        // 凭什么收的（后台存下来）：自己打开的，带同意的是哪一版文案、什么时候、在哪儿（consent_source：row / settings）；
        // 默认开的，带告知的是哪一版、什么时候、在哪儿看到的（notice_source：row 引导那一行 / new 首页那一行 / upgrade 以前的通知）
        let iso = ISO8601DateFormatter()
        // 告知的字段只在真看过这一版（和凭据 default_on:版本 同一版）时带：更新前就登录着的老用户不用告知，
        // 手上可能还留着测试版里看过的旧一版记录——那不是这一版的告知，不带（审查：不能说用户看过他没看过的那一版）
        if let t = entryTerms ?? terms, t.hasPrefix("default_on") {
            meta["basis"] = "default_on"
            if let n = notice, n.version >= (Int(t.split(separator: ":").last ?? "") ?? noticeVersion) {
                meta["notice_version"] = n.version
                meta["notice_at"] = iso.string(from: Date(timeIntervalSince1970: n.at))
                meta["notice_source"] = n.kind
            }
        } else if let c = consentRecord {
            meta["basis"] = "consent"
            meta["consent_version"] = c.version
            meta["consented_at"] = iso.string(from: Date(timeIntervalSince1970: c.at))
            if let s = c.source { meta["consent_source"] = s }
        }
        markFinishing(dir.path)
        _ = try await post("api/contrib/finish", ["contributor": contributor, "session": session, "files": done, "meta": meta],
                           timeout: 15, token: token)
        return .finished
    }

    /// 第一次问后台（start）之前把 session 存进队列：之后丢掉这一段时，后台那一部分凭它丢
    /// 返回这一段还在不在队列里（不在了：刚被拿掉，别再问后台）。自检直接调
    static func noteSession(_ path: String, _ session: String) -> Bool {
        queue.sync {
            guard let i = pending.firstIndex(where: { $0["dir"] as? String == path }) else { return false }
            if pending[i]["session"] == nil {
                pending[i]["session"] = session
                save()
            }
            return true
        }
    }

    /// 发 finish 之前在队列里记一笔：之后再丢掉这一段时，后台可能已经收完了（回答丢在半路），后台的清理任务不会删它，
    /// 所以它的“要丢掉”不能过期（见 addAborts）
    private static func markFinishing(_ path: String) {
        queue.sync {
            guard let i = pending.firstIndex(where: { $0["dir"] as? String == path }), pending[i]["finishing"] == nil else { return }
            pending[i]["finishing"] = true
            save()
        }
    }

    /// events.jsonl 只留列出来的操作（shown 不是 false），写成临时副本；没有这个文件：nil。
    /// 滚动一律不传（不再录滚动；以前的版本录的、列出来过的也不传）
    /// field：带不带“粘贴之后在输入框里删的”标记（corrections.json 这次不传时不带，见 upload）
    static func shownEventsCopy(_ dir: URL, field: Bool = true) -> URL? {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return nil }
        // 用户删掉的操作：在结果卡片里删的（card）、粘贴之后在输入框里删的（field，只有修改记录里看得出来的那些）。两边都有算 card
        var sources: [(name: String, shots: Set<Int>, times: [String])] = []
        for (name, r) in [("card", removedActions(dir)), ("field", field ? fieldRemovedActions(dir) : (shots: [], times: []))] { sources.append((name, r.shots, r.times)) }
        let kept = text.split(separator: "\n").compactMap { line -> String? in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  obj["shown"] as? Bool != false, obj["kind"] as? String != "scroll" else { return nil }
            // 删掉了这一条：带上 "removed":"card" / "field"（只加这一个字段，别的原样）。没截图的按时间认：同一个时间删了几个就认几个
            var how: String?
            for k in sources.indices where how == nil {
                if let shot = obj["shot"] as? Int {
                    if sources[k].shots.contains(shot) { how = sources[k].name }
                } else if let t = obj["t"] as? Double, let i = sources[k].times.firstIndex(of: SessionWriter.mmss(t)) {
                    how = sources[k].name
                    sources[k].times.remove(at: i)
                }
            }
            guard let how, line.hasPrefix("{") else { return String(line) }
            return "{\"removed\":\"\(how)\"," + line.dropFirst()
        }
        let out = tempDir.appendingPathComponent("sayhere-contrib-\(UUID().uuidString)-events.jsonl")
        guard (try? (kept.joined(separator: "\n") + (kept.isEmpty ? "" : "\n")).write(to: out, atomically: true, encoding: .utf8)) != nil else { return nil }
        return out
    }

    /// 用户在结果卡片里删掉的操作（ResultEditor：第一次改动前原样存成 session.orig.md；原来有、现在的 session.md 里没有的操作行）。
    /// 按截图编号认（行尾括号里的 `…/N.jpg`）；没截图的按括号里的开始时间（mm:ss）认。没改过卡片（没有 session.orig.md）：都是空的。
    /// 重新转写会把 session.orig.md 改名存档（Retranscribe），之后的对比按新的结果来
    static func removedActions(_ dir: URL) -> (shots: Set<Int>, times: [String]) {
        guard let orig = try? String(contentsOf: dir.appendingPathComponent("session.orig.md"), encoding: .utf8),
              let now = try? String(contentsOf: dir.appendingPathComponent("session.md"), encoding: .utf8) else { return ([], []) }
        func actions(_ text: String) -> [String] {
            text.components(separatedBy: "\n").filter { $0.hasPrefix("> ") || $0.hasPrefix("- ") }
        }
        var left = actions(now)
        var shots = Set<Int>(), times: [String] = []
        for line in actions(orig) {
            if let i = left.firstIndex(of: line) { left.remove(at: i); continue }   // 还在（可能换了位置）
            let key = actionKey(line)
            if let n = key.shot { shots.insert(n) } else if let t = key.time { times.append(t) }
        }
        return (shots, times)
    }

    /// 一行操作是哪一个：行尾括号（时间, App, 截图路径）里的截图编号 …/N.jpg，没截图的用开始时间 mm:ss。
    /// 括号按第一个“空格 + ( + 时间”认（后面紧跟“, ”“)”或“-时间”）：App 名、主目录里带括号（Foo (Beta)、/Users/John (Work)/）不会认错，
    /// 说的话里的“(10:30 开会)”也不算操作时间
    static func actionKey(_ line: String) -> (shot: Int?, time: String?) {
        guard let m = line.range(of: #" \(\d{2,}:\d{2}(?=, |\)|-\d{2,}:\d{2})"#, options: .regularExpression) else { return (nil, nil) }
        let time = String(line[m].dropFirst(2))
        let detail = line[m.upperBound...]
        if let p = detail.range(of: #"/\d{1,4}\.jpg"#, options: [.regularExpression, .backwards]),
           let n = Int(detail[p].dropFirst().prefix { $0.isNumber }) {
            return (n, nil)
        }
        return (nil, time)
    }

    /// 粘贴之后在输入框里删掉的操作行（比如在 Claude 的输入框里把“> 指向 …”那行删了）：只从修改记录（.corrections.json，
    /// 见 CorrectionRecord：跟踪结算时那段话改前 before、改后 after）里看，不另外采集。看得到的只有：
    /// - 自动粘贴进能跟踪的输入框（终端、密码框、读不到内容的、两万字以上的不跟踪），学词或“帮助改进”开着；
    /// - 第一句话和最后一句话之间的操作行——记录只记贴进去的那几句话那一段，第一句话上面的操作（操作写在它那段话上面，
    ///   所以第一个操作总在外面）、最后一句话后面的操作都不在里面；
    /// - 跟踪结束（发出去 / 清空、焦点离开、开始下一次录制、3 分钟到了）之前删的；之后再删的不知道；
    /// - 记录确定是改完了的（confirmed）、没被截断（4000 字）、改后不是空的（整段清空多半是发出去了，不算删）。
    /// 改后的文字里还找得到这一行的截图编号 / 时间（行被改了、没删）：不算。
    /// 局限（不改逻辑，用的时候要知道）：只看那一段改前改后，所以把操作行挪到第一句话上面 / 最后一句话后面、
    /// 或者只删了行尾的括号（时间、App、截图路径）而留着说明，也会被当成删了、标成 field
    static func fieldRemovedActions(_ dir: URL) -> (shots: Set<Int>, times: [String]) {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(CorrectionRecord.fileName)),
              let rec = try? JSONSerialization.jsonObject(with: data) as? [String: Any], rec["confirmed"] as? Bool == true,
              let before = rec["before"] as? String, let after = rec["after"] as? String,
              before.count <= CorrectionRecord.maxChars, after.count <= CorrectionRecord.maxChars,
              !after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ([], []) }
        func keys(_ text: String) -> [(shot: Int?, time: String?)] {
            text.components(separatedBy: "\n").map(actionKey).filter { $0.shot != nil || $0.time != nil }
        }
        var left = keys(after)
        var shots = Set<Int>(), times: [String] = []
        for k in keys(before) {
            if let i = left.firstIndex(where: { $0.shot == k.shot && $0.time == k.time }) { left.remove(at: i); continue }
            if let n = k.shot { shots.insert(n) } else if let t = k.time { times.append(t) }
        }
        return (shots, times)
    }

    /// 自检（--contrib-removed-check）：结果卡片里删掉的操作，上传的时间线里带 removed，别的不带、原样
    static func removedSelfCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ pass: Bool, _ got: Any) { print(pass ? "✓" : "✗", name, "→", got); if !pass { ok = false } }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("sayhere-removed-check-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let p = dir.path
        let events = [
            #"{"id":1,"kind":"point","shot":1,"shown":true,"t":1.2,"x":10,"y":20}"#,
            #"{"id":2,"kind":"click","shot":2,"shown":true,"t":3.5,"x":11,"y":21}"#,
            #"{"id":3,"kind":"click","shown":true,"t":5.1,"x":12,"y":22}"#,
            #"{"id":4,"kind":"drag","shot":3,"shown":true,"t":7,"x":13,"y":23}"#,
            #"{"id":5,"kind":"click","shown":false,"t":8,"x":14,"y":24}"#,
        ]
        let orig = """
        > 指向 按钮「Invalid email (beta)」 (00:01, Safari, `\(p)/1.jpg`)

        > 点击 (00:04, Safari, `\(p)/2.jpg`)

        这里改一下

        > 点击 (00:05, Safari)

        > 划选 "abc" (00:07-00:08, Safari, `\(p)/3.jpg`)

        把这段发给 Agent

        """
        let write = { (name: String, text: String) in try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        write("events.jsonl", events.joined(separator: "\n") + "\n")
        write("session.md", orig)
        func uploaded() -> [[String: Any]] {
            guard let u = shownEventsCopy(dir), let t = try? String(contentsOf: u, encoding: .utf8) else { return [] }
            try? fm.removeItem(at: u)
            return t.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func removedIDs(_ how: String = "card") -> [Int] { uploaded().filter { $0["removed"] as? String == how }.compactMap { $0["id"] as? Int } }
        check("没改过卡片：一条都不带 removed，被筛掉的不传", removedIDs().isEmpty && uploaded().count == 4, uploaded().count)
        // 删掉“指向”（有截图）和没截图的点击，拖动换了“划选”的位置
        write("session.orig.md", orig)
        let lines = orig.components(separatedBy: "\n\n")
        write("session.md", [lines[4], lines[1], lines[2], lines[5]].joined(separator: "\n\n"))
        check("删掉指向（有截图）和没截图的点击：这两条带 removed，换位置的不算", removedIDs() == [1, 3], removedIDs())
        let copy = shownEventsCopy(dir)
        let line = copy.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.split(separator: "\n").first.map(String.init) ?? ""
        if let copy { try? fm.removeItem(at: copy) }
        check("带 removed 的那一行别的字段原样", line == #"{"removed":"card","id":1,"kind":"point","shot":1,"shown":true,"t":1.2,"x":10,"y":20}"#, line)
        write("session.md", orig)
        check("删了又放回去（撤销）：都不带", removedIDs().isEmpty, removedIDs())
        try? fm.removeItem(at: dir.appendingPathComponent("session.orig.md"))

        // 粘贴之后在输入框里删的：修改记录（.corrections.json）里那段话改前、改后（第一句话到最后一句话）
        let field = """
        这里改一下

        > 点击 (00:05, Safari)

        > 划选 "abc" (00:07-00:08, Safari, `\(p)/3.jpg`)

        把这段发给 Agent
        """
        func record(after: String, confirmed: Bool = true) {
            let obj: [String: Any] = ["version": 1, "confirmed": confirmed, "before": field, "after": after, "changes": [[String: Any]]()]
            CorrectionRecord.write(obj, to: dir)
        }
        let parts = field.components(separatedBy: "\n\n")
        record(after: [parts[0], parts[2], parts[3]].joined(separator: "\n\n"))
        check("输入框里删掉没截图的点击：带 removed field", removedIDs("field") == [3] && removedIDs().isEmpty, removedIDs("field"))
        record(after: [parts[0], parts[3]].joined(separator: "\n\n"))
        check("两行都删：都带 field", removedIDs("field") == [3, 4], removedIDs("field"))
        record(after: [parts[0], "> 划选 abc 改了说明 (00:07-00:08, Safari, `\(p)/3.jpg`)", parts[3]].joined(separator: "\n\n"))
        check("改了一行的说明、截图还在：只算删掉的那行", removedIDs("field") == [3], removedIDs("field"))
        record(after: [parts[0], parts[3]].joined(separator: "\n\n"), confirmed: false)
        check("记录没法确定改完了（confirmed false）：不标", removedIDs("field").isEmpty, removedIDs("field"))
        record(after: "")
        check("整段清空（多半是发出去了）：不标", removedIDs("field").isEmpty, removedIDs("field"))
        record(after: [parts[0], parts[3]].joined(separator: "\n\n"))
        write("session.orig.md", orig)
        write("session.md", [lines[0], lines[1], lines[2], lines[5]].joined(separator: "\n\n"))
        check("卡片里删了、输入框里也删了：算 card，输入框里另删的算 field",
              removedIDs() == [3, 4] && removedIDs("field").isEmpty, "card \(removedIDs()) field \(removedIDs("field"))")
        write("session.md", orig)
        check("第一句话上面的“指向”在修改记录之外：输入框里删了也看不出，不标", !removedIDs("field").contains(1), removedIDs("field"))
        // 真的修改记录（CorrectionRecord.make，和跟踪结算时一样）：贴进输入框的就是 session.md，用户在里面删了“> 点击 (00:05…)”那行
        let pasted = orig.trimmingCharacters(in: .whitespacesAndNewlines)
        let edited = pasted.replacingOccurrences(of: "> 点击 (00:05, Safari)\n\n", with: "")
        let made = CorrectionRecord.make(baseline: "前面自己写的字\n" + pasted, final: "前面自己写的字\n" + edited,
                                         speech: CorrectionRules.speechLines(session: orig),
                                         info: .init(dir: dir, pastedAt: Date(), settledBy: "cleared"), confirmed: true,
                                         terms: [], decide: { _ in "ignored" })
        CorrectionRecord.write(made, to: dir)
        check("跟踪结算时写的修改记录里看得出来：删掉的那行带 field", made != nil && removedIDs("field") == [3], removedIDs("field"))
        let editedFirst = pasted.replacingOccurrences(of: "> 指向 按钮「Invalid email (beta)」 (00:01, Safari, `\(p)/1.jpg`)\n\n", with: "")
        CorrectionRecord.write(CorrectionRecord.make(baseline: pasted, final: editedFirst, speech: CorrectionRules.speechLines(session: orig),
                                                     info: .init(dir: dir, pastedAt: Date(), settledBy: "cleared"), confirmed: true,
                                                     terms: [], decide: { _ in "ignored" }), to: dir)
        check("删的是第一句话上面的“指向”：修改记录里没有（记录只记那几句话那一段），不标", removedIDs("field").isEmpty, removedIDs("field"))
        // 认是哪一个操作：第一个“空格 + ( + 时间”的括号；App 名、主目录里带括号不认错；说的话里的“(10:30 开会)”不算
        let keyCases: [(String, Int?, String?)] = [
            ("> 点击 按钮「OK」 (00:05, Foo (Beta), `/Users/John (Work)/.sayhere/r/2.jpg`)", 2, nil),
            ("> 点击 (00:05, Foo (Beta))", nil, "00:05"),
            ("> 划选 \"a (b)\" (00:07-00:08, Safari)", nil, "00:07"),
            ("> 指向 按钮「Invalid email (beta)」 (00:01, Safari, `/tmp/x/1.jpg`)", 1, nil),
            ("我们 (10:30 开会) 再说", nil, nil),
        ]
        for (line, shot, time) in keyCases {
            let k = actionKey(line)
            check("认操作行：\(line)", k.shot == shot && k.time == time, "\(k)")
        }
        return ok
    }

    /// 这个编号后台删过了：不再用它（当前用的是它就换新的），队列里它的都拿掉（整个编号都没了，不用一段段丢）
    private static func forget(_ contributor: String) {
        if settings.string(forKey: "contributorID") == contributor { settings.removeObject(forKey: "contributorID") }
        dropQueued(abort: false, flying: false) { $0["contributor"] as? String == contributor }
    }

    /// 发给后台：带登录令牌（显式给的；后台记下账号，删除账号时一起删）、不带设备号。
    /// anonymous：什么令牌都不带（Backend 在没给令牌时会自己去读现在的，所以要明说）
    private static func post(_ path: String, _ body: [String: Any], timeout: Double, token: String?, anonymous: Bool = false) async throws -> [String: Any] {
        if let call { return try await call(path, body, anonymous ? nil : token) }
        return try await Backend.request(path, body: body, timeout: timeout, token: token, anonymous: anonymous, device: false)
    }

    // MARK: 截图重新编码

    static let heicQuality = 0.5
    static let jpegQuality = 0.6
    /// 测试用：当成这台 Mac 编不了 HEIC
    nonisolated(unsafe) static var heicOverride: Bool?
    /// 这次运行里后台说过不收 .heic（换成 JPEG 才收）：之后的截图直接编 JPEG
    nonisolated(unsafe) static var heicRejected = false
    /// 这台 Mac 能不能编 HEIC（ImageIO 说了算；WebP 只能读不能写，所以不用它）
    static var canEncodeHEIC: Bool {
        heicOverride ?? ((CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.heic") == true)
    }

    /// 把一张截图重新编码成临时副本：heic 为真时先试 HEIC 0.5，不行（编码失败）再 JPEG 0.6。原图不动
    /// 从原图拷过去：DPI（Retina 截图是 144，不拷的话副本读出来是 72；像素不变）。自检核对用
    static func dpi(_ url: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        return (p[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue
    }
    static func reencode(_ url: URL, heic: Bool) -> (url: URL, ext: String, type: String, encoding: String)? {
        // 每张在自己的 autoreleasepool 里编：解码出来的整屏图（5K 约 59 MB）编完就放掉，不等整段的截图都编完
        autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            var options: [CFString: Any] = [:]
            if let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                for k in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] { if let v = p[k] { options[k] = v } }
            }
            let tries: [(uti: String, ext: String, type: String, q: Double, label: String)] =
                (heic ? [("public.heic", "heic", "image/heic", heicQuality, "heic")] : []) + [("public.jpeg", "jpg", "image/jpeg", jpegQuality, "jpeg")]
            for t in tries {
                let out = tempDir.appendingPathComponent("sayhere-contrib-\(UUID().uuidString).\(t.ext)")
                guard let dest = CGImageDestinationCreateWithURL(out as CFURL, t.uti as CFString, 1, nil) else { continue }
                options[kCGImageDestinationLossyCompressionQuality] = t.q
                CGImageDestinationAddImage(dest, img, options as CFDictionary)
                if CGImageDestinationFinalize(dest) { return (out, t.ext, t.type, "\(t.label)-\(t.q)") }
                try? FileManager.default.removeItem(at: out)
            }
            return nil
        }
    }

    /// 后台不一定认得的文件（App 比后台先加上的）：后台说文件名不对时去掉它们重试
    private static let newerFiles: Set<String> = ["screen-filter.json", CorrectionRecord.uploadName]

    /// 录屏里的声音原样拷出来（不重新编码：录的时候就是 AAC 96 kbps 单声道，拷出来约 105 kbps）。
    /// 原样拷只能存成 MP4 容器（只有一条 AAC 音轨，和 m4a 是同一种格式，文件头写的是 mp42），名字仍叫 audio.m4a；
    /// 拷不出来（不常见的录制）再重新编码成 AAC 的 m4a（约 250 kbps）
    static func extractAudio(from video: URL) async -> URL? {
        let asset = AVURLAsset(url: video)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), let track = tracks.first else { return nil }
        let audioOnly = AVMutableComposition()
        if let range = try? await track.load(.timeRange),
           let t = audioOnly.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
           (try? t.insertTimeRange(range, of: track, at: range.start)) != nil,
           let out = await export(audioOnly, preset: AVAssetExportPresetPassthrough, as: .mp4) {
            return out
        }
        return await export(asset, preset: AVAssetExportPresetAppleM4A, as: .m4a)
    }

    private static func export(_ asset: AVAsset, preset: String, as type: AVFileType) async -> URL? {
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { return nil }
        let out = tempDir.appendingPathComponent("sayhere-contrib-\(UUID().uuidString).m4a")
        // export(to:as:) 是 macOS 15 才有的；App 支持 macOS 14，14 上用老接口（Xcode 16.2 的 SDK 会直接报错，新 SDK 不一定拦）
        if #available(macOS 15, *) {
            do {
                try await export.export(to: out, as: type)
                return out
            } catch {
                try? FileManager.default.removeItem(at: out)
                return nil
            }
        }
        export.outputURL = out
        export.outputFileType = type
        await export.export()
        if export.status == .completed { return out }
        try? FileManager.default.removeItem(at: out)
        return nil
    }

    // MARK: 删除

    private static let deletingKey = "contributeDeleting"
    /// 这个账号点了删除、还没删完的编号（断网、限流、一次没删完）：这些编号排着的不传、正在传的停下；这个账号下次点“删除”接着删
    static var deleting: [String] { deletingIDs(for: account) }
    private static func deletingIDs(for who: String) -> [String] { (settings.dictionary(forKey: deletingKey)?[who] as? [String]) ?? [] }
    private static func setDeleting(_ ids: [String], for who: String) {
        var all = settings.dictionary(forKey: deletingKey) ?? [:]
        all[who] = ids.isEmpty ? nil : ids
        settings.set(all, forKey: deletingKey)
    }
    /// 所有账号在删的编号（哪个都不再用来传）
    private static var allDeleting: Set<String> {
        Set((settings.dictionary(forKey: deletingKey) ?? [:]).values.flatMap { $0 as? [String] ?? [] })
    }
    /// 点一次“删除”最多调几次后台（每次后台最多删 45 秒，隔 1 秒接着调）。在后台的限额里（contrib-delete：
    /// 每个编号每小时 30 次、每个 IP 120 次），一个小时里还能再点一次接着删
    nonisolated(unsafe) static var maxDeleteCalls = 20

    enum DeleteError: Error { case signedOut }

    enum DeleteResult: Equatable {
        /// 删完了。everywhere：账号在别处分享的也删了（false：令牌后台没认出来，只删了这台 Mac 的编号）
        case done(deleted: Int, everywhere: Bool)
        /// 还没删完（这次调的次数用完了、后台限流、中途换了账号）：编号记着，过一会儿再点接着删
        case unfinished(deleted: Int)
    }

    /// 删除分享过的录制。用点的那一刻的账号和令牌（拿不到令牌、没登录：不删，DeleteError.signedOut）：
    /// 先把这个账号没删完的编号和现在的编号记成“在删”——它们排着的不传、正在传的停下，换一个新编号；
    /// 再一个个删：后台回 done: false 就用同一个编号接着删，5xx（502：后台查账号出错）隔几秒再试两次；中途换了账号就停。
    /// 带着令牌，后台还会删这个账号以前用别的编号分享的（别的 Mac、重装之前）。progress：到目前删了多少段。
    /// 断网、后台一直出错：抛错，没删完的编号记着（下次点接着删）。
    /// accountWide: false（删除账户之前调，Account.deleteAccount）：请求不带令牌，后台只删这台 Mac 这几个编号的，很快；
    /// 账户在别处分享的由后台删账户时删。结果里 everywhere 是 false
    static func deleteShared(accountWide: Bool = true, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> DeleteResult {
        let tok = token()
        guard signedIn, tok.ok else { throw DeleteError.signedOut }
        let who = account
        var ids = deletingIDs(for: who)
        if let now = settings.string(forKey: "contributorID") {
            if !ids.contains(now) { ids.append(now) }
            settings.removeObject(forKey: "contributorID")
        }
        // 这台 Mac 上这个账号还没用过编号（也没有没删完的）：拿一个一次性的编号带着令牌去删，账号在别处分享的照样删
        // （不带令牌时这样一次请求什么都删不到：没有编号就没有要删的）
        if ids.isEmpty {
            guard accountWide else { return .done(deleted: 0, everywhere: false) }
            ids = [newID()]
        }
        setDeleting(ids, for: who)
        dropQueued(abort: false) { ids.contains($0["contributor"] as? String ?? "") }   // 整个编号在删，不用一段段丢
        stopUploads { ids.contains($0) }

        var deleted = 0, calls = 0, everywhere = true
        for id in ids {
            var finished = false
            while calls < maxDeleteCalls {
                if calls > 0, deleteSpacing > 0 { try await Task.sleep(nanoseconds: UInt64(deleteSpacing * 1_000_000_000)) }
                guard account == who else { return .unfinished(deleted: deleted) }   // 中途换了账号：停，这个账号下次接着删
                calls += 1
                var answer: [String: Any]?
                var attempt = 0
                while answer == nil {
                    do {
                        // 后台一次最多删 45 秒（接口 60 秒超时）；带点的那一刻的令牌，不在半路重读
                        answer = try await post("api/contrib/delete", ["contributor": id], timeout: 70, token: accountWide ? tok.token : nil, anonymous: !accountWide)
                    } catch let e as Backend.Failure where e.status == 429 {
                        return .unfinished(deleted: deleted)   // 限流：过一会儿再点
                    } catch let e as Backend.Failure where (500..<600).contains(e.status) && attempt < 2 {
                        attempt += 1
                        try await Task.sleep(nanoseconds: UInt64(deleteRetryDelay * Double(attempt) * 1_000_000_000))
                        guard account == who else { return .unfinished(deleted: deleted) }   // 等的时候换了账号：不用旧令牌再试
                    }
                }
                let r = answer ?? [:]
                deleted += r["deleted"] as? Int ?? 0
                if r["account"] as? Bool == false { everywhere = false }   // 令牌后台没认出来：只删了这个编号的
                progress(deleted)
                if r["done"] as? Bool != false { finished = true; break }   // 老后台不回 done：一次就删完了
            }
            guard finished else { return .unfinished(deleted: deleted) }
            setDeleting(deletingIDs(for: who).filter { $0 != id }, for: who)
        }
        return .done(deleted: deleted, everywhere: everywhere)
    }

    private static func save() {
        if let data = try? JSONSerialization.data(withJSONObject: pending) { try? data.write(to: queueURL, options: .atomic) }
    }

    /// 读队列。以前的版本排的（没记账号、编号、凭据的）：不要（那时的同意不算数）；凭据和现在对不上的，传之前拿掉（flush）
    private static func load() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: queueURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.filter { $0["contributor"] is String && $0["account"] is String && $0["terms"] is String }
    }
}
