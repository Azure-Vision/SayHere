import NaturalLanguage
import Foundation
import WhisperKit

struct SpeechSegment: Codable {
    var start: Double
    var end: Double
    var text: String
    var raw: String? = nil      // 整理前的原始识别结果（经过整理、拼音兜底时才有）
    var unsure: [Int]? = nil    // 识别器没把握的字在 text 里的位置（第几个字；Soniox 置信度低于 PinyinBackstop.unsureBelow 的 token；拼音兜底只换含这些字的地方）
}

extension SpeechSegment {
    /// unsure 读不出来（旧版本写的格式不一样）就当没有，整段转写照样读得出来
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        text = try c.decode(String.self, forKey: .text)
        raw = try c.decodeIfPresent(String.self, forKey: .raw)
        unsure = (try? c.decodeIfPresent([Int].self, forKey: .unsure)) ?? nil
    }
}

struct TranscriptOutput: Codable {
    var language: String?
    var model: String
    var prompt: String?
    var segments: [SpeechSegment]
    /// 能量检测得到的“有人在说话”的区间（秒），用于判断悬停是否发生在说话期间
    var speech: [[Double]]? = nil
    /// 整理文字用的模型（没整理时为 nil）；整理失败的原因
    var polishModel: String? = nil
    var polishError: String? = nil
    /// 粘贴目标那一类的语气（Tone.rawValue）：整理时用的，句末句号、很随意的小写也按它（SessionWriter.applyTone）。旧录制没有
    var tone: String? = nil
    /// 那一类用户写的一句要求（ToneCategory.note），和 tone 一起发给后台；重新转写时沿用。没写就没有。
    /// 是用户自己写的话：传出去的副本（“帮助改进”、反馈附件）不带它，见 shareableCopy
    var toneNote: String? = nil
    /// 后台说要求用上了（Backend.polish 的 noteApplied）。老后台、开发时直连 OpenRouter、整理失败时没有
    var noteApplied: Bool? = nil
    /// 转写没成功的原因（要登录、要更新、本机模型没下好、超时……）：有它就不算“什么都没录到”，记录要留着、可以重新转写
    var transcribeError: String? = nil
    /// 整理时后台按意思建议的分段：从 segments 的第几句（0 开始）另起一段（TranscriptPolisher.paragraphBreaks）。
    /// 和停顿、其次 / 另外 … 的规则一起用（并集，见 SessionWriter.speechParagraphs）。没整理、老后台、没建议时没有
    var paragraphBreaks: [Int]? = nil
}

/// Whisper 模型的加载与卸载：开始录制时就在后台加载（约 5 秒，和录制同时进行），
/// 停止后直接可用；转写完立即卸载，平时不占内存。
actor WhisperHost {
    static let shared = WhisperHost()
    private var kit: WhisperKit?
    private var loading: Task<WhisperKit, Error>?

    var isReady: Bool { kit != nil }

    /// 拿到已加载的模型；还没加载就现在加载（正在加载则等它完成）
    func get() async throws -> WhisperKit {
        if let kit { return kit }
        if let loading { return try await loading.value }
        // 加载完在任务里就记下来：等着它的 release() 一醒来就能看到并卸载（不然可能漏卸，1GB 多一直占着）
        let task = Task { () throws -> WhisperKit in
            let k = try await WhisperKit(Transcriber.config())
            await self.loaded(k)
            return k
        }
        loading = task
        defer { loading = nil }
        return try await task.value
    }

    private func loaded(_ k: WhisperKit) { kit = k }

    /// 开始录制时调用：后台预加载，不等待
    func preload() {
        wanted = true
        // 模型还没下载（或正在下）：由 LocalModel 在后台下载（和录制同时进行，有进度），不在这里另起一份。
        // 要用本机转写时才下：选了本机，或者是 Free；没登录、版本太旧时不下 0.6 GB
        guard Transcriber.modelDownloaded else {
            if CloudTranscriber.mode != "cloud" || CloudGate.block == .plan {
                DispatchQueue.main.async { MainActor.assumeIsolated { LocalModel.shared.download() } }
            }
            return
        }
        Task { _ = try? await self.get() }
    }
    private var wanted = false   // 有录制在等着用：启动时的预热加载完不要卸载

    /// 新装 / 更新 / 换了位置的 App 第一次加载模型时，系统要为神经网络引擎重新编译（约 1~2 分钟，之后有缓存）。
    /// 启动时在后台先做掉（模型已下载的话），用户第一次录完就不用干等。每个版本只做一次
    func prewarmIfNeeded() async {
        let tag = "\(Bundle.main.bundlePath)|\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "")|\(Transcriber.modelName)"
        guard Transcriber.modelDownloaded, UserDefaults.standard.string(forKey: "prewarmedModel") != tag, kit == nil, loading == nil else { return }
        guard (try? await get()) != nil else { return }
        UserDefaults.standard.set(tag, forKey: "prewarmedModel")
        if !wanted { await release() }
    }

    /// 转写完调用：卸载模型，释放内存
    func release() async {
        wanted = false
        if let loading { _ = try? await loading.value }   // 还在加载就等加载完再卸
        guard let k = kit else { return }
        kit = nil
        await k.unloadModels()
    }
}

