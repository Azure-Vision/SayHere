import AppKit
import CryptoKit
import Security

/// Account sign-in (Google / email) and plans (trial, Pro, Free).
/// Sign-in is required (onboarding step 2, can't be skipped); no recording without signing in.
/// Sign-in happens on a say.here web page (in the default browser: if Chrome is already signed in to Google,
/// just pick the account), with PKCE handing the result back to the app securely.
/// API contract (the backend code isn't in this repo):
/// 1. The app generates a verifier (32 random bytes), challenge = base64url(SHA256(verifier)) and state,
///    and opens say.here/<UI language>/login/?challenge=…&state=… (no language prefix for English)
/// 2. After sign-in the page redirects to sayhere://auth?code=…&state=… (Info.plist
///    registers the sayhere URL scheme; AppDelegate receives it and passes it to handle).
///    The test build (./build.sh test) registers sayhere-test and adds app=test to the login page,
///    so the page redirects to sayhere-test:// (see callbackScheme)
/// 3. Check state, POST /api/auth/exchange {code, verifier} for a token sh_…, and store it in the keychain (this Mac only)
/// The token needs no refresh: it expires only on sign-out or after 180 days unused.
/// GET /api/auth/me checks it at launch, then at most once a day, and when opening the account / upgrade page;
/// only 401 signed_out counts as signed out; offline, 5xx and rate limiting leave the token alone.
///
/// Plans: /me and /exchange return plan (absent while the backend hasn't turned billing on;
/// everything works as before then). Cloud transcription and cleanup are only for trial and pro;
/// when the backend blocks them (/api/stt-token, /api/polish):
/// - 401 sign_in_required: invalid token; delete it and go back to sign-in
/// - 402 plan_required: Free. Switch to on-device transcription (downloading the model with progress if needed), no cleanup, prompt to upgrade once;
///   don't try the cloud again during this launch until /me shows the plan changed (paid, or got a free referral month)
/// - 426 update_required: version too old, prompt to update (Updater)
/// Payment and subscription management happen in the browser (Stripe checkout and customer portal);
/// the plan is refreshed on the redirect back to sayhere://account after paying, or when the app returns to the foreground.
@MainActor
final class Account: ObservableObject {
    static let shared = Account()

    struct User: Codable, Equatable {
        var id: String
        var email: String?
        var name: String?
        var avatarURL: String?
        var provider: String?   // google / email
        var isAdmin: Bool?      // is_admin from the server's /me and /exchange: true only for accounts on the admin list; missing / older servers = not an admin
        enum CodingKeys: String, CodingKey { case id, email, name, provider, avatarURL = "avatar_url", isAdmin = "is_admin" }
    }

    /// The plan, as worked out by the backend (plan in /api/auth/me)
    struct Plan: Codable, Equatable {
        var name: String            // trial / pro / free
        var cloud: Bool             // Whether cloud transcription and cleanup are allowed
        var trialEndsAt: Date?
        var proUntil: Date?         // End of the current subscription period or of a referral reward, whichever is later
        var renews: Bool?           // Whether the subscription auto-renews; nil without a subscription
        var interval: String?       // month / year
        var discount: String?       // student / educator: school email verified, still within its one year (checkout applies 50% off for students, 40% off for educators automatically)
        var edu: Edu?               // School email verification: present once verified (still there after it expires; discount is nil then)
        var paymentFailed = false   // Renewal charge failed: ask the user to change the card in the customer portal
        var referral: Referral?
        /// The trial is 14 days or 5,000 words of Pro, whichever comes first: words used,
        /// the limit; why the trial ended (words: word limit reached / time: 14 days up)
        var trialWordsUsed: Int?
        var trialWordsLimit: Int?
        var trialEnded: String?
        /// Max seconds per recording (sent by the backend, so it can be A/B tested:
        /// is 2 / 3 / 5 minutes best for Free?). The default (RecordingLimit) when not sent
        var freeRecordingSeconds: Int?
        var proRecordingSeconds: Int?

        /// School email verification: which email, and until when the verification is valid;
        /// priceUntil: until when the subscription has the student / educator price (the discount lasts only 12 months;
        /// verifying again before it ends extends it 12 months from that day); nil without a discounted subscription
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

        /// Referrals (since 2026-11-23): when a friend reaches 2,000 words or starts paying,
        /// both get a $15 billing credit (about 1 month of Pro); no more Pro time, no 30-day trial
        struct Referral: Codable, Equatable {
            var code: String
            var link: String
            /// Can still enter a friend's referral code (no referrer, account under 7 days old, never paid). Older backends don't have this field
            var canClaim: Bool?
            /// What each side gets per successful invite (cents)
            var rewardCents = 1500
            /// Number of successful invites (friend reached 2,000 words or started paying)
            var friends = 0
            /// Total credit earned (both as the referrer and as an invited friend), and what's not used up yet (taken off the next bill)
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

        /// Reads even with fields missing (so the app can still read the plan when the backend adds or removes fields later)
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
        /// Max seconds per recording on Free / Pro (the trial counts as Pro): sent by the backend, otherwise the defaults of 3 minutes / 60 minutes
        var freeLimitSeconds: Int { freeRecordingSeconds ?? RecordingLimit.defaultFreeSeconds }
        var proLimitSeconds: Int { proRecordingSeconds ?? RecordingLimit.defaultProSeconds }
        /// Max seconds per recording on the current plan
        var recordingLimitSeconds: Int { isFree ? freeLimitSeconds : proLimitSeconds }
        /// The student / educator discount is still valid (checkout discounts automatically)
        var eduDiscount: Bool { discount == "student" || discount == "educator" }
        /// Verified, but over a year ago: prompt to verify again
        var eduExpired: Bool { edu != nil && !eduDiscount }
        /// The subscription still has the student / educator price (price_until not reached yet)
        func eduPriceActive(now: Date = Date()) -> Bool { (edu?.priceUntil).map { $0 > now } ?? false }
        /// The subscription's student / educator price has ended (price_until passed); it now renews at the regular price
        func eduPriceEnded(now: Date = Date()) -> Bool { (edu?.priceUntil).map { $0 <= now } ?? false }
        var isPro: Bool { name == "pro" }
        var isFree: Bool { name == "free" }
        /// Has a Stripe subscription (the customer portal works: switch monthly / yearly, cancel, change card, invoices)
        var subscribed: Bool { renews != nil || interval != nil || paymentFailed }

