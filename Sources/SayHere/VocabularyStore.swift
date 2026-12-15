import AppKit
import CryptoKit
import Foundation
import Security

/// 词表（四张表：词、自动学到的、删过的、见过一次的）加密存放，不再明文放在 UserDefaults 里：
/// 以前 `defaults read here.say.mac vocabulary` 就能整份读走，别的软件的“导入”也正是这么读的。
/// - 文件：~/Library/Application Support/SayHere/vocabulary.<bundle id>.enc，内容是 AES-GCM（CryptoKit）加密的 JSON，
///   文件头 4 个字节 "SHV1"，之后是 nonce + 密文 + 校验；
/// - 钥匙：256 位随机数，存在钥匙串里（服务名 <bundle id>.vocabulary）。和登录令牌（Account.swift 的 AuthToken）一样，
///   是旧式登录钥匙串里的通用密码项：我们的 App 自己建的项，自己读不弹框；别的 App 来读，系统会弹框问用户；
/// - 正式版（here.say.mac）和测试版（here.say.mac.test）共用 Application Support/SayHere 这个文件夹，
///   但文件名和钥匙串服务名都带 bundle id：各用各的钥匙、各的文件，各自从自己的 UserDefaults 域迁移；
/// - 命令行调试版（.build/debug/SayHere）没有 bundle id，每次编译都重新 ad-hoc 签名，钥匙串项每编一次都要弹框：
///   钥匙改放在文件旁边的 vocabulary.debug.key（只给调试版用，没有加密保护的意义）。
///   调试时可以用环境变量 SAYHERE_VOCAB_DIR 换个文件夹（只对调试版有效）。
/// 读一次进内存（加锁），之后读都是内存里的；改的时候同步写回文件。
///
/// 迁移：每次启动第一次读的时候，看 UserDefaults 里还有没有那四个明文的键（老版本留下的，或者旧版 / 调试代码又写回来的），
/// 有就并进加密文件（已有的词不动，明文里多出来的接在后面），写成功之后删掉明文的键。
final class VocabularyStore: @unchecked Sendable {
    struct Lists: Codable, Equatable {
        var terms: [String] = []
        var auto: [String] = []
        /// 撤销过、从词表里删掉过的学到的词（小写）：再改对时先问，不自动加（Vocabulary.rejected）。
        /// 0.6.0、0.6.1 是“先问、点了才加”，那两版不读也不写它；更早的版本记下的照样算
        var rejected: [String] = []
        var seenOnce: [String] = []
        /// 输入框还在跟踪时学到、还没定下来的词（CorrectionLearner）：不交给识别；跟踪结算时还成立才去掉这个标记。
        /// 存在文件里：App 崩了 / 被强制退出时它们还标着，下次读文件时拿掉（见 load）
        var tentative: [String] = []

        init(terms: [String] = [], auto: [String] = [], rejected: [String] = [], seenOnce: [String] = [], tentative: [String] = []) {
            self.terms = terms
            self.auto = auto
            self.rejected = rejected
            self.seenOnce = seenOnce
            self.tentative = tentative
        }

        /// 以后加字段时旧文件照样读得出来
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            terms = try c.decodeIfPresent([String].self, forKey: .terms) ?? []
            auto = try c.decodeIfPresent([String].self, forKey: .auto) ?? []
            rejected = try c.decodeIfPresent([String].self, forKey: .rejected) ?? []
            seenOnce = try c.decodeIfPresent([String].self, forKey: .seenOnce) ?? []
            tentative = try c.decodeIfPresent([String].self, forKey: .tentative) ?? []
        }

        var isEmpty: Bool { terms.isEmpty && auto.isEmpty && rejected.isEmpty && seenOnce.isEmpty && tentative.isEmpty }

