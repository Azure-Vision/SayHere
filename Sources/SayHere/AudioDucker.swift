import AudioToolbox
import CoreAudio
import Foundation

/// Turns other apps' sound (background music, videos) down or mutes it while recording, and restores it afterwards.
/// How: change the volume of the system default output device (the menu bar volume slider); no extra permission needed, every app gets quieter together.
/// - Start: play the "click" cue first, then 0.1 s later fade the volume to 1/4 of the original over 0.25 s ("Mute" mutes outright).
/// - "Auto" (the default): only now check where the sound comes out (OutputRoute). Speakers (built-in, display, external) leak into the mic and get
///   transcribed too, so mute; headphones don't leak, so turning down is enough (just less noisy). Decided per recording;
///   switch to headphones midway and the next one follows.
/// - End / cancel: restore the original volume right away, then play the end cue.
/// - If you changed the volume or pressed mute yourself during the recording: don't change it back, yours wins.
/// - The original volume is saved in preferences before turning down; if the app quits or crashes midway, it's restored by the same rules at next launch.
/// - No other app playing sound (macOS 14.2+ can check per process), or the output device has no volume control (some HDMI displays, USB audio
///   interfaces), or it's already muted / at volume 0: do nothing.
/// - After restoring, read it back to verify; if it didn't take, try twice more (some USB audio interfaces report success but don't actually change).
@MainActor
final class AudioDucker {
    enum Mode: String, CaseIterable { case auto, off, lower, mute }

    static let shared = AudioDucker()

