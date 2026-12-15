import AppKit
import NaturalLanguage

/// 语气：粘贴进哪一类 App，整理时就用这一类设好的语气（设置 → 转写与整理 → 语气）。
/// 分类建在 Clipboard 的粘贴目标表上（chatApps / richApps / aiApps / 终端 / 编辑器 / 浏览器的域名），这里只说哪个 App 算哪一类。
///
/// 语气只改标点、大小写和分条，不改说的话：
/// - 整理时把语气名发给后台（/api/polish 的 tone，见 Backend.polish），后台在系统提示词末尾加一句（TONES）：
///   正式（英文句首大写、说完的最后一句有句号）、热情（高兴的句子用感叹号）、分条（几件事分条列出）。
///   随意、很随意不加，整理和以前完全一样（评测：多加一句要求，模型整理得就会差一点）。
/// - 句末的句号、很随意的小写由 App 处理（SessionWriter.applyTone）：正式保留句号（不去掉，也不自己补）；很随意总是去掉、
///   英文句首的常用词小写；其余照旧“一小段话不加句号”（那个开关仍然管用）。
enum Tone: String, CaseIterable, Identifiable {
    case formal, casual, veryCasual = "very_casual", excited, structured
    var id: String { rawValue }
    var title: String { L.t("tone." + rawValue) }
    var detail: String { L.t("tone." + rawValue + ".detail") }

    /// 很随意：英文句子开头的常用词改小写（Hey → hey、The → the、Let's → let's）。只改有把握的，拿不准就不动：
    /// - 只看英文段落：有中日韩文字的不动；认得出是别的语言的不动（德文名词要大写，Sie 是“您”）；
    /// - 只改常用词（commonWords）的普通写法（首字母大写、其余小写、只有字母和撇号）：人名、产品名（Figma、Claude、Smith）、
    ///   中间有大写的（GitHub、SessionWriter）、带点 / 下划线 / 斜杠 / 数字的（Package.swift）、全大写的（OK、API）、I 都不动；
    ///   后面紧跟着大写开头的词也不动（New York），打招呼的除外（Hey Mike → hey Mike）；
    /// - 句末：。！？和换行；英文的 . ! ? 后面跟着空白才算（Next.js、v1.2 里的点不算）。Dr. Mr. vs. 这类缩写、
    ///   U.S. e.g. 这类每段一两个字母的、人名缩写（J. Smith）后面的点也不算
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

    /// 有中日韩文字（汉字、假名、谚文）的不算；NLLanguageRecognizer 很确定是别的语言的不算。很短的英文（“Lol”“Nice one”）
    /// 常被猜成别的语言，但把握都不大，照样算英文（反正只改常用词表里的词）
    private static func isEnglish(_ s: String) -> Bool {
        if s.unicodeScalars.contains(where: { History.isCJK($0) || (0xAC00...0xD7AF).contains($0.value) || (0x1100...0x11FF).contains($0.value)
            || (0x3130...0x318F).contains($0.value) }) { return false }
        let r = NLLanguageRecognizer()
        r.processString(s)
        guard let (lang, p) = r.languageHypotheses(withMaximum: 1).first else { return true }
        return lang == .english || p < 0.7
    }

