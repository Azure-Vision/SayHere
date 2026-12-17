import AVFoundation
import Foundation
import WhisperKit

/// Local transcribe-while-recording (Whisper, offline, the audio never leaves this Mac): during recording, cut segments at pauses in speech and transcribe each in the background as soon as it's cut;
/// at stop only the last segment is left, so results usually arrive in about 1 s (whole-recording transcription waits for the recording to end and starts from the beginning: a recording of tens of seconds takes several seconds).
///
/// How it cuts:
/// - Speech starts: as with the cloud, 15 dB above the noise floor with at least 4 of the last 6 frames that loud (short sounds like mouse clicks and keystrokes don't count).
/// - Pauses: every frame 6 dB or more above the noise floor counts as "still sound": soft words and drawn-out sounds at the end of a sentence count too and mustn't be cut through (measured: cutting at 15 dB cut off sentence-final words).
/// - After speaking for a while, silence over 0.6 s with the segment already 4 s or longer → cut at the middle of the silence; silence over 1.2 s cuts however short the segment is.
///   Too-short segments give Whisper too little context and get misrecognized, so short pauses aren't cut right away.
/// - Speaking non-stop up to 15 s: cut at the quietest spot in the last 3 s, so the last segment isn't too long to wait for after stop.
/// - Parts where nobody speaks aren't transcribed: after 0.5 s or more of silence, keep only the last 0.5 s as the start of the next segment.
/// - Language: if the user selected exactly one, use it; otherwise detect it from what's been said so far (up to 30 s), and fix it once there's 3 s or more in total with high enough confidence.
/// Per-segment filtering (hallucinations, fillers, snapping times to voiced parts) is shared with whole-recording transcription in Transcriber.decode.
final class LocalStreamTranscriber {
    /// The recording's time zero (CACurrentMediaTime)
    var t0: CFTimeInterval
    private let queue = DispatchQueue(label: "sayhere.localstt")
    private let converter = PCM16Converter()
    private let rate = 16_000
    private let frameLen = 320                     // 20 ms

    // Audio: keep only the part not yet sent for transcription. base: which sample (counting from startT) buffer[0] is
    private var startT: Double?
    private var buffer: [Float] = []
    private var base = 0
    // Speech detection
    private var nextFrame = 0                      // next frame (frame index counting from startT)
    private var noiseDB = -60.0
    private var loud: [Bool] = []
    private var lastSpeechFrame = -1_000
    private var lastSoundFrame = -1_000            // the last frame with "still sound" (6 dB above the noise floor)
    private var speechSinceCut = false
    private var frameDB: [Double] = []             // volume of each frame in buffer, for finding the quietest cut point
    private var highPass = HighPass()
    // Transcription (one segment after another, in order)
    private var chain: Task<Void, Never>?
    private var segments: [SpeechSegment] = []
    private var speech: [[Double]] = []
    private var language: String?
    private var failure: Error?
    private var closed = false
    // Used only inside transcription tasks (tasks run in order, never concurrently)
    private var voicedSoFar: [Float] = []
    private var lockedLanguage: String?

    init(t0: CFTimeInterval) { self.t0 = t0 }

    /// Each mic sample buffer (called on the screen recorder's sample queue)
    func append(_ sb: CMSampleBuffer) {
        guard let pcm = converter.convert(sb) else { return }
        let t = PCM16Converter.recordingTime(sb, t0: t0)
        let floats = pcm.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float($0) / 32_768 } }
        appendSamples(floats, at: t)
    }

    /// 16kHz mono samples; at: where this starts on the recording timeline (s). Can be fed directly when debugging
    func appendSamples(_ x: [Float], at t: Double) {
        queue.async {
            guard !self.closed else { return }
            if self.startT == nil { self.startT = max(0, t) }
            // A stretch of audio got lost midway (the sample time jumped): fill in silence to stay aligned with recording time
            let expected = self.startT! + Double(self.base + self.buffer.count) / Double(self.rate)
            if t - expected > 0.05, t - expected < 5 { self.buffer += [Float](repeating: 0, count: Int((t - expected) * Double(self.rate))) }
            self.buffer += x
            self.scan()
        }
    }

    /// Decide frame by frame whether someone is speaking, and cut a segment for transcription at each cut point
    private func scan() {
        while (nextFrame + 1) * frameLen <= base + buffer.count {
            let i = nextFrame
            nextFrame += 1
            let from = i * frameLen - base
            var sum: Float = 0
            for k in from..<(from + frameLen) { let y = highPass.process(buffer[k]); sum += y * y }   // filter out low-frequency hum before measuring volume
            let db = 10 * log10(Double(sum) / Double(frameLen) + 1e-12)
            frameDB.append(db)
            // Noise floor: follows quickly downward, slowly upward (speech doesn't push it up); filled-in silence (-120 dB) doesn't count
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
                    cut(at: (lastSoundFrame + 1 + quiet / 2) * frameLen)   // the middle of the silence
                } else if seconds >= 15 {
                    let n = frameDB.count
                    let k = (max(0, n - 150)..<(n - 10)).min { frameDB[$0] < frameDB[$1] } ?? (n - 1)
                    cut(at: base + k * frameLen)                       // the quietest spot in the last 3 s
                }
            } else if quiet > 25, end - base > rate {
                drop(upTo: end - rate / 2)                             // nobody speaking and it's quiet: keep only the last 0.5 s
            } else if end - base > 10 * rate {
                drop(upTo: end - 2 * rate)                             // constant sound that doesn't look like speech (background noise): don't accumulate it forever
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
        speechSinceCut = lastSpeechFrame * frameLen >= base        // still speaking after the cut point (a forced cut)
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
            guard voiced.count > rate / 4 else { return }              // almost no voice
            var lang = lockedLanguage, detected: String? = nil
            if lang == nil {
                voicedSoFar += voiced.prefix(max(0, 30 * rate - voicedSoFar.count))
                (lang, detected) = await Transcriber.chooseLanguage(whisper, voiced: voicedSoFar)
                if lang != nil, Transcriber.spokenLanguages.count == 1 || voicedSoFar.count >= 3 * rate { lockedLanguage = lang }
            }
            // Don't use the previous segment's text as the prompt: measured: accuracy unchanged, and about 0.4 s more waiting after stop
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

    /// Called when recording stops: send the last segment for transcription and wait for all of it. Returns nil when no audio arrived or on error (the caller falls back to whole-recording transcription)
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

    /// The result is no longer wanted (recording failed to start, saving failed)
    func cancel() {
        queue.sync {
            closed = true
            chain?.cancel()
        }
    }
}
