import AVFoundation
import Foundation

/// Cloud realtime transcription: audio is streamed while speaking, and the full transcript with per-word timestamps arrives ~0.1 s after stop.
/// The backend decides which provider (the token endpoint returns provider); both are supported:
/// - Soniox stt-rt-v6 (default): billed by connection time.
/// - ElevenLabs Scribe v3 realtime: billed by uploaded audio.
///
/// How it connects:
/// - Auth: the app carries no key; for each recording it asks our backend (say.here/api/stt-token) for a temporary token and uses it to connect to the provider directly.
/// - Audio: raw mic samples → 16kHz mono 16-bit PCM, sent in 100 ms chunks (Soniox takes binary directly; ElevenLabs wants base64 inside JSON).
///   Buffered until the connection is up, then sent; it can't be pushed all at once or the server disconnects (queue_overflow).
/// - Time: server times count from the first audio chunk this session received; we note where that chunk sits on the recording timeline and add it back.
/// - Stop: send the remaining audio, ask the server to finalize (Soniox: finalize; ElevenLabs: commit on the last chunk), wait for the final result (up to 3 s), then close.
///   On errors midway (network drop, quota used up…), get a new token and replay the recorded audio at ~8× speed; failing that, local Whisper.
final class CloudTranscriber: NSObject, URLSessionWebSocketDelegate {
    /// Transcription mode: cloud (default, when there's a key) / local (local Whisper, offline, the audio never leaves this Mac)
    static var mode: String {
        get { UserDefaults.standard.string(forKey: "transcriptionMode") ?? "cloud" }
        set { UserDefaults.standard.set(newValue, forKey: "transcriptionMode") }
    }
    /// Cloud is selected and the backend allows it (signed in, trial or Pro; see Account / CloudGate). On Free, transcribe on-device without changing the user's choice: once they pay it's back to cloud
    static var available: Bool { mode == "cloud" && CloudGate.allowed }

    enum Provider: String { case soniox, elevenlabs }
    static func defaultModel(_ p: Provider) -> String { p == .soniox ? "stt-rt-v6" : "scribe_v3_live" }

    /// Eval only (--cloud-stream --soniox '<json>'): merged into the Soniox session config; keys with null values are removed. Always empty in the app
    nonisolated(unsafe) static var debugSonioxConfig: [String: Any] = [:]
    nonisolated(unsafe) static var keepDebugTokens = false   // --cloud-stream --tokens
    /// Eval only (--cloud-stream --provider soniox|elevenlabs): use only this provider. nil = backend decides, as in the app
    nonisolated(unsafe) static var debugProvider: Provider?

    enum Failure: LocalizedError {
        case http(String, Int, String), server(String, String), timeout
        var errorDescription: String? {
            switch self {
            // Don't say which provider (see Vendor); names in the server's raw message are replaced too
            case .http(_, let c, let m): return "Cloud transcription \(c): " + Vendor.scrub(String(m.prefix(200)))
            case .server(_, let m): return "Cloud transcription: " + Vendor.scrub(String(m.prefix(200)))
            case .timeout: return "Cloud transcription timed out"
            }
        }
    }

    /// The recording's time zero (CACurrentMediaTime). The connection can be set up first and this set once recording actually starts
    var t0: CFTimeInterval
    /// This recording's ID (sent to the backend with the token request, see Backend.sttToken)
    var recordingID: String?
    private let queue = DispatchQueue(label: "sayhere.cloudstt")
    private var _maxSeconds: Int?
    /// The most seconds this connection may record (given by the backend with the transcription token; nil before the token arrives or when the fallback provider didn't give one: assume 60 minutes, see RecordingLimit)
    var maxSeconds: Int? { queue.sync { _maxSeconds } }
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    /// The screen read started at the shortcut press (set before start): the stream config waits for it, see didOpen
    var screenContext: ScreenContextRead?
    /// How many on-screen terms went into the config, and how long the config waited after connecting (ms; nil if it never connected). Written only on queue, read after recording
    private var screenTermsSent = 0
    private var configWaitMs: Int?
    var screenStats: (sent: Int, configWaitMs: Int?) { queue.sync { (screenTermsSent, configWaitMs) } }
    /// Whether this connection's provider can use screen terms (only Soniox has context; ElevenLabs is only handed out when Soniox errors)
    var usesScreenContext: Bool { queue.sync { provider == .soniox } }
    private var connected = false
    private let converter = PCM16Converter()
    private var pending = Data()                   // PCM not yet sent
    private var firstAudioT: Double?               // where this session's first audio chunk sits on the recording timeline (s)
    private var stopped = false                       // already cancelled / finished: don't connect even if the token arrives late (the session is gone; connecting would crash)
    private var provider = Provider.soniox
    private var modelID = ""
    private var soniox: [[String: Any]] = []          // words Soniox has finalized (split into sentences together at the end)
    /// Debugging (--cloud-stream --tokens): Soniox's finalized tokens as is, including <end> when endpoint detection is on
    private var debugFinal: [[String: Any]] = []
    var finalTokens: [[String: Any]] { queue.sync { debugFinal } }
    /// Counted while splitting sentences: how many tokens carry a confidence and how many characters are marked unsure (goes into .diag.json: if a field is renamed the backstop silently stops working, and this shows it)
    private var confidenceCounts = (tokens: 0, withConfidence: 0, unsureChars: 0)
    var confidenceStats: (tokens: Int, withConfidence: Int, unsureChars: Int) { queue.sync { confidenceCounts } }
    private var segments: [SpeechSegment] = []
    private var language: String?
    private var failure: Error?
    private var committed = false                  // the last chunk (commit) has been sent
    private var gotFinal = false
    private var finishCont: CheckedContinuation<Void, Never>?
    private let chunkBytes = 3_200                 // 100 ms