        /// Days left in the trial: part of a day counts as a day, 0 once over
        func trialDaysLeft(now: Date = Date()) -> Int {
            guard let end = trialEndsAt, end > now else { return 0 }
            return Int((end.timeIntervalSince(now) / 86_400).rounded(.up))
        }

        /// Words left in the trial (when the backend gives a word limit)
        var trialWordsLeft: Int? {
            guard let limit = trialWordsLimit, limit > 0 else { return nil }
            return max(0, limit - (trialWordsUsed ?? 0))
        }

        /// The trial is nearly over: 80% of the words used, or only two days left
        func nearTrialEnd(now: Date = Date()) -> Bool {
            guard isTrial else { return false }
            if let limit = trialWordsLimit, limit > 0, Double(trialWordsUsed ?? 0) >= 0.8 * Double(limit) { return true }
            return trialEndsAt != nil && trialDaysLeft(now: now) <= 2
        }

        /// The trial ended because the word limit was reached (not because 14 days were up)
        var trialEndedByWords: Bool { trialEnded == "words" }
    }

    /// At launch, go by the account info stored locally (no keychain read on the main thread);
    /// start() then reads the token in the background and checks it (see loadToken)
    @Published private(set) var signedIn = UserDefaults.standard.data(forKey: Account.userKey) != nil { didSet { updateGate() } }
    /// Whether the current account is an admin (decided by is_admin in the server's /me and /exchange).
    /// Updated only on server responses, **not persisted**:
    /// false on every launch until /me returns, fail-closed. Unlocks the plan simulator
    /// (see Features.planSimulator). didSet mirrors the value to the nonisolated Features
    @Published private(set) var isAdmin = false { didSet { Features.adminUnlocked = isAdmin } }
    /// The keychain couldn't be read this time (locked, access rules mismatched):
    /// treat as signed in for now, read again in a while or after the screen unlocks
    @Published private(set) var tokenReadFailed = false
    /// The sign-in service is unreachable (sign-in endpoint not live yet and returning 404, offline, 5xx): don't block recording
    /// while signed out, try the cloud as usual (transcription needs no sign-in while the backend hasn't turned sign-in on),
    /// and suggest signing in later; probe again every minute, when the app becomes active and
    /// when the record key is pressed, and recover once it's back (see probeSignInService)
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
    /// Probing the sign-in service (spinner next to "Try Again" on the sign-in page)
    @Published private(set) var probingSignIn = false
    @Published private(set) var user: User?
    @Published fileprivate(set) var plan: Plan? { didSet { updateGate() } }
    /// The sign-in page is open in the browser; waiting for the redirect back
    @Published private(set) var waiting = false
    /// Exchanging for a token
    @Published private(set) var exchanging = false
    /// Deleting the account (waiting for the backend's reply): "Sign Out" on the account page can't be clicked meanwhile
    @Published private(set) var deletingAccount = false
    /// The last account deletion failed (the account is still there, can try again).
    /// Kept here rather than in the account page's own state: deletion takes minutes,
    /// and if the user leaves that page and comes back meanwhile,
    /// state kept by the page itself is lost, and the spinner would stop without saying anything
    @Published private(set) var deleteFailed = false
    /// Which sign-in is being deleted (the token at that moment). If this Mac gets signed out
    /// and someone else signs in midway, the "deleting" state mustn't fall on the later person
    private var deletingToken: String?
    @Published private(set) var error: String?
    /// After a 402, once /me says the cloud is allowed, how long to wait before going back to the
    /// cloud (the transcription endpoint caches the plan for about 60 seconds). Shortened in plan-test
    nonisolated(unsafe) static var denialHoldSeconds: Double = 90
    private var deniedAt: Date?
    /// The backend refused the cloud (402 plan_required): switch to on-device for now, and decide after checking /me (see rejected, applyPlan)
    @Published fileprivate(set) var cloudDenied = false { didSet { updateGate() } }
    private var deniedPlan: Plan?
    /// 426 update_required: this version is too old, the backend no longer serves it the cloud
    @Published fileprivate(set) var updateRequired = false { didSet { updateGate() } }
    /// Opening the checkout page (month / year) or the customer portal (portal)
    @Published private(set) var billingBusy: String?
    @Published var billingError: String?
    /// Just paid, waiting for the backend to confirm (the webhook may arrive a few seconds late)
    @Published private(set) var confirmingPayment = false
    /// Plan simulation (test builds only): the UI follows the simulated plan, and the backend's real plan is kept in realPlan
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
    /// Bring windows forward after a successful sign-in or payment (turned off in the debug commands --auth-test, --plan-test)
    var showWindows = true
    /// Opens the checkout page or customer portal in the browser (debug commands swap this for just recording it)
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Provided by AppDelegate: true while recording / cleaning up. No windows pop up then; they wait until idle
    var isBusy: () -> Bool = { false }
    /// Provided by AppDelegate: a gentle one-line note on the bottom pill (trial nearly over). No window
    var showNote: (String) -> Void = { _ in }

    private init() {
        if signedIn, let data = UserDefaults.standard.data(forKey: Self.userKey) {
            user = try? JSONDecoder().decode(User.self, from: data)
        }
        Contribute.markExistingAccount(user?.id)   // First launch after updating to this version: the account signed in now is an existing user, so "Help improve" needs no notice
        Contribute.accountChanged(to: user?.id)   // "Help improve" records consent and uploads per account
        if signedIn, let data = UserDefaults.standard.data(forKey: Self.planKey) {
            plan = try? JSONDecoder().decode(Plan.self, from: data)
        }
        updateGate()
    }

