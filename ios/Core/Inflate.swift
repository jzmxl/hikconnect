/// Unpacks what was packed with zlib (RFC 1950 and 1951). Nil if it's damaged,
/// or more than 8 MB.
func inflate(_ data: [UInt8]) -> [UInt8]? {
    guard data.count > 6, data[0] & 15 == 8 else { return nil }
    var output: [UInt8] = []
    var at = 16 // in bits, after a header
    func bit() -> Int? {
        guard at >> 3 < data.count else { return nil }
        defer { at += 1 }
        return Int(data[at >> 3] >> UInt8(at & 7) & 1)
    }
    func bits(_ count: Int) -> Int? {
        var value = 0
        for i in 0..<count {
            guard let bit = bit() else { return nil }
            value |= bit << i
        }
        return value
    }
    /// How many codes there are of each length, and what they stand for in order.
    struct Codes {
        var counts = [Int](repeating: 0, count: 16), symbols: [Int] = []
        init(_ lengths: some Collection<Int>) {
            for length in lengths { counts[length] += 1 }
            counts[0] = 0
            symbols = lengths.enumerated().filter { $1 > 0 }.sorted { ($0.element, $0.offset) < ($1.element, $1.offset) }.map(\.offset)
        }
    }
    func symbol(_ codes: Codes) -> Int? {
        var code = 0, first = 0, index = 0
        for length in 1...15 {
            guard let bit = bit() else { return nil }
            code |= bit
            let count = codes.counts[length]
            if code - first < count { return codes.symbols[index + code - first] }
            index += count
            first = (first + count) << 1
            code <<= 1
        }
        return nil
    }
    let sizes = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    let sizeBits = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    let distances = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    while true {
        guard let isLast = bit(), let kind = bits(2) else { return nil }
        var literals = Codes([]), places = Codes([])
        switch kind {
        case 0:
            at = (at + 7) & ~7
            guard let size = bits(16), bits(16) != nil, at / 8 + size <= data.count else { return nil }
            output += data[(at / 8)..<(at / 8 + size)]
            at += size * 8
        case 1:
            literals = Codes((0..<288).map { $0 < 144 ? 8 : $0 < 256 ? 9 : $0 < 280 ? 7 : 8 })
            places = Codes([Int](repeating: 5, count: 30))
        case 2:
            guard let a = bits(5), let b = bits(5), let c = bits(4) else { return nil }
            var lengths = [Int](repeating: 0, count: 19)
            for i in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15].prefix(c + 4) {
                guard let length = bits(3) else { return nil }
                lengths[i] = length
            }
            let codes = Codes(lengths)
            lengths = []
            while lengths.count < a + b + 258 {
                guard let next = symbol(codes) else { return nil }
                switch next {
                case 16:
                    guard let last = lengths.last, let more = bits(2) else { return nil }
                    lengths += [Int](repeating: last, count: 3 + more)
                case 17, 18:
                    guard let more = bits(next == 17 ? 3 : 7) else { return nil }
                    lengths += [Int](repeating: 0, count: (next == 17 ? 3 : 11) + more)
                default: lengths.append(next)
                }
            }
            guard lengths.count == a + b + 258 else { return nil }
            literals = Codes(lengths[..<(a + 257)])
            places = Codes(lengths[(a + 257)...])
        default: return nil
        }
        while kind != 0 {
            guard let next = symbol(literals), output.count < 8 << 20 else { return nil }
            if next < 256 {
                output.append(UInt8(next))
            } else if next == 256 {
                break
            } else {
                guard next < 286, let more = bits(sizeBits[next - 257]), let place = symbol(places), place < 30,
                      let further = bits(place < 4 ? 0 : place / 2 - 1), distances[place] + further <= output.count else { return nil }
                let from = output.count - distances[place] - further
                for i in 0..<(sizes[next - 257] + more) { output.append(output[from + i]) }
            }
        }
        if isLast == 1 { return output }
    }
}