    init(t0: CFTimeInterval) {
        self.t0 = t0
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    /// Called when recording starts: get a token and connect (without waiting; audio is buffered meanwhile)
    func start() {
        Task {
            do {
                let (provider, token, model, maxSeconds) = try await Self.token(recording: recordingID)
                queue.sync { self._maxSeconds = maxSeconds }
                if provider == .soniox {
                    // Soniox: the token goes in the request header; once connected, send the config first (see didOpen), then audio.
                    // No language hints: automatic detection measured best (with a "Chinese, English" hint, mixed Chinese/English actually came out worse)
                    var req = URLRequest(url: URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!)
                    req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                    let t: URLSessionWebSocketTask? = queue.sync {
                        guard !self.stopped else { return nil }
                        let t = self.session.webSocketTask(with: req)
                        // Realtime: don't skip silence (skipping sometimes swallowed the start of a word, e.g. Vercel heard as Verso); replay: skip, see replay
                        self.provider = provider; self.modelID = model; self.task = t; self.skipSilence = self.isReplay
                        return t
                    }
                    guard let t else { return }
                    t.resume()
                    receive(t)
                    keepAlive(t)
                    return
                }
                var c = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
                var items = [URLQueryItem(name: "model_id", value: model),
                             URLQueryItem(name: "audio_format", value: "pcm_16000"),
                             URLQueryItem(name: "commit_strategy", value: "vad"),
                             URLQueryItem(name: "include_timestamps", value: "true"),
                             URLQueryItem(name: "include_language_detection", value: "true"),
                             // Split a sentence after 0.7 s of silence (default 1.5 s): shorter sentences line up better with mouse actions
                             URLQueryItem(name: "vad_silence_threshold_secs", value: "0.7"),
                             URLQueryItem(name: "token", value: token)]
                // The user picked exactly one spoken language: tell the server; several or none: auto-detect
                let spoken = Transcriber.spokenLanguages
                if spoken.count == 1 { items.append(URLQueryItem(name: "language_code", value: spoken[0])) }
                c.queryItems = items
                let url = c.url!
                let t: URLSessionWebSocketTask? = queue.sync {
                    guard !self.stopped else { return nil }
                    let t = self.session.webSocketTask(with: url)
                    self.provider = provider; self.modelID = model; self.task = t
                    self.skipSilence = UserDefaults.standard.object(forKey: "cloudSkipSilence") as? Bool ?? true
                    return t
                }
                guard let t else { return }
                t.resume()
                receive(t)
                keepAlive(t)
            } catch {
                fail(error)
            }
        }
    }

    /// Each mic sample buffer (called on the screen recorder's sample queue): convert to 16kHz PCM and accumulate; once connected, send in 100 ms chunks
    func append(_ sb: CMSampleBuffer) {
        guard let pcm = converter.convert(sb) else { return }
        appendPCM16(pcm, at: PCM16Converter.recordingTime(sb, t0: t0))
    }

    /// 16kHz mono 16-bit PCM; at: where this audio starts on the recording timeline (s). Can be fed directly when debugging
    func appendPCM16(_ pcm: Data, at t: Double) {
        queue.async {
            if self.firstAudioT == nil { self.firstAudioT = max(0, t) }
            self.gate(pcm, at: max(0, t))
            self.flush(final: false)
        }
    }

    // MARK: Send only the speech (saves money on ElevenLabs, which bills by uploaded audio length; when gesturing while talking, most of the time isn't speech)

    /// First decide locally whether someone is speaking: louder than the ambient noise floor by 15 dB or more, with at least 4 of the last 6 frames (120 ms) that loud —
    /// short sounds like mouse clicks and keystrokes last only a frame or two and don't count (the noise floor follows the environment, so a quiet mic still works).
    /// While speaking, send it along with the preceding 0.4 s, and keep sending 0.8 s after it stops (so the start and the tail aren't cut); the rest of the silence isn't sent.
    /// Server times are times in "the audio received", which no longer match the recording after skipping silence: note an anchor at the start of each stretch to convert back
    private var frameCarry = Data()
    private var carryT = 0.0
    private var noiseDB = -60.0
    private var lastSpeechT = -10.0
    private var loudFrames: [Bool] = []
    private var preRoll: [(t: Double, data: Data)] = []
    private var sending = false
    private var sentSeconds = 0.0                       // audio length already queued for sending (server time)
    private var anchors: [(stream: Double, rec: Double)] = []
    private let frameBytes = 640                        // 20 ms
    /// Skip silence only for ElevenLabs (billed by uploaded audio). Soniox bills by connection time, so skipping silence saves nothing and loses context: send everything.
    /// Which provider isn't known until the token comes back, so skip until then (the first 0.4 s stays buffered and is sent when switching)
    var skipSilence = true
    /// Replay of the whole recording (after the realtime connection had a problem): push only the parts with sound
    var isReplay = false
    private var highPass = HighPass()

    private func gate(_ pcm: Data, at t: Double) {
        if frameCarry.isEmpty {
            carryT = t
        } else {
            // A stretch of mic audio got lost midway (switching to Bluetooth headphones etc.): fill in silence so later times line up
            let expected = carryT + Double(frameCarry.count) / 32_000
            if t - expected > 0.05, t - expected < 5 { frameCarry.append(Data(count: Int((t - expected) * 16_000) * 2)) }
        }
        frameCarry.append(pcm)
        while frameCarry.count >= frameBytes {
            let frame = Data(frameCarry.prefix(frameBytes))
            frameCarry.removeFirst(frameBytes)
            let ft = carryT
            carryT += 0.02
            guard skipSilence else {
                if !sending { startSending(at: ft) }   // just switched from "skip silence": send the buffered start, note an anchor
                emitFrame(frame, at: ft)
                continue
            }
            // Volume (dBFS)
            var sum = 0.0
            frame.withUnsafeBytes { raw in
                // Filter out low-frequency hum before measuring volume (see HighPass)
                for v in raw.bindMemory(to: Int16.self) { let x = Double(highPass.process(Float(v) / 32_768)); sum += x * x }
            }
            let db = 10 * log10(sum / Double(frameBytes / 2) + 1e-12)
            // Noise floor: follows quickly downward, slowly upward (speech doesn't push it up)
            if db > -100 { noiseDB = db < noiseDB ? noiseDB * 0.9 + db * 0.1 : noiseDB + 0.02 }   // filled-in silence doesn't count
            // More lenient when replaying (10 dB above the noise floor, speech ends after 1.2 s): measured to miss not a single word while pushing only about 30% of the audio
            loudFrames.append(db > max(noiseDB + (isReplay ? 10 : 15), -60))
            if loudFrames.count > 6 { loudFrames.removeFirst() }
            if loudFrames.filter({ $0 }).count >= 4 { lastSpeechT = ft }
            let active = ft - lastSpeechT < (isReplay ? 1.2 : 0.8)
            if active {
                if !sending { startSending(at: ft) }
                emitFrame(frame, at: ft)
            } else {
                sending = false
                preRoll.append((ft, frame))
                if preRoll.count > 20 { preRoll.removeFirst() }   // keep only the last 0.4 s
            }
        }
    }

    /// Start sending: send the buffered preceding 0.4 s too, and note the anchor between server time and recording time
    private func startSending(at ft: Double) {
        sending = true
        let start = preRoll.first?.t ?? ft
        anchors.append((sentSeconds, start))
        for f in preRoll { pending.append(f.data); sentSeconds += 0.02 }
        preRoll = []
    }

    private func emitFrame(_ frame: Data, at t: Double) {
        if anchors.isEmpty { anchors.append((sentSeconds, t)) }
        pending.append(frame)
        sentSeconds += 0.02
    }

    /// Server time (position in the received audio) → recording time
    private func recordingTime(_ streamT: Double) -> Double {
        guard let a = anchors.last(where: { $0.stream <= streamT + 1e-6 }) ?? anchors.first else { return streamT + (firstAudioT ?? 0) }
        return a.rec + (streamT - a.stream)
    }

    /// Called when recording stops: send the remaining audio and commit, wait for the final result. Returns the transcript on success; nil on failure (the caller falls back to the batch API or local)
    func finish(timeout: Double = 3) async -> TranscriptOutput? {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.failure != nil || self.task == nil && self.firstAudioT == nil {
                    c.resume(); return
                }
                self.finishCont = c
                self.committed = true
                if self.connected { self.flush(final: true) }   // if not connected yet, it'll send the backlog and commit on connect
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    if self.finishCont != nil { self.failure = self.failure ?? Failure.timeout; self.resumeFinish() }
                }
            }
        }
        return queue.sync {
            stopped = true
            task?.cancel(with: .normalClosure, reason: nil)
            session.finishTasksAndInvalidate()
            guard failure == nil else { return nil }
            return TranscriptOutput(language: language, model: "cloud-" + Vendor.alias(provider.rawValue), prompt: nil,
                                    segments: segments.sorted { $0.start < $1.start })
        }
    }

    var error: Error? { queue.sync { failure } }
    /// For stats: the alias of the transcription provider actually used (c1 / c2, see Vendor)
    var providerName: String { queue.sync { Vendor.alias(provider.rawValue) } }
    /// Length of audio actually uploaded (s): billing goes by this
    var uploadedSeconds: Double { queue.sync { sentSeconds } }

    /// The result is no longer wanted (recording failed to start, saving failed): close the connection
    func cancel() {
        queue.sync { stopped = true; task?.cancel(with: .normalClosure, reason: nil) }
        session.invalidateAndCancel()
    }

    // MARK: Sending

    /// Send in 100 ms chunks; final: send everything that's left, with commit on the last chunk.
    /// With a backlog (buffered before the connection was up), send at most 5 chunks every 50 ms, ~10× speed: pushing too fast makes the server disconnect
    private func flush(final: Bool) {
        guard connected, let task else { return }
        var sent = 0
        while (pending.count >= chunkBytes || (final && !pending.isEmpty)) && sent < 5 {
            let n = min(chunkBytes, pending.count)
            let chunk = Data(pending.prefix(n))
            pending.removeFirst(n)
            send(task, chunk, commit: final && pending.isEmpty)
            sent += 1
        }
        if pending.count >= chunkBytes || (final && !pending.isEmpty) {
            if !flushScheduled {
                flushScheduled = true
                queue.asyncAfter(deadline: .now() + 0.05) { self.flushScheduled = false; self.flush(final: self.committed) }
            }
            return
        }
        // No audio left at all: send a very short chunk of silence with commit so the server gives the final result
        if final, !sentCommit { send(task, Data(count: 320), commit: true) }
    }

    private var sentCommit = false
    private var flushScheduled = false

    private func send(_ task: URLSessionWebSocketTask, _ data: Data, commit: Bool) {
        if commit { sentCommit = true }
        if provider == .soniox {
            task.send(.data(data)) { [weak self] err in if let err { self?.fail(err) } }
            // Ask the server to finalize all audio so far: the result ends with a <fin> marker
            if commit { sendJSON(task, ["type": "finalize"]) }
            return
        }
        let msg: [String: Any] = ["message_type": "input_audio_chunk", "audio_base_64": data.base64EncodedString(),
                                  "commit": commit, "sample_rate": 16_000]
        guard let json = try? JSONSerialization.data(withJSONObject: msg), let s = String(data: json, encoding: .utf8) else { return }
        task.send(.string(s)) { [weak self] err in if let err { self?.fail(err) } }
    }

    private func sendJSON(_ task: URLSessionWebSocketTask, _ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return }
        task.send(.string(s)) { [weak self] err in if let err { self?.fail(err) } }
    }

    /// When nobody speaks no audio is sent, so the connection can go a long time without data: keep it alive every 10 s (Soniox disconnects after 20 s without audio, so send keepalive; ElevenLabs: ping)
    private func keepAlive(_ t: URLSessionWebSocketTask) {
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.task === t, !self.gotFinal, self.failure == nil else { return }
            if self.provider == .soniox { if self.connected { self.sendJSON(t, ["type": "keepalive"]) } } else { t.sendPing { _ in } }
            self.keepAlive(t)
        }
    }

    /// Soniox: once connected, send this session's config first; only then can audio be sent.
    /// If the screen is being read for the shortcut press (screenContext): the config waits for that read, up to ScreenContext.configDeadline seconds after the press —
    /// audio in the meantime stays buffered and is sent right after the config, so nothing is lost; if it can't be read or isn't ready in time, the config is exactly as before
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        queue.async {
            if Transcriber.debug { print("[cloud] open", self.provider, webSocketTask === self.task) }
            guard self.provider == .soniox, webSocketTask === self.task else { return }
            let opened = CACurrentMediaTime()
            Self.awaitScreen(self.screenContext) { read in self.queue.async { self.sendConfig(webSocketTask, screen: read, opened: opened) } }
        }
    }

    /// Wait for the screen read from the key press, up to ScreenContext.configDeadline after the press; calls back once when done, at the deadline, or with no read (with no read, immediately with nil)
    static func awaitScreen(_ ctx: ScreenContextRead?, _ done: @escaping (ScreenContext.Read?) -> Void) {
        guard let ctx else { done(nil); return }
        DispatchQueue.global(qos: .userInitiated).async { done(ctx.wait(until: ctx.keyDown + ScreenContext.configDeadline)) }
    }

    /// Called on queue
    private func sendConfig(_ webSocketTask: URLSessionWebSocketTask, screen: ScreenContext.Read?, opened: CFTimeInterval) {
        guard webSocketTask === task, !stopped, failure == nil else { return }
        // Learned words still being tracked in the input box and not settled yet are left out for now (see Vocabulary)
        let vocabulary = Vocabulary.termsForRecognition
        let screenTerms = screen?.source == "none" ? [] : screen?.terms ?? []
        var config = Self.sonioxConfig(model: modelID, vocabulary: vocabulary, screen: screenTerms)
        for (k, v) in Self.debugSonioxConfig { if v is NSNull { config.removeValue(forKey: k) } else { config[k] = v } }
        // How many screen terms actually went out (the eval's --soniox replaces context entirely)
        let sent = Set(((config["context"] as? [String: Any])?["terms"] as? [String] ?? []).dropFirst(vocabulary.count))
        screenTermsSent = screenTerms.filter(sent.contains).count
        configWaitMs = Int((CACurrentMediaTime() - opened) * 1000)
        if Transcriber.debug { print("[cloud] config after \(configWaitMs ?? 0)ms, screen terms \(screenTermsSent)") }
        sendJSON(webSocketTask, config)
        connected = true
        flush(final: committed)
    }

    /// The stream config: the user's vocabulary first, on-screen terms from the key press after it (without screen terms it's exactly as before)
    static func sonioxConfig(model: String, vocabulary: [String], screen: [String]) -> [String: Any] {
        var config: [String: Any] = ["model": model, "audio_format": "pcm_s16le", "sample_rate": 16_000,
                                     "num_channels": 1, "enable_language_identification": true]
        // The user's custom vocabulary: recognition leans toward these words
        let terms = ScreenContext.merged(vocabulary: vocabulary, screen: screen)
        if !terms.isEmpty { config["context"] = ["terms": terms] }
        return config
    }

    // MARK: Receiving

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.queue.async { if !self.gotFinal { self.fail(e) } }
            case .success(let m):
                if case .string(let s) = m, let d = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    self.queue.async { self.handle(obj) }
                }
                self.receive(t)
            }
        }
    }

    private func handle(_ obj: [String: Any]) {
        if provider == .soniox { return handleSoniox(obj) }
        let type = obj["message_type"] as? String ?? ""
        switch type {
        case "session_started":
            connected = true
            flush(final: committed)
        case "committed_transcript_with_timestamps":
            addSegments(obj)
            if sentCommit && !gotFinal {
                // The message after commit is the final result; wait a moment in case one more VAD-split message is on its way
                gotFinal = true
                queue.asyncAfter(deadline: .now() + 0.08) { self.resumeFinish() }
            }
        case "partial_transcript", "committed_transcript":
            break
        default:
            // session_time_limit_exceeded (the provider's per-session time limit was reached) also counts as failure: after recording, replay everything with a new token rather than treating the truncated result as success.
            // Recordings are at most 60 minutes, so this rarely happens; switching tokens midway and continuing needs testing on ElevenLabs first
            if type.contains("error") || ["quota_exceeded", "rate_limited", "queue_overflow", "session_time_limit_exceeded",
                                          "chunk_size_exceeded", "transcriber_error", "commit_throttled"].contains(type) {
                fail(Failure.server("ElevenLabs", type + " " + ((obj["error"] as? String) ?? (obj["message"] as? String) ?? "")))
            } else if type == "insufficient_audio_activity", sentCommit {
                gotFinal = true          // the last stretch has no sound: no more results coming
                resumeFinish()
            }
        }
    }

    /// Soniox's replies: tokens with is_final are settled (they won't change); the rest are provisional and resent every time, so ignore them.
    /// After finalize, receiving <fin> means the result is complete
    private func handleSoniox(_ obj: [String: Any]) {
        if obj["error_code"] != nil || obj["error_type"] != nil {
            return fail(Failure.server("Soniox", "\(obj["error_type"] ?? obj["error_code"] ?? "") \(obj["error_message"] ?? "")"))
        }
        for tok in obj["tokens"] as? [[String: Any]] ?? [] {
            guard tok["is_final"] as? Bool == true, let text = tok["text"] as? String else { continue }
            if Self.keepDebugTokens { debugFinal.append(tok) }
            if text == "<fin>" {
                if sentCommit && !gotFinal {
                    gotFinal = true
                    addSonioxSegments()
                    resumeFinish()
                }
                continue
            }
            if text == "<end>" { continue }
            soniox.append(tok)
        }
    }

    /// Soniox's words come in small pieces (" pag" "e.", one piece per Chinese character, spaces as their own piece): join them back into words, then split sentences as for ElevenLabs
    private func addSonioxSegments() {
        func cjk(_ c: Character?) -> Bool {
            guard let v = c?.unicodeScalars.first?.value else { return false }
            return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v)
        }
        var words: [[String: Any]] = []
        var langs: [String: Int] = [:]
        for tok in soniox {
            let text = tok["text"] as? String ?? ""
            if let l = tok["language"] as? String { langs[l, default: 0] += 1 }
            // Tokens the recognizer is unsure of: note where their characters sit in the word (the pinyin backstop only changes spots containing them)
            let unsure = (tok["confidence"] as? Double).map { $0 < PinyinBackstop.unsureBelow } ?? false
            if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                confidenceCounts.tokens += 1
                if tok["confidence"] is Double { confidenceCounts.withConfidence += 1 }
                if unsure { confidenceCounts.unsureChars += text.filter { $0.isLetter || $0.isNumber }.count }
            }
            let start = (tok["start_ms"] as? Double).map { $0 / 1000 }, end = (tok["end_ms"] as? Double).map { $0 / 1000 }
            if text.trimmingCharacters(in: .whitespaces).isEmpty {
                if !words.isEmpty { words[words.count - 1]["text"] = (words[words.count - 1]["text"] as? String ?? "") + text }
                continue
            }
            /// Before this token is joined onto word i, that word already has base characters
            func markUnsure(_ i: Int, base: Int) {
                guard unsure else { return }
                let at = text.enumerated().filter { !$0.element.isWhitespace }.map { base + $0.offset }
                words[i]["unsureIdx"] = (words[i]["unsureIdx"] as? [Int] ?? []) + at
            }
            // Punctuation-only pieces ("，" "。") attach to the previous word and their time doesn't count (a comma given after a pause would otherwise be taken as the start of the next sentence)
            let punctuationOnly = !text.unicodeScalars.contains { CharacterSet.letters.union(.decimalDigits).contains($0) }
            if punctuationOnly, !words.isEmpty {
                words[words.count - 1]["text"] = (words[words.count - 1]["text"] as? String ?? "") + text
                continue
            }
            let prev = (words.last?["text"] as? String)?.trimmingCharacters(in: .whitespaces).last
            if words.isEmpty || text.hasPrefix(" ") || cjk(text.trimmingCharacters(in: .whitespaces).first) || cjk(prev) {
                var w: [String: Any] = ["text": text, "type": "word"]
                if let start { w["start"] = start }
                if let end { w["end"] = end }
                words.append(w)
                markUnsure(words.count - 1, base: 0)
            } else {
                let had = words[words.count - 1]["text"] as? String ?? ""
                words[words.count - 1]["text"] = had + text
                if let end { words[words.count - 1]["end"] = end }
                markUnsure(words.count - 1, base: had.count)
            }
        }
        if Transcriber.debug { print("[cloud] soniox final:", soniox.map { $0["text"] as? String ?? "" }.joined().prefix(300), "anchors:", anchors.count) }
        var obj: [String: Any] = ["words": words]
        if let l = langs.max(by: { $0.value < $1.value })?.key { obj["language_code"] = l }
        addSegments(obj)
    }

    /// For self-checks: a list of Soniox tokens (as the server sends them, with confidence) → split sentences
    static func segmentsForCheck(_ tokens: [[String: Any]]) -> [SpeechSegment] {
        let c = CloudTranscriber(t0: 0)
        defer { c.session.invalidateAndCancel() }
        return c.queue.sync {
            c.soniox = tokens
            c.addSonioxSegments()
            return c.segments
        }
    }

    /// One final result → split into sentences at sentence-ending punctuation, with this session's start added to the times
    private func addSegments(_ obj: [String: Any]) {
        if let l = obj["language_code"] as? String, !l.isEmpty { language = l }
        guard let words = obj["words"] as? [[String: Any]], !words.isEmpty else { return }

        var text = "", start: Double?, end = 0.0
        var unsure: [Int] = []   // positions in text of characters the recognizer is unsure of
        func emit() {
            defer { unsure = [] }
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // The whole sentence is just a filler ("呃......" "um"): drop it
            let bare = t.lowercased().unicodeScalars.filter { CharacterSet.letters.union(.decimalDigits).contains($0) }.map(String.init)
            let filler = !bare.isEmpty && (bare.allSatisfy { Transcriber.oneCharFillers.contains($0) }
                                           || ["um", "uh", "er", "erm", "hmm", "mm", "ah"].contains(bare.joined()))
            if let s = start, !bare.isEmpty, !filler {
                // Traditional → simplified only applies to Chinese: kanji in Japanese (with kana) must not be converted
                let japanese = (language ?? "").hasPrefix("ja") || t.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
                let final = japanese ? t : Transcriber.toSimplifiedIfNeeded(t)
                // Positions count in text with the leading whitespace removed; if traditional → simplified changed the length (rare), don't record them, and the backstop is skipped
                let lead = text.prefix { $0.isWhitespace || $0.isNewline }.count
                let at = unsure.map { $0 - lead }.filter { $0 >= 0 && $0 < t.count }
                segments.append(SpeechSegment(start: recordingTime(s), end: recordingTime(max(end, s)), text: final,
                                              unsure: at.isEmpty || final.count != t.count ? nil : at))
            }
            text = ""; start = nil
        }
        // Split sentences at sentence-ending punctuation, or where there's a pause of over 1 s between two words (the batch API returns one long block; punctuation alone would join speech separated by long gaps)
        let enders: Set<Character> = ["。", "！", "？", "!", "?"]
        for w in words {
            var piece = w["text"] as? String ?? ""
            let kind = w["type"] as? String ?? "word"
            var ws = w["start"] as? Double, we = w["end"] as? Double
            // Occasionally the previous sentence's period and the next sentence, said much later, get stuck together as one "word" (e.g. "。OK，OK。", its time spanning the silence in between):
            // the period goes with the previous sentence and we split here; if what's left is short but stretched out, the speech was most likely at the end of that span, so estimate a start time from its length
            var dropped = 0
            if kind == "word", let first = piece.first, enders.contains(first), piece.count > 1 {
                text += String(first)
                emit()
                piece.removeFirst()
                dropped = 1
            }
            if kind == "word", let a = ws, let b = we, b - a > 2 {
                let letters = piece.unicodeScalars.filter { CharacterSet.letters.union(.decimalDigits).contains($0) }.count
                ws = max(a, b - max(0.4, Double(letters) * 0.3))
            }
            if kind == "word", let s = ws, start != nil, s - end > 1.0 { emit() }
            let base = text.count
            text += piece
            unsure += (w["unsureIdx"] as? [Int] ?? []).map { $0 - dropped }.filter { $0 >= 0 }.map { base + $0 }
            if kind == "word" {
                if start == nil, let s = ws { start = s }
                if let e = we { end = e }
            }
            if let last = piece.trimmingCharacters(in: .whitespaces).last, enders.contains(last) || (last == "." && piece.count > 1) { emit() }
        }
        emit()
    }

    private func fail(_ e: Error) {
        queue.async {
            guard self.failure == nil, !self.gotFinal else { return }
            self.failure = e
            if Transcriber.debug { print("[cloud] failed:", e.localizedDescription) }
            self.resumeFinish()
        }
    }

    private func resumeFinish() {
        let c = finishCont
        finishCont = nil
        c?.resume()
    }

    // MARK: Tokens, batch API

    /// Temporary token: requested from our backend (the provider keys live only on the backend), which also says which provider and model to use.
    /// In development, with SONIOX_API_KEY / ELEVENLABS_API_KEY set, get it directly from the provider: SAYHERE_DIRECT=1 must be set too (not needed when an eval command names a provider).
    /// A key alone isn't enough: an app opened from a developer's terminal inherits the terminal's keys and would silently bypass the backend (this happened)
    static func token(recording: String? = nil) async throws -> (Provider, String, String, Int?) {
        var env = ProcessInfo.processInfo.environment
        if debugProvider == nil, env["SAYHERE_DIRECT"] != "1" { env["SONIOX_API_KEY"] = nil; env["ELEVENLABS_API_KEY"] = nil }
        // The eval named a provider (--cloud-stream --provider): use only that one. The backend only hands out ElevenLabs when Soniox errors, so a local key is needed
        if debugProvider == .elevenlabs, (env["ELEVENLABS_API_KEY"] ?? "").isEmpty {
            throw Failure.server("ElevenLabs", "--provider elevenlabs 需要环境变量 ELEVENLABS_API_KEY")
        }
        if debugProvider != .elevenlabs, let key = env["SONIOX_API_KEY"], !key.isEmpty {
            var req = URLRequest(url: URL(string: "https://api.soniox.com/v1/auth/temporary-api-key")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["usage_type": "transcribe_websocket", "expires_in_seconds": 60])
            let (d, r) = try await URLSession.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let t = obj["api_key"] as? String else { throw Failure.http("Soniox", code, String(data: d, encoding: .utf8) ?? "") }
            return (.soniox, t, defaultModel(.soniox), nil)
        }
        if debugProvider != .soniox, let key = env["ELEVENLABS_API_KEY"], !key.isEmpty {
            var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/single-use-token/realtime_scribe")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.setValue(key, forHTTPHeaderField: "xi-api-key")
            let (d, r) = try await URLSession.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let t = obj["token"] as? String else {
                throw Failure.http("ElevenLabs", code, String(data: d, encoding: .utf8) ?? "")
            }
            return (.elevenlabs, t, defaultModel(.elevenlabs), nil)
        }
        let r = try await Backend.sttToken(recording: recording)
        // Older backends don't return provider: back then there was only ElevenLabs
        let provider = r.provider.flatMap(Provider.init(rawValue:)) ?? .elevenlabs
        return (provider, r.token, r.model ?? defaultModel(provider), r.maxSeconds)
    }

    /// When the realtime connection had a problem midway: get a new token and replay the recorded audio.
    /// Only the parts with sound are pushed (silence skipped, times still line up); Soniox processes at roughly realtime speed, so however fast we push we wait for it to finish,
    /// and the wait is scaled to the length pushed: a 2-minute recording with 40 s of speech gives a result in about 40 s
    /// recording: this recording's ID (sent with the token request: the server meters trial words and clean-ups per recording, so the replay and re-transcriptions count as the same one)
    static func replay(audioURL: URL, recording: String? = nil) async throws -> TranscriptOutput {
        let samples = try await AudioLoader.loadSamples(from: audioURL)
        var pcm = samples.map { Int16(max(-1, min(1, $0)) * 32_767) }
        let data = Data(bytes: &pcm, count: pcm.count * 2)
        let c = CloudTranscriber(t0: 0)
        c.isReplay = true
        c.recordingID = recording
        c.start()
        let begin = CACurrentMediaTime()
        var i = 0
        while i < data.count {
            let n = min(3_200, data.count - i)
            c.appendPCM16(data.subdata(in: i..<(i + n)), at: Double(i / 2) / 16_000)
            i += n
            if c.error != nil { break }   // the connection already errored: stop pushing (a long recording takes minutes to push) and return with the error right below
            try await Task.sleep(nanoseconds: 12_500_000)
        }
        let pushed = CACurrentMediaTime() - begin
        let wait = max(6, c.uploadedSeconds - pushed + 6)
        if Transcriber.debug { print(String(format: "[replay] audio %.1fs, sent %.1fs, pushed in %.1fs, waiting up to %.1fs", Double(samples.count) / 16_000, c.uploadedSeconds, pushed, wait)) }
        guard let out = await c.finish(timeout: wait) else { throw c.error ?? Failure.timeout }
        return out
    }
}