        /// 上次运行留下的“还没定下来”的学到的词（跟踪中 App 崩了 / 被强制退出）：从词表拿掉，标记清空。手动加过的（不在 auto 里）不动
        func droppingLeftoverTentative() -> Lists {
            guard !tentative.isEmpty else { return self }
            var out = self
            let leftover = Set(tentative)
            out.terms.removeAll { leftover.contains($0) && auto.contains($0) }
            out.auto.removeAll { leftover.contains($0) }
            out.tentative = []
            return out
        }
    }

    /// 钥匙放哪：正式版 / 测试版放钥匙串；命令行调试版放文件
    enum KeySource {
        case keychain(service: String)
        case file(URL)
        /// 只给自测用：钥匙总是拿不到（模拟钥匙串锁着、用户拒绝）
        case unavailableForTesting
    }

    /// 以前明文存在 UserDefaults 里的四个键（vocabularyAutoLearn、vocabularyRememberRemoved 这类开关还留在 UserDefaults）
    static let plainKeys = (terms: "vocabulary", auto: "vocabularyAuto", rejected: "vocabularyRejected", seenOnce: "vocabularySeenOnce")
    static var allPlainKeys: [String] { [plainKeys.terms, plainKeys.auto, plainKeys.rejected, plainKeys.seenOnce] }

    /// 词表改了（主线程上发，同一轮里改几次只发一次）：主窗口收到后重画（见 Prefs.start）
    static let changed = Notification.Name("SayHereVocabularyChanged")

    let file: URL
    let keySource: KeySource
    private let defaults: UserDefaults

    // 状态都由 lock 保护；锁里不做读文件、钥匙串这类可能卡住的事（钥匙串弹框时会一直等），只改内存里的值
    private let lock = NSLock()
    /// 读到的词表（正常的时候）
    private var cache: Lists?
    /// 还没读到（启动时还在读，或者钥匙拿不到）期间加的：读到以后并进去。同时写进 UserDefaults 的明文键暂存，
    /// 退出了也不丢（下次读到时和老版本留下的明文一样并进去、核对写好后删掉）
    private var pending: Lists?
    /// 文件在，但钥匙拿不到（钥匙串锁着、用户在授权框里点了拒绝、钥匙串出错）：不当成空词表，等会儿再试
    private var keyUnavailable = false
    private var loading = false
    private var key: SymmetricKey?
    /// 明文的键已经并进内存里了：下一次写好文件、解密核对一致之后才删
    private var plainFolded = false
    private var notifyPending = false
    private var savePending = false
    /// App 里（preload 之后）：主线程只读内存，读文件、钥匙串、写文件都放到 io 队列；
    /// 命令行（调试命令、自测）不 preload：照旧在调用的线程上同步读写，结果马上就有
    private var background = false
    private let io = DispatchQueue(label: "sayhere.vocabulary.io", qos: .userInitiated)
    private var retryTimer: Timer?
    private var observers: [Any] = []

    private static let magic = Data("SHV1".utf8)
    /// 附加认证数据：密文只认这个用途，拿别处的同一把钥匙加密的东西冒充不了
    private static let aad = Data("SayHere vocabulary v1".utf8)

    init(file: URL, key: KeySource, defaults: UserDefaults = .standard) {
        self.file = file
        self.keySource = key
        self.defaults = defaults
    }

    /// 这个 App 自己的那一份（按 bundle id 分开）
    static func standard() -> VocabularyStore {
        // 和 Storage.appName 是同一个文件夹（正式版、测试版、调试版都在这里，文件名不同）
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SayHere")
        if let id = Bundle.main.bundleIdentifier, !id.isEmpty {
            return VocabularyStore(file: support.appendingPathComponent("vocabulary.\(id).enc"), key: .keychain(service: id + ".vocabulary"))
        }
        // 命令行调试版：钥匙放在文件旁边（只给调试用，见上面的说明）
        let dir = ProcessInfo.processInfo.environment["SAYHERE_VOCAB_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        return VocabularyStore(file: dir.appendingPathComponent("vocabulary.debug.enc"), key: .file(dir.appendingPathComponent("vocabulary.debug.key")))
    }

    /// 调试命令、自检（--learn-check、--cloud-stream……）用的一次性词表：临时文件夹、钥匙放文件、单独的偏好域，
    /// 绝不碰这个 App 真正的词表。进程退出时删掉（removeTemporaries，main.swift 里 atexit 调）
    static func temporary() -> VocabularyStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SayHere-vocab-selftest-\(UUID().uuidString)", isDirectory: true)
        let s = VocabularyStore(file: dir.appendingPathComponent("vocabulary.enc"), key: .file(dir.appendingPathComponent("vocabulary.key")),
                                defaults: MemoryDefaults())
        s.scratch = dir
        claimScratch(dir)
        tempLock.withLock { temporaries.append(s) }
        return s
    }

    // MARK: 自检用完收拾干净

    nonisolated(unsafe) private static var temporaries: [VocabularyStore] = []
    private static let tempLock = NSLock()
    /// 一次性词表的临时文件夹（temporary() 建的才有；它的设置只在内存里，见 MemoryDefaults）
    private var scratch: URL?

    /// 删掉这个一次性词表的文件（不是一次性的什么也不做）
    func removeScratch() {
        guard let dir = scratch else { return }
        flush()
        try? FileManager.default.removeItem(at: dir)
        Self.tempLock.withLock { Self.temporaries.removeAll { $0 === self } }
    }

    /// 删掉这个进程建过、还没删的一次性词表（退出时）
    static func removeTemporaries() {
        for s in tempLock.withLock({ temporaries }) { s.removeScratch() }
    }

    /// 临时文件夹里记下是哪个进程建的（owner.pid）：收拾时只删建它的进程已经不在了的，跑得再久的评测也不会被别的会话删掉
    static func claimScratch(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? "\(getpid())".write(to: dir.appendingPathComponent("owner.pid"), atomically: true, encoding: .utf8)
    }

    /// 建这个临时文件夹的进程号（owner.pid；SayHere-vocab-store-test-<进程号> 从名字里取）
    static func scratchOwner(_ dir: URL) -> Int32? {
        if let s = try? String(contentsOf: dir.appendingPathComponent("owner.pid"), encoding: .utf8), let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return pid
        }
        let name = dir.lastPathComponent
        return name.hasPrefix("SayHere-vocab-store-test-") ? Int32(name.dropFirst("SayHere-vocab-store-test-".count)) : nil
    }

    /// 自检、调试命令的临时文件夹的名字开头
    static let scratchPrefixes = ["SayHere-vocab-selftest-", "SayHere-vocab-store-test-", "sayhere-contrib-check-"]

    /// 以前的版本的自检用过的偏好域的名字开头（现在自检的设置只在内存里，不再建偏好域；以前留下的空文件按这个找出来删）
    static let selfTestPrefixes = ["SayHere.vocab-selftest.", "SayHere.learn-test.", "SayHere.contrib-check.", "SayHere.selftest.",
                                   "SayHere.vocab-store-test"]

    /// 以前的自检留下的：半小时以上没动过的自检偏好域文件（以前清空偏好域后，偏好服务会把空文件写回来）；
    /// 建它的进程已经不在了的临时文件夹（自检被杀掉时来不及删）。没记进程号的老文件夹按半小时没动过算
    static func sweepStaleSelfTests() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-1800)
        func stale(_ url: URL) -> Bool { ((try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date).map { $0 < cutoff } ?? false }
        let prefs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        for name in (try? fm.contentsOfDirectory(atPath: prefs.path)) ?? []
            where name.hasSuffix(".plist") && selfTestPrefixes.contains(where: { name.hasPrefix($0) }) && stale(prefs.appendingPathComponent(name)) {
            try? fm.removeItem(at: prefs.appendingPathComponent(name))   // 没人在用的空域：直接删文件（清空它反而会让偏好服务再写一个空文件）
        }
        let tmp = fm.temporaryDirectory
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where scratchPrefixes.contains(where: { name.hasPrefix($0) }) {
            let dir = tmp.appendingPathComponent(name)
            let gone: Bool
            if let pid = scratchOwner(dir) { gone = pid != getpid() && kill(pid, 0) != 0 && errno == ESRCH } else { gone = stale(dir) }
            if gone { try? fm.removeItem(at: dir) }
        }
    }

    // MARK: 读写

    /// 读。App 里在主线程上调用时只读内存：还没读到就先给已知的部分（暂存的），后台读到后发 changed 通知再画一次
    func read() -> Lists {
        let (now, mustLoad): (Lists?, Bool) = lock.withLock {
            if let cache { return (cache, false) }
            return (nil, !(background && Thread.isMainThread))
        }
        if let now { return now }
        if mustLoad { load(allowUI: true) } else { loadInBackground(allowUI: false) }
        return lock.withLock { cache ?? pending ?? Lists() }
    }

    /// 改一下；真的变了才写文件、发通知。返回有没有变。
    /// 还没读到（还在读、钥匙拿不到）时改的是暂存的那一份，写进明文键先存着，读到以后并进去
    @discardableResult
    func update(_ change: (inout Lists) -> Void) -> Bool {
        // 暂存从明文键里已有的开始（升级后第一次启动、钥匙串又读不到时，老版本的词还在明文键里：不能被新加的覆盖掉）
        let plainNow = hasPlain ? readPlain() : nil
        let result: (changed: Bool, loaded: Bool, snapshot: Lists?) = lock.withLock {
            if var lists = cache {
                let before = lists
                change(&lists)
                guard lists != before else { return (false, true, nil) }
                cache = lists
                return (true, true, nil)
            }
            var lists = pending ?? plainNow ?? Lists()
            let before = lists
            change(&lists)
            guard lists != before else { return (false, false, nil) }
            pending = lists
            return (true, false, lists)
        }
        guard result.changed else { return false }
        if result.loaded {
            scheduleSave()
        } else if let p = result.snapshot {
            writePlain(p)   // 暂存：退出了也不丢
            if !(background && Thread.isMainThread) { load(allowUI: true) } else { loadInBackground(allowUI: false) }
        }
        notifySoon()
        return true
    }

    /// App 启动时调用：之后主线程上不再等文件和钥匙串；先在后台读一次（第一次允许钥匙串弹框，弹框只卡住后台队列）。
    /// 读不到时每分钟、屏幕解锁、电脑醒来时再试（不弹框）
    func preload() {
        lock.withLock { background = true }
        loadInBackground(allowUI: true)
        DispatchQueue.main.async { self.watchForRetry() }
    }

    /// 词表暂时读不到（钥匙串锁着或没允许）：界面上提示，现在加的词先暂存
    var isUnavailable: Bool { lock.withLock { keyUnavailable && cache == nil } }

    /// 用户点了“重试”：再读一次，这次允许钥匙串弹框
    func retry() { loadInBackground(allowUI: true) }

    /// 等排着队的写文件写完（App 退出前调用，最多等 timeout 秒：后台正卡在钥匙串弹框时不能一直等）
    func flush(timeout: Double = 2) {
        let done = DispatchSemaphore(value: 0)
        io.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// 只给自测用：丢掉内存里的，下次读重新从文件 / 钥匙串读（相当于重新启动）
    func dropCacheForTesting() {
        lock.withLock {
            cache = nil
            key = nil
            pending = nil
            keyUnavailable = false
            plainFolded = false
        }
    }

    // MARK: 读文件

    private func loadInBackground(allowUI: Bool) {
        io.async { self.load(allowUI: allowUI) }
    }

    /// 读文件、拿钥匙（不在锁里做），读到了再在锁里换上。同一时间只有一个在读
    private func load(allowUI: Bool) {
        let go: Bool = lock.withLock {
            guard cache == nil, !loading else { return false }
            loading = true
            return true
        }
        guard go else { return }
        var lists = Lists()
        var cleaned = false   // 拿掉了上次留下的“没定下来”的词：要写回文件
        var gotKey: SymmetricKey?
        var ok = true
        if FileManager.default.fileExists(atPath: file.path) {
            switch fetchKey(allowUI: allowUI) {
            case .found(let k):
                gotKey = k
                if let data = try? Data(contentsOf: file), let l = Self.open(data, key: k) {
                    // 读文件只在启动后第一次（或者之前读不到、现在读到了）：文件里还标着“没定下来”的是上次运行留下的
                    lists = l.droppingLeftoverTentative()
                    cleaned = lists != l
                } else {
                    // 文件坏了，或者和钥匙对不上：带时间戳改名留着（不删），从空的开始
                    setAside("can't decrypt")
                }
            case .missing, .badLength:
                // 钥匙串里没有这一项（被删了），或者不是我们写的长度：文件解不开，同样改名留着
                setAside("no key")
            case .unavailable:
                ok = false
            }
        }
        let plain = hasPlain ? readPlain() : nil
        let changed: Bool = lock.withLock {
            loading = false
            guard ok else {
                // 读不到：界面上先显示知道的部分（明文键里的：老版本留下的、之前暂存的，再加上这次运行里暂存的）
                keyUnavailable = true
                if let plain { pending = Self.merge(pending ?? Lists(), plain: plain) }
                return false
            }
            keyUnavailable = false
            if let gotKey { key = gotKey }
            var merged = lists
            // 还没读到时加的（内存里的暂存）和明文的键（暂存的、老版本留下的）都并进来；明文的键等写好、核对过再删
            if let p = pending { merged = Self.merge(merged, plain: p) }
            if let plain { merged = Self.merge(merged, plain: plain); plainFolded = true }
            pending = nil
            cache = merged
            return merged != lists || plain != nil || cleaned
        }
        if !ok {
            DispatchQueue.main.async { self.startRetryTimer() }
            notifySoon()   // 界面上显示“暂时读不到”
            return
        }
        DispatchQueue.main.async { self.stopRetryTimer() }
        if changed { scheduleSave() }
        notifySoon()
    }

    // MARK: 写文件

    /// App 里：放到 io 队列（连着改几次只写最后一版）。命令行：马上同步写
    private func scheduleSave() {
        let bg: Bool = lock.withLock {
            if background { if savePending { return true } ; savePending = true }
            return background
        }
        if bg {
            io.async {
                self.lock.withLock { self.savePending = false }
                self.saveNow()
            }
        } else {
            saveNow()
        }
    }

    private func saveNow() {
        guard let lists = lock.withLock({ cache }) else { return }
        let k = lock.withLock { key } ?? obtainKey()
        guard let k else {
            Diag.log("SayHere vocabulary: no key, keeping changes in memory (plain keys kept)")
            return
        }
        lock.withLock { key = k }
        guard write(lists, key: k) else { return }
        // 明文的键：写好之后用钥匙重新读一遍、解密核对和刚写的一致，才删
        let fold = lock.withLock { plainFolded }
        if fold, let data = try? Data(contentsOf: file), Self.open(data, key: k) == lists {
            deletePlain()
            lock.withLock { plainFolded = false }
        }
    }

    private func write(_ lists: Lists, key k: SymmetricKey) -> Bool {
        do {
            let json = try JSONEncoder().encode(lists)
            let box = try AES.GCM.seal(json, using: k, authenticating: Self.aad)
            guard let combined = box.combined else { return false }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (Self.magic + combined).write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            Diag.log("SayHere vocabulary save: \(error)")
            return false
        }
    }

    static func open(_ data: Data, key: SymmetricKey) -> Lists? {
        guard data.count > magic.count, data.prefix(magic.count) == magic,
              let box = try? AES.GCM.SealedBox(combined: Data(data.dropFirst(magic.count))),
              let plain = try? AES.GCM.open(box, using: key, authenticating: aad) else { return nil }
        return try? JSONDecoder().decode(Lists.self, from: plain)
    }

    /// 解不开的文件改名留着：带时间戳，每次一份，从不自动删（以后找回钥匙还能解）
    private func setAside(_ why: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        var aside = URL(fileURLWithPath: file.path + ".unreadable-" + f.string(from: Date()))
        var n = 1
        while FileManager.default.fileExists(atPath: aside.path) {
            n += 1
            aside = URL(fileURLWithPath: file.path + ".unreadable-" + f.string(from: Date()) + "-\(n)")
        }
        try? FileManager.default.moveItem(at: file, to: aside)
        Diag.log("SayHere vocabulary: \(why), moved \(file.lastPathComponent) aside to \(aside.lastPathComponent)")
    }

    // MARK: 读不到时再试

    private func watchForRetry() {
        guard observers.isEmpty else { return }
        let retry: (Notification) -> Void = { [weak self] _ in
            guard let self, self.lock.withLock({ self.keyUnavailable && self.cache == nil }) else { return }
            self.loadInBackground(allowUI: false)
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil,
                                                                             queue: .main, using: retry))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                           queue: .main, using: retry))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification,
                                                                           object: nil, queue: .main, using: retry))
    }

    private func startRetryTimer() {
        guard retryTimer == nil else { return }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.loadInBackground(allowUI: false) }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    private func stopRetryTimer() {
        retryTimer?.invalidate()
        retryTimer = nil
    }

    // MARK: 明文的键（迁移、暂存）

    private var hasPlain: Bool { Self.allPlainKeys.contains { defaults.object(forKey: $0) != nil } }

    private func readPlain() -> Lists {
        Lists(terms: defaults.stringArray(forKey: Self.plainKeys.terms) ?? [],
              auto: defaults.stringArray(forKey: Self.plainKeys.auto) ?? [],
              rejected: defaults.stringArray(forKey: Self.plainKeys.rejected) ?? [],
              seenOnce: defaults.stringArray(forKey: Self.plainKeys.seenOnce) ?? [])
    }

    /// 暂存（还没读到时的词表）：整份写进明文键（暂存本来就是从明文键里已有的开始的，老版本留下的词也在里面）
    private func writePlain(_ p: Lists) {
        defaults.set(p.terms, forKey: Self.plainKeys.terms)
        defaults.set(p.auto, forKey: Self.plainKeys.auto)
        defaults.set(p.rejected, forKey: Self.plainKeys.rejected)
        defaults.set(p.seenOnce, forKey: Self.plainKeys.seenOnce)
    }

    private func deletePlain() {
        Self.allPlainKeys.forEach { defaults.removeObject(forKey: $0) }
    }

    /// 明文的并进加密的：第一次迁移时加密的是空的，原样搬过来；
    /// 以后又冒出明文的键（装回了旧版又加了词、调试代码写回来的）：已有的词不动，明文里多出来的接在后面
    static func merge(_ base: Lists, plain: Lists) -> Lists {
        if base.isEmpty { return plain }
        var out = base
        var have = Set(base.terms.map { $0.lowercased() })
        var added: [String] = []
        for t in plain.terms where out.terms.count < Vocabulary.maxTerms && have.insert(t.lowercased()).inserted {
            out.terms.append(t)
            added.append(t)
        }
        let plainAuto = Set(plain.auto)
        out.auto += added.filter { plainAuto.contains($0) && !out.auto.contains($0) }
        func union(_ a: [String], _ b: [String], limit: Int) -> [String] {
            var seen = Set<String>()
            return Array((a + b).filter { seen.insert($0).inserted }.suffix(limit))
        }
        out.rejected = union(base.rejected, plain.rejected, limit: 500)
        out.seenOnce = union(base.seenOnce, plain.seenOnce, limit: 200)
        out.tentative = union(base.tentative, plain.tentative, limit: 100).filter { out.terms.contains($0) }
        return out
    }

    // MARK: 钥匙

    private enum KeyState {
        case found(SymmetricKey)
        case missing
        /// 钥匙串里有这一项，但不是 32 字节（不是我们写的钥匙）
        case badLength
        /// 有但拿不到（用户拒绝、钥匙串锁着或出错）：不能新建，否则旧文件就再也解不开了
        case unavailable
    }

    /// allowUI = false：要弹框（解锁钥匙串、授权）时直接失败，不弹（自动重试用）
    private func fetchKey(allowUI: Bool) -> KeyState {
        switch keySource {
        case .keychain(let service):
            var q = Self.keychainQuery(service)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            if !allowUI { q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
            var out: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &out)
            if status == errSecItemNotFound { return .missing }
            guard status == errSecSuccess, let data = out as? Data else {
                Diag.log("SayHere vocabulary keychain read: \(status)")
                return .unavailable
            }
            guard data.count == 32 else { return .badLength }
            return .found(SymmetricKey(data: data))
        case .file(let url):
            guard let data = try? Data(contentsOf: url), data.count == 32 else { return .missing }
            return .found(SymmetricKey(data: data))
        case .unavailableForTesting:
            return .unavailable
        }
    }

    /// 写文件时用（在 io 队列或命令行里）：有就用，没有就新建一把
    private func obtainKey() -> SymmetricKey? {
        switch fetchKey(allowUI: true) {
        case .found(let k): return k
        case .unavailable: return nil
        case .missing, .badLength: break
        }
        let k = SymmetricKey(size: .bits256)
        let data = k.withUnsafeBytes { Data($0) }
        switch keySource {
        case .keychain(let service):
            var q = Self.keychainQuery(service)
            q[kSecValueData as String] = data
            // 不用 ThisDeviceOnly：换新 Mac（迁移助理搬登录钥匙串）时词表跟着走
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            var status = SecItemAdd(q as CFDictionary, nil)
            if status == errSecDuplicateItem {
                // 已经有一项：别的线程刚建好的就用它；长度不对的（解不开任何东西）才换掉它的内容
                switch fetchKey(allowUI: true) {
                case .found(let existing): return existing
                case .badLength:
                    status = SecItemUpdate(Self.keychainQuery(service) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                default: return nil
                }
            }
            guard status == errSecSuccess else {
                Diag.log("SayHere vocabulary keychain save: \(status)")
                return nil
            }
        case .file(let url):
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                Diag.log("SayHere vocabulary key file: \(error)")
                return nil
            }
        case .unavailableForTesting:
            return nil
        }
        return k
    }

    private static func keychainQuery(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "key"]
    }

    /// 只给自测用：删掉钥匙（钥匙串项或钥匙文件）
    func deleteKeyForTesting() {
        lock.withLock {
            switch keySource {
            case .keychain(let service): SecItemDelete(Self.keychainQuery(service) as CFDictionary)
            case .file(let url): try? FileManager.default.removeItem(at: url)
            case .unavailableForTesting: break
            }
            key = nil
        }
    }

    // MARK: 通知

    private func notifySoon() {
        let schedule: Bool = lock.withLock {
            guard !notifyPending else { return false }
            notifyPending = true
            return true
        }
        guard schedule else { return }
        DispatchQueue.main.async {
            self.lock.withLock { self.notifyPending = false }
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
    }
}

