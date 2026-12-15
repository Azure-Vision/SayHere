import AppKit
import CryptoKit
import Security

/// 账户登录（Google / 邮箱）和套餐（试用、Pro、Free）。登录是必须的（新手引导第 2 步，不能跳过）；没登录不能录制。
/// 登录在 say.here 的网页上完成（默认浏览器：Chrome 里已经登着 Google 的，选一下账号就行），用 PKCE 把结果安全地交回 App。
/// 接口约定（后台的代码不在这个仓库里）：
/// 1. App 生成 verifier（32 字节随机数）、challenge = base64url(SHA256(verifier))、state，
///    打开 say.here/<界面语言>/login/?challenge=…&state=…（英文不带语言前缀）
/// 2. 网页登录完跳回 sayhere://auth?code=…&state=…（Info.plist 里注册了 sayhere 这个 URL scheme，AppDelegate 收到后交给 handle）。
///    测试版（./build.sh test）注册的是 sayhere-test，登录页多带 app=test，网页就跳回 sayhere-test://（见 callbackScheme）
/// 3. 核对 state，POST /api/auth/exchange {code, verifier} 换到令牌 sh_…，存钥匙串（只在本机）
/// 令牌不用刷新：退出登录或 180 天没用才失效。启动时、之后每天最多一次、打开账户页 / 升级页时 GET /api/auth/me 核对，
/// 只有 401 signed_out 才算已退出；断网、5xx、限流都不动令牌。
///
/// 套餐：/me 和 /exchange 的返回里带 plan（后台没开收费时没有，那时一切照旧）。云端转写和整理只给 trial、pro；
/// 后台拦下时（/api/stt-token、/api/polish）：
/// - 401 sign_in_required：令牌无效，删掉，回到登录
/// - 402 plan_required：Free。改用本机转写（模型没下载就下载，带进度）、不整理，提示升级一次；
///   本次启动内不再试云端，等 /me 显示套餐变了（付了款、拿到推荐的免费月份）再用
/// - 426 update_required：版本太旧，提示更新（Updater）
/// 付款、管理订阅都在浏览器里（Stripe 的结账页、客户中心）；付完跳回 sayhere://account，或者 App 回到前台时，刷新套餐。
@MainActor
final class Account: ObservableObject {
    static let shared = Account()

    struct User: Codable, Equatable {
        var id: String
        var email: String?
        var name: String?
        var avatarURL: String?
        var provider: String?   // google / email
        var isAdmin: Bool?      // 服务端 /me、/exchange 的 is_admin：只有管理员名单里的账户为 true；缺省 / 旧服务端 = 不是
        enum CodingKeys: String, CodingKey { case id, email, name, provider, avatarURL = "avatar_url", isAdmin = "is_admin" }
    }

    /// 套餐，后台算好的（/api/auth/me 的 plan）
    struct Plan: Codable, Equatable {
        var name: String            // trial / pro / free
        var cloud: Bool             // 能不能用云端转写和整理
        var trialEndsAt: Date?
        var proUntil: Date?         // 订阅本期结束或推荐奖励到期，取较晚的
        var renews: Bool?           // 订阅会不会自动续；没订阅为 nil
        var interval: String?       // month / year
        var discount: String?       // student / educator：学校邮箱认证过、还在一年有效期内（结账自动用学生 5 折 / 教师 6 折）
        var edu: Edu?               // 学校邮箱认证：认证过就有（过期了也还在，这时 discount 是 nil）
        var paymentFailed = false   // 续费扣款失败：请用户去客户中心换卡
        var referral: Referral?
        /// 试用是 14 天或 5,000 字 Pro，先到为准：已用的字数、上限；试用为什么结束了（words 用满字数 / time 到了 14 天）
        var trialWordsUsed: Int?
        var trialWordsLimit: Int?
        var trialEnded: String?
        /// 单次录音最长几秒（后台下发，可以做 A/B：免费版 2 / 3 / 5 分钟哪个好）。没下发时用默认值（RecordingLimit）
        var freeRecordingSeconds: Int?
        var proRecordingSeconds: Int?

