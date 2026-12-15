import AudioToolbox
import CoreAudio
import Foundation

/// 录音时把其他 App 的声音（背景音乐、视频）调低或静音，录完恢复。
/// 做法：调系统默认输出设备的音量（就是菜单栏音量滑块那个），不需要额外权限，所有 App 一起变小。
/// - 开始：先响“哒”的提示音，0.1 秒后在 0.25 秒内把音量淡到原来的 1/4（“静音”档直接静音）。
/// - “自动”档（默认）：这时才看声音从哪儿出来（OutputRoute）——外放（喇叭、显示器、音箱）会漏进麦克风被一起转写，静音；
///   戴耳机漏不进去，调低就够（只是不吵）。每次录音各判断一次，中途换了耳机下一次就按新的来。
/// - 结束 / 取消：马上恢复原音量，再响结束的提示音。
/// - 录音中你自己动过音量或静音键：不改回去，以你的为准。
/// - 调低前把原音量记进偏好，App 中途退出或崩了，下次启动时按同样的规则恢复。
/// - 没有别的 App 在放声音（macOS 14.2+ 能按进程查），或者输出设备没有音量控制（部分 HDMI 显示器、USB 声卡），
///   或者本来就静音 / 音量为 0：什么都不做。
/// - 恢复后读回来核对，没生效就再试两次（有的 USB 声卡设成功了实际没变）。
@MainActor
final class AudioDucker {
    enum Mode: String, CaseIterable { case auto, off, lower, mute }

    static let shared = AudioDucker()

