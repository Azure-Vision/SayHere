import AppKit
import AVFoundation
import CoreMedia
import QuartzCore
import ScreenCaptureKit
import CoreImage

/// Records a whole screen + the microphone with ScreenCaptureKit, writing straight to mp4.
/// With multiple displays it records the screen the pointer is on (the screen where the user clicked the menu bar icon / pressed the shortcut).
/// - macOS 15 and later: ScreenCaptureKit records the mic too, and SCRecordingOutput writes the mp4 directly.
/// - macOS 14: neither exists. Video still comes from SCStream, the mic is recorded separately with AVCaptureSession,
///   and we mux the mp4 ourselves with AVAssetWriter
///   (see the "macOS 14" section below). Both sides' sample timestamps use the host clock, the same clock as CACurrentMediaTime, so audio and video line up.
///   Debugging: the environment variable SAYHERE_LEGACY_RECORDER=1 takes this path on newer systems too, for local testing.
final class ScreenRecorder: NSObject, SCStreamDelegate, SCStreamOutput, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var stream: SCStream?
    private var recordingOutput: AnyObject?   // SCRecordingOutput (macOS 15 only; stored as AnyObject so the whole class doesn't require 15)
    private let sampleQueue = DispatchQueue(label: "agentcapture.samples")
    // The continuation is accessed from ScreenCaptureKit's callback queue and from our Task; a lock guards it to avoid resuming twice
    private let lock = NSLock()
    private var startCont: CheckedContinuation<Void, Error>?
    private var finishCont: CheckedContinuation<Void, Error>?
    private var stopRequested = false
    private var outputEnded = false        // recording output already finished/failed (possibly before stop() was called)
    private var outputError: Error?

    /// Called when recording stops unexpectedly midway (screen sleep, display disconnected, permission revoked, etc.), to end and save automatically
    var onUnexpectedStop: ((Error) -> Void)?

    /// The moment recording really started (CACurrentMediaTime); all event times are relative to it.
    private(set) var t0: CFTimeInterval = 0
    /// When the first mic samples arrived (CACurrentMediaTime): how long from pressing the shortcut until sound was actually being recorded (diagnostics)
    var firstAudioAt: CFTimeInterval? { lock.withLock { _firstAudioAt } }
    private var _firstAudioAt: CFTimeInterval?
    /// The recorded display's bounds in CG global coordinates (top-left origin, in points).
    private(set) var displayBounds: CGRect = .zero
    /// Video size in pixels.
    private(set) var videoSize: CGSize = .zero
    /// Name of the recorded display (e.g. "Built-in Retina Display", an external display's model).
    private(set) var displayName: String?

    /// Cap on the video's long edge: sharp enough for an agent to read, while keeping the size down.
    var maxLongEdge: CGFloat = 1920

    /// - Parameter point: the point used to choose the screen (CG global coordinates). nil uses the current pointer position.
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

        // Don't record our own overlays (laser pointer, click markers, the pill at the bottom, the result card: all float above normal windows).
        // Normal windows like the main window and setup assistant (layer 0) are recorded: the user may be pointing at Say Here's own UI while talking.
        // Excluded by app, so overlays that only appear during recording are excluded too; the cost is that normal Say Here windows opened during recording
        // aren't recorded either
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
        // H.264 needs even dimensions
        let vw = Int(w) & ~1, vh = Int(h) & ~1
        videoSize = CGSize(width: vw, height: vh)

        let config = SCStreamConfiguration()
        config.width = vw
        config.height = vh
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.showsCursor = true
        config.capturesAudio = false          // don't record system audio
        config.queueDepth = 6
        guard #available(macOS 15, *), !Self.forceLegacy else {
            try await startLegacy(filter: filter, config: config, url: url, width: vw, height: vh)
            return
        }
        config.captureMicrophone = true       // record the mic
        // The device chosen in the menu bar menu → Microphone (falls back to the system default if unplugged)
        if let mic = Self.microphoneID, AVCaptureDevice(uniqueID: mic) != nil { config.microphoneCaptureDeviceID = mic }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        // Attach an empty output to avoid the "stream output NOT found" dropped-frame logs, and to make sure the mic stream starts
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
            try? await stream.stopCapture()   // if it stopped unexpectedly midway this throws; ignore it and finish writing the file anyway
            try await finishLegacy()
            return
        }
        defer { self.stream = nil; self.recordingOutput = nil }
        // The recording output already finished/failed before stopping: no "finished writing" callback will come, so don't wait for it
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
            // Safety net: stop waiting if no "finished writing" callback arrives within 10 seconds
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self.resumeFinish(throwing: NSError(domain: "SayHere", code: 5,
                                                    userInfo: [NSLocalizedDescriptionKey: L.t("error.writeTimeout")]))
            }
        }
    }

    /// The display containing that point
    /// The mic used for recording (AVCaptureDevice.uniqueID); nil = follow the system default
    static var microphoneID: String? {
        get { UserDefaults.standard.string(forKey: "microphoneID") }
        set { UserDefaults.standard.set(newValue, forKey: "microphoneID") }
    }

    /// This app's identity in ScreenCaptureKit, used to exclude our own windows from the screen recording (excluded by app,
    /// so windows that appear later are excluded too).
    /// It's only in the list when this app has a window; the menu bar icon doesn't count as our window on newer macOS,
    /// so the overlays must be created before recording starts (AppDelegate.startRecording); transparent windows may not count as "on screen",
    /// so if not found, check all windows
    static func ownApplication(_ content: SCShareableContent) async -> [SCRunningApplication] {
        let pid = ProcessInfo.processInfo.processIdentifier
        if case let apps = content.applications.filter({ $0.processID == pid }), !apps.isEmpty { return apps }
        let all = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return all?.applications.filter { $0.processID == pid } ?? []
    }

    /// Bounds in CG global coordinates of the display about to be recorded (the one with the pointer); same screen choice as start(to:displayAt:)
    static func displayBounds(at point: CGPoint?) -> CGRect {
        CGDisplayBounds(displayID(at: point ?? CGEvent(source: nil)?.location ?? .zero) ?? CGMainDisplayID())
    }

    static func displayID(at p: CGPoint) -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(p, UInt32(ids.count), &ids, &count) == .success, count > 0 else { return nil }
        return ids[0]
    }

    // MARK: - SCRecordingOutputDelegate (macOS 15, see the extension at the end of the file)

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
        let unexpected = lock.withLock { !stopRequested && startCont == nil && !legacyStarting }   // already recording, and not a stop we asked for
        resumeStart(throwing: error)
        resumeFinish(throwing: error)
        if unexpected { onUnexpectedStop?(error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen {
            // Keep only the latest frame (the system sends no new frames while the picture doesn't change, so the kept one is the current picture).
            // SCRecordingOutput writes the recording file; this is only for LiveShots screenshots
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

    /// A chunk of mic samples: for live transcription and volume (from ScreenCaptureKit on macOS 15, from AVCaptureSession on macOS 14)
    private func handleMicrophone(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock { if _firstAudioAt == nil { _firstAudioAt = CACurrentMediaTime() } }
        onAudio?(sampleBuffer)
        guard let onLevel, let level = Self.level(sampleBuffer) else { return }
        // Report the peak volume over each ~40 ms
        let now = CACurrentMediaTime()
        levelPeak = max(levelPeak, level)
        if now - lastLevelEmit >= 0.04 {
            onLevel(levelPeak)
            levelPeak = 0
            lastLevelEmit = now
        }
    }

    private var latestFrame: CVPixelBuffer?
    // macOS 14 file writing (only read and written on sampleQueue)
    fileprivate var legacyWriter: AVAssetWriter?
    fileprivate var legacyVideo: AVAssetWriterInput?
    fileprivate var legacyAudio: AVAssetWriterInput?
    fileprivate var legacyAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    fileprivate var legacyStart: CMTime?
    fileprivate var legacyLastVideo: CMTime?
    fileprivate var legacyClosed = false
    fileprivate var legacyMic: AVCaptureSession?
    fileprivate var legacyStarting = false   // macOS 14 still in startCapture: stopping now counts as a failed start, not an unexpected stop mid-recording (guarded by lock)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// The current frame (at recording resolution, without our own windows): for screenshots while recording. Copied to a CGImage right away so the
    /// capture buffer isn't held for long
    func currentFrame() -> CGImage? {
        guard let pb = lock.withLock({ latestFrame }) else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        return ciContext.createCGImage(img, from: img.extent)
    }

    /// Raw mic samples (called back on a background thread): for cloud live transcription
    var onAudio: ((CMSampleBuffer) -> Void)?
    /// Mic volume 0~1, about every 40 ms, called back on a background thread (for the waveform in the pill at the bottom)
    var onLevel: ((Double) -> Void)?
    private var levelPeak = 0.0
    private var lastLevelEmit = 0.0

    /// Loudness of an audio chunk: RMS converted to decibels, -55dB (quiet) ~ -15dB (talking loudly) mapped to 0~1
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

// MARK: - macOS 14: SCStream video + AVCaptureSession mic, AVAssetWriter writes the mp4

extension ScreenRecorder {
    /// For debugging: take the macOS 14 path on macOS 15 and later too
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

        // Mic: the device chosen in the menu bar menu → Microphone (falls back to the system default if unplugged)
        guard let device = Self.microphoneID.flatMap({ AVCaptureDevice(uniqueID: $0) }) ?? AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "SayHere", code: 7, userInfo: [NSLocalizedDescriptionKey: L.t("error.noMicrophone")])
        }
        let mic = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard mic.canAddInput(input) else { throw NSError(domain: "SayHere", code: 7, userInfo: [NSLocalizedDescriptionKey: L.t("error.noMicrophone")]) }
        mic.addInput(input)
        let output = AVCaptureAudioDataOutput()
        // Normalize to 48kHz mono 32-bit float: understood by both the file writer and the live transcription converter
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        if mic.canAddOutput(output) { mic.addOutput(output) }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)

        guard writer.startWriting() else { throw Self.legacyError(writer) }
        // The file's time zero = recording's time zero (host clock); video and audio arriving later are placed by their own timestamps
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
            DispatchQueue.global(qos: .userInitiated).async { mic.startRunning(); c.resume() }   // startRunning blocks the calling thread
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

    /// One video frame (on sampleQueue)
    fileprivate func appendLegacyFrame(_ pb: CVPixelBuffer, at pts: CMTime) {
        guard !legacyClosed, let video = legacyVideo, let adaptor = legacyAdaptor, let start = legacyStart,
              pts >= start, legacyLastVideo.map({ pts > $0 }) ?? true else { return }
        guard video.isReadyForMoreMediaData else { return }   // encoder can't keep up: drop this frame
        if adaptor.append(pb, withPresentationTime: pts) { legacyLastVideo = pts }
    }

    /// Mic samples from AVCaptureSession (on sampleQueue): written to the file, then passed on to live transcription and volume
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if !legacyClosed, let audio = legacyAudio, let start = legacyStart,
           CMSampleBufferGetPresentationTimeStamp(sampleBuffer) >= start, audio.isReadyForMoreMediaData {
            audio.append(sampleBuffer)
        }
        handleMicrophone(sampleBuffer)
    }

    /// Stop: extend the last frame to the end time (the system sends no new frames while the picture doesn't change;
    /// without this the video would be shorter than the audio), then finish writing the file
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
