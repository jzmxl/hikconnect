import Foundation

/// How a recorder's messages are disguised or encrypted.
enum ReolinkCipher: Equatable {
    case plain
    /// A fixed pattern, used while logging in. It hides nothing.
    case pattern
    case aes([UInt8])

    private static let iv = Array("0123456789abcdef".utf8)

    static func key(nonce: String, password: String) -> [UInt8] {
        Array(md5Hex("\(nonce)-\(password)").uppercased().utf8.prefix(16))
    }

    func encrypt(_ data: [UInt8], channel: UInt8) -> [UInt8] {
        switch self {
        case .plain: data
        case .pattern: Self.pattern(data[...], channel)
        case .aes(let key): AES128(key: key).encrypt(data, iv: Self.iv)
        }
    }

    func decrypt(_ data: ArraySlice<UInt8>, channel: UInt8) -> [UInt8] {
        switch self {
        case .plain: Array(data)
        case .pattern: Self.pattern(data, channel)
        case .aes(let key): AES128(key: key).decrypt(data, iv: Self.iv)
        }
    }

    /// Recorders don't always use what was agreed, so this takes whichever
    /// way gives XML.
    func text(_ data: [UInt8], channel: UInt8) -> Tags? {
        for cipher in [self, .pattern, .plain] {
            let plain = cipher.decrypt(data[...], channel: channel)
            if plain.starts(with: Array("<?xml".utf8)) { return Tags(String(decoding: plain, as: UTF8.self)) }
        }
        return nil
    }

    private static func pattern(_ data: ArraySlice<UInt8>, _ channel: UInt8) -> [UInt8] {
        let key: [UInt8] = [0x1f, 0x2d, 0x3c, 0x4b, 0x5a, 0x69, 0x78, 0xff]
        return data.enumerated().map { $1 ^ key[(Int(channel) + $0) % 8] ^ channel }
    }
}

/// One message to or from a recorder.
struct ReolinkMessage: Equatable {
    var command: UInt32
    var channel: UInt8 = ReolinkMessage.wholeRecorder
    var stream: UInt8 = 0
    /// Replies carry their request's number, and so does all of its video.
    var number: UInt16 = 0
    var code: UInt16 = 0
    var kind = ReolinkMessage.modern
    var header: [UInt8] = []
    var body: [UInt8] = []

    static let wholeRecorder: UInt8 = 250
    static let greeting: UInt16 = 0x6514, modern: UInt16 = 0x6414
    private static let magic: [UInt8] = [0xf0, 0xde, 0xbc, 0x0a], otherMagic: [UInt8] = [0xa0, 0xcb, 0xed, 0x0f]

    var bytes: [UInt8] {
        var b = Self.magic + command.littleEndianBytes + UInt32(header.count + body.count).littleEndianBytes + [channel, stream]
        for value in [number, code, kind] { b += [UInt8(value & 255), UInt8(value >> 8)] }
        if kind != Self.greeting { b += UInt32(header.count).littleEndianBytes }
        return b + header + body
    }

    /// Splits a stream of bytes into messages.
    struct Reader {
        private var buffer: [UInt8] = []
        private var start = 0

        mutating func append(_ bytes: [UInt8]) {
            if start > 0 {
                buffer.removeFirst(start)
                start = 0
            }
            buffer += bytes
        }

        mutating func next() throws -> ReolinkMessage? {
            guard buffer.count - start >= 20 else { return nil }
            let b = buffer[start...]
            guard b.starts(with: ReolinkMessage.magic) || b.starts(with: ReolinkMessage.otherMagic) else { throw StreamFailure.lost }
            let size = Int(b.u32(8)), kind = b.u16(18)
            guard size < 32_000_000 else { throw StreamFailure.lost }
            var head = 24
            switch kind {
            case 0x6414, 0x0000, 0x6482: break
            case 0x6514, 0x6614: head = 20
            default:
                // Unheard of: longer if the extra number makes sense as one.
                guard b.count >= 24 || size == 0 else { return nil }
                if size == 0 || !(20...size).contains(Int(b.u32(20))) { head = 20 }
            }
            guard b.count >= head + size else { return nil }
            let whole = b[(start + head)..<(start + head + size)]
            let split = head == 24 ? min(Int(b.u32(20)), size) : 0
            let message = ReolinkMessage(command: b.u32(4), channel: b[start + 12], stream: b[start + 13], number: b.u16(14),
                                         code: b.u16(16), kind: kind, header: Array(whole.prefix(split)), body: Array(whole.dropFirst(split)))
            start += head + size
            return message
        }
    }
}

