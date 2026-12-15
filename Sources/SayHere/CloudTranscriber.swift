import AVFoundation
import Foundation

/// 云端实时转写：录音时边说边传，停止后约 0.1 秒就拿到完整转写，带逐字时间戳。
/// 用哪家由后台决定（令牌接口返回 provider），两家都支持：
/// - Soniox stt-rt-v6（默认）：按连接时长计费。
/// - ElevenLabs Scribe v3 实时：按上传的音频计费。
///
/// 怎么连：
/// - 鉴权：App 不带任何 Key，每次录音向我们的后台（say.here/api/stt-token）要一个临时令牌，拿着它直连服务商。
/// - 音频：麦克风原始采样 → 16kHz 单声道 16 位 PCM，攒满 100 毫秒发一块（Soniox 直接发二进制；ElevenLabs 要 base64 放在 JSON 里）。
///   连接还没建好时先缓存，建好后补发；不能一下子猛推，会被服务端断开（queue_overflow）。
/// - 时间：服务端的时间从本次会话收到的第一块音频算起；记下这块音频在录制时间轴上的位置，加回去。
/// - 停止：发完剩下的音频，要求服务端把结果定下来（Soniox 发 finalize；ElevenLabs 最后一块带 commit），等最终结果（最多 3 秒），然后关掉连接。
///   中途出错（断网、额度用完…）就拿新令牌把录好的音频约 8 倍速重推一遍，再不行用本地 Whisper。
final class CloudTranscriber: NSObject, URLSessionWebSocketDelegate {
    /// 转写方式：cloud（默认，有 Key 时）/ local（本地 Whisper，离线、语音不出这台电脑）
    static var mode: String {
        get { UserDefaults.standard.string(forKey: "transcriptionMode") ?? "cloud" }
        set { UserDefaults.standard.set(newValue, forKey: "transcriptionMode") }
    }
    /// 选了云端、而且后台给用（登录了、试用或 Pro，见 Account / CloudGate）。Free 时改用本机转写，不改用户的选择：付了款就回到云端
    static var available: Bool { mode == "cloud" && CloudGate.allowed }

    enum Provider: String { case soniox, elevenlabs }
    static func defaultModel(_ p: Provider) -> String { p == .soniox ? "stt-rt-v6" : "scribe_v3_live" }

    /// 只给评测用（--cloud-stream --soniox '<json>'）：合并进 Soniox 的会话配置，值为 null 的键删掉。App 里永远是空的
    nonisolated(unsafe) static var debugSonioxConfig: [String: Any] = [:]
    nonisolated(unsafe) static var keepDebugTokens = false   // --cloud-stream --tokens
    /// 只给评测用（--cloud-stream --provider soniox|elevenlabs）：只用这一家。nil = 和 App 一样由后台决定
    nonisolated(unsafe) static var debugProvider: Provider?

    enum Failure: LocalizedError {
        case http(String, Int, String), server(String, String), timeout
        var errorDescription: String? {
            switch self {
            // 不写是哪家（见 Vendor）；服务器返回的原文里带的名字也换掉
            case .http(_, let c, let m): return "Cloud transcription \(c): " + Vendor.scrub(String(m.prefix(200)))
            case .server(_, let m): return "Cloud transcription: " + Vendor.scrub(String(m.prefix(200)))
            case .timeout: return "Cloud transcription timed out"
            }
        }
    }

