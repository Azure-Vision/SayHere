import AVFoundation
import Foundation
import WhisperKit

/// 本地边录边转（Whisper，离线、语音不出这台电脑）：录音时在说话的停顿处切段，每切好一段就在后台转写；
/// 停止时只剩最后一段没转，通常 1 秒左右出结果（整段转写要等录完再从头转，几十秒的录音要等好几秒）。
///
/// 怎么切：
/// - 开始说话：和云端一样，比底噪高 15 dB、最近 6 帧里至少 4 帧这么响（点鼠标、敲键盘这种短促的声音不算）。
/// - 停顿：比底噪高 6 dB 以上的帧都算“还有声音”——句尾轻声的字、拖音也算，不能在它们中间切（实测按 15 dB 切会切掉句尾的词）。
/// - 说了一阵后安静超过 0.6 秒、并且这段已经有 4 秒以上 → 在安静的正中间切；安静超过 1.2 秒不管多短都切。
///   段太短 Whisper 缺上下文，容易认错，所以短停顿不急着切。
/// - 一直不停地说到 15 秒：在最近 3 秒里最安静的地方切，免得最后一段太长、停止后要等。
/// - 没人说话的部分不转：安静了 0.5 秒以上的只留最近 0.5 秒，给下一段当开头。
/// - 语言：用户只选了一种就用它；否则拿已经说过的话（最多 30 秒）识别，累计 3 秒以上、置信度够高就固定下来。
/// 每段的过滤规则（幻觉、语气词、时间吸附到有声部分）和整段转写共用 Transcriber.decode。
final class LocalStreamTranscriber {
    /// 录制的 0 点（CACurrentMediaTime）
    var t0: CFTimeInterval
    private let queue = DispatchQueue(label: "sayhere.localstt")
    private let converter = PCM16Converter()
    private let rate = 16_000
    private let frameLen = 320                     // 20 毫秒

    // 音频：只留还没送去转写的部分。base：buffer[0] 是从 startT 起的第几个采样
    private var startT: Double?
    private var buffer: [Float] = []
    private var base = 0
    // 说话检测
    private var nextFrame = 0                      // 下一帧（从 startT 起的帧序号）
    private var noiseDB = -60.0
    private var loud: [Bool] = []
    private var lastSpeechFrame = -1_000
    private var lastSoundFrame = -1_000            // 最后一帧“还有声音”（比底噪高 6 dB）
    private var speechSinceCut = false
    private var frameDB: [Double] = []             // buffer 里每一帧的音量，找最安静的切点用
    private var highPass = HighPass()
    // 转写（一段接一段，按顺序）
    private var chain: Task<Void, Never>?
    private var segments: [SpeechSegment] = []
    private var speech: [[Double]] = []
    private var language: String?
    private var failure: Error?
    private var closed = false
    // 只在转写任务里用（任务按顺序执行，不会同时访问）
    private var voicedSoFar: [Float] = []
    private var lockedLanguage: String?

    init(t0: CFTimeInterval) { self.t0 = t0 }