// MARK: - 自测

/// 命令行自测（不碰这个 App 自己的词表：用临时文件夹、只在内存里的设置（MemoryDefaults），测完删掉）：
///   SayHere --vocab-store-test [keychain] [留下文件的文件夹]
/// 测：从明文 UserDefaults 迁移（迁完明文的键删掉、开关类的键不动）、“重启”后读回来、文件里看不到明文、
/// 明文的键又冒出来时并进来、钥匙没了时旧文件改名留着、Vocabulary 的 addManual / addLearned / removeLearned / edited 等照旧。
/// 带 keychain：钥匙放钥匙串（服务名 SayHere.vocab-store-test，测完删掉），否则放文件。
/// 要接到 main.swift 里：在 `VocabImportDebug.run(args)` 旁边加一行 `VocabularyStoreDebug.run(args)`
/// 只在内存里的 UserDefaults：自检、调试命令用（换掉学词开关、词表的明文迁移、“帮助改进”的设置）。
/// 不建偏好域、不写 ~/Library/Preferences：以前用一次性的偏好域，清空之后偏好服务过几秒又写回一个空文件，删不干净
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    private let lock = NSLock()

    init() { super.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func removeObject(forKey key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
    override func set(_ value: Bool, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ url: URL?, forKey key: String) { set(url as Any?, forKey: key) }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func url(forKey key: String) -> URL? { object(forKey: key) as? URL }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { values } }
    override func synchronize() -> Bool { true }
}