    /// 录制的 0 点（CACurrentMediaTime）。可以先建连接、录制真正开始后再设
    var t0: CFTimeInterval
    /// 这段录制的编号（要令牌时带给后台，见 Backend.sttToken）
    var recordingID: String?
    private let queue = DispatchQueue(label: "sayhere.cloudstt")
    private var _maxSeconds: Int?
    /// 这次连接最多能录多少秒（后台随转写令牌给的；还没拿到令牌、或者备用服务商没给时是 nil：按 60 分钟算，见 RecordingLimit）
    var maxSeconds: Int? { queue.sync { _maxSeconds } }
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    /// 按下快捷键时开始的读屏（start 之前设）：开流的配置等它，见 didOpen
    var screenContext: ScreenContextRead?
    /// 配置里放了几个屏幕上的词、连上之后配置等了多久（毫秒，没连上是 nil）。只在 queue 上写，录完读
    private var screenTermsSent = 0
    private var configWaitMs: Int?
    var screenStats: (sent: Int, configWaitMs: Int?) { queue.sync { (screenTermsSent, configWaitMs) } }
    /// 这次连的服务商用不用得上屏幕词（只有 Soniox 有 context；ElevenLabs 只在 Soniox 出错时才给）
    var usesScreenContext: Bool { queue.sync { provider == .soniox } }
    private var connected = false
    private let converter = PCM16Converter()
    private var pending = Data()                   // 还没发出去的 PCM
    private var firstAudioT: Double?               // 本次会话第一块音频在录制时间轴上的时间（秒）
    private var stopped = false                       // 已经 cancel / finish：令牌晚到也不要再建连接（会话已失效，建连接会崩溃）
    private var provider = Provider.soniox
    private var modelID = ""
    private var soniox: [[String: Any]] = []          // Soniox 定下来的词（结束时一起切句）
    /// 调试（--cloud-stream --tokens）：Soniox 定下来的 token 原样，包括开了 endpoint detection 时的 <end>
    private var debugFinal: [[String: Any]] = []
    var finalTokens: [[String: Any]] { queue.sync { debugFinal } }
    /// 切句时数的：带置信度的 token 有几个、标成没把握的字有几个（写进 .diag.json：字段改名了兜底会悄悄不做，这里能看出来）
    private var confidenceCounts = (tokens: 0, withConfidence: 0, unsureChars: 0)
    var confidenceStats: (tokens: Int, withConfidence: Int, unsureChars: Int) { queue.sync { confidenceCounts } }
    private var segments: [SpeechSegment] = []
    private var language: String?
    private var failure: Error?
    private var committed = false                  // 已经发了最后一块（commit）
    private var gotFinal = false
    private var finishCont: CheckedContinuation<Void, Never>?
    private let chunkBytes = 3_200                 // 100 毫秒

