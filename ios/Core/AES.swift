import Foundation

/// AES-128 in CFB mode, which is how Reolink recorders encrypt everything. CFB
/// only ever runs the cipher forwards, so there's no inverse here.
struct AES128 {
    private let round: [UInt32] // 44 words of key

    /// The key must be 16 bytes.
    init(key: [UInt8]) {
        var w = (0..<4).map { i in key[(i * 4)..<(i * 4 + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        var constant: UInt32 = 1
        for i in 4..<44 {
            var t = w[i - 1]
            if i % 4 == 0 {
                t = t << 8 | t >> 24
                t = UInt32(Self.box[Int(t >> 24)]) << 24 | UInt32(Self.box[Int(t >> 16 & 255)]) << 16
                    | UInt32(Self.box[Int(t >> 8 & 255)]) << 8 | UInt32(Self.box[Int(t & 255)])
                t ^= constant << 24
                constant = constant << 1 ^ (constant & 0x80 != 0 ? 0x11b : 0)
            }
            w.append(w[i - 4] ^ t)
        }
        round = w
    }

    func encrypt(_ data: [UInt8], iv: [UInt8]) -> [UInt8] { cfb(data[...], iv: iv, decrypting: false) }
    func decrypt(_ data: ArraySlice<UInt8>, iv: [UInt8]) -> [UInt8] { cfb(data, iv: iv, decrypting: true) }

    private func cfb(_ data: ArraySlice<UInt8>, iv: [UInt8], decrypting: Bool) -> [UInt8] {
        let count = data.count
        guard count > 0 else { return [] }
        return [UInt8](unsafeUninitializedCapacity: count) { output, written in
            written = count
            data.withUnsafeBufferPointer { input in
                round.withUnsafeBufferPointer { k in
                    Self.table.withUnsafeBufferPointer { t in
                        Self.box.withUnsafeBufferPointer { box in
                            var s0 = Self.word(iv, 0), s1 = Self.word(iv, 4), s2 = Self.word(iv, 8), s3 = Self.word(iv, 12)
                            var i = 0
                            while i < count {
                                s0 ^= k[0]; s1 ^= k[1]; s2 ^= k[2]; s3 ^= k[3]
                                var r = 4
                                while r < 40 {
                                    let a = Self.mix(t, s0, s1, s2, s3) ^ k[r], b = Self.mix(t, s1, s2, s3, s0) ^ k[r + 1]
                                    let c = Self.mix(t, s2, s3, s0, s1) ^ k[r + 2], d = Self.mix(t, s3, s0, s1, s2) ^ k[r + 3]
                                    (s0, s1, s2, s3) = (a, b, c, d)
                                    r += 4
                                }
                                let a = Self.last(box, s0, s1, s2, s3) ^ k[40], b = Self.last(box, s1, s2, s3, s0) ^ k[41]
                                let c = Self.last(box, s2, s3, s0, s1) ^ k[42], d = Self.last(box, s3, s0, s1, s2) ^ k[43]
                                if count - i >= 16 {
                                    let w0 = Self.word(input, i), w1 = Self.word(input, i + 4)
                                    let w2 = Self.word(input, i + 8), w3 = Self.word(input, i + 12)
                                    let x0 = w0 ^ a, x1 = w1 ^ b, x2 = w2 ^ c, x3 = w3 ^ d
                                    Self.put(x0, output, i); Self.put(x1, output, i + 4)
                                    Self.put(x2, output, i + 8); Self.put(x3, output, i + 12)
                                    // The next block is mixed with this one's encrypted form.
                                    (s0, s1, s2, s3) = decrypting ? (w0, w1, w2, w3) : (x0, x1, x2, x3)
                                } else {
                                    for j in 0..<(count - i) {
                                        let key = j < 4 ? a : j < 8 ? b : c
                                        output[i + j] = input[i + j] ^ UInt8(truncatingIfNeeded: (j < 12 ? key : d) >> UInt32(24 - 8 * (j % 4)))
                                    }
                                }
                                i += 16
                            }
                        }
                    }
                }
            }
        }
    }

    @inline(__always) private static func word<B: RandomAccessCollection>(_ b: B, _ i: Int) -> UInt32 where B.Element == UInt8, B.Index == Int {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    @inline(__always) private static func put(_ w: UInt32, _ out: UnsafeMutableBufferPointer<UInt8>, _ i: Int) {
        out[i] = UInt8(truncatingIfNeeded: w >> 24)
        out[i + 1] = UInt8(truncatingIfNeeded: w >> 16)
        out[i + 2] = UInt8(truncatingIfNeeded: w >> 8)
        out[i + 3] = UInt8(truncatingIfNeeded: w)
    }

    @inline(__always) private static func mix(_ t: UnsafeBufferPointer<UInt32>, _ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 {
        let x = t[Int(b >> 16 & 255)], y = t[Int(c >> 8 & 255)], z = t[Int(d & 255)]
        return t[Int(a >> 24)] ^ (x >> 8 | x << 24) ^ (y >> 16 | y << 16) ^ (z >> 24 | z << 8)
    }

    @inline(__always) private static func last(_ box: UnsafeBufferPointer<UInt8>, _ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 {
        UInt32(box[Int(a >> 24)]) << 24 | UInt32(box[Int(b >> 16 & 255)]) << 16 | UInt32(box[Int(c >> 8 & 255)]) << 8 | UInt32(box[Int(d & 255)])
    }

    /// The standard's substitution box, worked out from its definition.
    private static let box: [UInt8] = {
        var box = [UInt8](repeating: 0x63, count: 256)
        var p: UInt8 = 1, q: UInt8 = 1
        repeat {
            p = p ^ p << 1 ^ (p & 0x80 != 0 ? 0x1b : 0) // p times 3
            q ^= q << 1 // q divided by 3
            q ^= q << 2
            q ^= q << 4
            if q & 0x80 != 0 { q ^= 0x09 }
            func turn(_ n: UInt8) -> UInt8 { q << n | q >> (8 - n) }
            box[Int(p)] = q ^ turn(1) ^ turn(2) ^ turn(3) ^ turn(4) ^ 0x63
        } while p != 1
        return box
    }()

    /// Substitution and column mixing in one step.
    private static let table: [UInt32] = box.map { s in
        let double = s << 1 ^ (s & 0x80 != 0 ? 0x1b : 0)
        return UInt32(double) << 24 | UInt32(s) << 16 | UInt32(s) << 8 | UInt32(double ^ s)
    }
}
