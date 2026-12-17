import AppKit
import NaturalLanguage

/// Tone: cleanup uses the tone set for the category of app the text is pasted into (Settings → Transcription → Tone).
/// The categories build on Clipboard's paste-target tables (chatApps / richApps / aiApps / terminals / editors / browser domains);
/// this file only says which app falls into which category.
///
/// Tone only changes punctuation, capitals and lists, never what was said:
/// - Cleanup sends the tone name to the backend (tone in /api/polish, see Backend.polish), which appends one line to the system prompt (TONES):
///   Formal (English sentences capitalized, the final finished sentence ends with a period), Excited (exclamation marks for upbeat
///   sentences), Bullet points (several things become a list).
///   Casual and Very casual add nothing, so cleanup is exactly as before (evaluation: one more instruction makes the model's cleanup
///   a little worse).
/// - The final period and Very casual's lowercase are handled by the app (SessionWriter.applyTone): Formal keeps the period (neither
///   removes nor adds one); Very casual always removes it and lowercases common words at the start of English sentences; the others
///   keep "no period after a short dictation" as before (that switch still applies).
enum Tone: String, CaseIterable, Identifiable {
    case formal, casual, veryCasual = "very_casual", excited, structured
    var id: String { rawValue }
    var title: String { L.t("tone." + rawValue) }
    var detail: String { L.t("tone." + rawValue + ".detail") }

    /// Very casual: common words at the start of English sentences become lowercase (Hey → hey, The → the, Let's → let's). Only when
    /// sure; when unsure, leave it:
    /// - English paragraphs only: anything with CJK characters is left alone, and so is anything recognized as another language (German
    ///   nouns are capitalized, and Sie is the formal "you");
    /// - only the plain form of common words (commonWords) (capitalized, the rest lowercase, only letters and apostrophes): names and
    ///   products (Figma, Claude, Smith), inner capitals (GitHub, SessionWriter), dots / underscores / slashes / digits (Package.swift),
    ///   all caps (OK, API) and I are left alone;
    ///   so is a word directly followed by a capitalized word (New York), except greetings (Hey Mike → hey Mike);
    /// - sentence ends: 。！？ and line breaks; English . ! ? only when followed by whitespace (the dots in Next.js, v1.2 don't count).
    ///   Nor do dots after abbreviations like Dr. Mr. vs., one- or two-letter segments like U.S. e.g., or initials (J. Smith)
    static func lowercaseStarts(_ s: String) -> String {
        guard isEnglish(s) else { return s }
        var out = ""
        var start = true
        let chars = Array(s)
        for (i, c) in chars.enumerated() {
            if start, c.isLetter {
                out.append(lowersWord(chars, at: i) ? Character(c.lowercased()) : c)
                start = false
                continue
            }
            if !c.isWhitespace && !"\"'“‘(（「•-".contains(c) { start = false }
            if "。！？\n".contains(c) || (".!?".contains(c) && (i + 1 == chars.count || chars[i + 1].isWhitespace)
                                          && !(c == "." && abbreviation(before: i, chars))) { start = true }
            out.append(c)
        }
        return out
    }

    /// Not if it has CJK characters (Han, kana, Hangul); not if NLLanguageRecognizer is confident it's another language. Very short
    /// English ("Lol", "Nice one") is often guessed as another language, but with low confidence, so it still counts as English (only words
    /// from the common-word list are changed anyway)
    private static func isEnglish(_ s: String) -> Bool {
        if s.unicodeScalars.contains(where: { History.isCJK($0) || (0xAC00...0xD7AF).contains($0.value) || (0x1100...0x11FF).contains($0.value)
            || (0x3130...0x318F).contains($0.value) }) { return false }
        let r = NLLanguageRecognizer()
        r.processString(s)
        guard let (lang, p) = r.languageHypotheses(withMaximum: 1).first else { return true }
        return lang == .english || p < 0.7
    }

    /// The word starting at i (up to whitespace), with trailing punctuation removed; curly apostrophes made straight
    private static func word(_ chars: [Character], from i: Int) -> (end: Int, core: String) {
        var j = i
        while j < chars.count, !chars[j].isWhitespace { j += 1 }
        var w = String(chars[i..<j]).replacingOccurrences(of: "’", with: "'")
        while let l = w.last, ",.;:!?…\"')]）」』”".contains(l) { w.removeLast() }
        return (j, w)
    }

    private static func lowersWord(_ chars: [Character], at i: Int) -> Bool {
        let (end, w) = word(chars, from: i)
        guard commonWords.contains(w.lowercased()), w.allSatisfy({ $0.isLetter || $0 == "'" }),
              w.first?.isUppercase == true, w.dropFirst() == w.dropFirst().lowercased() else { return false }
        // Look at the next word (same line, no punctuation in between)
        var k = end
        while k < chars.count, chars[k].isWhitespace, chars[k] != "\n" { k += 1 }
        guard end - i == w.count, k > end, k < chars.count else { return true }
        let next = word(chars, from: k).core
        // A common word that's also a name, followed by is / was / said and the like: it's about the name (Will is out sick, Go is faster,
        // Next is the best framework), so leave it.
        // Will do, Go ahead, Nice one are still changed
        if nameLike.contains(w.lowercased()), namePredicates.contains(next.lowercased()) { return false }
        // A capitalized word (other than I): most likely part of a proper noun (New York, Good Morning America)
        if chars[k].isUppercase, next != "I", !next.hasPrefix("I'") { return greetings.contains(w.lowercased()) }
        return true
    }

    /// Words in commonWords that are also names: people (Will, May, Hope), the Go language, the city of Nice, Next.js, Grab,
    /// Google Meet / Keep, Wish
    private static let nameLike: Set<String> = ["will", "may", "hope", "go", "nice", "next", "grab", "meet", "keep", "wish"]
    private static let namePredicates: Set<String> = [
        "is", "was", "has", "had", "said", "says", "does", "did", "isn't", "wasn't", "hasn't", "hadn't", "doesn't", "didn't",
    ]