    /// Called at launch: checks the sign-in state and plan once; if the app stays open, once a day after that (each check restarts the 180 days)
    func start() {
        loadToken()   // Reads the token in the background; once read, checks the plan and reports usage that didn't get reported last time (tokenLoaded)
        // When the screen unlocks: read the keychain again if it couldn't be read last time
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if Account.shared.tokenReadFailed { Account.shared.loadToken() } }
        }
        // Check once a day; every half hour when the stored plan is Free (see refreshIfFreeStale)
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { _ in
            MainActor.assumeIsolated {
                Account.shared.refresh()
                Account.shared.refreshIfFreeStale(maxAge: 25 * 60)
            }
        }
        // Back to the app from the payment page or customer portal: refresh the plan
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Account.shared.appBecameActive() }
        }
    }

    private var tokenRetry: Timer?

    /// Reads the token from the keychain in the background (not on the main thread at launch:
    /// with mismatched access rules the system may show a prompt and block)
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
                // No account info stored locally, yet there's a token (signed in with an older version): treat as signed in, and /me fills in the info
                signedIn = true
            }
            refresh(force: true)
            flushUsage()   // Usage that didn't get reported last time
        case .none:
            tokenReadFailed = false
            if signedIn { clear() }   // Account info still there but the token is gone: treat as signed out
            if needsSignIn { Task { await probeSignInService() } }
        case .failed:
            // Couldn't read it: treat as signed in for now, not as signed out (read again after 30 seconds or after the screen unlocks)
            tokenReadFailed = true
            tokenRetry = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
                MainActor.assumeIsolated { Account.shared.loadToken() }
            }
        }
    }

    /// Whether the sign-in service works: ask /api/auth/me once without a token; 401 = up; 404 (not live yet), 5xx, offline = unreachable.
    /// On 404 the backend itself is reachable (sign-in just isn't on): use the cloud as usual, don't download the on-device model;
    /// offline or on 5xx the cloud won't work either, so download the on-device model in the background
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

    /// Probes again while the sign-in service is unreachable (at most once every 30 seconds):
    /// recovers once online and the endpoint is live, no app restart needed
    func reprobeSignInIfDown() {
        guard signInServiceDown, !signedIn, Date().timeIntervalSince(lastProbe) > 30 else { return }
        Task { await probeSignInService() }
    }

    // MARK: Usage (the trial's 5,000 words)

    /// Unreported usage: stored per account (pendingUsage.<account id>). All accounts used to share one queue,
    /// so entries queued offline or left after a 401 got reported under the next account to sign in on this Mac, using up someone else's trial words
    nonisolated static let legacyPendingUsageKey = "pendingUsage"
    nonisolated static func pendingUsageKey(_ userID: String) -> String { "pendingUsage." + userID }
    private var pendingKey: String? { user.map { Self.pendingUsageKey($0.id) } }

    /// A recording transcribed in the cloud finished: report it to the backend (deduplicated by recording,
    /// so reporting again doesn't count twice). The plan in the reply is applied right away (trial words left).
    /// On failure (offline, 5xx, rate limiting), keep it and report after the next recording or launch; drop it if the backend refuses it (4xx)
    func reportUsage(recording: String, words: Int, seconds: Double, polished: Bool) {
        guard Features.account, signedIn, plan != nil else { return }
        if simulation != nil { simulateUsage(words: words); return }   // Simulating: count the words locally, don't report them to the backend
        guard let key = pendingKey else { return }
        var pending = UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []
        pending.removeAll { $0["recording"] as? String == recording }
        pending.append(["recording": recording, "words": words, "seconds": (seconds * 10).rounded() / 10, "polished": polished])
        UserDefaults.standard.set(Array(pending.suffix(50)), forKey: key)
        flushUsage()
    }

    private var flushing = false

    /// Reports this account's unreported usage (one entry at a time, in order). Stops if the account changes midway (signed out, someone else signed in)
    func flushUsage() {
        UserDefaults.standard.removeObject(forKey: Self.legacyPendingUsageKey)   // The shared queue of older versions: no telling whose it is, so drop it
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
                    drop()   // The backend refuses it (bad parameters, no such endpoint): reporting again won't help
                } catch {
                    return   // Offline, 5xx, rate limited, sign-in needed: keep it for next time
                }
            }
        }
    }

    // MARK: Saying clearly when switching to on-device transcription (DowngradeNotice)

    /// Tells the user the experience changed (once per account): trial over, on-device transcription from this recording on,
    /// no cleanup. Called when the first recording that switched to on-device finishes,
    /// or when "Continue with On-Device Transcription" is clicked on the trial-ended page
    func noteDowngrade() {
        guard Features.account, signedIn, plan?.isFree == true || cloudDenied, let id = user?.id else { return }
        let key = "downgradeNoticeAt." + id
        guard UserDefaults.standard.object(forKey: key) == nil else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        // Paid before and later stopped renewing: don't say "trial ended", use the general "You're now on the free plan"
        let paidBefore = UserDefaults.standard.bool(forKey: "hadPro." + id)
        if showWindows { DowngradeNotice.shared.show(.switched, plan: paidBefore ? nil : plan) }
    }

    /// Still on Free and three days or more since the last notice: remind once more, then never again
    func remindDowngradeIfDue() {
        guard Features.account, signedIn, plan?.isFree == true, let id = user?.id,
              let at = UserDefaults.standard.object(forKey: "downgradeNoticeAt." + id) as? Double,
              Date().timeIntervalSince1970 - at >= 3 * 86_400 else { return }
        let key = "downgradeReminderShown." + id
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        if showWindows { DowngradeNotice.shared.show(.reminder, plan: plan) }
    }

    /// A recording finished (called by AppDelegate): usedLocal — the cloud was wanted, but this recording was transcribed on device (Free)
    func recordingFinished(usedLocal: Bool) {
        if usedLocal { noteDowngrade() }
        remindDowngradeIfDue()
    }

    /// The cloud works again (paid, got a referral month): hide the notice; tell again if the plan goes back to Free later
    private func cloudBack() {
        guard let id = user?.id else { return }
        DowngradeNotice.shared.close()
        for k in ["downgradeNoticeAt.", "downgradeReminderShown.", "freeNoticeShown."] { UserDefaults.standard.removeObject(forKey: k + id) }
    }

    /// The trial is nearly over (80% of the words used, or only two days left):
    /// a gentle note on the pill once (once per account); Home also has a dismissible banner
    private func noteTrialIfNeeded(_ p: Plan) {
        guard p.nearTrialEnd(), let id = user?.id else { return }
        let key = "trialNoteShown." + id
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let text = PlanText.nearEnd(p)
        // Right after recording, the pill is showing "Pasted": wait for it to pass before the note
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { Account.shared.showNote(text) }
    }

    /// Sign-in required: the feature is on and the user isn't signed in yet
    var needsSignIn: Bool { Features.account && !signedIn }

    /// Max seconds for this recording (by plan, see RecordingLimit). nil when the sign-in feature is off,
    /// the user isn't signed in, or the backend hasn't turned billing on (no plan): 60 minutes then
    var recordingLimitSeconds: Int? {
        guard Features.account, signedIn, let p = plan else { return nil }
        if simulation != nil, p.isFree, let s = RecordingLimit.simFreeOverride { return s }   // Plan simulation: a temporarily shorter Free limit, for easier testing
        return p.recordingLimitSeconds
    }

    // MARK: Sign-in

    /// The URL scheme the sign-in page hands the result back to: whatever our own Info.plist registers.
    /// Release build: sayhere; test build (./build.sh test): sayhere-test.
    /// When both the test and release builds claim sayhere://,
    /// macOS hands it only to the one it remembers (on this Mac, the test build since 2026-11-23),
    /// so a sign-in started in the release build would never get its result.
    /// Test builds packaged the old way that still register sayhere keep using sayhere
    static let callbackScheme: String = {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() }
        return schemes.contains("sayhere-test") && !schemes.contains("sayhere") ? "sayhere-test" : "sayhere"
    }()

    /// The sign-in page's address (without parameters)
    static var loginPage: URL {
        let base = Backend.base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: base + "/" + (L.code == "en" ? "" : L.code + "/") + "login/")!
    }

    /// Generates this sign-in's verifier / state (valid for 10 minutes, stored in UserDefaults so
    /// it's still readable when the callback URL relaunches the app), and returns the URL to open.
    /// method: google / email; the sign-in page can go straight to that method (ignored if unknown)
    func prepareSignIn(method: String? = nil) -> URL {
        let verifier = Self.randomURLSafe(32), state = Self.randomURLSafe(16)
        UserDefaults.standard.set(["verifier": verifier, "state": state, "at": Date().timeIntervalSince1970], forKey: Self.pendingKey)
        var c = URLComponents(url: Self.loginPage, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "challenge", value: Self.challenge(for: verifier)), URLQueryItem(name: "state", value: state)]
        if let method { c.queryItems?.append(URLQueryItem(name: "method", value: method)) }
        if Self.callbackScheme == "sayhere-test" { c.queryItems?.append(URLQueryItem(name: "app", value: "test")) }   // The page redirects to sayhere-test://
        error = nil
        waiting = true
        return c.url!
    }

    /// Opens the sign-in page in the default browser
    func signIn(method: String? = nil) {
        NSWorkspace.shared.open(prepareSignIn(method: method))
    }

    func cancelSignIn() {
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        waiting = false
    }

    /// Callback URLs: sayhere://auth?code=…&state=… (sign-in), sayhere://account (back from the payment page); sayhere-test://auth in the test build.
    /// Returns whether it's our callback (sign-in callbacks we didn't start, or expired ones, are ignored)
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

    /// Exchanges for a token: when offline or on 5xx, retry twice with the same code (valid for 5 minutes);
    /// on 400 (code expired or already used, or wrong verifier), ask the user to sign in again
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
                    // Back to the app from the browser: if signing in from onboarding,
                    // go back to onboarding (showing "You're signed in"); otherwise show the account page
                    if Onboarding.shared.isShowing { Onboarding.shared.bringToFront() } else { MainWindow.shared.show(.account) }
                }
                return
            } catch Backend.Failure.http(404, _) {
                // Sign-in endpoint not live yet: not "link expired" but the sign-in service being unavailable; keep working as usual for now (the cloud still works)
                signInServiceDown = true
                error = L.t("account.serviceDown2")
                return
            } catch Backend.Failure.http(let status, _) where (400..<500).contains(status) && status != 429 {
                error = L.t("account.expired")
                return
            } catch {
                if attempt == 2 {
                    signInServiceDown = true   // Can't connect (offline, 5xx): the cloud most likely won't work either, so download the on-device model in the background
                    if !Transcriber.modelDownloaded { LocalModel.shared.download() }
                    self.error = L.t("account.serviceDown2")
                    return
                }
                try? await Task.sleep(for: .seconds(Double(attempt + 1)))
            }
        }
    }

    /// The token couldn't be saved to the keychain: works for now, but the next launch needs a new sign-in; tell the user
    private func keychainSaveFailed(_ status: OSStatus) {
        whenIdle {
            guard Account.shared.showWindows else { return }
            let a = NSAlert()
            a.messageText = L.t("account.keychainTitle")
            a.informativeText = L.t("account.keychainBody", Int(status))
            a.runModal()
        }
    }

    // MARK: Checking, signing out

    /// Checks the sign-in state and plan (GET /api/auth/me): at most once a day when force is false;
    /// force (launch, opening the account / upgrade page) still waits at least a minute:
    /// switching back and forth between settings pages doesn't need a request each time
    /// Screenshot preview (SAYHERE_PREVIEW_PLAN, see loadPreviewPlan): no backend check (there's no token,
    /// so a check would count as signed out and the previewed plan would be gone)
    nonisolated(unsafe) static var previewing = false

    func refresh(force: Bool = false) {
        guard signedIn, !tokenReadFailed, !Self.previewing else { return }   // The keychain can't read the token: don't ask yet (asking without a token would count as signed out)
        let last = UserDefaults.standard.double(forKey: Self.checkedKey)
        guard Date().timeIntervalSince1970 - last > (force ? 60 : 86_400) else { return }
        Task { await fetchMe() }
    }

    /// When the stored plan says no cloud (Free, 402), check with the backend more often than usual: someone who paid on the web or on another Mac
    /// gets the cloud back within minutes instead of waiting for the daily check. Called on starting a recording,
    /// app activation and by the half-hour timer (without waiting for the result; this recording goes by the current plan)
    func refreshIfFreeStale(maxAge: Double = 120) {
        guard Features.account, signedIn, !tokenReadFailed, simulation == nil, cloudDenied || plan?.cloud == false else { return }
        let last = UserDefaults.standard.double(forKey: Self.checkedKey)
        guard Date().timeIntervalSince1970 - last > maxAge else { return }
        Task { await fetchMe() }
    }

    /// Checks right away (however recently the last check was). Returns whether a result came back
    @discardableResult
    func fetchMe() async -> Bool {
        guard signedIn, !tokenReadFailed else { return false }
        // Read the token ourselves first: if it can't be read (keychain locked, access rules mismatched),
        // don't send. The backend answers a request without a token with 401 signed_out,
        // which below would count as signing out and sign the user out
        let token: String
        switch AuthToken.load() {
        case .token(let t): token = t
        case .none: clear(); return false   // The token really is gone: treat as signed out
        case .failed: tokenLoaded(.failed(0)); return false   // Read again in a while
        }
        do {
            let obj = try await Backend.request("api/auth/me", method: "GET", timeout: 10, token: token)
            // The token changed while asking (signed out and signed in to another account): this reply is for the previous token, don't use it
            guard AuthToken.read() == token else { return false }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.checkedKey)
            let u = Self.user(from: obj["user"])
            if let u { setUser(u) }
            contributeDefault(obj["contrib_default"])
            isAdmin = (u?.isAdmin == true)   // Recomputed on every /me: removal from the list takes effect on the next check, no new sign-in needed
            setPlan(obj["plan"])   // While simulating, this only updates realPlan (see setPlan), which ending the simulation below needs
            if !Features.planSimulator, simulation != nil { endSimulation() }   // No longer an admin: end the simulation and resume usage reporting
            return true
        } catch Backend.Failure.http(401, let body) where body.contains("signed_out") {
            // Asked with the token and the backend says signed out (signed out elsewhere, expired): only then clear it
            guard AuthToken.read() == token else { return false }   // A new token came in meanwhile: leave it alone
            clear()
            whenIdle { Onboarding.shared.showSignIn() }   // Sign-in required: back to sign-in
            return false
        } catch {
            return false   // Offline, 5xx, rate limited: not a sign-out, check again next time
        }
    }

    /// Signs out: tells the backend (without waiting for the result); the local token is deleted either way.
    /// Not while deleting the account (the button is disabled too): signing out then would leave no way to check the deletion's result
    func signOut() {
        guard !deletingAccount else { return }
        if let token = AuthToken.read() {
            Task.detached { _ = try? await Backend.request("api/auth/logout", body: [:], timeout: 10, token: token) }
        }
        clear()
    }

    /// Result of deleting the account. deleted: the backend replied "deleted". failed:
    /// not deleted (offline, backend error), the account is still there, can try again.
    /// unknown: the request went out but no reply came, and this Mac's sign-in has since become invalid
    /// — can't tell whether the account was deleted or the session just ended
    /// (e.g. "Sign out of all devices" was clicked on the website's account page meanwhile).
    /// Then we can't say "deleted": the subscription may still be charging
    enum DeleteOutcome { case deleted, failed, unknown }

    /// Deletes the account: the backend immediately deletes the account and everything linked to it,
    /// which can't be undone; on success this Mac signs out.
    func deleteAccount() async -> DeleteOutcome {
        guard !deletingAccount else { return .failed }   // Already deleting (after leaving the page and coming back, the button state comes from deletingAccount; this is a second guard)
        // Use the token and account from the moment "Delete" was clicked all the way through, never re-read midway:
        // deletion takes minutes, and meanwhile this Mac may be signed out by "Sign out of all devices" elsewhere
        // and another account signed in — later requests must never carry that account's
        // token and delete it, and the wrap-up after success mustn't land on it either
        guard signedIn, let token = AuthToken.read() else {
            deleteFailed = signedIn   // Signed in but the token can't be read (keychain locked): not deleted, and that has to be said
            return .failed
        }
        let id = user?.id
        // Still the sign-in from when "Delete" was clicked: compare only the token (switching accounts
        // always changes the token; user may only now be arriving from /me, so it can't be compared)
        let same = { AuthToken.read() == token }
        deletingAccount = true
        deletingToken = token
        deleteFailed = false
        // Signed out midway (clear releases "deleting" so whoever signs in next isn't locked),
        // or someone else started deleting their own: only clear our own share
        defer { if deletingToken == token { deletingToken = nil; deletingAccount = false } }
        // Not deleted. Still the same sign-in: leave a "couldn't delete" note. No longer (signed out,
        // someone else signed in): that note mustn't appear on someone else's account page,
        // and this Mac can't see that account anymore → unknown (the message includes that account's email)
        let fail = { [self] () -> DeleteOutcome in
            guard same() else { return .unknown }
            deleteFailed = true
            return .failed
        }
        // "Help improve": some recordings this Mac shared aren't tied to an account on the backend
        // (the token wasn't recognized then), and can only be deleted by this Mac's contributor IDs.
        // Done first, while still signed in and the IDs still exist: once the account is
        // deleted and this Mac signs out, the IDs change and those can never be reached again.
        // Delete only by this Mac's IDs (no token, quick); the rest under the account is deleted by step 0 of the backend's account deletion.
        // Unfinished or offline doesn't stop what follows: this Mac's remaining IDs are tried again after a successful deletion (afterDeleted)
        if Features.contribute { _ = try? await Contribute.deleteShared(accountWide: false) }
        // The backend runs for at most 300 seconds per call. Accounts that shared many recordings may not finish in one call:
        // the backend returns 503 not_done, and sending the same request again continues
        let maxAttempts = 6
        for _ in 0..<maxAttempts {
            // This Mac is no longer the sign-in from when "Delete" was clicked (signed out,
            // or switched accounts): don't send again, and we can't tell whether it was deleted either
            guard same() else { return .unknown }
            do {
                _ = try await Backend.request("api/account/delete", body: ["confirm": "delete"], timeout: 320, token: token)
            } catch let e as Backend.Failure where e.status == 503 && e.code == "not_done" {
                continue   // Not finished yet: send again; if still not done after maxAttempts sends, fall through past the loop as not deleted
            } catch let e as Backend.Failure where e.status == 401 {
                // The backend no longer accepts this token: the account is gone (deleted last time but the reply was lost),
                // or the session was ended elsewhere — the backend replies the same either way.
                // Check once so this Mac goes back to sign-in (a 401 from /me clears the local token);
                // if the check fails and this Mac is still signed in, treat it as not deleted
                _ = await fetchMe()
                return same() && signedIn ? fail() : .unknown
            } catch Backend.Failure.http {
                return fail()   // The backend says it wasn't deleted
            } catch {
                // No readable reply (timeout, offline): the backend may or may not have finished. If still signed in, ask once "am I still signed in":
                // got an answer (the account is still there), or no answer but this Mac is still signed in: not deleted, can try again.
                // This Mac is no longer signed in (the backend says the token is invalid):
                // a deleted account and "session ended elsewhere" get the same reply, can't tell → unknown
                if same(), signedIn {
                    _ = await fetchMe()
                    if same(), signedIn { return fail() }
                }
                return .unknown
            }
            // The backend replied 200: deleted. The local wrap-up happens only if it's still the same sign-in
            // (account switched meanwhile: leave that account's things alone, only clear the deleted account's marks)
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

    /// Local wrap-up after the account is deleted: recordings this Mac shared, and the marks stored per account
    private func afterDeleted(_ id: String?) async {
        // No token: the account is gone, so its token is useless; delete only this Mac's unfinished IDs (no request if there are none)
        if Features.contribute { _ = try? await Contribute.deleteShared(accountWide: false) }
        forgetMarks(of: id)
    }

    /// The marks stored locally per account (whether notices were shown, unreported usage)
    private func forgetMarks(of id: String?) {
        guard let id else { return }
        for k in ["trialNoteShown.", "freeNoticeShown.", "downgradeNoticeAt.", "downgradeReminderShown.", "banner.trialNearEnd.", "hadPro."] {
            UserDefaults.standard.removeObject(forKey: k + id)
        }
        UserDefaults.standard.removeObject(forKey: Self.pendingUsageKey(id))   // Unreported usage: the account is gone, no need to report it
    }

    private func clear() {
        // Signing out during plan simulation (test builds): the simulation ends too,
        // without leaving the red tag or carrying the last account's plan over to the next person
        if simulation != nil {
            simulation = nil
            realPlan = nil
            SimRouting.cloudViaSite = false
            updateRequired = realUpdateRequired
            DowngradeNotice.shared.close()
        }
        // This account's unreported usage stays per account (pendingUsage.<id>):
        // the same person reports it on the next sign-in, and someone else signing in won't be charged for it
        AuthToken.delete()
        for k in [Self.userKey, Self.planKey, Self.checkedKey] { UserDefaults.standard.removeObject(forKey: k) }
        signedIn = false
        deleteFailed = false
        // The sign-in being deleted was signed out: release "deleting" (that deletion will notice the token changed and stop)
        deletingAccount = false
        deletingToken = nil
        isAdmin = false   // Signed out: no longer an admin (the plan simulator closes with it)
        user = nil
        Contribute.accountChanged(to: nil)   // "Help improve" takes a new ID; nothing not yet uploaded gets uploaded, and the upload in progress stops
        plan = nil
        cloudDenied = false
        deniedPlan = nil
    }

    /// "Help improve": whether the backend lets this account be on by default (see Contribute.defaultOn:
    /// whether the switch in onboarding and Settings starts out on)
    private func contributeDefault(_ value: Any?) {
        Contribute.serverDefaultChanged(value as? String)
    }

    private func setUser(_ u: User) {
        user = u
        Contribute.accountChanged(to: u.id)   // Account switched: "Help improve" takes a new ID, and the previous account's pending uploads are dropped
        if let data = try? JSONEncoder().encode(u) { UserDefaults.standard.set(data, forKey: Self.userKey) }
    }

    /// Stores the plan from the backend. No plan while the backend hasn't turned billing on: everything as before (no cloud block, no plan shown)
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
        // Simulating: keep the backend's real plan aside; the UI keeps showing the simulated one (swapped back on "Back to Real State")
        if simulation != nil { realPlan = p; return }
        applyPlan(p)
    }

    /// Applies a plan: prepare on-device transcription when Free, note when the trial is nearly over,
    /// hide the downgrade notice when the cloud is back… (both real and simulated plans go through here)
    fileprivate func applyPlan(_ p: Plan) {
        let was = plan
        plan = p
        // After a 402: if /me says the cloud is allowed, use it again (even when the plan looks unchanged:
        // right after paying, the transcription endpoint may still cache the old plan and have returned one 402).
        // But not right away: wait a while after the 402 (denialHoldSeconds), since the transcription
        // endpoint will most likely still return 402 then, rather than every recording trying in vain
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

    // MARK: The backend blocking the cloud (401 / 402 / 426)

    /// Called by Backend on a 401 / 402 / 426 from /api/stt-token, /api/polish, the payment or referral endpoints. token: the token that request carried
    func rejected(status: Int, error code: String?, token: String?) {
        switch status {
        case 401 where code == "sign_in_required":
            guard Features.account else { return }
            // Invalid token (signed out elsewhere, expired): delete it. Only the token that request carried:
            // a new token from a sign-in meanwhile mustn't be deleted by an old request's 401
            if signedIn, token != nil, AuthToken.read() == token { clear() }
            guard !signedIn else { return }
            whenIdle { Onboarding.shared.showSignIn() }
        case 402 where code == "plan_required":
            guard Features.account, signedIn, !cloudDenied else { return }
            deniedPlan = plan
            deniedAt = Date()
            cloudDenied = true
            // Check /me first: only if it also says no cloud, treat as Free (download the on-device model,
            // show the upgrade page); if it says yes, return to the cloud after a while (see applyPlan)
            Task {
                await fetchMe()
                if plan?.cloud == false { prepareFree() }
            }
        case 426 where code == "update_required":
            guard !updateRequired else { return }
            updateRequired = true
            Updater.shared.checkInBackground()   // If there's a new version, download it in the background; the sidebar shows "Restart to update"
            whenIdle { if Account.shared.showWindows { MainWindow.shared.show() } }
        default:
            break
        }
    }

    /// No cloud (Free): download the on-device transcription model in the background (about 0.6 GB,
    /// with progress), and show the upgrade page the first time (once per account).
    /// Acts only on what the backend just said (/me, 402), not on the last stored plan: the user may already have paid on the web
    private func prepareFree() {
        guard Features.account else { return }
        if !Transcriber.modelDownloaded { LocalModel.shared.download() }
        guard let id = user?.id else { return }
        let key = "freeNoticeShown." + id
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        whenIdle {
            // While onboarding is open (just signed in), don't show it yet and don't mark it as shown: show it the next time Free is known
            guard Account.shared.showWindows, !Onboarding.shared.isShowing else { return }
            UserDefaults.standard.set(true, forKey: key)
            MainWindow.shared.show(.upgrade)
        }
    }

    /// Onboarding closed: only now show the upgrade page to someone who just signed in
    /// during onboarding and is on Free (it wasn't shown while onboarding was open)
    func onboardingClosed() {
        guard Features.account, signedIn, cloudDenied || plan?.cloud == false else { return }
        DispatchQueue.main.async { Account.shared.prepareFree() }
    }

    /// The gate read by transcription and cleanup code off the main thread
    private func updateGate() {
        CloudGate.block = updateRequired ? .update
            : !Features.account ? .none
            : !signedIn ? (signInServiceDown ? .none : .signIn)   // Sign-in service unreachable: try the cloud as usual (a backend without sign-in doesn't require it)
            : (cloudDenied || plan?.cloud == false) ? .plan
            : .none
    }

    /// While recording / cleaning up, hold windows back; show them once idle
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

    // MARK: Payment, subscription management (both in the browser)

    /// Upgrade: get a checkout page (monthly / yearly) and open it in the browser.
    /// With an existing subscription (including one whose charge failed and is being retried), open the customer portal instead
    /// Returns whether a payment page actually opened (checkout page or customer portal):
    /// false on 401, while busy, or on error (onboarding uses it to decide whether to close)
    @discardableResult
    func checkout(_ interval: String) async -> Bool {
        guard billingBusy == nil else { return false }   // Double click: open only one checkout page
        billingBusy = interval
        billingError = nil
        defer { billingBusy = nil }
        do {
            let obj = try await Backend.request("api/billing/checkout", body: ["interval": interval, "locale": L.code], timeout: 20)
            guard let s = obj["url"] as? String, let url = URL(string: s) else { throw Backend.Failure.badResponse }
            openBilling(url)
            return true
        } catch Backend.Failure.http(409, _) {
            return await openPortal()   // Already subscribed: open the customer portal instead (still counts as busy with this one)
        } catch Backend.Failure.http(401, _) {
            return false   // Handled in one place (rejected): back to sign-in
        } catch {
            billingError = L.t("plan.billingFailed")
            return false
        }
    }

    /// Manage subscription: Stripe's customer portal (switch monthly / yearly, cancel,
    /// change card, invoices). A double click opens only one; returns whether it opened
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

    /// The app came back to the foreground: refresh the plan if the checkout page / customer portal was just opened
    private func appBecameActive() {
        guard awaitingBilling else { refreshIfFreeStale(); reprobeSignInIfDown(); return }
        refreshAfterPayment(paid: false)
    }

    /// After paying (or changing the subscription in the customer portal): refresh the plan right away.
    /// The webhook may arrive a few seconds after the redirect back, so if nothing changed, check twice more a bit later.
    /// paid: redirected back from the "payment succeeded" page (sayhere://account),
    /// so show "Confirming your payment…"; not shown when just switching back to the app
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

    // MARK: Referrals

    /// Whether a referral code can be entered manually: the backend's referral.can_claim (no referrer, account under 7 days old).
    /// When older backends lack this field, the account's creation time is worked back from the trial end (a 14-day trial).
    /// Once entered (successfully, or the backend said it's too late), it's not shown again
    /// Whether a friend's invite code can be entered: per the backend's can_claim (no referrer, signed up under 7 days ago, never paid).
    /// Not after paying; when older backends lack this field, estimate from the plan and trial dates
    var canClaimReferral: Bool {
        guard !UserDefaults.standard.bool(forKey: Self.claimedKey + "." + (user?.id ?? "")) else { return false }
        if let c = plan?.referral?.canClaim { return c }
        if let p = plan, p.subscribed || p.isPro { return false }
        guard let end = plan?.trialEndsAt else { return false }
        let created = end.addingTimeInterval(-14 * 86_400)
        return Date() < created.addingTimeInterval(7 * 86_400)
    }

    /// Enters a friend's referral code. nil on success (referrer attached:
    /// both get credit once 2,000 words are reached or payment starts), otherwise the reason to show the user
    func claimReferral(_ raw: String) async -> String? {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "/").last ?? ""   // The whole link say.here/r/xxxx works too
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
            case (409, "code_full"):   // This code already has 1,000 friends: another code can still be entered, so don't mark it as entered
                return L.t("referral.codeFull")
            case (409, "already_paid"):
                // Already paid: say so, and check with the backend once (can_claim turns false and this row is no longer shown)
                UserDefaults.standard.set(true, forKey: done)
                await fetchMe()
                objectWillChange.send()
                return L.t("referral.subscribed")
            case (409, _):
                // Other 409s (already paying, etc.): check with the backend once and give the reason by the refreshed plan; don't show this row again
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

    // MARK: Student / educator verification

    /// The code was sent: to which address, after how many seconds it can be resent, for how many seconds it's valid
    struct EduSent: Equatable { var email: String; var resendIn: Int; var expiresIn: Int }
    /// Failed: one sentence to show the user; retryIn: seconds to wait before sending again;
    /// restart: the code is void (expired / too many wrong tries), send a new one
    struct EduFailure: Error, Equatable { var message: String; var retryIn: Int? = nil; var restart = false }

    /// Sends a code to the school email (role: student / educator)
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
            case (404, _), (503, _): return .failure(EduFailure(message: L.t("edu.err.unavailable")))   // Billing not on / email sending not set up yet
            case (500...599, _): return .failure(EduFailure(message: L.t("edu.err.sendRetry")))         // 502 upstream: the email wasn't sent, can try again
            default: return .failure(EduFailure(message: L.t("edu.err.sendFailed")))
            }
        } catch {
            return .failure(EduFailure(message: L.t("edu.err.sendFailed")))
        }
    }

    /// Enters the code. nil on success (the plan now has discount, and checkout discounts automatically)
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
            case (404, _), (500...599, _): return EduFailure(message: L.t("edu.err.unavailable"))   // Backend error (e.g. database not ready): not a network problem
            default: return EduFailure(message: L.t("edu.err.verifyFailed"))
            }
        } catch {
            return EduFailure(message: L.t("edu.err.verifyFailed"))
        }
    }

    // MARK: Debugging

    /// For debug commands only (--main-preview screenshots): no network, just puts in an account and plan
    /// Screenshot preview (--onboarding-preview --service-down): treat the sign-in service as unreachable
    func debugServiceDown(_ down: Bool) { signInServiceDown = down }

    func debugLoad(user u: User?, plan p: Plan?, cloudDenied denied: Bool = false, updateRequired update: Bool = false) {
        user = u
        signedIn = u != nil
        plan = p
        cloudDenied = denied
        updateRequired = update
    }

    // MARK: Utilities

    static func user(from any: Any?) -> User? {
        guard let dict = any as? [String: Any], JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(User.self, from: data)
    }

    /// Backend times are JS toISOString (with milliseconds)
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

