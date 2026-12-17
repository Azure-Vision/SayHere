import Foundation
import QuartzCore

/// The screenshot text sent to the model for cleanup: keep only the lines related to what was said this time (shared words, or words that sound / are spelled alike).
/// Window titles, the names of clicked or pointed-at elements and selected text are still all kept (TranscriptPolisher.screenContext).
///
/// Eval (2026-11-24, 19 real recordings × 3 runs): not one mishearing fixed via the screen was lost (9/18, same as sending everything;
/// truncating to 800 characters lost them all), and screen-text tokens dropped by 86%. The rules are ported one by one from the eval's reference implementation,
/// and `SayHere --screen-filter-check` compares against it line by line on the eval recordings.
///
/// Rules:
/// - Latin-letter words: lowercase, NFKC, a run of letters and digits is one word (Han, kana and Hangul are one word per character and break words), only words of 3+ characters containing a letter.
///   On the transcript side: all words, plus each two adjacent words joined (super base → superbase).
///   Identical: the screen word is among them. Similar: both at least 4 characters, and within 2 when the longer is ≥ 7, within 1 when ≥ 5 (counting both length difference and edit distance),
///   or exactly the same after removing a e i o u y h, with at least 3 left (Wispr / Whisper).
/// - Han: each character's toneless pinyin (Foundation's mandarinToLatin; for polyphonic characters, whichever reading it gives).
///   Two consecutive characters on screen with the same pinyin as two consecutive characters in the transcript: "identical" if the characters match too (common words skipped), "similar" if not (顶蓝 / 顶栏);
///   two characters whose pinyin doesn't match: if the first character appears in the transcript, and the character right after it there (not a function character, and not the same character as the second
///   one on screen) shares the initial or the final with the second character on screen (initials include y and w), that's "similar" too (本期 / 本机: final i; 本金 / 本机: initial j).
///   Added by the 2026-11-25 eval: the real mishearings were all common two-character words, with the correct word right there on screen.
///   Three consecutive characters whose first and last pinyin match the first and last of three consecutive characters in the transcript are "similar" (剪切版 / 剪贴板), unless already covered by a two-character word above.
///   Two- and three-character groups containing a function character are skipped (narrowing the function-character list was tried; it brought in a kind of wrong word copied from the screen, so it wasn't changed).
/// - How many lines each word may keep (by on-screen spelling, counting lines in order): identical 1 line (enough to show the spelling), similar 3 lines.
///   A line stays if it has a matched word with quota left; once it stays, each word matched in it uses up one (a word appearing twice in the line counts twice).
///
/// Two cases where nothing is filtered and everything is kept as before; Result.unfiltered records the reason:
/// - kana_hangul: the speech contains kana or Hangul. These scripts make one word per character, never reaching the 3-character threshold, so filtering leaves almost nothing; the eval only tested Chinese and English
/// - other scripts (cyrillic, greek, arabic, hebrew, devanagari, thai…, see otherScript): the speech has letters other than Chinese and Latin.
///   The rules were only built and tested on Chinese and English; Thai, Lao, Khmer and Burmese put no spaces between words, so a whole sentence becomes one word and, like kana, matches nothing.
///   Not filtered (conservative) until the eval has measured those languages. Latin-script languages are filtered as usual: shared words and similar spellings don't depend much on the language, and accents are ignored when comparing (foldAccents)
/// - time_budget: filtering took longer than budget (150 ms by default). This step sits between ending the recording and pasting and mustn't hold it up; measured under 4 ms on real recordings,
///   only a very long transcript with a lot of screenshot text could hit it
enum ScreenFilter {
    /// The most time filtering may take (s)
    static let budget = 0.15
    struct Hit: Equatable {
        var term: String
        /// Sounds / is spelled alike but isn't identical (the ones that can actually fix something)
        var near: Bool
    }

    /// Index of the transcript side
    struct Index {
        fileprivate var words: Set<String> = []
        /// Words of at least 4 characters: stored by length (UTF-16), so similar spelling is only compared with lengths within 2; the vowel-less forms are a separate set
        fileprivate var byLength: [Int: [[UInt16]]] = [:]
        fileprivate var skeletons: Set<String> = []
        fileprivate var bigrams: Set<String> = []
        fileprivate var pinyinBigrams: Set<String> = []
        fileprivate var pinyinTrigrams: Set<String> = []
        /// For each character in the transcript, the characters right after it (within the same run of Han characters): for the two-character near-sound rule
        fileprivate var following: [String: Set<String>] = [:]
        var isEmpty: Bool { words.isEmpty && bigrams.isEmpty }
    }

    /// The filter result: kept lines (each with its matched words) and dropped lines, order unchanged
    struct Result {
        /// The lines passed in
        var lines: [String] = []
        var kept: [(line: String, hits: [Hit])] = []
        var dropped: [String] = []
        /// Why nothing was filtered and everything kept (kana_hangul / the other script's name / time_budget, see above); nil = filtered
        var unfiltered: String?
        /// How long it took (ms)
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

    /// The first pinyin conversion loads the system's tables (~45 ms): convert one character in the background when processing of the recording starts
    static func warmUp() { _ = "中".applyingTransform(.mandarinToLatin, reverse: false) }

    // MARK: Index, matching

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

    /// Which words this line shares with the transcript (in order of appearance, repeats allowed)
    static func matches(_ line: String, _ t: Index) -> [Hit] {
        var m = Matcher(t: t)
        return m.matches(line) ?? []
    }

