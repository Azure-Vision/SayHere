import Foundation

/// On-device pinyin backstop after stop, before cleanup: when a transcript word (1–3 adjacent words joined into 2–4 Han characters) has exactly the same toneless pinyin as an on-screen word
/// but different characters, **and the recognizer itself is unsure of those characters** (Soniox confidence below 0.8), replace it with the on-screen spelling (迷药 → 密钥).
/// On-screen words = those read at the shortcut press (ScreenContext.backstopWords) + the text OCR'd from screenshots during recording.
/// Eval: 47 recordings with screen text, 213 sentences, 0 wrong replacements (before the confidence condition existed); of 5 real misrecognitions, 1 was fixed (迷药, confidence ~0.5).
/// Not replaced:
/// - where the recognizer is confident (there are too many homophone common words and polyphonic combinations for a word list to block: 涉及 / 设计, 实践 / 事件, 重要 / 中药; only low-confidence spots are trusted);
/// - when either side is a common word, contains a polyphonic character (重新 / 中心 come out the same using each character's default reading), or is all function characters;
/// - when the transcript word is also on screen, or the screen has two spellings for the same reading;
/// - traditional, Japanese: screen words are folded to simplified first (資料 and 资料 are the same word), screen lines with kana are dropped; transcript sentences with traditional characters or kana are skipped entirely.
enum PinyinBackstop {
    struct Swap: Codable, Equatable { var from: String; var to: String }

    /// Only characters with a recognizer confidence below this can be replaced
    static let unsureBelow = 0.8

