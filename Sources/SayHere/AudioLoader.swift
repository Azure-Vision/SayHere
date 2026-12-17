import AVFoundation

/// Decodes the audio track of any audio/video file (mp4 / m4a / wav …) into the 16kHz mono Float32 samples Whisper needs.
/// Doesn't use WhisperKit's own file reading: it gets duration and language detection wrong on AAC/m4a.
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

/// Filter out everything below 200 Hz before deciding whether someone is speaking: fan, AC and power hum is almost all low-frequency;
/// unfiltered, speech is only
/// a dB or two louder than the noise floor and volume can't tell them apart (measured on one recording:
/// noise floor -31 dBFS all below 100 Hz, speech 20 dB above it in 300–3000 Hz).
/// Only used for computing volume; transcription still gets the original audio. Second-order Butterworth high-pass, 16 kHz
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

/// Simple energy detection: finds the stretches where "someone is speaking", for language detection and filtering hallucinations in silence.
struct VoiceActivity {
    let frameSize = 480                 // 30ms @16kHz
    private(set) var voiced: [Bool] = []
    private(set) var rms: [Float] = []
    let sampleRate = AudioLoader.sampleRate

    /// noiseFloor: a known ambient noise floor (RMS). When transcribing while recording, each chunk is short and may be almost all speech,
    /// so a floor estimated within the chunk runs high; use the floor tracked over the whole recording
    init(samples: [Float], noiseFloor: Float? = nil) {
        let n = samples.count / frameSize
        guard n > 0 else { return }
        var rms = [Float](repeating: 0, count: n)
        let samples = HighPass.filtered(samples)   // Remove low-frequency hum before computing volume
        samples.withUnsafeBufferPointer { p in
            for i in 0..<n {
                var sum: Float = 0
                for j in (i * frameSize)..<((i + 1) * frameSize) { sum += p[j] * p[j] }
                rms[i] = (sum / Float(frameSize)).squareRoot()
            }
        }
        self.rms = rms
        let floor = min(rms.sorted()[n / 10], noiseFloor ?? .infinity)   // 10th percentile as the noise floor
        let threshold = max(floor * 3, 0.004)             // Only above about -48 dBFS counts as sound
        var v = rms.map { $0 > threshold }
        // Extend ~200ms on each side so word starts and ends aren't cut off
        let hang = 7
        var out = v
        for i in 0..<n where v[i] {
            for k in max(0, i - hang)...min(n - 1, i + hang) { out[k] = true }
        }
        v = out
        voiced = v
    }

    /// Fraction of voiced frames in [start, end)
    func voicedFraction(start: Double, end: Double) -> Double {
        guard !voiced.isEmpty else { return 1 }
        let a = max(0, Int(start * sampleRate) / frameSize)
        let b = min(voiced.count, Int(end * sampleRate) / frameSize)
        guard b > a else { return 0 }
        return Double(voiced[a..<b].filter { $0 }.count) / Double(b - a)
    }

    /// Merged voiced intervals (seconds)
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

    /// Snap a segment's start and end to the actually voiced part of the interval (Whisper's sentence timestamps often include the silence around it)
    func snap(start: Double, end: Double) -> (Double, Double) {
        guard !voiced.isEmpty else { return (start, end) }
        let a = max(0, Int(start * sampleRate) / frameSize)
        let b = min(voiced.count, Int(end * sampleRate) / frameSize)
        guard b > a, var first = voiced[a..<b].firstIndex(of: true), let last = voiced[a..<b].lastIndex(of: true) else { return (start, end) }
        // If the voiced part at the start of the interval carries over from the previous sentence (its tail), skip it and start at the next voiced part
        if first == a, a > 0, voiced[a - 1], let gap = voiced[a..<b].firstIndex(of: false),
           let next = voiced[gap..<b].firstIndex(of: true) {
            first = next
        }
        return (Double(first * frameSize) / sampleRate, Double((last + 1) * frameSize) / sampleRate)
    }

    /// Suggested gain: brings the speech up to about -20 dBFS (with the soft limiter in normalize holding down spikes like clicks).
    /// When the mic records too quietly (laptop mics are often around -50 dB in tests), Whisper judges the whole thing "no speech" and outputs nothing.
    func suggestedGain() -> Float {
        let speechRMS = zip(rms, voiced).filter { $0.1 }.map { $0.0 }.sorted()
        guard !speechRMS.isEmpty else { return 1 }
        let median = speechRMS[speechRMS.count / 2]
        guard median > 0 else { return 1 }
        return max(1, min(0.1 / median, 60))
    }

    /// Amplify + soft-limit (tanh): small signals are amplified almost linearly, spikes are smoothly squeezed within ±1
    static func normalize(_ samples: [Float], gain: Float) -> [Float] {
        guard gain > 1.05 else { return samples }
        return samples.map { tanhf($0 * gain) }
    }

    /// Keep only the voiced parts, joined together (for language detection)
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

/// Mic sample buffer → 16kHz mono 16-bit PCM (shared by cloud live transcription and local transcribe-while-recording)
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

    /// Start of the sample buffer on the recording timeline (seconds): the sample timestamp and CACurrentMediaTime use the same clock;
    /// if they don't match (too far apart), use the time it arrived
    static func recordingTime(_ sb: CMSampleBuffer, t0: CFTimeInterval) -> Double {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds, now = CACurrentMediaTime()
        return (pts.isFinite && abs(pts - now) < 5 ? pts : now) - t0
    }
}