    /// 设置 → 快捷键与录制 →“录音时其他声音”，默认自动（外放时静音，戴耳机时调低）。
    /// 只有在设置里选过才会存下来；没存过就是默认——以前默认调低，从没动过这项的老用户也跟着换成自动，选过某一档的照旧
    static var mode: Mode {
        get { mode(stored: UserDefaults.standard.string(forKey: "duckOtherAudio")) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "duckOtherAudio") }
    }

    /// 偏好里存的值 → 档位（没存过、认不出来都是默认的自动）
    static func mode(stored: String?) -> Mode { stored.flatMap(Mode.init(rawValue:)) ?? .auto }

    /// 调低到原音量的几分之几
    static let lowerFactor: Float = 0.25
    private static let fadeSeconds = 0.25
    private static let savedKey = "duckSaved"
    /// 读回的音量和我们设的差多少以内算“没人动过”（键盘音量键一格是 1/16 ≈ 0.06）
    private static let tolerance: Float = 0.03

    /// 调低时记下的状态。uid 而不是设备号：重启后设备号会变
    private struct Saved: Codable {
        var uid: String
        var original: Float   // 原来的音量
        var current: Float    // 最后一次设下去（读回来）的音量
        var muted: Bool       // 是不是我们按的静音
    }

    private var saved: Saved?
    private var pending: DispatchWorkItem?
    private var ramp: Timer?

    /// 恢复时设备不在（录音中拔了耳机 / 扩展坞、蓝牙耳机没电断了，或者崩溃后启动时耳机还没连上）：记下来，等它回来再按同样的规则恢复，
    /// 7 天后作罢。以前直接丢掉，这台设备之后一直是调低（自动档下外放是静音）的样子——macOS 按设备记住了最后的音量
    private static let laterKey = "duckRestoreLater"
    private static let laterDays: Double = 7
    private struct Later: Codable { var saved: Saved; var at: Double }
    private var devicesListener: AudioObjectPropertyListenerBlock?
    /// 正在录音（duck 之后、restore 之前，不管这次有没有真的调低）：这期间不动等着恢复的设备——
    /// 录音中插上扩展坞，坞上的音箱带着上次的静音回来、成了默认输出，这时取消静音，后半段就把外放录进去了。录完 restore 时再看
    private var active = false

    /// 录音开始时调（提示音之后）：稍等一下再调低，免得把“哒”也压小；很快就停的录音（轻点 fn）来不及调低就恢复了，等于没动
    func duck(after delay: TimeInterval = 0.1) {
        cancelPending()
        active = true
        guard Self.mode != .off, saved == nil, Self.load() == nil else { return }
        let mode = Self.mode
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.apply(mode) } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// 录音结束、取消、App 退出时调；启动时也调一次（上次没来得及恢复的话）
    func restore() {
        cancelPending()
        active = false
        ramp?.invalidate(); ramp = nil
        guard let s = saved ?? Self.load() else { restoreLater(); return }
        saved = nil
        UserDefaults.standard.removeObject(forKey: Self.savedKey)
        // 设备已经拔掉 / 断开，或者读不到音量：记下来等它回来
        if let dev = Output.device(uid: s.uid), Self.undo(s, on: dev) != .unreadable {} else { keepForLater(s) }
        restoreLater()
    }

    private enum Undo { case restored, changed, unreadable }

    /// 把一台设备还原：静音还在就取消；音量没人动过就还原。changed：用户自己动过（以用户的为准）；unreadable：读不到音量 / 静音，记录留着下次再看
    private static func undo(_ s: Saved, on dev: AudioObjectID) -> Undo {
        if s.muted {
            guard let muted = Output.isMuted(dev) else { return .unreadable }
            guard muted else { return .changed }
            retry { Output.setMuted(dev, false); return Output.isMuted(dev) == false }
            return .restored
        }
        // 音量被调过：以用户的为准。只按了静音键：静音留着，音量照样还原（不然取消静音时还是 1/4）
        guard let v = Output.volume(dev) else { return .unreadable }
        guard abs(v - s.current) <= tolerance else { return .changed }
        retry { Output.setVolume(dev, s.original); return Output.volume(dev).map { abs($0 - s.original) <= tolerance } ?? true }
        return .restored
    }

    /// 同一台设备的旧记录也留着（回来后还没恢复就又录音、又断了）：恢复时从新到旧一条条来，中间没人动过音量才接得上
    private func keepForLater(_ s: Saved) {
        var list = Self.loadLater()
        list.append(Later(saved: s, at: Date().timeIntervalSince1970))
        Self.storeLater(Array(list.suffix(20)))
        watchDevices(true)
    }

    /// 之前没恢复成的设备：回来了就恢复，过期的丢掉。启动、每次恢复、设备列表变了（插上 / 连上）时看一次。正在录音时不动（见 active）
    func restoreLater() {
        guard !active else { return }
        let list = Self.loadLater()
        guard !list.isEmpty else { watchDevices(false); return }
        let now = Date().timeIntervalSince1970
        var keep: [Later] = []
        // 同一台设备的几条记录是一条链：新的一条没接上（设备不在、读不到），更旧的都留着不动；用户动过音量，更旧的都作废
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

    /// 有等着恢复的设备时，听设备列表的变化（插上耳机、蓝牙连上）；没有了就不听
    private func watchDevices(_ on: Bool) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        if on, devicesListener == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                // 设备刚出现时音量、静音可能还没就绪（蓝牙耳机连上时还会换一次协议）：等 3 秒再看
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { MainActor.assumeIsolated { self?.restoreLater() } }
            }
            if AudioObjectAddPropertyListenerBlock(system, &addr, DispatchQueue.main, block) == noErr { devicesListener = block }
        } else if !on, let block = devicesListener {
            AudioObjectRemovePropertyListenerBlock(system, &addr, DispatchQueue.main, block)
            devicesListener = nil
        }
    }

    /// 设完读回来看生效没有，没有就隔 50 毫秒再试，最多 3 次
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
        // 没有别的 App 在放声音就不动：没东西可压，也省得改了音量出岔子
        if onlyIfPlaying, Output.othersPlaying() == false { return }
        // 自动：外放静音，戴耳机调低（就在这时判断，录音开始那一刻的输出设备说了算）
        let mode = mode == .auto ? Self.autoMode(for: dev) : mode
        let v = Output.volume(dev)
        if mode == .mute, Output.canSetMute(dev), Output.setMuted(dev, true) {
            remember(Saved(uid: uid, original: v ?? 0, current: v ?? 0, muted: true))
            return
        }
        // 调低；“静音”档但设备不能静音时，淡到 0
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

    /// 0.25 秒分 10 步淡下去；每一步都读回实际音量记下来（有的设备只有几档，设 0.3 读回来是 0.31）
    private func fade(_ dev: AudioObjectID, from: Float, to: Float) {
        let steps = 10
        var i = 0
        ramp?.invalidate()
        let t = Timer(timeInterval: Self.fadeSeconds / Double(steps), repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, var s = self.saved else { timer.invalidate(); return }
                // 淡的过程中用户自己调了音量：停下，不再管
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

    /// 自动档这一次实际用哪一档：戴耳机调低，其余（外放、拿不准）静音
    private static func autoMode(for dev: AudioObjectID) -> Mode {
        OutputRoute.classify(OutputRoute.describe(dev, mic: recordingMic())).route == .headphones ? .lower : .mute
    }

    /// 录音用的麦克风：设置里选的（拔掉了就退回系统默认，和 ScreenRecorder 一样）
    private static func recordingMic() -> AudioObjectID? {
        ScreenRecorder.microphoneID.flatMap { Output.device(uid: $0) } ?? Output.defaultInputDevice()
    }
}

/// 声音从哪儿出来：外放（喇叭、显示器、音箱）会漏进麦克风，戴耳机不会。“自动”档靠它决定静音还是调低。
/// 判断规则（classify，纯函数，`SayHere --duck-route-check` 拿编出来的设备逐条核对）：
/// 1. 数据源说是耳机（'hdpn'：Mac 自带的耳机孔插着耳机，Intel 机型是同一个“内建输出”换数据源，Apple 芯片是单独的“外置耳机”设备）→ 耳机；
///    说是内置扬声器（'ispk'）→ 外放，不管是什么接口（带麦克风的显示器也算外放）
/// 2. Mac 自带的输出、但数据源不是这两种（线路输出 'lnot'、读不到）→ 外放
/// 3. 蓝牙 / 蓝牙 LE → 耳机（AirPods 之类）。蓝牙音箱也会被当成耳机、只调低：要分出来得读蓝牙设备类别（IOBluetooth），
///    那要蓝牙权限、会弹授权框，为这个不值得；音箱用户可以在设置里固定选“静音”
/// 4. HDMI / DisplayPort（显示器、电视）、AirPlay → 外放
/// 5. 其余（USB、雷雳、PCI、虚拟、聚合、不明）：输出和录音用的麦克风是同一个设备（耳麦）→ 耳机，否则 → 外放
/// 拿不准一律算外放：用户抱怨的是外放的声音被录进去，耳机被多静音一下没什么损失
enum OutputRoute: Equatable {
    case speakers, headphones

    /// 判断要用的几样东西（从 CoreAudio 读，自检时直接编）
    struct Device {
        var transport: UInt32      // kAudioDevicePropertyTransportType，比如 kAudioDeviceTransportTypeUSB
        var dataSource: UInt32?    // kAudioDevicePropertyDataSource（输出），没有就是 nil
        var sameAsMic: Bool        // 和录音用的麦克风是不是同一个设备（耳麦）
    }

    static let headphoneSource = fourCC("hdpn"), speakerSource = fourCC("ispk")

    /// 判断结果和理由（理由只给自检打印用）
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

    /// 从真设备读出判断要用的东西。mic：录音用的麦克风
    static func describe(_ dev: AudioObjectID, mic: AudioObjectID?) -> Device {
        var source = Output.dataSource(dev)
        // Apple 芯片的“外置耳机”是单独的设备；万一读不到数据源，按它的 UID 认
        if source == nil, Output.uid(dev) == "BuiltInHeadphoneOutputDevice" { source = headphoneSource }
        return Device(transport: Output.transport(dev) ?? 0, dataSource: source, sameAsMic: mic == dev)
    }

    static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    /// 打印用：'usb ' → usb，0 → 不明
    static func name(_ code: UInt32?) -> String {
        guard let code else { return "—" }
        if code == 0 { return "不明" }
        let s = String(bytes: (0..<4).map { UInt8(truncatingIfNeeded: code >> (24 - 8 * $0)) }, encoding: .ascii) ?? "?"
        return s.trimmingCharacters(in: .whitespaces)
    }
}

/// 系统默认输出设备的音量和静音（CoreAudio）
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

    /// 系统默认输入设备（录音没指定麦克风时用的）
    static func defaultInputDevice() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal)
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    /// 接口：内建、USB、蓝牙、HDMI……（kAudioDeviceTransportType…）
    static func transport(_ dev: AudioObjectID) -> UInt32? { uint32(dev, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) }

    /// 输出这一侧现在的数据源：'ispk' 内置扬声器、'hdpn' 耳机……没有这项的设备是 nil
    static func dataSource(_ dev: AudioObjectID) -> UInt32? { uint32(dev, kAudioDevicePropertyDataSource) }

    /// 有没有输出通道（列设备时只看能放声音的）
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

    /// 除了我们自己，还有没有进程正在往外放声音（Core Audio 的进程对象，macOS 14.2+，不用额外权限）。
    /// 查不了（老系统、读失败）返回 nil，当作有，照常调低。注意：有的 App 暂停后还占着输出，也算“在放”
    static func othersPlaying() -> Bool? {
        playingProcesses().map { $0.contains { p in !ignored.contains { p.bundleID.hasPrefix($0) } } }
    }

    /// 一直开着音频、但不是在放声音的系统进程：Siri / 听写的语音服务（开着“嘿 Siri”时常驻）
    private static let ignored = ["com.apple.CoreSpeech", "com.apple.corespeech", "com.apple.siri"]

    /// 正在输出声音的进程（不含自己）：pid 和 bundle id（调试用）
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

