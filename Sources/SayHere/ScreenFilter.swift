import Foundation
import QuartzCore

/// 整理时发给模型的截图文字：只留和这次说的话有关的行（共同的词，或者读音 / 拼写相近的词）。
/// 窗口标题、点到或指到的元素名、选中的文字照旧全留（TranscriptPolisher.screenContext）。
///
/// 评测（2026-11-24，19 条真录音 × 3 次）：靠屏幕纠对的错听一处没丢（9/18，和全给一样；
/// 截到 800 字一处不剩），屏幕文字的 token 少了 86%。规则照评测时的参考实现逐条搬过来，
/// `SayHere --screen-filter-check` 对着它在评测录音上逐行比对。
///
/// 规则：
/// - 拉丁字母的词：小写、NFKC，连续的字母数字算一个词（汉字、假名、韩文一个字一个词，会把词断开），只看 3 个字以上、带字母的。
///   转写这边：所有的词，加上相邻两个词连起来（super base → superbase）。
///   一样：屏幕上的词在里面。相近：两边都至少 4 个字，长的那个 ≥ 7 时差 2 个以内、≥ 5 时差 1 个以内（长度差和编辑距离都算），
///   或者去掉 a e i o u y h 后完全一样、剩下至少 3 个（Wispr / Whisper）。
/// - 汉字：每个字不带声调的拼音（Foundation 的 mandarinToLatin，多音字取它给的那个）。
///   屏幕上连续两个字和转写里某连续两个字拼音一样：字也一样算“一样”（常用词跳过），字不一样算“相近”（顶蓝 / 顶栏）；
///   拼音没对上的两个字：第一个字在转写里出现过，转写里紧跟在它后面的字（不是虚字、和屏幕上的第二个字不是同一个字）
///   和屏幕上的第二个字声母一样或韵母一样（声母算上 y、w），也算“相近”（本期 / 本机：韵母 i；本金 / 本机：声母 j）。
///   2026-11-25 评测加的：用户真实的错听都是两个字的常用词，正确的词就在屏幕上。
///   连续三个字头尾的拼音和转写里某连续三个字的头尾一样，算“相近”（剪切版 / 剪贴板），已经被上面两个字的词盖住的不算。
///   含虚字的两字组、三字组都不看（虚字表试过收窄，会多出一种从屏幕上搬错的词，没改）。
/// - 每个词最多留几行（按屏幕上的写法、按行的先后数）：一样的 1 行（够看出写法），相近的 3 行。
///   一行里还有一个命中的词没用完名额，这一行就留下，留下后这一行命中的词各记一次（同一个词在一行里出现两次就记两次）。
///
/// 不筛、原样全留（和以前一样）的两种情况，Result.unfiltered 记原因：
/// - kana_hangul：说的话里有假名或韩文。这两种文字一个字切成一个词，到不了 3 个字的门槛，筛完几乎什么都不剩；评测只测过中文和英文
/// - 别的文字（cyrillic、greek、arabic、hebrew、devanagari、thai……，见 otherScript）：说的话里有中文、拉丁字母以外的字母。
///   规则只在中文和英文上做过、测过；泰文、老挝文、高棉文、缅甸文词和词之间不空格，一整句会被当成一个词，和假名一样什么都对不上。
///   等评测量过这些语言再说，先不筛（保守）。拉丁字母的各种语言照常筛：共同的词、拼写相近和语言关系不大，比较时不看重音（foldAccents）
/// - time_budget：筛的时间超过 budget（默认 150 毫秒）。这一步在按结束到粘贴之间，不能拖住；真录音实测不到 4 毫秒，
///   只有特别长的转写配上特别多的截图文字才会碰到
enum ScreenFilter {
    /// 最多花多久筛（秒）
    static let budget = 0.15
    struct Hit: Equatable {
        var term: String
        /// 读音 / 拼写相近但不一样（真正可能纠错的）
        var near: Bool
    }