        /// 学校邮箱认证：哪个邮箱、认证有效到哪天；
        /// priceUntil：订阅上的学生 / 教师价到哪天（优惠只给 12 个月，到期前再认证从当天续 12 个月），没订阅上优惠价时为 nil
        struct Edu: Codable, Equatable {
            var email: String
            var until: Date?
            var priceUntil: Date?
            enum CodingKeys: String, CodingKey { case email, until, priceUntil = "price_until" }
            init(email: String, until: Date?, priceUntil: Date? = nil) { self.email = email; self.until = until; self.priceUntil = priceUntil }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: CodingKeys.self)
                email = try c.decode(String.self, forKey: .email)
                until = (try? c.decodeIfPresent(String.self, forKey: .until)).flatMap { Account.date($0) }
                priceUntil = (try? c.decodeIfPresent(String.self, forKey: .priceUntil)).flatMap { Account.date($0) }
            }
            func encode(to e: Encoder) throws {
                var c = e.container(keyedBy: CodingKeys.self)
                try c.encode(email, forKey: .email)
                try c.encodeIfPresent(until.map(Account.iso), forKey: .until)
                try c.encodeIfPresent(priceUntil.map(Account.iso), forKey: .priceUntil)
            }
        }

        /// 邀请（2026-11-23 起）：朋友用满 2,000 字或开始付费，双方各得 $15 账单抵扣（约 1 个月 Pro），不再送 Pro 时长、没有 30 天试用
        struct Referral: Codable, Equatable {
            var code: String
            var link: String
            /// 还能填朋友的推荐码（没有推荐人、建账户不到 7 天、没付过费）。老后台没有这个字段
            var canClaim: Bool?
            /// 每邀请成功一人，双方各得多少（美分）
            var rewardCents = 1500
            /// 邀请成功的人数（朋友已用满 2,000 字或开始付费）
            var friends = 0
            /// 累计得到的抵扣（当推荐人和当被邀请的朋友都算）、还没抵掉的（从下一张账单扣）
            var creditCents = 0
            var creditLeftCents = 0
            enum CodingKeys: String, CodingKey {
                case code, link, friends, canClaim = "can_claim", rewardCents = "reward_cents"
                case creditCents = "credit_cents", creditLeftCents = "credit_left_cents"
            }
            init(code: String, link: String, canClaim: Bool? = nil, friends: Int = 0, creditCents: Int = 0, creditLeftCents: Int = 0) {
                self.code = code; self.link = link; self.canClaim = canClaim
                self.friends = friends; self.creditCents = creditCents; self.creditLeftCents = creditLeftCents
            }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: CodingKeys.self)
                code = try c.decode(String.self, forKey: .code)
                link = try c.decode(String.self, forKey: .link)
                canClaim = try? c.decodeIfPresent(Bool.self, forKey: .canClaim)
                rewardCents = (try? c.decodeIfPresent(Int.self, forKey: .rewardCents)) ?? 1500
                friends = (try? c.decodeIfPresent(Int.self, forKey: .friends)) ?? 0
                creditCents = (try? c.decodeIfPresent(Int.self, forKey: .creditCents)) ?? 0
                creditLeftCents = (try? c.decodeIfPresent(Int.self, forKey: .creditLeftCents)) ?? 0
            }
        }

        enum CodingKeys: String, CodingKey {
            case name, cloud, renews, interval, discount, edu, referral
            case trialEndsAt = "trial_ends_at", proUntil = "pro_until", paymentFailed = "payment_failed"
            case trialWordsUsed = "trial_words_used", trialWordsLimit = "trial_words_limit", trialEnded = "trial_ended"
            case freeRecordingSeconds = "free_recording_seconds", proRecordingSeconds = "pro_recording_seconds"
        }

        init(name: String, cloud: Bool, trialEndsAt: Date? = nil, proUntil: Date? = nil, renews: Bool? = nil, interval: String? = nil,
             discount: String? = nil, edu: Edu? = nil, paymentFailed: Bool = false, referral: Referral? = nil,
             trialWordsUsed: Int? = nil, trialWordsLimit: Int? = nil, trialEnded: String? = nil) {
            self.name = name; self.cloud = cloud; self.trialEndsAt = trialEndsAt; self.proUntil = proUntil; self.renews = renews
            self.interval = interval; self.discount = discount; self.edu = edu; self.paymentFailed = paymentFailed; self.referral = referral
            self.trialWordsUsed = trialWordsUsed; self.trialWordsLimit = trialWordsLimit; self.trialEnded = trialEnded
        }

        /// 字段缺了也能读（后台以后加减字段时 App 不至于整个套餐都读不出来）
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            cloud = try c.decodeIfPresent(Bool.self, forKey: .cloud) ?? (name != "free")
            trialEndsAt = (try? c.decodeIfPresent(String.self, forKey: .trialEndsAt)).flatMap { Account.date($0) }
            proUntil = (try? c.decodeIfPresent(String.self, forKey: .proUntil)).flatMap { Account.date($0) }
            renews = try? c.decodeIfPresent(Bool.self, forKey: .renews)
            interval = try? c.decodeIfPresent(String.self, forKey: .interval)
            discount = try? c.decodeIfPresent(String.self, forKey: .discount)
            edu = try? c.decodeIfPresent(Edu.self, forKey: .edu)
            paymentFailed = (try? c.decodeIfPresent(Bool.self, forKey: .paymentFailed)) ?? false
            referral = try? c.decodeIfPresent(Referral.self, forKey: .referral)
            trialWordsUsed = try? c.decodeIfPresent(Int.self, forKey: .trialWordsUsed)
            trialWordsLimit = try? c.decodeIfPresent(Int.self, forKey: .trialWordsLimit)
            trialEnded = try? c.decodeIfPresent(String.self, forKey: .trialEnded)
            freeRecordingSeconds = try? c.decodeIfPresent(Int.self, forKey: .freeRecordingSeconds)
            proRecordingSeconds = try? c.decodeIfPresent(Int.self, forKey: .proRecordingSeconds)
        }

        func encode(to e: Encoder) throws {
            var c = e.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            try c.encode(cloud, forKey: .cloud)
            try c.encodeIfPresent(trialEndsAt.map(Account.iso), forKey: .trialEndsAt)
            try c.encodeIfPresent(proUntil.map(Account.iso), forKey: .proUntil)
            try c.encodeIfPresent(renews, forKey: .renews)
            try c.encodeIfPresent(interval, forKey: .interval)
            try c.encodeIfPresent(discount, forKey: .discount)
            try c.encodeIfPresent(edu, forKey: .edu)
            try c.encode(paymentFailed, forKey: .paymentFailed)
            try c.encodeIfPresent(referral, forKey: .referral)
            try c.encodeIfPresent(trialWordsUsed, forKey: .trialWordsUsed)
            try c.encodeIfPresent(trialWordsLimit, forKey: .trialWordsLimit)
            try c.encodeIfPresent(trialEnded, forKey: .trialEnded)
            try c.encodeIfPresent(freeRecordingSeconds, forKey: .freeRecordingSeconds)
            try c.encodeIfPresent(proRecordingSeconds, forKey: .proRecordingSeconds)
        }

        var isTrial: Bool { name == "trial" }
        /// 免费版 / Pro（试用也算 Pro）单次最长几秒：后台下发的，没有就用默认的 3 分钟 / 60 分钟
        var freeLimitSeconds: Int { freeRecordingSeconds ?? RecordingLimit.defaultFreeSeconds }
        var proLimitSeconds: Int { proRecordingSeconds ?? RecordingLimit.defaultProSeconds }
        /// 现在这个套餐单次最长几秒
        var recordingLimitSeconds: Int { isFree ? freeLimitSeconds : proLimitSeconds }
        /// 学生 / 教师优惠还在有效期内（结账自动打折）
        var eduDiscount: Bool { discount == "student" || discount == "educator" }
        /// 认证过、但已经过了一年：提示重新认证
        var eduExpired: Bool { edu != nil && !eduDiscount }
        /// 订阅上还是学生 / 教师价（price_until 还没到）
        func eduPriceActive(now: Date = Date()) -> Bool { (edu?.priceUntil).map { $0 > now } ?? false }
        /// 订阅上的学生 / 教师价已经结束（price_until 过了），现在按原价续费
        func eduPriceEnded(now: Date = Date()) -> Bool { (edu?.priceUntil).map { $0 <= now } ?? false }
        var isPro: Bool { name == "pro" }
        var isFree: Bool { name == "free" }
        /// 有 Stripe 订阅（客户中心能用：换月付年付、取消、换卡、发票）
        var subscribed: Bool { renews != nil || interval != nil || paymentFailed }

        /// 试用还剩几天：不足一天算一天，过了是 0
        func trialDaysLeft(now: Date = Date()) -> Int {
            guard let end = trialEndsAt, end > now else { return 0 }
            return Int((end.timeIntervalSince(now) / 86_400).rounded(.up))
        }

        /// 试用还剩多少字（后台给了字数上限时）
        var trialWordsLeft: Int? {
            guard let limit = trialWordsLimit, limit > 0 else { return nil }
            return max(0, limit - (trialWordsUsed ?? 0))
        }

        /// 试用快到头了：字数用了八成，或者只剩两天
        func nearTrialEnd(now: Date = Date()) -> Bool {
            guard isTrial else { return false }
            if let limit = trialWordsLimit, limit > 0, Double(trialWordsUsed ?? 0) >= 0.8 * Double(limit) { return true }
            return trialEndsAt != nil && trialDaysLeft(now: now) <= 2
        }

        /// 试用是因为用满字数结束的（不是到了 14 天）
        var trialEndedByWords: Bool { trialEnded == "words" }
    }

    /// 启动时先按本机存的账户信息算（不在主线程读钥匙串），start() 里再到后台读令牌核对（见 loadToken）
    @Published private(set) var signedIn = UserDefaults.standard.data(forKey: Account.userKey) != nil { didSet { updateGate() } }
    /// 当前账户是不是管理员（服务端 /me、/exchange 的 is_admin 说了算）。只在收到服务端响应时更新，**不持久化**：
    /// 每次启动默认 false，直到 /me 回来，fail-closed。解锁套餐模拟（见 Features.planSimulator）。didSet 把值镜像给非隔离的 Features
    @Published private(set) var isAdmin = false { didSet { Features.adminUnlocked = isAdmin } }
    /// 钥匙串这次读不出来（锁着、访问规则对不上）：先照“已登录”算，过一会儿或屏幕解锁后再读
    @Published private(set) var tokenReadFailed = false
    /// 登录服务连不上（登录接口还没上线返回 404、没联网、5xx）：没登录也不拦录音，照常试云端（后台没开登录时转写不用登录），
    /// 提示稍后登录；每分钟、App 被激活、按录音键时重新探测，好了就恢复（见 probeSignInService）
    @Published private(set) var signInServiceDown = false {
        didSet {
            guard signInServiceDown != oldValue else { return }
            updateGate()
            probeTimer?.invalidate(); probeTimer = nil
            if signInServiceDown {
                probeTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                    MainActor.assumeIsolated { Account.shared.reprobeSignInIfDown() }
                }
            }
        }
    }
    private var probeTimer: Timer?
    private var lastProbe = Date.distantPast
    /// 正在探测登录服务（登录页上“重试”旁边转圈）
    @Published private(set) var probingSignIn = false
    @Published private(set) var user: User?
    @Published fileprivate(set) var plan: Plan? { didSet { updateGate() } }
    /// 已经打开了登录网页，等着跳回来
    @Published private(set) var waiting = false
    /// 正在换令牌
    @Published private(set) var exchanging = false
    /// 正在删除账户（等后台回复）：这期间账户页的“退出登录”不能点
    @Published private(set) var deletingAccount = false
    /// 上一次删除账户没删成（账户还在，可以再试）。放在这里而不是账户页自己的状态里：删除要几分钟，
    /// 这期间离开那一页再回来，页面自己记的话就丢了，转圈停了却什么都不说
    @Published private(set) var deleteFailed = false
    /// 正在删的是哪个登录（那一刻的令牌）。这台 Mac 中途被退出、换了人登录时，“正在删”的状态不能压在后来的人身上
    private var deletingToken: String?
    @Published private(set) var error: String?
    /// 402 之后、/me 又说能用云端时，等多久再回云端（转写接口那边的套餐缓存约 60 秒）。plan-test 里改短
    nonisolated(unsafe) static var denialHoldSeconds: Double = 90
    private var deniedAt: Date?
    /// 后台拒绝了云端（402 plan_required）：先改用本机，向 /me 核对后再决定（见 rejected、applyPlan）
    @Published fileprivate(set) var cloudDenied = false { didSet { updateGate() } }
    private var deniedPlan: Plan?
    /// 426 update_required：这个版本太旧，后台不再给云端
    @Published fileprivate(set) var updateRequired = false { didSet { updateGate() } }
    /// 正在开结账页（month / year）或客户中心（portal）
    @Published private(set) var billingBusy: String?
    @Published var billingError: String?
    /// 刚付完款、正在等后台确认（webhook 可能晚几秒到）
    @Published private(set) var confirmingPayment = false
    /// 套餐模拟中（只在测试版里）：界面按模拟的套餐走，后台的真实套餐记在 realPlan
    @Published fileprivate(set) var simulation: Simulation?
    fileprivate var realPlan: Plan?
    fileprivate var realUpdateRequired = false

    fileprivate static let userKey = "accountUser"
    private static let planKey = "accountPlan"
    private static let pendingKey = "authPending"
    private static let checkedKey = "accountCheckedAt"
    private static let claimedKey = "referralClaimDone"
    private var timer: Timer?
    private var awaitingBilling = false
    /// 登录成功、付完款回来时把窗口叫出来（调试命令 --auth-test、--plan-test 里关掉）
    var showWindows = true
    /// 在浏览器里打开结账页、客户中心（调试命令里换成只记下来）
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// AppDelegate 给：正在录制 / 整理时为 true。这时不弹窗口，空闲了再弹
    var isBusy: () -> Bool = { false }
    /// AppDelegate 给：在底部胶囊上轻轻提示一句（试用快到头了）。不弹窗口
    var showNote: (String) -> Void = { _ in }

    private init() {
        if signedIn, let data = UserDefaults.standard.data(forKey: Self.userKey) {
            user = try? JSONDecoder().decode(User.self, from: data)
        }
        Contribute.markExistingAccount(user?.id)   // 更新到这一版后第一次启动：这时登录着的账号是老用户，“帮助改进”不用告知
        Contribute.accountChanged(to: user?.id)   // “帮助改进”按账号记同意、按账号传
        if signedIn, let data = UserDefaults.standard.data(forKey: Self.planKey) {
            plan = try? JSONDecoder().decode(Plan.self, from: data)
        }
        updateGate()
    }

    /// 启动时调用：核对一次登录状态和套餐；App 一直开着的话之后每天核对一次（每核对一次，180 天重新计算）
    func start() {
        loadToken()   // 后台读令牌；读到了再核对套餐、报上次没报出去的用量（tokenLoaded）
        // 屏幕解锁时：钥匙串上次没读出来的话再读一次
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if Account.shared.tokenReadFailed { Account.shared.loadToken() } }
        }
        // 每天核对一次；本机存的套餐是 Free 时每半小时一次（见 refreshIfFreeStale）
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { _ in
            MainActor.assumeIsolated {
                Account.shared.refresh()
                Account.shared.refreshIfFreeStale(maxAge: 25 * 60)
            }
        }
        // 从付款页、客户中心回到 App：刷新套餐
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Account.shared.appBecameActive() }
        }
    }

    private var tokenRetry: Timer?

    /// 到后台读钥匙串里的令牌（启动时不在主线程读：访问规则对不上时系统可能弹框问，会卡住）
    func loadToken() {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = AuthToken.load()
            DispatchQueue.main.async { MainActor.assumeIsolated { Account.shared.tokenLoaded(r) } }
        }
    }

    private func tokenLoaded(_ r: AuthToken.ReadResult) {
        tokenRetry?.invalidate(); tokenRetry = nil
        switch r {
        case .token:
            tokenReadFailed = false
            if !signedIn {
                // 本机没存账户信息、令牌却在（老版本登录过）：当已登录，信息等 /me 来补
                signedIn = true
            }
            refresh(force: true)
            flushUsage()   // 上次没报出去的用量
        case .none:
            tokenReadFailed = false
            if signedIn { clear() }   // 账户信息还在、令牌没了：当没登录
            if needsSignIn { Task { await probeSignInService() } }
        case .failed:
            // 读不出来：先照已登录算，不当成退出（30 秒后或屏幕解锁后再读）
            tokenReadFailed = true
            tokenRetry = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
                MainActor.assumeIsolated { Account.shared.loadToken() }
            }
        }
    }

    /// 登录服务能不能用：不带令牌问一次 /api/auth/me，回 401 = 在；404（还没上线）、5xx、没联网 = 连不上。
    /// 404 时后台本身是通的（只是没开登录）：照常用云端，不下载本机模型；没联网、5xx 时云端也不行，后台下好本机模型
    func probeSignInService() async {
        lastProbe = Date()
        probingSignIn = true
        defer { probingSignIn = false }
        do {
            _ = try await Backend.request("api/auth/me", method: "GET", timeout: 8, anonymous: true)
            signInServiceDown = false
        } catch let e as Backend.Failure where e.status == 401 {
            signInServiceDown = false
        } catch let e as Backend.Failure where e.status == 404 {
            signInServiceDown = true
        } catch {
            signInServiceDown = true
            if !Transcriber.modelDownloaded { LocalModel.shared.download() }
        }
    }

    /// 登录服务连不上时再探测一次（最多 30 秒一次）：联网了、接口上线了就恢复，不用重开 App
    func reprobeSignInIfDown() {
        guard signInServiceDown, !signedIn, Date().timeIntervalSince(lastProbe) > 30 else { return }
        Task { await probeSignInService() }
    }

    // MARK: 用量（试用的 5,000 字）

    /// 没报出去的用量：按账户分开存（pendingUsage.<账户 id>）。以前所有账户共用一个队列，
    /// 离线时排队的、401 之后剩下的会在下一个登录这台 Mac 的账户名下报出去，扣的是别人的试用字数
    nonisolated static let legacyPendingUsageKey = "pendingUsage"
    nonisolated static func pendingUsageKey(_ userID: String) -> String { "pendingUsage." + userID }
    private var pendingKey: String? { user.map { Self.pendingUsageKey($0.id) } }

    /// 一段用云端转写的录制录完了：报给后台（按 recording 去重，重报不会多算）。后台回来的套餐马上用上（试用剩多少字）。
    /// 失败（断网、5xx、限流）先存着，下次录完或下次启动再报；后台说不要（4xx）就丢掉
    func reportUsage(recording: String, words: Int, seconds: Double, polished: Bool) {
        guard Features.account, signedIn, plan != nil else { return }
        if simulation != nil { simulateUsage(words: words); return }   // 模拟中：在本机记字数，不报给后台
        guard let key = pendingKey else { return }
        var pending = UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []
        pending.removeAll { $0["recording"] as? String == recording }
        pending.append(["recording": recording, "words": words, "seconds": (seconds * 10).rounded() / 10, "polished": polished])
        UserDefaults.standard.set(Array(pending.suffix(50)), forKey: key)
        flushUsage()
    }

    private var flushing = false

    /// 把这个账户没报出去的用量报掉（一次一条，按顺序）。中途换了账户（退出、换人登录）就停下
    func flushUsage() {
        UserDefaults.standard.removeObject(forKey: Self.legacyPendingUsageKey)   // 老版本共用的队列：不知道是谁的，丢掉
        guard Features.account, signedIn, !tokenReadFailed, !flushing, let key = pendingKey else { return }
        flushing = true
        Task {
            defer { flushing = false }
            while pendingKey == key, let next = (UserDefaults.standard.array(forKey: key) as? [[String: Any]])?.first {
                let id = next["recording"] as? String
                func drop() {
                    var all = UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []
                    all.removeAll { $0["recording"] as? String == id }
                    UserDefaults.standard.set(all, forKey: key)
                }
                do {
                    let obj = try await Backend.request("api/usage", body: next, timeout: 10)
                    drop()
                    if obj["plan"] != nil, pendingKey == key { setPlan(obj["plan"]) }
                } catch let e as Backend.Failure where (400..<500).contains(e.status) && e.status != 429 && e.status != 401 {
                    drop()   // 后台不要（参数不对、没有这个接口）：重报也一样
                } catch {
                    return   // 断网、5xx、限流、要登录：留着下次再报
                }
            }
        }
    }

    // MARK: 改用本机转写时说清楚（DowngradeNotice）

    /// 告诉用户体验变了（每个账户一次）：试用结束、从这段起本机转写、不整理。第一段改用本机转写的录制录完时，
    /// 或者在试用结束页点了“继续用本机转写”时调用
    func noteDowngrade() {
        guard Features.account, signedIn, plan?.isFree == true || cloudDenied, let id = user?.id else { return }
        let key = "downgradeNoticeAt." + id
        guard UserDefaults.standard.object(forKey: key) == nil else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        // 付过费、后来不续了的：不说“试用结束”，用通用的“已改用免费版”
        let paidBefore = UserDefaults.standard.bool(forKey: "hadPro." + id)
        if showWindows { DowngradeNotice.shared.show(.switched, plan: paidBefore ? nil : plan) }
    }

    /// 还是免费版、离上次告诉已经三天以上：再提醒一次，之后不再弹
    func remindDowngradeIfDue() {
        guard Features.account, signedIn, plan?.isFree == true, let id = user?.id,
              let at = UserDefaults.standard.object(forKey: "downgradeNoticeAt." + id) as? Double,
              Date().timeIntervalSince1970 - at >= 3 * 86_400 else { return }
        let key = "downgradeReminderShown." + id
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        if showWindows { DowngradeNotice.shared.show(.reminder, plan: plan) }
    }

    /// 一段录完了（AppDelegate 调用）：usedLocal——想用云端，但这段是本机转写的（免费版）
    func recordingFinished(usedLocal: Bool) {
        if usedLocal { noteDowngrade() }
        remindDowngradeIfDue()
    }

    /// 又能用云端了（付了款、拿到推荐月份）：收起提示；以后再变回免费版时重新告诉一次
    private func cloudBack() {
        guard let id = user?.id else { return }
        DowngradeNotice.shared.close()
        for k in ["downgradeNoticeAt.", "downgradeReminderShown.", "freeNoticeShown."] { UserDefaults.standard.removeObject(forKey: k + id) }
    }

    /// 试用快到头了（字数用了八成，或只剩两天）：在胶囊上轻轻提示一次（每个账户一次），主页上也有一条可以关掉的提示
    private func noteTrialIfNeeded(_ p: Plan) {
        guard p.nearTrialEnd(), let id = user?.id else { return }
        let key = "trialNoteShown." + id
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let text = PlanText.nearEnd(p)
        // 刚录完时胶囊上正显示“已粘贴”：等它过去再提示
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { Account.shared.showNote(text) }
    }

    /// 必须登录：功能开着、还没登录
    var needsSignIn: Bool { Features.account && !signedIn }

    /// 这次录音最长几秒（按套餐，见 RecordingLimit）。登录功能关着、没登录、后台没开收费（没有 plan）时 nil：按 60 分钟
    var recordingLimitSeconds: Int? {
        guard Features.account, signedIn, let p = plan else { return nil }
        if simulation != nil, p.isFree, let s = RecordingLimit.simFreeOverride { return s }   // 套餐模拟：免费版上限临时改短，方便试
        return p.recordingLimitSeconds
    }

    // MARK: 登录

    /// 登录网页把结果交回来的 URL scheme：看自己 Info.plist 里注册的。正式版 sayhere；测试版（./build.sh test）sayhere-test。
    /// 测试版和正式版都认 sayhere:// 时，macOS 只交给系统记着的那一个（这台 Mac 2026-11-23 起记成了测试版），
    /// 在正式版里点的登录就永远等不到结果。用旧办法打包、还注册着 sayhere 的测试版照旧走 sayhere
    static let callbackScheme: String = {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() }
        return schemes.contains("sayhere-test") && !schemes.contains("sayhere") ? "sayhere-test" : "sayhere"
    }()

    /// 登录网页的地址（不带参数）
    static var loginPage: URL {
        let base = Backend.base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: base + "/" + (L.code == "en" ? "" : L.code + "/") + "login/")!
    }

    /// 生成这次登录的 verifier / state（10 分钟内有效，存在 UserDefaults：App 被回调地址重新打开时也读得到），返回要打开的网址。
    /// method：google / email，登录页可以直接进入这种方式（不认识就忽略）
    func prepareSignIn(method: String? = nil) -> URL {
        let verifier = Self.randomURLSafe(32), state = Self.randomURLSafe(16)
        UserDefaults.standard.set(["verifier": verifier, "state": state, "at": Date().timeIntervalSince1970], forKey: Self.pendingKey)
        var c = URLComponents(url: Self.loginPage, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "challenge", value: Self.challenge(for: verifier)), URLQueryItem(name: "state", value: state)]
        if let method { c.queryItems?.append(URLQueryItem(name: "method", value: method)) }
        if Self.callbackScheme == "sayhere-test" { c.queryItems?.append(URLQueryItem(name: "app", value: "test")) }   // 网页跳回 sayhere-test://
        error = nil
        waiting = true
        return c.url!
    }

    /// 在默认浏览器里打开登录页
    func signIn(method: String? = nil) {
        NSWorkspace.shared.open(prepareSignIn(method: method))
    }

    func cancelSignIn() {
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        waiting = false
    }

    /// 回调地址：sayhere://auth?code=…&state=…（登录），sayhere://account（付完款从网页回来）；测试版是 sayhere-test://auth。
    /// 返回是否是我们的回调（不是我们发起的、过期了的登录回调直接忽略）
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "sayhere" || scheme == Self.callbackScheme else { return false }
        if url.host?.lowercased() == "account" {
            if showWindows { MainWindow.shared.show(.account) }
            refreshAfterPayment(paid: true)
            return true
        }
        guard url.host?.lowercased() == "auth" else { return false }
        var q: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] where q[item.name] == nil {
            q[item.name] = item.value ?? ""
        }
        guard let p = UserDefaults.standard.dictionary(forKey: Self.pendingKey),
              let verifier = p["verifier"] as? String, let state = p["state"] as? String,
              let at = p["at"] as? Double, Date().timeIntervalSince1970 - at < 600,
              q["state"] == state, let code = q["code"], !code.isEmpty else { return true }
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        Task { await exchange(code: code, verifier: verifier) }
        return true
    }

    /// 换令牌：断网、5xx 用同一个 code 再试两次（5 分钟内都有效）；400（code 过期、用过了，或 verifier 不对）就请用户重新登录
    func exchange(code: String, verifier: String) async {
        waiting = false
        exchanging = true
        error = nil
        defer { exchanging = false }
        for attempt in 0..<3 {
            do {
                let obj = try await Backend.request("api/auth/exchange", body: ["code": code, "verifier": verifier], timeout: 15)
                guard let token = obj["token"] as? String, !token.isEmpty, let u = Self.user(from: obj["user"]) else { throw Backend.Failure.badResponse }
                let saved = AuthToken.save(token)
                if saved != errSecSuccess { keychainSaveFailed(saved) }
                signInServiceDown = false
                cloudDenied = false
                deniedPlan = nil
                setUser(u)
                contributeDefault(obj["contrib_default"])
                isAdmin = (u.isAdmin == true)
                setPlan(obj["plan"])
                signedIn = true
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.checkedKey)
                if showWindows {
                    // 从浏览器回到 App：在设置向导里登录的，回到向导（显示“已登录”）；不然显示账户页
                    if Onboarding.shared.isShowing { Onboarding.shared.bringToFront() } else { MainWindow.shared.show(.account) }
                }
                return
            } catch Backend.Failure.http(404, _) {
                // 登录接口还没上线：不是“链接过期”，是登录服务用不了；先照常用（云端还能用）
                signInServiceDown = true
                error = L.t("account.serviceDown2")
                return
            } catch Backend.Failure.http(let status, _) where (400..<500).contains(status) && status != 429 {
                error = L.t("account.expired")
                return
            } catch {
                if attempt == 2 {
                    signInServiceDown = true   // 连不上（断网、5xx）：云端多半也不行，本机模型在后台下好
                    if !Transcriber.modelDownloaded { LocalModel.shared.download() }
                    self.error = L.t("account.serviceDown2")
                    return
                }
                try? await Task.sleep(for: .seconds(Double(attempt + 1)))
            }
        }
    }

    /// 令牌没能存进钥匙串：这次照常用，但下次打开要重新登录，告诉用户
    private func keychainSaveFailed(_ status: OSStatus) {
        whenIdle {
            guard Account.shared.showWindows else { return }
            let a = NSAlert()
            a.messageText = L.t("account.keychainTitle")
            a.informativeText = L.t("account.keychainBody", Int(status))
            a.runModal()
        }
    }

    // MARK: 核对、退出

    /// 核对登录状态和套餐（GET /api/auth/me）：force 为 false 时一天最多一次；
    /// force（启动、打开账户页 / 升级页）也至少隔一分钟：在设置里来回切页面时不用每次都请求
    /// 截图预览（SAYHERE_PREVIEW_PLAN，见 loadPreviewPlan）：不向后台核对（没有令牌，一核对就当成退出登录，预览的套餐就没了）
    nonisolated(unsafe) static var previewing = false

    func refresh(force: Bool = false) {
        guard signedIn, !tokenReadFailed, !Self.previewing else { return }   // 钥匙串读不出令牌：先不问（不带令牌会被当成退出登录）
        let last = UserDefaults.standard.double(forKey: Self.checkedKey)
        guard Date().timeIntervalSince1970 - last > (force ? 60 : 86_400) else { return }
        Task { await fetchMe() }
    }

    /// 本机存的套餐说不能用云端（Free、402）时，比平时更勤地向后台核对：在网页上或另一台 Mac 上付了款的，
    /// 几分钟内就能用回云端，不用等每天那一次。开始录音、App 被激活、每半小时的定时器都会调（不等结果，这段照旧按现在的套餐）
    func refreshIfFreeStale(maxAge: Double = 120) {
        guard Features.account, signedIn, !tokenReadFailed, simulation == nil, cloudDenied || plan?.cloud == false else { return }
        let last = UserDefaults.standard.double(forKey: Self.checkedKey)
        guard Date().timeIntervalSince1970 - last > maxAge else { return }
        Task { await fetchMe() }
    }

    /// 马上核对一次（不管上次是什么时候）。返回是否拿到了结果
    @discardableResult
    func fetchMe() async -> Bool {
        guard signedIn, !tokenReadFailed else { return false }
        // 先自己读令牌：读不出来（钥匙串锁着、访问规则对不上）就不发。不带令牌的请求后台回 401 signed_out，
        // 下面会当成退出登录把人登出
        let token: String
        switch AuthToken.load() {
        case .token(let t): token = t
        case .none: clear(); return false   // 令牌真的没了：当没登录
        case .failed: tokenLoaded(.failed(0)); return false   // 过一会儿再读
        }
        do {
            let obj = try await Backend.request("api/auth/me", method: "GET", timeout: 10, token: token)
            // 问的这段时间里换了令牌（退出又登录了别的账号）：这份回答是上一个令牌的，不用
            guard AuthToken.read() == token else { return false }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.checkedKey)
            let u = Self.user(from: obj["user"])
            if let u { setUser(u) }
            contributeDefault(obj["contrib_default"])
            isAdmin = (u?.isAdmin == true)   // 每次 /me 都重算：从名单里移除后下次核对就失效，不用重新登录
            setPlan(obj["plan"])   // 模拟中这只更新 realPlan（见 setPlan），下面结束模拟时用得上
            if !Features.planSimulator, simulation != nil { endSimulation() }   // 不再是管理员：结束模拟，恢复用量上报
            return true
        } catch Backend.Failure.http(401, let body) where body.contains("signed_out") {
            // 带着令牌问的，后台说退出了（注销、过期）：才清掉
            guard AuthToken.read() == token else { return false }   // 期间换了新令牌：不动
            clear()
            whenIdle { Onboarding.shared.showSignIn() }   // 必须登录：回到登录
            return false
        } catch {
            return false   // 断网、5xx、限流：不算退出，下次再查
        }
    }

    /// 退出登录：告诉后台（不等结果），本地令牌不管成不成功都删。
    /// 正在删除账户时不退（按钮也是禁用的）：那时退出，删除的结果就没法核对了
    func signOut() {
        guard !deletingAccount else { return }
        if let token = AuthToken.read() {
            Task.detached { _ = try? await Backend.request("api/auth/logout", body: [:], timeout: 10, token: token) }
        }
        clear()
    }

    /// 删除账户的结果。deleted：后台回了“删成了”。failed：没删成（断网、后台出错），账户还在，可以再试。
    /// unknown：请求发出去了但没等到回复，之后这台 Mac 的登录也失效了——分不清是账户删掉了，还是只是登录结束了
    /// （比如这期间在网站账户页上点了“退出所有设备”）。这时不能说“已删除”：订阅可能还在扣款
    enum DeleteOutcome { case deleted, failed, unknown }

    /// 删除账户：后台立即删掉账户和关联的一切，不能撤销；成功后本机退出登录。
    func deleteAccount() async -> DeleteOutcome {
        guard !deletingAccount else { return .failed }   // 已经在删了（页面离开再回来，按钮状态靠 deletingAccount，这里再挡一道）
        // 从头到尾用点“删除”那一刻的令牌和账户，不在半路重读：删除要几分钟，这期间这台 Mac 可能被别处“退出所有设备”、
        // 又登录了另一个账户——后面的请求绝不能带着那个账户的令牌去删它，删成之后的收尾也不能落到它头上
        guard signedIn, let token = AuthToken.read() else {
            deleteFailed = signedIn   // 登录着但令牌读不出来（钥匙串锁着）：没删成，要说出来
            return .failed
        }
        let id = user?.id
        // 还是不是点“删除”时的那个登录：只看令牌（换账户一定换令牌；user 可能这时才从 /me 回来，不能拿它比）
        let same = { AuthToken.read() == token }
        deletingAccount = true
        deletingToken = token
        deleteFailed = false
        // 中途被退出（clear 会把“正在删”放开，后来登录的人不该被锁着）、别人又开始删自己的：只收自己的那一份
        defer { if deletingToken == token { deletingToken = nil; deletingAccount = false } }
        // 没删成。还是那个登录：留一句“没删成”。已经不是了（被退出、换了人）：那句话不能出现在别人的账户页上，
        // 这台 Mac 也看不到那个账户了 → 说不准（提示里带着那个账户的邮箱）
        let fail = { [self] () -> DeleteOutcome in
            guard same() else { return .unknown }
            deleteFailed = true
            return .failed
        }
        // “帮助改进”：这台 Mac 分享过的录制里，有的后台没记账户（当时令牌没认出来），只能凭这台 Mac 的贡献编号删。
        // 放在最前面，趁还登录着、编号还在：等账户删掉、本机退出，编号就换了，再也删不到。
        // 只按这台 Mac 的编号删（不带令牌，很快）；账户名下其余的由后台删账户的第 0 步删。
        // 没删完、断网都不拦着往下走：这台 Mac 剩下的编号在删成之后（afterDeleted）再试一次
        if Features.contribute { _ = try? await Contribute.deleteShared(accountWide: false) }
        // 后台一次最多跑 300 秒。分享过很多录制的账户一次删不完：后台回 503 not_done，同一个请求再发就接着删
        let maxAttempts = 6
        for _ in 0..<maxAttempts {
            // 这台 Mac 已经不是点“删除”时的那个登录了（被退出，或者换了账户）：不再发，也说不准删没删成
            guard same() else { return .unknown }
            do {
                _ = try await Backend.request("api/account/delete", body: ["confirm": "delete"], timeout: 320, token: token)
            } catch let e as Backend.Failure where e.status == 503 && e.code == "not_done" {
                continue   // 还没删完：再发一次；发满 maxAttempts 次还没完，落到循环后面当没删成
            } catch let e as Backend.Failure where e.status == 401 {
                // 后台不认这个令牌了：账户已经没了（上一次删成了但回复丢了），或者登录被别处结束了——后台回的是同一句，分不清。
                // 核对一次，让这台 Mac 回到登录（/me 的 401 会清掉本机的令牌）；核对不上、本机还登录着，就当没删成
                _ = await fetchMe()
                return same() && signedIn ? fail() : .unknown
            } catch Backend.Failure.http {
                return fail()   // 后台说没删成
            } catch {
                // 没等到能看懂的回复（超时、断网）：后台可能已经删完了，也可能没有。还登录着就问一次“我还登录着吗”：
                // 问到了（账户还在），或者问不到但本机还登录着：没删成，可以再试。
                // 这台 Mac 已经不在登录状态（后台说令牌失效了）：账户没了和“登录被别处结束了”后台回的是同一句，分不清 → 说不准
                if same(), signedIn {
                    _ = await fetchMe()
                    if same(), signedIn { return fail() }
                }
                return .unknown
            }
            // 后台回了 200：删成了。本机的收尾只在还是同一个登录时做（期间换了账户：那个账户的东西不动，只清掉删掉的这个账户的记号）
            if same() {
                await afterDeleted(id)
                if same() { clear() }
            } else {
                forgetMarks(of: id)
            }
            return .deleted
        }
        return fail()
    }

    /// 账户删掉之后本机的收尾：这台 Mac 分享过的录制、按账户存的那些记号
    private func afterDeleted(_ id: String?) async {
        // 不带令牌：账户已经没了，令牌是废的；只删这台 Mac 还没删完的编号（没有就不发请求）
        if Features.contribute { _ = try? await Contribute.deleteShared(accountWide: false) }
        forgetMarks(of: id)
    }

    /// 按账户存在本机的那些记号（提示有没有弹过、没报出去的用量）
    private func forgetMarks(of id: String?) {
        guard let id else { return }
        for k in ["trialNoteShown.", "freeNoticeShown.", "downgradeNoticeAt.", "downgradeReminderShown.", "banner.trialNearEnd.", "hadPro."] {
            UserDefaults.standard.removeObject(forKey: k + id)
        }
        UserDefaults.standard.removeObject(forKey: Self.pendingUsageKey(id))   // 没报出去的用量：账户没了，不用报了
    }

    private func clear() {
        // 套餐模拟中（测试版）退出登录：模拟一起结束，不留红色标记，也不把上一个账户的套餐套到下一个人身上
        if simulation != nil {
            simulation = nil
            realPlan = nil
            SimRouting.cloudViaSite = false
            updateRequired = realUpdateRequired
            DowngradeNotice.shared.close()
        }
        // 这个账户没报出去的用量按账户留着（pendingUsage.<id>）：同一个人下次登录再报，换人登录也不会算到别人头上
        AuthToken.delete()
        for k in [Self.userKey, Self.planKey, Self.checkedKey] { UserDefaults.standard.removeObject(forKey: k) }
        signedIn = false
        deleteFailed = false
        // 正在删的那个登录被退出了：放开“正在删”（那次删除自己会发现令牌换了，不再往下做）
        deletingAccount = false
        deletingToken = nil
        isAdmin = false   // 退出登录：不再是管理员（套餐模拟跟着关）
        user = nil
        Contribute.accountChanged(to: nil)   // “帮助改进”换一个新编号，还没传的不传了、正在传的停下
        plan = nil
        cloudDenied = false
        deniedPlan = nil
    }

    /// “帮助改进”：后台说这个账号能不能默认开（见 Contribute.defaultOn：引导里、设置里那个开关一开始是不是开着）
    private func contributeDefault(_ value: Any?) {
        Contribute.serverDefaultChanged(value as? String)
    }

    private func setUser(_ u: User) {
        user = u
        Contribute.accountChanged(to: u.id)   // 换了账号：“帮助改进”换一个新编号，上一个账号还没传的不传了
        if let data = try? JSONEncoder().encode(u) { UserDefaults.standard.set(data, forKey: Self.userKey) }
    }

    /// 存下后台给的套餐。后台没开收费时没有 plan：一切照旧（不拦云端、不显示套餐）
    private func setPlan(_ any: Any?) {
        guard let dict = any as? [String: Any] else {
            if simulation != nil { realPlan = nil; return }
            plan = nil
            UserDefaults.standard.removeObject(forKey: Self.planKey)
            return
        }
        guard JSONSerialization.isValidJSONObject(dict), let data = try? JSONSerialization.data(withJSONObject: dict),
              let p = try? JSONDecoder().decode(Plan.self, from: data) else { return }
        if let d = try? JSONEncoder().encode(p) { UserDefaults.standard.set(d, forKey: Self.planKey) }
        // 正在模拟：后台的真实套餐先记着，界面照旧显示模拟的（“回到真实状态”时换回来）
        if simulation != nil { realPlan = p; return }
        applyPlan(p)
    }

    /// 用上一个套餐：Free 时准备本机转写、快到头时提示、又能用云端时收起降级提示……（真实的和模拟的都走这里）
    fileprivate func applyPlan(_ p: Plan) {
        let was = plan
        plan = p
        // 402 之后：/me 说能用云端就重新用（哪怕套餐看起来没变：刚付完款时，转写接口那边可能还缓存着旧套餐，回了一次 402）。
        // 但不马上：402 之后先等一会儿（denialHoldSeconds），这段时间转写接口多半还是 402，不每段录音都白试一遍
        if cloudDenied, p.cloud {
            let wait = Self.denialHoldSeconds - Date().timeIntervalSince(deniedAt ?? .distantPast)
            if wait <= 0 {
                cloudDenied = false; deniedPlan = nil
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    MainActor.assumeIsolated {
                        let a = Account.shared
                        if a.cloudDenied, a.plan?.cloud == true { a.cloudDenied = false; a.deniedPlan = nil }
                    }
                }
            }
        }
        if !p.cloud { prepareFree() }
        noteTrialIfNeeded(p)
        if let id = user?.id {
            if p.isPro, simulation == nil { UserDefaults.standard.set(true, forKey: "hadPro." + id) }
            if p.cloud, was?.cloud == false { cloudBack() }
        }
        if let was, !was.isPro, p.isPro { confirmingPayment = false }
    }

    // MARK: 后台拦下云端（401 / 402 / 426）

    /// Backend 收到 /api/stt-token、/api/polish、付款、推荐接口的 401 / 402 / 426 时调用。token：那个请求带的令牌
    func rejected(status: Int, error code: String?, token: String?) {
        switch status {
        case 401 where code == "sign_in_required":
            guard Features.account else { return }
            // 令牌无效（注销了、过期了）：删掉。只删那个请求带的令牌：期间刚登录换到的新令牌不能被旧请求的 401 删掉
            if signedIn, token != nil, AuthToken.read() == token { clear() }
            guard !signedIn else { return }
            whenIdle { Onboarding.shared.showSignIn() }
        case 402 where code == "plan_required":
            guard Features.account, signedIn, !cloudDenied else { return }
            deniedPlan = plan
            deniedAt = Date()
            cloudDenied = true
            // 先向 /me 核对：它也说不能用云端，才当成 Free（下载本机模型、弹升级页）；它说能用就过一会儿恢复云端（见 applyPlan）
            Task {
                await fetchMe()
                if plan?.cloud == false { prepareFree() }
            }
        case 426 where code == "update_required":
            guard !updateRequired else { return }
            updateRequired = true
            Updater.shared.checkInBackground()   // 查到新版就在后台下好，侧边栏出现“重启更新”
            whenIdle { if Account.shared.showWindows { MainWindow.shared.show() } }
        default:
            break
        }
    }

    /// 用不了云端（Free）：后台下载本机转写模型（约 0.6 GB，带进度），第一次把升级页拿出来（每个账户一次）。
    /// 只按后台刚给的结果做（/me、402），不按上次存下的套餐：用户可能已经在网页上付了款
    private func prepareFree() {
        guard Features.account else { return }
        if !Transcriber.modelDownloaded { LocalModel.shared.download() }
        guard let id = user?.id else { return }
        let key = "freeNoticeShown." + id
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        whenIdle {
            // 设置向导开着（刚登录）时先不弹，也不记成弹过：下次知道是 Free 时再弹
            guard Account.shared.showWindows, !Onboarding.shared.isShowing else { return }
            UserDefaults.standard.set(true, forKey: key)
            MainWindow.shared.show(.upgrade)
        }
    }

    /// 设置向导关上了：刚在向导里登录、是 Free 的，这时才弹升级页（向导开着时没弹）
    func onboardingClosed() {
        guard Features.account, signedIn, cloudDenied || plan?.cloud == false else { return }
        DispatchQueue.main.async { Account.shared.prepareFree() }
    }

    /// 给不在主线程的转写、整理代码看的开关
    private func updateGate() {
        CloudGate.block = updateRequired ? .update
            : !Features.account ? .none
            : !signedIn ? (signInServiceDown ? .none : .signIn)   // 登录服务连不上：照常试云端（没开登录的后台不要求登录）
            : (cloudDenied || plan?.cloud == false) ? .plan
            : .none
    }

    /// 正在录制 / 整理时先不弹窗口，空闲了再弹
    private func whenIdle(_ action: @escaping @MainActor () -> Void) {
        guard isBusy() else { action(); return }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
            MainActor.assumeIsolated {
                guard !Account.shared.isBusy() else { return }
                t.invalidate()
                action()
            }
        }
    }

    // MARK: 付款、管理订阅（都在浏览器里）

    /// 升级：要一个结账页（月付 / 年付），在浏览器里打开。已经有订阅（包括扣款失败还在重试的）就改开客户中心
    /// 返回是否真的打开了付款页（结账页或客户中心）：401、正忙、出错时是 false（向导据此决定要不要关）
    @discardableResult
    func checkout(_ interval: String) async -> Bool {
        guard billingBusy == nil else { return false }   // 连点两下：只开一个结账页
        billingBusy = interval
        billingError = nil
        defer { billingBusy = nil }
        do {
            let obj = try await Backend.request("api/billing/checkout", body: ["interval": interval, "locale": L.code], timeout: 20)
            guard let s = obj["url"] as? String, let url = URL(string: s) else { throw Backend.Failure.badResponse }
            openBilling(url)
            return true
        } catch Backend.Failure.http(409, _) {
            return await openPortal()   // 已经订阅过：改开客户中心（还算这次在忙）
        } catch Backend.Failure.http(401, _) {
            return false   // 统一处理（rejected）：回到登录
        } catch {
            billingError = L.t("plan.billingFailed")
            return false
        }
    }

    /// 管理订阅：Stripe 的客户中心（换月付年付、取消、换卡、发票）。连点两下只开一个；返回是否打开了
    @discardableResult
    func portal() async -> Bool {
        guard billingBusy == nil else { return false }
        billingBusy = "portal"
        defer { billingBusy = nil }
        return await openPortal()
    }

    private func openPortal() async -> Bool {
        billingError = nil
        do {
            let obj = try await Backend.request("api/billing/portal", body: [:], timeout: 20)
            guard let s = obj["url"] as? String, let url = URL(string: s) else { throw Backend.Failure.badResponse }
            openBilling(url)
            return true
        } catch Backend.Failure.http(409, _) {
            billingError = L.t("plan.noBilling")
        } catch Backend.Failure.http(401, _) {
        } catch {
            billingError = L.t("plan.billingFailed")
        }
        return false
    }

    private func openBilling(_ url: URL) {
        awaitingBilling = true
        openURL(url)
    }

    /// App 回到前台：刚开过结账页 / 客户中心的话刷新套餐
    private func appBecameActive() {
        guard awaitingBilling else { refreshIfFreeStale(); reprobeSignInIfDown(); return }
        refreshAfterPayment(paid: false)
    }

    /// 付完款（或在客户中心改了订阅）：马上刷新套餐。webhook 可能比跳回 App 晚几秒，没变的话隔一会儿再查两次。
    /// paid：从“付款成功”页跳回来的（sayhere://account），这时显示“正在确认付款…”；只是切回 App 的不显示
    func refreshAfterPayment(paid: Bool) {
        awaitingBilling = false
        guard signedIn else { return }
        let before = plan
        if paid, before?.isPro != true { confirmingPayment = true }
        Task {
            for delay in [0.0, 4, 10] {
                try? await Task.sleep(for: .seconds(delay))
                await fetchMe()
                if plan != before { break }
            }
            confirmingPayment = false
        }
    }

    // MARK: 推荐

    /// 能不能手动填推荐码：后台给的 referral.can_claim（没有推荐人、建账户不到 7 天）。
    /// 老后台没有这个字段时用试用结束时间倒推建账户时间（试用 14 天）。填过（成功或后台说太晚了）就不再显示
    /// 能不能填朋友的邀请码：按后台的 can_claim（没有推荐人、注册不到 7 天、没付过费）。
    /// 付过费的不能再填；老后台没有这个字段时，自己按套餐和试用日期估
    var canClaimReferral: Bool {
        guard !UserDefaults.standard.bool(forKey: Self.claimedKey + "." + (user?.id ?? "")) else { return false }
        if let c = plan?.referral?.canClaim { return c }
        if let p = plan, p.subscribed || p.isPro { return false }
        guard let end = plan?.trialEndsAt else { return false }
        let created = end.addingTimeInterval(-14 * 86_400)
        return Date() < created.addingTimeInterval(7 * 86_400)
    }

    /// 填朋友的推荐码。成功返回 nil（绑上推荐人：用满 2,000 字或开始付费后双方各得抵扣），失败返回给用户看的原因
    func claimReferral(_ raw: String) async -> String? {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "/").last ?? ""   // 整条链接 say.here/r/xxxx 也行
        guard code.range(of: "^[A-Za-z0-9]{8}$", options: .regularExpression) != nil else { return L.t("referral.badCode") }
        let done = Self.claimedKey + "." + (user?.id ?? "")
        do {
            let obj = try await Backend.request("api/referral/claim", body: ["code": code], timeout: 15)
            UserDefaults.standard.set(true, forKey: done)
            if obj["plan"] != nil { setPlan(obj["plan"]) } else { await fetchMe() }
            return nil
        } catch let e as Backend.Failure {
            switch (e.status, e.code) {
            case (400, "own_code"): return L.t("referral.ownCode")
            case (400, _): return L.t("referral.badCode")
            case (409, "too_late"):
                UserDefaults.standard.set(true, forKey: done)
                objectWillChange.send()
                return L.t("referral.tooLate")
            case (409, "code_full"):   // 这个码已经有 1,000 个朋友：换一个码还能填，不记“填过了”
                return L.t("referral.codeFull")
            case (409, "already_paid"):
                // 付过费了：说清楚，向后台核对一次（can_claim 会变 false，这一行就不显示了）
                UserDefaults.standard.set(true, forKey: done)
                await fetchMe()
                objectWillChange.send()
                return L.t("referral.subscribed")
            case (409, _):
                // 别的 409（已经付费了等）：向后台核对一次，按核对后的套餐说原因；以后不再显示这一行
                UserDefaults.standard.set(true, forKey: done)
                await fetchMe()
                objectWillChange.send()
                return plan.map { $0.subscribed || $0.isPro } == true ? L.t("referral.subscribed") : L.t("referral.tooLate")
            case (429, _): return L.t("out.rateLimited")
            default: return L.t("referral.failed")
            }
        } catch {
            return L.t("referral.failed")
        }
    }

    // MARK: 学生 / 教师认证

    /// 验证码发出去了：发到哪个地址、几秒后能重发、几秒内有效
    struct EduSent: Equatable { var email: String; var resendIn: Int; var expiresIn: Int }
    /// 没成功：给用户看的一句话；retryIn：要等几秒才能再发；restart：验证码作废了（过期 / 错太多次），要重新发
    struct EduFailure: Error, Equatable { var message: String; var retryIn: Int? = nil; var restart = false }

    /// 学校邮箱发验证码（role：student / educator）
    func eduSendCode(email raw: String, role: String) async -> Result<EduSent, EduFailure> {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil else {
            return .failure(EduFailure(message: L.t("edu.err.badEmail")))
        }
        do {
            let obj = try await Backend.request("api/edu/code", body: ["email": email, "role": role], timeout: 20)
            return .success(EduSent(email: obj["email"] as? String ?? email, resendIn: obj["resend_in"] as? Int ?? 60,
                                    expiresIn: obj["expires_in"] as? Int ?? 600))
        } catch let e as Backend.Failure {
            switch (e.status, e.code) {
            case (400, "not_school"): return .failure(EduFailure(message: L.t("edu.err.notSchool")))
            case (400, "bad_email"): return .failure(EduFailure(message: L.t("edu.err.badEmail")))
            case (409, "email_taken"): return .failure(EduFailure(message: L.t("edu.err.taken")))
            case (429, "too_soon"):
                let s = e.field("retry_in") as? Int ?? 60
                return .failure(EduFailure(message: L.t("edu.err.tooSoon", s), retryIn: s))
            case (429, _): return .failure(EduFailure(message: L.t("edu.err.tooMany")))
            case (401, _): return .failure(EduFailure(message: L.t("plan.err.signIn")))
            case (404, _), (503, _): return .failure(EduFailure(message: L.t("edu.err.unavailable")))   // 收费没开 / 还没配发信
            case (500...599, _): return .failure(EduFailure(message: L.t("edu.err.sendRetry")))         // 502 upstream：邮件没发出去，可以再试
            default: return .failure(EduFailure(message: L.t("edu.err.sendFailed")))
            }
        } catch {
            return .failure(EduFailure(message: L.t("edu.err.sendFailed")))
        }
    }

    /// 填验证码。成功返回 nil（套餐里有了 discount，结账自动打折）
    func eduVerify(code raw: String) async -> EduFailure? {
        let code = raw.filter { !$0.isWhitespace }
        guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return EduFailure(message: L.t("edu.err.badCode")) }
        do {
            let obj = try await Backend.request("api/edu/verify", body: ["code": code], timeout: 20)
            if obj["plan"] != nil { setPlan(obj["plan"]) } else { await fetchMe() }
            return nil
        } catch let e as Backend.Failure {
            switch (e.status, e.code) {
            case (400, "wrong_code"):
                if let n = e.field("attempts_left") as? Int {
                    return EduFailure(message: n == 1 ? L.t("edu.err.wrongCodeOne") : L.t("edu.err.wrongCode", n))
                }
                return EduFailure(message: L.t("edu.err.wrongCodeAgain"))
            case (400, _): return EduFailure(message: L.t("edu.err.badCode"))
            case (410, _): return EduFailure(message: L.t("edu.err.expired"), restart: true)
            case (409, "email_taken"): return EduFailure(message: L.t("edu.err.taken"), restart: true)
            case (429, _): return EduFailure(message: L.t("edu.err.tooMany"))
            case (401, _): return EduFailure(message: L.t("plan.err.signIn"))
            case (404, _), (500...599, _): return EduFailure(message: L.t("edu.err.unavailable"))   // 后台出错（比如数据库没准备好）：不是网络问题
            default: return EduFailure(message: L.t("edu.err.verifyFailed"))
            }
        } catch {
            return EduFailure(message: L.t("edu.err.verifyFailed"))
        }
    }

    // MARK: 调试

    /// 只给调试命令用（--main-preview 截图）：不联网，直接放进一个账户和套餐
    /// 截图预览（--onboarding-preview --service-down）：当作登录服务连不上
    func debugServiceDown(_ down: Bool) { signInServiceDown = down }

    func debugLoad(user u: User?, plan p: Plan?, cloudDenied denied: Bool = false, updateRequired update: Bool = false) {
        user = u
        signedIn = u != nil
        plan = p
        cloudDenied = denied
        updateRequired = update
    }

    // MARK: 工具

    static func user(from any: Any?) -> User? {
        guard let dict = any as? [String: Any], JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(User.self, from: data)
    }

    /// 后台的时间是 JS 的 toISOString（带毫秒）
    nonisolated static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    nonisolated static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }

    nonisolated static func randomURLSafe(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
        return base64url(Data(b))
    }

    nonisolated static func challenge(for verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    nonisolated static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - 套餐模拟（管理员账户 / 测试版，见 Features.planSimulator、PlanSimulator.swift）

extension Account {
    /// 模拟的情形
    enum Simulation: String, CaseIterable {
        case trialFull, trial80, trialLastWord, trialTwoDays, endedTime, endedWords, free, proMonth, proYear, paymentFailed, referralCredit, updateRequired
    }

    /// 在本机假装 /me 返回了这种套餐（后台不变）。每选一次，各种“只提示一次”的记号都清掉，好让这次的提示照样出来
    func simulate(_ s: Simulation) {
        guard Features.planSimulator, signedIn else { return }
        if simulation == nil { realPlan = plan; realUpdateRequired = updateRequired }
        simulation = s
        clearNoticeMarks()
        DowngradeNotice.shared.close()
        cloudDenied = false
        updateRequired = s == .updateRequired
        SimRouting.cloudViaSite = PlanSimulator.cloudViaSite
        var sim = Self.simulatedPlan(s, real: realPlan)
        // 单次录音上限跟着后台的（A/B 分到哪组就是哪组）；免费版要试更短的，在模拟页另外改
        sim.freeRecordingSeconds = realPlan?.freeRecordingSeconds
        sim.proRecordingSeconds = realPlan?.proRecordingSeconds
        applyPlan(sim)
    }

    /// 回到真实状态：换回后台的套餐，再向后台核对一次
    func endSimulation() {
        guard simulation != nil else { return }
        simulation = nil
        SimRouting.cloudViaSite = false
        DowngradeNotice.shared.close()
        clearNoticeMarks()
        cloudDenied = false
        updateRequired = realUpdateRequired
        if let p = realPlan { applyPlan(p) } else { plan = nil }
        Task { await fetchMe() }
    }

    /// 模拟中录完一段：在本机加上这段的字数，用满了就和后台一样变成 Free（因为字数结束）
    func simulateUsage(words: Int) {
        guard var p = plan, p.isTrial, let limit = p.trialWordsLimit else { return }
        p.trialWordsUsed = min(limit, (p.trialWordsUsed ?? 0) + words)
        if (p.trialWordsUsed ?? 0) >= limit { p.name = "free"; p.cloud = false; p.trialEnded = "words" }
        applyPlan(p)
    }

    private func clearNoticeMarks() {
        guard let id = user?.id else { return }
        for k in ["trialNoteShown.", "freeNoticeShown.", "downgradeNoticeAt.", "downgradeReminderShown.", "banner.trialNearEnd."] {
            UserDefaults.standard.removeObject(forKey: k + id)
        }
    }

    static func simulatedPlan(_ s: Simulation, real: Plan?, now: Date = Date()) -> Plan {
        let day = 86_400.0
        let base = real?.referral ?? Plan.Referral(code: "TESTCODE", link: "https://say.here/r/TESTCODE")
        // 能不能填朋友的码按模拟的日子算（14 天试用，注册不到 7 天 = 试用还剩 7 天以上），不照搬真账户的：
        // 真账户付过费后后台说不能填，模拟“试用刚开始”时还是要看到新账户的样子
        func referral(trialDaysLeft: Double?) -> Plan.Referral {
            var r = base
            r.canClaim = trialDaysLeft.map { $0 > 7 } ?? false
            return r
        }
        let ref = referral(trialDaysLeft: nil)
        func trial(daysLeft: Double, used: Int) -> Plan {
            Plan(name: "trial", cloud: true, trialEndsAt: now.addingTimeInterval(daysLeft * day), referral: referral(trialDaysLeft: daysLeft),
                 trialWordsUsed: used, trialWordsLimit: 5000)
        }
        func ended(_ why: String, used: Int) -> Plan {
            let daysLeft = why == "time" ? -0.2 : 9
            return Plan(name: "free", cloud: false, trialEndsAt: now.addingTimeInterval(daysLeft * day), referral: referral(trialDaysLeft: daysLeft),
                        trialWordsUsed: used, trialWordsLimit: 5000, trialEnded: why)
        }
        func pro(days: Double, renews: Bool?, interval: String?, failed: Bool = false) -> Plan {
            Plan(name: "pro", cloud: true, trialEndsAt: now.addingTimeInterval(-20 * day), proUntil: now.addingTimeInterval(days * day),
                 renews: renews, interval: interval, paymentFailed: failed, referral: ref, trialWordsUsed: 5000, trialWordsLimit: 5000, trialEnded: "time")
        }
        switch s {
        case .trialFull: return trial(daysLeft: 13.9, used: 0)
        case .trial80: return trial(daysLeft: 9.5, used: 4000)
        case .trialLastWord: return trial(daysLeft: 9.5, used: 4999)
        case .trialTwoDays: return trial(daysLeft: 1.5, used: 1200)
        case .endedTime: return ended("time", used: 3120)
        case .endedWords: return ended("words", used: 5000)
        case .free: return Plan(name: "free", cloud: false, trialEndsAt: now.addingTimeInterval(-40 * day), referral: ref,
                                trialWordsUsed: 5000, trialWordsLimit: 5000, trialEnded: "words")
        case .proMonth: return pro(days: 30, renews: true, interval: "month")
        case .proYear: return pro(days: 365, renews: true, interval: "year")
        case .paymentFailed: return pro(days: 5, renews: true, interval: "month", failed: true)
        case .referralCredit:   // 邀请成功 2 人：试用中，账户里有 $30 抵扣（开始订阅时第一张账单扣）
            var p = trial(daysLeft: 9.5, used: 2400)
            p.referral?.friends = 2; p.referral?.creditCents = 3000; p.referral?.creditLeftCents = 3000
            return p
        case .updateRequired: return real ?? trial(daysLeft: 9.5, used: 1800)
        }
    }
}

/// 模拟时云端转写、整理改走正式站 say.here（预览部署上没有转写服务的 Key；正式站没开收费，不看套餐）。
/// Backend 不在主线程，读这里
enum SimRouting {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var on = false
    static var cloudViaSite: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }
}