/// 本地 Whisper 转写（WhisperKit，跑在 Neural Engine 上）。
/// 流程：用有声部分识别语言 → VAD 分块转写（放宽“首字置信度 / 无语音”两条放弃规则）→ 过滤幻觉。
/// 平时是边录边转（LocalStreamTranscriber 在说话的停顿处切段、录制时就转好）；这里的整段转写是它出问题时的兜底。
enum Transcriber {
    static var modelName: String {
        UserDefaults.standard.string(forKey: "whisperModel") ?? "openai_whisper-large-v3-v20240930_turbo_632MB"
    }

    /// Whisper 在静音/噪声上常见的“幻觉”句子：包含这些较长的固定说法就丢掉（不放“订阅”这类常用词，以免误删真话）
    static let hallucinations: [String] = [
        "thank you for watching", "thanks for watching", "please subscribe", "subtitles by",
        "字幕由", "请不吝点赞", "感谢观看", "謝謝觀看", "ご視聴ありがとう", "amara.org",
    ]
    /// 单独成句时当作语气词丢掉的单字
    static let oneCharFillers: Set<String> = ["嗯", "啊", "呃", "哦", "噢", "唔", "额", "诶", "欸", "哎", "あ", "え", "う", "ん"]
    /// 以这些开头的也是幻觉，如 “字幕:Skyo”
    static let hallucinationPrefixes = ["字幕:", "字幕：", "字幕by"]

    static func config() -> WhisperKitConfig {
        WhisperKitConfig(model: modelName, downloadBase: Storage.modelsRoot, verbose: false, logLevel: .error,
                         prewarm: false, load: true, download: true)
    }

    /// 整句就是这些话时视为幻觉（Whisper 常在句尾静音处补一句）
    static let hallucinationExact: Set<String> = ["谢谢大家", "谢谢", "谢谢观看", "感谢收看", "thankyou", "thanks", "bye", "you"]

    static var debug: Bool { ProcessInfo.processInfo.environment["SAYHERE_DEBUG"] != nil }

    /// 模型文件已经下载齐了，而且没有正在下载（见 LocalModel：下载时文件夹早就建好了，权重还在路上，
    /// 这时当成已下载去加载，会和下载同时写同一批文件）
    static var modelDownloaded: Bool { modelFilesPresent && !LocalModel.inFlight }

    /// 三个模型的权重和结构文件都在（每个文件下完才挪到位，所以在就是完整的；只看文件夹的话，下载一开始就“齐”了）
    static var modelFilesPresent: Bool {
        let dir = Storage.modelsRoot.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(modelName)")
        return ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy { m in
            ["coremldata.bin", "weights/weight.bin"].allSatisfy {
                FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(m).mlmodelc/\($0)").path)
            }
        }
    }

