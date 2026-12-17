// Verifies a Sparkle update's EdDSA signature with the app's own public key (SUPublicEDKey in Info.plist): the same check an installed app
// makes when it gets the update, without Sparkle's tools, so a wrong private key (in the keychain or CI's key file) shows up before release.
// Usage: swift scripts/verify_sparkle_signature.swift <SUPublicEDKey> <sparkle:edSignature> <file>
// Exit code 0 if it matches, 1 if not, 2 for bad arguments. Reads only the public key and the signature, never the private key.
import CryptoKit
import Foundation

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let args = CommandLine.arguments
guard args.count == 4 else { fail("用法：verify_sparkle_signature.swift <公钥 base64> <签名 base64> <文件>", 2) }
guard let publicKey = Data(base64Encoded: args[1]), publicKey.count == 32 else { fail("❌ 公钥不是 32 字节的 base64", 2) }
guard let signature = Data(base64Encoded: args[2]), signature.count == 64 else { fail("❌ 签名不是 64 字节的 base64", 2) }
guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[3])) else { fail("❌ 读不了 \(args[3])", 2) }

guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey), key.isValidSignature(signature, for: data) else {
    fail("❌ \(args[3]) 的签名和公钥对不上：已安装的 App 会拒绝这个更新", 1)
}
