import AppKit

/// 用户自定义词表：人名、产品名、术语、缩写，每行一个。
/// 交给 Soniox 实时转写的 context.terms，识别时就往这些词上靠。
/// 实测：“Whisper Flow”→“Wispr Flow”、model→modal 都能认对；
/// 代价是读音一样的常用词也会被写成词表里的样子（说 Whisper 也可能写成 Wispr），设置窗口里有提示。
/// 不交给文字整理：实测整理模型拿到词表会把本来对的词也换掉（真说 model 时改成 modal），而 Soniox 认对之后整理会原样保留。
/// 本地 Whisper 不用：它吃提示词容易凭空编内容（见 Transcriber 的 usePromptHints，默认关）。
/// 词表本身（词、学到的、见过一次的）加密存在 Application Support 里，不在 UserDefaults 里（见 VocabularyStore）：
/// 别的软件不能 `defaults read` 一下就整份拿走。开关类的设置（vocabularyAutoLearn 等）还在 UserDefaults
enum Vocabulary {
    static let maxTerms = 300
    static let maxTermLength = 60

    /// 这个 App 自己的那一份（正式版、测试版、命令行调试版各一份）。自测时可以换成临时的（useStoreForTesting）
    nonisolated(unsafe) private(set) static var store = VocabularyStore.standard()

    /// 词表改了（主线程上发）：主窗口靠它重画（以前靠 UserDefaults 的变化通知）
    static var changed: Notification.Name { VocabularyStore.changed }

    /// 启动时在后台先读一次，之后主线程上读不用等钥匙串
    static func preload() { store.preload() }

    /// 词表暂时读不到（钥匙串锁着、没允许 Say Here 读取）：词表页上提示；这时加的词先暂存，读到后并进去
    static var unavailable: Bool { store.isUnavailable }

    /// 词表页上点“重试”：再读一次（允许钥匙串弹框）
    static func retryLoad() { store.retry() }

    static var terms: [String] {
        get { store.read().terms }
        set { store.update { $0.terms = newValue } }
    }

