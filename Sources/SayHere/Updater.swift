import AppKit
import Combine
import Sparkle

/// 自动更新（Sparkle 2），用起来和 ChatGPT、Claude 桌面版一样：
/// - 每 12 小时在后台查一次（Info.plist 的 `SUFeedURL`、`SUPublicEDKey`、`SUEnableAutomaticChecks`、`SUScheduledCheckInterval`，build.sh 生成）。
/// - 查到新版：后台下载、校验、解压好，不弹 Sparkle 的大窗口。主窗口侧边栏底部出现“有新版本 x · 重启更新”（UpdateBanner），
///   顶栏菜单的“检查更新…”变成“重启以更新到 x”。点一下就装上并重启；不点的话，下次退出 App 时自动装上。
/// - 正在录制 / 整理、结果卡片开着、刚录完不到 20 秒时点了：先排队，空闲了再装，不打断录制和自动粘贴（isBusy，AppDelegate 给）。
/// - 换 App 要输管理员密码时（标准用户、MDM 装的、别的账户拷进来的）：不在后台下载（Sparkle 会在主线程突然弹密码框），
///   先只显示“有新版本”，用户点了才下载，下好直接装。
/// - 手动“检查更新…”：已是最新、出错，照旧弹 Sparkle 的提示框；有新版走上面这条，并把主窗口叫到前面，让用户看到那条提示。
///   之后下载、校验出错都不弹框（弹框是模态的，会卡住录制），收起提示，下次再查。
/// - 更新包用 EdDSA 签名（私钥只在发布者的钥匙串里）；Sparkle 校验签名、且新旧版是同一个 Developer ID 签的，才替换。
/// - 没有 `SUFeedURL` 时（swift run 直接跑编译产物）不启用，菜单项置灰。
@MainActor
final class Updater: NSObject, ObservableObject, SPUUserDriver, SPUUpdaterDelegate, NSMenuItemValidation {
    static let shared = Updater()

    enum Phase {
        case none          // 没有新版（或还没查到）
        case preparing     // 查到新版，正在后台下载 / 解压
        case ready         // 准备好了，等用户点“重启更新”
        case queued        // 用户点了，但正在录制 / 整理：空闲了再装
        case installing    // 正在退出并安装
    }
    @Published private(set) var phase: Phase = .none
    @Published private(set) var version = ""        // 新版的版本号（给人看的，如 0.4.6）
    @Published private(set) var canCheck = false    // 现在能不能手动检查（Sparkle 正在查 / 下载时不能）

    private var updater: SPUUpdater?
    private var standard: SPUStandardUserDriver?    // “正在检查更新…”、“已是最新版本”、出错提示：沿用 Sparkle 自带的
    private var isBusy: () -> Bool = { false }
    private var install: (() -> Void)?              // 立即安装并重启（downloadFirst 时：开始下载）
    private var retry: (() -> Void)?                // 退出被推迟 / 拒绝了：让 Sparkle 再退一次
    private var downloadFirst = false               // 要密码的情况：还没下载，点了才下
    private var installWhenReady = false            // 用户已经点过“重启更新”：下好就装，不用再点一次
    private var userInitiated = false               // 这一轮是用户点“检查更新…”开始的（只管到查出结果为止）
    private var idleTimer: Timer?
    private var canCheckObserver: NSKeyValueObservation?

    /// isBusy：正在录制 / 整理、结果卡片开着、刚录完时返回 true
    func start(isBusy: @escaping () -> Bool) {
        guard updater == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        self.isBusy = isBusy
        standard = SPUStandardUserDriver(hostBundle: .main, delegate: nil)
        let u = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do { try u.start() } catch { Diag.log("Say Here: 自动更新没能启动：\(error)"); return }
        updater = u
        canCheckObserver = u.observe(\.canCheckForUpdates, options: [.initial, .new]) { _, change in
            let can = change.newValue ?? false
            DispatchQueue.main.async { MainActor.assumeIsolated { Updater.shared.canCheck = can } }
        }
    }