    /// The dot at i follows an abbreviation, not a sentence end: ones like Dr, Mr, vs; one- or two-letter segments like U.S, e.g, a.m;
    /// initials (J. Smith; a lone I doesn't count)
    private static func abbreviation(before i: Int, _ chars: [Character]) -> Bool {
        var j = i
        while j > 0, !chars[j - 1].isWhitespace { j -= 1 }
        let w = String(chars[j..<i]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'“‘(（")).lowercased()
        if w.count == 1, w != "i", w.first?.isLetter == true { return true }
        let parts = w.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count > 1, parts.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(\.isLetter) }) { return true }
        return abbreviations.contains(w)
    }

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "sr", "jr", "vs", "etc", "inc", "ltd", "co", "corp", "no", "approx", "dept",
        "est", "fig", "vol", "mt", "ave", "gen", "gov", "sen", "rep", "capt", "lt", "col", "sgt", "jan", "feb", "mar", "apr",
        "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    /// Greetings and replies: lowercased even when followed by a name (Hey Mike → hey Mike, Thanks John → thanks John)
    private static let greetings: Set<String> = [
        "hi", "hey", "hello", "yo", "dear", "morning", "thanks", "thank", "bye", "sorry", "congrats", "ok", "okay", "yes", "yeah",
        "yep", "no", "nope", "sure", "oh", "ah", "haha", "lol", "wow",
    ]

    /// Common English words at the start of a sentence: lowercasing them doesn't change the meaning (not names or products). Anything not
    /// here is left as is
    private static let commonWords: Set<String> = [
        // Pronouns, determiners
        "you", "we", "he", "she", "it", "they", "me", "us", "them", "this", "that", "these", "those", "there", "here", "my", "your",
        "our", "their", "his", "her", "its", "the", "a", "an", "some", "any", "all", "every", "each", "both", "either", "neither",
        "everyone", "everything", "someone", "something", "anyone", "anything", "nothing", "nobody", "one", "another", "other",
        // Conjunctions, prepositions, adverbs
        "and", "but", "or", "so", "because", "cause", "if", "when", "while", "then", "also", "plus", "though", "although", "since",
        "until", "unless", "as", "like", "just", "maybe", "probably", "actually", "honestly", "basically", "well", "anyway",
        "anyways", "still", "already", "almost", "really", "very", "too", "not", "only", "even", "again", "never", "always",
        "sometimes", "usually", "now", "today", "tonight", "tomorrow", "yesterday", "later", "soon", "after", "before", "first",
        "next", "last", "finally", "otherwise", "instead", "meanwhile", "hopefully", "luckily", "apparently", "obviously",
        "definitely", "totally", "exactly", "absolutely", "seriously", "literally", "kinda", "sorta", "on", "in", "at", "for",
        "to", "from", "with", "without", "about", "by", "of", "over", "under", "around", "through", "into", "out", "up", "down",
        // Question words, auxiliaries
        "what", "why", "how", "where", "who", "which", "whose", "whatever", "is", "are", "was", "were", "be", "been", "being", "do",
        "does", "did", "have", "has", "had", "can", "could", "will", "would", "should", "shall", "may", "might", "must",
        "don't", "doesn't", "didn't", "can't", "couldn't", "won't", "wouldn't", "shouldn't", "isn't", "aren't", "wasn't",
        "weren't", "haven't", "hasn't", "hadn't", "it's", "that's", "there's", "here's", "what's", "who's", "how's", "where's",
        "let's", "you're", "we're", "they're", "you'll", "we'll", "they'll", "it'll", "that'll", "you've", "we've", "they've",
        "you'd", "we'd", "they'd", "he's", "she's", "he'll", "she'll",
        // Common chat openers
        "hi", "hey", "hello", "yo", "yeah", "yep", "yup", "yes", "no", "nope", "nah", "ok", "okay", "alright", "sure", "thanks",
        "thank", "cool", "nice", "great", "awesome", "perfect", "amazing", "sounds", "sorry", "oh", "ah", "um", "uh", "hmm", "wow",
        "haha", "lol", "omg", "btw", "fyi", "please", "good", "bad", "love", "miss", "glad", "happy", "congrats", "congratulations",
        "welcome", "cheers", "bye", "morning", "night", "dear", "same", "agreed", "right", "true", "fine", "done", "noted",
        // Common verbs (imperatives, sentences without a subject)
        "let", "see", "talk", "call", "text", "ping", "got", "get", "go", "going", "gonna", "wanna", "gotta", "come", "coming",
        "check", "send", "sent", "give", "take", "make", "made", "tell", "ask", "need", "want", "think", "know", "guess", "hope",
        "wish", "feel", "looks", "look", "seems", "seem", "try", "use", "add", "fix", "remove", "update", "change", "move", "open",
        "close", "run", "stop", "start", "wait", "hold", "keep", "find", "show", "read", "write", "work", "working", "ship",
        "said", "says", "told", "thought", "went", "saw", "heard", "meet", "join", "bring", "grab", "pick", "leave",
        "remember", "forgot", "note", "sign", "review", "merge", "push", "pull", "test", "build", "deploy", "reply", "share",
    ]
}

enum ToneCategory: String, CaseIterable, Identifiable, Codable {
    case personal, work, email, agent, other
    var id: String { rawValue }
    var title: String { L.t("tone.cat." + rawValue) }

    /// The tones this category offers. Bullet points only for AI & coding: a list reads best when telling an agent several things, while
    /// chats and email shouldn't turn into lists on their own
    var tones: [Tone] { self == .agent ? [.structured, .formal, .casual] : [.formal, .casual, .veryCasual, .excited] }

    /// Defaults: chat Casual (as before, no period after a short dictation), email Formal, AI / agents Bullet points, everything else as
    /// before
    var defaultTone: Tone {
        switch self {
        case .personal, .work, .other: return .casual
        case .email: return .formal
        case .agent: return .structured
        }
    }

    var defaultsKey: String { "tone." + rawValue }
    var noteKey: String { "tone." + rawValue + ".note" }

    /// The user's own rule for this category (the field under the tone card in Settings, empty by default), e.g. "Never use exclamation
    /// marks" or "Use British spelling".
    /// Sent to the backend with the tone during cleanup (toneNote in /api/polish), which puts it at the end of the prompt:
    /// it only covers punctuation, capitals, spelling, number formats and line breaks, and wins over the tone when they conflict; other
    /// requests (translate, rewrite, answer, add a signature) are explicitly refused by the backend, and if the model follows them anyway,
    /// translations, big rewrites and emptied text are turned back into the original by TranscriptPolisher.accept.
    /// The final period and lowercase English starts (Casual, Very casual) are still done by the app after cleanup
    /// (SessionWriter.applyTone); the rule can't affect them, as the hint in Settings says.
    /// Direct OpenRouter calls during development don't send the rule.
    /// The right-click menu can't change it, so it isn't in the Prefs key table (otherwise the main window would refresh on every
    /// keystroke)
    static let noteLimit = 200

