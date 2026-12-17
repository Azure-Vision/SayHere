import Foundation

/// What cleanup (TranscriptPolisher) changed for you: compare the original text before cleanup with the text after, word by word,
/// and count how many filler words were removed (嗯, 啊, 那个, um, uh…) and how many other edits were made (typo fixes, repetition removed, rephrasing).
/// - Words only: changes to punctuation, case, spaces and line breaks don't count;
/// - Chinese and Japanese are compared by character, other languages by word;
/// - A contiguous run of changes counts as one edit; a run that only removes filler words counts as fillers only, not as "one edit".
/// Used by the stats page (Insights.swift); each recording's result is stored in usage.json (UsageEntry.fillers / fixes).
enum Cleanup {
    struct Count: Equatable {
        var fillers = 0
        var fixes = 0
    }

    /// raw before cleanup, polished after; returns nil when neither side has any words (recordings with no speech don't count)
    static func count(raw: String, polished: String) -> Count? {
        let a = tokens(raw), b = tokens(polished)
        guard !a.isEmpty || !b.isEmpty else { return nil }
        guard a != b else { return Count() }
        // Skip very long recordings and ones that differ too much: the comparison's memory and time grow with the square of the number of changes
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

    /// Tokenize: Chinese and Japanese one character per token, otherwise runs of letters and digits; all lowercased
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

    /// How many filler words are in a removed run (longest match first), and how many remaining words aren't fillers
    /// How many words a sentence has besides filler words (by character for Chinese and Japanese): "嗯，那个" (um, like) is 0,
    /// "好的" (okay) is 2. Used by TranscriptPolisher.accept:
    /// with "Your own rule" filled in, cleaning a whole sentence down to nothing only counts if it was (almost) nothing but fillers
    static func nonFillerWords(_ s: String) -> Int { contentTokens(s).count }

    /// raw is a restart of the beginning of next ("I think we should," → "I think we should go with B.", "我觉得我们应该，" → "我觉得我们应该先上线"):
    /// raw is unfinished (ends with a comma, an ellipsis or no punctuation; one ending in "。？！.?!" is a finished sentence,
    /// also when followed by quotes or brackets, and doesn't count, see SessionWriter.endsSentence),
    /// and its words minus fillers are exactly the first few words of next. "我不同意这个方案。" → "我不同意这个方案的第二点。" and
    /// "我不同意这个方案" → "他说我不同意这个方案" don't count
    static func isRestart(_ raw: String, before next: String) -> Bool {
        if SessionWriter.endsSentence(raw.trimmingCharacters(in: .whitespacesAndNewlines)) { return false }
        let a = contentTokens(raw), b = contentTokens(next)
        guard !a.isEmpty, a.count <= b.count else { return false }
        return Array(b.prefix(a.count)) == a
    }

    /// Words left after removing filler words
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

    /// Common filler words (pre-tokenized, longest first). Only counted when "removed by cleanup and not replaced by another word"
    private static let phrases: [[String]] = {
        let cjk = ["嗯", "啊", "呃", "额", "哦", "噢", "唔", "诶", "欸", "哎", "嘛", "那个", "這個", "这个", "那個", "就是", "然后", "然後",
                   "其实", "其實", "反正", "就是说", "就是說", "对吧", "對吧",
                   "えー", "えーと", "ええと", "えっと", "あのー", "あの", "まあ", "なんか", "うーん", "えと"]
        let words = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "eh", "hmm", "hm", "mm", "mhm",
                     "you know", "i mean", "like", "so", "well", "basically", "actually", "literally", "kind of", "sort of", "okay", "ok",
                     "euh", "ben", "bah", "du coup", "en fait", "genre",            // French
                     "äh", "ähm", "öh", "öhm", "halt", "quasi", "sozusagen",        // German
                     "este", "pues", "o sea", "bueno",                              // Spanish
                     "tipo", "né", "então", "hum", "ehm", "cioè", "allora", "insomma",   // Portuguese, Italian
                     "э", "эм", "ну", "типа", "как бы", "вот",                       // Russian
                     "음", "어", "아", "그", "저기", "뭐", "막"]                         // Korean
        let split = cjk.map { $0.map { String($0) } } + words.map { $0.split(separator: " ").map(String.init) }
        return split.sorted { $0.count > $1.count }
    }()
}
