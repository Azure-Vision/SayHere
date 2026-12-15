// 用 App 自己的公钥（Info.plist 的 SUPublicEDKey）验 Sparkle 更新包的 EdDSA 签名：和已安装的 App 收到更新时做的检查一样，
// 不经过 Sparkle 的工具，所以私钥放错（钥匙串里的、CI 的密钥文件）在发布前就能发现。
// 用法：swift scripts/verify_sparkle_signature.swift <SUPublicEDKey> <sparkle:edSignature> <文件>
// 对得上退出码 0，对不上 1，参数不对 2。只读公钥和签名，不碰私钥。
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