    /// As shown in the field (at most noteLimit characters, line breaks become spaces, leading / trailing whitespace kept: it's saved while
    /// typing, and a space typed mid-way mustn't be eaten). Empty isn't saved
    var noteDraft: String {
        get { UserDefaults.standard.string(forKey: noteKey) ?? "" }
        nonmutating set {
            let s = Self.limitNote(newValue)
            if s.allSatisfy(\.isWhitespace) { UserDefaults.standard.removeObject(forKey: noteKey) } else { UserDefaults.standard.set(s, forKey: noteKey) }
        }
    }

    /// What's sent to the backend: whitespace collapsed to single spaces and trimmed; nil if empty (left out of the request, as before this
    /// feature existed)
    var note: String? { Self.cleanNote(noteDraft) }

    /// Strips invisible format characters like the backend's cleanNote (zero-width spaces, soft hyphens, direction controls; ZWJ and ZWNJ
    /// used for joining stay): a rule with only these counts as empty
    static func cleanNote(_ s: String) -> String? {
        let visible = limitNote(s).unicodeScalars.filter { $0.properties.generalCategory != .format || $0.value == 0x200C || $0.value == 0x200D }
        let t = String(String.UnicodeScalarView(visible)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return t.isEmpty ? nil : t
    }

    /// Line breaks become spaces, at most noteLimit characters (counting visible characters, like the backend's cleanNote); a character
    /// over 16 UTF-16 units (a pile of stacked combining marks) is dropped, as on the backend, so at most 3 200 units go out; over 4 000
    /// the backend rejects the whole request
    static func limitNote(_ s: String) -> String {
        String(s.map { $0.isNewline ? " " : $0 }.filter { $0.utf16.count <= 16 }.prefix(noteLimit))
    }

    /// The tone the user picked (the default if never picked, or if the stored one isn't offered for this category)
    var tone: Tone {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(Tone.init(rawValue:)).flatMap { tones.contains($0) ? $0 : nil } ?? defaultTone }
        nonmutating set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    // MARK: Which app is in which category

    /// Chat apps in Clipboard.chatApps split by name into personal / work messages. Those in neither group (Notion) are "Other"; Spark
    /// is email
    private static let personalChats: Set<String> = ["WhatsApp", "Discord", "Telegram", "Signal", "LINE", "KakaoTalk"]
    private static let workChats: Set<String> = ["Slack", "Teams", "WeCom", "DingTalk", "Zoom", "Webex", "Mattermost", "Element"]
    private static let emailChats: Set<String> = ["Spark"]

    // The bundle id / host tables below are obfuscated (see Obf.swift), with the plain text in end-of-line comments. --tone-check
    // verifies the categories
    /// Not in chatApps: 微信 (WeChat), QQ and iMessage with mixed text and images (Clipboard.richApps), Messenger
    private static let personalApps: Set<String> = Obf.set([
        "OMl83x6kUek82XzzDiX8cC71aYAO",  // com.tencent.xinWeChat
        "OMl83x6kUek82XzzBz0=",  // com.tencent.qq
        "OMl83wuxT+Y8mUWyFCX+Qhj7Ug==",  // com.apple.MobileSMS
        "OMl83wygXO872Ge2WC3gRCPZbw==",  // com.facebook.archon
        "OMl83wygXO872Ge2WC3gRCPZb88etFn/JchoqBQVxg==",  // com.facebook.archon.developerID
    ])
    /// Email apps: Mail, Outlook and Superhuman from richApps, plus a few common ones
    private static let emailApps: Set<String> = Obf.set([
        "OMl83wuxT+Y8mWW8HyA=",  // com.apple.mail
        "OMl83weoXPg2xGe7AmLdUj/abo4R",  // com.microsoft.Outlook
        "OMl83xm0T+8r332wFyK8QifTYpUIvkE=",  // com.superhuman.electron
        "OMl83weoUu8qw3q4FyG8aiLbZJIOo0r7JA==",  // com.mimestream.Mimestream
        "MtI/kwauUPp31mGvGy37S3k=",  // it.bloop.airmail2
        "NNR23weuReM122nzAiTnSS/Tc4MTo0s=",  // org.mozilla.thunderbird
    ])
    // For AI / agents: terminals, VS Code-family editors, ChatGPT desktop, Claude desktop, Xcode, Zed (all Clipboard tables, see
    // of(bundleID:url:); pasting also gives them the version with paths, see Clipboard.keepsAgentVersion)

    /// Web email and chat (subdomains count too). Web AI chats go by Clipboard.aiApps' domains
    private static let emailHosts = Obf.list([
        "Nsd4nUSmUOU+223zFSP/",  // mail.google.com
        "NNNlnQWuVKQ13n64WC/9Sg==",  // outlook.live.com
        "NNNlnQWuVKQ20W60FSm8RCTb",  // outlook.office.com
        "NNNlnQWuVKQ20W60FSmhEX6YYo4X",  // outlook.office365.com
        "NNNlnQWuVKQ622eoEmL/TijEbpIVt1s=",  // outlook.cloud.microsoft
        "Nsd4nUSySvo8xWCoGy38CSjZbA==",  // mail.superhuman.com
        "OtZh3wKkRqQ62GU=",  // app.hey.com
        "Nsd4nUS4XuI22Ca+GSE=",  // mail.yahoo.com
        "Nsd4nUSxTeUt2GbzGyk=",  // mail.proton.me
        "OtZh3wygTP401mGxWC/9Sg==",  // app.fastmail.com
        "Nsd4nUS7UOI2mWuyGw==",  // mail.zoho.com
        "Nsd4nUSwTqQ62GU=",  // mail.qq.com
        "Nsd4nUTwCbl31Gew",  // mail.163.com
        "Nsd4nUTwDbx31Gew",  // mail.126.com
        "Nsd4nUSgU+MgwmbzFSP/",  // mail.aliyun.com
    ])
    private static let personalHosts = Obf.list(["NsNigg+vWO8rmWuyGw=="])  // messenger.com
    private static let workHosts = Obf.list(["OM5whUSmUOU+223zFSP/"])  // chat.google.com

    /// Categorizes by bundle ID (for browsers and 飞书 / Lark, also by the current page's URL). Reads no UI, so it can be called on any
    /// thread
    static func of(bundleID b: String, url: URL?) -> ToneCategory {
        if let chat = Clipboard.chatApps.first(where: { $0.bundleIDs.contains(b) }) { return group(chat.name) ?? .other }
        if personalApps.contains(b) { return .personal }
        if emailApps.contains(b) { return .email }
        if Clipboard.agentApps.contains(b) || b.hasPrefix("com.jetbrains.") || Clipboard.terminalApps.contains(b) || Clipboard.ideApps.contains(b)
            || Clipboard.chatGPTApps.contains(b) { return .agent }
        // 飞书 (Lark) desktop: the chat box is a local page, cloud docs are https pages (same check as PasteController)
        if Clipboard.larkApps.contains(b) { return url?.scheme == "https" ? .other : .work }
        if Clipboard.browsers.contains(b) || isWebApp(b), let url, let host = url.host?.lowercased() {
            func under(_ d: String) -> Bool { host == d || host.hasSuffix("." + d) }
            if emailHosts.contains(where: under) { return .email }
            if Clipboard.isDocEditor(host: host, path: url.path) { return .other }
            let path = url.path.lowercased()
            if let chat = Clipboard.chatApps.first(where: { $0.hosts.contains(where: under) }) {
                return chat.name == "Slack" && path.hasPrefix("/docs/") ? .other : group(chat.name) ?? .other   // Slack canvases are documents
            }
            if personalHosts.contains(where: under) { return .personal }
            // 飞书 (Lark) on the web: Sheets, Base, Slides, Minutes and the like aren't chat (Docs and Wiki are in isDocEditor above)
            if Obf.list(["N8djmhm0Vv48mWuyGw==", "PcN4ggK0Eek3", "N8djmgWnWeM60ia+GSE="]).contains(where: under) {  // larksuite.com, feishu.cn, larkoffice.com
                return larkDocPaths.contains { path.hasPrefix($0) } ? .other : .work
            }
            if workHosts.contains(where: under) { return .work }
            if Clipboard.aiApps.contains(where: { $0.hosts.contains(where: under) }) { return .agent }
        }
        return .other
    }

    private static let larkDocPaths = ["/sheets/", "/base/", "/slides/", "/minutes/", "/mindnotes/", "/file/", "/drive/", "/bitable/"]

    private static func group(_ chatName: String) -> ToneCategory? {
        personalChats.contains(chatName) ? .personal : workChats.contains(chatName) ? .work : emailChats.contains(chatName) ? .email : nil
    }

    /// Web pages installed as apps by a browser (Chrome / Edge's com.google.Chrome.app.<id>, Safari's "Add to Dock"): treated as the
    /// browser, categorized by URL
    static func isWebApp(_ b: String) -> Bool {
        b.hasPrefix("com.apple.Safari.WebApp.") || Clipboard.browsers.contains { b.hasPrefix($0 + ".app.") }
    }

    // MARK: Settings page

    /// Apps the "Used in …" line can list: ones common in the US first, then Chinese ones (then Japanese and Korean). Each app is a group
    /// of bundle IDs (several versions of the same app), taken from Clipboard's tables where possible so they match the categorization
    var candidates: [[String]] {
        func chat(_ name: String) -> [String] { Clipboard.chatApps.first { $0.name == name }?.bundleIDs.sorted() ?? [] }
        switch self {
        // The bundle ids here are obfuscated too (see Obf.swift), with the plain text in end-of-line comments; chat(...) takes them from
        // Clipboard, already obfuscated
        case .personal:
            return [Obf.list(["OMl83wuxT+Y8mUWyFCX+Qhj7Ug=="]), chat("WhatsApp"), chat("Telegram"), chat("Discord"),  // com.apple.MobileSMS
                    Obf.list(["OMl83wygXO872Ge2WC3gRCPZbw==", "OMl83wygXO872Ge2WC3gRCPZb88etFn/JchoqBQVxg=="]), chat("Signal"),  // com.facebook.archon(.developerID)
                    Obf.list(["OMl83x6kUek82XzzDiX8cC71aYAO"]), Obf.list(["OMl83x6kUek82XzzBz0="]), chat("LINE"), chat("KakaoTalk")]  // com.tencent.xinWeChat / com.tencent.qq
        case .work:
            return [chat("Slack"), chat("Teams"), chat("Zoom"), chat("Webex"), chat("Mattermost"), chat("Element"),
                    Clipboard.larkApps.sorted(), chat("WeCom"), chat("DingTalk")]
        case .email:
            return [Obf.list(["OMl83wuxT+Y8mWW8HyA="]), Obf.list(["OMl83weoXPg2xGe7AmLdUj/abo4R"]), Obf.list(["OMl83xm0T+8r332wFyK8QifTYpUIvkE="]), chat("Spark"),  // com.apple.mail / com.microsoft.Outlook / com.superhuman.electron
                    Obf.list(["OMl83weoUu8qw3q4FyG8aiLbZJIOo0r7JA=="]), Obf.list(["MtI/kwauUPp31mGvGy37S3k="]), Obf.list(["NNR23weuReM122nzAiTnSS/Tc4MTo0s="])]  // com.mimestream.Mimestream / it.bloop.airmail2 / org.mozilla.thunderbird
        case .agent:
            return [Obf.list(["OMl83wWxWuQ43ia+GSj3Xw==", "OMl83wWxWuQ43ia+Hi3m"]), Obf.list(["OMl83wuvS+Ir2Hi0FWLxSyrDZYQcvl3+LNRzuQks"]), Obf.list(["OMl83x6uW+8q3HyyBmKgFHuFMNIXq0OuPpNt9FQ="]),  // com.openai.codex,com.openai.chat / com.anthropic.claudefordesktop / com.todesktop.230313mzl4w4u92
                    Obf.list(["OMl83weoXPg2xGe7AmLEdAjZZYQ=", "OMl83weoXPg2xGe7AmLEdAjZZYQzv1zzLcJqvg==", "OMl83xyyXOU93n2w"]), Obf.list(["OMl83w+5Xuws2WupHyP8CTzfb4UJpF38"]), Obf.list(["P8Nn3wGoTeV3022uHTj9Vw=="]),  // com.microsoft.VSCode(Insiders)/com.vscodium / com.exafunction.windsurf / dev.kiro.desktop
                    Obf.list(["P8Nn3xCkW6QD0mw=", "P8Nn3xCkW6QD0mzwJj73USLTdg=="]), Obf.list(["OMl83wuxT+Y8mWypWBTxSC/T"]), Obf.list(["OMl83wuxT+Y8mVy4BCH7SSra"]), Obf.list(["OMl83w2uUO010muyEim8Tj/Tc4xI"]),  // dev.zed.Zed(-Preview) / com.apple.dt.Xcode / com.apple.Terminal / com.googlecode.iterm2
                    Obf.list(["P8Nn3x2gTfp34GmvBmHBUyrUbYQ="]), Obf.list(["OMl83weoS+kx0mSxHmL1TyTFdZUD"]), Obf.list(["OMl83x6zXu931nit"])]  // dev.warp.Warp-Stable / com.mitchellh.ghostty / com.trae.app
        case .other: return []
        }
    }

    /// The ones installed on this Mac (in the order above, at most 4): bundle ID (for the icon) and the local display name. Apps that
    /// aren't installed aren't listed
    var installedApps: [(bundleID: String, name: String)] {
        var out: [(bundleID: String, name: String)] = []
        for ids in candidates where out.count < 4 {
            for b in ids {
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b), !url.path.contains("/.Trash/") else { continue }
                out.append((b, Self.appName(at: url)))
                break
            }
        }
        return out
    }

