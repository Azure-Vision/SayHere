import Foundation

/// String obfuscation: hides valuable rule tables (target apps' bundle ids, AX attribute names, etc.)
/// so `strings` can't find the plaintext in the shipped binary. **Not encryption**, just raises the bar for static reverse engineering;
/// a disassembler still gets it out. The plaintext is only in source comments (which don't make it into the binary).
///
/// Algorithm (matches scripts/obfuscate_strings.py; changing the key means changing both and regenerating every blob):
///   obf[i] = plain[i] ^ key[i % key.count] ^ UInt8(i)
/// XOR is reversible, decoding is the same step. Strings are stored as base64. Self-check: `SayHere --obf-check`
/// (`--dump` prints the decoded content to check).
enum Obf {
    private static let key: [UInt8] = [0x5b, 0xa7, 0x13, 0xf2, 0x6e, 0xc4, 0x39, 0x8d,
                                       0x51, 0xbe, 0x02, 0xd6, 0x7a, 0x41, 0x9c, 0x28]

    private static func xor(_ data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count)
        for i in data.indices { out[i] = data[i] ^ key[i % key.count] ^ UInt8(truncatingIfNeeded: i) }
        return out
    }

    /// Decode one obfuscated string (base64). Returns an empty string if it can't be decoded (shouldn't happen).
    static func s(_ b64: String) -> String {
        guard let data = Data(base64Encoded: b64) else { return "" }
        return String(decoding: xor([UInt8](data)), as: UTF8.self)
    }

    /// The reverse: plaintext → obfuscated string (only for the --obf-check self-check's consistency check, not used on the real path)
    static func encode(_ string: String) -> String { Data(xor([UInt8](string.utf8))).base64EncodedString() }

    static func set(_ b64s: [String]) -> Set<String> { Set(b64s.map(s)) }
    static func list(_ b64s: [String]) -> [String] { b64s.map(s) }
}
