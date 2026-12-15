import Foundation

/// 整理（TranscriptPolisher）帮你改了什么：拿整理前的原文和整理后的文字按词比一遍，
/// 数出删掉了几个口头禅（嗯、啊、那个、um、uh……）、另外改了几处（改错字、去重复、改说法）。
/// - 只比词：标点、大小写、空格、换行的变化不算；
/// - 中日文按字比，其他语言按词比；
/// - 连在一起的一段改动算一处；一段改动如果只是删掉口头禅，就只算口头禅，不算“改了一处”。
/// 数据页（Insights.swift）用；每段录制的结果记在 usage.json（UsageEntry.fillers / fixes）。
enum Cleanup {
    struct Count: Equatable {
        var fillers = 0
        var fixes = 0
    }

    /// 整理前 raw、整理后 polished；两边都没字时返回 nil（没说话的录制不算）
    static func count(raw: String, polished: String) -> Count? {
        let a = tokens(raw), b = tokens(polished)
        guard !a.isEmpty || !b.isEmpty else { return nil }
        guard a != b else { return Count() }
        // 特别长的录制、或者前后差得太多的不比了：比较的内存和时间随改动数的平方增长
        guard a.count + b.count < 8_000, abs(a.count - b.count) < max(200, (a.count + b.count) / 2) else { return nil }
        var removed = Set<Int>(), inserted = Set<Int>()
        for c in b.difference(from: a) {
            switch c {
            case .remove(let o, _, _): removed.insert(o)
            case .insert(let o, _, _): inserted.insert(o)
            }
        }
        var out = Count()
        var gone: [String] = [], added = 0
        func flush() {
            guard !gone.isEmpty || added > 0 else { return }
            let (fillers, rest) = matchFillers(gone)
            out.fillers += fillers
            if rest > 0 || added > 0 { out.fixes += 1 }
            gone = []; added = 0
        }
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) {
                gone.append(a[i]); i += 1
            } else if j < b.count, inserted.contains(j) {
                added += 1; j += 1
            } else {
                flush(); i += 1; j += 1
            }
        }
        flush()
        return out
    }

    /// 切词：中日文一个字一个词，其他按字母数字连续的一段；全部小写
    static func tokens(_ s: String) -> [String] {
        var out: [String] = [], word = ""
        func end() { if !word.isEmpty { out.append(word); word = "" } }
        for ch in s.lowercased().unicodeScalars {
            if History.isCJK(ch) {
                end()
                if CharacterSet.letters.contains(ch) { out.append(String(ch)) }
            } else if CharacterSet.alphanumerics.contains(ch) || ((ch == "'" || ch == "’") && !word.isEmpty) {
                word.unicodeScalars.append(ch)
            } else {
                end()
            }
        }
        end()
        return out
    }

    /// 删掉的一段里有几个口头禅（长的先匹配），剩下几个不是口头禅的词
    /// 一句话里除了口头禅还有几个词（中日文按字）：“嗯，那个”是 0，“好的”是 2。TranscriptPolisher.accept 用：
    /// 写了“我的要求”时，整句被整理成空的只在它本来就（几乎）只是口头禅时才算数
    static func nonFillerWords(_ s: String) -> Int { contentTokens(s).count }

    /// raw 是 next 开头的重说（“I think we should,” → “I think we should go with B.”、“我觉得我们应该，” → “我觉得我们应该先上线”）：
    /// raw 没说完（结尾是逗号、省略号或者没有标点；“。？！.?!”结尾的是说完了的一句，后面跟着引号、括号也一样，不算，见 SessionWriter.endsSentence），
    /// 而且去掉口头禅后的词就是 next 开头那几个词。“我不同意这个方案。” → “我不同意这个方案的第二点。”、
    /// “我不同意这个方案” → “他说我不同意这个方案” 都不算
    static func isRestart(_ raw: String, before next: String) -> Bool {
        if SessionWriter.endsSentence(raw.trimmingCharacters(in: .whitespacesAndNewlines)) { return false }
        let a = contentTokens(raw), b = contentTokens(next)
        guard !a.isEmpty, a.count <= b.count else { return false }
        return Array(b.prefix(a.count)) == a
    }

    /// 去掉口头禅以后剩下的词
    private static func contentTokens(_ s: String) -> [String] {
        let t = tokens(s)
        var out: [String] = [], k = 0
        while k < t.count {
            if let p = phrases.first(where: { p in k + p.count <= t.count && Array(t[k..<k + p.count]) == p }) { k += p.count }
            else { out.append(t[k]); k += 1 }
        }
        return out
    }

    private static func matchFillers(_ gone: [String]) -> (Int, Int) {
        var k = 0, fillers = 0, rest = 0
        while k < gone.count {
            if let p = phrases.first(where: { p in k + p.count <= gone.count && Array(gone[k..<k + p.count]) == p }) {
                fillers += 1; k += p.count
            } else {
                rest += 1; k += 1
            }
        }
        return (fillers, rest)
    }

    /// 常见的口头禅（按词切好，长的在前）。只在“整理时被删掉、没换成别的词”时才算
    private static let phrases: [[String]] = {
        let cjk = ["嗯", "啊", "呃", "额", "哦", "噢", "唔", "诶", "欸", "哎", "嘛", "那个", "這個", "这个", "那個", "就是", "然后", "然後",
                   "其实", "其實", "反正", "就是说", "就是說", "对吧", "對吧",
                   "えー", "えーと", "ええと", "えっと", "あのー", "あの", "まあ", "なんか", "うーん", "えと"]
        let words = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "eh", "hmm", "hm", "mm", "mhm",
                     "you know", "i mean", "like", "so", "well", "basically", "actually", "literally", "kind of", "sort of", "okay", "ok",
                     "euh", "ben", "bah", "du coup", "en fait", "genre",            // 法语
                     "äh", "ähm", "öh", "öhm", "halt", "quasi", "sozusagen",        // 德语
                     "este", "pues", "o sea", "bueno",                              // 西班牙语
                     "tipo", "né", "então", "hum", "ehm", "cioè", "allora", "insomma",   // 葡萄牙语、意大利语
                     "э", "эм", "ну", "типа", "как бы", "вот",                       // 俄语
                     "음", "어", "아", "그", "저기", "뭐", "막"]                         // 韩语
        let split = cjk.map { $0.map { String($0) } } + words.map { $0.split(separator: " ").map(String.init) }
        return split.sorted { $0.count > $1.count }
    }()
}
