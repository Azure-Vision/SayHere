import AVFoundation

/// 把任意音视频文件（mp4 / m4a / wav …）的音轨解码成 Whisper 需要的 16kHz 单声道 Float32 采样。
/// 不走 WhisperKit 自带的文件读取：它读 AAC/m4a 时会出现时长和语言识别错误。
enum AudioLoader {
    static let sampleRate: Double = 16_000

    static func loadSamples(from url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "SayHere", code: 3, userInfo: [NSLocalizedDescriptionKey: L.t("error.audioTrack")])
        }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            chunk.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            samples.append(contentsOf: chunk)
        }
        if reader.status == .failed { throw reader.error ?? NSError(domain: "SayHere", code: 4) }
        return samples
    }
}

/// 判断有没有人说话前先滤掉 200 Hz 以下：风扇、空调、电源的嗡嗡声几乎都在低频，不滤的话说话只比底噪响一两分贝，
/// 按音量就分不出来（实测一段录音底噪 -31 dBFS 全在 100 Hz 以下，300–3000 Hz 里说话比底噪响 20 dB）。
/// 只用来算音量，送去转写的还是原始音频。二阶巴特沃斯高通，16 kHz
struct HighPass {
    private let b0, b1, b2, a1, a2: Float
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    init(cutoff: Float = 200, sampleRate: Float = 16_000) {
        let w = 2 * Float.pi * cutoff / sampleRate, c = cos(w), alpha = sin(w) / (2 * 0.7071)
        let a0 = 1 + alpha
        b0 = (1 + c) / 2 / a0; b1 = -(1 + c) / a0; b2 = (1 + c) / 2 / a0
        a1 = -2 * c / a0; a2 = (1 - alpha) / a0
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }

    static func filtered(_ samples: [Float]) -> [Float] {
        var f = HighPass()
        return samples.map { f.process($0) }
    }
}

/// 简单的能量检测：找出“有人在说话”的区间，用于语言识别和过滤静音处的幻觉。
struct VoiceActivity {
    let frameSize = 480                 // 30ms @16kHz
    private(set) var voiced: [Bool] = []
    private(set) var rms: [Float] = []
    let sampleRate = AudioLoader.sampleRate

    /// noiseFloor：已知的环境底噪（RMS）。边录边转时每段很短、可能几乎全是说话，段内自己估的底噪会偏高，用整场录音跟踪到的底噪
    init(samples: [Float], noiseFloor: Float? = nil) {
        let n = samples.count / frameSize
        guard n > 0 else { return }
        var rms = [Float](repeating: 0, count: n)
        let samples = HighPass.filtered(samples)   // 去掉低频嗡嗡声再算音量
        samples.withUnsafeBufferPointer { p in
            for i in 0..<n {
                var sum: Float = 0
                for j in (i * frameSize)..<((i + 1) * frameSize) { sum += p[j] * p[j] }
                rms[i] = (sum / Float(frameSize)).squareRoot()
            }
        }
        self.rms = rms
        let floor = min(rms.sorted()[n / 10], noiseFloor ?? .infinity)   // 第 10 百分位作为底噪
        let threshold = max(floor * 3, 0.004)             // 约 -48 dBFS 以上才算有声
        var v = rms.map { $0 > threshold }
        // 前后各延长 ~200ms，避免把字头字尾切掉
        let hang = 7
        var out = v
        for i in 0..<n where v[i] {
            for k in max(0, i - hang)...min(n - 1, i + hang) { out[k] = true }
        }
        v = out
        voiced = v
    }

    /// [start, end) 区间里有声帧的比例
    func voicedFraction(start: Double, end: Double) -> Double {
        guard !voiced.isEmpty else { return 1 }
        let a = max(0, Int(start * sampleRate) / frameSize)
        let b = min(voiced.count, Int(end * sampleRate) / frameSize)
        guard b > a else { return 0 }
        return Double(voiced[a..<b].filter { $0 }.count) / Double(b - a)
    }