    /// Matches one line: pinyin and "similar spelling" results are cached per word (the same word often appears many times in screenshot text); the two-row edit distance buffers are reused
    private struct Matcher {
        let t: Index
        var pinyin = Pinyin()
        /// Past this moment (CACurrentMediaTime), stop comparing; matches returns nil
        var deadline = Double.infinity
        var nearCache: [String: Bool] = [:]
        var prev: [Int] = [], cur: [Int] = []

        /// Returns nil past deadline (the time is checked before each word)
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
                        // Two-character near-sound: same first character, and the second shares the initial or final with the character right after it in the transcript (本期 / 本机, 本金 / 本机)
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

        /// Similar spelling (at least 4 characters): the same after removing vowels (at least 3 left), or edit distance at most tol from a word whose length differs by at most tol
        /// (tol = 2 when the longer is ≥ 7, 1 when ≥ 5, otherwise 0)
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

        /// Edit distance, stopping early past limit (returns limit + 1)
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

    // MARK: Splitting into words (same as words in the eval script)

    /// Lowercase, NFKC; Han, kana and Hangul are one word per character, a run of letters and digits is one word, other characters break words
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

    /// Latin-type words: not Han, containing a letter (single kana and Hangul characters are in here too, but under 3 characters they're never compared). Accents are removed first (foldAccents)
    static func latin(_ s: String) -> [String] {
        words(foldAccents(s)).filter { w in !w.unicodeScalars.contains(where: isHan) && w.unicodeScalars.contains(where: isLetter) }
    }

    /// Ignore accents when comparing Latin words: decompose (NFD), remove diacritics (é → e, ü → u, ễ → e, İ → I),
    /// then replace a few letters that don't decompose (ı → i, ß → ss, đ → d, ø → o, ł → l). Recognition often writes Müller as Muller and İstanbul as Istanbul.
    /// The eval's reference implementation (fold) does the same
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

    /// If this letter belongs to a script other than Chinese, Latin (including all accented and Vietnamese letters), kana or Hangul, which one (recorded in .screen-filter.json);
    /// not a letter (digit, punctuation, symbol, diacritic) or one of the scripts above: nil
    static func otherScript(_ u: Unicode.Scalar) -> String? {
        guard isLetter(u), !isHan(u), !isKanaOrHangul(u) else { return nil }
        let v = u.value
        func any(_ ranges: ClosedRange<UInt32>...) -> Bool { ranges.contains { $0.contains(v) } }
        if any(0x41...0x5A, 0x61...0x7A, 0xAA...0xAA, 0xBA...0xBA, 0xC0...0x24F, 0x250...0x2FF, 0x1D00...0x1DBF, 0x1E00...0x1EFF,
               0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F, 0xFB00...0xFB06, 0xFF21...0xFF3A, 0xFF41...0xFF5A) { return nil }   // Latin letters
        if any(0x3005...0x3007, 0xF900...0xFAFF, 0x20000...0x323AF) { return nil }   // Han (々, compatibility block, extension blocks)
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

    /// Consecutive Han characters, one element per character
    static func hanRuns(_ s: String) -> [[String]] {
        var out: [[String]] = [], run: [String] = []
        for u in s.unicodeScalars {
            if isHan(u) { run.append(String(u)) } else if !run.isEmpty { out.append(run); run = [] }
        }
        if !run.isEmpty { out.append(run) }
        return out
    }

    /// Initials (y and w count): pinyin is matched longest first (zh before z)
    private static let initials = ["zh", "ch", "sh", "b", "p", "m", "f", "d", "t", "n", "l", "g", "k", "h", "j", "q", "x", "r", "z", "c", "s", "y", "w"]

    /// The two characters' toneless pinyin share the initial or the final
    static func shareSound(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        func split(_ p: String) -> (String, Substring) {
            let i = initials.first { p.hasPrefix($0) } ?? ""
            return (i, p.dropFirst(i.count))
        }
        let (ia, fa) = split(a), (ib, fb) = split(b)
        return (!ia.isEmpty && ia == ib) || (!fa.isEmpty && fa == fb)
    }

    /// Remove a e i o u y h (Wispr and Whisper both become wspr)
    static func skeleton(_ w: String) -> String {
        String(String.UnicodeScalarView(w.unicodeScalars.filter { !"aeiouyh".unicodeScalars.contains($0) }))
    }

    /// Kana, Hangul (including Hangul jamo)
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

    /// Each character's toneless pinyin (cached once computed)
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

    /// Function characters: two- and three-character groups containing one are skipped (cross-word pairs like "的是", "有一", "后还" are everywhere)
    private static let function = Set("的了是一不有在和也就都还这那个我你他她它们吗呢吧啊呀把被给让要会能可以后前上下里中多少来去到说好很么着过得地再又才对与及或而".map(String.init))
    /// Common words: when the characters are identical too, they don't count (they're everywhere; a line kept for them says nothing)
    private static let common: Set<String> = Set("""
        这个 那个 一个 我们 你们 他们 就是 然后 可以 没有 什么 怎么 因为 所以 但是 如果 还是 已经 现在 时候 这样 那样 不是 知道 觉得
        应该 需要 一下 这里 那里 自己 进行 使用 我的 你的 的话 还有 也是 都是 的时 时间 这些 那些 里面 上面 下面 出来 起来 一些 有点
        东西 问题 之后 之前 一样 其实 比如
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