    /// 右键菜单“检查更新…”（准备好新版时是“重启以更新到 x”）、主窗口菜单、关于页的按钮
    @objc func checkForUpdates(_ sender: Any?) {
        switch phase {
        case .ready: installNow(); return
        case .preparing, .queued, .installing: MainWindow.shared.show(); return
        case .none: break
        }
        // 先把 App 带到前台：Sparkle 的结果框（“已是最新版本”、出错）是模态的，顶栏 App 不在前台时它会被别的窗口挡住，
        // 用户看不到、关不掉，主线程一直被它占着——按 fn 开始录制也会卡在“准备中”（用户遇到过）
        NSApp.activate(ignoringOtherApps: true)
        updater?.checkForUpdates()
    }

    /// 后台说这个版本太旧（426 update_required，见 Account）：马上在后台查一次，查到就照常下好、出现“重启更新”，不弹框
    func checkInBackground() {
        guard phase == .none else { return }
        updater?.checkForUpdatesInBackground()
    }

    /// 侧边栏“重启更新”、菜单“重启以更新到 x”：装上新版并重启；正在录制 / 整理就等空闲了再装
    func installNow() {
        guard phase == .ready || phase == .queued, let go = install ?? retry else { return }
        if isBusy() {
            phase = .queued
            waitUntilIdle()
            return
        }
        stopWaiting()
        install = nil
        if downloadFirst {
            // 要密码的情况：现在才下载；Sparkle 解压前弹系统密码框（用户刚点过，知道是怎么回事），下好直接装
            downloadFirst = false
            installWhenReady = true
            phase = .preparing
            go()
            return
        }
        phase = .installing
        go()   // Sparkle 让 App 退出、换成新版、再打开
        // 正常一两秒就退出了。8 秒后还在：退出被推迟或拒绝了（比如正开着模态框），把“重启更新”放回来，点一下再试
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.phase == .installing, self.retry != nil else { return }
            self.phase = .ready
        }
    }

    /// 自己要重开 App 时（设置向导的“重新打开”）：有下好的新版就让 Sparkle 来退出、装上、重开，返回 true。
    /// 不然我们自己重开、退出时 Sparkle 又在换包，两边撞上
    func relaunchInstallingUpdate() -> Bool {
        guard phase == .ready || phase == .queued, !downloadFirst, let go = install else { return false }
        stopWaiting()
        install = nil
        phase = .installing
        go()
        return true
    }

    /// 排队中：每 2 秒看一次，isBusy 为假（录完 20 秒以上、结果卡片关了）就装
    private func waitUntilIdle() {
        guard idleTimer == nil else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated {
                let u = Updater.shared
                guard !u.isBusy() else { return }
                u.stopWaiting()
                u.installNow()
            }
        }
    }

    private func stopWaiting() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    /// 回到“没有新版”（Sparkle 收起了这一轮、或者中止了）
    private func reset() {
        stopWaiting()
        install = nil
        retry = nil
        downloadFirst = false
        installWhenReady = false
        userInitiated = false
        phase = .none
    }

    /// 菜单项、关于页按钮上的字，和能不能点（跟着更新进度变）
    var action: (title: String, enabled: Bool) {
        switch phase {
        case .none: return (L.t("menu.checkForUpdates"), canCheck)
        case .preparing: return (L.t("update.preparing"), false)
        case .ready: return (L.t("update.restartTo", version), true)
        case .queued: return (L.t("update.queued"), false)
        case .installing: return (L.t("update.installing"), false)
        }
    }

    /// 顶栏右键菜单、主窗口的 App 菜单都走这里
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(checkForUpdates(_:)) else { return true }
        let a = action
        menuItem.title = a.title
        return a.enabled
    }

    /// 换 App 要不要管理员密码。和 Sparkle 自己的判断一样（SUInstallerLauncher.m 的 SPUSystemNeedsAuthorizationAccessForBundlePath）：
    /// App 或它所在的文件夹写不了；或者能写、但新 App 的属主设不成和旧的一样（App 属于别的账户）
    private static var needsPassword: Bool {
        let fm = FileManager.default
        let app = Bundle.main.bundlePath
        guard fm.isWritableFile(atPath: app), fm.isWritableFile(atPath: (app as NSString).deletingLastPathComponent),
              let owner = (try? fm.attributesOfItem(atPath: app))?[.ownerAccountID] as? NSNumber else { return true }
        return getuid() != 0 && owner.uint32Value != getuid()
    }

    // MARK: - SPUUserDriver（Sparkle 每一步都问这里怎么显示）

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // Info.plist 里已经打开了自动检查，正常不会问
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        userInitiated = true
        standard?.showUserInitiatedUpdateCheck(cancellation: cancellation)
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if appcastItem.isInformationOnlyUpdate {
            // 只有说明、没有安装包的“新版”（我们不发这种）：交给 Sparkle 自己的窗口；后台查到的不抢焦点
            if state.userInitiated { NSApp.activate(ignoringOtherApps: true) }
            standard?.showUpdateFound(with: appcastItem, state: state, reply: reply)
            return
        }
        standard?.dismissUpdateInstallation()   // 关掉“正在检查更新…”
        userInitiated = false   // 查完了；之后下载、校验可能拖好几天，那时出错不弹模态框（会卡住录制）
        version = appcastItem.displayVersionString
        if state.stage == .installing {
            // 之前就下载好、安装程序也在等了：直接等用户点
            install = { reply(.install) }
            phase = .ready
        } else if Self.needsPassword {
            // 要管理员密码：后台下载的话，Sparkle 解压前会在主线程弹系统密码框（可能正在录制），取消了下次检查（12 小时一次）还会再弹。
            // 所以先只显示“有新版本 · 重启更新”，点了才下载
            install = { reply(.install) }
            downloadFirst = true
            phase = .ready
        } else {
            phase = .preparing
            reply(.install)   // 后台下载、校验、解压；好了以后 Sparkle 调 showReady(toInstallAndRelaunch:)
        }
        if state.userInitiated { MainWindow.shared.show() }   // 用户手动查的：叫出主窗口，让他看到侧边栏那条
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        standard?.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement)   // “已是最新版本”
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        if userInitiated {
            standard?.showUpdaterError(error, acknowledgement: acknowledgement)   // 手动检查时连不上等
        } else {
            // 后台下载 / 校验失败：不弹框打扰；侧边栏那条收起来（随后 dismissUpdateInstallation），下次再查
            Diag.log("Say Here: 自动更新失败：\(error.localizedDescription)")
            acknowledgement()
        }
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {}

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}

    func showDownloadDidReceiveData(ofLength length: UInt64) {}

    func showDownloadDidStartExtractingUpdate() {}

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // 先不回复：等用户点“重启更新”。一直不点的话，App 退出时 Sparkle 自动装上
        install = { reply(.install) }
        phase = .ready
        if installWhenReady {
            installWhenReady = false
            installNow()   // 用户已经点过了（要密码那种）：直接装；这会儿正在录制的话照样排队
        }
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        phase = .installing
        // App 还没退出（退出可能被推迟或拒绝）：留着，卡住时点“重启更新”再试（见 installNow）
        if !applicationTerminated { retry = retryTerminatingApplication }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {
        // 更新进行中又点了“检查更新…”
        if phase == .none { standard?.showUpdateInFocus() } else { MainWindow.shared.show() }
    }

    func dismissUpdateInstallation() {
        standard?.dismissUpdateInstallation()
        reset()
    }

    // MARK: - SPUUpdaterDelegate

    /// 只在打开了 Sparkle 的“自动下载”时走这里（它自己在后台下好了）：同样交给侧边栏那条，用户点了才重启
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        version = item.displayVersionString
        install = immediateInstallHandler
        phase = .ready
        return true
    }

    /// 上面那条路之后 Sparkle 中止了（不经过 dismissUpdateInstallation）：收起提示，免得留着一个点了没用的“重启更新”
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        if phase != .none { reset() }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // 这一轮结束了，还亮着的提示已经没有对应的安装程序
        if phase != .none { reset() }
    }
}
