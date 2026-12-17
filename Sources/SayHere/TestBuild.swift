import AppKit
import SwiftUI

/// The test build Say Here Test (bundle id here.say.mac.test, installed in /Applications next to the release build). None of this has any effect in
/// the release build.
/// Packaging: ./build.sh test (changes the bundle id and name, no auto-update, sign-in callback uses sayhere-test://, installs and opens it).
/// Don't hand-edit the bundle id of a release package anymore: then the test build also registers sayhere://,
/// the system hands the release build's sign-in result to the test build, and the release build can't sign in
/// - Connecting to the preview site: preview deployments have access protection and need a bypass key. Opened from Launchpad / Spotlight there are
///   no environment variables,
///   so the key lives in a local file ~/Library/Application Support/Say Here Test/preview-bypass (permissions 600, not in the repo, never logged);
/// - While the release Say Here is open, the recording shortcuts (fn, start / stop recording, paste last,
///   hold a mouse button to talk) go to the release build: the two never record at once.
///   A notice in the sidebar can quit the release build in one click; once it quits, the test build takes over automatically.
enum TestBuild {
    static let isTest = Bundle.main.bundleIdentifier == "here.say.mac.test"
    static let mainBundleID = "here.say.mac"

    /// Bypass key for the preview site's access protection: the environment variable SAYHERE_BYPASS (command-line testing),
    /// then the local file for the test build. The release build never has one
    static let previewBypass: String? = {
        if let b = ProcessInfo.processInfo.environment["SAYHERE_BYPASS"], !b.isEmpty { return b }
        guard isTest else { return nil }
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Say Here Test/preview-bypass")
        let b = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return b.isEmpty ? nil : b
    }()

    /// The release build is running (only the test build checks): the recording shortcuts go to it then. Read in key event callbacks,
    /// so stored as a value, updated as apps open and close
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

    /// Quit the release build (clicked by the user on the notice)
    @MainActor static func quitMainApp() {
        NSRunningApplication.runningApplications(withBundleIdentifier: mainBundleID).forEach { $0.terminate() }
    }
}

@MainActor
final class TestBuildState: ObservableObject {
    static let shared = TestBuildState()
    @Published var mainAppRunning = false
}

/// Sidebar (test build): while the release build is open, one small line "Keys go to Say Here · Quit It" (the old block was too big);
/// hover for the full explanation
struct TestBuildKeysTag: View {
    @ObservedObject private var state = TestBuildState.shared
    @State private var hover = false

    var body: some View {
        // Screenshot check: SAYHERE_PREVIEW_TESTTAG=1 SayHere --main-preview …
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
