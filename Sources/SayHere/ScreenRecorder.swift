import AppKit
import AVFoundation
import CoreMedia
import QuartzCore
import ScreenCaptureKit
import CoreImage

/// 用 ScreenCaptureKit 录制一整块屏幕 + 麦克风，直接写入 mp4。
/// 多显示器时录制光标所在的那块屏幕（即用户点击顶栏图标 / 按快捷键时所在的屏幕）。
/// - macOS 15 起：ScreenCaptureKit 同时录麦克风，SCRecordingOutput 直接写 mp4。
/// - macOS 14：这两样都没有。画面照样从 SCStream 拿，麦克风用 AVCaptureSession 单独录，自己用 AVAssetWriter 合成 mp4
///   （见下面“macOS 14”一节）。两边的采样时间戳都是主机时钟，和 CACurrentMediaTime 是同一个钟，所以音画对得上。
///   调试：环境变量 SAYHERE_LEGACY_RECORDER=1 在新系统上也走这条路，方便在本机测。
final class ScreenRecorder: NSObject, SCStreamDelegate, SCStreamOutput, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var stream: SCStream?
    private var recordingOutput: AnyObject?   // SCRecordingOutput（macOS 15 才有，存成 AnyObject 免得整个类都要求 15）
    private let sampleQueue = DispatchQueue(label: "agentcapture.samples")
    // 续体会在 ScreenCaptureKit 的回调队列和我们的 Task 里被访问，用锁保护，避免重复 resume
    private let lock = NSLock()
    private var startCont: CheckedContinuation<Void, Error>?
    private var finishCont: CheckedContinuation<Void, Error>?
    private var stopRequested = false
    private var outputEnded = false        // 录制输出已经结束/失败（可能早于 stop() 调用）
    private var outputError: Error?

    /// 录制中途意外停止（屏幕休眠、显示器断开、权限被收回等）时回调，用于自动结束并保存
    var onUnexpectedStop: ((Error) -> Void)?

    /// 录制真正开始的时刻（CACurrentMediaTime），所有事件时间以此为 0 点。
    private(set) var t0: CFTimeInterval = 0
    /// 第一段麦克风采样到的时刻（CACurrentMediaTime）：按下快捷键到真正开始录到声音隔了多久（诊断）
    var firstAudioAt: CFTimeInterval? { lock.withLock { _firstAudioAt } }
    private var _firstAudioAt: CFTimeInterval?
    /// 被录制显示器在 CG 全局坐标（左上角原点，单位 point）中的范围。
    private(set) var displayBounds: CGRect = .zero
    /// 视频像素尺寸。
    private(set) var videoSize: CGSize = .zero
    /// 被录制显示器的名称（如“内建视网膜显示器”、外接显示器型号）。
    private(set) var displayName: String?

    /// 视频长边上限：给 Agent 看足够清晰，同时控制体积。
    var maxLongEdge: CGFloat = 1920

    /// - Parameter point: 用来选屏幕的点（CG 全局坐标）。传 nil 时用当前光标位置。
    func start(to url: URL, displayAt point: CGPoint? = nil) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let targetID = Self.displayID(at: point ?? CGEvent(source: nil)?.location ?? .zero) ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == targetID })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first else {
            throw NSError(domain: "SayHere", code: 1, userInfo: [NSLocalizedDescriptionKey: L.t("error.noDisplay")])
        }
        displayBounds = CGDisplayBounds(display.displayID)
        displayName = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }?.localizedName

        // 不录我们自己的提示层（激光笔、点击标记、底部胶囊、结果卡片——都浮在普通窗口之上）。
        // 主窗口、设置向导这些普通窗口（layer 0）照录：用户可能正指着 Say Here 自己的界面说话。
        // 按 App 排除，录制中才出现的提示层也会被排除；代价是录制中才打开的 Say Here 普通窗口也录不到
        let pid = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen }
        let filter = SCContentFilter(display: display, excludingApplications: await Self.ownApplication(content), exceptingWindows: ownWindows)
        let scale = CGFloat(filter.pointPixelScale)
        var w = filter.contentRect.width * scale
        var h = filter.contentRect.height * scale
        let longEdge = max(w, h)
        if longEdge > maxLongEdge {
            let k = maxLongEdge / longEdge
            w *= k; h *= k
        }
        // H.264 需要偶数尺寸
        let vw = Int(w) & ~1, vh = Int(h) & ~1
        videoSize = CGSize(width: vw, height: vh)

        let config = SCStreamConfiguration()
        config.width = vw
        config.height = vh
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.showsCursor = true
        config.capturesAudio = false          // 不录系统声音
        config.queueDepth = 6
        guard #available(macOS 15, *), !Self.forceLegacy else {
            try await startLegacy(filter: filter, config: config, url: url, width: vw, height: vh)
            return
        }
        config.captureMicrophone = true       // 录麦克风
        // 顶栏菜单 → 麦克风里选的设备（拔掉了就退回系统默认）
        if let mic = Self.microphoneID, AVCaptureDevice(uniqueID: mic) != nil { config.microphoneCaptureDeviceID = mic }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        // 挂上空的输出，避免 “stream output NOT found” 丢帧日志，也保证麦克风流被拉起
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue)

        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = url
        rc.outputFileType = .mp4
        rc.videoCodecType = .h264
        let output = SCRecordingOutput(configuration: rc, delegate: self)
        try stream.addRecordingOutput(output)

        self.stream = stream
        self.recordingOutput = output

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            self.lock.withLock { self.startCont = c }
            Task {
                do { try await stream.startCapture() } catch {
                    self.resumeStart(throwing: error)
                }
            }
        }
    }

    func stop() async throws {
        guard let stream else { return }
        if sampleQueue.sync(execute: { legacyWriter != nil }) {
            defer { self.stream = nil }
            lock.withLock { stopRequested = true }
            try? await stream.stopCapture()   // 中途意外停了的话这里会报错，不管它，照样把文件写完
            try await finishLegacy()
            return
        }
        defer { self.stream = nil; self.recordingOutput = nil }
        // 录制输出在停止前就已经结束/失败：不会再有“写完”回调，不能等它
        let (ended, endError) = lock.withLock { stopRequested = true; return (outputEnded, outputError) }
        if ended {
            try? await stream.stopCapture()
            if let endError { throw endError }
            return
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            self.lock.withLock { self.finishCont = c }
            Task {
                do { try await stream.stopCapture() } catch {
                    self.resumeFinish(throwing: error)
                }
            }
            // 兜底：10 秒还没收到“写完”回调就不再等
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self.resumeFinish(throwing: NSError(domain: "SayHere", code: 5,
                                                    userInfo: [NSLocalizedDescriptionKey: L.t("error.writeTimeout")]))
            }
        }
    }

    /// 包含该点的显示器
    /// 录音用的麦克风（AVCaptureDevice.uniqueID）；nil = 跟随系统默认
    static var microphoneID: String? {
        get { UserDefaults.standard.string(forKey: "microphoneID") }
        set { UserDefaults.standard.set(newValue, forKey: "microphoneID") }
    }

    /// 本 App 在 ScreenCaptureKit 里的身份，用来把自己的窗口排除在录屏之外（按 App 排除，之后新出现的窗口也会被排除）。
    /// 只有本 App 有窗口时它才在列表里——菜单栏图标在新版 macOS 里不算我们的窗口，
    /// 所以提示层要在开始录制之前建好（AppDelegate.startRecording）；透明窗口可能不算“在屏幕上”，找不到时再查全部窗口
    static func ownApplication(_ content: SCShareableContent) async -> [SCRunningApplication] {
        let pid = ProcessInfo.processInfo.processIdentifier
        if case let apps = content.applications.filter({ $0.processID == pid }), !apps.isEmpty { return apps }
        let all = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return all?.applications.filter { $0.processID == pid } ?? []
    }

    /// 将要录制的显示器（光标所在的那块）在 CG 全局坐标中的范围；与 start(to:displayAt:) 选屏规则一致
    static func displayBounds(at point: CGPoint?) -> CGRect {
        CGDisplayBounds(displayID(at: point ?? CGEvent(source: nil)?.location ?? .zero) ?? CGMainDisplayID())
    }

    static func displayID(at p: CGPoint) -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(p, UInt32(ids.count), &ids, &count) == .success, count > 0 else { return nil }
        return ids[0]
    }

    // MARK: - SCRecordingOutputDelegate（macOS 15，见文件末尾的扩展）

    fileprivate func recordingStarted() {
        t0 = CACurrentMediaTime()
        resumeStart(throwing: nil)
    }

    fileprivate func recordingFinished(_ error: Error?) {
        lock.withLock { outputEnded = true; outputError = error }
        if let error { resumeStart(throwing: error) }
        resumeFinish(throwing: error)
    }

    // MARK: - SCStreamDelegate / Output

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let unexpected = lock.withLock { !stopRequested && startCont == nil && !legacyStarting }   // 已在录制中、且不是我们要求停的
        resumeStart(throwing: error)
        resumeFinish(throwing: error)
        if unexpected { onUnexpectedStop?(error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen {
            // 只留最新一帧（画面没变时系统不发新帧，留着的就是当前画面）。录屏文件由 SCRecordingOutput 写，这里只给 LiveShots 截图用
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            lock.withLock { latestFrame = pb }
            if legacyWriter != nil { appendLegacyFrame(pb, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) }
            return
        }
        guard #available(macOS 15, *), type == .microphone else { return }
        handleMicrophone(sampleBuffer)
    }

    /// 麦克风的一段采样：给实时转写、算音量（macOS 15 来自 ScreenCaptureKit，macOS 14 来自 AVCaptureSession）
    private func handleMicrophone(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock { if _firstAudioAt == nil { _firstAudioAt = CACurrentMediaTime() } }
        onAudio?(sampleBuffer)
        guard let onLevel, let level = Self.level(sampleBuffer) else { return }
        // 约每 40 毫秒报一次这段时间里的最大音量
        let now = CACurrentMediaTime()
        levelPeak = max(levelPeak, level)
        if now - lastLevelEmit >= 0.04 {
            onLevel(levelPeak)
            levelPeak = 0
            lastLevelEmit = now
        }
    }

    private var latestFrame: CVPixelBuffer?
    // macOS 14 的写文件（只在 sampleQueue 上读写）
    fileprivate var legacyWriter: AVAssetWriter?
    fileprivate var legacyVideo: AVAssetWriterInput?
    fileprivate var legacyAudio: AVAssetWriterInput?
    fileprivate var legacyAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    fileprivate var legacyStart: CMTime?
    fileprivate var legacyLastVideo: CMTime?
    fileprivate var legacyClosed = false
    fileprivate var legacyMic: AVCaptureSession?
    fileprivate var legacyStarting = false   // macOS 14 还在 startCapture：这时停了算启动失败，不算录制中途意外停止（lock 保护）
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// 当前画面（录屏的分辨率，不含我们自己的窗口）：录制时截图用。马上拷成 CGImage，不长时间占着录屏的缓冲区
    func currentFrame() -> CGImage? {
        guard let pb = lock.withLock({ latestFrame }) else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        return ciContext.createCGImage(img, from: img.extent)
    }

    /// 麦克风的原始采样（在后台线程回调）：云端实时转写用
    var onAudio: ((CMSampleBuffer) -> Void)?
    /// 麦克风音量 0~1，约每 40 毫秒一次，在后台线程回调（底部胶囊的声波用）
    var onLevel: ((Double) -> Void)?
    private var levelPeak = 0.0
    private var lastLevelEmit = 0.0

    /// 一段音频的响度：均方根换成分贝，-55dB（安静）~ -15dB（大声说话）映射到 0~1
    static func level(_ sb: CMSampleBuffer) -> Double? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { return nil }
        var size = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0,
                                                                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                flags: 0, blockBufferOut: nil)
        guard size > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: size,
                                                                      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                      blockBufferOut: &block) == noErr else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        var sum = 0.0, n = 0
        for b in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = b.mData else { continue }
            if isFloat, asbd.mBitsPerChannel == 32 {
                let count = Int(b.mDataByteSize) / 4
                let p = data.bindMemory(to: Float.self, capacity: count)
                for i in 0..<count { let x = Double(p[i]); sum += x * x }
                n += count
            } else if asbd.mBitsPerChannel == 16 {
                let count = Int(b.mDataByteSize) / 2
                let p = data.bindMemory(to: Int16.self, capacity: count)
                for i in 0..<count { let x = Double(p[i]) / 32768; sum += x * x }
                n += count
            }
        }
        guard n > 0 else { return nil }
        let db = 10 * log10(sum / Double(n) + 1e-12)
        return min(1, max(0, (db + 55) / 40))
    }

    private func resumeStart(throwing error: Error?) {
        let c: CheckedContinuation<Void, Error>? = lock.withLock { defer { startCont = nil }; return startCont }
        guard let c else { return }
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    private func resumeFinish(throwing error: Error?) {
        let c: CheckedContinuation<Void, Error>? = lock.withLock { defer { finishCont = nil }; return finishCont }
        guard let c else { return }
        if let error { c.resume(throwing: error) } else { c.resume() }
    }
}