    /// 转写这边的索引
    struct Index {
        fileprivate var words: Set<String> = []
        /// 至少 4 个字的词：按长度（UTF-16）分开放，拼写相近只和长度差 2 以内的比；去掉元音后的写法单独一个集合
        fileprivate var byLength: [Int: [[UInt16]]] = [:]
        fileprivate var skeletons: Set<String> = []
        fileprivate var bigrams: Set<String> = []
        fileprivate var pinyinBigrams: Set<String> = []
        fileprivate var pinyinTrigrams: Set<String> = []
        /// 转写里每个字后面紧跟着的字（同一串汉字里）：两字近音规则用
        fileprivate var following: [String: Set<String>] = [:]
        var isEmpty: Bool { words.isEmpty && bigrams.isEmpty }
    }

    /// 筛完的结果：留下的行（和各自命中的词）、去掉的行，顺序不变
    struct Result {
        /// 交进来的行
        var lines: [String] = []
        var kept: [(line: String, hits: [Hit])] = []
        var dropped: [String] = []
        /// 没筛、全留的原因（kana_hangul / 别的文字的名字 / time_budget，见上面）；nil = 筛了
        var unfiltered: String?
        /// 花了多久（毫秒）
        var ms = 0.0
        var keptLines: [String] { unfiltered == nil ? kept.map(\.line) : lines }
    }

    static func filter(_ lines: [String], transcript: String, budget: Double = budget) -> Result {
        let start = CACurrentMediaTime()
        var out = Result(lines: lines)
        func giveUp(_ why: String) -> Result {
            out.kept = []; out.dropped = []; out.unfiltered = why
            out.ms = (CACurrentMediaTime() - start) * 1000
            return out
        }
        if transcript.unicodeScalars.contains(where: isKanaOrHangul) { return giveUp("kana_hangul") }
        if let script = transcript.unicodeScalars.lazy.compactMap(otherScript).first { return giveUp(script) }
        var pinyin = Pinyin()
        let t = index(transcript, &pinyin)
        var m = Matcher(t: t, pinyin: pinyin, deadline: start + budget)
        var used: [String: Int] = [:]
        for line in lines {
            guard let all = m.matches(line) else { return giveUp("time_budget") }
            let hits = all.filter { used[$0.term, default: 0] < ($0.near ? 3 : 1) }
            guard !hits.isEmpty else { out.dropped.append(line); continue }
            out.kept.append((line, hits))
            for h in hits { used[h.term, default: 0] += 1 }
        }
        out.ms = (CACurrentMediaTime() - start) * 1000
        return out
    }

    /// 第一次转拼音要加载系统的转换表（约 45 毫秒）：开始处理录音时先在后台转一个字
    static func warmUp() { _ = "中".applyingTransform(.mandarinToLatin, reverse: false) }

    // MARK: 索引、比对

    static func index(_ text: String) -> Index {
        var pinyin = Pinyin()
        return index(text, &pinyin)
    }

    private static func index(_ text: String, _ pinyin: inout Pinyin) -> Index {
        var t = Index()
        let ws = latin(text)
        t.words = Set(ws)
        if ws.count > 1 { for i in 0..<(ws.count - 1) { t.words.insert(ws[i] + ws[i + 1]) } }
        for w in t.words {
            let units = Array(w.utf16)
            guard units.count >= 4 else { continue }
            t.byLength[units.count, default: []].append(units)
            t.skeletons.insert(skeleton(w))
        }
        for run in hanRuns(text) where run.count >= 2 {
            for i in 0..<(run.count - 1) {
                t.bigrams.insert(run[i] + run[i + 1])
                t.pinyinBigrams.insert(pinyin[run[i]] + " " + pinyin[run[i + 1]])
                if i + 2 < run.count { t.pinyinTrigrams.insert(pinyin[run[i]] + " * " + pinyin[run[i + 2]]) }
                t.following[run[i], default: []].insert(run[i + 1])
            }
        }
        return t
    }

    /// 这一行和转写有哪些共同的词（按出现的先后，可以重复）
    static func matches(_ line: String, _ t: Index) -> [Hit] {
        var m = Matcher(t: t)
        return m.matches(line) ?? []
    }