    /// 每个麦克风采样缓冲（在录屏的采样队列上调用）
    func append(_ sb: CMSampleBuffer) {
        guard let pcm = converter.convert(sb) else { return }
        let t = PCM16Converter.recordingTime(sb, t0: t0)
        let floats = pcm.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float($0) / 32_768 } }
        appendSamples(floats, at: t)
    }

    /// 16kHz 单声道采样；at：这段开头在录制时间轴上的时间（秒）。调试时可以直接喂
    func appendSamples(_ x: [Float], at t: Double) {
        queue.async {
            guard !self.closed else { return }
            if self.startT == nil { self.startT = max(0, t) }
            // 中途丢了一段音频（采样时间跳了）：补上静音，保持和录制时间对齐
            let expected = self.startT! + Double(self.base + self.buffer.count) / Double(self.rate)
            if t - expected > 0.05, t - expected < 5 { self.buffer += [Float](repeating: 0, count: Int((t - expected) * Double(self.rate))) }
            self.buffer += x
            self.scan()
        }
    }

    /// 逐帧判断有没有人说话，到了切点就切一段送去转写
    private func scan() {
        while (nextFrame + 1) * frameLen <= base + buffer.count {
            let i = nextFrame
            nextFrame += 1
            let from = i * frameLen - base
            var sum: Float = 0
            for k in from..<(from + frameLen) { let y = highPass.process(buffer[k]); sum += y * y }   // 滤掉低频嗡嗡声再算音量
            let db = 10 * log10(Double(sum) / Double(frameLen) + 1e-12)
            frameDB.append(db)
            // 底噪：往下跟得快，往上跟得慢（说话时不会被抬上去）；补的静音（-120 dB）不算
            if db > -100 { noiseDB = db < noiseDB ? noiseDB * 0.9 + db * 0.1 : noiseDB + 0.02 }
            loud.append(db > max(noiseDB + 15, -60))
            if loud.count > 6 { loud.removeFirst() }
            if loud.filter({ $0 }).count >= 4 { lastSpeechFrame = i; speechSinceCut = true }
            if db > max(noiseDB + 6, -70) { lastSoundFrame = i }

            let end = (i + 1) * frameLen
            let quiet = i - lastSoundFrame
            if speechSinceCut {
                let seconds = Double(end - base) / Double(rate)
                if (quiet >= 30 && seconds >= 4) || quiet >= 60 {
                    cut(at: (lastSoundFrame + 1 + quiet / 2) * frameLen)   // 安静的正中间
                } else if seconds >= 15 {
                    let n = frameDB.count
                    let k = (max(0, n - 150)..<(n - 10)).min { frameDB[$0] < frameDB[$1] } ?? (n - 1)
                    cut(at: base + k * frameLen)                       // 最近 3 秒里最安静的地方
                }
            } else if quiet > 25, end - base > rate {
                drop(upTo: end - rate / 2)                             // 没人说话、也安静了：只留最近 0.5 秒
            } else if end - base > 10 * rate {
                drop(upTo: end - 2 * rate)                             // 一直有声音却不像说话（背景音）：别无限攒着
            }
        }
    }

    private func drop(upTo s: Int) {
        let n = s - base
        guard n > 0 else { return }
        buffer.removeFirst(n)
        frameDB.removeFirst(min(frameDB.count, n / frameLen))
        base = s
    }

    private func cut(at s: Int) {
        let n = min(s - base, buffer.count)
        guard n > 0, let startT else { return }
        let chunk = Array(buffer[0..<n])
        let offset = startT + Double(base) / Double(rate)
        drop(upTo: base + n)
        speechSinceCut = lastSpeechFrame * frameLen >= base        // 切点之后还在说（强制切的）
        let noise = Float(pow(10, noiseDB / 20))
        let prev = chain
        chain = Task.detached(priority: .userInitiated) { [weak self] in
            await prev?.value
            await self?.transcribe(chunk, offset: offset, noise: noise)
        }
    }

    private func transcribe(_ chunk: [Float], offset: Double, noise: Float) async {
        let T = CACurrentMediaTime()
        do {
            let whisper = try await WhisperHost.shared.get()
            let vad = VoiceActivity(samples: chunk, noiseFloor: noise)
            let input = VoiceActivity.normalize(chunk, gain: vad.suggestedGain())
            let voiced = vad.voicedSamples(input, maxSeconds: 30)
            guard voiced.count > rate / 4 else { return }              // 几乎没有人声
            var lang = lockedLanguage, detected: String? = nil
            if lang == nil {
                voicedSoFar += voiced.prefix(max(0, 30 * rate - voicedSoFar.count))
                (lang, detected) = await Transcriber.chooseLanguage(whisper, voiced: voicedSoFar)
                if lang != nil, Transcriber.spokenLanguages.count == 1 || voicedSoFar.count >= 3 * rate { lockedLanguage = lang }
            }
            // 不把前一段的字当提示词：实测错误率不变，停止后反而多等约 0.4 秒
            let r = try await Transcriber.decode(whisper, input: input, vad: vad, lang: lang, offset: offset)
            let iv = vad.intervals().map { $0.map { ((offset + $0) * 100).rounded() / 100 } }
            queue.sync {
                segments += r.segments
                speech += iv
                language = lang ?? detected ?? r.language ?? language
            }
            if Transcriber.debug {
                print(String(format: "[local] %.1f-%.1fs 转写用了 %.2fs：%@", offset, offset + Double(chunk.count) / Double(rate),
                             CACurrentMediaTime() - T, r.segments.map(\.text).joined(separator: " ")))
            }
        } catch {
            queue.sync { if failure == nil { failure = error } }
            if Transcriber.debug { print("[local] failed:", error.localizedDescription) }
        }
    }

    /// 停止录制时调用：把最后一段送去转写，等全部转完。没收到音频或出错时返回 nil（调用方改用整段转写）
    func finish(progress: @escaping (String) -> Void) async -> TranscriptOutput? {
        let gotAudio: Bool = queue.sync {
            closed = true
            if speechSinceCut { cut(at: base + buffer.count) }
            return startT != nil
        }
        guard gotAudio else { return nil }
        if await !WhisperHost.shared.isReady { progress(Transcriber.loadingMessage()) }
        await queue.sync { chain }?.value
        return queue.sync {
            guard failure == nil else { return nil }
            return TranscriptOutput(language: language, model: "local", prompt: nil,
                                    segments: segments.sorted { $0.start < $1.start }, speech: speech)
        }
    }

    /// 不要结果了（录制没开始成功、保存失败）
    func cancel() {
        queue.sync {
            closed = true
            chain?.cancel()
        }
    }
}