    static func transcribe(audioURL: URL, keywords: [String], progress: @escaping (String) -> Void) async throws -> TranscriptOutput {
        try FileManager.default.createDirectory(at: Storage.modelsRoot, withIntermediateDirectories: true)
        try await LocalModel.ensure(progress: progress)   // 没下载就先下载（显示百分比）
        if await !WhisperHost.shared.isReady { progress(loadingMessage()) }
        let T0 = Date(); func lap(_ m: String) { if debug { print(String(format: "[time] %.2fs %@", Date().timeIntervalSince(T0), m)) } }
        let samples = try await AudioLoader.loadSamples(from: audioURL); lap("decode audio")
        guard samples.count > Int(AudioLoader.sampleRate) / 2 else {
            return TranscriptOutput(language: nil, model: "local", prompt: nil, segments: [])
        }
        let whisper = try await WhisperHost.shared.get(); lap("load model")   // 用完由调用方 release()

        progress(L.t("progress.detectLanguage"))
        let vad = VoiceActivity(samples: samples)
        // 音量偏小时先放大（只影响送进 Whisper 的音频；有声区间仍按原始音量判断）
        let gain = vad.suggestedGain()
        let input = VoiceActivity.normalize(samples, gain: gain)
        if debug { print("[debug] gain=\(gain)") }
        let speech = vad.voicedSamples(input, maxSeconds: 30)
        guard speech.count > Int(AudioLoader.sampleRate) / 2 else {
            return TranscriptOutput(language: nil, model: "local", prompt: nil, segments: [])   // 全程没说话
        }
        let (lang, detected) = await chooseLanguage(whisper, voiced: speech); lap("detect language")

        // 提示词：只放关键词，控制长度（Whisper 提示上限约 224 token）。
        // 实测在 WhisperKit 上提示词会让分段变粗、偶尔整段输出为空，所以默认关闭：
        //   defaults write here.say.mac usePromptHints -bool true  开启
        let prompt = UserDefaults.standard.bool(forKey: "usePromptHints") ? buildPrompt(keywords) : ""

        progress(L.t("progress.transcribe"))
        let r = try await decode(whisper, input: input, vad: vad, lang: lang, prompt: prompt); lap("transcribe")
        return TranscriptOutput(language: lang ?? detected ?? r.language, model: "local", prompt: r.usedPrompt ? prompt : nil,
                                segments: r.segments, speech: vad.intervals().map { $0.map { ($0 * 100).rounded() / 100 } })
    }

    /// 模型还没加载好时，告诉用户在等什么（首次使用要下载模型；新版本第一次加载要编译，较慢）
    static func loadingMessage() -> String {
        let firstLoad = UserDefaults.standard.string(forKey: "prewarmedModel")?.hasPrefix(Bundle.main.bundlePath + "|") != true
        return !modelDownloaded ? L.t("progress.downloadModel") : firstLoad ? L.t("progress.firstLoadModel") : L.t("progress.loadModel")
    }