    /// 比对一行：拼音、“拼写相近”的结果按词记下来（截图文字里同一个词常常出现很多次），编辑距离的两行缓冲反复用
    private struct Matcher {
        let t: Index
        var pinyin = Pinyin()
        /// 过了这个时刻（CACurrentMediaTime）就不比了，matches 返回 nil
        var deadline = Double.infinity
        var nearCache: [String: Bool] = [:]
        var prev: [Int] = [], cur: [Int] = []

        /// 超过 deadline 返回 nil（每个词之前看一次时间）
        mutating func matches(_ line: String) -> [Hit]? {
            var hits: [Hit] = []
            for w in latin(line) {
                if CACurrentMediaTime() > deadline { return nil }
                let units = Array(w.utf16)
                guard units.count >= 3 else { continue }
                if t.words.contains(w) { hits.append(Hit(term: w, near: false)); continue }
                guard units.count >= 4 else { continue }
                if isNear(w, units) { hits.append(Hit(term: w, near: true)) }
            }
            if CACurrentMediaTime() > deadline { return nil }
            for run in hanRuns(line) where run.count >= 2 {
                for i in 0..<(run.count - 1) {
                    if function.contains(run[i]) || function.contains(run[i + 1]) { continue }
                    let bi = run[i] + run[i + 1]
                    guard t.pinyinBigrams.contains(pinyin[run[i]] + " " + pinyin[run[i + 1]]) else {
                        // 两字近音：第一个字一样，第二个字和转写里紧跟着的那个字声母或韵母一样（本期 / 本机、本金 / 本机）
                        let second = pinyin[run[i + 1]]
                        if let after = t.following[run[i]], after.contains(where: { ch in
                            ch != run[i + 1] && !function.contains(ch) && shareSound(pinyin[ch], second)
                        }) {
                            hits.append(Hit(term: bi, near: true))
                        }
                        continue
                    }
                    let same = t.bigrams.contains(bi)
                    if same, common.contains(bi) { continue }
                    hits.append(Hit(term: bi, near: !same))
                }
                guard run.count >= 3 else { continue }
                for i in 0..<(run.count - 2) {
                    if function.contains(run[i]) || function.contains(run[i + 1]) || function.contains(run[i + 2]) { continue }
                    let tri = run[i] + run[i + 1] + run[i + 2]
                    if t.pinyinTrigrams.contains(pinyin[run[i]] + " * " + pinyin[run[i + 2]]), !hits.contains(where: { tri.contains($0.term) }) {
                        hits.append(Hit(term: tri, near: true))
                    }
                }
            }
            return hits
        }

        /// 拼写相近（至少 4 个字）：去掉元音后一样（剩下至少 3 个），或者和长度差不超过 tol 的词编辑距离不超过 tol
        /// （长的那个 ≥ 7 时 tol = 2，≥ 5 时 1，否则 0）
        private mutating func isNear(_ w: String, _ units: [UInt16]) -> Bool {
            if let known = nearCache[w] { return known }
            var near = false
            let skel = skeleton(w)
            if skel.utf16.count >= 3, t.skeletons.contains(skel) {
                near = true
            } else {
                let n = units.count
                search: for len in max(4, n - 2)...(n + 2) {
                    let longest = max(len, n), tol = longest >= 7 ? 2 : longest >= 5 ? 1 : 0
                    guard tol > 0, abs(len - n) <= tol, let bucket = t.byLength[len] else { continue }
                    for e in bucket where distance(e, units, within: tol) <= tol { near = true; break search }
                }
            }
            nearCache[w] = near
            return near
        }

        /// 编辑距离，超过 limit 就提前停（返回 limit + 1）
        private mutating func distance(_ a: [UInt16], _ b: [UInt16], within limit: Int) -> Int {
            if a.isEmpty { return b.count }
            if b.isEmpty { return a.count }
            if prev.count < b.count + 1 { prev = [Int](repeating: 0, count: b.count + 1); cur = prev }
            for j in 0...b.count { prev[j] = j }
            for i in 1...a.count {
                cur[0] = i
                var rowMin = i
                for j in 1...b.count {
                    let v = Swift.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                    cur[j] = v
                    if v < rowMin { rowMin = v }
                }
                if rowMin > limit { return limit + 1 }
                swap(&prev, &cur)
            }
            return prev[b.count]
        }
    }