    /// 每行一个词：去掉首尾空白、空行和重复的（不分大小写），太长的截断，最多 maxTerms 个
    static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let t = String(line.trimmingCharacters(in: .whitespaces).prefix(maxTermLength))
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
            if out.count == maxTerms { break }
        }
        return out
    }

    // MARK: 从修改里学到的词（见 CorrectionLearner）

    /// 用户把认错的专有名词改对后，把改对的词加进词表、胶囊上给一个撤销（默认开）。撤销过 / 从词表里删掉过的词改成先问
    static var autoLearn: Bool {
        get { settings.object(forKey: "vocabularyAutoLearn") as? Bool ?? true }
        set { settings.set(newValue, forKey: "vocabularyAutoLearn") }
    }
    /// 开关存在哪：App 里是 UserDefaults.standard；自测换成一次性的（useSettingsForTesting），两个会话同时跑自测、或者 App 正开着，都不互相改到
    nonisolated(unsafe) private(set) static var settings = UserDefaults.standard
    static func useSettingsForTesting(_ d: UserDefaults) { settings = d }

    /// 词表里哪些是从修改里学到的（列表里带个小标记；词表满了先挤掉最旧的这种词）
    private(set) static var autoTerms: [String] {
        get { store.read().auto }
        set { store.update { $0.auto = newValue } }
    }

    /// 被改成过的词（小写）：再有一次改成它才学。按改成的词记，不管原来被认成了什么
    /// （Claude 可能被认成 cloud、Cloud、claud，都算在 Claude 头上）。
    /// 读音相近的中文按“原来的␟改成的”这一对记（见 CorrectionRules.Outcome.pairKeyed）。
    /// 记录一直留到这个词进了词表（按对记的、改成的是这个词的也一起清掉）；加进去之后又被拿掉（接着改了、撤销了），记录放回去
    private static var seenOnce: [String] {
        get { store.read().seenOnce }
        set { store.update { $0.seenOnce = Array(newValue.suffix(200)) } }
    }

    /// 用户撤销过、或者从词表里删掉过的学到的词（小写）：不再自动加，再改对时改成在胶囊上问（点了“加入”才加）。
    /// 用户手动加回去、或者在胶囊上点了“加入”，就不算了
    private static var rejected: [String] {
        get { store.read().rejected }
        set { store.update { $0.rejected = Array(newValue.suffix(500)) } }
    }

    static func wasRejected(_ term: String) -> Bool { rejected.contains(term.lowercased()) }

    static func isAuto(_ term: String) -> Bool { autoTerms.contains(term) }

    /// 词表里有没有这个词（不分大小写）
    static func has(_ term: String) -> Bool {
        let key = term.trimmingCharacters(in: .whitespaces).lowercased()
        return terms.contains { $0.lowercased() == key }
    }

    /// 从修改里学到的词加进词表时改了什么：撤销（removeLearned）照着它原样改回去
    struct LearnedAdd: Equatable {
        var term: String
        /// 词表满了，为了放它挤掉的那个以前学到的词，和它原来在第几个（撤销时放回去）
        var evicted: String?
        var evictedAt = 0
        /// 加之前有“被改成过一次”的记录（加的时候消掉了，撤销时放回去）
        var wasSeen = false
        /// 加之前按对记着的“被改成过一次”（“原来的␟这个词”，加的时候消掉了，撤销时放回去）
        var seenPairs: [String] = []
    }

    /// 把这几个从修改里学到的词加进词表。返回现在确实在词表里的那些（刚加的，和本来就有的）。
    /// 词表满了先挤掉最旧的学到的词，但不挤这一次要加的（不然后加的会把先加的挤出去）；被手动加的词占满了就加不进
    @discardableResult
    static func addLearned(_ raws: [String]) -> [String] { addLearnedTracked(raws).present }

    /// 同 addLearned，另外返回这次真的加进去的词各改了什么（本来就有的不算）：撤销时交给 removeLearned。
    /// protecting：词表满了要挤掉旧的学到的词时，这些也不挤（同一次跟踪里先加的词，见 CorrectionLearner.evaluate）
    static func addLearnedTracked(_ raws: [String], protecting: [String] = []) -> (present: [String], added: [LearnedAdd]) {
        var wanted: [String] = []
        for raw in raws {
            guard let term = parse(raw).first, term == raw.trimmingCharacters(in: .whitespaces) else { continue }
            if !wanted.contains(where: { $0.lowercased() == term.lowercased() }) { wanted.append(term) }
        }
        let keys = Set((wanted + protecting).map { $0.lowercased() })
        var list = terms
        var auto = autoTerms.filter { list.contains($0) }
        let seen = seenOnce
        var present: [String] = []
        var added: [LearnedAdd] = []
        for term in wanted {
            if list.contains(where: { $0.lowercased() == term.lowercased() }) { present.append(term); continue }
            var change = LearnedAdd(term: term, wasSeen: seen.contains(term.lowercased()),
                                    seenPairs: seen.filter { Self.isPair($0, of: term.lowercased()) })
            if list.count >= maxTerms {
                guard let at = list.firstIndex(where: { auto.contains($0) && !keys.contains($0.lowercased()) }) else { continue }
                let oldest = list.remove(at: at)
                auto.removeAll { $0 == oldest }
                change.evicted = oldest
                change.evictedAt = at
            }
            list.append(term)
            auto.append(term)
            present.append(term)
            added.append(change)
        }
        terms = list
        autoTerms = auto
        let done = Set(present.map { $0.lowercased() })
        let cleared = { (k: String) in done.contains(k) || done.contains { isPair(k, of: $0) } }
        if seenOnce.contains(where: cleared) { seenOnce = seenOnce.filter { !cleared($0) } }
        return (present, added)
    }

    /// seenOnce 里按对记的一项（“原来的␟改成的”），改成的是 term（小写）
    private static func isPair(_ key: String, of term: String) -> Bool { key.hasSuffix("\u{1F}" + term) }

    /// 把 addLearnedTracked 加的词原样拿掉（撤销，或者接着改了、那个词已经不成立）：
    /// 只拿还在词表里、还标着“学到的”的（用户手动又加了一次的不动）；当时挤掉的旧词放回原处，“被改成过一次”的记录放回去。
    /// 返回真的拿掉了的词
    @discardableResult
    static func removeLearned(_ changes: [LearnedAdd]) -> [String] {
        var list = terms
        var auto = autoTerms.filter { list.contains($0) }
        var seen = seenOnce
        var removed: [String] = []
        for c in changes.reversed() {   // 后加的先拿：挤掉的词按原来的位置放回
            if let i = list.firstIndex(of: c.term), auto.contains(c.term) {
                list.remove(at: i)
                auto.removeAll { $0 == c.term }
                removed.append(c.term)
            }
            if c.wasSeen, !seen.contains(c.term.lowercased()) { seen.append(c.term.lowercased()) }
            for k in c.seenPairs where !seen.contains(k) { seen.append(k) }
            if let old = c.evicted, list.count < maxTerms, !list.contains(where: { $0.lowercased() == old.lowercased() }) {
                list.insert(old, at: min(c.evictedAt, list.count))
                auto.append(old)
            }
        }
        terms = list
        autoTerms = auto
        if seen != seenOnce { seenOnce = seen }
        return removed.reversed()
    }

    /// 输入框还在跟踪、刚学到的词（CorrectionLearner 设）：还可能被拿掉（只打了一半、改回去了），跟踪结束时还成立才算定下来。
    /// 在词表里照常显示，但先不交给识别（termsForRecognition）。标记和词表存在一起（加密文件里）：
    /// App 崩了 / 被强制退出时还标着的，下次启动读文件时拿掉（VocabularyStore.load），不会变成永久的、也不会被交给识别
    static var tentative: Set<String> {
        get { Set(store.read().tentative) }
        set { store.update { $0.tentative = newValue.sorted() } }
    }

    /// 等词表写进文件（App 退出前）
    static func flush() { store.flush() }

    /// 交给识别的词：词表里的，去掉还没定下来的（开始录下一段时，上一段的跟踪要再过 1 秒才结算完，那时它学到的半个词不能先带上）
    static var termsForRecognition: [String] {
        let skip = tentative
        let all = terms
        return skip.isEmpty ? all : all.filter { !skip.contains($0) }
    }

    /// 用户撤销了这几个学到的词：记下来，以后再改对时先问，不自动加
    static func reject(_ raws: [String]) {
        let keys = raws.map { $0.lowercased() }.filter { !rejected.contains($0) }
        if !keys.isEmpty { rejected += keys }
    }

    /// 用户在胶囊上点了“加入”（以前撤销 / 删掉过的词）：不再算删过
    static func unreject(_ raws: [String]) {
        let keys = Set(raws.map { $0.lowercased() })
        if rejected.contains(where: keys.contains) { rejected = rejected.filter { !keys.contains($0) } }
    }

    /// 用户自己加词。词表满了先挤掉最旧的学到的词（学到的词不该占着位置，让手动的加不进去）；
    /// 加的词本来是学到的，就改成手动的；以前撤销 / 删掉过的也不再算删过
    static func addManual(_ new: [String]) {
        var list = terms
        let newKeys = Set(new.map { $0.lowercased() })
        var auto = autoTerms.filter { !newKeys.contains($0.lowercased()) }
        let have = Set(list.map { $0.lowercased() })
        let fresh = new.filter { !have.contains($0.lowercased()) }
        var overflow = list.count + fresh.count - maxTerms
        while overflow > 0, let oldest = list.first(where: { auto.contains($0) }) {
            list.removeAll { $0 == oldest }
            auto.removeAll { $0 == oldest }
            overflow -= 1
        }
        list = parse((list + fresh).joined(separator: "\n"))
        terms = list
        autoTerms = auto.filter { list.contains($0) }
        unreject(new)
    }

    /// 用户在词表页面改过词表之后调用：已经不在词表里的词，“学到的”标记也去掉。
    /// before：改之前的词表（不给就不记删过的词）。删掉的是学到的词：记下来，以后再改对时先问，不自动加回来；
    /// 删过的词又手动加回来了：不再算删过
    static func edited(before: [String]? = nil) {
        let now = terms
        let auto = autoTerms
        if let before {
            let nowKeys = Set(now.map { $0.lowercased() })
            reject(before.filter { auto.contains($0) && !nowKeys.contains($0.lowercased()) })
            unreject(now.filter { !before.contains($0) })
        }
        autoTerms = auto.filter { now.contains($0) }
    }

    /// 以前有没有被改成过这个词（只看，不记）
    static func seenBefore(_ to: String) -> Bool {
        seenOnce.contains(to.lowercased())
    }

    /// 记下“被改成过这个词”：下一次再改成它就学
    static func noteSeen(_ to: String) {
        let key = to.lowercased()
        if !seenOnce.contains(key) { seenOnce += [key] }
    }

    // MARK: 自测用

    /// 调试命令测学词前后用（以前直接存取 UserDefaults 的 vocabulary / vocabularyAuto / vocabularySeenOnce，
    /// 那几个键现在没用了）：let saved = Vocabulary.snapshotForTesting(); Vocabulary.replaceForTesting(.init()); …; Vocabulary.replaceForTesting(saved)
    static func snapshotForTesting() -> VocabularyStore.Lists { store.read() }
    static func replaceForTesting(_ lists: VocabularyStore.Lists) { store.update { $0 = lists } }
    /// 换成一个临时的词表（自测时不碰这个 App 自己的那一份）
    static func useStoreForTesting(_ s: VocabularyStore) { store = s }
}

/// 本 App 没有主菜单（菜单栏 App），输入框里的 ⌘X / ⌘C / ⌘V / ⌘A / ⌘Z 默认不起作用：这里直接转给当前输入框
enum EditKeys {
    static func handle(_ e: NSEvent, from sender: Any?) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let k = e.charactersIgnoringModifiers?.lowercased() else { return false }
        let sel: Selector?
        switch (mods, k) {
        case (.command, "x"): sel = #selector(NSText.cut(_:))
        case (.command, "c"): sel = #selector(NSText.copy(_:))
        case (.command, "v"): sel = #selector(NSText.paste(_:))
        case (.command, "a"): sel = #selector(NSText.selectAll(_:))
        case (.command, "z"): sel = Selector(("undo:"))
        case ([.command, .shift], "z"): sel = Selector(("redo:"))
        default: sel = nil
        }
        guard let sel else { return false }
        return NSApp.sendAction(sel, to: nil, from: sender)
    }
}

final class EditingWindow: NSWindow {
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        EditKeys.handle(e, from: self) || super.performKeyEquivalent(with: e)
    }
}
