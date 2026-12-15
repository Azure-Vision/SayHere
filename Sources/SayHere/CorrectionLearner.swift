import AppKit
import ApplicationServices
import NaturalLanguage

/// 从用户的修改里学词：语音认错了一个专有名词（JRM），用户在输入框里改对（GLM），
/// 就把改对的词加进词表（Vocabulary），胶囊上显示“已加入词表：GLM”和一个“撤销”，下次转写时往这个写法上靠。
/// 点了撤销：原样拿掉（词表满时为它挤掉的旧词放回去），并记成“撤销过的”。撤销过、或者从词表里删掉过的词，再改对时不自动加，
/// 改成在胶囊上问“把 GLM 加入词表？”，点了“加入”才加。全部在本机判断，不调模型、不上传。
/// （0.6.0、0.6.1 是每个词都先问、点了才加；后来改成先加、给撤销。）
///
/// 词表只是给识别的提示：加错一个词，读音相近的常用词就会被带偏。现在不问就加，所以规则宁可漏学，不要错学。
///
/// 规则（CorrectionRules，纯函数，`SayHere --learn-check` 可以直接试）：
/// - 只看贴进去的那几句话里的改动；整段改了一半以上算重写，不学。
/// - 只认“一小处换成另一小处”，而且换上去的词得像专有名词：
///   · 拉丁字母的词：全大写缩写（GLM）、中间有大写（GitHub）、字母带数字（k8s）、拼写检查不认识的首字母大写的词（Wispr），
///     或者中文句子里首字母大写的词（Claude）。常用的小写词（model → modal）、只改了数字的（Q3 → Q4）不学。
///   · 中文：读音一样的替换，而且是人名（章伟），或者一次换了两个字以上、换上去的不是普通的词（质朴 → 智谱）。
///     只换一个字的（在 → 再）、换成普通同音词的（涉及 → 设计）不学。
///     读音相近、不完全一样的（这目前 → 铮沐剑一：声母、韵母差一点，还多了一个音节，见 nearSound）：从不当场学（人名也一样），
///     只收像一个新词的那一段（不切开系统分词的词、不全是普通词和虚字、两头不是虚字），拿不准、问模型，
///     问不了就同一对（原来的, 改成的）第二次出现才学。只加进词表，不记“原来的 → 改成的”的替换。
///   · 英文的词形变化（ran → run、stopped → stop、children → child）和口语缩读（wanna、gonna、lemme）不是新词，不学；
///     改成的写成了专有名词样子的（LED、句子中间的 Fed）照以前的办法判断。词尾的所有格 's 不算词的一部分（GLM's 学 GLM）。
///     英文普通词改成别的字母拼的常见缩写（lead → LED、leads → LEDs）不学也不问（只改大小写的 ceo → CEO 照旧学）；
///     英文名字换成另一种常见拼法（Steven → Stephen，nameKey 一样、两种都是英文词典里的人名）：不当场学、不问模型，
///     同一对第二次出现才学，在句子哪个位置都一样。
/// - 换上去的词和原来的念起来 / 拼起来不像（Claude → Codex、PDF → PNG，多半是改主意），或者只是个拼写检查不认识的小写词
///   （可能是打错了，ServerBrush → cerebras）：先记着，同一个词被改成第二次才学，学的是第二次时用户打的写法（小写的照样是小写）。
/// - 已经在词表里的词不学。
///
/// 跟踪输入框（CorrectionLearner）：自动粘贴后记下输入框的全文，之后每 0.7 秒读一次、留住最后一版。
/// - 边改边学：改完停手约一秒、连着两次读到的内容一样，就马上加、马上在胶囊上说，不等发出去。
///   之后又接着改了（当时只打到一半，或者改回去了）：这次跟踪里加的、现在已经不成立的词原样拿掉。提示还在的话就地换成现在的词
///   （一个不剩就收起）；提示已经收起了就不声不响地拿掉，不再弹一条——同一次跟踪里不会“已加入 / 已移除”来回闪。
///   为什么不等结算时才加：在文档、笔记这种不会清空的输入框里，结算要等到切走或者下一次录制，
///   那时再弹“已加入”已经对不上刚才改的是哪个词了。加了的词在结算前还没定下来（Vocabulary.tentative，不交给识别）：
///   这种输入框里要等下一次录制开始时结算才定下来，而那次录制先连上识别，所以从再下一次录制起才用得上。
///   半个词（Wisp）停手一秒被加进去，补完（Wispr）就换掉，
///   只在打到一半就切走、而且切走前那一版没法确认时才会多留在词表里一会儿——结算时还会再核对一遍。
///   这一步只学规则里确定的词；“再见到一次才学”的那些等结算时才记（免得输入法打到一半的拼音被记下来）。
/// - 结算：输入框被清空（发出去了）、焦点离开、开始下一次录制或 3 分钟到了。按回车的那一下（FnKey 的按键拦截里）马上派一次读取，
///   和回车几乎同时到对方 App，多数时候读到的是发送前的最后一版，所以“改完马上回车”也读得到。只有确定是改完了的内容才拿来学（见 settle）。
/// - 读输入框全在后台队列上：按键拦截、开始录制都在主线程，对方 App 卡住时不能拖住键盘和录制。
/// 读不到内容的输入框（微信）、密码框、终端（包括编辑器里的集成终端）、太长的内容不跟踪；像密码、密钥、编号的词不学也不记。
enum CorrectionRules {
    struct Token {
        enum Kind { case word, han, punct }
        let text: String
        let range: Range<String.Index>
        let kind: Kind
    }

    struct Outcome {
        /// 确定是改对了专有名词的：当场加进词表
        var learn: [String] = []
        /// 每个词原来被认成了什么（learn 和 pending 的都有）：改回去了没有、是不是被换成了别的词，要按它看
        var sources: [String: String] = [:]
        /// 拿不准、本机又没有别的办法的（几个小写词连成一个生词、专名里只换了一个汉字）：只在能问后台模型时才送去，
        /// 问不了就和以前一样不学（不走“再见到一次才学”：本机记下的只是一个字，学了会带偏）
        var modelOnly: Set<String> = []
        /// 像专有名词、但和原来的差得远：同一对（原来的, 改成的）出现第二次才学
        var pending: [(from: String, to: String)] = []
        /// pending 里读音相近的中文（judgeNearHan 给的）：问不了模型时“第二次才学”按（原来的, 改成的）这一对记，
        /// 不只按改成的词记——同一个识别错误出现第二次才学（和 VoiceInk 按一对计数一样），
        /// 从不同的地方碰巧改成同一个常用的两个字不算
        var pairKeyed: Set<String> = []

        /// pending 里不问模型的（英文名字换成另一种常见拼法：模型也说不准这个人用哪种）：只按“同一对第二次才学”
        var noModel: Set<String> = []

        /// 问不了模型时，“被改成过一次”记在 Vocabulary.seenOnce 里的那一项
        func seenKey(from: String, to: String) -> String { pairKeyed.contains(to) ? from + "\u{1F}" + to : to }
    }

    static let maxLearnedPerEdit = 3   // 以前 2：第 3 个连“拿不准”都进不去

    /// baseline：粘贴后的输入框全文（或结果卡片里原来的那段话）；final：改完后的全文；speech：贴进去的每句话。
    /// 只在主线程调用（用到系统的拼写检查）
    static func corrections(baseline: String, final: String, speech: [String]) -> Outcome {
        var out = Outcome()
        guard baseline != final else { return out }
        let a = tokens(baseline), b = tokens(final)
        guard !a.isEmpty, !b.isEmpty else { return out }

        // 哪些词属于贴进去的那几句话（别处的改动是用户自己在输入框里打的字，不看），所在的那句是不是日语
        let marks = speechMarks(a, baseline: baseline, speech: speech)
        let inSpeech = marks.inSpeech
        let speechCount = inSpeech.filter { $0 }.count
        guard speechCount > 0, let rawHunks = hunks(a.map(\.text), b.map(\.text)) else { return out }
        let hunks = splitFunctionSwaps(rawHunks, a, b, japanese: marks.japanese)

        // 日语、韩语的那几处（kanaGroups）：本机判断不了读音，只交给模型；它们用到的改动不再按中文、英文判断。
        // 没有假名、韩文的（中文句子里改汉字、改英文）照旧，和以前一模一样
        let kana = kanaGroups(a, b, hunks, baseline: baseline, final: final, inSpeech: inSpeech, japanese: marks.japanese, clause: marks.clause)
        var changed = kana.joins   // 去掉的空格也算改动（改了一半以上是重写）
        var changedOther = 0       // 其中不归日语小句、韩文的那一份（中文、英文的改动）
        var candidates: [(n: Int, ra: Range<Int>, rb: Range<Int>)] = []
        for (n, (ra, rb)) in hunks.enumerated() {
            let touched = ra.filter { inSpeech[$0] }.count
            // 一个假名、韩文写的词换成了一个英文词（ちゃっとじーぴーてぃー → ChatGPT）：算一个词。
            // 整句换成英文（오늘 회의 취소 → Cancel）照旧按原来的字数算：是重写，什么都不发
            // （这个词就是整个小句的——ありがとうございます → Thanks、알겠습니다 → OK——是整句换掉了，照旧按字数算）
            let kanaToLatin = kana.claimed.contains(n) && rb.count == 1 && b[rb.lowerBound].kind == .word && isOneKanaWord(a, ra)
                && !wholeClause(a, ra, clause: marks.clause)
            let count = kanaToLatin ? 1 : touched
            changed += count
            let hangul = (Array(a[ra]) + Array(b[rb])).contains { $0.text.unicodeScalars.contains(where: isHangul) }
            let japaneseClause = ra.isEmpty ? (ra.lowerBound < a.count && marks.japanese[ra.lowerBound]) : marks.japanese[ra.lowerBound]
            if !(kana.claimed.contains(n) && (hangul || japaneseClause)) { changedOther += count }
            if !kana.claimed.contains(n), !ra.isEmpty, !rb.isEmpty, touched == ra.count { candidates.append((n, ra, rb)) }
        }
        // 中文、英文的改了一半以上：是重写，不是纠正（和以前一样，什么都不学）
        guard changedOther <= max(3, speechCount / 2), candidates.count <= 6 else { return out }
        // 加上日语、韩语的改了一半以上、或者处数太多：日语、韩语的不问，中文、英文的照样判断
        // （githubのれぽじとり → GitHubのリポジトリ：整句都改了，GitHub 照样当场学）
        let kanaAsked = changed <= max(3, speechCount / 2) && candidates.count + kana.groups.count <= 6 ? kana.groups : []

        var seen = Set<String>()
        // 按出现的先后：中文、英文的照旧判断；日语、韩语的只认模型
        var verdicts: [(at: Int, n: Int, verdict: Verdict)] = []
        var judged: [(hunk: Int, ra: Range<Int>, rb: Range<Int>, verdict: Verdict)] = []
        let lines = LineCache()
        for c in candidates {
            if let v = judge(a, c.ra, b, c.rb, in: final, baseline: baseline, lines: lines) { judged.append((c.n, c.ra, c.rb, v)) }
        }
        // 本机认出的中文名字紧挨着同一串汉字里的另一处改动（见 changeNextTo）：多半是半个名字（同艺千闻和闻新一颜 里的“文心”，
        // 后面隔着“一”就是要问的“言”），不当场学，交给模型
        let changedAt = changedIndex(b.count, hunks)
        let worth = Set(judged.map(\.hunk)).union(kana.groups.flatMap { g in hunks.indices.filter { hunks[$0].1.overlaps(g.rb) } })
        // （名字里只改了一部分的——章伟 → 张伟 只改了“张”——不降：交给模型也发不出去，降了就学不到了）
        for k in judged.indices where judged[k].verdict.sure && isHan(judged[k].verdict.term) {
            let v = judged[k].verdict
            if let r = tokenRange(of: v.term, in: b, overlapping: judged[k].rb), judged[k].rb.count >= r.count,
               changeNextTo(b, r, changedAt: changedAt, own: judged[k].hunk, counts: { worth.contains($0) }) {
                judged[k].verdict = Verdict(term: v.term, from: v.from, sure: false, modelOnly: true)
            }
        }
        // 本机认出的名字后面那个没改的字，系统分词把它和紧接着的另一处改动切成一个词（小洪书电铺 → 小红书店铺：“小红”后面的“书”
        // 和改了的“店”是“书店”）：名字到哪儿为止说不准（其实是 小红书），不当场学（以前学成了“小红”），交给模型。
        // 名字整个都改了的能发出去；只改了一部分的发不出去（小红 只改了“红”），不学。
        // 以常见的姓开头的不算（章伟今添来 → 张伟今天来：“今”和改了的“天”是“今天”，但 张伟 是人名，照旧当场学）
        for k in judged.indices where judged[k].verdict.sure && isHan(judged[k].verdict.term) {
            guard let first = judged[k].verdict.term.first, !commonSurnames.contains(first) else { continue }
            guard let r = tokenRange(of: judged[k].verdict.term, in: b, overlapping: judged[k].rb) else { continue }
            let g = r.upperBound, n = g + 1
            guard n < b.count, changedAt[g] == nil, changedAt[n] != nil, b[g].kind == .han, b[n].kind == .han, isHan(b[g].text), isHan(b[n].text),
                  !(b[n].text.first.map(functionChars.contains) ?? false),
                  b[g - 1].range.upperBound == b[g].range.lowerBound, b[g].range.upperBound == b[n].range.lowerBound else { continue }
            let words = segmenterWords(final, line: lineAround(b[g].range.lowerBound, in: final))
            if words.contains(where: { $0.contains(b[g].range.lowerBound) && $0.contains(b[n].range.lowerBound) }) {
                let v = judged[k].verdict
                judged[k].verdict = Verdict(term: v.term, from: v.from, sure: false, modelOnly: true)
            }
        }
        for j in judged { verdicts.append((j.ra.lowerBound, verdicts.count, j.verdict)) }
        for g in kanaAsked { verdicts.append((g.ra.lowerBound, verdicts.count, Verdict(term: g.term, from: g.from, sure: false, modelOnly: true))) }
        verdicts.sort { ($0.at, $0.n) < ($1.at, $1.n) }
        for verdict in verdicts.map(\.verdict) {
            let key = verdict.term.lowercased()
            guard seen.insert(key).inserted else { continue }
            if verdict.sure { out.learn.append(verdict.term) } else { out.pending.append((verdict.from, verdict.term)) }
            if verdict.modelOnly { out.modelOnly.insert(verdict.term) }
            if verdict.pairKeyed { out.pairKeyed.insert(verdict.term) }
            if verdict.noModel { out.noModel.insert(verdict.term) }
            out.sources[verdict.term] = verdict.from
        }
        out.learn = Array(out.learn.prefix(maxLearnedPerEdit))
        return out
    }

    // MARK: 分词