    /// 合并后的有声区间（秒）
    func intervals() -> [[Double]] {
        var out: [[Double]] = []
        var startIdx: Int? = nil
        for (i, v) in (voiced + [false]).enumerated() {
            if v, startIdx == nil { startIdx = i }
            if !v, let s = startIdx {
                out.append([Double(s * frameSize) / sampleRate, Double(i * frameSize) / sampleRate])
                startIdx = nil
            }
        }
        return out
    }

    /// 把片段起止吸附到区间内实际有声的范围（Whisper 的句级时间戳常把前后静音也包进去）
    func snap(start: Double, end: Double) -> (Double, Double) {
        guard !voiced.isEmpty else { return (start, end) }
        let a = max(0, Int(start * sampleRate) / frameSize)
        let b = min(voiced.count, Int(end * sampleRate) / frameSize)
        guard b > a, var first = voiced[a..<b].firstIndex(of: true), let last = voiced[a..<b].lastIndex(of: true) else { return (start, end) }
        // 区间开头那段有声如果是从上一句延续过来的（尾音），跳过它，从下一段有声开始
        if first == a, a > 0, voiced[a - 1], let gap = voiced[a..<b].firstIndex(of: false),
           let next = voiced[gap..<b].firstIndex(of: true) {
            first = next
        }
        return (Double(first * frameSize) / sampleRate, Double((last + 1) * frameSize) / sampleRate)
    }

    /// 建议的增益：把说话部分的音量拉到约 -20 dBFS（配合 normalize 里的软限幅压住点击声等尖峰）。
    /// 麦克风录得偏小时（实测笔记本麦克风常在 -50 dB 左右），Whisper 会把整段判成“无语音”，输出空结果。
    func suggestedGain() -> Float {
        let speechRMS = zip(rms, voiced).filter { $0.1 }.map { $0.0 }.sorted()
        guard !speechRMS.isEmpty else { return 1 }
        let median = speechRMS[speechRMS.count / 2]
        guard median > 0 else { return 1 }
        return max(1, min(0.1 / median, 60))
    }

    /// 放大 + 软限幅（tanh）：小信号近似线性放大，尖峰平滑压到 ±1 以内
    static func normalize(_ samples: [Float], gain: Float) -> [Float] {
        guard gain > 1.05 else { return samples }
        return samples.map { tanhf($0 * gain) }
    }

    /// 只保留有声部分拼接起来（用于语言识别）
    func voicedSamples(_ samples: [Float], maxSeconds: Double) -> [Float] {
        var out: [Float] = []
        let limit = Int(maxSeconds * sampleRate)
        for (i, isVoiced) in voiced.enumerated() where isVoiced {
            out.append(contentsOf: samples[(i * frameSize)..<((i + 1) * frameSize)])
            if out.count >= limit { break }
        }
        return out
    }
}

/// 麦克风采样缓冲 → 16kHz 单声道 16 位 PCM（云端实时转写、本地边录边转共用）
final class PCM16Converter {
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    func convert(_ sb: CMSampleBuffer) -> Data? {
        guard let desc = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return nil }
        var asbd = asbdPtr.pointee
        guard let inFormat = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return nil }
        inBuf.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames), into: inBuf.mutableAudioBufferList) == noErr else { return nil }
        if converter == nil || converter!.inputFormat != inFormat { converter = AVAudioConverter(from: inFormat, to: outFormat) }
        guard let converter,
              let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(frames) * 16_000 / inFormat.sampleRate) + 64) else { return nil }
        var used = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return inBuf
        }
        guard err == nil, let p = outBuf.int16ChannelData?[0], outBuf.frameLength > 0 else { return nil }
        return Data(bytes: p, count: Int(outBuf.frameLength) * 2)
    }

    /// 采样缓冲在录制时间轴上的起点（秒）：采样时间戳和 CACurrentMediaTime 是同一个时钟；对不上（差太多）就用收到的时刻
    static func recordingTime(_ sb: CMSampleBuffer, t0: CFTimeInterval) -> Double {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds, now = CACurrentMediaTime()
        return (pts.isFinite && abs(pts - now) < 5 ? pts : now) - t0
    }
}