// MARK: - macOS 14：SCStream 的画面 + AVCaptureSession 的麦克风，AVAssetWriter 写 mp4

extension ScreenRecorder {
    /// 调试用：在 macOS 15 以上也走 macOS 14 这条路
    static var forceLegacy: Bool { ProcessInfo.processInfo.environment["SAYHERE_LEGACY_RECORDER"] == "1" }

    fileprivate func startLegacy(filter: SCContentFilter, config: SCStreamConfiguration, url: URL, width: Int, height: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000, AVVideoExpectedSourceFrameRateKey: 15,
                                              AVVideoMaxKeyFrameIntervalKey: 30],
        ])
        video.expectsMediaDataInRealTime = true
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000,
        ])
        audio.expectsMediaDataInRealTime = true
        guard writer.canAdd(video), writer.canAdd(audio) else { throw Self.legacyError(writer) }
        writer.add(video)
        writer.add(audio)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)

        // 麦克风：顶栏菜单 → 麦克风里选的设备（拔掉了就退回系统默认）
        guard let device = Self.microphoneID.flatMap({ AVCaptureDevice(uniqueID: $0) }) ?? AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "SayHere", code: 7, userInfo: [NSLocalizedDescriptionKey: L.t("error.noMicrophone")])
        }
        let mic = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard mic.canAddInput(input) else { throw NSError(domain: "SayHere", code: 7, userInfo: [NSLocalizedDescriptionKey: L.t("error.noMicrophone")]) }
        mic.addInput(input)
        let output = AVCaptureAudioDataOutput()
        // 统一成 48kHz 单声道 32 位浮点：写文件、实时转写的转换器都认
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        if mic.canAddOutput(output) { mic.addOutput(output) }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)

        guard writer.startWriting() else { throw Self.legacyError(writer) }
        // 文件的 0 点 = 录制的 0 点（主机时钟），之后来的画面和声音都按自己的时间戳放
        let start = CACurrentMediaTime()
        writer.startSession(atSourceTime: CMTime(seconds: start, preferredTimescale: 1_000_000_000))
        sampleQueue.sync {
            legacyWriter = writer; legacyVideo = video; legacyAudio = audio; legacyAdaptor = adaptor
            legacyStart = CMTime(seconds: start, preferredTimescale: 1_000_000_000); legacyLastVideo = nil; legacyClosed = false
        }
        legacyMic = mic
        self.stream = stream
        t0 = start
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { mic.startRunning(); c.resume() }   // startRunning 会卡住调用线程
        }
        lock.withLock { legacyStarting = true }
        defer { lock.withLock { legacyStarting = false } }
        do {
            try await stream.startCapture()
        } catch {
            mic.stopRunning()
            writer.cancelWriting()
            sampleQueue.sync { legacyWriter = nil; legacyVideo = nil; legacyAudio = nil; legacyAdaptor = nil; legacyClosed = true }
            legacyMic = nil
            self.stream = nil
            throw error
        }
    }

    /// 一帧画面（在 sampleQueue 上）
    fileprivate func appendLegacyFrame(_ pb: CVPixelBuffer, at pts: CMTime) {
        guard !legacyClosed, let video = legacyVideo, let adaptor = legacyAdaptor, let start = legacyStart,
              pts >= start, legacyLastVideo.map({ pts > $0 }) ?? true else { return }
        guard video.isReadyForMoreMediaData else { return }   // 编码跟不上：丢这一帧
        if adaptor.append(pb, withPresentationTime: pts) { legacyLastVideo = pts }
    }

    /// AVCaptureSession 送来的麦克风采样（在 sampleQueue 上）：写进文件，再交给实时转写、音量
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if !legacyClosed, let audio = legacyAudio, let start = legacyStart,
           CMSampleBufferGetPresentationTimeStamp(sampleBuffer) >= start, audio.isReadyForMoreMediaData {
            audio.append(sampleBuffer)
        }
        handleMicrophone(sampleBuffer)
    }

    /// 停止：最后一帧画面补到结束时刻（画面一直没变时系统不发新帧，不补的话视频比声音短），收尾写文件
    fileprivate func finishLegacy() async throws {
        legacyMic?.stopRunning()
        legacyMic = nil
        let end = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000_000)
        let writer: AVAssetWriter? = sampleQueue.sync {
            guard let writer = legacyWriter else { return nil }
            if let pb = lock.withLock({ latestFrame }), let video = legacyVideo, video.isReadyForMoreMediaData,
               let adaptor = legacyAdaptor, legacyLastVideo.map({ end > $0 }) ?? true {
                adaptor.append(pb, withPresentationTime: end)
            }
            legacyClosed = true
            legacyVideo?.markAsFinished()
            legacyAudio?.markAsFinished()
            writer.endSession(atSourceTime: end)
            legacyWriter = nil; legacyVideo = nil; legacyAudio = nil; legacyAdaptor = nil
            return writer
        }
        guard let writer else { return }
        await writer.finishWriting()
        if writer.status != .completed { throw Self.legacyError(writer) }
    }

    private static func legacyError(_ w: AVAssetWriter) -> Error {
        w.error ?? NSError(domain: "SayHere", code: 6, userInfo: [NSLocalizedDescriptionKey: L.t("error.writeTimeout")])
    }
}

@available(macOS 15, *)
extension ScreenRecorder: SCRecordingOutputDelegate {
    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) { recordingStarted() }
    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) { recordingFinished(nil) }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) { recordingFinished(error) }
}
