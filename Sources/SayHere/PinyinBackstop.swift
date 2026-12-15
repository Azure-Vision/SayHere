import Foundation

/// 停止后、整理之前的本机拼音兜底：转写里的一个词（1–3 个相邻的词拼起来 2–4 个汉字）和屏幕上某个词的无声调拼音完全一样、
/// 字不一样，**而且识别器自己对这几个字没把握**（Soniox 给的置信度低于 0.8），就换成屏幕上的写法（迷药 → 密钥）。
/// 屏幕上的词 = 按下快捷键时读到的（ScreenContext.backstopWords）+ 录制中截图识别出的文字。
/// 评测：47 条带屏幕文字的录音、213 句，0 处换错（那时还没有置信度这一条）；5 个真实错例里改对 1 个（迷药，置信度约 0.5）。
/// 不换：
/// - 识别器有把握的（同音的常用词、多音字的组合太多，词表挡不完：涉及 / 设计、实践 / 事件、重要 / 中药，只信低置信度的地方）；
/// - 任一边是常用词、带多音字（重新 / 中心 的拼音按单字默认读音算出来一样）、全是虚字；
/// - 转写里的这个词屏幕上也有；屏幕上同一个读音有两种写法；
/// - 繁体、日文：屏幕词先折成简体（資料 和 资料 是同一个词），带假名的屏幕行不要；转写里有繁体字或假名的句子整句不做。
enum PinyinBackstop {
    struct Swap: Codable, Equatable { var from: String; var to: String }

    /// 识别器给的置信度低于这个的字才可能被换
    static let unsureBelow = 0.8

    /// 常用词：两边有一个是就不换（到处都有，同音的常用词也多）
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

    /// 常见多音字：词里有它们就不按拼音比（Foundation 的拼音按单字默认读音，重新会算成 zhong xin、银行算成 yin xing）
    static let polyphones = Set("重行长便乐还都得地着了好差发和为种只少数调背处传当倒分干更间将角结解空量难切参藏曾查称冲从答大担弹度朝奇模石识似宿提通相应于载扎占正中转作给乘假省盛的率")

    /// 繁体折成简体（資料 → 资料）
    /// 和转写用同一套繁转简（Transcriber.simplified：显著、著名 不会被折成 显着、着名，不然简体句子会被当成繁体）
    static func fold(_ w: String) -> String { Transcriber.simplified(w) }

    /// 屏幕词换进转写时的写法：整个词都是繁体写法（转成繁体不变、折成简体会变：資料）才用折过的；
    /// 本来就是简体的照原样（显著 折一下会变成 显着：著 两边都有）
    static func spelling(_ w: String) -> String {
        let f = fold(w)
        guard f != w else { return w }
        return (w.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? w) == w ? f : w
    }

    /// 能不能当兜底的词（屏幕上的，或者转写里要被换掉的）：不是常用词、不带多音字、不全是虚字
    static func eligible(_ w: String) -> Bool {
        !common.contains(w) && !w.contains(where: polyphones.contains) && !w.allSatisfy(ScreenContext.functionChars.contains)
    }

    /// 屏幕上的词（见 ScreenContext.backstopWords）按无声调拼音索引；同一个读音有两种写法的去掉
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

    /// 一句转写按屏幕上的词改；unsure = 这句里识别器没把握的字的位置（第几个字，见 SpeechSegment.unsure），要换的那几个字里得有一个，没有就不改
    static func fix(_ text: String, unsure: [Int]?, index: (byKey: [String: String], words: Set<String>)) -> (String, [Swap]) {
        guard let unsure, !unsure.isEmpty, !index.byKey.isEmpty, text.unicodeScalars.contains(where: { $0.value >= 0x3400 }),
              // 日文（有假名）、繁体的句子不做：普通话拼音对日文汉字没意义；换进去的简体会和繁体混在一起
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
                // 连着的（中间没有空格、标点）、都是汉字
                guard part.allSatisfy({ ScreenContext.allHan($0.word) }),
                      zip(part.dropLast(), part.dropFirst()).allSatisfy({ $0.range.upperBound == $1.range.lowerBound }) else { continue }
                // 几个词拼起来时，单字的虚字不拼（这|是 → 这时、说|是 → 硕士 这种跨词的两个字到处都是），和 ScreenContext.words 一样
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

    /// 整段转写：每句的 text 按屏幕上的词改；换过字的句子把识别原文记进 raw（整理时不再覆盖它）
    static func apply(_ transcript: TranscriptOutput, screenWords: [String]) -> (TranscriptOutput, [Swap]) {
        let idx = index(screenWords)
        guard !idx.byKey.isEmpty else { return (transcript, []) }
        var out = transcript
        var all: [Swap] = []
        for i in out.segments.indices {
            let (t, s) = fix(out.segments[i].text, unsure: out.segments[i].unsure, index: idx)
            guard !s.isEmpty else { continue }
            out.segments[i].raw = out.segments[i].raw ?? out.segments[i].text   // 识别原文留着（记录详情的“原文”、学词）
            out.segments[i].text = t
            all += s
        }
        return (out, all)
    }

    /// 每个字不带声调的拼音（算过的记下来）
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