enum VocabularyStoreDebug {
    static func run(_ args: [String]) {
        guard args.count >= 2, args[1] == "--vocab-store-test" else { return }
        let useKeychain = args.contains("keychain")
        let keep = args.dropFirst(2).first { $0 != "keychain" }.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let dir = keep ?? FileManager.default.temporaryDirectory.appendingPathComponent("SayHere-vocab-store-test-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let d: UserDefaults = MemoryDefaults()   // 明文迁移那几条要的“旧设置”：只在内存里，不写偏好文件，两个会话同时跑也不互相碰
        let service = "SayHere.vocab-store-test"
        func source(_ name: String) -> VocabularyStore.KeySource {
            useKeychain ? .keychain(service: service + "." + name) : .file(dir.appendingPathComponent(name + ".key"))
        }
        func store(_ name: String) -> VocabularyStore {
            VocabularyStore(file: dir.appendingPathComponent(name + ".enc"), key: source(name), defaults: d)
        }
        var failed = 0
        func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if !ok { failed += 1 }
            print(ok ? "✓" : "✗", name, ok ? "" : detail())
        }

        // 1. 迁移：明文的四个键 → 加密文件，明文的键删掉，开关不动
        let words = ["Zorblax", "Kubernetes", "智谱清言", "Wispr"]
        d.set(words, forKey: plainKeysForTest.terms)
        d.set(["Wispr"], forKey: plainKeysForTest.auto)
        d.set(["cloudx"], forKey: plainKeysForTest.rejected)
        d.set(["quuxly"], forKey: plainKeysForTest.seenOnce)
        d.set(true, forKey: "vocabularyAutoLearn")
        let want = VocabularyStore.Lists(terms: words, auto: ["Wispr"], rejected: ["cloudx"], seenOnce: ["quuxly"])
        let s1 = store("main")
        check(s1.read() == want, "迁移：读到的和明文的一样", "\(s1.read())")
        check(VocabularyStore.allPlainKeys.allSatisfy { d.object(forKey: $0) == nil }, "迁移：明文的四个键删掉了")
        check(d.object(forKey: "vocabularyAutoLearn") as? Bool == true, "迁移：开关类的键还在")
        let data = (try? Data(contentsOf: s1.file)) ?? Data()
        check(data.prefix(4) == Data("SHV1".utf8), "文件：有文件头", "\(data.count) 字节")
        let leaks = (words + ["cloudx", "quuxly"]).filter { w in
            [w.data(using: .utf8), w.data(using: .utf16LittleEndian), w.data(using: .utf16BigEndian)].contains { $0.map { data.range(of: $0) != nil } ?? false }
        }
        check(leaks.isEmpty, "文件：里面找不到任何一个词（UTF-8 / UTF-16）", "\(leaks)")
        let perms = (try? FileManager.default.attributesOfItem(atPath: s1.file.path))?[.posixPermissions] as? Int
        check(perms == 0o600, "文件：权限 600", "\(String(perms ?? 0, radix: 8))")

        // 2. “重启”：新的实例从文件读
        check(store("main").read() == want, "重启后读回来一样")

        // 3. 明文的键又冒出来（旧版 / 调试代码写的）：并进来，已有的不动，然后删掉
        d.set(["Newword", "kubernetes"], forKey: plainKeysForTest.terms)
        d.set(["Newword"], forKey: plainKeysForTest.auto)
        d.set(["cloudx", "zzrej"], forKey: plainKeysForTest.rejected)
        let s3 = store("main")
        let merged = s3.read()
        check(merged.terms == words + ["Newword"] && merged.auto == ["Wispr", "Newword"] && merged.rejected == ["cloudx", "zzrej"]
              && merged.seenOnce == ["quuxly"], "又冒出明文：并进来（重复的不加）", "\(merged)")
        check(VocabularyStore.allPlainKeys.allSatisfy { d.object(forKey: $0) == nil }, "又冒出明文：并完删掉")

        // 4. 改了马上写回文件
        s3.update { $0.terms.append("Zeta") }
        check(store("main").read().terms.last == "Zeta", "改完写回：新实例读得到")

        // 5. 钥匙没了：旧文件改名留着，从空的开始，之后能正常写
        s3.deleteKeyForTesting()
        let s5 = store("main")
        check(s5.read().isEmpty, "钥匙没了：从空的开始")
        func asides() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("main.enc.unreadable-") }
        }
        check(asides().count == 1, "钥匙没了：旧文件带时间戳改名留着", "\(asides())")
        s5.update { $0.terms = ["Again"] }
        check(store("main").read().terms == ["Again"], "钥匙没了之后：新钥匙、新文件能读写")
        store("main").deleteKeyForTesting()
        _ = store("main").read()
        check(asides().count == 2, "又一次钥匙没了：再留一份，前一份不删", "\(asides())")
        store("main").update { $0.terms = ["Base"] }

        // 5b. 钥匙拿不到（钥匙串锁着、点了拒绝）：不当成空的、不改名；这时加的词暂存在明文键里，读到后并进去，核对写好后删明文
        let locked = VocabularyStore(file: dir.appendingPathComponent("main.enc"), key: .unavailableForTesting, defaults: d)
        check(locked.read().isEmpty && locked.isUnavailable, "钥匙拿不到：标成读不到")
        check(FileManager.default.fileExists(atPath: locked.file.path) && asides().count == 2, "钥匙拿不到：文件原样不动")
        locked.update { $0.terms.append("Later") }
        check(locked.read().terms == ["Later"] && d.stringArray(forKey: plainKeysForTest.terms) == ["Later"], "钥匙拿不到：新加的暂存（明文键）")
        let unlocked = store("main")
        check(unlocked.read().terms == ["Base", "Later"], "钥匙拿到了：暂存的并进去", "\(unlocked.read())")
        check(VocabularyStore.allPlainKeys.allSatisfy { d.object(forKey: $0) == nil }, "钥匙拿到了：写好核对后删掉暂存的明文")
        check(store("main").read().terms == ["Base", "Later"], "钥匙拿到了：重启后读回来")

        // 5c. App 里的样子（preload 之后）：主线程上读、改都不碰文件和钥匙串，读写在后台做完
        let bgFile = dir.appendingPathComponent("bg.enc")
        let seed = store("bg")
        seed.update { $0.terms = ["Seed"] }
        let bg = store("bg")
        bg.preload()
        var waited = 0.0
        while bg.read().terms != ["Seed"], waited < 3 { Thread.sleep(forTimeInterval: 0.05); waited += 0.05 }
        check(bg.read().terms == ["Seed"], "后台：preload 之后读到", "\(bg.read())")
        let t0 = Date()
        bg.update { $0.terms.append("Fast") }
        check(Date().timeIntervalSince(t0) < 0.05 && bg.read().terms == ["Seed", "Fast"], "后台：主线程上改马上生效、不等写文件")
        waited = 0
        while store("bg").read().terms != ["Seed", "Fast"], waited < 3 { Thread.sleep(forTimeInterval: 0.05); waited += 0.05 }
        check(store("bg").read().terms == ["Seed", "Fast"], "后台：随后写进文件", "\(bgFile.lastPathComponent)")

        // 6. Vocabulary 的规则照旧（换成临时的词表）
        let api = store("api")
        let original = Vocabulary.store
        Vocabulary.useStoreForTesting(api)
        Vocabulary.addManual(["Alpha", "Beta"])
        check(Vocabulary.terms == ["Alpha", "Beta"], "addManual", "\(Vocabulary.terms)")
        check(Vocabulary.addLearned(["Gamma"]) == ["Gamma"] && Vocabulary.terms == ["Alpha", "Beta", "Gamma"] && Vocabulary.isAuto("Gamma"), "addLearned")
        check(Vocabulary.addLearned(["gamma"]) == ["gamma"] && Vocabulary.terms == ["Alpha", "Beta", "Gamma"],
              "addLearned：已经有了（不分大小写）不重复加，照样算在词表里")
        Vocabulary.terms.removeAll { $0 == "Gamma" }
        Vocabulary.edited()
        check(Vocabulary.terms == ["Alpha", "Beta"] && !Vocabulary.autoTerms.contains("Gamma"), "edited：删掉的词不再标成学到的", "\(Vocabulary.terms)")
        check(Vocabulary.addLearned(["Gamma"]) == ["Gamma"] && Vocabulary.isAuto("Gamma"), "删掉之后还能再加（edited() 不给 before 就不记删过的词）")
        Vocabulary.addManual(["Gamma"])
        check(Vocabulary.terms == ["Alpha", "Beta", "Gamma"] && !Vocabulary.isAuto("Gamma"), "addManual：学到的词手动再加一次，改成手动的")
        let seenFirst = Vocabulary.seenBefore("Delta")
        Vocabulary.noteSeen("delta")
        check(!seenFirst && Vocabulary.seenBefore("DELTA"), "seenBefore / noteSeen（不分大小写）")
        check(Vocabulary.addLearned(["Delta"]) == ["Delta"] && !Vocabulary.seenBefore("Delta"), "addLearned：加进去之后“见过一次”的记录消掉")
        Vocabulary.terms.removeAll { $0 == "Delta" }
        Vocabulary.edited()
        // 词表满了：后加的学到的词不挤掉 protecting 里的（同一次跟踪里先加的）
        let keepLists = Vocabulary.snapshotForTesting()
        Vocabulary.replaceForTesting(.init())
        Vocabulary.terms = (1...299).map { "M\($0)" }
        Vocabulary.addLearned(["Old"])
        let first = Vocabulary.addLearnedTracked(["Epsilon"])
        check(first.added.first?.evicted == "Old" && Vocabulary.terms.last == "Epsilon", "满了：挤掉最旧的学到的词", "\(first.added)")
        let second = Vocabulary.addLearnedTracked(["Zeta"], protecting: ["Epsilon"])
        check(second.added.isEmpty && Vocabulary.terms.last == "Epsilon" && !Vocabulary.has("Zeta"), "protecting：不挤掉同一次先加的，放不下就不加",
              "\(second.added) \(Vocabulary.terms.suffix(2))")
        let third = Vocabulary.addLearnedTracked(["Zeta"])
        check(third.added.first?.evicted == "Epsilon", "不保护时照旧挤掉最旧的学到的词")
        Vocabulary.replaceForTesting(keepLists)
        // 还没定下来的学到的词：标记存在文件里；App 崩了 / 被强制退出后，下次读文件时拿掉（手动加过的不动）
        let crash = store("crash")
        crash.update { $0 = VocabularyStore.Lists(terms: ["Hand", "Wisp", "Kept"], auto: ["Wisp", "Kept"], tentative: ["Wisp", "Hand"]) }
        crash.flush()
        crash.dropCacheForTesting()
        let reopened = crash.read()
        check(reopened.terms == ["Hand", "Kept"] && reopened.auto == ["Kept"] && reopened.tentative.isEmpty,
              "重新打开：上次没定下来的学到的词拿掉，手动的留着，标记清空", "\(reopened)")
        crash.dropCacheForTesting()
        check(crash.read().terms == ["Hand", "Kept"], "拿掉之后写回了文件", "\(crash.read())")
        let saved = Vocabulary.snapshotForTesting()
        Vocabulary.replaceForTesting(.init())
        check(Vocabulary.terms.isEmpty, "replaceForTesting：清空")
        Vocabulary.replaceForTesting(saved)
        api.dropCacheForTesting()
        check(Vocabulary.terms == ["Alpha", "Beta", "Gamma"], "Vocabulary：重启后读回来")
        Vocabulary.useStoreForTesting(original)

        // 收尾：钥匙串项、偏好域、临时文件夹
        if useKeychain { [store("main"), store("api")].forEach { $0.deleteKeyForTesting() } }

        if keep == nil { try? FileManager.default.removeItem(at: dir) } else { print("文件留在", dir.path) }
        print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
        exit(failed == 0 ? 0 : 1)
    }

    private static let plainKeysForTest = VocabularyStore.plainKeys
}