    init(t0: CFTimeInterval) {
        self.t0 = t0
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    /// 开始录制时调用：换令牌、建连接（不等它，期间的音频先缓存）
    func start() {
        Task {
            do {
                let (provider, token, model, maxSeconds) = try await Self.token(recording: recordingID)
                queue.sync { self._maxSeconds = maxSeconds }
                if provider == .soniox {
                    // Soniox：令牌放在请求头里；连上后先发配置（见 didOpen），再发音频。
                    // 不传语言提示：实测自动识别最好（提示了“中文、英文”，中英混说反而更容易错）
                    var req = URLRequest(url: URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!)
                    req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                    let t: URLSessionWebSocketTask? = queue.sync {
                        guard !self.stopped else { return nil }
                        let t = self.session.webSocketTask(with: req)
                        // 实时：不跳过静音（跳过时偶尔把词首吃掉，比如 Vercel 认成 Verso）；重推：跳过，见 replay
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
                             // 静音 0.7 秒就切一句（默认 1.5 秒）：句子更短，和鼠标操作对得更准
                             URLQueryItem(name: "vad_silence_threshold_secs", value: "0.7"),
                             URLQueryItem(name: "token", value: token)]
                // 用户只选了一种说话语言：直接告诉服务端；选了几种或没选：自动识别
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

    /// 每个麦克风采样缓冲（在录屏的采样队列上调用）：转成 16kHz PCM 攒起来，连上了就按 100 毫秒一块发出去
    func append(_ sb: CMSampleBuffer) {
        guard let pcm = converter.convert(sb) else { return }
        appendPCM16(pcm, at: PCM16Converter.recordingTime(sb, t0: t0))
    }

    /// 16kHz 单声道 16 位 PCM；at：这段音频开头在录制时间轴上的时间（秒）。调试时可以直接喂
    func appendPCM16(_ pcm: Data, at t: Double) {
        queue.async {
            if self.firstAudioT == nil { self.firstAudioT = max(0, t) }
            self.gate(pcm, at: max(0, t))
            self.flush(final: false)
        }
    }

    // MARK: 只传说话的部分（ElevenLabs 省钱：按传上去的音频时长计费；一边比划一边说时，大半时间没在说话）

    /// 本机先判断有没有人在说话：音量比环境底噪高 15 dB 以上、并且最近 6 帧（120 毫秒）里至少 4 帧都这么响才算说话——
    /// 点鼠标、敲键盘这类短促的声音只有一两帧，不算（底噪自动跟着环境走，麦克风声音小也能判断）。
    /// 说话时连同前 0.4 秒一起发，停了之后再多发 0.8 秒（不切掉开头和尾音）；其余的静音不发。
    /// 服务端的时间是“收到的音频”的时间，跳过静音后就和录制时间对不上了：每段开始时记一个对应点，换算回去
    private var frameCarry = Data()
    private var carryT = 0.0
    private var noiseDB = -60.0
    private var lastSpeechT = -10.0
    private var loudFrames: [Bool] = []
    private var preRoll: [(t: Double, data: Data)] = []
    private var sending = false
    private var sentSeconds = 0.0                       // 已经放进待发队列的音频时长（服务端时间）
    private var anchors: [(stream: Double, rec: Double)] = []
    private let frameBytes = 640                        // 20 毫秒
    /// 只在 ElevenLabs 时跳过静音（按上传的音频计费）。Soniox 按连接时长计费，跳过静音省不了钱，还少了上下文，所以照常全发。
    /// 用哪家要等令牌回来才知道，在那之前先按跳过处理（缓存着开头 0.4 秒，切换时补上）
    var skipSilence = true
    /// 整段重推（实时连接出了问题之后）：只推有声音的部分
    var isReplay = false
    private var highPass = HighPass()

    private func gate(_ pcm: Data, at t: Double) {
        if frameCarry.isEmpty {
            carryT = t
        } else {
            // 中途丢了一段麦克风音频（换蓝牙耳机等）：补上静音，后面的时间才对得上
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
                if !sending { startSending(at: ft) }   // 刚从“跳过静音”切换过来：补上缓存的开头，记对应点
                emitFrame(frame, at: ft)
                continue
            }
            // 音量（dBFS）
            var sum = 0.0
            frame.withUnsafeBytes { raw in
                // 滤掉低频嗡嗡声再算音量（见 HighPass）
                for v in raw.bindMemory(to: Int16.self) { let x = Double(highPass.process(Float(v) / 32_768)); sum += x * x }
            }
            let db = 10 * log10(sum / Double(frameBytes / 2) + 1e-12)
            // 底噪：往下跟得快，往上跟得慢（说话时不会被抬上去）
            if db > -100 { noiseDB = db < noiseDB ? noiseDB * 0.9 + db * 0.1 : noiseDB + 0.02 }   // 补的静音不算
            // 重推时宽松一些（比底噪响 10 dB、停 1.2 秒才算说完）：实测这样一个字都不漏，也只推约三成的音频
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
                if preRoll.count > 20 { preRoll.removeFirst() }   // 只留最近 0.4 秒
            }
        }
    }

    /// 开始发送：连同缓存的前 0.4 秒一起发，记下服务端时间和录制时间的对应点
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

    /// 服务端时间（收到的音频里的位置）→ 录制时间
    private func recordingTime(_ streamT: Double) -> Double {
        guard let a = anchors.last(where: { $0.stream <= streamT + 1e-6 }) ?? anchors.first else { return streamT + (firstAudioT ?? 0) }
        return a.rec + (streamT - a.stream)
    }

    /// 停止录制时调用：发出剩下的音频并 commit，等最终结果。成功返回转写；失败返回 nil（调用方改用批量接口或本地）
    func finish(timeout: Double = 3) async -> TranscriptOutput? {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.failure != nil || self.task == nil && self.firstAudioT == nil {
                    c.resume(); return
                }
                self.finishCont = c
                self.committed = true
                if self.connected { self.flush(final: true) }   // 没连上的话，连上时会补发并 commit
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
    /// 统计用：实际用的转写服务商的代号（c1 / c2，见 Vendor）
    var providerName: String { queue.sync { Vendor.alias(provider.rawValue) } }
    /// 实际传上去的音频时长（秒）：计费按这个
    var uploadedSeconds: Double { queue.sync { sentSeconds } }

    /// 不要结果了（录制没开始成功、保存失败）：关掉连接
    func cancel() {
        queue.sync { stopped = true; task?.cancel(with: .normalClosure, reason: nil) }
        session.invalidateAndCancel()
    }

    // MARK: 发送

    /// 按 100 毫秒一块发出去；final：把剩下的全发出去，最后一块带 commit。
    /// 积压多时（连接建好前缓存的）每 50 毫秒最多发 5 块，约 10 倍速——推太快服务端会断开连接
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
        // 刚好没有剩余音频：发一块很短的静音带 commit，让服务端给出最后的结果
        if final, !sentCommit { send(task, Data(count: 320), commit: true) }
    }

    private var sentCommit = false
    private var flushScheduled = false

    private func send(_ task: URLSessionWebSocketTask, _ data: Data, commit: Bool) {
        if commit { sentCommit = true }
        if provider == .soniox {
            task.send(.data(data)) { [weak self] err in if let err { self?.fail(err) } }
            // 要求把到目前为止的音频都定下来：结果末尾会带一个 <fin> 标记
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

    /// 不说话时不发音频，连接上会很久没有数据：每 10 秒保持一下连接（Soniox 20 秒没音频就断开，要发 keepalive；ElevenLabs 发 ping）
    private func keepAlive(_ t: URLSessionWebSocketTask) {
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.task === t, !self.gotFinal, self.failure == nil else { return }
            if self.provider == .soniox { if self.connected { self.sendJSON(t, ["type": "keepalive"]) } } else { t.sendPing { _ in } }
            self.keepAlive(t)
        }
    }

    /// Soniox：连上后先发本次会话的配置，之后才能发音频。
    /// 按下快捷键时在读屏（screenContext）：配置等它读完，最多等到按下后 ScreenContext.configDeadline 秒——
    /// 这期间的音频照旧缓存着，发完配置一起补发，一点不丢；读不到、来不及的，配置和以前一模一样
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        queue.async {
            if Transcriber.debug { print("[cloud] open", self.provider, webSocketTask === self.task) }
            guard self.provider == .soniox, webSocketTask === self.task else { return }
            let opened = CACurrentMediaTime()
            Self.awaitScreen(self.screenContext) { read in self.queue.async { self.sendConfig(webSocketTask, screen: read, opened: opened) } }
        }
    }

    /// 等按下时的读屏，最多到按下后 ScreenContext.configDeadline；读完、到点或者没有读屏都回调一次（没有读屏时当场回调 nil）
    static func awaitScreen(_ ctx: ScreenContextRead?, _ done: @escaping (ScreenContext.Read?) -> Void) {
        guard let ctx else { done(nil); return }
        DispatchQueue.global(qos: .userInitiated).async { done(ctx.wait(until: ctx.keyDown + ScreenContext.configDeadline)) }
    }

    /// 在 queue 上调
    private func sendConfig(_ webSocketTask: URLSessionWebSocketTask, screen: ScreenContext.Read?, opened: CFTimeInterval) {
        guard webSocketTask === task, !stopped, failure == nil else { return }
        // 输入框还在跟踪、还没定下来的学到的词先不带（见 Vocabulary）
        let vocabulary = Vocabulary.termsForRecognition
        let screenTerms = screen?.source == "none" ? [] : screen?.terms ?? []
        var config = Self.sonioxConfig(model: modelID, vocabulary: vocabulary, screen: screenTerms)
        for (k, v) in Self.debugSonioxConfig { if v is NSNull { config.removeValue(forKey: k) } else { config[k] = v } }
        // 实际发出去的里面有几个屏幕词（评测的 --soniox 会整个换掉 context）
        let sent = Set(((config["context"] as? [String: Any])?["terms"] as? [String] ?? []).dropFirst(vocabulary.count))
        screenTermsSent = screenTerms.filter(sent.contains).count
        configWaitMs = Int((CACurrentMediaTime() - opened) * 1000)
        if Transcriber.debug { print("[cloud] config after \(configWaitMs ?? 0)ms, screen terms \(screenTermsSent)") }
        sendJSON(webSocketTask, config)
        connected = true
        flush(final: committed)
    }

    /// 开流的配置：用户词表在前，按下时屏幕上的词接在后面（没有屏幕词时和以前一模一样）
    static func sonioxConfig(model: String, vocabulary: [String], screen: [String]) -> [String: Any] {
        var config: [String: Any] = ["model": model, "audio_format": "pcm_s16le", "sample_rate": 16_000,
                                     "num_channels": 1, "enable_language_identification": true]
        // 用户自定义词表：识别时往这些词上靠
        let terms = ScreenContext.merged(vocabulary: vocabulary, screen: screen)
        if !terms.isEmpty { config["context"] = ["terms": terms] }
        return config
    }

    // MARK: 接收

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
                // commit 之后的这一条就是最后的结果；稍等一下，万一还有一条 VAD 切出来的在路上
                gotFinal = true
                queue.asyncAfter(deadline: .now() + 0.08) { self.resumeFinish() }
            }
        case "partial_transcript", "committed_transcript":
            break
        default:
            // session_time_limit_exceeded（服务商一次会话的时长到了）也当失败：录完用新令牌整段重推，不把截断的结果当成功。
            // 录音最长 60 分钟，一般碰不到；中途换令牌续接要在 ElevenLabs 上实测过再做
            if type.contains("error") || ["quota_exceeded", "rate_limited", "queue_overflow", "session_time_limit_exceeded",
                                          "chunk_size_exceeded", "transcriber_error", "commit_throttled"].contains(type) {
                fail(Failure.server("ElevenLabs", type + " " + ((obj["error"] as? String) ?? (obj["message"] as? String) ?? "")))
            } else if type == "insufficient_audio_activity", sentCommit {
                gotFinal = true          // 最后一段没有声音：没有更多结果了
                resumeFinish()
            }
        }
    }

