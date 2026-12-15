import Foundation

/// 字符串混淆：把有价值的规则表（目标 App 的 bundle id、AX 属性名等）藏起来，
/// 装出去的二进制里 `strings` 扫不到明文。**不是加密**，只是抬高静态逆向的门槛——
/// 拿反汇编器照样能跑出来。明文只写在源码的注释里（编译后不进二进制）。
///
/// 算法（和 scripts/obfuscate_strings.py 一致，换密钥两边都要改并重新生成所有 blob）：
///   obf[i] = plain[i] ^ key[i % key.count] ^ UInt8(i)
/// XOR 可逆，解码是同一步。字符串以 base64 存。自检：`SayHere --obf-check`（`--dump` 打印解出来的内容核对）。
enum Obf {
    private static let key: [UInt8] = [0x5b, 0xa7, 0x13, 0xf2, 0x6e, 0xc4, 0x39, 0x8d,
                                       0x51, 0xbe, 0x02, 0xd6, 0x7a, 0x41, 0x9c, 0x28]

    private static func xor(_ data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count)
        for i in data.indices { out[i] = data[i] ^ key[i % key.count] ^ UInt8(truncatingIfNeeded: i) }
        return out
    }

    /// 解一个混淆串（base64）。解不出（理论上不会）返回空串。
    static func s(_ b64: String) -> String {
        guard let data = Data(base64Encoded: b64) else { return "" }
        return String(decoding: xor([UInt8](data)), as: UTF8.self)
    }

    /// 反向：明文 → 混淆串（只给自检 --obf-check 用的一致性核对，正式路径不用）
    static func encode(_ string: String) -> String { Data(xor([UInt8](string.utf8))).base64EncodedString() }

    static func set(_ b64s: [String]) -> Set<String> { Set(b64s.map(s)) }
    static func list(_ b64s: [String]) -> [String] { b64s.map(s) }
}
