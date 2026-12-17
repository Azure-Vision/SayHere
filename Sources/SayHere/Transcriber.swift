import NaturalLanguage
import Foundation
import WhisperKit

struct SpeechSegment: Codable {
    var start: Double
    var end: Double
    var text: String
    var raw: String? = nil      // raw recognition result before cleanup (only present after cleanup or the pinyin backstop)
    var unsure: [Int]? = nil    // positions in text of characters the recognizer is unsure of (character index; Soniox tokens with confidence below PinyinBackstop.unsureBelow; the pinyin backstop only changes spots containing them)
}

extension SpeechSegment {
    /// If unsure can't be read (older versions wrote a different format), treat it as absent; the rest of the transcript still reads fine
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
    /// Ranges (s) where energy detection found "someone speaking", used to tell whether a hover happened during speech
    var speech: [[Double]]? = nil
    /// The model used for cleanup (nil when not cleaned up); the reason cleanup failed
    var polishModel: String? = nil
    var polishError: String? = nil
    /// The tone (Tone.rawValue) of the paste target's category: used for cleanup, and the final period and very casual lowercase follow it too (SessionWriter.applyTone). Absent in old recordings
    var tone: String? = nil
    /// The one-line instruction the user wrote for that category (ToneCategory.note), sent to the backend along with tone; reused when re-transcribing. Absent if none was written.
    /// It's the user's own words: copies that leave the Mac ("Help improve", feedback attachments) don't include it, see shareableCopy
    var toneNote: String? = nil
    /// The backend said the instruction was applied (noteApplied from Backend.polish). Absent with old backends, direct OpenRouter calls in development, and failed cleanups
    var noteApplied: Bool? = nil
    /// Why transcription didn't succeed (sign-in needed, update needed, on-device model not downloaded, timeout…): with this set it doesn't count as "captured nothing", and the record stays so it can be re-transcribed
    var transcribeError: String? = nil
    /// Paragraph breaks the backend suggested from meaning during cleanup: start a new paragraph at these sentences of segments (0-based) (TranscriptPolisher.paragraphBreaks).
    /// Used together with the pause and 其次 / 另外 (secondly / also) … rules (as a union, see SessionWriter.speechParagraphs). Absent when not cleaned up, with old backends, or with no suggestion
    var paragraphBreaks: [Int]? = nil
}