    // MARK: 切词（和评测脚本的 words 一样）

    /// 小写、NFKC；汉字、假名、韩文一个字一个词，连续的字母数字一个词，别的字符断开
    static func words(_ s: String) -> [String] {
        var out: [String] = [], w = String.UnicodeScalarView()
        for u in s.lowercased().precomposedStringWithCompatibilityMapping.unicodeScalars {
            if isCompact(u) {
                if !w.isEmpty { out.append(String(w)); w = .init() }
                out.append(String(u))
            } else if isLetter(u) || isNumber(u) {
                w.append(u)
            } else if !w.isEmpty {
                out.append(String(w)); w = .init()
            }
        }
        if !w.isEmpty { out.append(String(w)) }
        return out
    }

    /// 拉丁字母这一类的词：不是汉字、带字母（假名、韩文的单字也在里面，只是不到 3 个字不会被比）。先去掉重音（foldAccents）
    static func latin(_ s: String) -> [String] {
        words(foldAccents(s)).filter { w in !w.unicodeScalars.contains(where: isHan) && w.unicodeScalars.contains(where: isLetter) }
    }

    /// 比拉丁字母的词时不看重音：拆开（NFD）、去掉附加符号（é → e、ü → u、ễ → e、İ → I），
    /// 再换掉几个拆不开的字母（ı → i、ß → ss、đ → d、ø → o、ł → l）。识别常把 Müller 写成 Muller、İstanbul 写成 Istanbul。
    /// 评测的参考实现（fold）做的是同一件事
    static func foldAccents(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.decomposedStringWithCanonicalMapping.unicodeScalars where u.properties.generalCategory != .nonspacingMark {
            switch u {
            case "ı": out.append("i")
            case "ß", "ẞ": out.append(contentsOf: "ss".unicodeScalars)
            case "đ", "Đ": out.append("d")
            case "ø", "Ø": out.append("o")
            case "ł", "Ł": out.append("l")
            default: out.append(u)
            }
        }
        return String(out)
    }

    /// 这个字母是中文、拉丁字母（含各种带重音的、越南文的）、假名、韩文以外的文字的话，是哪种（记进 .screen-filter.json）；
    /// 不是字母（数字、标点、符号、附加符号）或者是上面那几种：nil
    static func otherScript(_ u: Unicode.Scalar) -> String? {
        guard isLetter(u), !isHan(u), !isKanaOrHangul(u) else { return nil }
        let v = u.value
        func any(_ ranges: ClosedRange<UInt32>...) -> Bool { ranges.contains { $0.contains(v) } }
        if any(0x41...0x5A, 0x61...0x7A, 0xAA...0xAA, 0xBA...0xBA, 0xC0...0x24F, 0x250...0x2FF, 0x1D00...0x1DBF, 0x1E00...0x1EFF,
               0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F, 0xFB00...0xFB06, 0xFF21...0xFF3A, 0xFF41...0xFF5A) { return nil }   // 拉丁字母
        if any(0x3005...0x3007, 0xF900...0xFAFF, 0x20000...0x323AF) { return nil }   // 汉字（々、兼容区、扩展区）
        if any(0x370...0x3FF, 0x1F00...0x1FFF) { return "greek" }
        if any(0x400...0x52F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F) { return "cyrillic" }
        if any(0x530...0x58F) { return "armenian" }
        if any(0x590...0x5FF, 0xFB1D...0xFB4F) { return "hebrew" }
        if any(0x600...0x6FF, 0x750...0x77F, 0x8A0...0x8FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF) { return "arabic" }
        if any(0x900...0x97F) { return "devanagari" }
        if any(0x980...0x9FF) { return "bengali" }
        if any(0xA00...0xA7F) { return "gurmukhi" }
        if any(0xA80...0xAFF) { return "gujarati" }
        if any(0xB80...0xBFF) { return "tamil" }
        if any(0xC00...0xC7F) { return "telugu" }
        if any(0xC80...0xCFF) { return "kannada" }
        if any(0xD00...0xD7F) { return "malayalam" }
        if any(0xE00...0xE7F) { return "thai" }
        if any(0xE80...0xEFF) { return "lao" }
        if any(0x1000...0x109F) { return "myanmar" }
        if any(0x10A0...0x10FF) { return "georgian" }
        if any(0x1200...0x139F) { return "ethiopic" }
        if any(0x1780...0x17FF) { return "khmer" }
        return "other_script"
    }