    /// Settings → Shortcuts & Recording → "Other sounds while recording", default Auto (mute on speakers, turn down on headphones).
    /// Only stored once chosen in Settings; unset means the default. It used to default to turning down:
    /// long-time users who never touched it move to Auto too, those who picked one keep it
    static var mode: Mode {
        get { mode(stored: UserDefaults.standard.string(forKey: "duckOtherAudio")) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "duckOtherAudio") }
    }

    /// Value stored in preferences → mode (unset or unrecognized means the default, Auto)
    static func mode(stored: String?) -> Mode { stored.flatMap(Mode.init(rawValue:)) ?? .auto }

    /// Fraction of the original volume to turn down to
    static let lowerFactor: Float = 0.25
    private static let fadeSeconds = 0.25
    private static let savedKey = "duckSaved"
    /// How close the read-back volume must be to what we set to count as "nobody touched it" (one volume key step is 1/16 ≈ 0.06)
    private static let tolerance: Float = 0.03

    /// State saved when turning down. uid rather than device ID: device IDs change after a restart
    private struct Saved: Codable {
        var uid: String
        var original: Float   // the original volume
        var current: Float    // the last volume set (as read back)
        var muted: Bool       // whether we pressed mute
    }

    private var saved: Saved?
    private var pending: DispatchWorkItem?
    private var ramp: Timer?

    /// Device gone at restore time (headphones / dock unplugged mid-recording, Bluetooth headphones died, or headphones not yet connected at launch after a crash):
    /// save it and restore by the same rules when it comes back; give up after 7 days. It used to be dropped,
    /// leaving that device turned down (muted on speakers in Auto) for good, since macOS remembers each device's last volume
    private static let laterKey = "duckRestoreLater"
    private static let laterDays: Double = 7
    private struct Later: Codable { var saved: Saved; var at: Double }
    private var devicesListener: AudioObjectPropertyListenerBlock?
    /// Recording in progress (after duck, before restore, whether or not this one actually turned anything down):
    /// leave devices waiting for restore alone meanwhile.
    /// Plug in a dock mid-recording and its speakers come back still muted from last time and become the default output;
    /// unmuting now would record the speakers for the rest. Look again at restore
    private var active = false

    /// Called when recording starts (after the cue): wait a moment before turning down so the "click" isn't quieted;
    /// a very short recording (a quick fn tap) is restored before it's turned down, as if nothing happened
    func duck(after delay: TimeInterval = 0.1) {
        cancelPending()
        active = true
        guard Self.mode != .off, saved == nil, Self.load() == nil else { return }
        let mode = Self.mode
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.apply(mode) } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// Called when recording ends, is cancelled, or the app quits; also once at launch (in case last time didn't get to restore)
    func restore() {
        cancelPending()
        active = false
        ramp?.invalidate(); ramp = nil
        guard let s = saved ?? Self.load() else { restoreLater(); return }
        saved = nil
        UserDefaults.standard.removeObject(forKey: Self.savedKey)
        // Device unplugged / disconnected, or the volume can't be read: save it until it comes back
        if let dev = Output.device(uid: s.uid), Self.undo(s, on: dev) != .unreadable {} else { keepForLater(s) }
        restoreLater()
    }

    private enum Undo { case restored, changed, unreadable }

    /// Restore one device: unmute if still muted; restore the volume if nobody touched it. changed: the user changed it (theirs wins);
    /// unreadable: can't read volume / mute, keep the record for next time
    private static func undo(_ s: Saved, on dev: AudioObjectID) -> Undo {
        if s.muted {
            guard let muted = Output.isMuted(dev) else { return .unreadable }
            guard muted else { return .changed }
            retry { Output.setMuted(dev, false); return Output.isMuted(dev) == false }
            return .restored
        }
        // Volume was changed: the user's wins. Only the mute key was pressed: leave it muted but still restore the volume (otherwise unmuting leaves it at 1/4)
        guard let v = Output.volume(dev) else { return .unreadable }
        guard abs(v - s.current) <= tolerance else { return .changed }
        retry { Output.setVolume(dev, s.original); return Output.volume(dev).map { abs($0 - s.original) <= tolerance } ?? true }
        return .restored
    }

    /// Older records for the same device are kept too (it came back, recorded again before restoring, and disconnected again): restore newest to oldest;
    /// each step only applies if nobody touched the volume in between
    private func keepForLater(_ s: Saved) {
        var list = Self.loadLater()
        list.append(Later(saved: s, at: Date().timeIntervalSince1970))
        Self.storeLater(Array(list.suffix(20)))
        watchDevices(true)
    }

    /// Devices that weren't restored before: restore them once they're back, drop expired ones. Checked at launch, on every restore,
    /// and when the device list changes (plugged in / connected). Not while recording (see active)
    func restoreLater() {
        guard !active else { return }
        let list = Self.loadLater()
        guard !list.isEmpty else { watchDevices(false); return }
        let now = Date().timeIntervalSince1970
        var keep: [Later] = []
        // Records for the same device form a chain: if a newer one didn't apply (device gone, unreadable), leave all older ones as they are;
        // if the user changed the volume, the older ones are void
        var stopped: [String: Undo] = [:]
        for l in list.reversed() where now - l.at < Self.laterDays * 86_400 {
            let uid = l.saved.uid
            if let s = stopped[uid] {
                if s == .unreadable { keep.insert(l, at: 0) }
                continue
            }
            guard let dev = Output.device(uid: uid) else { stopped[uid] = .unreadable; keep.insert(l, at: 0); continue }
            switch Self.undo(l.saved, on: dev) {
            case .restored: break
            case .changed: stopped[uid] = .changed
            case .unreadable: stopped[uid] = .unreadable; keep.insert(l, at: 0)
            }
        }
        Self.storeLater(keep)
        watchDevices(!keep.isEmpty)
    }

    private static func loadLater() -> [Later] {
        UserDefaults.standard.data(forKey: laterKey).flatMap { try? JSONDecoder().decode([Later].self, from: $0) } ?? []
    }

    private static func storeLater(_ list: [Later]) {
        if list.isEmpty { UserDefaults.standard.removeObject(forKey: laterKey); return }
        if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: laterKey) }
    }

    /// While devices are waiting for restore, listen for device list changes (headphones plugged in, Bluetooth connected); stop when none are left
    private func watchDevices(_ on: Bool) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        if on, devicesListener == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                // Right after a device appears its volume and mute may not be ready (Bluetooth headphones switch profiles once more on connect): wait 3 s before looking
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { MainActor.assumeIsolated { self?.restoreLater() } }
            }
            if AudioObjectAddPropertyListenerBlock(system, &addr, DispatchQueue.main, block) == noErr { devicesListener = block }
        } else if !on, let block = devicesListener {
            AudioObjectRemovePropertyListenerBlock(system, &addr, DispatchQueue.main, block)
            devicesListener = nil
        }
    }

    /// After setting, read back to check it took; if not, retry after 50 ms, at most 3 times
    private static func retry(_ attempt: () -> Bool) {
        for i in 0..<3 {
            if attempt() { return }
            if i < 2 { usleep(50_000) }
        }
        Diag.log("SayHere AudioDucker: restore didn't take effect")
    }

    private func cancelPending() {
        pending?.cancel(); pending = nil
    }

    private func apply(_ mode: Mode, onlyIfPlaying: Bool = true) {
        pending = nil
        guard mode != .off, let dev = Output.defaultDevice(), let uid = Output.uid(dev), Output.isMuted(dev) != true else { return }
        // Leave it alone when no other app is playing sound: nothing to turn down, and it avoids glitches from changing the volume
        if onlyIfPlaying, Output.othersPlaying() == false { return }
        // Auto: mute on speakers, turn down on headphones (decided right here: the output device at the moment recording starts counts)
        let mode = mode == .auto ? Self.autoMode(for: dev) : mode
        let v = Output.volume(dev)
        if mode == .mute, Output.canSetMute(dev), Output.setMuted(dev, true) {
            remember(Saved(uid: uid, original: v ?? 0, current: v ?? 0, muted: true))
            return
        }
        // Turn down; in "Mute" mode on a device that can't mute, fade to 0
        guard let v, v > 0.01, Output.canSetVolume(dev) else { return }
        let target = mode == .mute ? 0 : max(0.01, v * Self.lowerFactor)
        remember(Saved(uid: uid, original: v, current: v, muted: false))
        fade(dev, from: v, to: target)
    }

    private func remember(_ s: Saved) {
        saved = s
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: Self.savedKey) }
    }

    private static func load() -> Saved? {
        UserDefaults.standard.data(forKey: savedKey).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    /// Fade down over 0.25 s in 10 steps; read back and record the actual volume each step (some devices only have a few levels: set 0.3, read back 0.31)
    private func fade(_ dev: AudioObjectID, from: Float, to: Float) {
        let steps = 10
        var i = 0
        ramp?.invalidate()
        let t = Timer(timeInterval: Self.fadeSeconds / Double(steps), repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, var s = self.saved else { timer.invalidate(); return }
                // The user changed the volume during the fade: stop and leave it alone
                if let now = Output.volume(dev), abs(now - s.current) > Self.tolerance { timer.invalidate(); self.ramp = nil; return }
                i += 1
                let x = Float(i) / Float(steps)
                _ = Output.setVolume(dev, from + (to - from) * x)
                s.current = Output.volume(dev) ?? s.current
                self.remember(s)
                if i >= steps { timer.invalidate(); self.ramp = nil }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        ramp = t
    }

    /// Which mode Auto actually uses this time: turn down on headphones, mute otherwise (speakers, unsure)
    private static func autoMode(for dev: AudioObjectID) -> Mode {
        OutputRoute.classify(OutputRoute.describe(dev, mic: recordingMic())).route == .headphones ? .lower : .mute
    }

    /// The mic used for recording: the one chosen in Settings (falls back to the system default if unplugged, same as ScreenRecorder)
    private static func recordingMic() -> AudioObjectID? {
        ScreenRecorder.microphoneID.flatMap { Output.device(uid: $0) } ?? Output.defaultInputDevice()
    }
}

/// Where the sound comes out: speakers (built-in, display, external) leak into the mic, headphones don't. "Auto" uses this to choose mute or turn down.
/// Rules (classify, a pure function; `SayHere --duck-route-check` checks it case by case against made-up devices):
/// 1. Data source says headphones ('hdpn': headphones in the Mac's own headphone jack; on Intel it's the same "Built-in Output" with a different
///    data source, on Apple silicon a separate "External Headphones" device) → headphones;
///    says internal speaker ('ispk') → speakers, whatever the transport (a display with a mic counts as speakers too)
/// 2. The Mac's own output, but neither data source (line out 'lnot', unreadable) → speakers
/// 3. Bluetooth / Bluetooth LE → headphones (AirPods and the like). Bluetooth speakers are also treated as headphones and only turned down:
///    telling them apart means reading the Bluetooth device class (IOBluetooth),
///    which needs Bluetooth permission and shows a prompt; not worth it for this. Speaker users can pin "Mute" in Settings
/// 4. HDMI / DisplayPort (displays, TVs), AirPlay → speakers
/// 5. Everything else (USB, Thunderbolt, PCI, virtual, aggregate, unknown): output is the same device as the recording mic (a headset) → headphones,
///    otherwise → speakers
/// When unsure, always speakers: users complain about speaker sound getting recorded; muting headphones a bit more costs nothing
enum OutputRoute: Equatable {
    case speakers, headphones

    /// What the decision needs (read from CoreAudio, made up directly in the self-check)
    struct Device {
        var transport: UInt32      // kAudioDevicePropertyTransportType, e.g. kAudioDeviceTransportTypeUSB
        var dataSource: UInt32?    // kAudioDevicePropertyDataSource (output), nil if none
        var sameAsMic: Bool        // whether it's the same device as the recording mic (a headset)
    }

    static let headphoneSource = fourCC("hdpn"), speakerSource = fourCC("ispk")

    /// The result and the reason (the reason is only printed by the self-check)
    static func classify(_ d: Device) -> (route: OutputRoute, reason: String) {
        if d.dataSource == headphoneSource { return (.headphones, "数据源是耳机") }
        if d.dataSource == speakerSource { return (.speakers, "数据源是内置扬声器") }
        switch d.transport {
        case kAudioDeviceTransportTypeBuiltIn: return (.speakers, "Mac 自带的输出，不是耳机孔")
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return (.headphones, "蓝牙，当耳机")
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return (.speakers, "显示器 / 电视")
        case kAudioDeviceTransportTypeAirPlay: return (.speakers, "AirPlay")
        default: return d.sameAsMic ? (.headphones, "和麦克风是同一个设备（耳麦）") : (.speakers, "和麦克风不是同一个设备")
        }
    }

    /// Read what the decision needs from a real device. mic: the mic used for recording
    static func describe(_ dev: AudioObjectID, mic: AudioObjectID?) -> Device {
        var source = Output.dataSource(dev)
        // On Apple silicon "External Headphones" is a separate device; if the data source can't be read, recognize it by its UID
        if source == nil, Output.uid(dev) == "BuiltInHeadphoneOutputDevice" { source = headphoneSource }
        return Device(transport: Output.transport(dev) ?? 0, dataSource: source, sameAsMic: mic == dev)
    }

    static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    /// For printing: 'usb ' → usb, 0 → unknown
    static func name(_ code: UInt32?) -> String {
        guard let code else { return "—" }
        if code == 0 { return "不明" }
        let s = String(bytes: (0..<4).map { UInt8(truncatingIfNeeded: code >> (24 - 8 * $0)) }, encoding: .ascii) ?? "?"
        return s.trimmingCharacters(in: .whitespaces)
    }
}

/// Volume and mute of the system default output device (CoreAudio)
private enum Output {
    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultDevice() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    static func uid(_ dev: AudioObjectID) -> String? {
        var addr = address(kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    static func device(uid: String) -> AudioObjectID? {
        allDevices().first { Self.uid($0) == uid }
    }

    static func allDevices() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    /// System default input device (used when recording has no mic chosen)
    static func defaultInputDevice() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal)
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    /// Transport: built-in, USB, Bluetooth, HDMI… (kAudioDeviceTransportType…)
    static func transport(_ dev: AudioObjectID) -> UInt32? { uint32(dev, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) }

    /// Current data source on the output side: 'ispk' internal speaker, 'hdpn' headphones… nil for devices without one
    static func dataSource(_ dev: AudioObjectID) -> UInt32? { uint32(dev, kAudioDevicePropertyDataSource) }

    /// Whether it has output channels (when listing devices, only those that can play sound)
    static func hasOutput(_ dev: AudioObjectID) -> Bool {
        var addr = address(kAudioDevicePropertyStreams)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr && size > 0
    }

    static func name(_ dev: AudioObjectID) -> String? {
        var addr = address(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    private static func uint32(_ dev: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) -> UInt32? {
        var addr = address(selector, scope)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        var v = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func volume(_ dev: AudioObjectID) -> Float? {
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func canSetVolume(_ dev: AudioObjectID) -> Bool { settable(dev, kAudioHardwareServiceDeviceProperty_VirtualMainVolume) }

    @discardableResult
    static func setVolume(_ dev: AudioObjectID, _ value: Float) -> Bool {
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var v = Float32(min(1, max(0, value)))
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }

    static func isMuted(_ dev: AudioObjectID) -> Bool? {
        var addr = address(kAudioDevicePropertyMute)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        var m = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &m) == noErr else { return nil }
        return m != 0
    }

    static func canSetMute(_ dev: AudioObjectID) -> Bool { settable(dev, kAudioDevicePropertyMute) }

    @discardableResult
    static func setMuted(_ dev: AudioObjectID, _ on: Bool) -> Bool {
        var addr = address(kAudioDevicePropertyMute)
        var m = UInt32(on ? 1 : 0)
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m) == noErr
    }

    /// Whether any process other than us is playing sound right now (Core Audio process objects, macOS 14.2+, no extra permission).
    /// Returns nil when it can't tell (older system, read failed), treated as yes, turn down as usual.
    /// Note: some apps keep the output open after pausing, which also counts as "playing"
    static func othersPlaying() -> Bool? {
        playingProcesses().map { $0.contains { p in !ignored.contains { p.bundleID.hasPrefix($0) } } }
    }

    /// System processes that keep audio open without playing sound: the Siri / dictation speech service (resident when "Hey Siri" is on)
    private static let ignored = ["com.apple.CoreSpeech", "com.apple.corespeech", "com.apple.siri"]

    /// Processes currently outputting sound (excluding us): pid and bundle id (for debugging)
    static func playingProcesses() -> [(pid: pid_t, bundleID: String)]? {
        guard #available(macOS 14.2, *) else { return nil }
        var addr = address(kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        if !ids.isEmpty { guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return nil } }
        let me = getpid()
        return ids.compactMap { p in
            var a = address(kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal)
            var pid = pid_t(0)
            var s = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(p, &a, 0, nil, &s, &pid) == noErr, pid != me else { return nil }
            var b = address(kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal)
            var running = UInt32(0)
            var s2 = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(p, &b, 0, nil, &s2, &running) == noErr, running != 0 else { return nil }
            var c = address(kAudioProcessPropertyBundleID, kAudioObjectPropertyScopeGlobal)
            var bid: Unmanaged<CFString>?
            var s3 = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let name = AudioObjectGetPropertyData(p, &c, 0, nil, &s3, &bid) == noErr ? (bid?.takeRetainedValue() as String?) ?? "" : ""
            return (pid, name)
        }
    }

    private static func settable(_ dev: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var addr = address(selector)
        guard AudioObjectHasProperty(dev, &addr) else { return false }
        var ok = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(dev, &addr, &ok) == noErr && ok.boolValue
    }
}

// MARK: - Debug: SayHere --duck-test, --duck-route-check (main.swift)

extension AudioDucker {
    /// Self-check for the "Auto" decision: first check OutputRoute.classify and the mode defaults case by case against made-up devices,
    /// then see what this Mac's current output counts as.
    /// Read-only: doesn't change volume, mute or devices. Returns true if all pass
    static func routeCheck() -> Bool {
        var failed = 0
        func label(_ r: OutputRoute) -> String { r == .headphones ? "耳机 → 调低" : "外放 → 静音" }
        // One statement per case (written as one array literal, the compiler's type inference is very slow)
        func add(_ name: String, _ transport: UInt32, _ source: String?, mic sameAsMic: Bool, _ want: OutputRoute) {
            let d = OutputRoute.Device(transport: transport, dataSource: source.map(OutputRoute.fourCC), sameAsMic: sameAsMic)
            let (got, reason) = OutputRoute.classify(d)
            if got != want { failed += 1 }
            print("\(got == want ? "✓" : "✗") \(name) → \(label(got))（\(reason)）" + (got == want ? "" : "  应为 \(label(want))"))
        }
        let builtIn = kAudioDeviceTransportTypeBuiltIn, usb = kAudioDeviceTransportTypeUSB
        add("MacBook 扬声器", builtIn, "ispk", mic: false, .speakers)
        add("Mac 耳机孔插着耳机（Apple 芯片的“外置耳机” / Intel 的内建输出）", builtIn, "hdpn", mic: false, .headphones)
        add("Mac 线路输出（接音箱）", builtIn, "lnot", mic: false, .speakers)
        add("Mac 自带的输出，读不到数据源", builtIn, nil, mic: false, .speakers)
        add("AirPods（麦克风用 Mac 的）", kAudioDeviceTransportTypeBluetooth, nil, mic: false, .headphones)
        add("AirPods（也当麦克风）", kAudioDeviceTransportTypeBluetooth, nil, mic: true, .headphones)
        add("蓝牙 LE 耳机", kAudioDeviceTransportTypeBluetoothLE, nil, mic: false, .headphones)
        add("HDMI 显示器 / 电视", kAudioDeviceTransportTypeHDMI, nil, mic: false, .speakers)
        add("DisplayPort 显示器", kAudioDeviceTransportTypeDisplayPort, nil, mic: false, .speakers)
        add("HDMI 显示器，麦克风也是它的", kAudioDeviceTransportTypeHDMI, nil, mic: true, .speakers)
        add("AirPlay 音箱 / Apple TV", kAudioDeviceTransportTypeAirPlay, nil, mic: false, .speakers)
        add("USB 耳麦（同一个设备又放又录）", usb, nil, mic: true, .headphones)
        add("USB 声卡 / 音箱，麦克风是另一个", usb, nil, mic: false, .speakers)
        add("USB 耳机转接头（报耳机数据源）", usb, "hdpn", mic: false, .headphones)
        add("带扬声器和麦克风的 USB 显示器（报内置扬声器）", usb, "ispk", mic: true, .speakers)
        add("雷雳声卡，录和放是同一个设备", kAudioDeviceTransportTypeThunderbolt, nil, mic: true, .headphones)
        add("虚拟声卡（会议 / 录屏软件装的）", kAudioDeviceTransportTypeVirtual, nil, mic: false, .speakers)
        add("多输出设备 / 聚合设备", kAudioDeviceTransportTypeAggregate, nil, mic: false, .speakers)
        add("接口不明", kAudioDeviceTransportTypeUnknown, nil, mic: false, .speakers)
        // Mode: unset = Auto (long-time users who never touched it move to Auto too), a chosen one stays
        for (stored, want) in [(nil, Mode.auto), ("lower", .lower), ("mute", .mute), ("off", .off), ("auto", .auto), ("乱码", .auto)] as [(String?, Mode)] {
            let got = mode(stored: stored)
            if got != want { failed += 1 }
            print(got == want ? "✓" : "✗", "偏好里存的 \(stored.map { "“\($0)”" } ?? "没有") → \(got.rawValue)")
        }

        // This Mac's current state (read-only)
        func describe(_ dev: AudioObjectID, mic: AudioObjectID?) -> String {
            let d = OutputRoute.describe(dev, mic: mic)
            let (route, reason) = OutputRoute.classify(d)
            return "\(Output.name(dev) ?? "?")  [接口 \(OutputRoute.name(d.transport))，数据源 \(OutputRoute.name(d.dataSource))，"
                + "和麦克风同一个设备：\(d.sameAsMic ? "是" : "否")，UID \(Output.uid(dev) ?? "?")] → \(label(route))（\(reason)）"
        }
        let mic = recordingMic()
        print("\n设置：\(mode.rawValue)\(mode == .auto ? "" : "（固定档，不看输出设备）")")
        print("录音用的麦克风：\(mic.flatMap(Output.name) ?? "—")")
        let current = Output.defaultDevice()
        print("现在的输出设备：\(current.map { describe($0, mic: mic) } ?? "没有")")
        let others = Output.allDevices().filter { $0 != current && Output.hasOutput($0) }
        if !others.isEmpty {
            print("其他输出设备（如果切到它）：")
            others.forEach { print("  " + describe($0, mic: mic)) }
        }
        print(failed == 0 ? "\nall ok" : "\n\(failed) failed")
        return failed == 0
    }

    /// Live test: turn down → restore; volume changed midway → don't restore; Mute mode; stopped very quickly → untouched; restore at launch after a crash.
    /// Briefly lowers the system volume; finally restores the volume and mute state from before the test
    func selfTest() -> [String] {
        var out: [String] = []
        func wait(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func fmt(_ v: Float?) -> String { v.map { String(format: "%.3f", $0) } ?? "nil" }
        guard let dev = Output.defaultDevice(), let v0 = Output.volume(dev), Output.canSetVolume(dev) else {
            return ["默认输出设备没有可调的音量，什么都不做（符合预期）"]
        }
        let muted0 = Output.isMuted(dev)
        out.append("设备 \(Output.uid(dev) ?? "?")  原音量 \(fmt(v0))  静音 \(muted0.map { "\($0)" } ?? "不支持")")
        let playing = Output.playingProcesses()
        out.append("正在放声音的进程：\(playing.map { $0.isEmpty ? "无" : $0.map { "\($0.bundleID.isEmpty ? "pid \($0.pid)" : $0.bundleID)" }.joined(separator: ", ") } ?? "查不了（macOS 14.2 以下）")")
        defer {
            restore()
            Output.setVolume(dev, v0)
            if let muted0, Output.canSetMute(dev) { _ = Output.setMuted(dev, muted0) }
            out.append("已还原：音量 \(fmt(Output.volume(dev)))  静音 \(Output.isMuted(dev).map { "\($0)" } ?? "不支持")")
        }
        if muted0 == true { _ = Output.setMuted(dev, false) }
        let base: Float = v0 < 0.2 ? 0.5 : v0   // Original volume too low to see a difference: set it to 0.5 for the test
        Output.setVolume(dev, base)
        let b = Output.volume(dev) ?? base
        func check(_ name: String, _ ok: Bool, _ detail: String) { out.append("\(ok ? "✅" : "❌") \(name)：\(detail)") }

        apply(.lower); wait(0.5)   // Normal path: leave it alone when no other app is playing sound
        let none = Output.othersPlaying() == false
        check(none ? "没在放声音：不动" : "有声音在放：调低", none ? Output.volume(dev).map { abs($0 - b) < 0.02 } == true && Self.load() == nil
                                                     : Output.volume(dev).map { abs($0 - b * Self.lowerFactor) < 0.04 } == true,
              "\(fmt(b)) → \(fmt(Output.volume(dev)))")
        restore()
        Output.setVolume(dev, b)

        apply(.lower, onlyIfPlaying: false); wait(0.5)
        let low = Output.volume(dev)
        check("调低", low.map { abs($0 - b * Self.lowerFactor) < 0.04 } ?? false, "\(fmt(b)) → \(fmt(low))")
        restore()
        let back = Output.volume(dev)
        check("恢复", back.map { abs($0 - b) < 0.02 } ?? false, "→ \(fmt(back))")

        apply(.lower, onlyIfPlaying: false); wait(0.5)
        Output.setVolume(dev, 0.8)   // Simulate the user pressing a volume key mid-recording
        let user = Output.volume(dev)
        restore()
        check("中途改过音量就不恢复", Output.volume(dev) == user, "用户调到 \(fmt(user))，结束后 \(fmt(Output.volume(dev)))")
        Output.setVolume(dev, b)

        duck(after: 0.1); restore(); wait(0.3)
        check("很快就停：不动音量", Output.volume(dev).map { abs($0 - b) < 0.02 } ?? false, "\(fmt(Output.volume(dev)))，残留记录 \(Self.load() == nil ? "无" : "有")")

        apply(.lower, onlyIfPlaying: false); wait(0.5)
        saved = nil   // Simulate a crash: the in-memory state is gone, only what's saved in preferences remains
        restore()
        check("崩溃后启动时恢复", Output.volume(dev).map { abs($0 - b) < 0.02 } ?? false, "→ \(fmt(Output.volume(dev)))，残留记录 \(Self.load() == nil ? "无" : "有")")

        if Output.canSetMute(dev) {
            apply(.mute, onlyIfPlaying: false); wait(0.2)
            let m = Output.isMuted(dev)
            restore()
            check("静音档", m == true && Output.isMuted(dev) == false && Output.volume(dev).map { abs($0 - b) < 0.02 } == true,
                  "录音中静音 \(m.map { "\($0)" } ?? "nil")，结束后静音 \(Output.isMuted(dev).map { "\($0)" } ?? "nil")")
        } else {
            apply(.mute, onlyIfPlaying: false); wait(0.5)
            let z = Output.volume(dev)
            restore()
            check("静音档（设备不能静音，淡到 0）", (z ?? 1) < 0.02 && Output.volume(dev).map { abs($0 - b) < 0.02 } == true, "\(fmt(z)) → \(fmt(Output.volume(dev)))")
        }
        return out
    }
}
