import Foundation

/// 不在用户看得到的地方暴露具体用的是哪家服务。
/// 报错文字、每段录制文件夹里的 transcript.json 和 .diag.json 都只写代号：
///   转写：c1、c2（云端的两家，对照表只在后台和这份源码里）、local（本机模型）；整理：后台返回 primary / backup。
/// App 直连云端转写服务、抓包能看到域名，这个藏不住；能藏的是界面和文件里的名字。
enum Vendor {
    /// 云端转写服务的代号（CloudTranscriber.Provider 的 rawValue → 代号）
    static func alias(_ provider: String) -> String {
        switch provider.lowercased() {
        case "soniox": return "c1"
        case "elevenlabs": return "c2"
        default: return provider
        }
    }

    private static let names = try! NSRegularExpression(
        pattern: "soniox|eleven ?labs|openrouter|open router|gemini|google ai studio|vertex ai|whisper(kit)?|argmaxinc|groq|supabase",
        options: [.caseInsensitive])

    /// 把文字里出现的服务商名字换成“provider”（服务器返回的报错原文里常带着它们的名字）
    static func scrub(_ s: String) -> String {
        names.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "provider")
    }
}