// MARK: - Plan simulation (admin accounts / test builds, see Features.planSimulator, PlanSimulator.swift)

extension Account {
    /// The simulated cases
    enum Simulation: String, CaseIterable {
        case trialFull, trial80, trialLastWord, trialTwoDays, endedTime, endedWords, free, proMonth, proYear, paymentFailed, referralCredit, updateRequired
    }

    /// Pretends locally that /me returned this kind of plan (the backend is unchanged).
    /// Each pick clears all the "show only once" marks, so this time's notices show up again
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
        // The per-recording limit follows the backend's (whichever A/B group it's in);
        // to try a shorter Free limit, change it separately on the simulator page
        sim.freeRecordingSeconds = realPlan?.freeRecordingSeconds
        sim.proRecordingSeconds = realPlan?.proRecordingSeconds
        applyPlan(sim)
    }

    /// Back to the real state: swap back to the backend's plan and check with the backend once more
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

    /// A recording finished while simulating: add its words locally; once the limit is reached, become Free just as the backend would (ended by words)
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
        // Whether a friend's code can be entered follows the simulated dates (14-day trial;
        // signed up under 7 days ago = over 7 days of trial left), not the real account's:
        // after the real account has paid, the backend says no, but simulating "trial just started" should still look like a new account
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
        case .referralCredit:   // 2 successful invites: on trial, with $30 credit in the account (taken off the first bill when subscribing)
            var p = trial(daysLeft: 9.5, used: 2400)
            p.referral?.friends = 2; p.referral?.creditCents = 3000; p.referral?.creditLeftCents = 3000
            return p
        case .updateRequired: return real ?? trial(daysLeft: 9.5, used: 1800)
        }
    }
}