    /// Common words: no replacement if either side is one (they're everywhere, and have many homophones)
    static let common: Set<String> = Set("""
        这个 那个 哪个 一个 我们 你们 他们 她们 就是 然后 可以 没有 什么 怎么 因为 所以 但是 如果 还是 已经 现在 时候 这样 那样 不是 知道 觉得
        应该 需要 一下 这里 那里 哪里 自己 进行 使用 我的 你的 他的 她的 的话 还有 也是 都是 时间 这些 那些 里面 上面 下面 出来 起来 一些 有点
        东西 问题 之后 之前 一样 其实 比如 一次 依次 其次 一直 一起 以前 以后 意思 一定 以及 一般 一点 有些 有的 只是 只有 是的 事情 实际
        世界 试试 看看 看到 看着 说话 说的 做的 做法 方法 方式 地方 大家 它们 那么 这么 怎样 为什么 怎么样 多少 不过 不会 不能
        不要 可能 可是 而且 并且 或者 然而 虽然 即使 就算 只要 除了 关于 对于 通过 根据 按照 为了 由于 于是 因此 结果 开始 结束 最后
        首先 接着 同时 其他 别的 另外 所有 每个 各个 有人 别人 人家 大概 也许 好像 似乎 确实 真的 当然 一边 一面 一会 一切 一共
        说是 要是 像是 总是 而是 或是 真是 算是 正是 便是 老是 这时 那时 是时 实时 事实 是是
        涉及 设计 实践 事件 其中 期中 制定 指定 重要 中药 主要 公式 公司 工事 攻势 实施 时事 实事 世事
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Common polyphonic characters: words containing them aren't compared by pinyin (Foundation's pinyin uses each character's default reading: 重新 comes out as zhong xin, 银行 as yin xing)
    static let polyphones = Set("重行长便乐还都得地着了好差发和为种只少数调背处传当倒分干更间将角结解空量难切参藏曾查称冲从答大担弹度朝奇模石识似宿提通相应于载扎占正中转作给乘假省盛的率")

    /// Fold traditional to simplified (資料 → 资料)
    /// Uses the same traditional → simplified conversion as transcription (Transcriber.simplified: 显著, 著名 aren't folded into 显着, 着名; otherwise simplified sentences would be taken for traditional)
    static func fold(_ w: String) -> String { Transcriber.simplified(w) }

    /// The spelling used when a screen word goes into the transcript: the folded one only when the whole word is in traditional form (unchanged by converting to traditional, changed by folding to simplified: 資料);
    /// words that are already simplified stay as is (显著 folded would become 显着: 著 exists on both sides)
    static func spelling(_ w: String) -> String {
        let f = fold(w)
        guard f != w else { return w }
        return (w.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? w) == w ? f : w
    }

    /// Whether a word can be used by the backstop (on screen, or the transcript word to be replaced): not a common word, no polyphonic characters, not all function characters
    static func eligible(_ w: String) -> Bool {
        !common.contains(w) && !w.contains(where: polyphones.contains) && !w.allSatisfy(ScreenContext.functionChars.contains)
    }

    /// Index the screen words (see ScreenContext.backstopWords) by toneless pinyin; readings with two spellings are dropped
    static func index(_ words: [String]) -> (byKey: [String: String], words: Set<String>) {
        var byKey: [String: String] = [:]
        var ambiguous = Set<String>()
        var all = Set<String>()
        var py = Pinyin()
        for raw in words {
            let w = spelling(raw)
            guard ScreenContext.allHan(w), (2...4).contains(w.count), eligible(w) else { continue }
            all.insert(w)
            all.insert(fold(w))
            let k = py.key(w)
            if let have = byKey[k], have != w { ambiguous.insert(k) } else { byKey[k] = w }
        }
        for k in ambiguous { byKey[k] = nil }
        return (byKey, all)
    }

    /// Fix one transcript sentence using the screen words; unsure = positions of the characters in this sentence the recognizer is unsure of (character index, see SpeechSegment.unsure): one of the characters to be replaced must be among them, otherwise no change
    static func fix(_ text: String, unsure: [Int]?, index: (byKey: [String: String], words: Set<String>)) -> (String, [Swap]) {
        guard let unsure, !unsure.isEmpty, !index.byKey.isEmpty, text.unicodeScalars.contains(where: { $0.value >= 0x3400 }),
              // Skip Japanese (with kana) and traditional sentences: Mandarin pinyin means nothing for Japanese kanji, and swapped-in simplified would mix with traditional
              !text.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }), fold(text) == text else { return (text, []) }
        let unsureAt = Set(unsure)
        let toks = ScreenContext.tokens(text)
        var py = Pinyin()
        var swaps: [(Range<String.Index>, String, Swap)] = []
        var i = 0
        while i < toks.count {
            var matched = false
            for n in stride(from: 3, through: 1, by: -1) where i + n <= toks.count {
                let part = toks[i..<(i + n)]
                // Contiguous (no spaces or punctuation in between), all Han
                guard part.allSatisfy({ ScreenContext.allHan($0.word) }),
                      zip(part.dropLast(), part.dropFirst()).allSatisfy({ $0.range.upperBound == $1.range.lowerBound }) else { continue }
                // When joining several words, single function characters aren't joined (cross-word pairs like 这|是 → 这时, 说|是 → 硕士 are everywhere), as in ScreenContext.words
                if n > 1, part.contains(where: { $0.word.count == 1 && ScreenContext.functionChars.contains($0.word.first!) }) { continue }
                let chunk = part.map(\.word).joined()
                let range = part.first!.range.lowerBound..<part.last!.range.upperBound
                let from = text.distance(from: text.startIndex, to: range.lowerBound)
                guard (2...4).contains(chunk.count), eligible(chunk), !index.words.contains(chunk),
                      (from..<(from + chunk.count)).contains(where: unsureAt.contains),
                      let to = index.byKey[py.key(chunk)], to != chunk, fold(to) != chunk else { continue }
                swaps.append((range, to, Swap(from: chunk, to: to)))
                i += n
                matched = true
                break
            }
            if !matched { i += 1 }
        }
        guard !swaps.isEmpty else { return (text, []) }
        var out = text
        for (range, to, _) in swaps.reversed() { out.replaceSubrange(range, with: to) }
        return (out, swaps.map(\.2))
    }

    /// The whole transcript: each sentence's text is fixed using the screen words; sentences with replaced characters store the recognized original in raw (cleanup won't overwrite it)
    static func apply(_ transcript: TranscriptOutput, screenWords: [String]) -> (TranscriptOutput, [Swap]) {
        let idx = index(screenWords)
        guard !idx.byKey.isEmpty else { return (transcript, []) }
        var out = transcript
        var all: [Swap] = []
        for i in out.segments.indices {
            let (t, s) = fix(out.segments[i].text, unsure: out.segments[i].unsure, index: idx)
            guard !s.isEmpty else { continue }
            out.segments[i].raw = out.segments[i].raw ?? out.segments[i].text   // keep the recognized original (the record details' "Original", learning words)
            out.segments[i].text = t
            all += s
        }
        return (out, all)
    }

    /// Each character's toneless pinyin (cached once computed)
    struct Pinyin {
        private var cache: [Character: String] = [:]
        mutating func key(_ w: String) -> String {
            w.map { c -> String in
                if let p = cache[c] { return p }
                let p = (String(c).applyingTransform(.mandarinToLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false)?
                    .lowercased() ?? String(c)).trimmingCharacters(in: .whitespaces)
                cache[c] = p
                return p
            }.joined(separator: " ")
        }
    }
}
