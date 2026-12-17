import Foundation

/// Don't reveal which service we use anywhere the user can see.
/// Error text and the transcript.json and .diag.json in each recording folder only carry code names:
///   transcription: c1, c2 (the two cloud providers; the mapping is only in the backend and this source file), local (the local model);
///   cleanup: the backend returns primary / backup.
/// The app connects to the cloud transcription service directly, so the domain shows up in packet captures;
/// that can't be hidden, but names in the UI and files can.
enum Vendor {
    /// Code name of a cloud transcription service (rawValue of CloudTranscriber.Provider → code name)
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

    /// Replace provider names appearing in text with "provider" (error messages returned by the servers often include their names)
    static func scrub(_ s: String) -> String {
        names.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "provider")
    }
}