/// Loading and unloading the Whisper model: loads in the background when recording starts (~5 s, in parallel with recording),
/// so it's ready right after stop; unloaded as soon as transcription is done, so it takes no memory the rest of the time.
actor WhisperHost {
    static let shared = WhisperHost()
    private var kit: WhisperKit?
    private var loading: Task<WhisperKit, Error>?

    var isReady: Bool { kit != nil }

    /// Get the loaded model; load it now if it isn't loaded (wait if it's loading)
    func get() async throws -> WhisperKit {
        if let kit { return kit }
        if let loading { return try await loading.value }
        // Record it inside the task as soon as loading finishes: a release() waiting on it sees it right when it wakes and unloads it (otherwise it might be missed, keeping 1GB+ in memory)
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

    /// Called when recording starts: preload in the background without waiting
    func preload() {
        wanted = true
        // Model not downloaded yet (or downloading): LocalModel downloads it in the background (in parallel with recording, with progress); don't start another copy here.
        // Downloaded only when on-device transcription will be used: on-device selected, or Free; not the 0.6 GB when signed out or the version is too old
        guard Transcriber.modelDownloaded else {
            if CloudTranscriber.mode != "cloud" || CloudGate.block == .plan {
                DispatchQueue.main.async { MainActor.assumeIsolated { LocalModel.shared.download() } }
            }
            return
        }
        Task { _ = try? await self.get() }
    }
    private var wanted = false   // a recording is waiting to use it: don't unload after the warm-up load at launch

    /// The first time a newly installed / updated / moved app loads the model, the system recompiles it for the Neural Engine (~1–2 minutes, cached afterwards).
    /// Done in the background at launch (if the model is downloaded), so the user doesn't sit waiting after their first recording. Once per version
    func prewarmIfNeeded() async {
        let tag = "\(Bundle.main.bundlePath)|\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "")|\(Transcriber.modelName)"
        guard Transcriber.modelDownloaded, UserDefaults.standard.string(forKey: "prewarmedModel") != tag, kit == nil, loading == nil else { return }
        guard (try? await get()) != nil else { return }
        UserDefaults.standard.set(tag, forKey: "prewarmedModel")
        if !wanted { await release() }
    }

    /// Called after transcription: unload the model to free memory
    func release() async {
        wanted = false
        if let loading { _ = try? await loading.value }   // if it's still loading, wait for it to finish before unloading
        guard let k = kit else { return }
        kit = nil
        await k.unloadModels()
    }
}

/// Local Whisper transcription (WhisperKit, runs on the Neural Engine).
/// Flow: detect the language from the voiced parts → VAD-chunked transcription (relaxing the two give-up rules, "first-token confidence" and "no speech") → filter hallucinations.
/// Normally it transcribes while recording (LocalStreamTranscriber cuts segments at pauses in speech and transcribes them during recording); this whole-recording transcription is the fallback when that has a problem.
enum Transcriber {
    static var modelName: String {
        UserDefaults.standard.string(forKey: "whisperModel") ?? "openai_whisper-large-v3-v20240930_turbo_632MB"
    }

    /// Sentences Whisper commonly "hallucinates" on silence / noise: drop anything containing these longer fixed phrases (common words like "订阅" (subscribe) aren't listed, so real speech isn't deleted)
    static let hallucinations: [String] = [
        "thank you for watching", "thanks for watching", "please subscribe", "subtitles by",
        "字幕由", "请不吝点赞", "感谢观看", "謝謝觀看", "ご視聴ありがとう", "amara.org",
    ]
    /// Single characters dropped as fillers when they form a sentence on their own
    static let oneCharFillers: Set<String> = ["嗯", "啊", "呃", "哦", "噢", "唔", "额", "诶", "欸", "哎", "あ", "え", "う", "ん"]
    /// Text starting with these is a hallucination too, e.g. "字幕:Skyo"
    static let hallucinationPrefixes = ["字幕:", "字幕：", "字幕by"]

    static func config() -> WhisperKitConfig {
        WhisperKitConfig(model: modelName, downloadBase: Storage.modelsRoot, verbose: false, logLevel: .error,
                         prewarm: false, load: true, download: true)
    }

    /// A sentence consisting of exactly one of these counts as a hallucination (Whisper often adds one in trailing silence)
    static let hallucinationExact: Set<String> = ["谢谢大家", "谢谢", "谢谢观看", "感谢收看", "thankyou", "thanks", "bye", "you"]

    static var debug: Bool { ProcessInfo.processInfo.environment["SAYHERE_DEBUG"] != nil }

    /// The model files are all downloaded and no download is in progress (see LocalModel: during a download the folder exists early while the weights are still arriving;
    /// treating it as downloaded and loading it then would write the same files as the download at the same time)
    static var modelDownloaded: Bool { modelFilesPresent && !LocalModel.inFlight }

    /// The weights and structure files of all three models are present (each file is moved into place only once fully downloaded, so present means complete; checking only the folders, they'd be "complete" as soon as the download starts)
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
        try await LocalModel.ensure(progress: progress)   // not downloaded yet: download first (showing a percentage)
        if await !WhisperHost.shared.isReady { progress(loadingMessage()) }
        let T0 = Date(); func lap(_ m: String) { if debug { print(String(format: "[time] %.2fs %@", Date().timeIntervalSince(T0), m)) } }
        let samples = try await AudioLoader.loadSamples(from: audioURL); lap("decode audio")
        guard samples.count > Int(AudioLoader.sampleRate) / 2 else {
            return TranscriptOutput(language: nil, model: "local", prompt: nil, segments: [])
        }
        let whisper = try await WhisperHost.shared.get(); lap("load model")   // the caller calls release() when done

        progress(L.t("progress.detectLanguage"))
        let vad = VoiceActivity(samples: samples)
        // Amplify quiet audio first (only affects the audio fed to Whisper; voiced ranges are still judged on the original volume)
        let gain = vad.suggestedGain()
        let input = VoiceActivity.normalize(samples, gain: gain)
        if debug { print("[debug] gain=\(gain)") }
        let speech = vad.voicedSamples(input, maxSeconds: 30)
        guard speech.count > Int(AudioLoader.sampleRate) / 2 else {
            return TranscriptOutput(language: nil, model: "local", prompt: nil, segments: [])   // no speech at all
        }
        let (lang, detected) = await chooseLanguage(whisper, voiced: speech); lap("detect language")

        // Prompt: keywords only, length-capped (Whisper's prompt limit is ~224 tokens).
        // Measured on WhisperKit, a prompt makes segments coarser and occasionally outputs nothing for a whole chunk, so it's off by default:
        //   defaults write here.say.mac usePromptHints -bool true  turns it on
        let prompt = UserDefaults.standard.bool(forKey: "usePromptHints") ? buildPrompt(keywords) : ""

        progress(L.t("progress.transcribe"))
        let r = try await decode(whisper, input: input, vad: vad, lang: lang, prompt: prompt); lap("transcribe")
        return TranscriptOutput(language: lang ?? detected ?? r.language, model: "local", prompt: r.usedPrompt ? prompt : nil,
                                segments: r.segments, speech: vad.intervals().map { $0.map { ($0 * 100).rounded() / 100 } })
    }

    /// While the model isn't loaded yet, tell the user what we're waiting for (first use downloads the model; a new version's first load compiles, which is slower)
    static func loadingMessage() -> String {
        let firstLoad = UserDefaults.standard.string(forKey: "prewarmedModel")?.hasPrefix(Bundle.main.bundlePath + "|") != true
        return !modelDownloaded ? L.t("progress.downloadModel") : firstLoad ? L.t("progress.firstLoadModel") : L.t("progress.loadModel")
    }

    /// Pick the language: if the user selected exactly one, use it; otherwise detect it from the voiced parts — if it's not among the user's languages, pick the most likely of those;
    /// fix it only with high enough confidence, otherwise let Whisper decide per segment (mixed Chinese/English etc.). Returns (fixed language, detected language)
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

    /// Decode a chunk of audio and filter hallucinations (shared by whole-recording transcription and transcribe-while-recording).
    /// input: the samples fed to Whisper (amplified); vad: voiced ranges computed on the original volume; offset: where this audio starts on the recording timeline (s)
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
            // With quiet audio or a speaker far from the mic, WhisperKit gives up on a whole chunk because "first token confidence too low" or "judged as no speech",
            // and it's random, dropping only some of the sentences. So both rules are turned off and it runs a single pass;
            // hallucinations on silence are caught by the voiced-fraction / confidence / blocklist filters below.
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
                // Only 0–1 characters left after removing punctuation: most likely a hallucination on silence. But one-character answers like "好" "对" "行" (OK / right / sure) are real speech —
                // fillers are dropped; others are kept only if, snapped to the actually voiced range, they're mostly voice
                let letters = text.unicodeScalars.filter({ CharacterSet.letters.union(.decimalDigits).contains($0) })
                if letters.isEmpty { continue }
                if letters.count == 1 {
                    let (vs, ve) = vad.snap(start: start, end: end)
                    if Self.oneCharFillers.contains(String(letters)) || ve - vs < 0.25 || vad.voicedFraction(start: vs, end: ve) < 0.5 { continue }
                }
                // The audio for this segment is almost all silence → hallucination
                if vad.voicedFraction(start: start, end: end) < 0.15 { continue }
                let lower = text.lowercased()
                if hallucinations.contains(where: { lower.contains($0) }) { continue }
                if hallucinationPrefixes.contains(where: { lower.hasPrefix($0) }) { continue }
                let bare = String(lower.unicodeScalars.filter { CharacterSet.letters.contains($0) })
                if hallucinationExact.contains(bare.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? bare) { continue }
                // Segments where the prompt was "parroted" back
                if usedPrompt, prompt.contains(text), text.count > 6 { continue }
                let (ss, se) = vad.snap(start: start, end: end)
                // Traditional → simplified only applies to Chinese: kanji in Japanese (with kana) must not be converted
                let hasKana = text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
                segments.append(SpeechSegment(start: offset + ss, end: offset + se, text: japanese || hasKana ? text : toSimplifiedIfNeeded(text)))
            }
        }
        segments.sort { $0.start < $1.start }
        return (segments, results.first?.language, usedPrompt)
    }

    /// The languages the user speaks (Whisper language codes; several can be selected). Empty = auto-detect.
    /// One selected: transcribe in that language; several: detect only among those (never misread as another language)
    static var spokenLanguages: [String] {
        get { UserDefaults.standard.stringArray(forKey: "spokenLanguages") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "spokenLanguages") }
    }

    /// Languages Whisper supports (codes), shown in the menu as "name in the UI language (native name)", sorted by the name in the UI language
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

    /// Language detection confidence threshold (0–1)
    static var minLanguageConfidence: Double { UserDefaults.standard.object(forKey: "minLanguageConfidence") as? Double ?? 0.7 }

    /// Without a fixed language Whisper often outputs traditional characters for Chinese; converted to simplified by default (defaults write here.say.mac chineseScript traditional turns this off)
    static func toSimplifiedIfNeeded(_ s: String) -> String {
        // UI in Traditional Chinese, or chineseScript=traditional set: keep traditional
        guard UserDefaults.standard.string(forKey: "chineseScript") != "traditional", L.code != "zh-Hant" else { return s }
        guard s.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) else { return s }
        return simplified(s)
    }

    /// Traditional → simplified (the system's Hant-Hans), but "著" depends on context: the system turns some "著" into "着" (Soniox's "效果显著" would become "效果显着"),
    /// and leaves others alone (寫著名字 stays as is, mixing simplified and traditional).
    /// - Sentences with no traditional character other than "著" (Soniox's simplified output, short sentences from on-device Whisper): a "著" forming a word in zhuWords stays, regardless of
    ///   the preceding verb (故宫长城等著名景点, 拥有著作权, 向著名作家学习); the rest become "着" (睡著了, 看著他, 著急, 重新著手, 著陆).
    ///   Known trade-off: with "著" as the only traditional character, 我拿著名片 / 她穿著名牌 / 我看著作业 keep "著".
    /// - Traditional sentences: "著" stays when it forms a zhuWords word with the character next to it (著名, 著作, 名著, 合著, 著有, 顯著…);
    ///   but when "著" starts the word and the preceding character is an obvious action verb (寫著名字, 拿著名片, 穿著名牌, 看著作業), it's a particle;
    ///   when "著" ends the word and the character before the word is in zhuNotAfter (配合|著, 莫名|著急, 重新|著手), it's a particle too;
    ///   author credits (魯迅著) stay; all other "著" (著手, 著陸, 著急, 睡著了) are particles and become "着"
    static let zhuWords = ["著名", "著作", "著有", "著称", "著稱", "著述", "著录", "著錄", "著者", "著书", "著書",
                           "名著", "合著", "所著", "显著", "顯著", "卓著", "昭著", "土著", "原著", "巨著", "专著", "專著", "编著", "編著",
                           "论著", "論著", "遗著", "遺著", "拙著", "译著", "譯著", "撰著", "新著"]
    /// Obvious action verbs: in traditional sentences, "著" right after one of these is a particle (寫著名字, 拿著名片, 穿著名牌, 看著作業).
    /// 有, 等, 向, 對, 為, 跟 and the like are often followed by "著名" / "著作" (擁有著作權, 等著名景點), so they aren't included
    static let particleVerbs = Set("寫写拿穿戴握抱盯看叫帶带笑坐站睡合")
    /// For words ending in "著", these preceding characters mean it spans two words (配合|著, 莫名|著急, 重新|著手, 结合|著)
    static let zhuNotAfter: [String: Set<Character>] = ["名著": ["莫"], "合著": ["配", "结", "結", "组", "組", "融", "缝", "縫", "混", "整", "符"],
                                                        "新著": ["重", "更"]]
    static func simplified(_ s: String) -> String {
        let hans = StringTransform("Hant-Hans")
        guard s.contains("著") else { return s.applyingTransform(hans, reverse: false) ?? s }
        // No traditional character other than "著": most likely simplified, so a "著" forming a word stays regardless of the preceding verb (simplified writes the particle as "着"; 著名 after 有, 等, 向 is intended)
        let rest = s.replacingOccurrences(of: "著", with: "")
        let traditional = (rest.applyingTransform(hans, reverse: false) ?? rest) != rest
        let mark: Character = "\u{F8FF}"
        var chars = Array(s)
        for i in chars.indices where chars[i] == "著" && keepsZhu(chars, i, verbException: traditional) { chars[i] = mark }
        var t = keepBylineZhu(String(chars), mark: String(mark), traditional: traditional)
        t = (t.applyingTransform(hans, reverse: false) ?? t).replacingOccurrences(of: "著", with: "着")
        return t.replacingOccurrences(of: String(mark), with: "著")
    }

    /// Whether the "著" at character i belongs to a word (isn't a particle)
    /// verbException: in traditional sentences, "著" right after an obvious action verb is a particle (寫著名字); not checked in simplified sentences
    static func keepsZhu(_ c: [Character], _ i: Int, verbException: Bool) -> Bool {
        let prev = i > 0 ? c[i - 1] : nil, next = i + 1 < c.count ? c[i + 1] : nil
        // "著" starting a word: 著名, 著作, 著有…
        if let next, zhuWords.contains(String(["著", next])), !(verbException && (prev.map(particleVerbs.contains) ?? false)) { return true }
        // "著" ending a word: 名著, 合著, 显著…; spans two words when the character before the word is in zhuNotAfter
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
                // Whether the two or three characters before it are a person's name (system named-entity recognition; traditional is converted to simplified first since it doesn't recognize traditional names, 魯迅 → 鲁迅)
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
        // Remove leftover <|...|> special tokens
        let noTags = s.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
        return noTags.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension TranscriptOutput {
    /// The transcript.json to send out ("Help improve", feedback attachments): remove the user's own "Your own rule" (toneNote) and write a file of the same name in a temp folder,
    /// which the caller deletes after sending (removeShareableCopy). Without a toneNote the original file is used; if it can't be parsed, returns nil (not sent, so the rule isn't leaked)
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

    /// Delete it when shareableCopy returned a temp copy (the original file is untouched)
    static func removeShareableCopy(_ copy: URL, original: URL) {
        guard copy != original else { return }
        try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
    }

    /// Temp copies left from last time (the app quit midway through sending): cleared at launch — transcript copies (sayhere-share-) and the audio extracted for "Help improve"
    /// plus events.jsonl with the unlisted actions removed (sayhere-contrib-: the audio is the user's voice and must not stay in the temp folder).
    /// Only those older than 1 hour are cleared: dev builds and the installed app share the temp folder, and the other one, if running, may be sending a copy it just wrote
    static func removeLeftoverShareableCopies() {
        let fm = FileManager.default, tmp = fm.temporaryDirectory, cutoff = Date().addingTimeInterval(-3600)
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix("sayhere-share-") || name.hasPrefix("sayhere-contrib-") {
            let url = tmp.appendingPathComponent(name)
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