    /// The app's name in the UI language (L.code, not necessarily the system language): 信息 (Messages), 微信 (WeChat), 终端 (Terminal)…
    /// Reads the app's own InfoPlist translations (one InfoPlist.loctable for system apps, xx.lproj/InfoPlist.strings for others); without
    /// that language, uses the name shown in Finder
    static func appName(at url: URL) -> String {
        var name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name.removeLast(4) }
        guard let bundle = Bundle(url: url) else { return name }
        let lang = L.code
        func pick(_ available: [String]) -> String? {
            guard let best = Bundle.preferredLocalizations(from: available, forPreferences: [lang]).first,
                  Locale(identifier: best).language.languageCode == Locale(identifier: lang).language.languageCode else { return nil }
            return best
        }
        // Some names carry invisible direction marks around them (WhatsApp's "\u{200E}WhatsApp")
        let marks = CharacterSet(charactersIn: "\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}").union(.whitespaces)
        func title(_ d: [String: Any]?) -> String? {
            (((d?["CFBundleDisplayName"] ?? d?["CFBundleName"]) as? String)?.trimmingCharacters(in: marks)).flatMap { $0.isEmpty ? nil : $0 }
        }
        if let u = bundle.url(forResource: "InfoPlist", withExtension: "loctable"),
           let table = NSDictionary(contentsOf: u) as? [String: [String: Any]], let l = pick(Array(table.keys)), let t = title(table[l]) { return t }
        if let l = pick(bundle.localizations), let p = bundle.path(forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: l),
           let d = NSDictionary(contentsOfFile: p) as? [String: Any], let t = title(d) { return t }
        return name.trimmingCharacters(in: marks)
    }

    /// When none are installed: web versions in the browser count for this category too (see the domains in of(bundleID:url:)), so list
    /// those. Messages, Mail and Terminal come with the system, so in practice only "Work messages" needs this
    var webApps: [String] {
        switch self {
        case .personal: return ["WhatsApp", "Messenger", "Telegram"]
        case .work: return ["Slack", "Teams", "Google Chat", L.code.hasPrefix("zh") ? "飞书" : "Lark"]
        case .email: return ["Gmail", "Outlook"]
        case .agent: return ["ChatGPT", "Claude", "Gemini"]
        case .other: return []
        }
    }

    /// The example on the Settings card: one short sentence per category (written Formal in i18n), the other tones derived by the real
    /// rules: the final period and Very casual's lowercase via SessionWriter.applyTone (as after a recording, honoring the "No period at the
    /// end of short dictations" switch); exclamation marks are added by the model during cleanup, so here they're applied the same way
    func example(_ tone: Tone) -> String {
        if tone == .structured { return L.t("tone.ex.agentList") }
        let base = L.t("tone.ex." + rawValue)
        switch tone {
        case .excited: return Self.exclaimed(base)
        default: return SessionWriter.applyTone([base], paragraphs: [[base]], tone: tone, drop: SessionWriter.dropFinalPeriod)[0]
        }
    }

    /// The final period becomes an exclamation mark (Chinese "。" → "！", otherwise "." → "!"); question marks stay
    static func exclaimed(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let last = t.last else { return t }
        if last == "。" { return String(t.dropLast()) + "！" }
        if last == "." && !t.hasSuffix("..") { return String(t.dropLast()) + "!" }
        return t
    }
}