    /// Soniox 的回复：tokens 里 is_final 的是定下来的（以后不会再变），其余是临时的、每次都会重发，不用管。
    /// finalize 之后收到 <fin> 就是全部结果了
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

    /// Soniox 的词是拆开的小片（“ pag”“e.”、中文一个字一片、空格单独一片）：先拼回词，再和 ElevenLabs 一样切句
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
            // 识别器没把握的 token：记下它的字在词里的位置（拼音兜底只换含这些字的地方）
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
            /// 这个 token 拼进第 i 个词之前，那个词已经有 base 个字
            func markUnsure(_ i: Int, base: Int) {
                guard unsure else { return }
                let at = text.enumerated().filter { !$0.element.isWhitespace }.map { base + $0.offset }
                words[i]["unsureIdx"] = (words[i]["unsureIdx"] as? [Int] ?? []) + at
            }
            // 只有标点的片段（“，”“。”）跟在前一个词后面，时间不算（停顿后才给出的逗号会被当成下一句的开头）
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

    /// 自检用：一串 Soniox 的 token（和服务端发来的一样，带 confidence）→ 切好的句子
    static func segmentsForCheck(_ tokens: [[String: Any]]) -> [SpeechSegment] {
        let c = CloudTranscriber(t0: 0)
        defer { c.session.invalidateAndCancel() }
        return c.queue.sync {
            c.soniox = tokens
            c.addSonioxSegments()
            return c.segments
        }
    }

