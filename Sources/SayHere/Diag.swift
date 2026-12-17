import Foundation

/// Diagnostic logging. Written to the system log (Console.app) only in debug and test builds; the release build (here.say.mac) stays quiet,
/// so internal logic (fn key interception order, keychain fallback, dictionary encryption, auto-update…) isn't exposed to anyone who opens Console.
/// These used to be plain NSLog, printed in the release build too; reverse-engineering it, Console alone explained half the mechanics.
/// To see them locally: use the test build Say Here Test, or run a `swift build` (DEBUG). Messages are evaluated lazily,
/// so the release build doesn't even pay for building the strings.
enum Diag {
    #if DEBUG
    static let on = true
    #else
    static let on = TestBuild.isTest
    #endif

    static func log(_ message: @autoclosure () -> String) {
        guard on else { return }
        NSLog("%@", message())
    }
}