/// 云端（转写、整理）现在能不能用。Account 在主线程更新，转写、整理的代码不在主线程，读这里
enum CloudGate {
    enum Block { case none, signIn, plan, update }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current = Block.none

    static var block: Block {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    static var allowed: Bool { block == .none }
}

/// 登录令牌，存在钥匙串里（只在本机、不同步到 iCloud）。Backend 每个请求都要读，读一次后缓存在内存里
enum AuthToken {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: String??
    /// 直接跑编译出来的可执行文件（调试命令，没有 bundle id）时用另一个条目，不碰装好的 App 的登录
    private static var service: String { (Bundle.main.bundleIdentifier ?? "here.say.mac.debug") + ".session" }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "token"]
    }

    enum ReadResult { case token(String), none, failed(OSStatus) }

    /// 读钥匙串。找不到 = 没登录（记下来）；别的错误（钥匙串锁着、重新签名后访问规则对不上）= 这次读不到，
    /// 不记下来，下次再读（不然这次运行里会一直当成没登录）
    static func load() -> ReadResult {
        lock.withLock {
            if let c = cache { return c.map(ReadResult.token) ?? .none }
            var q = query
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &out)
            switch status {
            case errSecSuccess:
                let t = (out as? Data).flatMap { String(data: $0, encoding: .utf8) }
                cache = .some(t)
                return t.map(ReadResult.token) ?? .none
            case errSecItemNotFound:
                cache = .some(nil)
                return .none
            default:
                Diag.log("SayHere keychain read: \(status)")
                return .failed(status)
            }
        }
    }

    static func read() -> String? {
        if case .token(let t) = load() { return t }
        return nil
    }

    /// 存令牌；返回钥匙串的结果。存不进去也先记在内存里（这次运行照常用），调用方提示用户
    @discardableResult
    static func save(_ token: String) -> OSStatus {
        lock.withLock {
            SecItemDelete(query as CFDictionary)
            var q = query
            q[kSecValueData as String] = Data(token.utf8)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(q as CFDictionary, nil)
            if status != errSecSuccess { Diag.log("SayHere keychain save: \(status)") }
            cache = .some(token)
            return status
        }
    }

    static func delete() {
        lock.withLock {
            SecItemDelete(query as CFDictionary)
            cache = .some(nil)
        }
    }
}