    /// 拉丁字母 / 数字连成一个词（中间的 - _ . ' 和结尾的 + # 算在词里：gpt-5、say.here、C++）；
    /// 中日韩文字一个字一个；其他符号各算一个标点；空白只用来分隔
    static func tokens(_ s: String) -> [Token] {
        var out: [Token] = []
        var start: String.Index?
        func flush(_ end: String.Index) {
            if let st = start { out.append(Token(text: String(s[st..<end]), range: st..<end, kind: .word)); start = nil }
        }
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i], next = s.index(after: i)
            if c.isWhitespace {
                flush(i)
            } else if isCompact(c) {
                flush(i)
                out.append(Token(text: String(c), range: i..<next, kind: .han))
            } else if c.isLetter || c.isNumber {
                if start == nil { start = i }
            } else if start != nil, "-_.'’".contains(c), next < s.endIndex, isWordChar(s[next]) {
                // 词中间的连接符
            } else if start != nil, c == "+" || c == "#" {
                // C++、C#
            } else {
                flush(i)
                out.append(Token(text: String(c), range: i..<next, kind: .punct))
            }
            i = next
        }
        flush(s.endIndex)
        return out
    }

    private static func isWordChar(_ c: Character) -> Bool { (c.isLetter || c.isNumber) && !isCompact(c) }

    /// term 还在不在改过的地方：baseline → final 的改动里，新的那一边有这个词——整词一样，或者是这个词后面接着 ' - . _ 的写法
    /// （GLM's、GLM-4：分词时这些算在同一个词里）。看的是改动的位置，不是数次数：别处本来就有的同一个词被删了，不影响这里改对的那个。
    /// 改动太多比不出来时：按次数，比 baseline 里多就算
    static func stillChanged(_ term: String, baseline: String, final: String) -> Bool {
        changedSpot(term, baseline: baseline, final: final) != nil
    }

    /// 同 stillChanged，返回它在 final 里是第几个词（tokens 的下标）：之后拿它对位置（见 replacement）
    static func changedSpot(_ term: String, baseline: String, final: String) -> Int? {
        let t = tokens(term).map(\.text)
        guard !t.isEmpty else { return nil }
        let a = tokens(baseline).map(\.text), b = tokens(final).map(\.text)
        func matches(at i: Int) -> Bool {
            guard i + t.count <= b.count else { return false }
            for k in 0..<t.count where b[i + k] != t[k] {
                // 最后一个词可以带着连接符往后接（GLM → GLM's、GLM-4），或者加了词尾（GLM → GLMs：复数、时态）
                guard k == t.count - 1, b[i + k].hasPrefix(t[k]) else { return false }
                let rest = b[i + k].dropFirst(t[k].count)
                guard let next = rest.first, "-_.'’".contains(next) || inflections.contains(String(rest)) else { return false }
            }
            return true
        }
        guard let hs = hunks(a, b) else {
            let count = { (s: [String]) in (0..<s.count).filter { i in i + t.count <= s.count && Array(s[i..<(i + t.count)]) == t }.count }
            let found = (0..<b.count).filter(matches)
            if found.count > count(a) { return found.first }
            // 韩文并起来的词（카카오톡，改前是 카카오 톡）：分词两边一样多，按原文里连着写的次数比
            if term.unicodeScalars.contains(where: isHangul), !term.contains(where: \.isWhitespace) {
                let n = { (s: String) in s.components(separatedBy: term).count - 1 }
                if n(final) > n(baseline), let r = final.range(of: term) {
                    return tokens(final).firstIndex { $0.range.lowerBound >= r.lowerBound }
                }
            }
            return nil
        }
        for (_, rb) in hs where !rb.isEmpty {
            for i in max(0, rb.lowerBound - t.count + 1)..<rb.upperBound where matches(at: i) { return i }
        }
        // 韩文去掉了一个空格、并成的词（카카오 톡 → 카카오톡）：分词一样，没有改动的那一段；看并起来的那两个字在不在这个词里
        // （一个字的词盖不住两个字，不看：以前这里 t.count == 1 时区间是 (bj+1)...bj，会闪退）
        guard t.count >= 2 else { return nil }
        let at = tokens(baseline), bt = tokens(final)
        for (_, bj) in spaceJoins(at, bt, hs) {
            for i in max(0, bj + 2 - t.count)...bj where matches(at: i) { return i }
        }
        return nil
    }

    /// 当时第 spot 个词起的 term（then 里）现在变成了什么：then → now 改动里盖住它的那一处，新的一边的词（删了是空的），
    /// 和其中对着它原来位置的那一个词（按在这一处里的先后对过去；那一处整个删了是 nil）。那里没动过、或者改动太多比不出来：nil
    static func replacement(at spot: Int, term: String, then: String, now: String) -> (words: [String], aligned: String?)? {
        let n = tokens(term).count
        let a = tokens(then).map(\.text), b = tokens(now).map(\.text)
        guard n > 0, let hs = hunks(a, b) else { return nil }
        let span = spot..<(spot + n)
        guard let (ra, rb) = hs.first(where: { $0.0.overlaps(span) }) else { return nil }
        let aligned = rb.isEmpty ? nil : b[rb.lowerBound + min(max(0, spot - ra.lowerBound), rb.count - 1)]
        return (Array(b[rb]), aligned)
    }

    /// word 是 term 接着打长了的（Wisp → Wispr）。不算的：带连接符往后接的（GLM's、GLM-4）、加了词尾的（GLMs、Wisped）——那算还在
    static func extends(_ word: String, _ term: String) -> Bool {
        guard word.count > term.count, word.hasPrefix(term), let next = word.dropFirst(term.count).first else { return false }
        return !"-_.'’".contains(next) && !inflections.contains(String(word.dropFirst(term.count)))
    }

    /// 词尾（和 judgeLatin 里“只是加减了词尾”那一条一样）
    static let inflections: Set<String> = ["s", "es", "ed", "ing"]

    // MARK: 拿不准的交给后台模型（/api/learn-words）

    /// 发给模型判断的“原来的 → 改成的”（评测的做法 C）：
    /// - 只发拿不准的词（terms：规则拿不准、要问模型的那几个）所在的那几处改动；同一次改的别处（改数字、改别的字）不发；
    /// - 按词对齐比改前改后，只要“替换”（两边都有字的改动），纯插入、纯删除不要；只要贴进去的那几句话里的改动；
    /// - 去掉两头的标点；汉字的改动两边各带最多 3 个没改的汉字（同在一串汉字里、也在贴进去的那段话里才带：
    ///   只换一个字时光发“越 → 月”谁也判断不了；用户自己在前后打的字不带）；
    /// - 每边最多 4 个英文词、8 个汉字，并且按后台的数法也放得下（fitsServer）；改成的那边全是虚词的不要；重复的合并；按出现的先后最多 4 处；
    /// - 不发：像密码、密钥、编号的词（looksLikeSecret），一边只有数字和符号、带 @、像网址的（privateLooking），
    ///   带控制字符、换行 / 分段符、双向文字控制符的（后台会整个拒掉）。
    /// 只发这几处，不发整句、不发输入框里别的字
    static func modelPairs(baseline: String, final: String, speech: [String], terms: Set<String>, limit: Int = 4) -> [(from: String, to: String)] {
        modelPairsWithEdges(baseline: baseline, final: final, speech: speech, terms: terms, limit: limit).map { ($0.from, $0.to) }
    }

    /// 发出去的一处，和它“改成的”那边两头外面紧挨着的别的改动（只算中文的那几处；见 changeNextTo、acceptsModelTerm）
    /// chinese：中文的那几处（不是 kanaGroups 来的）：收词时按中文的办法（要盖住改了的整段、两头不挨着别的改动）
    /// breaks：改成的那边（to）第几个词起是系统分词的一个新词（只算中文的那几处；见 acceptsModelTerm）
    /// optional：to 里隔着“一”“之”顺带并进来的那几段（“一”“之”加上那处改动，第几到第几个词）：模型给的词不碰它们也收（见 acceptsModelTerm）
    struct ModelPair { var from: String; var to: String; var edges: PairEdges?; var chinese: Bool; var breaks: Set<Int> = []; var optional: [Range<Int>] = [] }
    struct PairEdges: Equatable {
        struct Edge: Equatable { var gap: Int; var counts: Bool }   // 隔着几个没改的字（0 或 1），那处改动本身是不是要学、要问的
        var left: Edge?, right: Edge?
    }

    /// candidates：这次改动里判成要学、要问的词（corrections 的 learn 和 pending）：两头外面隔一个字的改动是不是这些，决定要不要盖住它
    static func modelPairsWithEdges(baseline: String, final: String, speech: [String], terms: Set<String>, candidates: Set<String> = [],
                                    limit: Int = 4) -> [ModelPair] {
        let wanted = terms.map { tokens($0).map(\.text) }.filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return [] }
        let a = tokens(baseline), b = tokens(final)
        guard let rawHs = hunks(a.map(\.text), b.map(\.text)) else { return [] }
        let marks = speechMarks(a, baseline: baseline, speech: speech)
        let hs = splitFunctionSwaps(rawHs, a, b, japanese: marks.japanese)
        let span = dictatedSpan(baseline: baseline, speech: speech)
        let inSpan = { (t: Token) in span.map { t.range.lowerBound >= $0.lowerBound && t.range.upperBound <= $0.upperBound } ?? true }
        var out: [ModelPair] = []
        let changedAt = changedIndex(b.count, hs)
        // 系统分词切出来的词（改后那一版；带前后的字时看一个字归哪个词）。只在中文的一处真的挨着别的改动时才切，只切那一行，
        // 按这一行是简体还是繁体切（不受输入框里别的字影响）；切过的行记下来
        var lineWords: [Range<String.Index>: [Range<String.Index>]] = [:]
        func wordsAround(_ i: String.Index) -> [Range<String.Index>] {
            let line = lineAround(i, in: final)
            if let w = lineWords[line] { return w }
            let w = segmenterWords(final, line: line)
            lineWords[line] = w
            return w
        }
        let candidateWords = candidates.map { tokens($0).map(\.text) }.filter { !$0.isEmpty }
        let countsHunk = { (h: Int) in candidateWords.contains { containsWords(b[hs[h].1].map(\.text), $0) } }
        // 日语、韩语的那几处（和 corrections 一样算）：问的是它们的词才发；它们用到的改动不按中文、英文的办法发
        let kana = kanaGroups(a, b, hs, baseline: baseline, final: final, inSpeech: marks.inSpeech, japanese: marks.japanese, clause: marks.clause)
        // 要发的那几处（原来的第几到第几个词，改成的第几到第几个词，是不是日语、韩语的）
        var regions: [(i1: Int, i2: Int, j1: Int, j2: Int, kana: Bool, optional: [Range<Int>])] = []
        // 能并进来的中文改动：本身也是要问的（改成的词里有拿不准的词；判成普通词、虚字的改动不并：他门在用越之暗面 的 门 → 们），
        // 替换，两边都是汉字；和这一处之间最多隔 1 个没改的汉字，并且不是虚字（剪映和月之暗面 隔着“和”，是两个词；“一”可以），
        // 不是 ・、々，中间不隔空格，都在贴进去的那段话里
        func hanTok(_ t: Token) -> Bool { t.kind == .han && isHan(t.text) && t.text != "々" }
        // （“一”除外：名字里常有，汪一搏 → 王一博、章一明 → 张一鸣）
        func gapTok(_ t: Token) -> Bool { hanTok(t) && !(t.text.first.map { $0 != "一" && functionChars.contains($0) } ?? false) }
        func touching(_ x: [Token], _ lo: Int, _ hi: Int) -> Bool {   // x[lo...hi] 一个挨一个
            lo >= hi || (lo..<hi).allSatisfy { x[$0].range.upperBound == x[$0 + 1].range.lowerBound }
        }
        // 隔着一个“一”“之”的另一处汉字改动，不是要问的也并进来（闻新一颜 → 文心一言：只问“言”时以前只发“一颜 → 一言”，
        // 整个词不在里面，模型只能回半截的“一言”）：“一”“之”连着的多半是同一个词（文心一言、月之暗面）。
        // 只在要问的这一处只有一个字时并（颜 → 言、越 → 月：光凭一个字谁也判断不了）；要问的已经是两个字以上的词（智谱、刘建国）
        // 不并，和以前一样（质朴之类 → 智谱之流、牛见过一家 → 刘建国一伙：并进来模型反而可能回“智谱之流”）。
        // 也不并的：那处改成的全是虚字（他们之 → …）；“一”“之”和那处改动在系统分词里是一个普通的词（之前、之后、一起、一齐：
        // 质朴之前 → 智谱之后 是两处各改各的）。并完照样每边不超过 8 个汉字。
        // 顺带并进来的那一段记成 optional：模型给的词只盖住要问的那段、不碰它，也收（质朴之流 → 智谱之流 回“智谱”）
        func wantedHunk(_ h: (Range<Int>, Range<Int>)) -> Bool { wanted.contains { containsWords(b[h.1].map(\.text), $0) } }
        var singleAsked = false   // 这一处要问的只有一个字（下面每一处开始并之前设）
        func mergeable(_ h: (Range<Int>, Range<Int>), joiner: Int?) -> Bool {
            guard !h.0.isEmpty, !h.1.isEmpty, h.0.allSatisfy({ hanTok(a[$0]) && inSpan(a[$0]) }), h.1.allSatisfy({ hanTok(b[$0]) }) else { return false }
            if wantedHunk(h) { return true }
            guard singleAsked, let g = joiner, joinerChars.contains(b[g].text), !h.1.allSatisfy({ b[$0].text.first.map(functionChars.contains) ?? false }) else { return false }
            let near = g < h.1.lowerBound ? h.1.lowerBound : h.1.upperBound - 1
            return !wordsAround(b[g].range.lowerBound).contains { $0.contains(b[g].range.lowerBound) && $0.contains(b[near].range.lowerBound) }
        }
        func mergeHan(_ h: (Range<Int>, Range<Int>), afterA i2: Int, afterB j2: Int) -> (upperA: Int, upperB: Int, optional: Bool)? {
            guard h.0.lowerBound >= i2, h.0.lowerBound - i2 <= 1, h.0.lowerBound - i2 == h.1.lowerBound - j2,
                  mergeable(h, joiner: h.1.lowerBound - j2 == 1 && joinerChars.contains(a[i2].text) ? j2 : nil),
                  (i2..<h.0.lowerBound).allSatisfy({ gapTok(a[$0]) && inSpan(a[$0]) }), (j2..<h.1.lowerBound).allSatisfy({ gapTok(b[$0]) }),
                  i2 > 0, j2 > 0, hanTok(a[i2 - 1]), hanTok(b[j2 - 1]),
                  touching(a, i2 - 1, h.0.upperBound - 1), touching(b, j2 - 1, h.1.upperBound - 1) else { return nil }
            return (h.0.upperBound, h.1.upperBound, !wantedHunk(h))
        }
        func mergeHan(_ h: (Range<Int>, Range<Int>), beforeA i1: Int, beforeB j1: Int) -> (lowerA: Int, lowerB: Int, optional: Bool)? {
            guard h.0.upperBound <= i1, i1 - h.0.upperBound <= 1, i1 - h.0.upperBound == j1 - h.1.upperBound,
                  mergeable(h, joiner: j1 - h.1.upperBound == 1 && joinerChars.contains(a[i1 - 1].text) ? j1 - 1 : nil),
                  (h.0.upperBound..<i1).allSatisfy({ gapTok(a[$0]) && inSpan(a[$0]) }), (h.1.upperBound..<j1).allSatisfy({ gapTok(b[$0]) }),
                  i1 < a.count, j1 < b.count, hanTok(a[i1]), hanTok(b[j1]),
                  touching(a, h.0.lowerBound, i1), touching(b, h.1.lowerBound, j1) else { return nil }
            return (h.0.lowerBound, h.1.lowerBound, !wantedHunk(h))
        }
        for (n, (ra, rb)) in hs.enumerated() where !ra.isEmpty && !rb.isEmpty && !kana.claimed.contains(n) {
            if !ra.allSatisfy({ inSpan(a[$0]) }) { continue }
            // 这一处改成的词里有拿不准的那几个词之一，才发
            let newWords = b[rb].map(\.text)
            guard wanted.contains(where: { containsWords(newWords, $0) }) else { continue }
            var i1 = ra.lowerBound, i2 = ra.upperBound, j1 = rb.lowerBound, j2 = rb.upperBound
            while i1 < i2, a[i1].kind == .punct { i1 += 1 }
            while i2 > i1, a[i2 - 1].kind == .punct { i2 -= 1 }
            while j1 < j2, b[j1].kind == .punct { j1 += 1 }
            while j2 > j1, b[j2 - 1].kind == .punct { j2 -= 1 }
            guard i1 < i2, j1 < j2 else { continue }
            // 同一个词里另一处也要问的改动并进来，作为一处发（同艺千闻 → 通义千问 以前分成“同艺千 → 通义千”“千闻的 → 千问的”
            // 两处发，模型回的半截都被收下了）。并完每边超过 8 个汉字、放不下的：不并，照旧一处一处发
            let single = (i1, i2, j1, j2)
            singleAsked = j2 - j1 == 1 && b[j1].kind == .han
            var optional: [Range<Int>] = []   // 改成的那边第几到第几个词（“一”“之”加上顺带并进来的那处改动）
            var m = n
            while m + 1 < hs.count, let r = mergeHan(hs[m + 1], afterA: i2, afterB: j2) {
                if r.optional { optional.append(j2..<r.upperB) }
                (i2, j2) = (r.upperA, r.upperB); m += 1
            }
            m = n
            while m > 0, let r = mergeHan(hs[m - 1], beforeA: i1, beforeB: j1) {
                if r.optional { optional.append(r.lowerB..<j1) }
                (i1, j1) = (r.lowerA, r.lowerB); m -= 1
            }
            if a[i1..<i2].filter({ $0.kind == .han }).count > 8 || b[j1..<j2].filter({ $0.kind == .han }).count > 8 {
                (i1, i2, j1, j2) = single
                optional = []
            }
            regions.append((i1, i2, j1, j2, false, optional))
        }
        for g in kana.groups where terms.contains(g.term) {
            regions.append((g.ra.lowerBound, g.ra.upperBound, g.rb.lowerBound, g.rb.upperBound, true, []))
        }
        regions = regions.enumerated().sorted { ($0.element.i1, $0.offset) < ($1.element.i1, $1.offset) }.map(\.element)
        for region in regions {
            var (i1, i2, j1, j2) = (region.i1, region.i2, region.j1, region.j2)
            if !region.kana {
                // 汉字两边各带最多 3 个没改的字（同在一串汉字里、也在贴进去的那段话里；不跨过 ・ 这类间隔号、々）。
                // 两边轮流带，带上以后每边还得在 8 个汉字以内：放得下的和以前带的一样多；放不下的少带几个，不再整处丢掉
                // （以前先各带 3 个再看，句子中间改了 3 个字以上的——3 + 3 + 3 = 9——从来发不出去）
                let han = { (t: ArraySlice<Token>) in t.filter { $0.kind == .han }.count }
                // 要带的这个字和外面紧挨着的别的改动在系统分词的同一个词里：它是那个词的一部分（质朴平抬 → 智谱平台 的“平”，平台），
                // 不带，不然模型会回“智谱平”这样的半截。不在一个词里的照带（越之暗面磨型 → 月之暗面模型 的“面”）
                func partOfOtherChange(_ k: Int, _ step: Int) -> Bool {
                    let n = k + step
                    guard n >= 0, n < b.count, changedAt[n] != nil, b[n].kind == .han,
                          b[min(k, n)].range.upperBound == b[max(k, n)].range.lowerBound else { return false }
                    return wordsAround(b[k].range.lowerBound).contains { $0.contains(b[k].range.lowerBound) && $0.contains(b[n].range.lowerBound) }
                }
                var left = 0, right = 0, grew = true
                while grew {
                    grew = false
                    if left < 3, i1 > 0, j1 > 0, a[i1 - 1].kind == .han, b[j1 - 1].kind == .han, a[i1 - 1].text == b[j1 - 1].text,
                       !isDot(a[i1 - 1]), a[i1 - 1].text != "々", inSpan(a[i1 - 1]), a[i1].kind == .han || b[j1].kind == .han,
                       !partOfOtherChange(j1 - 1, -1), han(a[(i1 - 1)..<i2]) <= 8, han(b[(j1 - 1)..<j2]) <= 8 { i1 -= 1; j1 -= 1; left += 1; grew = true }
                    if right < 3, i2 < a.count, j2 < b.count, a[i2].kind == .han, b[j2].kind == .han, a[i2].text == b[j2].text,
                       !isDot(a[i2]), a[i2].text != "々", inSpan(a[i2]), a[i2 - 1].kind == .han || b[j2 - 1].kind == .han,
                       !partOfOtherChange(j2, 1), han(a[i1...i2]) <= 8, han(b[j1...j2]) <= 8 { i2 += 1; j2 += 1; right += 1; grew = true }
                }
            } else {
                // 日语、韩语：两边轮流各带最多 3 个没改的字（汉字、假名、韩文，不跨过标点和 ・），每边加起来不超过 12 个：
                // 改得长的少带几个，不整处丢掉
                // 带上之后两边都要放得下：每边不超过 12 个字，并且按后台的数法（fitsServer：韩文隔着空格的词最多 4 个）也收
                func fits(_ i1: Int, _ i2: Int, _ j1: Int, _ j2: Int) -> Bool {
                    let o = a[i1..<i2], n = b[j1..<j2]
                    guard o.filter({ $0.kind == .han }).count <= kanaCap, n.filter({ $0.kind == .han }).count <= kanaCap else { return false }
                    let from = o.isEmpty ? "" : String(baseline[o.first!.range.lowerBound..<o.last!.range.upperBound])
                    let to = n.isEmpty ? "" : String(final[n.first!.range.lowerBound..<n.last!.range.upperBound])
                    return fitsServer(from) && fitsServer(to)
                }
                var left = 0, right = 0, grew = true
                while grew {
                    grew = false
                    if left < 3, i1 > 0, j1 > 0, isLetterToken(a[i1 - 1]), a[i1 - 1].text == b[j1 - 1].text, marks.inSpeech[i1 - 1],
                       fits(i1 - 1, i2, j1 - 1, j2) { i1 -= 1; j1 -= 1; left += 1; grew = true }
                    if right < 3, i2 < a.count, j2 < b.count, isLetterToken(a[i2]), a[i2].text == b[j2].text, marks.inSpeech[i2],
                       fits(i1, i2 + 1, j1, j2 + 1) { i2 += 1; j2 += 1; right += 1; grew = true }
                }
            }
            guard i1 < i2, j1 < j2 else { continue }   // 插进来的：两边一个字都带不上就判断不了
            let cap = region.kana ? kanaCap : 8
            let old = Array(a[i1..<i2]), new = Array(b[j1..<j2])
            guard old.filter({ $0.kind == .word }).count <= 4, new.filter({ $0.kind == .word }).count <= 4,
                  old.filter({ $0.kind == .han }).count <= cap, new.filter({ $0.kind == .han }).count <= cap else { continue }
            let content = new.filter { $0.kind != .punct }.map { $0.text.lowercased() }
            if content.allSatisfy({ stopWords.contains($0) }) { continue }
            if (old + new).contains(where: { $0.kind == .word && looksLikeSecret($0.text) }) { continue }
            // 哪边有一串 4 位以上的数（卡号、电话、编号：Gira 1234 5678 → Jira 4111 1111），整处不发
            if (old + new).contains(where: { $0.kind == .word && isDigitRun($0.text) }) { continue }
            let from = String(baseline[old[0].range.lowerBound..<old[old.count - 1].range.upperBound])
            let to = String(final[new[0].range.lowerBound..<new[new.count - 1].range.upperBound])
            guard fitsServer(from), fitsServer(to), !privateLooking(from), !privateLooking(to),
                  !(from + to).unicodeScalars.contains(where: forbidden) else { continue }
            var edges: PairEdges?
            if !region.kana {
                func edge(_ at: Int, _ step: Int) -> PairEdges.Edge? {
                    neighbourChange(b, from: at, step: step, changedAt: changedAt, counts: countsHunk).map { .init(gap: $0.gap, counts: $0.gap == 1 || countsHunk($0.hunk)) }
                }
                edges = PairEdges(left: edge(j1, -1), right: edge(j2 - 1, 1))
            }
            // 中文的那几处：改了的那一段里系统分词的词界（百度|假 期：模型回“百度”只要盖住“百度”这个词里改了的部分）。
            // 只算后面那个词往后接到没改的字里的（假期 的“期”没改）；到改了的那段末尾就完的不算（痛意前文 → 通义千问 整个听错了，
            // 通义|千问 也要整个盖住，“通义”不收）
            var breaks = Set<Int>()
            let changedHere = (j1..<j2).filter { changedAt[$0] != nil }
            if !region.kana, changedHere.count >= 2, let last = changedHere.last {
                let words = wordsAround(b[j1].range.lowerBound)
                for j in (j1 + 1)..<j2 where words.contains(where: { $0.lowerBound == b[j].range.lowerBound && $0.upperBound > b[last].range.upperBound }) {
                    breaks.insert(j - j1)
                }
            }
            if !out.contains(where: { $0.from == from && $0.to == to }) {
                out.append(ModelPair(from: from, to: to, edges: edges, chinese: !region.kana, breaks: breaks,
                                     optional: region.optional.map { ($0.lowerBound - j1)..<($0.upperBound - j1) }))
            }
            if out.count >= limit { break }
        }
        return out
    }

    /// words 里有没有连着的 t（最后一个词可以带着连接符往后接、或者加了词尾：GLM-4、GLMs，和 changedSpot 一样）
    static func containsWords(_ words: [String], _ t: [String]) -> Bool {
        guard !t.isEmpty, words.count >= t.count else { return false }
        return (0...(words.count - t.count)).contains { i in
            (0..<t.count).allSatisfy { k in
                if words[i + k] == t[k] { return true }
                guard k == t.count - 1, words[i + k].hasPrefix(t[k]) else { return false }
                let rest = words[i + k].dropFirst(t[k].count)
                return rest.first.map { "-_.'’".contains($0) } == true || inflections.contains(String(rest))
            }
        }
    }

    /// 后台（checkPairs）收不收这一边：去掉两头空白后 UTF-16 不超过 80；汉字、假名换成空格后，
    /// 字母 / 数字连成的串不超过 4 个（gpt-5 算两个：后台按所有非字母数字切开）；汉字、假名（含中日文标点）不超过 14 个。
    /// 这里当成汉字、假名的范围比后台宽一点（宽出来的都是符号）：只会多算、不会少算，发出去的后台都收
    static func fitsServer(_ side: String) -> Bool {
        let t = side.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.utf16.count <= 80 else { return false }
        var words = 0, compact = 0, inWord = false
        for u in t.unicodeScalars {
            if serverCompact(u) { compact += 1; inWord = false; continue }
            let w: Bool
            switch u.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .otherNumber: w = true
            default: w = false
            }
            if w, !inWord { words += 1 }
            inWord = w
        }
        return words <= 4 && compact <= 14
    }

    /// 后台按汉字、平假名、片假名数的字（Script_Extensions），往宽里取：CJK 部首、符号和标点、假名、笔画、带圈和方框的字、
    /// 汉字各区、半角片假名、假名扩展
    private static func serverCompact(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x2E80...0x2FDF, 0x3000...0x30FF, 0x31C0...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F,
             0xFF61...0xFF9F, 0x1AFF0...0x1B16F, 0x1F200...0x1F2FF, 0x20000...0x3FFFF: return true
        default: return false
        }
    }

    /// 一个词是 4 位以上的数（中间可以有连接符：4111-1111、2026.11.25），没有字母
    static func isDigitRun(_ w: String) -> Bool { !w.contains(where: \.isLetter) && w.filter(\.isNumber).count >= 4 }

    /// 不发给模型的改动：一边只有数字和符号（电话号码、金额、编号）、带 @（邮箱、账号）、像网址的
    static func privateLooking(_ side: String) -> Bool {
        if side.contains("@") || !side.contains(where: \.isLetter) { return true }
        let l = side.lowercased()
        if l.contains("://") || l.hasPrefix("www.") || l.contains(" www.") { return true }
        // 域名（example.com、say.here 不算：后缀得是常见的那些）、带路径的（github.com/x）
        return l.range(of: #"[a-z0-9-]\.(com|net|org|io|ai|dev|app|co|cn|me|info|xyz|gov|edu|so|sh|ly|tv|us|uk|de|jp)(?![a-z0-9])"#,
                       options: .regularExpression) != nil
            || l.range(of: #"[a-z0-9-]\.[a-z]{2,}/[^\s]"#, options: .regularExpression) != nil
    }

    /// 模型说要学的词能不能收（后台也是这么挑的，这里再核一遍）：是那一处“改成的”里完整的词（不是半个词），
    /// 不在“原来的”里，不超过词表的长度，并且盖住了发出去时拿不准的某个词（asked）——规则特意不学的改动不能借模型学进来
    /// 改成的那边每个词属于第几处改动（没改的是 nil）
    static func changedIndex(_ count: Int, _ hs: [(Range<Int>, Range<Int>)]) -> [Int?] {
        var out = [Int?](repeating: nil, count: count)
        for (n, h) in hs.enumerated() { for j in h.1 where j < count { out[j] = n } }
        return out
    }

    /// 常见的姓（前一百个左右）：以它们开头的名字是人名，后面接着“今天”“下午”这类词也照旧当场学
    static let commonSurnames = Set<Character>("王李张刘陈杨黄赵吴周徐孙马朱胡郭何高林罗郑梁谢宋唐许韩冯邓曹彭曾肖田董袁潘于蒋蔡余杜叶程苏魏吕丁任沈姚卢姜崔钟谭陆汪范金石廖贾夏韦付方白邹孟熊秦邱江尹薛闫段雷侯龙史陶黎贺顾毛郝龚邵万钱严覃武戴莫孔向汤")

    /// 系统分词把 s 的这一行切成的词（按这一行是简体还是繁体切）
    static func segmenterWords(_ s: String, line: Range<String.Index>) -> [Range<String.Index>] {
        let tk = NLTokenizer(unit: .word)
        tk.string = s
        tk.setLanguage(NLLanguageRecognizer.dominantLanguage(for: String(s[line])) == .traditionalChinese ? .traditionalChinese : .simplifiedChinese)
        return tk.tokens(for: line)
    }

    /// 词里面连着前后的字（文心一言、月之暗面）：隔着它的两处改动可能是同一个词
    static let joinerChars: Set<String> = ["一", "之"]

    /// 从改成的那边第 from 个词往 step 方向看，同一串汉字里（不隔空格），有没有别的改动挨着：
    /// 紧挨着（gap 0）的，那个字不是虚字（章伟再开会 的 再 → 在 是改错别字，不算）；只隔着一个“一”“之”（gap 1）的，
    /// 那处改动本身也要学、要问（counts）才算。隔着别的字（说、用、找……）的是两个词（李名说越之暗面）。返回 gap 和那是第几处改动。
    /// 紧挨着的那处是不是要学、要问，由调用的一方看（见 changeNextTo、acceptsModelTerm）
    static func neighbourChange(_ b: [Token], from at: Int, step: Int, changedAt: [Int?], counts: (Int) -> Bool) -> (gap: Int, hunk: Int)? {
        func han(_ k: Int) -> Bool { k >= 0 && k < b.count && b[k].kind == .han && isHan(b[k].text) && b[k].text != "々" }
        func touching(_ x: Int, _ y: Int) -> Bool { let (l, r) = x < y ? (x, y) : (y, x); return b[l].range.upperBound == b[r].range.lowerBound }
        func function(_ k: Int) -> Bool { b[k].text.first.map(functionChars.contains) ?? false }
        let k = at + step
        guard han(at), han(k), touching(at, k) else { return nil }
        if let h = changedAt[k] {
            guard changedAt[at] != h, !function(k) else { return nil }
            return (0, h)
        }   // （紧挨着的：要学要问的都算；不是的——模型 这样的普通词——只在这头的字是“一”“之”时算：一言 紧挨着 文心）
        guard joinerChars.contains(b[k].text) else { return nil }
        let k2 = k + step
        guard han(k2), touching(k, k2), let h = changedAt[k2], !function(k2), counts(h) else { return nil }
        return (1, h)
    }

    /// 改成的那边 r 这几个词两头有没有挨着别的改动（见 neighbourChange）：隔一个字的，或者紧挨着一处要学要问的；
    /// 紧挨着一处普通的改动时，只在这头的字是“一”“之”时算（一言 紧挨着 文心 算；月之暗面 紧挨着 模型 的 模 不算）
    static func changeNextTo(_ b: [Token], _ r: Range<Int>, changedAt: [Int?], own: Int, counts: (Int) -> Bool) -> Bool {
        guard !r.isEmpty else { return false }
        for (at, step) in [(r.lowerBound, -1), (r.upperBound - 1, 1)] {
            guard let n = neighbourChange(b, from: at, step: step, changedAt: changedAt, counts: counts), n.hunk != own else { continue }
            if n.gap == 1 || counts(n.hunk) || joinerChars.contains(b[at].text) { return true }
        }
        return false
    }

    /// 两边一对一换掉的虚字（同音的错别字）：名字和它挨着改时（刘洋再 → 刘阳在）diff 成一处，问出去的词成了“阳在”，
    /// 模型回“刘阳”也收不下。按这些拆开（只拆中文：一对一替换、两边都是汉字、不在日语小句里）。
    /// 只拆这一处末尾的（虚字跟在名字后面：刘阳在、孙莉说、吴潮已）；开头的不拆（的悟 → 得物 是牌子名整个听错了）
    static let functionSwaps: Set<String> = Set("再在 在再 所说 说所 做作 作做 以已 已以 的得 得的 的地 地的 得地 地得".split(separator: " ").map(String.init))
    static func splitFunctionSwaps(_ hs: [(Range<Int>, Range<Int>)], _ a: [Token], _ b: [Token], japanese: [Bool]) -> [(Range<Int>, Range<Int>)] {
        var out: [(Range<Int>, Range<Int>)] = []
        for (ra, rb) in hs {
            guard ra.count == rb.count, ra.count >= 2, !japanese[ra.lowerBound],
                  ra.allSatisfy({ isHan(a[$0].text) }), rb.allSatisfy({ isHan(b[$0].text) }) else { out.append((ra, rb)); continue }
            let i1 = ra.lowerBound, j1 = rb.lowerBound
            var i2 = ra.upperBound, j2 = rb.upperBound
            var tail: (Range<Int>, Range<Int>)?
            if i2 - i1 >= 2, functionSwaps.contains(a[i2 - 1].text + b[j2 - 1].text) { tail = ((i2 - 1)..<i2, (j2 - 1)..<j2); i2 -= 1; j2 -= 1 }
            out.append((i1..<i2, j1..<j2))
            if let tail { out.append(tail) }
        }
        return out
    }

    /// term 在 b 里是哪几个词（和 near 那几个词有重叠的那一处）
    static func tokenRange(of term: String, in b: [Token], overlapping near: Range<Int>) -> Range<Int>? {
        let t = tokens(term).map(\.text)
        guard !t.isEmpty, b.count >= t.count else { return nil }
        for i in 0...(b.count - t.count) where i < near.upperBound && i + t.count > near.lowerBound && b[i..<(i + t.count)].map(\.text) == t {
            return i..<(i + t.count)
        }
        return nil
    }

    /// chinese：这一处是不是中文的（modelPairsWithEdges 给的；nil 时按内容猜：两边改了的全是汉字、没有假名韩文）。
    /// 只有汉字的日语（斉藤部町、 → 斎藤部長、）是日语的那一处，按日语的办法收
    /// breaks：to 里系统分词的新词从第几个词起（modelPairsWithEdges 给的）：只有一处连着改了的、跨了两个词时（白杜价期 → 百度假期），
    /// 模型给的词只要盖住它碰到的那几个词里改了的部分（百度），不用连“假”一起盖住
    /// optional：to 里顺带并进来的那几段（见 ModelPair.optional）：模型给的词要么连它们一起整段盖住，要么一点不碰、只盖住别的改动
    static func acceptsModelTerm(_ term: String, from: String, to: String, asked: Set<String>, edges: PairEdges? = nil, chinese: Bool? = nil,
                                 breaks: Set<Int> = [], optional: [Range<Int>] = []) -> Bool {
        let t = tokens(term).map(\.text), toWords = tokens(to).map(\.text)
        guard !t.isEmpty, term.count <= Vocabulary.maxTermLength, !from.contains(term) else { return false }
        guard (0...max(0, toWords.count - t.count)).contains(where: { i in i + t.count <= toWords.count && Array(toWords[i..<(i + t.count)]) == t })
        else { return false }
        // 中文：要盖住这一处改了的整段（改成的那边从第一个改了的字到最后一个，中间没改的也算），只能往两边多带没改的字：
        // 同艺千闻 → 通义千问 回“通义千”“千问”这样的半截不收。只看两边改了的全是汉字、没有假名韩文的：日语、韩语的
        // 改动常连着助词一起改（スラッグに → スラックで、쿠파를 → 쿠팡을），按以前的办法收
        let fromToks = tokens(from), toToks = tokens(to), fromWords = fromToks.map(\.text)
        let kanaOrHangul = (from + to).unicodeScalars.contains { isKanaLetter($0) || isHangul($0) }
        if chinese ?? !kanaOrHangul, !kanaOrHangul, let hs = hunks(fromWords, toWords),
           hs.allSatisfy({ h in h.0.allSatisfy { isHan(fromToks[$0].text) } && h.1.allSatisfy { isHan(toToks[$0].text) } }) {
            let all = hs.map(\.1).filter { !$0.isEmpty }
            // 盖住所有改了的（以前的办法），或者：不碰顺带并进来的那几段（质朴之流 → 智谱之流 回“智谱”），只盖住剩下的改动
            let required = all.filter { c in !optional.contains { $0.contains(c.lowerBound) } }
            func fits(_ changed: [Range<Int>], avoiding: [Range<Int>]) -> Bool {
                guard let lo = changed.map(\.lowerBound).min(), let hi = changed.map(\.upperBound).max() else { return true }
                // 这一处外面紧挨着别的改动（见 modelPairsWithEdges 的 edges）：词的头、尾离它 0 个字，或者隔着一个不是连词助词的字
                // 而那处改动本身也要学、要问，就得把它也盖住——这一处里盖不到，就不收（闻新一颜 只问“言”时，模型回的“一言”）
                // edge：词这一头的字。紧挨着的：那处要学要问、或者这头的字是“一”“之”（一言）就不收；
                // 隔一个字的：隔着“一”“之”、那处要学要问才不收
                func clear(_ e: PairEdges.Edge?, inside: [String], edge: String) -> Bool {
                    guard let e else { return true }
                    let gap = inside.count + e.gap
                    if gap == 0 { return !(e.counts || joinerChars.contains(edge)) }
                    if gap == 1, e.counts, inside.isEmpty || joinerChars.contains(inside[0]) { return false }
                    return true
                }
                // 只有一处连着改了的：按词界切成几段，碰到的每一段都要盖住；几处并起来的（同艺千闻）照旧整段都要盖住
                var segments = [lo..<hi]
                if changed.count == 1 {
                    segments = []
                    var s0 = lo
                    for k in (lo + 1)..<max(lo + 1, hi) where breaks.contains(k) { segments.append(s0..<k); s0 = k }
                    segments.append(s0..<hi)
                }
                func covers(_ i: Int) -> Bool {
                    let tr = i..<(i + t.count)
                    let touched = segments.filter { $0.overlaps(tr) }
                    return !touched.isEmpty && touched.allSatisfy { i <= $0.lowerBound && i + t.count >= $0.upperBound }
                }
                return (0...max(0, toWords.count - t.count)).contains(where: { i in
                    covers(i) && i + t.count <= toWords.count && Array(toWords[i..<(i + t.count)]) == t
                        && !avoiding.contains { $0.overlaps(i..<(i + t.count)) }
                        && clear(edges?.left, inside: Array(toWords[0..<i]), edge: t[0])
                        && clear(edges?.right, inside: Array(toWords[(i + t.count)...]), edge: t[t.count - 1])
                })
            }
            guard fits(all, avoiding: []) || (!optional.isEmpty && !required.isEmpty && fits(required, avoiding: optional)) else { return false }
        }
        // 盖住了拿不准的词（越 → 月 问的是“月”，模型给“月之暗面”），或者是它的一部分。
        // 韩文：问的是一个词（并起来的、改了的那个），模型给的多出隔着空格的整个词（라인프렌즈 → 라인프렌즈 스토어）不收
        let chunks = { (s: String) in s.split(whereSeparator: \.isWhitespace).count }
        let hangul = term.unicodeScalars.contains(where: isHangul)
        return asked.contains { u in
            let ut = tokens(u).map(\.text)
            if containsWords(ut, t) { return true }
            return containsWords(t, ut) && !(hangul && chunks(term) > chunks(u))
        }
    }

    /// 改成的那边全是这些的替换不发（评测的 STOP_EN / STOP_ZH）
    private static let stopWords: Set<String> = Set("""
        a an the to of and or is are was were be been it this that these those in on at for with by from as i you we they he she me my our your
        """.split(whereSeparator: \.isWhitespace).map(String.init)).union("的地得在再做作他她它们门是事有又一以已位为了着过吗呢吧啊么这那哪你我也都就还很不没把被给和与或而但".map(String.init))

    /// 后台不收的字符：控制字符、换行 / 分段符、双向文字控制符（零宽连接符可以）
    private static func forbidden(_ u: Unicode.Scalar) -> Bool {
        if u.properties.generalCategory == .control || u.properties.generalCategory == .lineSeparator
            || u.properties.generalCategory == .paragraphSeparator { return true }
        return (0x202A...0x202E).contains(u.value) || (0x2066...0x2069).contains(u.value) || u.value == 0x200E || u.value == 0x200F || u.value == 0x061C
    }

    /// 贴进去的那几句话在 baseline 里的范围（和 corrections 一样：从后往前找每一句）
    static func dictatedSpan(baseline: String, speech: [String]) -> Range<String.Index>? {
        var lo: String.Index?, hi: String.Index?
        var upTo = baseline.endIndex
        for line in speech.reversed() where line.count >= 2 {
            guard let r = baseline.range(of: line, options: .backwards, range: baseline.startIndex..<upTo)
                ?? baseline.range(of: line, options: .backwards) else { continue }
            lo = min(lo ?? r.lowerBound, r.lowerBound)
            hi = max(hi ?? r.upperBound, r.upperBound)
            if r.lowerBound < upTo { upTo = r.lowerBound }
        }
        guard let lo, let hi, lo < hi else { return nil }
        return lo..<hi
    }

    /// term 在 text 里作为完整的词出现了几次（按 tokens 切开比：Wisp 不算在 Wispr 里）
    static func occurrences(of term: String, in text: String) -> Int {
        let t = tokens(term).map(\.text), s = tokens(text).map(\.text)
        guard !t.isEmpty, s.count >= t.count else { return 0 }
        var n = 0
        for i in 0...(s.count - t.count) where s[i] == t[0] && Array(s[i..<(i + t.count)]) == t { n += 1 }
        return n
    }

    /// 中日韩文字（词和词之间不空格的文字）
    static func isCompact(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        switch v {
        case 0x3005, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true   // 3005：々（佐々木）
        default: return false
        }
    }

    // MARK: 对比

    /// 两串词之间不一样的地方：每处是（原来的第几到第几个词, 改后的第几到第几个词），其中一边可以为空（纯删除 / 纯插入）。
    /// 差别太大（去掉相同的头尾后还剩很多）返回 nil
    static func hunks(_ a: [String], _ b: [String]) -> [(Range<Int>, Range<Int>)]? {
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        let am = Array(a[p..<(a.count - s)]), bm = Array(b[p..<(b.count - s)])
        guard am.count + bm.count <= 3000 else { return nil }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in bm.difference(from: am) {
            switch change {
            case .remove(let o, _, _): removed.insert(o)
            case .insert(let o, _, _): inserted.insert(o)
            }
        }
        var out: [(Range<Int>, Range<Int>)] = []
        var i = 0, j = 0
        while i < am.count || j < bm.count {
            let i0 = i, j0 = j
            while i < am.count, removed.contains(i) { i += 1 }
            while j < bm.count, inserted.contains(j) { j += 1 }
            if i > i0 || j > j0 {
                out.append(((p + i0)..<(p + i), (p + j0)..<(p + j)))
            } else {
                i += 1; j += 1   // 没变的一对
            }
        }
        return out
    }

    // MARK: 判断一处改动

    private struct Verdict { var term: String; var from: String; var sure: Bool; var modelOnly = false; var pairKeyed = false; var noModel = false }

    private static func judge(_ a: [Token], _ ra: Range<Int>, _ b: [Token], _ rb: Range<Int>, in final: String, baseline: String,
                              lines: LineCache) -> Verdict? {
        // 两头的标点不算（“JRM，” → “GLM。”），中间还夹着标点的是改了句子结构
        var ra = ra, rb = rb
        while let f = ra.first, a[f].kind == .punct { ra = (f + 1)..<ra.upperBound }
        while let l = ra.last, a[l].kind == .punct { ra = ra.lowerBound..<l }
        while let f = rb.first, b[f].kind == .punct { rb = (f + 1)..<rb.upperBound }
        while let l = rb.last, b[l].kind == .punct { rb = rb.lowerBound..<l }
        guard !ra.isEmpty, !rb.isEmpty else { return nil }
        var old = Array(a[ra])
        guard !old.contains(where: { $0.kind == .punct }), !b[rb].contains(where: { $0.kind == .punct }) else { return nil }
        let oldWords = old.filter { $0.kind == .word }.count, oldHan = old.count - oldWords
        guard oldWords <= 4, oldHan <= 6 else { return nil }
        let newWords = b[rb].filter { $0.kind == .word }.count, newHan = rb.count - newWords
        if newWords > 0, newHan > 0 {
            // 改词的时候顺手在旁边加了几个字（“JRM 存档” → “GLM 的存档”）：原来的全是拉丁字母的话，只看新的里面拉丁字母的那一段
            guard oldHan == 0 else { return nil }
            var lead = 0
            while b[rb.lowerBound + lead].kind == .word { lead += 1 }
            var trail = 0
            while b[rb.upperBound - 1 - trail].kind == .word { trail += 1 }
            if lead == newWords { rb = rb.lowerBound..<(rb.lowerBound + lead) }
            else if trail == newWords { rb = (rb.upperBound - trail)..<rb.upperBound }
            else { return nil }
        }
        // 词尾的所有格 's（GLM's、JRM’s）不算词的一部分：学 GLM，不学 GLM's。
        // 只裁 's：别的缩写（don't、it'll）裁了就不是原来的词；O'Brien 这样撇号在前面的不是所有格
        var new = Array(b[rb])
        func possessive(_ x: inout [Token], in source: String) -> Bool {
            guard let t = x.last, t.kind == .word, t.text.count >= 3, t.text.hasSuffix("'s") || t.text.hasSuffix("’s") else { return false }
            let stem = String(t.text.dropLast(2))
            guard stem.contains(where: { (c: Character) in c.isLetter }) else { return false }
            x[x.count - 1] = Token(text: stem, range: t.range.lowerBound..<source.index(t.range.upperBound, offsetBy: -2), kind: .word)
            return true
        }
        let trimmed = [possessive(&old, in: baseline), possessive(&new, in: final)].contains(true)
        // 只加了 / 删了 's（the CEO plan → the CEO's plan、Apple → Apple's），或者 's 换掉了旁边的字（iPhone 的 → iPhone's）：
        // 裁完两边一样、或者改成的那几个词原来就在，没改词，不学
        if trimmed, old.map(\.text) == new.map(\.text) || containsWords(old.map(\.text), new.map(\.text)) { return nil }
        let from = old.map(\.text).joined(separator: " ")
        let term = String(final[new[0].range.lowerBound..<new[new.count - 1].range.upperBound])
        // 像密码、密钥、编号的：不学，也不进“再见到一次才学”的单子（那张单子明文存在设置里）
        guard term.count <= 40, !term.contains(where: \.isNewline), !looksLikeSecret(term) else { return nil }
        if new[0].kind == .word {
            return judgeLatin(old: old, new: new, term: term, from: from, b: b, start: rb.lowerBound, in: final)
        }
        return judgeHan(old: old, new: new, from: from, in: final, baseline: baseline, lines: lines)
    }

    // MARK: 日语、韩语

    /// 日语、韩语要交给模型的一处（corrections 和 modelPairs 共用）：原来的、改成的第几到第几个词，学的词（改成的那一截原文）、原来的那一截
    struct KanaGroup {
        var ra: Range<Int>, rb: Range<Int>
        var term: String, from: String
    }

    /// 发给模型时每边最多几个汉字、假名、韩文（带上前后没改的字以后；片假名、韩文的词比汉字长）
    static let kanaCap = 12

    /// 日语、韩语的改动：本机判断不了读音（片假名外来词、送假名、韩文同音、日语的汉字），只交给模型（modelOnly）。
    /// - 哪些算：改动里有韩文；或者这句话是日语（isJapaneseText：按贴进去的那句话算，用户自己打的字、颜文字不算）、改动里有假名或全是汉字；
    ///   不是日语的句子（中文）里只算改假名词本身（两边都有假名：ユニクル → ユニクロ）。没有假名、韩文的改动照旧按中文、英文判断。
    /// - 同一个词里隔着不到 2 个字的几处改动并成一处（ワイスパ → ウィスパー、メール → メッセージ），再扩到整个片假名词、整个韩文词
    ///   （前后不隔空格的韩文，카카오 독 → 카카오톡）：不发半个词。
    /// - 韩文去掉的空格（카카오 톡 → 카카오톡、삼성 전자 서비스 → 삼성전자서비스）算改动，同一个词里的几处并成一处；
    ///   空格后面是助词、补助动词、依存名词的（슬랙 에、보내 줘、할 수）是改空格的习惯，不算。
    /// - 插进来的字：只算词中间的（前后两个字之间原来没有空格），只有假名、韩文、长音；只插了个 ー 的要跟在片假名后面。
    /// - 只换了词尾助词的不算（韩文：词干一样，只是词尾的助词换了、加了、去了；日语：换的是助词，前面是汉字或片假名）。
    /// - 假名 → 英文（ちゃっとじーぴーてぃー → ChatGPT）也算。
    /// claimed：这些改动（hunks 的下标）归日语、韩语这边，不再按中文、英文判断；joins：其中去掉了几个空格
    static func kanaGroups(_ a: [Token], _ b: [Token], _ hs: [(Range<Int>, Range<Int>)], baseline: String, final: String,
                           inSpeech: [Bool], japanese: [Bool], clause: [Int]) -> (groups: [KanaGroup], claimed: Set<Int>, joins: Int) {
        // 没改的词两边一一对上：改成的第 j 个词是原来的第几个
        var bToA = [Int?](repeating: nil, count: b.count)
        do {
            var i = 0, j = 0
            for (ra, rb) in hs + [(a.count..<a.count, b.count..<b.count)] {
                while i < ra.lowerBound, j < rb.lowerBound { bToA[j] = i; i += 1; j += 1 }
                i = ra.upperBound; j = rb.upperBound
            }
        }
        struct Item { var ra: Range<Int>; var rb: Range<Int>; var hunk: Int?; var join: Bool }
        var items: [Item] = hs.enumerated().map { Item(ra: $1.0, rb: $1.1, hunk: $0, join: false) }
        // 去掉的空格：只看贴进去的那句里的（用户自己打的字里改空格不算改动），改空格的习惯不算
        for (ai, bj) in spaceJoins(a, b, hs) where inSpeech[ai] && inSpeech[ai + 1] && !spacingHabit(a, ai) {
            items.append(Item(ra: ai..<(ai + 2), rb: bj..<(bj + 2), hunk: nil, join: true))
        }
        // 能并进日语、韩语的一处的：本身有假名、韩文、ー 的，去掉的空格，日语句子里全是汉字的。旁边的英文、中文改动不并进来
        // （JRMのクラウド → GLMのクロード：GLM 照旧按英文判断，クロード 问模型）
        func kanaish(_ it: Item) -> Bool {
            if it.join { return true }
            let toks = Array(a[it.ra]) + Array(b[it.rb])
            if toks.contains(where: { $0.text.unicodeScalars.contains { isKanaLetter($0) || isHangul($0) || $0.value == 0x30FC } }) { return true }
            return !it.ra.isEmpty && !it.rb.isEmpty && toks.allSatisfy({ $0.kind == .han && isHan($0.text) }) && japanese[it.ra.lowerBound]
        }
        items.sort { ($0.rb.lowerBound, $0.ra.lowerBound) < ($1.rb.lowerBound, $1.ra.lowerBound) }
        // 每一处在改成的那边从哪到哪（删掉的：前一个词的末尾）
        func end(_ it: Item) -> String.Index {
            if !it.rb.isEmpty { return b[it.rb.upperBound - 1].range.upperBound }
            return it.rb.lowerBound > 0 ? b[it.rb.lowerBound - 1].range.upperBound : final.startIndex
        }
        func start(_ it: Item) -> String.Index { it.rb.isEmpty ? end(it) : b[it.rb.lowerBound].range.lowerBound }
        var merged: [[Item]] = []
        for it in items {
            if let last = merged.last?.last, kanaish(last), kanaish(it) {
                let gapLo = last.rb.upperBound, gapHi = max(gapLo, it.rb.lowerBound)
                let lo = end(last), hi = start(it)
                if gapHi - gapLo <= 2, b[gapLo..<gapHi].allSatisfy(isLetterToken),
                   lo >= hi || !final[lo..<hi].contains(where: { $0.isWhitespace }) {
                    merged[merged.count - 1].append(it)
                    continue
                }
            }
            merged.append([it])
        }

        var groups: [KanaGroup] = [], claimed = Set<Int>(), joins = 0
        for g in merged {
            var i1 = g.map(\.ra.lowerBound).min()!, i2 = g.map(\.ra.upperBound).max()!
            var j1 = g.map(\.rb.lowerBound).min()!, j2 = g.map(\.rb.upperBound).max()!
            // 两头的标点不算
            while i1 < i2, a[i1].kind == .punct { i1 += 1 }
            while i2 > i1, a[i2 - 1].kind == .punct { i2 -= 1 }
            while j1 < j2, b[j1].kind == .punct { j1 += 1 }
            while j2 > j1, b[j2 - 1].kind == .punct { j2 -= 1 }
            let old = Array(a[i1..<i2]), new = Array(b[j1..<j2])
            let scalars = (old + new).flatMap { Array($0.text.unicodeScalars) }
            let hangul = scalars.contains(where: isHangul)
            let oldKana = old.contains { hasKanaLetter($0.text) }, newKana = new.contains { hasKanaLetter($0.text) }
            // 这一处所在的那一小句是不是日语（插进来的看前后两边，别的只看自己：前一行是日语不影响这一行开头的中文）
            let lineJapanese = old.isEmpty ? ((i1 < a.count && japanese[i1]) || (i1 > 0 && japanese[i1 - 1])) : japanese[i1]
            let allHan = !old.isEmpty && !new.isEmpty && (old + new).allSatisfy { $0.kind == .han && isHan($0.text) }
            // 片假名词中间、后面插的字（ノション → ノーション、コンピュータ → コンピューター）
            let afterKatakana = old.isEmpty && i1 > 0 && isKatakanaWordToken(a[i1 - 1])
            let claim = hangul || (lineJapanese && (oldKana || newKana || allHan || afterKatakana))
                || (oldKana && newKana) || (afterKatakana && new.allSatisfy(isKatakanaWordToken))
            guard claim else { continue }
            claimed.formUnion(g.compactMap(\.hunk))
            joins += g.filter(\.join).count
            guard !new.isEmpty, !(old + new).contains(where: { $0.kind == .punct }) else { continue }   // 只删了字的不算；中间夹着标点的是改了句子
            // 换上了英文（全换成英文，或者英文加假名：明日の会議は → Meetingが）：原来的得是一个假名、韩文写的词
            // （ちゃっとじーぴーてぃー → ChatGPT），并且不是整个小句（ありがとうございます → Thanks、감사합니다 → Thanks 是整句换掉）；
            // 带汉字的、整句的换成英文是重写
            if new.contains(where: { $0.kind == .word }), !old.contains(where: { $0.kind == .word }),
               !isOneKanaWord(a, i1..<i2) || wholeClause(a, i1..<i2, clause: clause) { continue }
            if old.isEmpty {
                // 日语插进来的：只算片假名词里的（ノション → ノーション、コンピュータ → コンピューター）；
                // 平假名、汉字之间分不出词的边界（明日すぐ会議、東京には），不发
                if !hangul, !(afterKatakana && new.allSatisfy(isKatakanaWordToken)) { continue }
                // 插进来的：词中间（前后两个字原来挨着、都在贴进去的那句话里），只有假名、韩文、长音
                guard i1 > 0, i1 < a.count || afterKatakana, inSpeech[i1 - 1], i1 >= a.count || inSpeech[i1],
                      i1 >= a.count || a[i1 - 1].range.upperBound == a[i1].range.lowerBound,
                      // 插完也还是一个词（前后不隔空格）：김민수에게 → 김민수 씨에게 是加了个隔开的词
                      j1 > 0, b[j1 - 1].range.upperBound == b[j1].range.lowerBound,
                      j2 >= b.count || b[j2 - 1].range.upperBound == b[j2].range.lowerBound,
                      isLetterToken(a[i1 - 1]), i1 >= a.count || isLetterToken(a[i1]),
                      new.allSatisfy({ $0.kind == .han && $0.text.unicodeScalars.allSatisfy { isKanaLetter($0) || $0.value == 0x30FC || isHangul($0) } })
                else { continue }
                if new.allSatisfy({ $0.text == "ー" }), !afterKatakana { continue }
            } else {
                guard (i1..<i2).allSatisfy({ inSpeech[$0] }) else { continue }
            }
            if particleSwap(old: old, new: new, b, j1, j2, final: final, hangul: hangul) { continue }
            // 扩到整个词：片假名词（连着的片假名和 ー），韩文词（改成的那边前后不隔空格的韩文；原来那边可以隔着去掉的空格）
            let katakana = scalars.contains(where: isKatakanaLetter) || afterKatakana
            if katakana || hangul {
                let fits = { (t: Token) in katakana ? isKatakanaWordToken(t) : isHangulToken(t) }
                while j1 > 0, i1 > 0, bToA[j1 - 1] == i1 - 1, inSpeech[i1 - 1], fits(b[j1 - 1]), b[j1 - 1].range.upperBound == b[j1].range.lowerBound,
                      hangul || a[i1 - 1].range.upperBound == (i1 < a.count ? a[i1].range.lowerBound : a[i1 - 1].range.upperBound) {
                    i1 -= 1; j1 -= 1
                }
                while j2 < b.count, i2 < a.count, bToA[j2] == i2, inSpeech[i2], fits(b[j2]), b[j2 - 1].range.upperBound == b[j2].range.lowerBound,
                      hangul || i2 == 0 || a[i2 - 1].range.upperBound == a[i2].range.lowerBound {
                    i2 += 1; j2 += 1
                }
            }
            let o = Array(a[i1..<i2]), n = Array(b[j1..<j2])
            guard o.filter({ $0.kind == .han }).count <= kanaCap, n.filter({ $0.kind == .han }).count <= kanaCap,
                  o.filter({ $0.kind == .word }).count <= 3, n.filter({ $0.kind == .word }).count <= 3,
                  (i1..<i2).allSatisfy({ inSpeech[$0] }) else { continue }
            let term = String(final[n[0].range.lowerBound..<n[n.count - 1].range.upperBound])
            let from = o.isEmpty ? "" : String(baseline[o[0].range.lowerBound..<o[o.count - 1].range.upperBound])
            guard term.count <= 40, !term.contains(where: \.isNewline), !looksLikeSecret(term),
                  !n.contains(where: { $0.kind == .word && isDigitRun($0.text) }),
                  n.contains(where: { $0.kind == .han }) || term.contains(where: \.isLetter) else { continue }
            groups.append(KanaGroup(ra: i1..<i2, rb: j1..<j2, term: term, from: from))
        }
        return (groups, claimed, joins)
    }

    /// 只换了词尾的助词（改语法，不是认错了词）：
    /// 韩文——改成的那个词（前后不隔空格的韩文）和改之前的那个词，去掉词尾的助词以后一样（자료를 → 자료도、회의는 → 회의가、
    /// 학교에서 → 학교에게、학교 → 학교에）；词中间的不算（배달이민족 → 배달의민족、정이선 → 정의선）。
    /// 日语——换的、加的、去的都是助词，并且前面是汉字或片假名（資料が → 資料を、資料送って → 資料を送って）；
    /// 前面是平假名的是词中间（ちいがわ → ちいかわ）
    private static func particleSwap(old: [Token], new: [Token], _ b: [Token], _ j1: Int, _ j2: Int, final: String, hangul: Bool) -> Bool {
        let oldText = old.map(\.text).joined(), newText = new.map(\.text).joined()
        if hangul {
            guard j1 < j2 else { return false }
            var lo = b[j1].range.lowerBound, hi = b[j2 - 1].range.upperBound
            while lo > final.startIndex, let u = final[final.index(before: lo)].unicodeScalars.first, isHangul(u) { lo = final.index(before: lo) }
            while hi < final.endIndex, let u = final[hi].unicodeScalars.first, isHangul(u) { hi = final.index(after: hi) }
            let prefix = String(final[lo..<b[j1].range.lowerBound]), suffix = String(final[b[j2 - 1].range.upperBound..<hi])
            let newWord = prefix + newText + suffix, oldWord = prefix + oldText + suffix
            if koParticleSet.contains(newWord) && koParticleSet.contains(oldWord) { return true }
            func split(_ w: String) -> (stem: String, particle: String) {
                for p in koParticles where w.hasSuffix(p) && w.count > p.count { return (String(w.dropLast(p.count)), p) }
                return (w, "")
            }
            let o = split(oldWord), n = split(newWord)
            return o.stem == n.stem && o.particle != n.particle
        }
        guard oldText.isEmpty || jaParticles.contains(oldText), newText.isEmpty || jaParticles.contains(newText), oldText != newText,
              j1 > 0, b[j1 - 1].range.upperBound == (j1 < b.count ? b[j1].range.lowerBound : final.endIndex) || j1 == j2,
              let prev = b[j1 - 1].text.unicodeScalars.last else { return false }
        return isHanScalar(prev) || isKatakanaLetter(prev) || prev.value == 0x30FC
    }

    /// 日语的助词
    private static let jaParticles: Set<String> = Set("""
        は が を に で と も の へ や か ね よ から まで より ので けど って だけ など には では とは にも でも へは
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// 韩文的助词（长的在前：先去掉长的）
    private static let koParticles: [String] = """
        에서는 에게서 으로는 에서도 이랑 하고 한테 에서 에게 께서 으로 까지 부터 처럼 보다 마다 밖에 이나 에는 에도 로는
        을 를 이 가 은 는 도 에 의 로 와 과 랑 만 께 나
        """.split(whereSeparator: \.isWhitespace).map(String.init).sorted { $0.count > $1.count }
    private static let koParticleSet = Set(koParticles)
    /// 去掉的空格是不是改空格的习惯，不是把一个名字、产品名写到一起（카카오 톡 → 카카오톡）。macOS 的 NLTagger 不给韩文标词性、
    /// 认人名（韩文只有 Language / Script / TokenType），所以按韩文语法里封闭的几类词看：空格后面那一截去掉词尾的助词以后——
    /// - 什么都不剩（只是个助词：슬랙 에）；
    /// - 是依存名词、量词（할 수、한 번、세 개）；
    /// - 是补助动词、하다 / 되다、이다、있다 / 없다 的变化（보내 줘、영화 보자、정리 하면、운동 했는데、보내 드릴게요、하고 싶어、학생 입니다）；
    /// - 以两个字以上的动词、形容词词尾结尾（먹었어、좋습니다、갔는데）；
    /// 或者空格前面是数词、指示冠词（한 번、세 개、이 사람）。名字、产品名是“名词 + 名词”，不在这几类里，照样问模型。
    /// 会漏的（不问，只少学、不学错）：名字的后一截正好是助词、依存名词（제주 도、삼다 수）；会多问的：主动词（밥 먹자：模型说不学）
    private static func spacingHabit(_ a: [Token], _ ai: Int) -> Bool {
        var k = ai + 1, right = ""
        while k < a.count, isHangulToken(a[k]), k == ai + 1 || a[k - 1].range.upperBound == a[k].range.lowerBound { right += a[k].text; k += 1 }
        var l = ai, left = ""
        while l >= 0, isHangulToken(a[l]), l == ai || a[l].range.upperBound == a[l + 1].range.lowerBound { left = a[l].text + left; l -= 1 }
        if koDeterminers.contains(left) { return true }
        // 词尾的助词一层层去掉（제주 도에：도에 → 도 → 也是助词，什么都不剩）
        var stem = right
        for _ in 0..<3 {
            if koParticleSet.contains(stem) { stem = ""; break }
            guard let p = koParticles.first(where: { stem.hasSuffix($0) && stem.count > $0.count }) else { break }
            if koBoundNouns.contains(stem) { break }
            stem = String(stem.dropLast(p.count))
        }
        if stem.isEmpty || koBoundNouns.contains(stem) || koBoundNouns.contains(right) { return true }
        if koPredicateStems.contains(where: { stem.hasPrefix($0) }) && stem.count <= 4 { return true }
        return stem.count >= 2 && koEndings.contains(where: { stem.hasSuffix($0) && stem.count > $0.count })
    }
    /// 数词、指示冠词（后面跟着量词、名词时分开写）
    private static let koDeterminers: Set<String> = Set("한 두 세 네 몇 다섯 여섯 일곱 여덟 아홉 열 스무 첫 이 그 저 이런 그런 저런 어떤 무슨 모든 각 온 새 헌".split(separator: " ").map(String.init))
    /// 依存名词、量词
    private static let koBoundNouns: Set<String> = Set("""
        수 것 거 게 때 데 줄 뿐 번 개 명 분 시 살 장 잔 권 대 등 중 쪽 편 적 채 만큼 대로 정도 동안 다음 뒤 앞 위 안 밖 마리 가지 번째 개월 년 달 주 일
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// 补助动词、하다 / 되다、이다、있다 / 없다 变化后的开头（后面最多再接三个字）
    private static let koPredicateStems: [String] = """
        하 해 했 할 한 합 되 돼 됐 될 된 됩 입니 이에 이었 이야 있 없 싶 드리 드릴 드려 드렸 드립 주세 주고 주면 줘 줄게 줄래 줬 줍 주시 주십 봐 볼게 볼래 봤 봅 보세 보고 보면 보자 보시 보십
        놓 놔 놨 둬 두고 버리 버려 버렸 같
        """.split(whereSeparator: \.isWhitespace).map(String.init)
    /// 两个字以上的动词、形容词词尾（一个字的 다、요、자 这些名字里也常见：요기요、전자，不按它们算）
    private static let koEndings: [String] = """
        습니다 니다 어요 아요 여요 해요 세요 네요 지요 는데 은데 던데 지만 려고 면서 니까 어서 아서 해서 게요 을게 래요 을래 겠다 었다 았다 였다 했다
        었어 았어 였어 했어 거든 잖아 는다 군요 더라
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    /// a[r] 是不是它那一小句里全部的字（标点不算）
    static func wholeClause(_ a: [Token], _ r: Range<Int>, clause: [Int]) -> Bool {
        guard !r.isEmpty, r.upperBound <= a.count, clause[r.lowerBound] >= 0 else { return false }
        let c = clause[r.lowerBound]
        return a.indices.allSatisfy { k in r.contains(k) || clause[k] != c || a[k].kind == .punct }
    }

    /// 一个假名、韩文写的词（中间不隔空格；只有假名字母、ー、韩文）
    static func isOneKanaWord(_ a: [Token], _ r: Range<Int>) -> Bool {
        guard !r.isEmpty, r.upperBound <= a.count else { return false }
        return r.allSatisfy { k in
            a[k].kind == .han && a[k].text.unicodeScalars.allSatisfy { isKanaLetter($0) || $0.value == 0x30FC || isHangul($0) }
                && (k == r.lowerBound || a[k - 1].range.upperBound == a[k].range.lowerBound)
        }
    }

    /// 假名字母（平假名、片假名；・ ー ゛ 这类符号不算）
    static func isKanaLetter(_ u: Unicode.Scalar) -> Bool { (0x3041...0x3096).contains(u.value) || (0x30A1...0x30FA).contains(u.value) }
    static func isHiragana(_ u: Unicode.Scalar) -> Bool { (0x3041...0x3096).contains(u.value) }
    static func isKatakanaLetter(_ u: Unicode.Scalar) -> Bool { (0x30A1...0x30FA).contains(u.value) }
    static func isHangul(_ u: Unicode.Scalar) -> Bool { (0xAC00...0xD7AF).contains(u.value) }
    static func hasKanaLetter(_ s: String) -> Bool { s.unicodeScalars.contains(where: isKanaLetter) }
    /// 汉字（含 々）
    static func isHanScalar(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x3005, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }
    /// 一个字：汉字、假名字母、长音 ー、韩文（・ 这类间隔号、标点不算）
    static func isLetterToken(_ t: Token) -> Bool {
        t.kind == .han && t.text.unicodeScalars.allSatisfy { isHanScalar($0) || isKanaLetter($0) || $0.value == 0x30FC || isHangul($0) }
    }
    private static func isKatakanaWordToken(_ t: Token) -> Bool {
        t.kind == .han && t.text.unicodeScalars.allSatisfy { isKatakanaLetter($0) || $0.value == 0x30FC }
    }
    private static func isHangulToken(_ t: Token) -> Bool { t.kind == .han && t.text.unicodeScalars.allSatisfy(isHangul) }
    /// 间隔号（克里斯・哥伦布）：带前后的字时不跨过它
    static func isDot(_ t: Token) -> Bool { t.text == "・" || t.text == "゠" }

    /// 一小句（按句号、逗号、顿号、引号分开）是哪种：有中文才用的字（简体字和中文的虚词：们、这、说、你、她、吗、欢……，日语的新字体里不用）
    /// 的是中文；有平假名的是日语；都没有的（只有汉字：斉藤部長、日系新聞）跟着同一句话里别的小句走——别的小句里有日语、没有中文，就算日语。
    /// 小句末尾单独一个语气助词（好的ね、真的の）不算平假名：中文聊天里常这么写。中文句子里引的日语（她说了一句ありがとう）、夹的“の”
    /// （这个の用法）、片假名的牌子名、ー、・ 都不算日语；汉字多的日语（株式会社日系新聞社の記者）算
    enum ClauseKind { case japanese, chinese, neutral }
    static func clauseKind(_ s: Substring) -> ClauseKind {
        var hira: [Unicode.Scalar] = [], last: Unicode.Scalar?
        for u in s.unicodeScalars where !u.properties.isWhitespace {
            if chineseOnly.contains(u) { return .chinese }
            if isHiragana(u) { hira.append(u) }
            last = u
        }
        if hira.count == 1, let l = last, l == hira[0], "ねよなわのかさぞぜ".unicodeScalars.contains(l) { return .neutral }
        return hira.isEmpty ? .neutral : .japanese
    }
    static func isJapaneseText(_ s: String) -> Bool { clauseKind(s[...]) == .japanese }
    /// 中文才用的字：常用的简体字（和日语新字体不同的）、中文的虚词、繁体中文常用而日语不用的字。
    /// 每个字都核对过日语的常用词里不用（后、應、學、會、這 在 皇后、慶應、國學院、會津、這う 里用；喝、吃、聊 在 恐喝、吃音、聊か 里用：都不放）
    private static let chineseOnly: Set<Unicode.Scalar> = Set("""
        们这么吗呢吧啊呀嘛哦嗯啥咱你她很跟说话还给让对为时过个现发经动问题样开关车东应该专业门见长头实谱种习书买卖读认识记讲谢请访试课词语论设计订许诉证评议调谈谁员质赞费购贵资账货贴钱银铁错键锁镜页顺预领颜风飞饭馆马鸟鱼龙齐历场报处备复导层岁带帮广张录态总战户换无显杂权极构标树档气汉济测热爱环电简线结统继续网联听脑节药虽视觉贝负财转软输边运进选递适邮钟间闻阅队阶际难须频驾验
        师欢您从两儿几怎哪啦哈码鸡汤块亿
        們麼嗎說沒讓對發經樣關專實來裡
        """.unicodeScalars.filter { !$0.properties.isWhitespace })
    /// 句子里分小句的符号
    private static let clauseBreaks: Set<Character> = Set("。．.！!？?，,、；;：:\n「」『』“”\"()（）【】")

    /// 每个词在不在贴进去的那几句话里（从后往前找：输入框里前面已经有一句一模一样的话时，刚贴进去的是后面那句），
    /// 所在的那一小句是不是日语（clauseKind；只有汉字的小句跟着同一句话里别的小句走），在第几个小句里（不在贴进去的话里是 -1）
    static func speechMarks(_ a: [Token], baseline: String, speech: [String]) -> (inSpeech: [Bool], japanese: [Bool], clause: [Int]) {
        var inSpeech = [Bool](repeating: false, count: a.count), japanese = inSpeech
        var clauseOf = [Int](repeating: -1, count: a.count), nextClause = 0
        var upTo = baseline.endIndex
        for line in speech.reversed() where line.count >= 2 {
            guard let r = baseline.range(of: line, options: .backwards, range: baseline.startIndex..<upTo)
                ?? baseline.range(of: line, options: .backwards) else { continue }
            // 一小句一小句地看
            var clauses: [(range: Range<String.Index>, kind: ClauseKind)] = []
            var lo = r.lowerBound, i = r.lowerBound
            while i <= r.upperBound {
                if i == r.upperBound || clauseBreaks.contains(baseline[i]) {
                    clauses.append((lo..<i, clauseKind(baseline[lo..<i])))
                    if i == r.upperBound { break }
                    lo = baseline.index(after: i)
                }
                i = baseline.index(after: i)
            }
            let lineJapanese = clauses.contains { $0.kind == .japanese } && !clauses.contains { $0.kind == .chinese }
            for (k, t) in a.enumerated() where t.range.lowerBound >= r.lowerBound && t.range.upperBound <= r.upperBound {
                inSpeech[k] = true
                if let c = clauses.firstIndex(where: { $0.range.contains(t.range.lowerBound) }) {
                    clauseOf[k] = nextClause + c
                    if clauses[c].kind == .japanese || (clauses[c].kind == .neutral && lineJapanese) { japanese[k] = true }
                }
            }
            nextClause += clauses.count
            if r.lowerBound < upTo { upTo = r.lowerBound }
        }
        return (inSpeech, japanese, clauseOf)
    }

    /// 韩文去掉了一个空格的地方：没改的那几段里，原来两个韩文字之间有空格、现在挨着。返回（原来左边那个字的下标，现在左边那个字的下标）
    static func spaceJoins(_ a: [Token], _ b: [Token], _ hs: [(Range<Int>, Range<Int>)]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = 0, j = 0
        func scan(until ai: Int) {
            // a[i..<ai] 和 b[j..<…] 一一对上（没改的一段）
            while i + 1 < ai, j + 1 < b.count {
                if isHangulToken(a[i]), isHangulToken(a[i + 1]), a[i].range.upperBound < a[i + 1].range.lowerBound,
                   b[j].range.upperBound == b[j + 1].range.lowerBound {
                    out.append((i, j))
                }
                i += 1; j += 1
            }
        }
        for (ra, rb) in hs {
            scan(until: ra.lowerBound)
            i = ra.upperBound; j = rb.upperBound
        }
        scan(until: a.count)
        return out
    }

    /// 模型给的词后面带着敬称（斎藤さん、김민수 씨）：裁掉，学名字本身。from、to：发出去的那一处。规则（不列具体的词）：
    /// - 这一处要有假名、韩文（中文的“君”“様”是名字的一部分：王昭君、邓丽君）；
    /// - 敬称是用户新加的（from 里没有）：from 里已经有名字本身时返回名字本身（它在 from 里，收词时会被拒：用户只是加了个敬称，
    ///   斎藤に → 斎藤さんに），没有时原样返回；
    /// - 韩文的 씨、님 跟名字之间隔着空格（김민수 씨、박지성 님，依存名词的写法）；连着写的是词（선생님、고객님、아저씨），不裁；
    /// - 日语：裁完还剩 2 个字以上、里面有汉字或片假名（名字：斎藤、トム）、不以 お / ご 开头（お父さん、お客様、ご主人様 是词）；
    ///   “君”只在前面是假名时裁（トム君；王昭君 这样前面是汉字的可能是名字本身）。
    ///   一个字的（奥さん、赤ちゃん、王様、模様；森さん 这样一个字的姓也一样）和只有平假名的（みなさん）不裁
    static func trimHonorific(_ term: String, from: String, to: String) -> String {
        guard (from + to).unicodeScalars.contains(where: { isKanaLetter($0) || isHangul($0) }) else { return term }
        for h in ["さん", "さま", "様", "くん", "君", "ちゃん", "씨", "님"] where term.hasSuffix(h) {
            let raw = String(term.dropLast(h.count)), stem = raw.trimmingCharacters(in: .whitespaces)
            guard !stem.isEmpty else { return term }
            if !from.contains(h) { return from.contains(stem) ? stem : term }
            if h == "씨" || h == "님" { return raw.last?.isWhitespace == true ? stem : term }
            guard stem.count >= 2, stem.unicodeScalars.contains(where: { isHanScalar($0) || isKatakanaLetter($0) }),
                  !stem.hasPrefix("お"), !stem.hasPrefix("ご") else { return term }
            // 君：前面是汉字时也可能是名字的一部分（日语句子里说到 王昭君），只在前面是假名时裁（トム君）
            if h == "君", !(stem.unicodeScalars.last.map(isKanaLetter) ?? false) { return term }
            return stem
        }
        return term
    }

    /// 拉丁字母的词（GLM、Wispr Flow、Claude Code）
    private static func judgeLatin(old: [Token], new: [Token], term: String, from: String, b: [Token], start: Int, in final: String) -> Verdict? {
        guard new.count <= 3, term.contains(where: \.isLetter) else { return nil }
        // 拉长的字（coool、SOOOO）不是词
        guard !new.contains(where: { hasStretchedLetter($0.text) }) else { return nil }
        let oldText = old.map(\.text).joined()
        let oldKey = soundKey(oldText), newKey = soundKey(term)
        guard !newKey.isEmpty, !oldKey.isEmpty else { return nil }
        let line = lineAround(new[0].range.lowerBound, in: final)
        let langs = spellLanguages(for: final[line])
        let lineHasHan = final[line].contains(where: isCompact)
        let atStart = startsSentence(b, start, in: final)
        // 改成的写法特意写成了专有名词的样子：全大写（lead → LED、cause → COS），或者在句子中间首字母大写 / 中间有大写
        // （feed → Fed、Run → Ran 这样的名字）。这时不按口语缩读、不规则变化、双写辅音这些看（以前的 s es ed ing 照旧）
        let styled = isAllCaps(term) || new.enumerated().contains { n, t in
            (n > 0 || !atStart) && (isCapitalized(t.text) || hasInnerCapital(t.text))
        }
        // 改成的全是口语的缩读（want to → wanna、gon na → gonna、let me → lemme）：是口语写法，不是新词
        // （拼写检查多半不认识它们，以前会被当成“拿不准”问模型、或者第二次就学进去）
        if !styled, new.allSatisfy({ colloquialForms.contains($0.text.lowercased().replacingOccurrences(of: "’", with: "'")) }) { return nil }
        // 一个英文普通词改成了别的字母拼的常见缩写或者它的复数（lead → LED、leads → LEDs）：是换了个词，不是认错，不学也不问。
        // 只改大小写的（ceo → CEO、aws → AWS、Ids → IDs）照旧按下面的办法学：用户在教识别器把缩写写成大写。
        // 原来的就是缩写的（CPU → GPU、PDF → PNG）也照旧：可能是认错了一个字母，先记着
        if !isAllCaps(oldText), old.count == 1, new.count == 1, oldKey != newKey, isCommonAcronym(new[0].text),
           !commonAcronyms.contains(oldKey), isKnownWord(oldText.lowercased(), ["en"]) { return nil }
        // 英文名字换成另一种常见拼法（Steven → Stephen、Sara → Sarah、John → Jon、Sofia → Sophia）：念起来一样（nameKey）、
        // 拼法也像，改成的是词典里的人名（首字母大写才认得、小写不认得）。两种拼法都很常见，改一次说明不了这个人用哪种，
        // 不能强行学一个：不当场学，也不问模型；同一对（原来的, 改成的）第二次出现才学（Outcome.pairKeyed）。
        // 不管在句首、句中、句末都一样（以前要靠系统认出它是人名，换个位置就认不出来）。
        // 改成的拼法词典不认得的（Rose → Roz、Jake → Jaik）不走这条，照旧问模型。
        // 只看英文词典：两边都是英文词典里的名字（首字母大写才认得、小写不认得）。原来的是普通词的不算（Cloud → Claude 是把名字
        // 听成了普通词，照旧按下面的办法学；Mark → Marc、Rob → Robb 也是这样），原来的不在词典里的也不算
        // （Pariss → Paris 是打错了一个大家都认识的名字）；这一行别的语言的词典认得它的不算（德语名词也是首字母大写：Fater → Vater、Hause → Haus）。
        // 两边都是三个字母以上、只有字母（I'm → Im、Cc → Ck 不算），星期、月份、节日不算（Mundy → Monday、Christmass → Christmas）
        let w0 = old.count == 1 ? old[0].text : "", w1 = new.count == 1 ? new[0].text : ""
        if let langs, w0.count >= 3, w1.count >= 3, w0.allSatisfy(\.isLetter), w1.allSatisfy(\.isLetter), isCapitalized(w0), isCapitalized(w1),
           !calendarWords.contains(w1.lowercased()), !holidays.contains(w1.lowercased()),
           nameKey(w0) == nameKey(w1), similar(oldKey, newKey, acronym: false),
           isKnownWord(w0, ["en"]), !isKnownWord(w0.lowercased(), ["en"]), isKnownWord(w1, ["en"]), !isKnownWord(w1.lowercased(), ["en"]),
           !isKnownWord(w1, langs.filter { !$0.hasPrefix("en") }) {
            return Verdict(term: term, from: from, sure: false, pairKeyed: true, noModel: true)
        }
        if oldKey == newKey {
            // 只改了大小写 / 空格：新的写法要有明显的专有名词样子（glm → GLM、Open AI → OpenAI、github → GitHub、k 8 s → k8s、
            // fig ma → Figma）；“the → The”“not → NOT”这类不学。中文句子中间特意把一个普通词改成首字母大写（cursor → Cursor）：先记着
            let joined = new.count < old.count
            var shaped = false, deliberate = false, modelOnly = false
            for t in new {
                let w = t.text
                if isCodeIdentifier(w) {
                    deliberate = true   // getUserById：代码里的名字，拿不准（以前直接学，是确定的那些里唯一学错的）
                } else if hasInnerCapital(w) {
                    shaped = true
                } else if isAllCaps(w), w.count >= 3, !isKnownWord(w.lowercased(), langs) {
                    shaped = true
                } else if joined, hasLetterAndDigit(w) {
                    shaped = true
                } else if isCapitalized(w), w.count >= 3 {
                    if joined, !isKnownWord(w, langs) { shaped = true }
                    else if lineHasHan, isRareWord(w) { shaped = true }          // claude → Claude
                    else if lineHasHan, !atStart { deliberate = true }           // cursor → Cursor
                } else if joined, w.count >= 3, !w.contains(where: \.isUppercase), old.allSatisfy({ $0.kind == .word }), !isKnownWord(w, langs) {
                    // 几个词连成一个全小写的生词（red is → redis、F F Mpeg → ffmpeg）：以前直接扔，现在拿不准、问模型
                    // （直接学的话 a lot → alot、hot fix → hotfix 也会学进去）
                    modelOnly = true
                }
            }
            if shaped { return Verdict(term: term, from: from, sure: true) }
            if modelOnly, !deliberate { return Verdict(term: term, from: from, sure: false, modelOnly: true) }
            return deliberate ? Verdict(term: term, from: from, sure: false) : nil
        }
        if oldKey.contains(where: \.isNumber), newKey.contains(where: \.isNumber) {
            // 两边都带数字。数变了（Q3 → Q4、v1.2 → v1.3），或者是“数 + 单位”（10am → 10pm、20MB → 20GB）：改的是数或者单位，不是词
            let sameDigits = oldKey.filter(\.isNumber) == newKey.filter(\.isNumber)
            guard sameDigits, let first = term.first, !first.isNumber else { return nil }
            // 数没变、字母变了（JRM-4 → GLM-4、Kwen3 → Qwen3）：按字母部分判断，学的是带数字的整个写法。字母太少的（B2B → B2C）不学
            let oldLetters = oldKey.filter(\.isLetter), newLetters = newKey.filter(\.isLetter)
            guard oldLetters.count >= 3, newLetters.count >= 3 else { return nil }
            let caps = term.filter(\.isLetter).allSatisfy(\.isUppercase)
            let like = similar(oldLetters, newLetters, acronym: caps) && !(caps && commonAcronyms.contains(oldLetters))
            return Verdict(term: term, from: from, sure: like)
        }
        // 只是加减了词尾（Config → Configs、Todo → Todos、HTTP → HTTPS），或者换了个不规则的变化（ran → run、children → child）、
        // 双写辅音（stopped → stop、running → run）：不是换了个词
        if isInflection(oldKey, newKey, irregular: !styled) { return nil }
        // 连字符前面一样、只换了后面一截（USB-A → USB-C）：换的是型号，不是词
        if let o = oldText.lastIndex(of: "-"), let n = term.lastIndex(of: "-"),
           oldText[..<o].lowercased() == term[..<n].lowercased() { return nil }
        var strong = false   // 样子上就是专有名词
        var weak = false     // 证据不够：先记着，再见到一次才学
        for (n, t) in new.enumerated() {
            let w = t.text
            if calendarWords.contains(w.lowercased()) { continue }   // 星期、月份：换了一天而已
            if isCodeIdentifier(w) { weak = true; continue }   // getUserById：拿不准
            if hasInnerCapital(w) || (isAllCaps(w) && w.count >= 2) || hasLetterAndDigit(w) { strong = true; continue }
            let unknown = w.count >= 3 && w.allSatisfy(\.isLetter) && !isKnownWord(w, langs)
            if isCapitalized(w), w.count >= 3 {
                // 首字母大写：拼写检查不认识的（Wispr、Vercel），或者不在句首、系统认得出是名字的，算专有名词。
                // 中文句子里的：不是常用英文词的（Claude、Typeless、Gemini）算专有名词；是常用词的（Modal、Preview、Bot、Cursor）
                // 和星期、月份只算“证据不够”——转写自己也会把普通英文词写成大写（Boat、Tablet、Model），光凭大写不够
                let inSentence = n > 0 || !atStart
                if unknown, !lineHasHan, !inSentence { weak = true }   // 英文句子的句首本来就大写：可能只是打错了（Their → Theyre）
                else if unknown || (inSentence && isName(t.range, in: final, line: line)) { strong = true }
                else if lineHasHan { if isRareWord(w) { strong = true } else { weak = true } }
            } else if unknown {
                weak = true   // 拼写检查不认识的小写词：也可能是打错了、打到一半
            }
        }
        guard strong || weak else { return nil }
        let acronym = isAllCaps(term) && term.allSatisfy(\.isLetter) && oldText.allSatisfy(\.isLetter)
        var sure = strong && similar(oldKey, newKey, acronym: acronym)
        // 原来的是个大家都认识的缩写（CPU、PDF、CEO）：转写多半没认错，是用户改主意了
        if acronym, commonAcronyms.contains(oldKey) { sure = false }
        return Verdict(term: term, from: from, sure: sure)
    }

    /// 节日（小写）：词典里也是首字母大写才认得，但不是人名（Christmass → Christmas 不按名字的拼法学）
    private static let holidays: Set<String> = ["christmas", "easter", "halloween", "thanksgiving", "hanukkah", "ramadan", "diwali",
                                                "passover", "valentine", "valentines", "xmas", "lent", "advent", "pentecost", "eid"]

    /// 常见的缩写（CEO、LED），或者它的复数（LEDs、CPUs）：大写的字母都在、在 commonAcronyms 里
    static func isCommonAcronym(_ w: String) -> Bool {
        let stem = w.hasSuffix("s") && w.dropLast().allSatisfy(\.isUppercase) ? String(w.dropLast()) : w
        return stem.count >= 2 && stem.allSatisfy { $0.isUppercase && $0.isLetter } && commonAcronyms.contains(stem.lowercased())
    }

    /// 英文名字念出来的样子（比较拼法不同的同一个名字用：Steven / Stephen → stfn，Sara / Sarah → sr，Mark / Marc → mrk）。
    /// 照 Metaphone 的几条：ph → f、ck / q → k、c 在 e i y 前念 s 否则 k、z → s、v → f、x → ks、th 算一个音；
    /// 去掉开头以外的元音（y 算元音）和不在元音前的 h、w，连着重复的只留一个
    static func nameKey(_ w: String) -> String {
        var s = w.lowercased()
        for (a, b) in [("ph", "f"), ("ck", "k"), ("th", "0"), ("q", "k"), ("x", "ks"), ("z", "s"), ("v", "f")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        let c = Array(s)
        var out: [Character] = []
        for (i, ch) in c.enumerated() {
            guard ch.isLetter || ch == "0" else { continue }
            let next: Character? = i + 1 < c.count ? c[i + 1] : nil
            var m = ch
            if ch == "c" { m = next.map { "eiy".contains($0) } == true ? "s" : "k" }
            if "aeiouy".contains(m), i > 0 { continue }
            if "hw".contains(m), i > 0, !(next.map { "aeiou".contains($0) } ?? false) { continue }
            if out.last != m { out.append(m) }
        }
        return String(out)
    }

    /// 常见的缩写（小写）：转写认它们很准，把它们换成别的缩写多半是改主意
    private static let commonAcronyms: Set<String> = Set("""
        cpu gpu ram rom ssd hdd usb lan wan vpn vpc dns cdn ssh sso ftp tcp udp rpc ip id ui ux qa pr mr pm hr ai ml llm gpt api sdk jdk
        cli gui ide url uri pdf png jpg gif svg csv xml json html css sql http https aws gcp ios mac pc tv dvd cd os db vm ci kb mb gb tb
        jwt ocr tts asr nlp rag etl iot nfc gps lcd led hdmi nas qps tps mvp mvc ctr cvr gmv gmt dau mau arr mrr crm erp seo poc prd sop vip
        ceo cto cfo coo cmo vp okr kpi roi b2b b2c faq diy eta fyi asap usa uk eu un nba nfl bbc cnn fbi cia nasa mba phd rpg bi ar vr
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// a、b（soundKey：小写、只有字母数字）是不是同一个英文词的不同变化：
    /// - 加减词尾 s es ed ing（Config → Configs、HTTP → HTTPS，以前就有）；
    /// - “辅音 + 元音 + 辅音”结尾的双写末尾的辅音再加 ed ing（stop → stopped、run → running；er 不算：run → runner、plan → planner 是另一个词）；
    /// - 去掉末尾的 e 再加 ed ing、或者加 d（make → making、use → used）；末尾的 y 换成 ies ied（city → cities、try → tried）；
    /// - 不规则的动词、复数（ran → run、went → go、children → child），见 irregularForms。
    /// irregular 为 false 时只看第一条（以前就有的）：改成的写法特意写成了专有名词的样子（LED、Fed、Ran），见 judgeLatin 的 styled
    static func isInflection(_ a: String, _ b: String, irregular: Bool = true) -> Bool {
        guard a != b else { return false }
        for (base, form) in [(a, b), (b, a)] {
            for suffix in ["s", "es", "ed", "ing"] where form == base + suffix { return true }
            guard irregular else { continue }
            // 只在“辅音 + 元音 + 辅音”结尾时双写（和 VoiceInk 的一样：stop、run、plan；add → added 不是双写）
            let l = Array(base)
            if l.count >= 3, !"aeiouwxy".contains(l[l.count - 1]), "aeiou".contains(l[l.count - 2]), !"aeiou".contains(l[l.count - 3]) {
                for suffix in ["ed", "ing"] where form == base + String(l[l.count - 1]) + suffix { return true }
            }
            if base.count >= 3, base.hasSuffix("e") {
                if form == base + "d" { return true }
                for suffix in ["ing", "ed"] where form == String(base.dropLast()) + suffix { return true }
            }
            if base.count >= 3, base.hasSuffix("y") {
                for suffix in ["ies", "ied"] where form == String(base.dropLast()) + suffix { return true }
            }
        }
        guard irregular else { return false }
        return irregularForms[a].map { !$0.isDisjoint(with: irregularForms[b] ?? []) } ?? false
    }

    /// 常见的不规则动词、名词复数：每行是同一个词的几种写法（一个写法可以在几行里：lay 是 lie 的过去式，也是 lay 本身）。
    /// 只列常用的，宁可少列：不在表里的照旧按别的规则判断
    private static let irregularForms: [String: Set<Int>] = {
        let groups = """
            be is am are was were been being|have has had|do does did done|go goes went gone|run ran|come came|become became
            see saw seen|take took taken|give gave given|get got gotten|make made|say said|know knew known|think thought
            tell told|find found|buy bought|bring brought|write wrote written|eat ate eaten|begin began begun|drink drank drunk
            swim swam swum|sing sang sung|ring rang rung|speak spoke spoken|break broke broken|choose chose chosen
            drive drove driven|ride rode ridden|rise rose risen|fall fell fallen|feel felt|keep kept|leave left|lose lost
            meet met|pay paid|send sent|sit sat|stand stood|understand understood|teach taught|catch caught|fight fought
            sell sold|hold held|win won|sleep slept|build built|spend spent|forget forgot forgotten|grow grew grown
            throw threw thrown|fly flew flown|draw drew drawn|wear wore worn|hide hid hidden|bite bit bitten|shake shook shaken
            steal stole stolen|wake woke woken|freeze froze frozen|lie lay lain|lay laid|lead led|mean meant|hear heard
            feed fed|deal dealt|seek sought|shoot shot|slide slid|stick stuck|strike struck|swing swung|tear tore torn
            child children|man men|woman women|person people|mouse mice|foot feet|tooth teeth|goose geese|ox oxen
            knife knives|life lives|wife wives|leaf leaves|half halves|wolf wolves|shelf shelves|thief thieves
            analysis analyses|crisis crises|thesis theses|basis bases|criterion criteria|phenomenon phenomena|index indices
            """
        var out: [String: Set<Int>] = [:]
        for (n, group) in groups.split(whereSeparator: { $0 == "|" || $0 == "\n" }).enumerated() {
            for w in group.split(whereSeparator: \.isWhitespace) { out[String(w), default: []].insert(n) }
        }
        return out
    }()

    /// 口语的缩读写法（小写）：改成它们是口语化，不是新词
    private static let colloquialForms: Set<String> = Set("""
        wanna gonna gotta kinda sorta lemme gimme dunno outta lotta oughta hafta hasta tryna gotcha betcha whatcha
        shoulda coulda woulda musta cuz coz cos 'cause y'all ya'll ain't innit c'mon dontcha didja wassup sup
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// 中文（章伟、智谱）。日文假名、韩文不处理：读音比不了
    private static func judgeHan(old: [Token], new: [Token], from: String, in final: String, baseline: String, lines: LineCache) -> Verdict? {
        guard new.count <= 6, new.allSatisfy({ $0.kind == .han && isHan($0.text) }) else { return nil }
        let oldKey = syllables(old.map(\.text).joined()).map(fuzzy).joined()
        let newKey = syllables(new.map(\.text).joined()).map(fuzzy).joined()
        guard !newKey.isEmpty else { return nil }
        // 读音一样（平翘舌、前后鼻音不分）的照旧按下面的办法；读音不一样的只看是不是“读音相近”（见 judgeNearHan），
        // 不相近的是换了个说法
        guard oldKey == newKey else { return judgeNearHan(old: old, new: new, from: from, in: final, lines: lines) }
        let lo = new[0].range.lowerBound, hi = new[new.count - 1].range.upperBound
        let line = lineAround(lo, in: final)
        // 改的地方落在一个人名 / 地名 / 机构名里：学整个名字（只改了“张”也学“章伟”）。
        // 例外：名字是系统分词本来就认得的词（上海），原来的也是个普通的词（伤害）——一个词换成另一个同音的词，不学；
        // 原来的不是词（中官村 → 中关村）才是认错了
        if let name = nameRange(covering: lo..<hi, in: final, line: line), (2...6).contains(final[name].count) {
            if insideOrdinaryWord(name, in: final, line: line) {
                let oldLo = old[0].range.lowerBound, oldHi = old[old.count - 1].range.upperBound
                if insideOrdinaryWord(oldLo..<oldHi, in: baseline, line: lineAround(oldLo, in: baseline)) { return nil }
            }
            return Verdict(term: String(final[name]), from: from, sure: true)
        }
        // 不是名字：只换一个字的多半是改错别字（在 → 再、他门 → 他们），不学。
        // 换上去的是一个普通的词（涉及 → 设计、回忆 → 会议）也不学：这是中文里的 model → modal，学了会把另一个词带偏
        // （系统分词认得的词算普通词）。换上去的全是虚词、代词这类字（作的 → 做得、以为 → 一位、门再 → 们在）：改的是语法，不学。
        // 剩下的（质朴 → 智谱）先记着，第二次改成它才学：系统分词不认得的两个字，可能是专有名词，也可能只是相邻两个词各占一个字
        // （趣勘 → 去看、盖玩 → 改完），本机分不出来；专有名词会被反复改对，碎片不会
        // 只换了一个字、不是虚字、换上去的字不在系统分词认得的词里（越之暗面 → 月之暗面、剪影 → 剪映）：本机只知道这一个字，
        // 判断不了；能问模型时把带前后几个字的这一处送去（见 modelPairs），问不了就和以前一样不学
        if new.count == 1, old.count == 1, !(new[0].text.first.map(functionChars.contains) ?? false),
           !insideOrdinaryWord(lo..<hi, in: final, line: line) {
            return Verdict(term: String(final[lo..<hi]), from: from, sure: false, modelOnly: true)
        }
        guard new.count >= 2, new.count <= 4, !new.allSatisfy({ $0.text.first.map(functionChars.contains) ?? false }),
              !insideOrdinaryWord(lo..<hi, in: final, line: line) else { return nil }
        return Verdict(term: String(final[lo..<hi]), from: from, sure: false)
    }

    /// 读音相近、不完全一样的中文替换（例：“这目前怎么今天没来呀” → “铮沐剑一怎么今天没来呀”，zhe mu qian → zheng mu jian yi）。
    /// 识别器把没听过的名字认成读音相近的常用字，还常常吞掉或多出一个音节，读音一样的那条规则抓不到。
    /// 这一档放进来的改动比读音一样的多得多（随手改的错别字、换个词也常常读音相近），所以一律拿不准、从不当场学，
    /// 而且只收看起来像一个新词的那一段：
    /// - 读音相近按 nearSound 算；换上去的要 2 到 6 个汉字，原来的也全是汉字；
    /// - 这一段的两头不能切开系统分词的词（我不知道 里的“不知”：切开了“知道”）；
    /// - 这一段不能整个由系统分词认得的词（两个字以上的）和虚字拼成（一个、的时候、英文：都是普通词；
    ///   铮沐剑一 分成 铮|沐|剑一，“铮”“沐”不是词也不是虚字，留下）；
    /// - 两头的字不能是虚字、也不能是 looseChars 里的常用单字（以前说、的时候、最好；末尾的“一”除外：剑一、浩一 这样的名字常见），
    ///   末尾也不能是 tailChars 里的补语、方位字（写完、群里）；
    /// - 里面要有连着两个以上系统分词切成单字的字（铮|沐、智|谱：系统不认得的新词），或者是系统认成人名、姓单独切开的（刘|建国）。
    /// 名字也一样拿不准（系统的人名 / 地名识别在这里不可靠：英文市场 会被认成地名），不当场学。
    /// 拿不准的（sure: false）：能问模型时把这一处交给模型（和 质朴 → 智谱 一样走 modelPairs，只发这一小处），
    /// 问不了、模型没回答时同一对（原来的, 改成的）第二次出现才学（见 Outcome.pairKeyed）。
    /// 只加进词表（交给识别的提示），不记“原来的 → 改成的”的替换：“这目前还不行”里的“这目前”不能被换掉
    private static func judgeNearHan(old: [Token], new: [Token], from: String, in final: String, lines: LineCache) -> Verdict? {
        guard (2...6).contains(new.count), old.allSatisfy({ $0.kind == .han && isHan($0.text) }),
              nearSound(old.map(\.text).joined(), new.map(\.text).joined()) else { return nil }
        let lo = new[0].range.lowerBound, hi = new[new.count - 1].range.upperBound
        let function = { (t: Token) in t.text.first.map { functionChars.contains($0) || looseChars.contains($0) } ?? false }
        // 两头是虚字、或者自己就能当一个词用的常用单字（末尾的“一”除外）；末尾是补语、方位字的（写完、帮到、群里）
        let tail = new[new.count - 1].text.first.map(tailChars.contains) ?? false
        guard !function(new[0]), !(function(new[new.count - 1]) && new[new.count - 1].text != "一"), !tail else { return nil }
        let part = lines.window(final, around: lo..<hi)
        let words = lines.words(final, part)
        // 切开了系统分词的一个词
        guard !words.contains(where: { ($0.lowerBound < lo && $0.upperBound > lo) || ($0.lowerBound < hi && $0.upperBound > hi) }) else { return nil }
        // 整个由普通词（两个字以上）和虚字拼成
        let inside = words.filter { $0.lowerBound >= lo && $0.upperBound <= hi }
        guard !inside.allSatisfy({ final[$0].count >= 2 || (final[$0].first.map(functionChars.contains) ?? false) }) else { return nil }
        // 得像一个系统分词不认得的新词：里面有连着两个以上系统分词切成单字、又不是虚字（也不是 looseChars）的字
        // （铮|沐|剑一、智|谱、通|义|千|问）；只有一个单字的多半是一个普通的字加一个普通的词（看|一下、能|不能、造|轮子），
        // 带着 最、更、会 这类字的多半是两个常用单字（最|好、会|更）。
        // 人名例外：系统认成人名、以常见的姓开头、姓单独切开的（刘|建国）
        let single = inside.map { final[$0].count == 1 && !(final[$0].first.map { functionChars.contains($0) || looseChars.contains($0) } ?? false) }
        let unknownRun = zip(inside, inside.dropFirst()).enumerated().contains { k, p in
            single[k] && single[k + 1] && p.0.upperBound == p.1.lowerBound
        }
        let personal = single.first == true && final[inside[0]].first.map(commonSurnames.contains) == true
            && lines.people(final, part).contains { $0.lowerBound <= lo && $0.upperBound >= hi }
        guard unknownRun || personal else { return nil }
        return Verdict(term: String(final[lo..<hi]), from: from, sure: false, pairKeyed: true)
    }

    /// 自己就能当一个词用、系统分词常单独切出来的常用单字（副词、能愿动词、介词、量词）：读音相近那一档里，
    /// 两头是它们、或者“不认得的单字”全是它们的，多半是两个普通的字（最好、会跟、才会、想要），不是新词。只在 judgeNearHan 里用
    private static let looseChars = Set<Character>("最更会能想要去先跟才只太够刚从向对让用拿个两几每各些啥加")
    /// 读音相近那一档里末尾不收的补语、方位字（写完、帮到、试下、群里、贴上、拿出、想起、删掉）：结尾是它们的多半是动补、方位短语。
    /// 成、中、光 不放进来（写成、改成 会漏网）：名字常以它们结尾（志成、建中、国光），放进来这些名字读音相近时就学不到了
    private static let tailChars = Set<Character>("完到下里上出起掉")

    private static let functionChars = Set<Character>("的地得在再做作他她它们门是事有又一以已位为了着过吗呢吧啊么这那哪你我也都就还很不没把被给和与或而但")

    // MARK: 词的样子

    /// 代码里的名字：小写开头、中间有两处以上从小写换到大写（getUserById、setValueForKey）。iPhone、iOS、eBay、macOS 只有一处，不算；
    /// 只有开头一个小写字母、紧接着大写的是品牌的写法（iPadOS、iPhoneSE、jQueryUI），也不算
    static func isCodeIdentifier(_ w: String) -> Bool {
        guard w.first?.isLowercase == true else { return false }
        if w.count >= 2, w[w.index(after: w.startIndex)].isUppercase { return false }
        var humps = 0, prev: Character?
        for c in w {
            if c.isUppercase, prev?.isLowercase == true { humps += 1 }
            prev = c
        }
        return humps >= 2
    }

    static func hasInnerCapital(_ w: String) -> Bool {
        guard w.contains(where: \.isLowercase) else { return false }
        return w.dropFirst().contains(where: \.isUppercase)
    }

    static func isAllCaps(_ w: String) -> Bool {
        let letters = w.filter(\.isLetter)
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
    }

    static func isCapitalized(_ w: String) -> Bool {
        guard let f = w.first, f.isUppercase else { return false }
        return w.dropFirst().allSatisfy { !$0.isUppercase }
    }

    static func hasLetterAndDigit(_ w: String) -> Bool {
        w.contains(where: \.isLetter) && w.contains(where: \.isNumber)
    }

    /// 像密码、密钥、编号，不像型号、产品名的写法。按空格分开的每一段看，只看字母和数字混着的段
    /// （GPT-5、M3、iOS17、B2B、k8s、Qwen2.5-72B-Instruct 这类型号不算）：
    /// - 有连着 4 位以上的数字（PROJ-1234、abc2024、Tiger2024x；RTX4090 这种型号也一起放弃，宁可漏学）；
    /// - 数字一共 4 位以上、或者整段 12 个字以上，又没有一截是 3 个以上字母的词（ab12-cd34、x9-k2-f8-q1-z7）；
    ///   有这样的词的是带版本号、参数量的型号（Llama-3.1-70B）；
    /// - 中间不断开的一截里字母、数字混着 12 个以上（sk9fJ2kd83jFx），或者字母、数字来回换了 4 截以上（P4ssw0rd、3f9a2b7c、a1b2c3）
    static func looksLikeSecret(_ term: String) -> Bool {
        func isLetter(_ c: Character) -> Bool { c.isLetter && !isCompact(c) }
        func isDigit(_ c: Character) -> Bool { c.isASCII && c.isNumber }
        for word in term.split(whereSeparator: \.isWhitespace) {
            let digits = word.filter(isDigit).count
            guard digits > 0, word.contains(where: isLetter) else { continue }
            let pieces = word.split { !isLetter($0) && !isDigit($0) }
            let hasWord = pieces.contains { $0.count >= 3 && $0.allSatisfy(isLetter) }
            var run = 0, longestRun = 0
            for c in word {
                run = isDigit(c) ? run + 1 : 0
                longestRun = max(longestRun, run)
            }
            if longestRun >= 4 { return true }
            if !hasWord, digits >= 4 || word.count >= 12 { return true }
            for piece in pieces where piece.contains(where: isDigit) && piece.contains(where: isLetter) {
                if piece.count >= 12 { return true }
                var runs = 0, last: Bool?   // 字母、数字各连成一截，一共几截（B2B、GPT4o 是 3 截，P4ssw0rd 是 5 截）
                for c in piece where isDigit(c) != last {
                    runs += 1
                    last = isDigit(c)
                }
                if runs >= 4 { return true }
            }
        }
        return false
    }

    /// 系统自带的英文词向量词表（约 5.7 万个常用词，小写；人名、地名、产品名基本不在里面）。有的系统上没有
    private static let englishWords = NLEmbedding.wordEmbedding(for: .english)
    private static let calendarWords: Set<String> = Set("""
        monday tuesday wednesday thursday friday saturday sunday mon tue tues wed thu thur thurs fri sat sun
        january february march april may june july august september october november december
        jan feb mar apr jun jul aug sep sept oct nov dec
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// 常用词表第一次用要读一下（约 0.1 秒）：先在后台读好，别等到主线程上判断时才读
    static func warmUp() { _ = isRareWord("a") }

    /// 不是常用的英文词（Claude、Typeless 是；Modal、Preview、Monday 不是）。词表读不到时一律当常用词（不靠这条学）
    static func isRareWord(_ w: String) -> Bool {
        let key = w.lowercased()
        guard let englishWords, !calendarWords.contains(key) else { return false }
        return !englishWords.contains(key)
    }

    /// 同一个字母连着三个以上（coool）
    static func hasStretchedLetter(_ w: String) -> Bool {
        let c = Array(w.lowercased())
        guard c.count >= 3 else { return false }
        for i in 2..<c.count {
            let x: Character = c[i]
            if x.isLetter, x == c[i - 1], x == c[i - 2] { return true }
        }
        return false
    }

    /// 汉字（不含假名、韩文）
    static func isHan(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { u in
            switch u.value {
            case 0x3005, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true   // 3005：々（只有日语用）
            default: return false
            }
        }
    }

    /// 系统拼写检查认识的词：langs 里有一种语言认识就算认识。langs 为 nil（见 spellLanguages）时没法判断，一律当认识
    static func isKnownWord(_ w: String, _ langs: [String]?) -> Bool {
        guard let langs else { return true }
        let checker = NSSpellChecker.shared
        for lang in langs {
            let r = checker.checkSpelling(of: w, startingAt: 0, language: lang, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
            if r.location == NSNotFound { return true }
        }
        return false
    }

    /// 判断“拼写检查认不认识”时查哪些语言的词典：英文，加上用户说话用的语言（没选就是系统语言）和这一行看起来的语言。
    /// 其中有用拉丁字母、系统又没有词典的语言（印尼语、马来语…）：这一行的词认不认识没法判断，返回 nil（不靠这条学词）
    static func spellLanguages(for line: Substring) -> [String]? {
        let available = NSSpellChecker.shared.availableLanguages
        // 不用拉丁字母的语言：拼写检查和它们无关
        let nonLatin: Set<String> = ["zh", "ja", "ko", "yue", "ar", "he", "hi", "th", "ru", "uk", "el", "bg", "fa", "ur", "bn", "ta", "te",
                                     "ka", "hy", "mr", "ne", "pa", "gu", "kn", "ml", "si", "km", "lo", "my", "am", "sr", "mk", "be", "kk", "mn"]
        var codes = Transcriber.spokenLanguages
        if codes.isEmpty { codes = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier } }
        // 这一行主要是哪种语言（拉丁字母够多才认得准；中英混说的句子会认成中文，不影响）
        if line.filter({ $0.isLetter && !isCompact($0) }).count >= 12 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(line))
            if let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value >= 0.8 {
                codes.append(String(best.key.rawValue.prefix { $0 != "-" }))
            }
        }
        var out = available.contains("en_GB") ? ["en", "en_GB"] : ["en"]
        for var code in codes where code != "en" && !nonLatin.contains(code) {
            if code == "no" { code = "nb" }
            guard let match = available.first(where: { $0 == code || $0.hasPrefix(code + "_") }) else { return nil }
            if !out.contains(match) { out.append(match) }
        }
        return out
    }

    /// 这个位置前面是不是一句话的开头（前面没有词，或者是句末标点 / 换行）：句首的大写不说明问题
    private static func startsSentence(_ b: [Token], _ i: Int, in s: String) -> Bool {
        guard i > 0 else { return true }
        let prev = b[i - 1]
        if s[prev.range.upperBound..<b[i].range.lowerBound].contains(where: \.isNewline) { return true }
        return prev.kind == .punct && ".!?。！？:：".contains(prev.text)
    }

    private static func lineAround(_ i: String.Index, in s: String) -> Range<String.Index> {
        let lo = s[..<i].lastIndex(where: \.isNewline).map { s.index(after: $0) } ?? s.startIndex
        let hi = s[i...].firstIndex(where: \.isNewline) ?? s.endIndex
        return lo..<hi
    }

    private static func names(in s: String, line: Range<String.Index>) -> [Range<String.Index>] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = s
        var out: [Range<String.Index>] = []
        let options: NLTagger.Options = [.omitWhitespace, .omitPunctuation, .joinNames]
        tagger.enumerateTags(in: line, unit: .word, scheme: .nameType, options: options) { tag, r in
            if tag == .personalName || tag == .placeName || tag == .organizationName { out.append(r) }
            return true
        }
        return out
    }

    private static func isName(_ r: Range<String.Index>, in s: String, line: Range<String.Index>) -> Bool {
        names(in: s, line: line).contains { $0.overlaps(r) }
    }

    /// judgeNearHan 用的系统分词、人名：只看改动前后同一句里最多 20 个字（不是整行、整个输入框：一行几万字时每 0.7 秒
    /// 重切一遍太慢），一次 corrections() 里同一段只算一次
    final class LineCache {
        private var segmented: [Range<String.Index>: [Range<String.Index>]] = [:]
        private var named: [Range<String.Index>: [Range<String.Index>]] = [:]
        /// r 前后不跨过换行、句末标点的最多 20 个字（不先找整行：一行几万字时找一遍也要几毫秒）
        func window(_ s: String, around r: Range<String.Index>) -> Range<String.Index> {
            let stops: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
            let stop = { (c: Character) in c.isNewline || stops.contains(c) }
            var lo = r.lowerBound, hi = r.upperBound, n = 0
            while lo > s.startIndex, n < 20, !stop(s[s.index(before: lo)]) { lo = s.index(before: lo); n += 1 }
            n = 0
            while hi < s.endIndex, n < 20, !stop(s[hi]) { hi = s.index(after: hi); n += 1 }
            return lo..<hi
        }
        /// 只把这一段交给系统，切出来的位置换回 s 里的位置
        private func back(_ r: Range<String.Index>, from sub: String, _ s: String, _ part: Range<String.Index>) -> Range<String.Index> {
            let base = part.lowerBound.utf16Offset(in: s)
            return String.Index(utf16Offset: base + r.lowerBound.utf16Offset(in: sub), in: s)
                ..< String.Index(utf16Offset: base + r.upperBound.utf16Offset(in: sub), in: s)
        }
        /// 系统分词切成的词（和 segmenterWords 一样按简体还是繁体切）
        func words(_ s: String, _ part: Range<String.Index>) -> [Range<String.Index>] {
            if let w = segmented[part] { return w }
            let sub = String(s[part])
            let w = CorrectionRules.segmenterWords(sub, line: sub.startIndex..<sub.endIndex).map { back($0, from: sub, s, part) }
            segmented[part] = w
            return w
        }
        /// 系统认成人名的（只要人名，不要地名、机构名）
        func people(_ s: String, _ part: Range<String.Index>) -> [Range<String.Index>] {
            if let p = named[part] { return p }
            let sub = String(s[part])
            let tagger = NLTagger(tagSchemes: [.nameType])
            tagger.string = sub
            var p: [Range<String.Index>] = []
            tagger.enumerateTags(in: sub.startIndex..<sub.endIndex, unit: .word, scheme: .nameType,
                                 options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, w in
                if tag == .personalName { p.append(back(w, from: sub, s, part)) }
                return true
            }
            named[part] = p
            return p
        }
    }

    private static func nameRange(covering r: Range<String.Index>, in s: String, line: Range<String.Index>) -> Range<String.Index>? {
        names(in: s, line: line).first { $0.lowerBound <= r.lowerBound && $0.upperBound >= r.upperBound }
    }

    /// 这一段是不是落在系统分词认得的一个词里（两个字以上的词）：是的话它是个普通的词，不是专有名词
    private static func insideOrdinaryWord(_ r: Range<String.Index>, in s: String, line: Range<String.Index>) -> Bool {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = s
        var inside = false
        tokenizer.enumerateTokens(in: line) { word, _ in
            if word.lowerBound <= r.lowerBound, word.upperBound >= r.upperBound, s[word].count >= 2 { inside = true }
            return !inside
        }
        return inside
    }

    // MARK: 读音 / 拼写有多像

    /// 比较用的写法：汉字换成不带声调的拼音，只留小写字母和数字（“章伟” → zhangwei，“Wispr Flow” → wisprflow）
    static func soundKey(_ s: String) -> String {
        let m = NSMutableString(string: s)
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        return (m as String).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 一个字一个音节的拼音（不带声调）：“智谱” → ["zhi", "pu"]；拉丁字母的词原样算一个
    static func syllables(_ s: String) -> [String] {
        let m = NSMutableString(string: s)
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        return (m as String).lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// 平翘舌、前后鼻音不分（按音节：声母 zh/ch/sh，韵尾 ng）
    private static func fuzzy(_ syllable: String) -> String {
        var s = syllable
        for (a, b) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(a) { s = b + s.dropFirst(2) }
        if s.hasSuffix("ng") { s.removeLast() }
        return s
    }

    /// 两串汉字读音相近、但不完全一样（judgeNearHan 用；完全一样的走 judgeHan 原来的办法）。按音节一一对上，算相近要同时满足：
    /// - 两边音节数最多差一个；差一个时长的那边去掉一个音节再对（每个位置都试，有一种对法满足就算）——识别器常吞掉或多出一个音节
    ///   （这目前 → 铮沐剑一 多了“一”）；
    /// - 对上的至少两对，每一对都得是一样（fuzzy 之后）或者相近（nearSyllable）的，一对完全不像的都不能有
    ///   （一钱水 / 以前说：shui、shuo 不像；这木头 / 这目前：tou、qian 不像）；
    /// - 至少一对一样、至少一对相近：全都只是“有点像”的不算；全都一样、只多 / 少一个音节的（然后它 → 让他：ran = rang、ta = ta，
    ///   少了 hou）多半是换了个说法，也不算。
    /// 例：zhe mu qian / zheng mu jian yi：zhe≈zheng、mu=mu、qian≈jian，多出 yi —— 算相近
    static func nearSound(_ a: String, _ b: String) -> Bool {
        let x = syllables(a).map(fuzzy), y = syllables(b).map(fuzzy)
        guard x.count == a.count, y.count == b.count, x != y, abs(x.count - y.count) <= 1, min(x.count, y.count) >= 2 else { return false }
        let (long, short) = x.count >= y.count ? (x, y) : (y, x)
        let drops: [Int?] = long.count == short.count ? [nil] : (0..<long.count).map { $0 }
        for d in drops {
            var l = long
            if let d { l.remove(at: d) }
            var same = 0, near = 0, unlike = 0
            for (p, q) in zip(l, short) {
                if p == q { same += 1 } else if nearSyllable(p, q) { near += 1 } else { unlike += 1 }
            }
            if unlike == 0, same >= 1, near >= 1 { return true }
        }
        return false
    }

    /// 两个音节（fuzzy 过的）念起来相近：声母一样、韵母相近，或者韵母一样、声母相近。两样都不一样的不算
    private static func nearSyllable(_ p: String, _ q: String) -> Bool {
        let (ip, fp) = splitSyllable(p), (iq, fq) = splitSyllable(q)
        if ip == iq { return nearFinal(fp, fq) }
        if fp == fq { return nearInitial(ip, iq) }
        return false
    }

    /// 声母、韵母（fuzzy 过的：zh ch sh 已经是 z c s）；y、w 当声母，没有声母的（an、e）声母是空的
    private static func splitSyllable(_ s: String) -> (initial: String, final: String) {
        guard s.count >= 2, let f = s.first, "bpmfdtnlgkhjqxrzcsyw".contains(f) else { return ("", s) }
        return (String(f), String(s.dropFirst()))
    }

    /// 相近的声母（只列识别器常混的几组）：j q x、z c s（加上 fuzzy 就是 zh ch sh 也在里面）、b p、d t、g k、n l、f h、r l
    private static let nearInitials = ["jqx", "zcs", "bp", "dt", "gk", "nl", "fh", "rl"]
    private static func nearInitial(_ a: String, _ b: String) -> Bool {
        guard let x = a.first, let y = b.first, x != y else { return false }
        return nearInitials.contains { $0.contains(x) && $0.contains(y) }
    }

    /// 相近的韵母：多 / 少一个鼻音韵尾（e / en、a / an、i / in、ia / ian、u / un；fuzzy 已经把 -ng 并成 -n，所以 e / eng、i / ing
    /// 也算），另外 ian / ie。别的不算（ao / ou、ai / ei 这些听错的少，放进来容易把换了个说法的也算进去）
    private static func nearFinal(_ a: String, _ b: String) -> Bool {
        guard a != b else { return false }
        if a + "n" == b || b + "n" == a { return true }
        return Set([a, b]) == ["ian", "ie"]
    }

    /// 念出来像的字母（缩写是一个字母一个字母念的）：韵母一样的（B P D T E G C V Z；A J K H；F S X…），或者声母一样的（G / J）
    private static let letterGroups = ["bpdtegcvz", "ajkh", "mn", "lr", "fsx", "iy", "quw", "gj", "cs", "kq"]

    /// 像不像同一个词被听错了。
    /// - 缩写（JRM / GLM）：三到五个字母、长度一样、至少一个字母没变，变了的每一对都得是念起来像的字母。别的都不算像
    /// - 四个字母以内的词：最多差一个字母
    /// - 再长的：改动不到一半（Whisper → Wispr、cloud code → Claude Code 算像；Monday → Tuesday、Claude → Codex 不算）；
    ///   或者字母差得多、念起来却像（Tablets → Typeless、Shorvane → Sirven）：开头的辅音一样，辅音骨架最多差三分之一
    static func similar(_ a: String, _ b: String, acronym: Bool) -> Bool {
        let x = Array(a), y = Array(b)
        let longest = max(x.count, y.count)
        guard longest > 0 else { return false }
        if acronym {
            // 开头少认了一个字母（LM → GLM）
            if y.count == x.count + 1, (3...5).contains(y.count), Array(y.dropFirst()) == x { return true }
            // 两个字母的缩写（ID → IP、GB → TB）证据太少；别的长度不一样的是换了个词
            guard x.count == y.count, (3...5).contains(x.count) else { return false }
            let changed = zip(x, y).filter { $0 != $1 }
            return changed.count < x.count && changed.allSatisfy { p in letterGroups.contains { $0.contains(p.0) && $0.contains(p.1) } }
        }
        let d = distance(x, y)
        if longest <= 4 { return d <= 1 }
        if Double(d) / Double(longest) < 0.5 { return true }
        guard min(x.count, y.count) >= 5 else { return false }
        let p = Array(skeleton(a)), q = Array(skeleton(b))
        guard min(p.count, q.count) >= 3, p.first == q.first else { return false }
        let longer = Double(max(p.count, q.count))
        return Double(distance(p, q)) / longer <= 0.34
    }

    /// 辅音骨架：去掉元音，念起来相近的辅音并成一个（b/p、d/t、g/k/c/q、v/f、z/s），连着重复的只留一个。
    /// “tablets” → tplts，“typeless” → tpls，“shorvane” / “sirven” → srfn
    static func skeleton(_ key: String) -> String {
        var s = key
        let digraphs = [("ph", "f"), ("ck", "k"), ("sh", "s"), ("ch", "s"), ("th", "t"), ("wh", "w"), ("qu", "k"),
                        ("ce", "se"), ("ci", "si"), ("cy", "sy"), ("x", "ks")]
        for (from, to) in digraphs { s = s.replacingOccurrences(of: from, with: to) }
        let merged: [Character: Character] = ["b": "p", "d": "t", "g": "k", "c": "k", "q": "k", "v": "f", "z": "s"]
        var out: [Character] = []
        for c in s where c.isLetter && !"aeiouyhw".contains(c) {
            let m: Character = merged[c] ?? c
            if out.last != m { out.append(m) }
        }
        return String(out)
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let sub = prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                cur[j] = min(sub, prev[j] + 1, cur[j - 1] + 1)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// 网页里的输入框读出来常带不换行空格、零宽字符（和粘贴时一样的那几个，见 AX.zeroWidth）：换成普通的再比
    static func clean(_ s: String) -> String {
        AX.withoutZeroWidth(s.replacingOccurrences(of: "\u{00A0}", with: " ")).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// session.md 里说的话（一行一句）：不要操作行（“> 点击 …”）和最后那句读法说明
    static func speechLines(session text: String) -> [String] {
        var out: [String] = []
        for para in text.components(separatedBy: "\n\n") {
            if para.contains(Storage.guideReference) || para.contains(Storage.agentGuideURL.path) { continue }
            for line in para.components(separatedBy: "\n") {
                let t = clean(line).trimmingCharacters(in: .whitespaces)
                if t.count >= 2, !t.hasPrefix("> "), !t.hasPrefix("- ") { out.append(t) }
            }
        }
        return out
    }
}

/// 自动粘贴之后盯着输入框，看用户把哪些词改了（见文件开头的说明）
final class CorrectionLearner {
    static let shared = CorrectionLearner()

    private struct Session {
        let id: Int
        let pid: pid_t
        let bundleID: String
        let speech: [String]
        let chunks: [String]
        let startedAt: Double
        /// 这段话是哪个录制的（.corrections.json 记在这里；自测、结果卡片里没有）、什么时候贴的
        var dir: URL? = nil
        var pastedAt = Date()
        var element: AXUIElement?
        var baseline: String?
        /// 最后读到的一版、什么时候读的，以及这一版从什么时候起没再变过（按过键就从按键后的下一次读取重新算）
        var last = ""
        var lastReadAt = 0.0
        var unchangedSince = 0.0
        var misses = 0
        /// 输入框读得到、但里面空了（不是读不到）：发出去了
        var cleared = false
        /// 按回车那一下读到的一版（发送前的最后内容）；之后内容又变了就作废
        var sent: String?
        /// 最近一次打进这段话里的按键（回车除外）的时间
        var lastKeyAt = 0.0
        /// 刚按的键，还不知道是不是打在这段话里：下一次读到这段话还在，才算（记进 lastKeyAt）；读到输入框空了 / 读不到了，
        /// 说明这一下是发出去之后按的（开始打下一句、关窗口），不算——不然刚加进去的词会被当成“没法核对”拿掉
        var pendingKeyAt = 0.0
        /// 每次按键、每次回车时的读取都加一：读输入框要一点时间，读的过程中它变了，说明读到的可能已经不是最新的
        var seq = 0
        /// 已经拿去“边改边学”过的那一版（同一版不重复算）
        var evaluated: String?
    }

    private let queue = DispatchQueue(label: "sayhere.learner", qos: .utility)
    private let lock = NSLock()
    private var session: Session?
    private var nextID = 0
    private var timer: DispatchSourceTimer?
    private var keyMonitor: Any?
    private var returnHandledAt = 0.0
    /// 一次跟踪里学词的情况（只在主线程用）
    private struct Learning {
        /// 这次跟踪里加进词表、现在还在的词（按加的先后），和每个词加的时候改了什么（拿掉 / 撤销时照着改回去）
        var added: [Vocabulary.LearnedAdd] = []
        /// “已加入词表”提示上现在列着的词（提示正显示着，或者排着队等胶囊空下来）
        var announced: [String] = []
        /// 撤销过 / 删过的词，现在在胶囊上问着的（“把 GLM 加入词表？”）
        var asking: [String] = []
        /// 提示已经收起了的词（说过“已加入”的、问过的），和这次点了撤销的：这次跟踪里不再提第二遍
        var past: Set<String> = []
        /// 最后一次算的是哪一版（App 退出时拿它把还没定下来的词定下来，见 settleNow）
        var baseline = "", final = "", speech: [String] = []
        /// 加进去的词原来被认成了什么（看它是不是被改回去了、换成了别的词）
        var from: [String: String] = [:]
        /// 每个词加进去时的那一版文字和它在里面的位置（第几个词）：之后看那个位置上变成了什么
        var spots: [String: (text: String, at: Int)] = [:]
        // 问后台模型（见 askModel）
        /// 正在等回答；回答前又有新的要问（等这次回来再问）
        var inFlight = false, requery = false
        /// 问过的那几处（同样的不再问）
        var sentPairs: [String] = []
        /// 这次跟踪里问了几次（最多 maxQueries 次）；正在等的那次问了什么、什么时候问的（App 退出时还没回来的也记进 .corrections.json）
        var sentCount = 0
        var inFlightPairs: [(from: String, to: String)] = []
        var inFlightAt = Date()
        /// 模型说要学的词 → 那一处原来是什么
        var modelAccepted: [String: String] = [:]
        /// 模型说不学的拿不准的词：这次跟踪里不再问，退回本机的老办法时也不学
        var modelSaidNo: Set<String> = []
        /// declined：没有模型回答、连不上、超时：这次跟踪按本机的老办法（再见到一次才学）；
        /// blocked：后台拒了（没登录、套餐、版本、限流）：拿不准的这次都不学，也不再问。
        /// 后台说这次发的不对（400、413）不算：那几处不学，改了别处还可以问
        var modelDeclined = false, modelBlocked = false
        /// 结算时还在等回答：等回答回来再结算（记下结算时能不能确认最后一版）
        var settleConfirmed: Bool?
        /// 问了什么、回了什么（.corrections.json 记）
        var queries: [[String: Any]] = []
        /// 结算时还在等回答：这段话是哪个录制的（回答回来、结算时写 .corrections.json）
        var settleRecord: CorrectionRecord.Info?
    }
    /// App 退出时马上结算，不等模型的回答（见 settleNow）
    private var settlingNow = false
    /// 正在算哪一次跟踪（evaluate 里提示当场显示时，状态还没存回 learning）
    private var evaluating: Int?

    /// 开着“帮助改进”：学词关着也跟踪输入框，只为了写修改记录。自测里设 recordsOverride
    static var recordsForContribute: Bool { recordsOverride ?? Contribute.enabled }
    nonisolated(unsafe) static var recordsOverride: Bool?

    /// 能不能问后台模型：
    /// - 用户至少开着一样云端功能（云端转写，或者整理）：两样都关了（选了本机转写、关了整理），改了什么一律留在本机；
    /// - 和整理一样要云端能用（登录了、套餐允许、版本不太旧）；
    /// - 最近 10 分钟里后台没说过限流（429）。
    /// 自测里设 modelAvailableOverride（限流那条照样看）、换掉 learnWordsCall
    static var modelAvailable: Bool {
        if Date() < modelBackoffUntil { return false }
        if let o = modelAvailableOverride { return o }
        guard cloudFeatureOn(mode: CloudTranscriber.mode, cleanup: TranscriptPolisher.enabled) else { return false }
        return CloudGate.allowed && (!Features.account || AuthToken.read() != nil)
    }
    /// 用户开着至少一样云端功能：云端转写，或者整理
    static func cloudFeatureOn(mode: String, cleanup: Bool) -> Bool { mode == "cloud" || cleanup }
    nonisolated(unsafe) static var modelAvailableOverride: Bool?
    /// 后台说限流（429）之后，所有输入框都先别问，到这个时候再说
    nonisolated(unsafe) static var modelBackoffUntil = Date.distantPast
    static let backoffAfterRateLimit: TimeInterval = 600
    /// 一次跟踪里最多问几次模型（在文档里长时间改来改去时，每停手一次、改动的那几处变了就会再问）
    static let maxQueries = 3
    nonisolated(unsafe) static var learnWordsCall: (@Sendable ([(from: String, to: String)]) async throws -> Backend.LearnWordsAnswer)?
    /// 问模型最多等这么久（秒），超了按本机的老办法
    nonisolated(unsafe) static var modelTimeout = 30.0
    /// 胶囊上真的显示过“已加入”的词（排着队、还没显示就被收回的不算；见 markShown）：用户看到了没撤销，之后整句删了也留着
    private var shownTerms: [Int: Set<String>] = [:]
    private var learning: [Int: Learning] = [:]
    /// “已加入词表”+“撤销”留多久（鼠标停在上面时先不收，最多再多留 10 秒，见 PillController.undoable）
    static let undoLife = 6.0

    private let pollInterval = 0.7
    private let maxSeconds = 180.0
    private let maxFieldLength = 20_000   // UTF-16；再长的（长文档）不跟踪
    /// 刚按完键这么久之内读到的内容，对方 App 可能还没把那个字放进去
    private let keySettle = 0.12
    /// 停手这么久、内容至少半秒没变：当作这一处改完了，马上学
    private let liveQuiet = 1.0
    /// 按键之后这么久读一次（不等下一个 0.7 秒）：改完很快就发出去时，也要有一版是打完最后一个字之后读的
    private let keyReadDelay = 0.15
    /// 按回车时、结算时现读输入框，每个请求最多等这么久（秒）：读到的要赶在内容变掉之前，对方 App 卡着也不多等
    private let urgentTimeout: Float = 0.1
    /// 开始录制时要算的学词（查拼写词典、跑分词，第一次用还要加载）推迟这么久再在主线程上算：
    /// fn 按下后 0.5 秒内松开算“按一下”，按多久是在主线程上处理松开时量的，这段时间主线程得空着
    static let deferAtRecordingStart = 1.0

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// 调试：`--learn-test` 用它把跟踪过程记下来（平时是 nil）
    var trace: ((String) -> Void)?
    /// 调试：用它代替真的输入框（返回输入框现在的全文，nil = 读不到）。`--learn-track-check` 用：不用窗口、焦点和辅助功能权限，
    /// 就能按真实的时间节奏把“贴 → 改 → 发”跑一遍
    var testField: (() -> String?)?

    /// 读输入框：先看焦点所在的输入框，再看原来记下的那个。返回认得出的内容，或者“原来那个读得到、但是空的”
    private func readField(_ s: Session) -> (found: (AXUIElement?, String)?, blank: Bool) {
        if let testField {
            let raw = testField()
            if let text = good(raw, s) { return ((nil, text), false) }
            return (nil, raw?.allSatisfy(\.isWhitespace) ?? false)
        }
        // 焦点还在那个 App 的输入框里、内容还认得出：就是它（网页里的输入框重画后会换一个对象）；
        // 焦点去了别处：原来那个输入框还读得到就接着看（用户可能回来接着改）
        if let f = AX.focusedElement(), AX.pid(of: f) == s.pid, let text = good(AX.text(of: f, maxLength: maxFieldLength), s) {
            return ((f, text), false)
        }
        guard let el = s.element else { return (nil, false) }
        let raw = AX.text(of: el, maxLength: maxFieldLength)
        if let text = good(raw, s) { return ((el, text), false) }
        return (nil, raw?.allSatisfy(\.isWhitespace) ?? false)
    }

    /// 只读原来记下的那个输入框（按回车时、结算时），每个请求最多等 urgentTimeout。只在 queue 上调用：
    /// 读的时候临时改了这个元素的等待时间，和每 0.7 秒的读取在同一个串行队列上，才不会互相改到
    private func readElement(_ s: Session) -> String? {
        dispatchPrecondition(condition: .onQueue(queue))
        if let testField { return good(testField(), s) }
        guard let el = s.element else { return nil }
        return good(AX.text(of: el, maxLength: maxFieldLength, timeout: urgentTimeout), s)
    }

    /// 正在跟踪（FnKey 的按键拦截只在这时才来问）
    var isTracking: Bool {
        lock.lock(); defer { lock.unlock() }
        return session?.baseline != nil
    }

    // MARK: 开始 / 结束

    /// 马上要自动粘贴了（在按 ⌘V 之前调用）：先结算上一次的，再等这次的文字贴进去后开始跟踪
    func willPaste(session text: String, dir: URL? = nil) {
        finish(reason: "next_paste")
        // 学词关着、但开着“帮助改进”：照样跟踪、结算时写修改记录（.corrections.json），只是不加词、不问
        guard Vocabulary.autoLearn || Self.recordsForContribute else { return }
        var pid: pid_t = 0, bundleID = ""
        if testField == nil {
            guard AX.isTrusted, let app = NSWorkspace.shared.frontmostApplication else { return }
            // 终端（读到的是整屏文字，不是输入框）在 capture 里认：编辑器里的集成终端要读辅助功能树，不在主线程上做
            pid = app.processIdentifier
            bundleID = app.bundleIdentifier ?? ""
        }
        let speech = CorrectionRules.speechLines(session: text)
        let chunks = Self.chunks(speech)
        guard !chunks.isEmpty else { return }
        lock.lock()
        nextID += 1
        let id = nextID
        session = Session(id: id, pid: pid, bundleID: bundleID, speech: speech, chunks: chunks, startedAt: now, dir: dir)
        lock.unlock()
        queue.async { CorrectionRules.warmUp() }
        // 两步粘贴的 App（文字、再附件）、Electron 类的 App 要一会儿才贴完
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.capture(id, attempt: 0) }
    }

    /// 开始下一次录制、马上要贴下一段、关掉这个功能时：马上结算（输入框还在的话现读一次，在后台读，这里不等）。
    /// recordingStarts：开始录制时调用的，学词推迟 deferAtRecordingStart 秒再算
    /// reason：为什么结算（记进 .corrections.json）：开始录制时是 next_recording，关掉学词时 turned_off
    func finish(recordingStarts: Bool = false, reason: String? = nil) {
        settle(id: nil, reread: true, quiet: 1.0, evaluateAfter: recordingStarts ? Self.deferAtRecordingStart : 0,
               reason: reason ?? (recordingStarts ? "next_recording" : "finish"))
    }

    /// 结算：这次跟踪到此为止，确定是改完了的内容才拿去学。
    /// - 输入框还读得到（reread）：现在的内容就是最终的；刚按过键（quiet 秒内）可能字还没打完，不算。
    /// - 读不到了 / 清空了：用最后读到的一版，但得是下面三种之一——
    ///   按回车那一下读到的（发出去的就是它）；输入框是空了（发出去了）、而且这一版是打完最后一个字之后读的；
    ///   或者这一版 1.3 秒以上没变过、中间没按过键（改完停了一会儿才切走）。
    /// - 都不是（打到一半就切走了）：不学新词，但边改边学时加的词要按最后读到的这一版核对一遍，已经不成立的拿掉
    ///   ——不然“Wisp”这种打到一半时加进去的词会留在词表里。
    /// 现读（reread）放到 queue 上做：finish() 是在开始录制时、在主线程上调用的，不能在那里等对方 App。
    /// evaluateAfter：读完之后过这么久再在主线程上算学哪些词
    private func settle(id: Int?, reread: Bool, quiet: Double, evaluateAfter: Double = 0, reason: String) {
        let at = now
        lock.lock()
        guard let s = session, id == nil || s.id == id else { lock.unlock(); return }
        session = nil
        lock.unlock()
        stopWatching()
        guard s.baseline != nil else { return }
        if reread {
            queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
                conclude(s, current: readElement(s), at: at, quiet: quiet, evaluateAfter: evaluateAfter, reason: reason)
            }
        } else {
            conclude(s, current: nil, at: at, quiet: quiet, evaluateAfter: evaluateAfter, reason: reason)
        }
    }

    /// 结算的后半段（见 settle）：current 是结算时现读到的内容（没读 / 读不到是 nil），at 是结算的时刻
    private func conclude(_ s: Session, current: String?, at: Double, quiet: Double, evaluateAfter: Double, reason: String) {
        guard let baseline = s.baseline else { return }
        let id = s.id
        var text = s.last
        var confirmed = false
        if let current {
            text = current
            confirmed = at - max(s.lastKeyAt, s.pendingKeyAt) >= quiet
        } else if let sent = s.sent, sent == s.last {
            confirmed = true
        } else if s.cleared, s.lastReadAt - s.lastKeyAt >= keySettle {
            confirmed = true
        } else if s.lastReadAt - s.unchangedSince >= 1.3, s.unchangedSince >= s.lastKeyAt {
            confirmed = true
        }
        let speech = s.speech
        trace?("结算 现读到=\(current != nil) confirmed=\(confirmed) cleared=\(s.cleared) sent=\(s.sent != nil) 读后距按键=\(String(format: "%.2f", s.lastReadAt - s.lastKeyAt)) 稳定=\(String(format: "%.2f", s.lastReadAt - s.unchangedSince)) 最后一版=\(text.suffix(24))")
        let record = s.dir.map { CorrectionRecord.Info(dir: $0, pastedAt: s.pastedAt, settledBy: reason) }
        DispatchQueue.main.asyncAfter(deadline: .now() + evaluateAfter) { [self] in
            evaluate(id: id, baseline: baseline, final: text, speech: speech, last: true, confirmed: confirmed, record: record)
        }
    }

    /// 按现在的内容学词（主线程）。一次跟踪里会算好几次（每次改完停手时、最后结算时），所以按“这次跟踪现在该有哪些词”来对：
    /// - 该有而还没有的：加进词表，胶囊上说“已加入词表：GLM”+“撤销”。撤销过 / 删过的词不加，改成问“把 GLM 加入词表？”。
    /// - 这次跟踪里已经加了（或者问着）的词：只有它自己的那处改动被改回去了才拿掉（收回）——这个词在文字里出现的次数回到了
    ///   粘贴时的样子（改回原样、只打到一半又补成了别的）。后来又改了别处、整句换了说法（规则那边算成“重写”，不再给出任何词），
    ///   它都还在：已经告诉过用户加了，不能因为接着改别的就不声不响地没了。
    /// - 提示还在（正显示着或排着队）：内容变了就地换掉，一个不剩就收起。提示已经收起了：上面列过的词这次跟踪里不再提——
    ///   之后拿掉的不声不响地拿掉，又成立了的不声不响地加回去，只有新出现的词才再说一条（不会“已加入 / 已移除”来回闪）。
    /// - 点了撤销的词这次跟踪里不再管；问着的词点了“加入”是用户自己定的，之后怎么改都不拿掉。
    /// - 跟踪结束前加的词还没定下来（Vocabulary.tentative）：先不交给识别，结算（last）时还成立的才定下来。
    /// last：最后结算。只有这时才把“再见到一次才学”的那些记下来（记录留到这个词进了词表，见 Vocabulary.seenOnce）。
    /// confirmed 为 false（结算时没法确定这一版是改完了的）：只拿掉 / 收回已经不成立的，不加新的、不记新的。
    /// 功能中途关掉了：也只拿掉不成立的、把剩下的定下来，不加不问。
    /// （不是 private：`--learn-check` 直接拿它测）
    /// record：最后结算时，这段话是哪个录制的：改过的话把改了什么、规则怎么判的记进 .corrections.json（见 CorrectionRecord）
    func evaluate(id: Int, baseline: String, final: String, speech: [String], last: Bool, confirmed: Bool = true,
                  record: CorrectionRecord.Info? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        var st = learning[id] ?? Learning()
        st.baseline = baseline; st.final = final; st.speech = speech
        let outer = evaluating
        evaluating = id
        defer { evaluating = outer }
        // 最后结算、但还在等模型的回答：先不收尾，等回答回来再结算一遍（App 退出时不等）
        let settles = { last && (!st.inFlight || self.settlingNow) }
        if last, !settles() { st.settleConfirmed = confirmed }
        defer {
            learning[id] = settles() ? nil : st
            if last, !settles() { learning[id]?.settleConfirmed = confirmed }
            syncTentative()
        }
        let learn = Vocabulary.autoLearn
        // 提示已经收起了（到时间了、点过了）：上面列过的词这次不再提
        let (addedAlive, askAlive) = MainActor.assumeIsolated {
            (PillController.shared.hasNotice(tag: id), PillController.shared.hasNotice(tag: -id))
        }
        if !addedAlive { st.past.formUnion(st.announced); st.announced = [] }
        let shown = shownTerms[id] ?? []
        defer { if settles() { shownTerms[id] = nil } }
        if !askAlive { st.past.formUnion(st.asking); st.asking = [] }

        // 这次跟踪里加了 / 问着的词还在改过的地方吗（整词，或者后面接着 ' - . 的写法：GLM's、GLM-4）
        let holds = { (t: String) in CorrectionRules.stillChanged(t, baseline: baseline, final: final) }
        let outcome = CorrectionRules.corrections(baseline: baseline, final: final, speech: speech)
        /// 加了的词什么时候拿掉：不在改过的地方了，而且——在它原来的位置上被接着打长了（Wisp → Wispr，看没看到过都算）；
        /// 还没显示给用户看过；改回去了（原来认成的那个又回来了）；或者原来的位置上现在是规则认出来的另一个词（ZGLM → ZGLN）。
        /// 用户看到了“已加入”没撤销、之后那句话删了：留着。
        /// extended：被接着打长了的词 → 打长之后的那个（下面按当时那句话看它该不该学）
        var extended: [(term: String, longer: String)] = []
        func gone(_ t: String) -> Bool {
            if holds(t) { return false }
            let r = st.spots[t].flatMap { CorrectionRules.replacement(at: $0.at, term: t, then: $0.text, now: final) }
            let now = r?.words
            // 只看对着它原来位置的那个词（整句改写之后，同一处里别的词碰巧以它开头不算）
            if let longer = r?.aligned, CorrectionRules.extends(longer, t) {
                extended.append((t, longer))
                return true
            }
            guard shown.contains(t), let from = st.from[t] else { return true }
            if CorrectionRules.occurrences(of: from, in: final) >= CorrectionRules.occurrences(of: from, in: baseline) { return true }
            guard let now else { return false }
            return outcome.sources.keys.contains { k in
                let kt = CorrectionRules.tokens(k).map(\.text)
                return k != t && !kt.isEmpty && now.count >= kt.count && (0...(now.count - kt.count)).contains { Array(now[$0..<($0 + kt.count)]) == kt }
            }
        }
        let mine = st.added.map(\.term)
        let held = { (t: String) in mine.contains(t) || st.asking.contains(t) }
        // 新的词（已经加了 / 问着的按上面那条管）：最多 maxLearnedPerEdit 个（已经加了的也算在里面）
        var wanted: [String] = []
        // 拿不准的问后台模型：功能开着、这一版能确认、云端能用、这次跟踪里后台没拒过也没断过
        let askModel = learn && confirmed && Self.modelAvailable && !st.modelDeclined && !st.modelBlocked
        var uncertain: [String] = []   // 这一版里拿不准、要问模型的词（只发它们所在的那几处，模型的回答也只认它们）
        var modelSources: [String: String] = [:]
        if learn {
            let limit = CorrectionRules.maxLearnedPerEdit
            var count = 0
            for t in outcome.learn where count < limit {
                if held(t) { count += 1; continue }
                guard confirmed, !Vocabulary.has(t) else { continue }
                wanted.append(t); count += 1
            }
            for p in outcome.pending where count < limit {
                if held(p.to) { count += 1; continue }
                guard confirmed, !Vocabulary.has(p.to), !st.modelSaidNo.contains(p.to) else { continue }   // 模型说过不学的：不再问，也不学
                if askModel, !outcome.noModel.contains(p.to) { uncertain.append(p.to); continue }   // 拿不准：问模型（下面发），不再“再见到一次才学”
                if st.modelBlocked || outcome.modelOnly.contains(p.to) { continue }   // 后台拒了 / 本机只认得一个字：不学
                // 问不了模型：以前被改成过它，这次一改就学（不用等发出去）；第一次见，最后结算时才记下来（免得输入法打到一半的拼音被记下来）
                let seen = outcome.seenKey(from: p.from, to: p.to)   // 读音相近的中文按这一对记（见 Outcome.pairKeyed）
                if Vocabulary.seenBefore(seen) { wanted.append(p.to); count += 1 } else if last { Vocabulary.noteSeen(seen) }
            }
            // 模型说要学的：还在改过的地方才加（回答回来之前用户又改了的，不加）
            for (t, from) in st.modelAccepted.sorted(by: { $0.key < $1.key }) where count < limit && confirmed && !held(t)
                && !wanted.contains(t) && !Vocabulary.has(t) && holds(t) {
                wanted.append(t); modelSources[t] = from; count += 1
            }
        }

        // 不再成立的：这次跟踪里加的原样拿掉
        let drop = st.added.filter { gone($0.term) }
        if !drop.isEmpty {
            Vocabulary.removeLearned(drop)
            st.added.removeAll { drop.contains($0) }
        }
        // 被接着打长了的（Wisp → Wispr）：打长之后的那个放回当时那句话里按规则看（整段后来改成什么样不管——
        // 接着又改写了整句时规则那边什么都不给），该学就学
        var extraSources: [String: String] = [:]
        for (t, longer) in extended where learn && confirmed && !Vocabulary.has(longer) && !wanted.contains(longer) {
            guard let spot = st.spots[t] else { continue }
            let toks = CorrectionRules.tokens(spot.text)
            guard spot.at < toks.count else { continue }
            var then = spot.text
            then.replaceSubrange(toks[spot.at].range, with: longer)
            let o = CorrectionRules.corrections(baseline: baseline, final: then, speech: speech)
            if o.learn.contains(longer) || (o.pending.contains { $0.to == longer } && Vocabulary.seenBefore(longer)) {
                wanted.append(longer)
                extraSources[longer] = o.sources[longer]
            } else if last, o.pending.contains(where: { $0.to == longer }) {
                Vocabulary.noteSeen(longer)
            }
        }
        // 新的：撤销过 / 删过的改成问（这次跟踪里提过的不再问），别的直接加；问着的还成立就接着问（功能关掉了就不问了）
        var add: [String] = []
        var fullLeft: [String] = []
        var ask = learn ? st.asking.filter(holds) : []
        for t in wanted {
            if Vocabulary.wasRejected(t) { if !st.past.contains(t), !ask.contains(t) { ask.append(t) } } else { add.append(t) }
        }
        if !add.isEmpty {
            // 这次跟踪里先加的词不能被后加的挤掉（每次停手只加一个，词表快满时第二个会把第一个挤出去）
            // 别的还在跟踪的输入框里刚加的词也不挤
            let r = Vocabulary.addLearnedTracked(add, protecting: st.added.map(\.term) + Vocabulary.tentative)
            st.added += r.added
            for c in r.added {
                st.from[c.term] = outcome.sources[c.term] ?? extraSources[c.term] ?? modelSources[c.term]
                if let at = CorrectionRules.changedSpot(c.term, baseline: baseline, final: final) { st.spots[c.term] = (final, at) }
            }
            // 词表满了放不下的：说是哪个没加进去（这次跟踪里每个词只说一次；排在“已加入”那条后面）
            fullLeft = add.filter { t in !r.present.contains(t) && !st.past.contains(t) }
            st.past.formUnion(fullLeft)
        }

        let announce = st.added.map(\.term).filter { !st.past.contains($0) }
        if announce != st.announced {
            st.announced = announce
            if announce.isEmpty {
                MainActor.assumeIsolated { PillController.shared.cancelNotice(tag: id) }   // 说加了的词都已经拿掉了
            } else {
                Self.announce(st.added.filter { announce.contains($0.term) }, from: st.from, tag: id)
            }
        }
        if ask != st.asking {
            st.asking = ask
            if ask.isEmpty {
                MainActor.assumeIsolated { PillController.shared.cancelNotice(tag: -id) }   // 问的词已经不成立了
            } else {
                // 原来被认成了什么：这一版里的改动给的，没有的话用之前记下的
                var askFrom = st.from
                for t in ask { if let f = outcome.sources[t] ?? extraSources[t] ?? modelSources[t] ?? st.modelAccepted[t] { askFrom[t] = f } }
                Self.ask(ask, from: askFrom, tag: -id)
            }
        }
        if !fullLeft.isEmpty { Self.sayFull(fullLeft) }
        if !drop.isEmpty || !add.isEmpty { MainActor.assumeIsolated { Prefs.shared.changed() } }
        // 有拿不准的：把它们所在的那几处（只有“原来的 → 改成的”）发给后台模型；同样的几处不重复问，正在等回答就等回来再问；
        // 一次跟踪最多问 maxQueries 次，问够了拿不准的就不学了
        if askModel, !uncertain.isEmpty, !settlingNow {
            let withEdges = CorrectionRules.modelPairsWithEdges(baseline: baseline, final: final, speech: speech, terms: Set(uncertain),
                                                                candidates: Set(outcome.learn + outcome.pending.map(\.to)))
            let pairs = withEdges.map { (from: $0.from, to: $0.to) }, edges = withEdges.map { (edges: $0.edges, chinese: $0.chinese, breaks: $0.breaks, optional: $0.optional) }
            let keys = pairs.map { $0.from + "\u{1F}" + $0.to }
            if !pairs.isEmpty, keys != st.sentPairs {
                if st.inFlight {
                    st.requery = true
                } else if st.sentCount < Self.maxQueries {
                    st.inFlight = true
                    st.sentPairs = keys
                    st.sentCount += 1
                    st.inFlightPairs = pairs
                    st.inFlightAt = Date()
                    if last { st.settleConfirmed = confirmed }
                    askModelNow(pairs, edges: edges, asked: Set(uncertain), id: id)
                }
            }
        }
        if let record {
            if settles() {
                if st.inFlight {
                    // App 退出时还在等回答：问了什么也记下来
                    st.queries.append(["sent_at": ISO8601DateFormatter().string(from: st.inFlightAt), "status": "pending_at_quit",
                                       "pairs": st.inFlightPairs.map { ["from": $0.from, "to": $0.to] }])
                }
                let kept = Set(st.added.map(\.term)), pending = Set(outcome.pending.map(\.to))
                let byModel = Set(st.modelAccepted.keys), answered = st.queries.contains { $0["status"] as? String == "answered" }
                let terms = Array(Set(outcome.sources.keys).union(kept).union(ask).union(extended.map(\.longer)).union(byModel))
                var obj = CorrectionRecord.make(baseline: baseline, final: final, speech: speech, info: record, confirmed: confirmed, terms: terms) { t in
                    !learn && (outcome.learn.contains(t) || pending.contains(t)) ? "learning_off"
                    : kept.contains(t) ? (byModel.contains(t) ? "learned_model" : "learned") : ask.contains(t) ? "asked"
                        : Vocabulary.wasRejected(t) ? "undone" : byModel.contains(t) ? "model_yes_not_added"
                        : pending.contains(t) ? (answered ? "model_no" : "pending") : Vocabulary.has(t) ? "in_dictionary" : "ignored"
                }
                // 问了模型什么、回了什么（只有改动的那几处，和发出去的一样）
                if obj != nil, !st.queries.isEmpty { obj?["model_queries"] = st.queries }
                CorrectionRecord.write(obj, to: record.dir)
            } else {
                st.settleRecord = record   // 还在等模型的回答：回答回来、结算时再写
            }
        }
    }

    /// 在后台问模型（不占主线程，最多等 modelTimeout 秒），回来后在主线程上按最新的一版再算一遍
    /// asked：发的时候拿不准的那几个词（模型的回答只认盖住它们的）
    private func askModelNow(_ pairs: [(from: String, to: String)], edges: [(edges: CorrectionRules.PairEdges?, chinese: Bool, breaks: Set<Int>, optional: [Range<Int>])],
                             asked: Set<String>, id: Int) {
        let call = Self.learnWordsCall, timeout = Self.modelTimeout, sentAt = Date()
        trace?("问模型 \(pairs.map { "\($0.from) → \($0.to)" })")
        Task.detached(priority: .utility) { [self] in
            let r = await withDeadline(timeout) { () -> Result<Backend.LearnWordsAnswer, Error> in
                do { return .success(try await (call ?? Backend.learnWords)(pairs)) } catch { return .failure(error) }
            } ?? .failure(URLError(.timedOut))
            DispatchQueue.main.async { self.modelAnswered(id: id, pairs: pairs, edges: edges, asked: asked, sentAt: sentAt, result: r) }
        }
    }

    /// 模型回答了（或者出错、超时了）
    private func modelAnswered(id: Int, pairs: [(from: String, to: String)], edges: [(edges: CorrectionRules.PairEdges?, chinese: Bool, breaks: Set<Int>, optional: [Range<Int>])],
                               asked: Set<String>, sentAt: Date,
                               result: Result<Backend.LearnWordsAnswer, Error>) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard var st = learning[id] else { return }   // 已经结算完了（App 退出时不等回答）
        st.inFlight = false
        let iso = ISO8601DateFormatter()
        var entry: [String: Any] = ["sent_at": iso.string(from: sentAt), "answered_at": iso.string(from: Date()),
                                    "pairs": pairs.map { ["from": $0.from, "to": $0.to] }]   // 发出去的时候就不含像密码的词（见 modelPairs）
        switch result {
        case .success(let a) where a.decided:
            entry["status"] = "answered"
            entry["results"] = a.results.map { r -> [String: Any] in r.term.map { ["learn": r.learn, "term": $0] } ?? ["learn": r.learn] }
            for (k, (p, r)) in zip(pairs, a.results).enumerated() {
                // 这一处里拿不准的词
                let mine = asked.filter { CorrectionRules.containsWords(CorrectionRules.tokens(p.to).map(\.text), CorrectionRules.tokens($0).map(\.text)) }
                // 只认那一处 to 里完整的、盖住了拿不准的词的（见 acceptsModelTerm）；说不学的（或者给的词不对的）这次跟踪里不再问、也不学
                // 日语、韩语的名字后面带着敬称（斎藤さん、김민수 씨）：裁掉，学名字本身
                if r.learn, let raw = r.term?.trimmingCharacters(in: .whitespaces), case let t = CorrectionRules.trimHonorific(raw, from: p.from, to: p.to),
                   CorrectionRules.acceptsModelTerm(t, from: p.from, to: p.to, asked: asked, edges: k < edges.count ? edges[k].edges : nil,
                                                    chinese: k < edges.count ? edges[k].chinese : nil, breaks: k < edges.count ? edges[k].breaks : [],
                                                    optional: k < edges.count ? edges[k].optional : []) {
                    st.modelAccepted[t] = p.from
                } else {
                    st.modelSaidNo.formUnion(mine)
                }
            }
        case .success:
            entry["status"] = "undecided"   // 后台的模型都没回答：这次跟踪按本机的老办法
            st.modelDeclined = true
        case .failure(let e):
            if let f = e as? Backend.Failure, case .http(let code, _) = f, [400, 413].contains(code) {
                entry["status"] = "http_\(code)"   // 这次发的后台不收：这几处不学，不重发；改了别处还可以问
            } else if let f = e as? Backend.Failure, case .http(let code, _) = f, [401, 402, 426, 429].contains(code) {
                entry["status"] = "http_\(code)"   // 后台拒了：拿不准的不学，这次跟踪里不再问
                st.modelBlocked = true
                if code == 429 { Self.modelBackoffUntil = Date().addingTimeInterval(Self.backoffAfterRateLimit) }   // 限流：10 分钟内哪儿都不问
            } else {
                entry["status"] = (e as? URLError)?.code == .timedOut ? "timeout" : "error"   // 连不上、超时：按本机的老办法
                st.modelDeclined = true
            }
        }
        trace?("模型回答 \(entry["status"] ?? "") \(st.modelAccepted.keys.sorted())")
        st.queries.append(entry)
        st.requery = false
        learning[id] = st
        // 按最新的一版再算一遍；结算时还在等这个回答的，这次就结算
        evaluate(id: id, baseline: st.baseline, final: st.final, speech: st.speech, last: st.settleConfirmed != nil,
                 confirmed: st.settleConfirmed ?? true, record: st.settleRecord)
    }

    /// 跟踪还没结束的这几次里加进词表的词：还没定下来，先不交给识别（Vocabulary.termsForRecognition）
    private func syncTentative() {
        Vocabulary.tentative = Set(learning.values.flatMap { $0.added.map(\.term) })
    }

    /// “已加入”的提示真的显示到胶囊上了（PillController 调）：这几个词用户看到过
    private func markShown(_ terms: [String], id: Int) {
        dispatchPrecondition(condition: .onQueue(.main))
        // 这次跟踪已经结算完了（提示排在录制后面才显示）：不用记，也不留下。正在算的那一次（提示当场就显示了）照记
        guard learning[id] != nil || evaluating == id else { return }
        shownTerms[id, default: []].formUnion(terms)
    }

    /// 自测：还留着“显示过”记录的跟踪有几次
    var shownSessionsForTesting: Int { shownTerms.count }

    /// 自测：清掉还没结算的跟踪状态（测试直接调 evaluate，不一定走到 last）
    func forgetForTesting() {
        learning = [:]
        shownTerms = [:]
        syncTentative()
    }

    /// App 要退出了：正在跟踪的这次马上结算（用最后读到的一版，不再现读），结算了还没算完的（推迟了 1 秒）也算完——
    /// 跟踪中加进词表、还没定下来的词，已经不成立的拿掉，还成立的定下来（不然打到一半的“Wisp”会一直留在词表里）
    func settleNow() {
        dispatchPrecondition(condition: .onQueue(.main))
        settlingNow = true
        defer { settlingNow = false }
        lock.lock()
        let s = session
        session = nil
        lock.unlock()
        stopWatching()
        if let s, let baseline = s.baseline {
            evaluate(id: s.id, baseline: baseline, final: s.last, speech: s.speech, last: true, confirmed: false,
                     record: s.dir.map { CorrectionRecord.Info(dir: $0, pastedAt: s.pastedAt, settledBy: "quit") })
        }
        for (id, st) in learning {
            // 结算时还在等模型回答的：照结算时能不能确认来，记录照写（等的那次记成 pending_at_quit）
            evaluate(id: id, baseline: st.baseline, final: st.final, speech: st.speech, last: true, confirmed: st.settleConfirmed ?? false,
                     record: st.settleRecord)
        }
        Vocabulary.flush()   // App 马上就退出了：等词表写进文件
    }

    /// 胶囊上说“已加入词表：GLM”，带“撤销”：点了把这几个词原样拿掉（词表满时为它们挤掉的旧词放回去），
    /// 记成撤销过的（以后再改对时先问，不自动加）。只列确实加进了词表的词。tag：跟踪的编号（结果卡片里改的是 nil）
    /// from：每个词原来被认成了什么（知道的话）：只加了一个词、知道从什么改过来的，说“已加入词表：Sophia（刚才认成了 Sofia）”
    private static func announce(_ changes: [Vocabulary.LearnedAdd], from: [String: String] = [:], tag: Int?) {
        let separator = L.t("clip.listSep")
        let terms = changes.map(\.term)
        MainActor.assumeIsolated {
            PillController.shared.undoable(addedText(terms, from: from), tag: tag,
                                           action: L.t("learn.undo"), seconds: undoLife,
                                           onShow: tag.map { id in { CorrectionLearner.shared.markShown(terms, id: id) } }) {
                // 加了之后用户又手动加了一次（改成了手动的词）、或者已经从词表里删了：这些不用拿，也不算撤销过
                let removed = Vocabulary.removeLearned(changes)
                Vocabulary.reject(removed)
                if let tag { CorrectionLearner.shared.undone(terms, id: tag) }
                Prefs.shared.changed()
                return removed.isEmpty ? "" : L.t("learn.removed", removed.joined(separator: separator))
            }
        }
    }

    /// 撤销过 / 删过的词又被改对了：不自动加，在胶囊上问“把 GLM 加入词表？”，带“加入”按钮。
    /// 点了才加（不再算删过），然后显示一句“已加入词表：GLM”——只列确实在词表里的词。tag：-跟踪的编号（结果卡片里改的是 nil）
    /// from：每个词原来被认成了什么（知道的话）。只问一个词、知道从什么改过来的：说清楚为什么问——
    /// “把 Sofia 改成了 Sophia，加进词表？”+“加入”
    private static func ask(_ terms: [String], from: [String: String] = [:], tag: Int?) {
        let separator = L.t("clip.listSep")
        MainActor.assumeIsolated {
            PillController.shared.ask(askText(terms, from: from), tag: tag, action: L.t("learn.add")) {
                Vocabulary.unreject(terms)
                // 还在跟踪的输入框里刚加的词不挤
                let present = Vocabulary.addLearnedTracked(terms, protecting: Array(Vocabulary.tentative)).present
                if let tag { CorrectionLearner.shared.answered(terms, id: -tag) }
                Prefs.shared.changed()
                // 一个也没进词表：词表满了
                if present.isEmpty { return L.t("learn.full") }
                let left = terms.filter { !present.contains($0) }
                if !left.isEmpty { sayFull(left) }   // 放进了一部分：没放进去的另说一句
                return addedText(present, from: from)
            }
        }
    }

    // MARK: 提示的说法

    /// 只有一个词、知道它原来被认成了什么（不是空的、和改成的不一样、不长、不跨行）：(原来的, 改成的)；别的情况 nil（用原来的说法）。
    /// 原来的是按词连起来的（汉字一个字一个词，“这 目 前”——学词的键就这么记，不动）：显示时汉字、假名、全角标点旁边的空格去掉，
    /// 拉丁字母的词之间照留（Open AI）
    static func fixPair(_ terms: [String], from: [String: String]) -> (from: String, to: String)? {
        guard terms.count == 1, let to = terms.first, let raw = from[to] else { return nil }
        let f = displayText(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !f.isEmpty, f != to, f.count <= 24, !f.contains(where: \.isNewline) else { return nil }
        return (f, to)
    }

    /// 按词连起来的文字给人看：一个空格两边有一边是汉字、假名、全角标点（History.isCJK；韩文词之间本来就有空格，不算）就去掉
    static func displayText(_ s: String) -> String {
        let chars = Array(s)
        var out = ""
        for (i, c) in chars.enumerated() {
            if c == " ", i > 0, i + 1 < chars.count,
               [chars[i - 1], chars[i + 1]].contains(where: { $0.unicodeScalars.first.map(History.isCJK) ?? false }) { continue }
            out.append(c)
        }
        return out
    }

    /// 问的那一句：“把 Sofia 改成了 Sophia，加进词表？”；说不清从什么改过来的：“把 Sophia 加入词表？”
    static func askText(_ terms: [String], from: [String: String]) -> String {
        if let p = fixPair(terms, from: from) { return L.t("learn.askFix", p.from, p.to) }
        return L.t("learn.ask", terms.joined(separator: L.t("clip.listSep")))
    }

    /// 加了之后说的那一句：“已加入词表：Sophia（刚才认成了 Sofia）”；说不清从什么改过来的：“已加入词表：Sophia”。
    /// 学词只是把词加进词表、让识别更容易认出它，没有“以后把 Sofia 换成 Sophia”的规则：说法不能让人以为以后不会再出现 Sofia
    static func addedText(_ terms: [String], from: [String: String]) -> String {
        if let p = fixPair(terms, from: from) { return L.t("learn.addedFix", p.from, p.to) }
        return L.t("learn.added", terms.joined(separator: L.t("clip.listSep")))
    }

    /// 自测用：把带着“从什么改过来”的说法换回原来的说法（“已加入词表：GLM（刚才认成了 JRM）”→“已加入词表：GLM”，问的同理），
    /// 原来就是原来的说法的原样返回。以前的用例只认词，不管原来被认成了什么
    static func plainWording(_ text: String) -> String {
        let from = NSRegularExpression.escapedPattern(for: "%1$@"), to = NSRegularExpression.escapedPattern(for: "%2$@")
        for (fix, plain) in [("learn.addedFix", "learn.added"), ("learn.askFix", "learn.ask")] {
            // 文案里的 %1$@（原来的）换成通配，%2$@（改成的，可能出现两次）第一次记下、后面要一样，其余字面照对
            let parts = NSRegularExpression.escapedPattern(for: L.t(fix)).components(separatedBy: to)
            guard parts.count >= 2 else { continue }
            let pattern = "^" + (parts[0] + "(?<to>.+?)" + parts.dropFirst().joined(separator: "\\k<to>"))
                .replacingOccurrences(of: from, with: "(?:.+?)") + "$"
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(withName: "to"), in: text) else { continue }
            return L.t(plain, String(text[r]))
        }
        return text
    }

    /// 词表被手动加的词占满了，学到的词一个也放不进去
    private static func sayFull(_ terms: [String]) {
        let list = terms.joined(separator: L.t("clip.listSep"))
        MainActor.assumeIsolated { PillController.shared.notice(L.t("learn.notAdded", list), action: "") }
    }

    /// 用户点了撤销：这次跟踪里不再管这几个词（不再加、不再问、不再提）
    private func undone(_ terms: [String], id: Int) {
        guard var st = learning[id] else { return }
        st.added.removeAll { terms.contains($0.term) }
        st.announced.removeAll { terms.contains($0) }
        st.past.formUnion(terms)
        learning[id] = st
        syncTentative()
    }

    /// 问着的词点了“加入”：是用户自己定的，之后怎么改都不拿掉；这次跟踪里不再问
    private func answered(_ terms: [String], id: Int) {
        guard var st = learning[id] else { return }
        st.asking.removeAll { terms.contains($0) }
        st.past.formUnion(terms)
        learning[id] = st
    }

    /// 对比、按规则挑词、加进词表、在胶囊上说（可以撤销；撤销过 / 删过的词改成问）。结果卡片里改的字走这里。只在主线程调用
    static func learn(baseline: String, final: String, speech: [String]) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard Vocabulary.autoLearn else { return }
        let limit = CorrectionRules.maxLearnedPerEdit
        let outcome = CorrectionRules.corrections(baseline: baseline, final: final, speech: speech)
        var wanted = Array(outcome.learn.filter { !Vocabulary.has($0) }.prefix(limit))
        for p in outcome.pending where wanted.count < limit && !Vocabulary.has(p.to) {
            // 本机只认得一个字 / 几个小写词连成的生词（越 → 月、a lot → alot）：只有模型判断得了，结果卡片里不问模型，所以不学、也不记“见过”
            if outcome.modelOnly.contains(p.to) { continue }
            let seen = outcome.seenKey(from: p.from, to: p.to)
            if Vocabulary.seenBefore(seen) { wanted.append(p.to) } else { Vocabulary.noteSeen(seen) }
        }
        let add = wanted.filter { !Vocabulary.wasRejected($0) }
        let ask = wanted.filter(Vocabulary.wasRejected)
        // 每个词原来被认成了什么（提示里说“把 Sofia 改成了 Sophia”）
        var sources = outcome.sources
        for p in outcome.pending where sources[p.to] == nil { sources[p.to] = p.from }
        if !add.isEmpty {
            // 还在跟踪的输入框里刚加的词不挤
            let r = Vocabulary.addLearnedTracked(add, protecting: Array(Vocabulary.tentative))
            if !r.added.isEmpty { announce(r.added, from: sources, tag: nil) }
            let left = add.filter { !r.present.contains($0) }
            if !left.isEmpty { sayFull(left) }   // 词表满了放不下的：说是哪个
            MainActor.assumeIsolated { Prefs.shared.changed() }
        }
        if !ask.isEmpty { Self.ask(ask, from: sources, tag: nil) }
    }

    // MARK: 跟踪

    /// 文字贴进去了没有：读焦点输入框的全文，里面找得到贴的话才开始跟踪
    private func capture(_ id: Int, attempt: Int) {
        lock.lock()
        let s = session
        lock.unlock()
        guard let s, s.id == id else { return }
        // 终端（包括编辑器里焦点在集成终端）：读到的是整屏文字，不是输入框，不跟踪
        if testField == nil, Clipboard.focusInTerminal(bundleID: s.bundleID) {
            lock.lock()
            if session?.id == id { session = nil }
            lock.unlock()
            return
        }
        var ok = false
        var read: (AXUIElement?, String)?
        if let testField {
            read = testField().map { (nil, CorrectionRules.clean($0)) }
        } else if let el = AX.focusedElement(), AX.pid(of: el) == s.pid,
                  let text = AX.text(of: el, maxLength: maxFieldLength).map(CorrectionRules.clean) {
            read = (el, text)
        }
        if let (el, text) = read, s.speech.contains(where: { text.contains($0) }) {
            lock.lock()
            if session?.id == id {
                session?.element = el
                session?.baseline = text
                session?.last = text
                session?.lastReadAt = now
                session?.unchangedSince = now
                ok = true
            }
            lock.unlock()
        }
        if ok {
            DispatchQueue.main.async { [weak self] in self?.startWatching(id) }
        } else if attempt < 2 {
            queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.capture(id, attempt: attempt + 1) }
        } else {
            lock.lock()
            if session?.id == id { session = nil }
            lock.unlock()
        }
    }

    private func startWatching(_ id: Int) {
        lock.lock()
        let current = session?.id == id
        lock.unlock()
        guard current else { return }
        stopWatching()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        t.setEventHandler { [weak self] in self?.tick(id) }
        t.resume()
        timer = t
        // 只看“按了键”和“是不是回车”，不记按了什么
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let isReturn = e.keyCode == 36 || e.keyCode == 76
            if isReturn, e.isARepeat { return }
            self?.keyDown(isReturn: isReturn)
        }
    }

    private func stopWatching() {
        let work = { [self] in
            timer?.cancel(); timer = nil
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// 读一次输入框。timer：每 0.7 秒的那次（读不到要计数）；按键之后补的那次不计数
    private func tick(_ id: Int, timer: Bool = true) {
        lock.lock()
        let s = session
        lock.unlock()
        guard let s, s.id == id else { return }
        if timer, now - s.startedAt > maxSeconds { settle(id: id, reread: true, quiet: 2.0, reason: "timeout"); return }
        let readAt = now
        let (found, blank) = readField(s)
        lock.lock()
        guard session?.id == id else { lock.unlock(); return }
        if !timer { trace?("按键后补读: \(found.map { String($0.1.suffix(24)) } ?? (blank ? "空的" : "读不到")) seq一致=\(session?.seq == s.seq)") }
        guard let (el, text) = found else {
            session?.pendingKeyAt = 0   // 这段话已经不在了：刚才那一下不是打在它里面的
            if blank { session?.cleared = true }
            if timer { session?.misses += 1 }
            let gone = (session?.misses ?? 0) >= 2, cleared = session?.cleared == true
            lock.unlock()
            if gone { settle(id: id, reread: false, quiet: 0, reason: cleared ? "cleared" : "unreadable") }   // 清空了（发出去了）或者读不到了
            return
        }
        session?.misses = 0
        session?.cleared = false
        // 读的过程中按了键 / 按回车时已经读过更新的一版：这次读到的作废
        if session?.seq == s.seq {
            if let el { session?.element = el }
            let pending: Double = session?.pendingKeyAt ?? 0
            if pending > 0 {   // 这段话还在：刚才那一下是打在它里面的
                let committed: Double = max(session?.lastKeyAt ?? 0, pending)
                session?.lastKeyAt = committed
                session?.pendingKeyAt = 0
            }
            let changed = text != session?.last
            let keyed = (session?.lastKeyAt ?? 0) > (session?.unchangedSince ?? 0)
            if changed {
                session?.last = text
                session?.sent = nil   // 按回车之后内容又变了（回车是换行，不是发送）
            }
            if changed || keyed { session?.unchangedSince = readAt }
            session?.lastReadAt = readAt
        }
        // 边改边学：改完停手了（内容半秒以上没变、最近一秒没按键），而且这一版还没算过
        var live: (baseline: String, text: String)?
        if let cur = session, let baseline = cur.baseline, cur.last != cur.evaluated,
           cur.last != baseline || cur.evaluated != nil,
           cur.lastReadAt - cur.unchangedSince >= 0.5, readAt - max(cur.lastKeyAt, cur.pendingKeyAt) >= liveQuiet {
            session?.evaluated = cur.last
            live = (baseline, cur.last)
        }
        lock.unlock()
        if let live {
            let speech = s.speech
            DispatchQueue.main.async { [self] in
                lock.lock()
                let current = session?.id == id
                lock.unlock()
                if current { evaluate(id: id, baseline: live.baseline, final: live.text, speech: speech, last: false) }
            }
        }
    }

    /// 读到的内容还是不是那个输入框的（还留着贴进去的话的三分之一以上）
    private func good(_ raw: String?, _ s: Session) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let text = CorrectionRules.clean(raw)
        let hit = s.chunks.filter { text.contains($0) }.count
        return hit * 3 >= s.chunks.count ? text : nil
    }

    /// 贴进去的话切成 4 个字一段，用来认“还是不是那段话”
    private static func chunks(_ speech: [String]) -> [String] {
        var out: [String] = []
        for line in speech {
            let c = Array(line)
            var i = 0
            while i < c.count {
                let piece = String(c[i..<min(i + 4, c.count)])
                if piece.count >= 3 { out.append(piece) }
                i += 4
            }
        }
        guard out.count > 60 else { return out }
        let step = Double(out.count) / 60
        return (0..<60).map { out[Int(Double($0) * step)] }
    }

    // MARK: 按键

    /// 按了回车（不是按住不放的重复）。FnKey 的按键拦截里调用：这时回车还没传给对方 App，输入框里是发送前的最后一版。
    /// 拦截里不能等（等的时候整个系统的键盘输入都卡着），所以只记下按回车的时刻、派到 queue 上去读（每个请求最多等 0.1 秒），
    /// 这里马上返回。读的请求和回车几乎同时到对方 App：多数时候先处理读，读到的还是发送前的那一版；
    /// 对方先处理了回车、已经清空了的，这次读不到，结算时退回用按键后补读的那一版（见 settle）。
    /// 读的时候又按了键：读到的可能带着回车之后打的字，不用。只在贴进去的那个 App 在最前面时才读
    func returnKeyDown() {
        let t = now
        lock.lock()
        let s = session
        lock.unlock()
        guard let s, s.baseline != nil else { return }
        if testField == nil {
            guard s.element != nil, NSWorkspace.shared.frontmostApplication?.processIdentifier == s.pid else { return }
        }
        returnHandledAt = t
        queue.async(qos: .userInteractive, flags: .enforceQoS) { [self] in   // 要赶在对方处理回车之前
            let readAt = now
            let text = readElement(s)
            lock.lock()
            defer { lock.unlock() }
            guard session?.id == s.id, session?.seq == s.seq, let text else { return }
            session?.seq += 1   // 回车之前的按键安排的补读不用再做了：这一版比它们新
            session?.misses = 0
            let lastKey: Double = max(session?.lastKeyAt ?? 0, session?.pendingKeyAt ?? 0)
            session?.lastKeyAt = lastKey
            session?.pendingKeyAt = 0
            if text != session?.last || lastKey > (session?.unchangedSince ?? 0) { session?.unchangedSince = readAt }
            session?.last = text
            session?.lastReadAt = readAt
            // 按回车时离上一个键太近，对方可能还没把那个字放进去：这一版不当成“发出去的内容”
            let settled: Bool = t - lastKey >= keySettle
            session?.sent = settled ? text : nil
        }
    }

    /// 按了别的键（不是 private：`--learn-test` 用它模拟按键）
    func keyDown(isReturn: Bool) {
        if isReturn {
            // 拦截那边刚处理过就不重复；没有拦截（还没装上）时尽量读一次，对方可能已经清空了
            if now - returnHandledAt > 0.3 { returnKeyDown() }
            return
        }
        lock.lock()
        session?.seq += 1
        session?.pendingKeyAt = now
        let id = session?.id, seq = session?.seq
        lock.unlock()
        // 打完这个键之后补读一次（后面又按了键就算了，等最后一个键的那次）
        guard let id, let seq else { return }
        queue.asyncAfter(deadline: .now() + keyReadDelay) { [self] in
            lock.lock()
            let current = session?.id == id && session?.seq == seq
            lock.unlock()
            if current { tick(id, timer: false) }
        }
    }
}
