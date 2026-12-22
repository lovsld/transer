import Foundation

/// 128-bit ULID: 48-bit millisecond timestamp + 80 random bits, Crockford
/// base32 (26 chars, no I/l/o/u). Lexicographic order = creation order.
/// Monotonic within the same millisecond: the random part is incremented.
/// (UInt128 needs macOS 15; the 80 random bits are stored as hi20/lo60 so
/// each half maps to whole base32 chars — minimum target is macOS 14.)
enum ULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let lo60Mask: UInt64 = (1 << 60) &- 1
    private static let lock = NSLock()
    private static var lastMS = 0
    private static var lastHi: UInt32 = 0 // top 20 bits
    private static var lastLo: UInt64 = 0 // bottom 60 bits

    static func make(date: Date = Date()) -> String {
        lock.lock(); defer { lock.unlock() }
        let ms = Int(date.timeIntervalSince1970 * 1000)
        if ms == lastMS {
            lastLo &+= 1
            if lastLo > lo60Mask { lastLo &= lo60Mask; lastHi = lastHi &+ 1 & 0xFFFFF }
        } else {
            lastMS = ms
            lastHi = UInt32.random(in: 0...0xFFFFF)
            lastLo = UInt64.random(in: 0...lo60Mask)
        }
        let hi = lastHi, lo = lastLo & lo60Mask

        var chars = [Character](repeating: "0", count: 26)
        // 48-bit timestamp, big-endian → 10 base32 chars
        var t = ms
        for k in stride(from: 9, through: 0, by: -1) {
            chars[k] = alphabet[t % 32]
            t /= 32
        }
        // 20 random bits → 4 chars, 60 random bits → 12 chars
        for k in 0..<4 {
            chars[10 + k] = alphabet[Int((hi >> UInt32((3 - k) * 5)) & 0x1F)]
        }
        for k in 0..<12 {
            chars[14 + k] = alphabet[Int((lo >> UInt64((11 - k) * 5)) & 0x1F)]
        }
        return String(chars)
    }
}