    /// 一条最终结果 → 按句末标点切成句子，时间加上本次会话的起点
    private func addSegments(_ obj: [String: Any]) {
        if let l = obj["language_code"] as? String, !l.isEmpty { language = l }
        guard let words = obj["words"] as? [[String: Any]], !words.isEmpty else { return }

        var text = "", start: Double?, end = 0.0
        var unsure: [Int] = []   // 识别器没把握的字在 text 里的位置
        func emit() {
            defer { unsure = [] }
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // 整句只是语气词（“呃......”“um”）：不要
            let bare = t.lowercased().unicodeScalars.filter { CharacterSet.letters.union(.decimalDigits).contains($0) }.map(String.init)
            let filler = !bare.isEmpty && (bare.allSatisfy { Transcriber.oneCharFillers.contains($0) }
                                           || ["um", "uh", "er", "erm", "hmm", "mm", "ah"].contains(bare.joined()))
            if let s = start, !bare.isEmpty, !filler {
                // 繁转简只用于中文：日文（含假名）的汉字不能转
                let japanese = (language ?? "").hasPrefix("ja") || t.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
                let final = japanese ? t : Transcriber.toSimplifiedIfNeeded(t)
                // 位置按去掉开头空白后的 text 算；繁转简改了字数（极少）就不记，兜底不做
                let lead = text.prefix { $0.isWhitespace || $0.isNewline }.count
                let at = unsure.map { $0 - lead }.filter { $0 >= 0 && $0 < t.count }
                segments.append(SpeechSegment(start: recordingTime(s), end: recordingTime(max(end, s)), text: final,
                                              unsure: at.isEmpty || final.count != t.count ? nil : at))
            }
            text = ""; start = nil
        }
        // 切句：句末标点处，或者两个词之间停了 1 秒以上（批量接口一整段返回，只靠标点会把隔了很久的话连在一起）
        let enders: Set<Character> = ["。", "！", "？", "!", "?"]
        for w in words {
            var piece = w["text"] as? String ?? ""
            let kind = w["type"] as? String ?? "word"
            var ws = w["start"] as? Double, we = w["end"] as? Double
            // 偶尔会把上一句的句号和隔了很久才说的下一句粘成一个“词”（如 “。OK，OK。”，时间横跨中间的静音）：
            // 句号归上一句、在这里断开；剩下的如果短却拖得很长，说话多半在这段时间的最后，按字数估一个开始时间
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

    // MARK: 令牌、批量接口

    /// 临时令牌：向我们的后台要（服务商的 Key 只在后台），后台同时告诉用哪家、哪个模型。
    /// 开发时设了环境变量 SONIOX_API_KEY / ELEVENLABS_API_KEY 就直接向服务商换：要同时设 SAYHERE_DIRECT=1（评测命令指定了服务商时不用）。
    /// 只有 Key 不算：从开发者终端 open 起来的 App 会继承终端里的 Key，悄悄绕开后台（遇到过）
    static func token(recording: String? = nil) async throws -> (Provider, String, String, Int?) {
        var env = ProcessInfo.processInfo.environment
        if debugProvider == nil, env["SAYHERE_DIRECT"] != "1" { env["SONIOX_API_KEY"] = nil; env["ELEVENLABS_API_KEY"] = nil }
        // 评测指定了服务商（--cloud-stream --provider）：只走这一家。ElevenLabs 后台只在 Soniox 出错时才给，所以要本机的 Key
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
        // 老版本后台不返回 provider：那时只有 ElevenLabs
        let provider = r.provider.flatMap(Provider.init(rawValue:)) ?? .elevenlabs
        return (provider, r.token, r.model ?? defaultModel(provider), r.maxSeconds)
    }

    /// 实时连接中途出了问题时：拿新令牌，把录好的音频重推一遍。
    /// 只推有声音的部分（静音跳过，时间对得上）；Soniox 大约按实时速度处理，推得再快也要等它处理完，
    /// 所以等结果的时间按推上去的时长算：2 分钟的录音里说了 40 秒话，约 40 秒出结果
    /// recording：这段录制的编号（要令牌时带上：后台按录制算试用字数，重推、重新转写都算同一段，不会多扣）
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
            if c.error != nil { break }   // 连接已经出错：不再接着推（长录音要推好几分钟），下面马上带着错误返回
            try await Task.sleep(nanoseconds: 12_500_000)
        }
        let pushed = CACurrentMediaTime() - begin
        let wait = max(6, c.uploadedSeconds - pushed + 6)
        if Transcriber.debug { print(String(format: "[replay] audio %.1fs, sent %.1fs, pushed in %.1fs, waiting up to %.1fs", Double(samples.count) / 16_000, c.uploadedSeconds, pushed, wait)) }
        guard let out = await c.finish(timeout: wait) else { throw c.error ?? Failure.timeout }
        return out
    }
}
