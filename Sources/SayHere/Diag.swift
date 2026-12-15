import Foundation

/// 诊断日志。只在调试版和测试版里写进系统日志（Console.app）；正式版（here.say.mac）保持安静——
/// 不把内部逻辑（fn 键拦截顺序、钥匙串回退、词表加密、自动更新…）暴露给任何打开 Console 的人。
/// 以前这些都是直接 NSLog，正式版里照样打，逆向时在 Console 就能看懂一半机制。
/// 想在本机看：用测试版 Say Here Test，或 `swift build`（DEBUG）跑。消息按需求值，正式版里连拼字符串的开销都没有。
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
