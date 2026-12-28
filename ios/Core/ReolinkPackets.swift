import Foundation

/// The packets Reolink's servers and recorders exchange over UDP. How they and
/// everything above them work was learned from nodelink-js and reolink_aio, both
/// MIT-licensed; see the README.
enum ReolinkPacket: Equatable {
    /// Finding and holding on to a recorder. `tid` ties a reply to its question.
    case hello(tid: UInt32, xml: String)
    /// Everything up to `upTo` has arrived. `more` marks what has after that.
    case ack(connection: Int32, upTo: UInt32, more: [UInt8])
    /// The next part of a stream of bytes.
    case data(connection: Int32, id: UInt32, [UInt8])

    /// Fits what every network lets through.
    static let mtu = 1350
    static let mostData = mtu - 20
    static let nothingYet = UInt32.max

    private static let helloMagic: UInt32 = 0x2a87_cf3a, ackMagic: UInt32 = 0x2a87_cf20, dataMagic: UInt32 = 0x2a87_cf10

    var bytes: [UInt8] {
        switch self {
        case .hello(let tid, let xml):
            let body = Self.scramble(Array(xml.utf8), tid)
            return Self.words(Self.helloMagic, UInt32(body.count), 1, tid, Self.checksum(body)) + body
        case .ack(let connection, let upTo, let more):
            return Self.words(Self.ackMagic, UInt32(bitPattern: connection), 0, upTo == Self.nothingYet ? upTo : 0,
                              upTo, 0, UInt32(more.count)) + more
        case .data(let connection, let id, let body):
            return Self.words(Self.dataMagic, UInt32(bitPattern: connection), 0, id, UInt32(body.count)) + body
        }
    }

    init?(_ b: [UInt8]) {
        guard b.count >= 20 else { return nil }
        func body(from start: Int, count: UInt32) -> [UInt8]? {
            Int(count) <= b.count - start ? Array(b[start..<(start + Int(count))]) : nil
        }
        switch b.u32(0) {
        case Self.helloMagic:
            let tid = b.u32(12)
            guard let body = body(from: 20, count: b.u32(4)), Self.checksum(body) == b.u32(16) else { return nil }
            self = .hello(tid: tid, xml: String(decoding: Self.scramble(body, tid), as: UTF8.self))
        case Self.ackMagic:
            guard b.count >= 28, let more = body(from: 28, count: b.u32(24)) else { return nil }
            self = .ack(connection: Int32(bitPattern: b.u32(4)), upTo: b.u32(16), more: more)
        case Self.dataMagic:
            guard let body = body(from: 20, count: b.u32(16)) else { return nil }
            self = .data(connection: Int32(bitPattern: b.u32(4)), id: b.u32(12), body)
        default: return nil
        }
    }

    private static func words(_ words: UInt32...) -> [UInt8] { words.flatMap(\.littleEndianBytes) }

    /// Its own undoing.
    private static func scramble(_ body: [UInt8], _ tid: UInt32) -> [UInt8] {
        let key: [UInt32] = [0x1f2d_3c4b, 0x5a6c_7f8d, 0x3817_2e4b, 0x8271_635a, 0x863f_1a2b, 0xa5c6_f7d8, 0x8371_e1b4, 0x17f2_d3a5]
        let stream = key.flatMap { ($0 &+ tid).littleEndianBytes }
        return body.enumerated().map { $1 ^ stream[$0 % stream.count] }
    }

    /// CRC-32, but without the usual inversions.
    static func checksum(_ body: [UInt8]) -> UInt32 {
        body.reduce(0) { sum, byte in
            var c = (sum ^ UInt32(byte)) & 255
            for _ in 0..<8 { c = c & 1 != 0 ? 0xedb8_8320 ^ c >> 1 : c >> 1 }
            return c ^ sum >> 8
        }
    }
}

extension UInt32 {
    var littleEndianBytes: [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: self >> UInt32(8 * $0)) } }
}

extension RandomAccessCollection where Element == UInt8, Index == Int {
    /// Little-endian, from the collection's own start.
    func u32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }

    func u16(_ offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }
}

/// Just enough XML for Reolink's small, flat messages.
struct Tags {
    let text: Substring

    init<S: StringProtocol>(_ text: S) { self.text = Substring(text) }

    /// The insides of every element with this name.
    func all(_ name: String) -> [Tags] {
        var found: [Tags] = []
        var rest = text
        while let open = rest.range(of: "<\(name)") {
            rest = rest[open.upperBound...]
            guard let next = rest.first, next == ">" || next == " ", let end = rest.firstIndex(of: ">") else { continue }
            if rest[..<end].last == "/" { continue }
            let start = rest.index(after: end)
            guard let close = rest.range(of: "</\(name)>", range: start..<rest.endIndex) else { break }
            found.append(Tags(rest[start..<close.lowerBound]))
            rest = rest[close.upperBound...]
        }
        return found
    }

    subscript(_ name: String) -> Tags? { all(name).first }

    var value: String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (code, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: code, with: character)
        }
        return text
    }

    func int(_ name: String) -> Int? { self[name].flatMap { Int($0.value) } }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