/// While simulating, cloud transcription and cleanup go to the production site say.here (preview deployments
/// don't have the transcription service's keys; production hasn't turned billing on, so plans don't matter).
/// Backend isn't on the main thread and reads this
enum SimRouting {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var on = false
    static var cloudViaSite: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }
}

/// Whether the cloud (transcription, cleanup) can be used now. Account updates it on the main thread;
/// transcription and cleanup code off the main thread reads this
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

/// The sign-in token, stored in the keychain (this Mac only, not synced to iCloud).
/// Backend reads it for every request, so it's cached in memory after the first read
enum AuthToken {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: String??
    /// When running the built executable directly (debug commands, no bundle id), use a separate entry and don't touch the installed app's sign-in
    private static var service: String { (Bundle.main.bundleIdentifier ?? "here.say.mac.debug") + ".session" }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "token"]
    }

    enum ReadResult { case token(String), none, failed(OSStatus) }

    /// Reads the keychain. Not found = signed out (remembered); other errors (keychain locked,
    /// access rules mismatched after re-signing) = unreadable this time,
    /// not remembered, read again next time (otherwise this run would keep treating the user as signed out)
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

    /// Stores the token; returns the keychain's result. If it can't be stored,
    /// it's still kept in memory (this run works as usual), and the caller tells the user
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
