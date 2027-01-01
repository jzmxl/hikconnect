import Foundation

/// The numbered fields of EZVIZ's messages (protocol buffers).
struct Fields {
    private(set) var bytes: [UInt8] = []

    mutating func add(_ number: Int, _ value: Int) {
        put(number << 3)
        put(value)
    }

    mutating func add(_ number: Int, _ text: String) {
        put(number << 3 | 2)
        put(text.utf8.count)
        bytes += text.utf8
    }

    private mutating func put(_ value: Int) {
        var value = UInt64(value)
        while value > 127 {
            bytes.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        bytes.append(UInt8(value))
    }

    /// Numbers and texts by their field. Anything else is passed over.
    static func read(_ b: ArraySlice<UInt8>) -> (numbers: [Int: Int], texts: [Int: String]) {
        var numbers: [Int: Int] = [:], texts: [Int: String] = [:]
        var i = b.startIndex
        func number() -> Int? {
            var value: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 64, by: 7) {
                guard i < b.endIndex else { return nil }
                value |= UInt64(b[i] & 127) << shift
                i += 1
                if b[i - 1] < 128 { return Int(truncatingIfNeeded: value) }
            }
            return nil
        }
        while let key = number() {
            switch key & 7 {
            case 0: numbers[key >> 3] = number()
            case 1: i += 8
            case 2:
                guard let size = number(), size >= 0, size <= b.endIndex - i else { return (numbers, texts) }
                texts[key >> 3] = String(decoding: b[i..<i + size], as: UTF8.self)
                i += size
            case 5: i += 4
            default: return (numbers, texts)
            }
        }
        return (numbers, texts)
    }
}

/// Asks EZVIZ's relay for a camera's video and takes it apart, without knowing
/// about connections. A relay often sends us on to another.
struct EzvizRelay {
    enum Event: Equatable {
        case send([UInt8])
        /// Hang up and ask there instead.
        case goTo(url: String, key: String)
        /// It said no.
        case refused(Int)
        case playing
        case media(ArraySlice<UInt8>)
    }

    private let url: String, key: String?, isReplay: Bool
    private var buffer: [UInt8] = []
    private var session: String?

    init(url: String, key: String? = nil, isReplay: Bool) { (self.url, self.key, self.isReplay) = (url, key, isReplay) }

    private static func packet(_ code: Int, _ body: [UInt8]) -> [UInt8] {
        [0x24, 0, UInt8(body.count >> 8), UInt8(body.count & 255), 0, 0, UInt8(code >> 8), UInt8(code & 255)] + body
    }

    func start() -> [UInt8] {
        let version = isReplay ? "v3.9.0.20251120" : "v3.6.3.20221124"
        var fields = Fields()
        fields.add(1, url)
        if let key { fields.add(2, key) }
        fields.add(3, version)
        fields.add(4, 0)
        fields.add(6, version)
        if isReplay { fields.add(8, 10) }
        return Self.packet(0x13b, fields.bytes)
    }

    /// Every five seconds, or it stops.
    func keepAlive() -> [UInt8]? { session.map { Self.packet(0x132, Self.named($0)) } }

    private static func named(_ session: String) -> [UInt8] {
        var fields = Fields()
        fields.add(1, session)
        return fields.bytes
    }

    mutating func receive(_ data: ArraySlice<UInt8>) throws -> [Event] {
        buffer += data
        var events: [Event] = [], at = 0
        while buffer.count - at >= 8 {
            guard buffer[at] == 0x24 else { throw StreamFailure.lost }
            let end = at + 8 + (Int(buffer[at + 2]) << 8 | Int(buffer[at + 3]))
            guard end <= buffer.count else { break }
            let body = buffer[(at + 8)..<end]
            switch (buffer[at + 1], Int(buffer[at + 6]) << 8 | Int(buffer[at + 7])) {
            case (0, 0x13c):
                let (numbers, texts) = Fields.read(body), result = numbers[1] ?? 0
                if result == 0 {
                    session = texts[4]
                    events.append(.playing)
                } else if let url = texts[7], let key = texts[5], !url.isEmpty, !key.isEmpty {
                    events.append(.goTo(url: url, key: key))
                } else {
                    events.append(.refused(result))
                }
            case (0, 0x132):
                if let session { events.append(.send(Self.packet(0x133, Self.named(session)))) }
            case (1, _), (2, _): events.append(.media(body))
            default: break
            }
            at = end
        }
        buffer.removeFirst(at)
        return events
    }
}

extension StreamFailure {
    /// What a relay means by a number.
    init(ezviz code: Int) {
        self = switch code % 1000 {
        case 404, 405, 452, 544: .cameraOffline
        case 409: .privacyOn
        case 410, 416, 546, 549: .cameraBusy
        case 402, 415, 451, 492: .noSuchStream
        default: .refused
        }
    }
}