/// Which category the place the recording will be pasted into falls in (sets the tone, see ToneCategory). Read in the background as
/// soon as the recording ends (category).
/// It used to also remember the window and the input field's pane to filter scrolling (scrolling in the conversation being replied to
/// wasn't listed); scrolling is no longer recorded, so only the category is left.
/// .paste-window.json left by older recordings is no longer read
enum ToneTarget {
    /// Claude desktop's bundle id (obfuscated, see Obf.swift; verified by --obf-check)
    static let claudeDesktop = Obf.s("OMl83wuvS+Ir2Hi0FWLxSyrDZYQcvl3+LNRzuQks")  // com.anthropic.claudefordesktop

    /// Where the recording will be pasted. front: the frontmost app when the recording is ended (read on the main thread and passed in;
    /// this runs in the background as soon as the recording ends, alongside the final transcription).
    /// Goes by the app with input focus, as InputFocus does: floating panels that don't come to the front, like Spotlight, Raycast and
    /// Alfred, count as themselves, not as the app behind them; web-app windows installed by Chrome belong to the Chrome process, so the
    /// URL is read as for Chrome. Browsers, web apps and 飞书 (Lark) read the current page's URL (the page's accessibility tree was already
    /// enabled during recording).
    /// If Say Here itself is in front (the onboarding practice box, the main window), returns nil: no tone, as before. Makes synchronous
    /// cross-process calls, so don't call it on the main thread
    static func category(front: NSRunningApplication?) -> ToneCategory? {
        let own = ProcessInfo.processInfo.processIdentifier
        guard let front, front.processIdentifier != own else { return nil }
        var app = front
        if AX.isTrusted {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.3)
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &v) == .success, let v,
               CFGetTypeID(v) == AXUIElementGetTypeID() {
                let pid = AX.pid(of: v as! AXUIElement)
                if pid == own { return nil }
                if pid > 0, pid != front.processIdentifier, let owner = NSRunningApplication(processIdentifier: pid) { app = owner }
            }
        }
        guard let b = app.bundleIdentifier else { return .other }
        let browser = Clipboard.browsers.contains(b) || ToneCategory.isWebApp(b)
        let url = browser || Clipboard.larkApps.contains(b) ? AX.focusedWebURL() : nil
        return ToneCategory.of(bundleID: b, url: url)
    }
}

