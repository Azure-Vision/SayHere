import AppKit
import SwiftUI

/// 测试版 Say Here Test（bundle id here.say.mac.test，装在 /Applications，和正式版并排）。正式版里这些都不起作用。
/// 打包：./build.sh test（改 bundle id 和名字、不自动更新、登录回调用 sayhere-test://，装好并打开）。
/// 别再从正式版的包手改 bundle id：那样测试版也注册 sayhere://，系统把正式版的登录结果交给测试版，正式版就登录不上
/// - 连预览站：预览部署有访问保护，要带绕过密钥。从启动台 / 聚焦搜索打开时没有环境变量，
///   密钥放在本机文件 ~/Library/Application Support/Say Here Test/preview-bypass（权限 600，不进仓库、不打日志）；
/// - 正式版 Say Here 开着时，录制快捷键（fn、开始 / 结束录制、粘贴上一段、按住鼠标键说话）让给正式版：不两边一起录。
///   侧边栏一条提示，能一键退出正式版；正式版退出后自动接管。
enum TestBuild {
    static let isTest = Bundle.main.bundleIdentifier == "here.say.mac.test"
    static let mainBundleID = "here.say.mac"

    /// 预览站的访问保护绕过密钥：环境变量 SAYHERE_BYPASS（命令行联调），测试版再看本机文件。正式版永远没有
    static let previewBypass: String? = {
        if let b = ProcessInfo.processInfo.environment["SAYHERE_BYPASS"], !b.isEmpty { return b }
        guard isTest else { return nil }
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Say Here Test/preview-bypass")
        let b = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return b.isEmpty ? nil : b
    }()

    /// 正式版正在运行（测试版才看）：这时录制快捷键让给它。按键回调里要读，所以存成一个值，开关 App 时更新
    nonisolated(unsafe) private(set) static var yieldKeys = false

    @MainActor static func startWatching() {
        guard isTest else { return }
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { update() } }
        }
        update()
    }

    @MainActor private static func update() {
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: mainBundleID).isEmpty
        guard running != yieldKeys else { return }
        yieldKeys = running
        TestBuildState.shared.mainAppRunning = running
    }

    /// 退出正式版（用户在提示条上点的）
    @MainActor static func quitMainApp() {
        NSRunningApplication.runningApplications(withBundleIdentifier: mainBundleID).forEach { $0.terminate() }
    }
}

@MainActor
final class TestBuildState: ObservableObject {
    static let shared = TestBuildState()
    @Published var mainAppRunning = false
}

/// 侧边栏（测试版）：正式版开着时一行小字“快捷键归正式版 · 退出正式版”（以前那块太大）；悬停看完整的说明
struct TestBuildKeysTag: View {
    @ObservedObject private var state = TestBuildState.shared
    @State private var hover = false

    var body: some View {
        // 截图核对：SAYHERE_PREVIEW_TESTTAG=1 SayHere --main-preview …
        if (TestBuild.isTest && state.mainAppRunning) || ProcessInfo.processInfo.environment["SAYHERE_PREVIEW_TESTTAG"] == "1" {
            HStack(spacing: 6) {
                Image(systemName: "keyboard").font(.system(size: 10.5, weight: .medium))
                Text(L.t("test.keysShort")).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Button { TestBuild.quitMainApp() } label: {
                    Text(L.t("test.quitShort")).fontWeight(.semibold).foregroundStyle(MP.red).underline(hover)
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(MP.muted)
            .padding(.horizontal, 14).frame(height: 24)
            .help(L.t("test.keysYielded"))
        }
    }
}