/// Takes pictures out of the way recorders package their video.
struct ReolinkVideo {
    private var buffer: [UInt8] = []
    private var builder: FrameBuilder?
    private var lastTime: UInt32?
    private var elapsed: UInt64 = 0 // millionths of a second

    /// Whether anyone's listening. If so, take what's been heard after every `add`.
    var keepsSound = false
    private var sounds: [Sound] = []

    mutating func takeSounds() -> [Sound] {
        defer { sounds = [] }
        return sounds
    }

    var isMidway: Bool { !buffer.isEmpty }

    static func startsItem<C: RandomAccessCollection>(_ b: C) -> Bool where C.Element == UInt8, C.Index == Int {
        guard b.count >= 4 else { return false }
        return switch b.u32(0) {
        case 0x3130_3031, 0x3230_3031, 0x6277_3530, 0x6277_3130: true // about the stream, and sound
        case 0x6364_3030...0x6364_3039, 0x6364_3130...0x6364_3139: b.count < 8 || b[b.startIndex + 4] == 0x48 // "H"
        default: false
        }
    }

    mutating func add(_ bytes: [UInt8]) -> [Frame] {
        buffer += bytes
        var frames: [Frame] = []
        var at = 0
        while buffer.count - at >= 8 {
            let rest = buffer[at...]
            guard Self.startsItem(rest) else {
                // Some recorders put other things in between.
                at = (at + 1..<buffer.count - 3).first { Self.startsItem(buffer[$0...]) } ?? buffer.count - 3
                continue
            }
            let magic = rest.u32(0)
            if magic == 0x3130_3031 || magic == 0x3230_3031 {
                guard rest.count >= 32 else { break }
                at += 32
            } else if magic >> 16 == 0x6277 {
                let size = 8 + padded(Int(rest.u16(4)))
                guard rest.count >= size else { break }
                if keepsSound {
                    let body = rest.dropFirst(8).prefix(Int(rest.u16(4)))
                    sounds += magic == 0x6277_3530 ? ReolinkSound.aac(body) : ReolinkSound.adpcm(body)
                }
                at += size
            } else {
                guard rest.count >= 24 else { break }
                let size = Int(rest.u32(8)), extra = Int(rest.u32(12))
                guard size < 16_000_000, extra < 65536 else {
                    at += 4
                    continue
                }
                guard rest.count >= 24 + extra + padded(size) else { break }
                let start = at + 24 + extra
                if var frame = picture(buffer[start..<(start + size)], isH265: rest[at + 7] == 0x35, time: rest.u32(16)) {
                    if extra >= 4, frame.isKeyframe, case let seconds = rest.u32(24), seconds > 1_000_000_000 {
                        frame.taken = Date(timeIntervalSince1970: Double(seconds))
                    }
                    frames.append(frame)
                }
                at = start + padded(size)
            }
        }
        buffer.removeFirst(min(at, buffer.count))
        return frames
    }

    private func padded(_ size: Int) -> Int { (size + 7) / 8 * 8 }

    private mutating func picture(_ data: ArraySlice<UInt8>, isH265: Bool, time: UInt32) -> Frame? {
        let codec = isH265 ? Codec.h265 : .h264
        if builder?.format.codec != codec { builder = FrameBuilder(format: VideoFormat(codec: codec)) }
        // The recorder's clock goes back to nothing every 71 minutes.
        if let lastTime { elapsed += UInt64(max(0, Int32(bitPattern: time &- lastTime))) }
        lastTime = time
        return builder?.build(splitAnnexB(data), time: UInt32(truncatingIfNeeded: elapsed * 9 / 100))
    }
}

/// The parts of a picture, which are separated by 0, 0, 1.
func splitAnnexB(_ data: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
    var starts: [(mark: Int, body: Int)] = []
    data.withUnsafeBufferPointer { b in
        var i = 2
        while i < b.count {
            // Only every third byte needs a look until one is small.
            if b[i] > 1 { i += 3 } else if b[i] == 1, b[i - 1] == 0, b[i - 2] == 0 { starts.append((i - 2, i + 1)); i += 3 } else { i += 1 }
        }
    }
    return starts.indices.compactMap { n in
        let from = data.startIndex + starts[n].body
        var to = n + 1 < starts.count ? data.startIndex + starts[n + 1].mark : data.endIndex
        while to > from, data[to - 1] == 0 { to -= 1 }
        return to > from ? data[from..<to] : nil
    }
}