// Self-check: app categories, how the examples are derived, final periods
//   SayHere --tone-check
enum ToneDebug {
    static func run(_ args: [String]) {
        guard args.count >= 2, args[1] == "--tone-check" else { return }
        var failed = false
        func check(_ got: String, _ want: String, _ what: String) {
            let ok = got == want
            print(ok ? "✓" : "✗", what); if !ok { print("   得到", got, "要的是", want); failed = true }
        }
        func cat(_ b: String, _ u: String? = nil) -> String { ToneCategory.of(bundleID: b, url: u.flatMap(URL.init(string:))).rawValue }
        check(cat("com.tencent.xinWeChat"), "personal", "微信 → 个人消息")
        check(cat("net.whatsapp.WhatsApp"), "personal", "WhatsApp → 个人消息")
        check(cat("com.tinyspeck.slackmacgap"), "work", "Slack → 工作消息")
        check(cat("com.larksuite.larkApp", "file:///x/messenger-chat/index.html"), "work", "飞书聊天框 → 工作消息")
        check(cat("com.larksuite.larkApp", "https://x.feishu.cn/docx/abc"), "other", "飞书云文档 → 其他")
        check(cat("com.apple.mail"), "email", "邮件 → 邮件")
        check(cat("com.microsoft.Outlook"), "email", "Outlook → 邮件")
        check(cat("com.readdle.SparkDesktop"), "email", "Spark → 邮件")
        check(cat("com.google.Chrome", "https://mail.google.com/mail/u/0/#inbox"), "email", "网页版 Gmail → 邮件")
        check(cat("com.apple.Safari", "https://app.slack.com/client/T1"), "work", "网页版 Slack → 工作消息")
        check(cat("com.apple.Safari", "https://web.whatsapp.com/"), "personal", "网页版 WhatsApp → 个人消息")
        check(cat("com.google.Chrome", "https://claude.ai/new"), "agent", "网页版 Claude → AI 和编程")
        check(cat("com.google.Chrome", "https://docs.google.com/document/d/1"), "other", "Google 文档 → 其他")
        check(cat("com.google.Chrome", "https://news.ycombinator.com/"), "other", "别的网页 → 其他")
        check(cat("com.google.Chrome"), "other", "读不到网址的浏览器 → 其他")
        check(cat("com.apple.Terminal"), "agent", "终端 → AI 和编程")
        check(cat("com.todesktop.230313mzl4w4u92"), "agent", "Cursor → AI 和编程")
        check(cat("com.openai.chat"), "agent", "ChatGPT 桌面版 → AI 和编程")
        check(cat(ToneTarget.claudeDesktop), "agent", "Claude 桌面版 → AI 和编程")  // the bundle id uses the obfuscated constant, so no plain text is left in the binary
        check(cat("com.jetbrains.intellij"), "agent", "JetBrains → AI 和编程")
        check(cat("notion.id"), "other", "Notion → 其他")
        check(cat("com.apple.Notes"), "other", "备忘录 → 其他")
        check(cat("com.google.Chrome.app.fmgjjmmmlfnkbppncabfkddbjimcfncm", "https://mail.google.com/mail/u/0/"), "email", "Chrome 装的网页 App（Gmail）→ 邮件")
        check(cat("com.apple.Safari.WebApp.6A1B2C3D-0000-1111-2222-333344445555", "https://app.slack.com/client/T1"), "work",
              "Safari 的网页 App（Slack）→ 工作消息")
        check(cat("com.google.Chrome.app.abc"), "other", "读不到网址的网页 App → 其他")
        check(cat("com.raycast.macos"), "other", "Raycast 的浮窗 → 其他（不算后面那个 App）")
        // Docs in 飞书 (Lark) on the web and in Slack aren't chat (pasting there doesn't filter scrolling as for chat, and the tone is "Other")
        for path in ["/sheets/shtcn1", "/base/bascn1", "/slides/sldcn1", "/minutes/obcn1"] {
            check(cat("com.google.Chrome", "https://x.feishu.cn" + path), "other", "飞书网页版 \(path) → 其他")
        }
        check(cat("com.google.Chrome", "https://x.larkoffice.com/sheets/shtcn1"), "other", "Lark 网页版表格 → 其他")
        check(cat("com.google.Chrome", "https://x.feishu.cn/next/messenger"), "work", "飞书网页版聊天 → 工作消息")
        check(cat("com.apple.Safari", "https://app.slack.com/docs/T1/F1"), "other", "Slack 的 canvas → 其他")
        check(cat("com.apple.Safari", "https://app.slack.com/client/T1/C1"), "work", "网页版 Slack 的频道 → 工作消息")
        check(cat("com.apple.Spotlight"), "other", "聚焦搜索 → 其他")

        // Settings "Used in …": the listed apps themselves fall in this category; only installed ones, in order, at most 4; when none are
        // installed, there are web versions to list
        for c in ToneCategory.allCases where c != .other {
            let wrong = c.candidates.joined().filter { cat($0) != c.rawValue }
            check(wrong.joined(separator: " "), "", "\(c.rawValue)：列的 App 都分在这一类")
            let order = c.candidates.map { Set($0) }, apps = c.installedApps
            let idx = apps.map { a in order.firstIndex { $0.contains(a.bundleID) } ?? -1 }
            check("\(apps.count <= 4 && !idx.contains(-1) && idx == idx.sorted() && !c.webApps.isEmpty)", "true",
                  "\(c.rawValue)：装了的按顺序、最多 4 个 → " + apps.map(\.name).joined(separator: ", "))
        }
        check("\([ToneCategory.personal, .email, .agent].allSatisfy { !$0.installedApps.isEmpty })", "true", "信息、邮件、终端是系统自带的：这三类总有 App 可列")

        // Very casual lowercase: only common words at the start of English sentences; anything uncertain is left alone
        let lower: [(String, String, String)] = [
            ("Hey, are you free? I think so. OK then. Let's go", "hey, are you free? I think so. OK then. let's go", "句首常用词小写，I 和 OK 不动"),
            ("Sounds good. See you at 7.", "sounds good. see you at 7.", "每句开头都改"),
            ("The build is green. Ship it\n- Fix the footer\n- Update the docs", "the build is green. ship it\n- fix the footer\n- update the docs",
             "换行、列表项开头也改"),
            ("Hey Mike, thanks. Thanks John", "hey Mike, thanks. thanks John", "打招呼后面跟人名照改，人名不动"),
            ("GitHub is down. SessionWriter crashes. Package.swift is wrong", "GitHub is down. SessionWriter crashes. Package.swift is wrong",
             "中间有大写、带点的不动"),
            ("Figma is open. Claude Code is fine. Smith called", "Figma is open. Claude Code is fine. Smith called", "人名、产品名不动"),
            ("New York was fun. Good Morning America is on", "New York was fun. Good Morning America is on", "后面紧跟大写词（专有名词）的不动"),
            ("We met Dr. Will today. See the U.S. Open later. Use e.g. Python", "we met Dr. Will today. see the U.S. Open later. use e.g. Python",
             "Dr.、U.S.、e.g. 后面不算句首"),
            ("Next.js is fine. So do I. The end", "Next.js is fine. so do I. the end", "Next.js 本身不动、里面的点不算句末，句末的 I 照常"),
            ("好的。Figma 那个稿子我看了。Sounds good", "好的。Figma 那个稿子我看了。Sounds good", "有中文的段落不动"),
            ("Sie haben recht. Was machst du heute", "Sie haben recht. Was machst du heute", "德文不动"),
            ("Gracias. Nos vemos mañana", "Gracias. Nos vemos mañana", "别的语言不动"),
            ("Lol. Nice one", "lol. nice one", "很短、认不准语言的英文照改"),
            ("Will is out sick. Go is faster. Nice is lovely. Next is the best framework. Grab is down. May said no",
             "Will is out sick. Go is faster. Nice is lovely. Next is the best framework. Grab is down. May said no", "也是名字的词后面跟 is、said 不动"),
            ("Will do. Go ahead. Nice one. Next time. Grab lunch? Hope you're well. May I ask", "will do. go ahead. nice one. next time. grab lunch? hope you're well. may I ask",
             "这些词平常的用法照改"),
        ]
        for (s, want, what) in lower { check(Tone.lowercaseStarts(s), want, "很随意：" + what) }
        // Each category's own rule: one line, at most 200 characters (visible characters, as on the backend); when sent, whitespace is
        // collapsed and trimmed, and an empty rule is left out
        check(ToneCategory.limitNote("Never use\nexclamation\r\nmarks "), "Never use exclamation marks ", "要求：换行换成空格，打到一半的空格留着")
        check(ToneCategory.limitNote(String(repeating: "x", count: 250)), String(repeating: "x", count: 200), "要求：最多 200 个字")
        check(ToneCategory.limitNote(String(repeating: "कि", count: 250)), String(repeating: "कि", count: 200), "要求：带元音符号的字算一个")
        check(ToneCategory.cleanNote("  数字用   阿拉伯数字\n ") ?? "nil", "数字用 阿拉伯数字", "要求：发出去前空白并成一个、去掉首尾")
        check(ToneCategory.cleanNote(" \n\t ") ?? "nil", "nil", "要求：只有空白就是没写")
        check(ToneCategory.cleanNote("") ?? "nil", "nil", "要求：没写不带")
        check(ToneCategory.cleanNote("\u{200B}\u{00AD}\u{FEFF}") ?? "nil", "nil", "要求：只有看不见的字符就是没写")
        check(ToneCategory.cleanNote("a\u{200B}b 👨‍👩‍👧") ?? "nil", "ab 👨‍👩‍👧", "要求：去掉零宽空格，表情里的连字符留着")
        check(ToneCategory.limitNote("Never" + String(repeating: "\u{0301}", count: 50) + " shout"), "Neve shout", "要求：叠了一堆附加符号的字不要")
        check("\(ToneCategory.limitNote(String(repeating: "👩🏽‍❤️‍💋‍👨🏻", count: 300)).utf16.count <= 3_200)", "true", "要求：最多 3 200 个 UTF-16 单位")
        // Same with a rule written: the final period and lowercase English starts follow the tone and are done by the app (applyTone ignores
        // the rule); Very casual + an unrelated rule → still lowercased, period removed
        var noted = TranscriptOutput(language: "en", model: "m", segments: [SpeechSegment(start: 0, end: 1, text: "Sounds good. I'll organise it tomorrow.")])
        noted.tone = Tone.veryCasual.rawValue; noted.toneNote = "Use British spelling"; noted.noteApplied = true; noted.polishModel = "m"
        check(SessionWriter.markdown(dir: FileManager.default.temporaryDirectory, events: [], keep: [], frames: [:], transcript: noted, transcriptError: nil),
              "sounds good. I'll organise it tomorrow\n", "很随意 + 不相干的要求：照样小写、去句号")
        // With a rule, the whole sentence deleted: accepted only if the original was just filler words, otherwise the original is used
        // ("make it shorter", "drop the small talk")
        check("\(TranscriptPolisher.accept("", raw: "嗯，那个", withNote: true))", "true", "要求 + 只有口头禅的句子删空：算数")
        check("\(TranscriptPolisher.accept("", raw: "Um, okay.", withNote: true))", "true", "要求 + 英文口头禅删空：算数")
        check("\(TranscriptPolisher.accept("", raw: "Hope you had a great weekend.", withNote: true))", "false", "要求 + 有内容的句子删空：用原句")
        check("\(TranscriptPolisher.accept("", raw: "我就是想说一下这个事情", withNote: true))", "false", "要求 + 有内容的中文删空：用原句")
        check("\(TranscriptPolisher.accept("", raw: "Hope you had a great weekend."))", "true", "没写要求：和以前一样")
        check("\(TranscriptPolisher.accept("", raw: "I think we should,", withNote: true, next: "I think we should go with option B."))", "true",
              "要求 + 下一句开头的重说删空：算数")
        check("\(TranscriptPolisher.accept("", raw: "Um, I think we should,", withNote: true, next: "I think we should go with B."))", "true",
              "要求 + 带口头禅的重说删空：算数")
        check("\(TranscriptPolisher.accept("", raw: "我觉得我们应该，", withNote: true, next: "我觉得我们应该先上线再说。"))", "true", "要求 + 中文重说删空：算数")
        check("\(TranscriptPolisher.accept("", raw: "Hope you had a great weekend.", withNote: true, next: "The report is due Friday."))", "false",
              "要求 + 下一句不是重说：用原句")
        // Not a restart: a finished sentence (ending in 。？！.?!), or one that merely appears in the middle of the next sentence
        let notRestarts: [(String, String)] = [
            ("我不同意这个方案。", "我不同意这个方案的第二点。"), ("不要删这个文件。", "不要删这个文件夹。"), ("我不同意这个方案。", "他说我不同意这个方案。"),
            ("Send it to Alex today.", "Send it to Alex today or tomorrow?"), ("Please do not merge this.", "Please do not merge this until Friday."),
            ("我不同意这个方案", "他说我不同意这个方案"), ("send it to Alex", "Can you send it to Alex today?"),
            ("\"Send it to Alex today.\"", "Send it to Alex today or tomorrow?"), ("「我不同意这个方案。」", "我不同意这个方案的第二点。"),
            ("（不要删这个文件。）", "不要删这个文件夹。"),
        ]
        for (raw, next) in notRestarts {
            check("\(TranscriptPolisher.accept("", raw: raw, withNote: true, next: next))", "false", "要求 + 不是重说（\(raw) → \(next)）：用原句")
        }
        check("\(TranscriptPolisher.accept("", raw: "So I was gonna say…", withNote: true, next: "So I was gonna say we ship Friday."))", "true",
              "要求 + 省略号结尾的重说：算数")
        // The model added a line break: joining sentences adds no extra space around it
        check(SessionWriter.joinSentences(["Hello.\n", "How are you?"]), "Hello.\nHow are you?", "换行后面不加空格")
        check(SessionWriter.joinSentences(["Hello.", "\nHow are you?"]), "Hello.\nHow are you?", "换行前面不留空格")
        check(SessionWriter.joinSentences(["你好。\n", "在吗？"]), "你好。\n在吗？", "中文换行照样接上")
        // The exported transcript.json doesn't include "Your own rule"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tone-check-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let withNote = tmp.appendingPathComponent("transcript.json")
        try? Data(#"{"model":"m","segments":[],"tone":"formal","toneNote":"Never use exclamation marks"}"#.utf8).write(to: withNote)
        if let copy = TranscriptOutput.shareableCopy(of: withNote) {
            let text = (try? String(contentsOf: copy, encoding: .utf8)) ?? ""
            check("\(copy != withNote && copy.lastPathComponent == "transcript.json" && !text.contains("toneNote") && text.contains("formal"))", "true",
                  "传出去的副本去掉了要求，别的都在")
            TranscriptOutput.removeShareableCopy(copy, original: withNote)
            check("\(FileManager.default.fileExists(atPath: copy.path) || !FileManager.default.fileExists(atPath: withNote.path))", "false", "副本删了、原文件还在")
        } else { check("nil", "copy", "传出去的副本去掉了要求") }
        let plain = tmp.appendingPathComponent("plain.json")
        try? Data(#"{"model":"m","segments":[]}"#.utf8).write(to: plain)
        check("\(TranscriptOutput.shareableCopy(of: plain) == plain)", "true", "没写要求：原文件照传")
        try? FileManager.default.removeItem(at: tmp)
        check(ToneCategory.exclaimed("恭喜你们上线了。"), "恭喜你们上线了！", "热情：句号换成感叹号")
        check(ToneCategory.exclaimed("Is it live?"), "Is it live?", "热情：问号不动")

        // Final period: Formal keeps it (doesn't add one), Very casual always removes it, the others only for a short dictation (when
        // dropFinalPeriod is on)
        let short = ["好的，我马上到。"], long = ["我看了一下这个页面，按钮太小了。我们下午再改。"]
        check(SessionWriter.applyTone(short, paragraphs: [short], tone: .formal, drop: true)[0], "好的，我马上到。", "正式：一小段话也留句号")
        for s in ["帮我看一下 README", "我们周五发布 v2", "我们可以先用", "ขอบคุณครับ", "I'll sign it by Friday"] {
            check(SessionWriter.applyTone([s], paragraphs: [[s]], tone: .formal, drop: true)[0], s, "正式：结尾没标点的不自己补（\(s)）")
        }
        check(SessionWriter.applyTone(["要不要今天发？"], paragraphs: [["要不要今天发？"]], tone: .formal, drop: true)[0], "要不要今天发？", "正式：问号不动")
        check(SessionWriter.applyTone(short, paragraphs: [short], tone: .casual, drop: true)[0], "好的，我马上到", "随意：一小段话去掉句号")
        check(SessionWriter.applyTone(short, paragraphs: [short], tone: .casual, drop: false)[0], "好的，我马上到。", "随意 + 开关关掉：留句号")
        check(SessionWriter.applyTone(long, paragraphs: [long], tone: .casual, drop: true)[0], long[0], "随意：两句话留句号")
        check(SessionWriter.applyTone(long, paragraphs: [long], tone: .veryCasual, drop: true)[0], "我看了一下这个页面，按钮太小了。我们下午再改", "很随意：两句话也去掉结尾句号")
        check(SessionWriter.applyTone(short, paragraphs: [short], tone: nil, drop: true)[0], "好的，我马上到", "没有语气（旧录制）：和以前一样")
        let en = ["Sounds good. See you at 7."]
        check(SessionWriter.applyTone(en, paragraphs: [en], tone: .veryCasual, drop: true)[0], "sounds good. see you at 7", "很随意：英文句首小写、去掉结尾句号")
        check(SessionWriter.applyTone(en, paragraphs: [en], tone: .casual, drop: true)[0], "Sounds good. See you at 7.", "随意：大小写不动")
        print(failed ? "有失败" : "全部通过")
        exit(failed ? 1 : 0)
    }
}