    /// 连着的汉字，一个字一个元素
    static func hanRuns(_ s: String) -> [[String]] {
        var out: [[String]] = [], run: [String] = []
        for u in s.unicodeScalars {
            if isHan(u) { run.append(String(u)) } else if !run.isEmpty { out.append(run); run = [] }
        }
        if !run.isEmpty { out.append(run) }
        return out
    }

    /// 声母（y、w 也算）：拼音按最长的先认（zh 在 z 前面）
    private static let initials = ["zh", "ch", "sh", "b", "p", "m", "f", "d", "t", "n", "l", "g", "k", "h", "j", "q", "x", "r", "z", "c", "s", "y", "w"]

    /// 两个字的拼音（不带声调）声母一样或韵母一样
    static func shareSound(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        func split(_ p: String) -> (String, Substring) {
            let i = initials.first { p.hasPrefix($0) } ?? ""
            return (i, p.dropFirst(i.count))
        }
        let (ia, fa) = split(a), (ib, fb) = split(b)
        return (!ia.isEmpty && ia == ib) || (!fa.isEmpty && fa == fb)
    }

    /// 去掉 a e i o u y h（Wispr / Whisper 都是 wspr）
    static func skeleton(_ w: String) -> String {
        String(String.UnicodeScalarView(w.unicodeScalars.filter { !"aeiouyh".unicodeScalars.contains($0) }))
    }

    /// 假名、韩文（含韩文字母）
    private static func isKanaOrHangul(_ u: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(u.value) || (0x31F0...0x31FF).contains(u.value) || (0xFF66...0xFF9F).contains(u.value)
            || (0xAC00...0xD7AF).contains(u.value) || (0x1100...0x11FF).contains(u.value) || (0x3130...0x318F).contains(u.value)
    }
    private static func isHan(_ u: Unicode.Scalar) -> Bool { (0x3400...0x4DBF).contains(u.value) || (0x4E00...0x9FFF).contains(u.value) }
    private static func isCompact(_ u: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(u.value) || isHan(u) || (0xAC00...0xD7AF).contains(u.value)
    }
    private static func isLetter(_ u: Unicode.Scalar) -> Bool {
        switch u.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }
    private static func isNumber(_ u: Unicode.Scalar) -> Bool {
        switch u.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    /// 每个字不带声调的拼音（算过的记下来）
    private struct Pinyin {
        private var cache: [String: String] = [:]
        subscript(_ c: String) -> String {
            mutating get {
                if let p = cache[c] { return p }
                let p = (c.applyingTransform(.mandarinToLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false)?
                    .lowercased() ?? c).trimmingCharacters(in: .whitespaces)
                cache[c] = p
                return p
            }
        }
    }

    /// 虚字：两字组、三字组里有一个就不看（“的是”“有一”“后还”这种跨词的两个字到处都是）
    private static let function = Set("的了是一不有在和也就都还这那个我你他她它们吗呢吧啊呀把被给让要会能可以后前上下里中多少来去到说好很么着过得地再又才对与及或而".map(String.init))
    /// 常用词：字也一样时不算（到处都有，留下的行说明不了什么）
    private static let common: Set<String> = Set("""
        这个 那个 一个 我们 你们 他们 就是 然后 可以 没有 什么 怎么 因为 所以 但是 如果 还是 已经 现在 时候 这样 那样 不是 知道 觉得
        应该 需要 一下 这里 那里 自己 进行 使用 我的 你的 的话 还有 也是 都是 的时 时间 这些 那些 里面 上面 下面 出来 起来 一些 有点
        东西 问题 之后 之前 一样 其实 比如
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