// MARK: - 调试：SayHere --duck-test、--duck-route-check（main.swift）

extension AudioDucker {
    /// 自检“自动”档的判断：先拿编出来的设备逐条核对 OutputRoute.classify 和档位默认值，再看这台 Mac 现在的输出设备算什么。
    /// 只读：不改音量、不改静音、不换设备。全对返回 true
    static func routeCheck() -> Bool {
        var failed = 0
        func label(_ r: OutputRoute) -> String { r == .headphones ? "耳机 → 调低" : "外放 → 静音" }
        // 一个用例一条语句（整个写成数组字面量，编译器类型推断很慢）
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
        // 档位：没存过 = 自动（老用户没动过的也换成自动），选过的照旧
        for (stored, want) in [(nil, Mode.auto), ("lower", .lower), ("mute", .mute), ("off", .off), ("auto", .auto), ("乱码", .auto)] as [(String?, Mode)] {
            let got = mode(stored: stored)
            if got != want { failed += 1 }
            print(got == want ? "✓" : "✗", "偏好里存的 \(stored.map { "“\($0)”" } ?? "没有") → \(got.rawValue)")
        }

        // 这台 Mac 现在的情况（只读）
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

    /// 实测一遍：调低 → 恢复；中途改过音量 → 不恢复；静音档；很快就停 → 不动；崩了之后启动时恢复。
    /// 会让系统音量短暂变小，最后还原成测试前的音量和静音状态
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
        let base: Float = v0 < 0.2 ? 0.5 : v0   // 原音量太小看不出差别：测试时先放到 0.5
        Output.setVolume(dev, base)
        let b = Output.volume(dev) ?? base
        func check(_ name: String, _ ok: Bool, _ detail: String) { out.append("\(ok ? "✅" : "❌") \(name)：\(detail)") }

        apply(.lower); wait(0.5)   // 正常路径：没有别的 App 在放声音就不动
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
        Output.setVolume(dev, 0.8)   // 模拟用户录音中按了音量键
        let user = Output.volume(dev)
        restore()
        check("中途改过音量就不恢复", Output.volume(dev) == user, "用户调到 \(fmt(user))，结束后 \(fmt(Output.volume(dev)))")
        Output.setVolume(dev, b)

        duck(after: 0.1); restore(); wait(0.3)
        check("很快就停：不动音量", Output.volume(dev).map { abs($0 - b) < 0.02 } ?? false, "\(fmt(Output.volume(dev)))，残留记录 \(Self.load() == nil ? "无" : "有")")

        apply(.lower, onlyIfPlaying: false); wait(0.5)
        saved = nil   // 模拟崩溃：内存里的状态没了，只剩偏好里记的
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
