import Foundation

/// MD5, only because RTSP's login scheme is defined in terms of it.
func md5Hex(_ text: String) -> String {
    var bytes = Array(text.utf8)
    let bitCount = UInt64(bytes.count) * 8
    bytes.append(0x80)
    while bytes.count % 64 != 56 { bytes.append(0) }
    for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: bitCount >> (8 * UInt64(i)))) }

    var state: [UInt32] = [0x6745_2301, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476]
    for start in stride(from: 0, to: bytes.count, by: 64) {
        // Spelt out, because older Macs give up on working out the types.
        var words = [UInt32](repeating: 0, count: 16)
        for i in 0..<64 {
            let byte = UInt32(bytes[start + i])
            words[i / 4] |= byte << UInt32(i % 4 * 8)
        }
        var (a, b, c, d) = (state[0], state[1], state[2], state[3])
        for i in 0..<64 {
            let mix: UInt32
            let word: Int
            switch i / 16 {
            case 0: (mix, word) = ((b & c) | (~b & d), i)
            case 1: (mix, word) = ((d & b) | (~d & c), (5 * i + 1) % 16)
            case 2: (mix, word) = (b ^ c ^ d, (3 * i + 5) % 16)
            default: (mix, word) = (c ^ (b | ~d), (7 * i) % 16)
            }
            let sum = a &+ mix &+ md5Constants[i] &+ words[word]
            let shift = md5Shifts[i / 16][i % 4]
            (a, d, c, b) = (d, c, b, b &+ (sum << shift | sum >> (32 - shift)))
        }
        state[0] &+= a
        state[1] &+= b
        state[2] &+= c
        state[3] &+= d
    }
    return state.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> UInt32(8 * $0)) } }
        .map { String(format: "%02x", $0) }.joined()
}

private let md5Shifts: [[UInt32]] = [[7, 12, 17, 22], [5, 9, 14, 20], [4, 11, 16, 23], [6, 10, 15, 21]]
private let md5Constants: [UInt32] = (0..<64).map { UInt32(abs(sin(Double($0 + 1))) * 4_294_967_296) }