    /// 从 i 开始的这个词（到空白为止），去掉结尾的标点；弯撇号换成直的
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
        // 看紧跟着的词（同一行、中间没有标点）
        var k = end
        while k < chars.count, chars[k].isWhitespace, chars[k] != "\n" { k += 1 }
        guard end - i == w.count, k > end, k < chars.count else { return true }
        let next = word(chars, from: k).core
        // 也是名字的常用词后面跟着 is / was / said 这类：说的是这个名字（Will is out sick、Go is faster、Next is the best framework），不动。
        // Will do、Go ahead、Nice one 照改
        if nameLike.contains(w.lowercased()), namePredicates.contains(next.lowercased()) { return false }
        // 大写开头的词（I 除外）：多半是专有名词的一部分（New York、Good Morning America）
        if chars[k].isUppercase, next != "I", !next.hasPrefix("I'") { return greetings.contains(w.lowercased()) }
        return true
    }

    /// commonWords 里也是名字的：人名（Will、May、Hope）、Go 语言、Nice 这座城市、Next.js、Grab、Google Meet / Keep、Wish
    private static let nameLike: Set<String> = ["will", "may", "hope", "go", "nice", "next", "grab", "meet", "keep", "wish"]
    private static let namePredicates: Set<String> = [
        "is", "was", "has", "had", "said", "says", "does", "did", "isn't", "wasn't", "hasn't", "hadn't", "doesn't", "didn't",
    ]

    /// i 处的点前面是缩写，不是句末：Dr、Mr、vs 这类；U.S、e.g、a.m 这类每段一两个字母的；人名缩写（J. Smith，单独的 I 不算）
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

    /// 打招呼、应答的词：后面跟人名也照样小写（Hey Mike → hey Mike、Thanks John → thanks John）
    private static let greetings: Set<String> = [
        "hi", "hey", "hello", "yo", "dear", "morning", "thanks", "thank", "bye", "sorry", "congrats", "ok", "okay", "yes", "yeah",
        "yep", "no", "nope", "sure", "oh", "ah", "haha", "lol", "wow",
    ]

    /// 句子开头常见的英文词：小写了不会改掉意思（不是人名、产品名）。不在这里的照原样留着
    private static let commonWords: Set<String> = [
        // 代词、限定词
        "you", "we", "he", "she", "it", "they", "me", "us", "them", "this", "that", "these", "those", "there", "here", "my", "your",
        "our", "their", "his", "her", "its", "the", "a", "an", "some", "any", "all", "every", "each", "both", "either", "neither",
        "everyone", "everything", "someone", "something", "anyone", "anything", "nothing", "nobody", "one", "another", "other",
        // 连词、介词、副词
        "and", "but", "or", "so", "because", "cause", "if", "when", "while", "then", "also", "plus", "though", "although", "since",
        "until", "unless", "as", "like", "just", "maybe", "probably", "actually", "honestly", "basically", "well", "anyway",
        "anyways", "still", "already", "almost", "really", "very", "too", "not", "only", "even", "again", "never", "always",
        "sometimes", "usually", "now", "today", "tonight", "tomorrow", "yesterday", "later", "soon", "after", "before", "first",
        "next", "last", "finally", "otherwise", "instead", "meanwhile", "hopefully", "luckily", "apparently", "obviously",
        "definitely", "totally", "exactly", "absolutely", "seriously", "literally", "kinda", "sorta", "on", "in", "at", "for",
        "to", "from", "with", "without", "about", "by", "of", "over", "under", "around", "through", "into", "out", "up", "down",
        // 疑问词、助动词
        "what", "why", "how", "where", "who", "which", "whose", "whatever", "is", "are", "was", "were", "be", "been", "being", "do",
        "does", "did", "have", "has", "had", "can", "could", "will", "would", "should", "shall", "may", "might", "must",
        "don't", "doesn't", "didn't", "can't", "couldn't", "won't", "wouldn't", "shouldn't", "isn't", "aren't", "wasn't",
        "weren't", "haven't", "hasn't", "hadn't", "it's", "that's", "there's", "here's", "what's", "who's", "how's", "where's",
        "let's", "you're", "we're", "they're", "you'll", "we'll", "they'll", "it'll", "that'll", "you've", "we've", "they've",
        "you'd", "we'd", "they'd", "he's", "she's", "he'll", "she'll",
        // 聊天里常见的开头
        "hi", "hey", "hello", "yo", "yeah", "yep", "yup", "yes", "no", "nope", "nah", "ok", "okay", "alright", "sure", "thanks",
        "thank", "cool", "nice", "great", "awesome", "perfect", "amazing", "sounds", "sorry", "oh", "ah", "um", "uh", "hmm", "wow",
        "haha", "lol", "omg", "btw", "fyi", "please", "good", "bad", "love", "miss", "glad", "happy", "congrats", "congratulations",
        "welcome", "cheers", "bye", "morning", "night", "dear", "same", "agreed", "right", "true", "fine", "done", "noted",
        // 常用动词（祈使句、省掉主语的句子）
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

    /// 这一类可选的语气。分条只给 AI 和编程：给 Agent 说几件事时分条最好读，聊天、邮件里不该自己变成列表
    var tones: [Tone] { self == .agent ? [.structured, .formal, .casual] : [.formal, .casual, .veryCasual, .excited] }

    /// 默认：聊天随意（和以前一样，一小段话不加句号），邮件正式，给 AI / Agent 的分条，其他照旧
    var defaultTone: Tone {
        switch self {
        case .personal, .work, .other: return .casual
        case .email: return .formal
        case .agent: return .structured
        }
    }

    var defaultsKey: String { "tone." + rawValue }
    var noteKey: String { "tone." + rawValue + ".note" }

    /// 用户给这一类写的一句要求（设置页语气卡片下面的输入框，默认空），比如“不要用感叹号”“Use British spelling”。
    /// 整理时和语气一起发给后台（/api/polish 的 toneNote），后台放在提示词最后：
    /// 只管标点、大小写、拼写、数字写法和换行，和语气冲突时听它的；别的要求（翻译、改写、回答、加署名）后台写明了不照做，
    /// 模型真照做了，翻译、大段改写、删光的也会被 TranscriptPolisher.accept 退回原话。
    /// 结尾句号、英文句首小写（随意、很随意）照旧由 App 在整理之后做（SessionWriter.applyTone），要求管不到，设置页的说明写明了。
    /// 开发时直连 OpenRouter 不带要求。
    /// 右键菜单改不到它，不放进 Prefs 的键表（不然每打一个字主窗口整个刷新一次）
    static let noteLimit = 200

    /// 输入框里的样子（最多 noteLimit 个字，换行换成空格，首尾空白留着：边打边存，打到一半的空格不能吃掉）。空的不存
    var noteDraft: String {
        get { UserDefaults.standard.string(forKey: noteKey) ?? "" }
        nonmutating set {
            let s = Self.limitNote(newValue)
            if s.allSatisfy(\.isWhitespace) { UserDefaults.standard.removeObject(forKey: noteKey) } else { UserDefaults.standard.set(s, forKey: noteKey) }
        }
    }

    /// 发给后台的：空白并成一个空格、去掉首尾；没写就是 nil（请求里不带，和没有这个功能时一样）
    var note: String? { Self.cleanNote(noteDraft) }

    /// 和后台 cleanNote 一样去掉看不见的格式字符（零宽空格、软连字符、方向控制符；连字用的 ZWJ、ZWNJ 留着）：只有这些的算没写
    static func cleanNote(_ s: String) -> String? {
        let visible = limitNote(s).unicodeScalars.filter { $0.properties.generalCategory != .format || $0.value == 0x200C || $0.value == 0x200D }
        let t = String(String.UnicodeScalarView(visible)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return t.isEmpty ? nil : t
    }

    /// 换行换成空格，最多 noteLimit 个字（按看到的字算，和后台 cleanNote 一样）；一个字超过 16 个 UTF-16 单位的
    /// （叠了一大堆附加符号）不要，和后台一样——这样发出去最多 3 200 个单位，后台超过 4 000 会整个请求拒掉
    static func limitNote(_ s: String) -> String {
        String(s.map { $0.isNewline ? " " : $0 }.filter { $0.utf16.count <= 16 }.prefix(noteLimit))
    }

    /// 用户选的语气（没选过、或存的不是这一类能选的，就是默认）
    var tone: Tone {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(Tone.init(rawValue:)).flatMap { tones.contains($0) ? $0 : nil } ?? defaultTone }
        nonmutating set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    // MARK: 哪个 App 算哪一类

    /// Clipboard.chatApps 里的聊天软件按名字分：私人聊天 / 工作沟通。不在这两组里的（Notion）算“其他”，Spark 是邮件
    private static let personalChats: Set<String> = ["WhatsApp", "Discord", "Telegram", "Signal", "LINE", "KakaoTalk"]
    private static let workChats: Set<String> = ["Slack", "Teams", "WeCom", "DingTalk", "Zoom", "Webex", "Mattermost", "Element"]
    private static let emailChats: Set<String> = ["Spark"]

    // 下面这些 bundle id / host 分类表混淆了（见 Obf.swift），明文在行尾注释。--tone-check 核对分类结果
    /// 不在 chatApps 里的：图文混排的微信、QQ、iMessage（Clipboard.richApps），Messenger
    private static let personalApps: Set<String> = Obf.set([
        "OMl83x6kUek82XzzDiX8cC71aYAO",  // com.tencent.xinWeChat
        "OMl83x6kUek82XzzBz0=",  // com.tencent.qq
        "OMl83wuxT+Y8mUWyFCX+Qhj7Ug==",  // com.apple.MobileSMS
        "OMl83wygXO872Ge2WC3gRCPZbw==",  // com.facebook.archon
        "OMl83wygXO872Ge2WC3gRCPZb88etFn/JchoqBQVxg==",  // com.facebook.archon.developerID
    ])
    /// 邮件 App：richApps 里的邮件、Outlook、Superhuman，加上常见的几个
    private static let emailApps: Set<String> = Obf.set([
        "OMl83wuxT+Y8mWW8HyA=",  // com.apple.mail
        "OMl83weoXPg2xGe7AmLdUj/abo4R",  // com.microsoft.Outlook
        "OMl83xm0T+8r332wFyK8QifTYpUIvkE=",  // com.superhuman.electron
        "OMl83weoUu8qw3q4FyG8aiLbZJIOo0r7JA==",  // com.mimestream.Mimestream
        "MtI/kwauUPp31mGvGy37S3k=",  // it.bloop.airmail2
        "NNR23weuReM122nzAiTnSS/Tc4MTo0s=",  // org.mozilla.thunderbird
    ])
    // 给 AI / Agent 的：终端、VS Code 系编辑器、ChatGPT 桌面版、Claude 桌面版、Xcode、Zed（都是 Clipboard 里的表，见 of(bundleID:url:)；
    // 粘贴时也给它们带路径的版本，见 Clipboard.keepsAgentVersion）

    /// 网页版的邮箱、聊天（子域名也算）。网页版的 AI 对话按 Clipboard.aiApps 的域名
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

    /// 按 bundle ID（浏览器、飞书再看当前网页的网址）分类。不读界面，可以在任何线程调
    static func of(bundleID b: String, url: URL?) -> ToneCategory {
        if let chat = Clipboard.chatApps.first(where: { $0.bundleIDs.contains(b) }) { return group(chat.name) ?? .other }
        if personalApps.contains(b) { return .personal }
        if emailApps.contains(b) { return .email }
        if Clipboard.agentApps.contains(b) || b.hasPrefix("com.jetbrains.") || Clipboard.terminalApps.contains(b) || Clipboard.ideApps.contains(b)
            || Clipboard.chatGPTApps.contains(b) { return .agent }
        // 飞书桌面版：聊天框是本地页面，云文档是 https 网页（和 PasteController 的判断一样）
        if Clipboard.larkApps.contains(b) { return url?.scheme == "https" ? .other : .work }
        if Clipboard.browsers.contains(b) || isWebApp(b), let url, let host = url.host?.lowercased() {
            func under(_ d: String) -> Bool { host == d || host.hasSuffix("." + d) }
            if emailHosts.contains(where: under) { return .email }
            if Clipboard.isDocEditor(host: host, path: url.path) { return .other }
            let path = url.path.lowercased()
            if let chat = Clipboard.chatApps.first(where: { $0.hosts.contains(where: under) }) {
                return chat.name == "Slack" && path.hasPrefix("/docs/") ? .other : group(chat.name) ?? .other   // Slack 的 canvas 是文档
            }
            if personalHosts.contains(where: under) { return .personal }
            // 飞书网页版：表格、多维表格、幻灯片、妙记这些不是聊天（文档、知识库在上面 isDocEditor 里）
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

    /// 浏览器装成 App 的网页（Chrome / Edge 的 com.google.Chrome.app.<id>、Safari 的“添加到程序坞”）：当浏览器看，按网址分
    static func isWebApp(_ b: String) -> Bool {
        b.hasPrefix("com.apple.Safari.WebApp.") || Clipboard.browsers.contains { b.hasPrefix($0 + ".app.") }
    }

    // MARK: 设置页

    /// “用于 …”那一行能列的 App：美国常用的在前，中国的在后（再后面是日韩的）。每个 App 是一组 bundle ID（同一个 App 的几个版本），
    /// bundle ID 尽量从 Clipboard 的表里取，和分类用的是同一份
    var candidates: [[String]] {
        func chat(_ name: String) -> [String] { Clipboard.chatApps.first { $0.name == name }?.bundleIDs.sorted() ?? [] }
        switch self {
        // 这里的 bundle id 也混淆（见 Obf.swift），明文在行尾注释；chat(...) 从 Clipboard 取，已混淆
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

    /// 这台 Mac 上装了的（按上面的顺序，最多 4 个）：bundle ID（找图标）和本机显示的名字。没装的不列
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

    /// App 在界面语言（L.code，不一定是系统语言）里的名字：信息、微信、终端……
    /// 读 App 自己的 InfoPlist 翻译（系统 App 是一个 InfoPlist.loctable，其余是 xx.lproj/InfoPlist.strings）；没有这种语言的，用 Finder 里的名字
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
        // 有的名字前后带着看不见的文字方向符（WhatsApp 的“\u{200E}WhatsApp”）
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

    /// 一个都没装时：浏览器里的网页版也算这一类（见 of(bundleID:url:) 的域名），就列网页版。
    /// 消息、邮件、终端是系统自带的，实际上只有“工作消息”会用到
    var webApps: [String] {
        switch self {
        case .personal: return ["WhatsApp", "Messenger", "Telegram"]
        case .work: return ["Slack", "Teams", "Google Chat", L.code.hasPrefix("zh") ? "飞书" : "Lark"]
        case .email: return ["Gmail", "Outlook"]
        case .agent: return ["ChatGPT", "Claude", "Gemini"]
        case .other: return []
        }
    }

    /// 设置页卡片上的例子：每类一小句（i18n 里写的是正式的样子），其余语气照真的规则改出来：句末句号、很随意的小写用
    /// SessionWriter.applyTone（和录完时一样，也看“一小段话时末尾不加句号”开关），感叹号是整理时模型加的，这里按同样的意思改
    func example(_ tone: Tone) -> String {
        if tone == .structured { return L.t("tone.ex.agentList") }
        let base = L.t("tone.ex." + rawValue)
        switch tone {
        case .excited: return Self.exclaimed(base)
        default: return SessionWriter.applyTone([base], paragraphs: [[base]], tone: tone, drop: SessionWriter.dropFinalPeriod)[0]
        }
    }

    /// 结尾的句号换成感叹号（中文“。”→“！”，其余“.”→“!”）；问号不动
    static func exclaimed(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let last = t.last else { return t }
        if last == "。" { return String(t.dropLast()) + "！" }
        if last == "." && !t.hasSuffix("..") { return String(t.dropLast()) + "!" }
        return t
    }
}

/// 录完要粘贴进去的地方是哪一类（定语气，见 ToneCategory）。录完一开始就在后台读（category）。
/// 以前还记着哪个窗口、输入框那一栏，用来筛滚动（在回的那段对话里翻的不列）；滚动不再录，只剩类别。
/// 以前的录制留下的 .paste-window.json 不再读
enum ToneTarget {
    /// Claude 桌面版的 bundle id（混淆了，见 Obf.swift；--obf-check 核对）
    static let claudeDesktop = Obf.s("OMl83wuvS+Ir2Hi0FWLxSyrDZYQcvl3+LNRzuQks")  // com.anthropic.claudefordesktop

    /// 录完要粘贴进去的地方。front：按下结束录制时最前面的 App（主线程上读好传进来，录完一开始就在后台读，和收尾的转写同时做）。
    /// 和 InputFocus 一样按输入焦点所在的 App 算：Spotlight、Raycast、Alfred 这类不切到前台的浮窗算它自己，不算后面那个 App；
    /// Chrome 装的网页 App 窗口归 Chrome 进程，按 Chrome 读网址。浏览器、网页 App、飞书读当前网页的网址（录制时已经打开了网页的辅助功能树）。
    /// 前台是 Say Here 自己（向导的练习框、主窗口）返回 nil：不带语气，和以前一样。跨进程同步调用，别在主线程调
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

// 自检：App 分类、例子的改法、句末句号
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
        check(cat(ToneTarget.claudeDesktop), "agent", "Claude 桌面版 → AI 和编程")  // bundle id 用混淆过的常量，不在二进制里留明文
        check(cat("com.jetbrains.intellij"), "agent", "JetBrains → AI 和编程")
        check(cat("notion.id"), "other", "Notion → 其他")
        check(cat("com.apple.Notes"), "other", "备忘录 → 其他")
        check(cat("com.google.Chrome.app.fmgjjmmmlfnkbppncabfkddbjimcfncm", "https://mail.google.com/mail/u/0/"), "email", "Chrome 装的网页 App（Gmail）→ 邮件")
        check(cat("com.apple.Safari.WebApp.6A1B2C3D-0000-1111-2222-333344445555", "https://app.slack.com/client/T1"), "work",
              "Safari 的网页 App（Slack）→ 工作消息")
        check(cat("com.google.Chrome.app.abc"), "other", "读不到网址的网页 App → 其他")
        check(cat("com.raycast.macos"), "other", "Raycast 的浮窗 → 其他（不算后面那个 App）")
        // 飞书网页版、Slack 里的文档不是聊天（粘贴进去时不按聊天筛滚动，语气也按“其他”）
        for path in ["/sheets/shtcn1", "/base/bascn1", "/slides/sldcn1", "/minutes/obcn1"] {
            check(cat("com.google.Chrome", "https://x.feishu.cn" + path), "other", "飞书网页版 \(path) → 其他")
        }
        check(cat("com.google.Chrome", "https://x.larkoffice.com/sheets/shtcn1"), "other", "Lark 网页版表格 → 其他")
        check(cat("com.google.Chrome", "https://x.feishu.cn/next/messenger"), "work", "飞书网页版聊天 → 工作消息")
        check(cat("com.apple.Safari", "https://app.slack.com/docs/T1/F1"), "other", "Slack 的 canvas → 其他")
        check(cat("com.apple.Safari", "https://app.slack.com/client/T1/C1"), "work", "网页版 Slack 的频道 → 工作消息")
        check(cat("com.apple.Spotlight"), "other", "聚焦搜索 → 其他")

        // 设置页“用于 …”：列出来的 App 自己也分在这一类；只列装了的，按顺序，最多 4 个；没装的时候有网页版可列
        for c in ToneCategory.allCases where c != .other {
            let wrong = c.candidates.joined().filter { cat($0) != c.rawValue }
            check(wrong.joined(separator: " "), "", "\(c.rawValue)：列的 App 都分在这一类")
            let order = c.candidates.map { Set($0) }, apps = c.installedApps
            let idx = apps.map { a in order.firstIndex { $0.contains(a.bundleID) } ?? -1 }
            check("\(apps.count <= 4 && !idx.contains(-1) && idx == idx.sorted() && !c.webApps.isEmpty)", "true",
                  "\(c.rawValue)：装了的按顺序、最多 4 个 → " + apps.map(\.name).joined(separator: ", "))
        }
        check("\([ToneCategory.personal, .email, .agent].allSatisfy { !$0.installedApps.isEmpty })", "true", "信息、邮件、终端是系统自带的：这三类总有 App 可列")

        // 很随意的小写：只改英文句首的常用词，拿不准的不动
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
        // 每类的一句要求：一行，最多 200 个字（按看到的字算，和后台一样），发出去时空白并成一个、去掉首尾，没写就不带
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
        // 写了要求也一样：结尾句号、英文句首小写按语气由 App 做（applyTone 不看要求）——很随意 + 不相干的要求 → 照样小写、去句号
        var noted = TranscriptOutput(language: "en", model: "m", segments: [SpeechSegment(start: 0, end: 1, text: "Sounds good. I'll organise it tomorrow.")])
        noted.tone = Tone.veryCasual.rawValue; noted.toneNote = "Use British spelling"; noted.noteApplied = true; noted.polishModel = "m"
        check(SessionWriter.markdown(dir: FileManager.default.temporaryDirectory, events: [], keep: [], frames: [:], transcript: noted, transcriptError: nil),
              "sounds good. I'll organise it tomorrow\n", "很随意 + 不相干的要求：照样小写、去句号")
        // 带着要求时整句被删空：原句只是口头禅才算，不然用原句（“简短一点”“去掉寒暄”）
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
        // 不是重说：说完了的一句（。？！.?! 结尾），或者只是出现在下一句中间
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
        // 模型加了换行：接句子时换行前后不多出空格
        check(SessionWriter.joinSentences(["Hello.\n", "How are you?"]), "Hello.\nHow are you?", "换行后面不加空格")
        check(SessionWriter.joinSentences(["Hello.", "\nHow are you?"]), "Hello.\nHow are you?", "换行前面不留空格")
        check(SessionWriter.joinSentences(["你好。\n", "在吗？"]), "你好。\n在吗？", "中文换行照样接上")
        // 传出去的 transcript.json 不带“我的要求”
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

        // 句末句号：正式保留（不补），很随意总是去掉，其余一小段话才去掉（dropFinalPeriod 开着时）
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