    /// 定语言：用户只选了一种就用它；否则用有声部分识别——不在用户选的几种里，就在选的里面挑最可能的；
    /// 置信度够高才固定，不够就交给 Whisper 逐段判断（中英混说等）。返回（固定的语言, 识别出的语言）
    static func chooseLanguage(_ whisper: WhisperKit, voiced: [Float]) async -> (String?, String?) {
        let chosen = spokenLanguages
        if chosen.count == 1 { return (chosen[0], chosen[0]) }
        guard let d = try? await whisper.detectLangauge(audioArray: voiced) else { return (nil, nil) }
        var lang: String? = nil
        if !chosen.isEmpty, !chosen.contains(d.language) {
            lang = chosen.max { (d.langProbs[$0] ?? -.infinity) < (d.langProbs[$1] ?? -.infinity) }
        } else if let p = d.langProbs[d.language], exp(Double(p)) >= minLanguageConfidence {
            lang = d.language
        }
        if debug {
            let top = d.langProbs.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key)=\(String(format: "%.2f", exp(Double($0.value))))" }
            print("[debug] language:", d.language, top, "forced:", lang ?? "no")
        }
        return (lang, d.language)
    }

    /// 解码一段音频并过滤幻觉（整段转写和边录边转共用）。
    /// input：送进 Whisper 的采样（已放大）；vad：按原始音量算的有声区间；offset：这段音频在录制时间轴上的起点（秒）
    static func decode(_ whisper: WhisperKit, input: [Float], vad: VoiceActivity, lang: String?, prompt: String = "",
                       offset: Double = 0) async throws -> (segments: [SpeechSegment], language: String?, usedPrompt: Bool) {
        let duration = Double(input.count) / AudioLoader.sampleRate
        var promptTokens: [Int]? = nil
        if let tok = whisper.tokenizer, !prompt.isEmpty {
            let ids = tok.encode(text: " " + prompt).filter { $0 < tok.specialTokens.specialTokenBegin }
            promptTokens = Array(ids.prefix(150))
        }
        var options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: lang,
            temperature: 0,
            usePrefillPrompt: true,
            detectLanguage: lang == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            promptTokens: promptTokens,
            compressionRatioThreshold: 2.4,
            logProbThreshold: -1.0,
            // 声音小、离麦克风远时，WhisperKit 会因为“第一个字置信度太低”或“判定为无语音”直接放弃整段，
            // 而且带随机性、只丢其中几句。所以这两条都关掉，只转一遍；
            // 静音处的幻觉由下面的有声比例 / 置信度 / 黑名单过滤兜底。
            firstTokenLogProbThreshold: nil,
            noSpeechThreshold: nil,
            chunkingStrategy: .vad
        )
        var results: [TranscriptionResult] = try await whisper.transcribe(audioArray: input, decodeOptions: options)
        var usedPrompt = promptTokens != nil
        if usedPrompt, results.allSatisfy({ clean($0.text).isEmpty }) {
            if debug { print("[debug] 带提示词的结果为空，改为无提示词重试") }
            options.promptTokens = nil
            usedPrompt = false
            results = try await whisper.transcribe(audioArray: input, decodeOptions: options)
        }

        var segments: [SpeechSegment] = []
        for r in results {
            let japanese = (lang ?? r.language) == "ja"
            for s in r.segments {
                if debug { print("[debug] seg", offset + Double(s.start), offset + Double(s.end), "logprob=\(s.avgLogprob)", s.text) }
                if s.avgLogprob < -1.2 { continue }
                let text = clean(s.text)
                let start = Double(s.start), end = min(Double(s.end), duration)
                if start >= duration - 0.1 { continue }
                // 去掉标点后只剩 0~1 个字：多半是静音处的幻觉。但“好”“对”“行”这类一个字的回答是真话——
                // 语气词不留；其他的，吸附到实际有声的范围后大部分是人声才留
                let letters = text.unicodeScalars.filter({ CharacterSet.letters.union(.decimalDigits).contains($0) })
                if letters.isEmpty { continue }
                if letters.count == 1 {
                    let (vs, ve) = vad.snap(start: start, end: end)
                    if Self.oneCharFillers.contains(String(letters)) || ve - vs < 0.25 || vad.voicedFraction(start: vs, end: ve) < 0.5 { continue }
                }
                // 片段对应的音频几乎全是静音 → 幻觉
                if vad.voicedFraction(start: start, end: end) < 0.15 { continue }
                let lower = text.lowercased()
                if hallucinations.contains(where: { lower.contains($0) }) { continue }
                if hallucinationPrefixes.contains(where: { lower.hasPrefix($0) }) { continue }
                let bare = String(lower.unicodeScalars.filter { CharacterSet.letters.contains($0) })
                if hallucinationExact.contains(bare.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? bare) { continue }
                // 提示词被“复读”出来的片段
                if usedPrompt, prompt.contains(text), text.count > 6 { continue }
                let (ss, se) = vad.snap(start: start, end: end)
                // 繁转简只用于中文：日文（含假名）的汉字不能转
                let hasKana = text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
                segments.append(SpeechSegment(start: offset + ss, end: offset + se, text: japanese || hasKana ? text : toSimplifiedIfNeeded(text)))
            }
        }
        segments.sort { $0.start < $1.start }
        return (segments, results.first?.language, usedPrompt)
    }

    /// 用户说话用的语言（Whisper 语言代码，可以多选）。空 = 自动识别。
    /// 选了一种：直接按这种语言转写；选了几种：只在这几种里识别（不会被认成别的语言）
    static var spokenLanguages: [String] {
        get { UserDefaults.standard.stringArray(forKey: "spokenLanguages") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "spokenLanguages") }
    }

    /// Whisper 支持的语言（代码），菜单里显示为“界面语言里的名字（本地名字）”，按界面语言里的名字排序
    static let whisperLanguages = [
        "en", "zh", "de", "es", "ru", "ko", "fr", "ja", "pt", "tr", "pl", "ca", "nl", "ar", "sv", "it", "id", "hi", "fi", "vi",
        "he", "uk", "el", "ms", "cs", "ro", "da", "hu", "ta", "no", "th", "ur", "hr", "bg", "lt", "la", "mi", "ml", "cy", "sk",
        "te", "fa", "lv", "bn", "sr", "az", "sl", "kn", "et", "mk", "br", "eu", "is", "hy", "ne", "mn", "bs", "kk", "sq", "sw",
        "gl", "mr", "pa", "si", "km", "sn", "yo", "so", "af", "oc", "ka", "be", "tg", "sd", "gu", "am", "yi", "lo", "uz", "fo",
        "ht", "ps", "tk", "nn", "mt", "sa", "lb", "my", "bo", "tl", "mg", "as", "tt", "haw", "ln", "ha", "ba", "jw", "su", "yue",
    ]

    static func languageChoices() -> [(code: String, name: String)] {
        let ui = Locale(identifier: L.code)
        return whisperLanguages.map { code -> (String, String) in
            let id = code == "jw" ? "jv" : code
            let local = ui.localizedString(forLanguageCode: id) ?? code
            let native = Locale(identifier: id).localizedString(forLanguageCode: id) ?? local
            return (code, local == native ? local : "\(local) (\(native))")
        }
        .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    /// 语言识别置信度阈值（0~1）
    static var minLanguageConfidence: Double { UserDefaults.standard.object(forKey: "minLanguageConfidence") as? Double ?? 0.7 }

    /// Whisper 不固定语言时中文常输出繁体；默认转成简体（defaults write here.say.mac chineseScript traditional 可关闭）
    static func toSimplifiedIfNeeded(_ s: String) -> String {
        // 界面是繁体中文、或者设置了 chineseScript=traditional：保留繁体
        guard UserDefaults.standard.string(forKey: "chineseScript") != "traditional", L.code != "zh-Hant" else { return s }
        guard s.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) else { return s }
        return simplified(s)
    }

    /// 繁转简（系统的 Hant-Hans），但“著”要分情况：系统把一部分“著”转成“着”（Soniox 给的“效果显著”会变成“效果显着”），
    /// 又有一部分不转（寫著名字 原样留着，简繁混写）。
    /// - 句子里除了“著”没有别的繁体字（Soniox 的简体输出、本机 Whisper 的短句）：组成 zhuWords 里的词的“著”留着，不看前面的动词
    ///   （故宫长城等著名景点、拥有著作权、向著名作家学习）；其余的转成“着”（睡著了、看著他、著急、重新著手、著陆）。
    ///   已知的取舍：只有“著”是繁体的 我拿著名片 / 她穿著名牌 / 我看著作业 留着“著”。
    /// - 繁体句子：“著”和旁边的字组成 zhuWords 里的词（著名、著作、名著、合著、著有、顯著…）就留着；
    ///   但“著”在词头、前一个字是明显的动作动词（寫著名字、拿著名片、穿著名牌、看著作業）时是助词；
    ///   “著”在词尾、词前面是 zhuNotAfter 里的字（配合|著、莫名|著急、重新|著手）时也是助词；
    ///   署名（魯迅著）留着；其余的“著”（著手、著陸、著急、睡著了）都是助词，转成“着”
    static let zhuWords = ["著名", "著作", "著有", "著称", "著稱", "著述", "著录", "著錄", "著者", "著书", "著書",
                           "名著", "合著", "所著", "显著", "顯著", "卓著", "昭著", "土著", "原著", "巨著", "专著", "專著", "编著", "編著",
                           "论著", "論著", "遗著", "遺著", "拙著", "译著", "譯著", "撰著", "新著"]
    /// 明显的动作动词：繁体句子里“著”紧跟在它们后面时是助词（寫著名字、拿著名片、穿著名牌、看著作業）。
    /// 有、等、向、對、為、跟 这类后面常接“著名”“著作”（擁有著作權、等著名景點），不算
    static let particleVerbs = Set("寫写拿穿戴握抱盯看叫帶带笑坐站睡合")
    /// 词尾是“著”的词，前面是这些字时是跨词的（配合|著、莫名|著急、重新|著手、结合|著）
    static let zhuNotAfter: [String: Set<Character>] = ["名著": ["莫"], "合著": ["配", "结", "結", "组", "組", "融", "缝", "縫", "混", "整", "符"],
                                                        "新著": ["重", "更"]]
    static func simplified(_ s: String) -> String {
        let hans = StringTransform("Hant-Hans")
        guard s.contains("著") else { return s.applyingTransform(hans, reverse: false) ?? s }
        // 除了“著”没有别的繁体字：多半是简体，成词的“著”留着、不看前面的动词（简体的助词写“着”，有、等、向 后面的 著名 是有意的）
        let rest = s.replacingOccurrences(of: "著", with: "")
        let traditional = (rest.applyingTransform(hans, reverse: false) ?? rest) != rest
        let mark: Character = "\u{F8FF}"
        var chars = Array(s)
        for i in chars.indices where chars[i] == "著" && keepsZhu(chars, i, verbException: traditional) { chars[i] = mark }
        var t = keepBylineZhu(String(chars), mark: String(mark), traditional: traditional)
        t = (t.applyingTransform(hans, reverse: false) ?? t).replacingOccurrences(of: "著", with: "着")
        return t.replacingOccurrences(of: String(mark), with: "著")
    }

    /// 第 i 个字“著”是不是词里的（不是助词）
    /// verbException：繁体句子里，前一个字是明显的动作动词时“著”是助词（寫著名字）；简体句子不看
    static func keepsZhu(_ c: [Character], _ i: Int, verbException: Bool) -> Bool {
        let prev = i > 0 ? c[i - 1] : nil, next = i + 1 < c.count ? c[i + 1] : nil
        // 著在词头：著名、著作、著有…
        if let next, zhuWords.contains(String(["著", next])), !(verbException && (prev.map(particleVerbs.contains) ?? false)) { return true }
        // 著在词尾：名著、合著、显著…，词前面是 zhuNotAfter 里的字时是跨词的
        if let prev, zhuWords.contains(String([prev, "著"])) {
            let before = i > 1 ? c[i - 2] : nil
            if let bad = zhuNotAfter[String([prev, "著"])], let before, bad.contains(before) { return false }
            return true
        }
        return false
    }

    private static func keepBylineZhu(_ s: String, mark: String, traditional: Bool) -> String {
        var chars = Array(s)
        var tagger: NLTagger?
        for i in chars.indices where chars[i] == "著" {
            let next = i + 1 < chars.count ? chars[i + 1] : nil
            guard next == nil || next!.isWhitespace || next!.isPunctuation else { continue }
            let prev = i > 0 ? chars[i - 1] : nil
            var byline = prev == nil || prev!.isWhitespace || prev == "）" || prev == ")" || prev == "》"
            if !byline, i >= 2 {
                // 前面两三个字是不是人名（系统的命名实体识别；繁体先转成简体再认，繁体的人名它认不出来，魯迅 → 鲁迅）
                if tagger == nil { tagger = NLTagger(tagSchemes: [.nameType]) }
                let raw = String(chars[max(0, i - 3)..<i])
                let before = traditional ? (raw.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? raw) : raw
                tagger!.string = before
                tagger!.setLanguage(.simplifiedChinese, range: before.startIndex..<before.endIndex)
                let (tag, _) = tagger!.tag(at: before.index(before: before.endIndex), unit: .word, scheme: .nameType)
                byline = tag == .personalName
            }
            if byline { chars[i] = Character(mark) }
        }
        return String(chars)
    }

    static func buildPrompt(_ keywords: [String]) -> String {
        var seen = Set<String>()
        var out: [String] = []
        var length = 0
        for k in keywords {
            let w = k.trimmingCharacters(in: .whitespacesAndNewlines)
            guard w.count >= 2, w.count <= 40, !seen.contains(w.lowercased()) else { continue }
            seen.insert(w.lowercased())
            if length + w.count > 300 { break }
            out.append(w)
            length += w.count + 2
        }
        return out.joined(separator: ", ")
    }

    static func clean(_ s: String) -> String {
        // 去掉残留的 <|...|> 特殊标记
        let noTags = s.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
        return noTags.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension TranscriptOutput {
    /// 要传出去的 transcript.json（“帮助改进”、反馈附件）：去掉用户自己写的“我的要求”（toneNote），写进临时文件夹里的同名文件，
    /// 传完由调用方删掉（removeShareableCopy）。没有 toneNote 的直接用原文件；读不懂的返回 nil（不传，免得把要求带出去）
    static func shareableCopy(of url: URL) -> URL? {
        guard let data = try? Data(contentsOf: url), var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        guard obj["toneNote"] != nil else { return url }
        obj["toneNote"] = nil
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sayhere-share-" + UUID().uuidString)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        let copy = dir.appendingPathComponent(url.lastPathComponent)
        guard (try? out.write(to: copy)) != nil else { return nil }
        return copy
    }

    /// shareableCopy 给的是临时副本时删掉（原文件不动）
    static func removeShareableCopy(_ copy: URL, original: URL) {
        guard copy != original else { return }
        try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
    }

    /// 上次没删掉的临时副本（传到一半退出了）：启动时清掉——转写的副本（sayhere-share-）和“帮助改进”抽出来的录音、
    /// 去掉了没列出来的操作的 events.jsonl（sayhere-contrib-：录音是用户的声音，不能留在临时目录里）。
    /// 只清 1 小时以前的：开发版和装好的 App 共用临时目录，另一个正在跑的可能正在传刚写的副本
    static func removeLeftoverShareableCopies() {
        let fm = FileManager.default, tmp = fm.temporaryDirectory, cutoff = Date().addingTimeInterval(-3600)
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix("sayhere-share-") || name.hasPrefix("sayhere-contrib-") {
            let url = tmp.appendingPathComponent(name)
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
