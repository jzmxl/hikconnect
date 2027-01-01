import Foundation

/// Somebody's public key, for sending them something only they can read (RSA).
struct RSAKey {
    /// Least significant first.
    private let modulus: [UInt32]
    private let exponent: UInt32
    let size: Int

    /// Takes a key as certificates have it, in Base64.
    init?(_ text: String) {
        guard let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters) else { return nil }
        let b = [UInt8](data)
        /// What's inside the thing at a place, if it's the right kind.
        func inside(_ at: Int, _ kind: UInt8) -> Range<Int>? {
            guard at + 2 < b.count, b[at] == kind else { return nil }
            var size = Int(b[at + 1]), start = at + 2
            if size > 127 {
                let count = size - 128
                guard (1...2).contains(count), start + count < b.count else { return nil }
                size = b[start..<start + count].reduce(0) { $0 << 8 | Int($1) }
                start += count
            }
            return start + size <= b.count ? start..<start + size : nil
        }
        guard let all = inside(0, 0x30), let kind = inside(all.lowerBound, 0x30), let bits = inside(kind.upperBound, 3),
              let key = inside(bits.lowerBound + 1, 0x30), let n = inside(key.lowerBound, 2), let e = inside(n.upperBound, 2), e.count <= 4 else { return nil }
        let number = b[n].drop { $0 == 0 }
        guard (128...512).contains(number.count), number.count % 4 == 0, number.last! & 1 == 1 else { return nil }
        size = number.count
        exponent = b[e].reduce(0) { $0 << 8 | UInt32($1) }
        modulus = Self.words(Array(number))
    }

    private static func words(_ b: [UInt8]) -> [UInt32] {
        stride(from: b.count - 4, through: 0, by: -4).map { i in b[i..<i + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    }

    /// Nil if it's too long (PKCS #1 v1.5).
    func encrypt(_ message: [UInt8]) -> [UInt8]? {
        guard message.count + 11 <= size, exponent > 0 else { return nil }
        let filling = (0..<size - message.count - 3).map { _ in UInt8.random(in: 1...255) }
        let base = Self.words([0, 2] + filling + [0] + message)
        var result = base
        for bit in String(exponent, radix: 2).dropFirst() {
            result = multiply(result, result)
            if bit == "1" { result = multiply(result, base) }
        }
        return result.reversed().flatMap { word in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> UInt32($0)) } }
    }

    /// Doubling and adding, so the numbers never grow longer than the key.
    private func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        let count = modulus.count
        var r = [UInt32](repeating: 0, count: count)
        r.withUnsafeMutableBufferPointer { r in
            modulus.withUnsafeBufferPointer { n in
                b.withUnsafeBufferPointer { b in
                    func reduce(_ isOver: Bool) {
                        if !isOver {
                            var i = count - 1
                            while i > 0, r[i] == n[i] { i -= 1 }
                            guard r[i] >= n[i] else { return }
                        }
                        var borrow: UInt64 = 0
                        for i in 0..<count {
                            let d = UInt64(r[i]) &- UInt64(n[i]) &- borrow
                            r[i] = UInt32(truncatingIfNeeded: d)
                            borrow = d >> 63
                        }
                    }
                    for word in a.reversed() {
                        for bit in stride(from: UInt32(31), through: 0, by: -1) {
                            var carry: UInt32 = 0
                            for i in 0..<count {
                                let next = r[i] >> 31
                                r[i] = r[i] << 1 | carry
                                carry = next
                            }
                            reduce(carry == 1)
                            guard word >> bit & 1 == 1 else { continue }
                            var sum: UInt64 = 0
                            for i in 0..<count {
                                sum += UInt64(r[i]) + UInt64(b[i])
                                r[i] = UInt32(truncatingIfNeeded: sum)
                                sum >>= 32
                            }
                            reduce(sum == 1)
                        }
                    }
                }
            }
        }
        return r
    }
}
