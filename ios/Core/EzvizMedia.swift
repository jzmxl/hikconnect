import Foundation

/// Pictures and sound out of what EZVIZ passes on from a camera. Some cameras
/// send packets as over RTSP, and others one long stream of the kind DVDs have.
struct EzvizMedia {
    private enum Way { case unknown, packets(EzvizPackets), stream(EzvizProgram) }

    private var way = Way.unknown
    private var pictures: EzvizPictures

    init(code: String?, isSaidLocked: Bool) { pictures = EzvizPictures(code: code, isSaidLocked: isSaidLocked) }

    mutating func add(_ body: ArraySlice<UInt8>) throws -> [StreamEvent] {
        if case .unknown = way {
            let b = Array(body.prefix(4))
            guard b.count == 4 else { return [] }
            if b == [0, 0, 1, 0xba] { way = .stream(EzvizProgram()) } else if b[0] >> 6 == 2 { way = .packets(EzvizPackets()) }
        }
        switch way {
        case .unknown: return []
        case .packets(var packets):
            way = .unknown // so there's only one copy
            defer { way = .packets(packets) }
            return try packets.add(Array(body), &pictures)
        case .stream(var program):
            way = .unknown
            defer { way = .stream(program) }
            return try program.add(body, &pictures)
        }
    }

    /// The last picture, once nothing more is coming.
    mutating func finish() throws -> [StreamEvent] {
        guard case .stream(var program) = way else { return [] }
        return try program.finish(&pictures)
    }
}

/// What kind of video or sound it is, in numbers both ways share.
private enum EzvizKind {
    case video, aac, aLaw, muLaw, other

    init(_ number: UInt8) {
        switch number {
        case 0x1b, 0x24, 0xb0, 0xb2: self = .video
        case 0x0f: self = .aac
        case 0x90: self = .aLaw
        case 0x91: self = .muLaw
        default: self = .other
        }
    }

    func sounds(_ data: ArraySlice<UInt8>) -> [Sound] {
        switch self {
        case .aLaw: [Sound(samples: data.map(G711.aLaw), rate: 8000)]
        case .muLaw: [Sound(samples: data.map(G711.muLaw), rate: 8000)]
        default: []
        }
    }
}

/// RTP packets, with what's in them described in their own headers.
private struct EzvizPackets {
    private var kinds: [UInt8: EzvizKind] = [0: .muLaw, 8: .aLaw, 104: .aac, 112: .other]
    private var rate = 16000, channels = 1
    private var nals: [[UInt8]] = []
    private var fragment: [UInt8]?
    private var time: UInt32?
    private var lastSequence: UInt16?
    private var codec: Codec?

    mutating func add(_ p: [UInt8], _ pictures: inout EzvizPictures) throws -> [StreamEvent] {
        guard let packet = RTPPacket(p) else { return [] }
        describe(p)
        let number = p[1] & 0x7f, body = packet.body
        // Pictures come as 96 even when they're announced as something else.
        switch number == 96 ? .video : kinds[number] ?? .other {
        case .other: return []
        case .aLaw: return EzvizKind.aLaw.sounds(body).map(StreamEvent.sound)
        case .muLaw: return EzvizKind.muLaw.sounds(body).map(StreamEvent.sound)
        case .aac:
            // The size of the size, the size, and then the sound (RFC 3640).
            let b = Array(body)
            guard b.count > 4, b[0] == 0, b[1] == 16 else { return [] }
            let size = (Int(b[2]) << 8 | Int(b[3])) >> 3
            guard size > 0, size <= b.count - 4 else { return [] }
            return pictures.open(Sound(kind: .aac, rate: rate, channels: channels, data: Data(b[4..<4 + size]))).map { [.sound($0)] } ?? []
        case .video:
            var events: [StreamEvent] = []
            if let time, time != packet.time { events += try finish(&pictures) }
            time = packet.time
            if let lastSequence, packet.sequence != lastSequence &+ 1 { fragment = nil }
            lastSequence = packet.sequence
            unpack(Array(body), isLast: packet.isLast)
            if packet.isLast { events += try finish(&pictures) }
            return events
        }
    }

    private mutating func finish(_ pictures: inout EzvizPictures) throws -> [StreamEvent] {
        defer { (nals, fragment) = ([], nil) }
        guard !nals.isEmpty else { return [] }
        return try pictures.build(nals, time: time ?? 0).map { [.frame($0)] } ?? []
    }

    /// Labelled notes in a packet's header.
    private mutating func describe(_ p: [UInt8]) {
        guard p[0] & 0x10 != 0 else { return }
        let start = 16 + Int(p[0] & 0x0f) * 4
        guard p.count >= start else { return }
        let end = min(p.count, start + (Int(p[start - 2]) << 8 | Int(p[start - 1])) * 4)
        var i = start
        while i + 2 <= end {
            let next = i + 2 + Int(p[i + 1])
            guard next <= end else { return }
            if p[i] == 0x45, next - i >= 4 {
                kinds[p[i + 3] & 0x7f] = EzvizKind(p[i + 2])
            } else if p[i] == 0x43, next - i >= 12 {
                let new = Int(p[i + 5]) << 14 | Int(p[i + 6]) << 6 | Int(p[i + 7]) >> 2
                if (0..<12).contains(where: { aacRate($0) == new }) { (rate, channels) = (new, Int(p[i + 4] & 1) + 1) }
            }
            i = next
        }
    }

    // MARK: Pictures in pieces (RFC 6184 and 7798, less strictly)

    private mutating func unpack(_ b: [UInt8], isLast: Bool) {
        guard b.count > 2 else { return }
        // It has to begin with settings anyway, which are never in pieces.
        if let known = EzvizPictures.codec(of: b) ?? sniff(b) { codec = codec ?? known }
        guard let codec else { return }
        switch (codec, codec.type(of: b)) {
        case (.h264, 24): split(b, from: 1)
        case (.h265, 48): split(b, from: 2)
        case (.h264, 28):
            if b[1] & 0x80 != 0 { fragment = [b[0] & 0xe0 | b[1] & 0x1f] }
            fragment?.append(contentsOf: b[2...])
            if b[1] & 0x40 != 0 { endFragment() }
        case (.h265, 49):
            if b.count > 3, b[2] & 0x80 != 0, b[2] & 0x40 == 0, fragment == nil {
                fragment = [b[0] & 0x81 | (b[2] & 0x3f) << 1, b[1]] + b[3...]
                return
            }
            guard let first = fragment?.first else { return }
            // Some cameras leave out which piece it is, or put the part's own
            // header there.
            let isMarked = b.count > 3 && [first >> 1 & 0x3f, first & 0xbf].contains(b[2] & 0xbf)
            fragment?.append(contentsOf: b[(isMarked ? 3 : 2)...])
            if isMarked ? b[2] & 0x40 != 0 : isLast { endFragment() }
        case (.h264, 1...23), (.h265, 0...40):
            fragment = nil
            nals.append(b)
        default: break
        }
    }

    /// Several small parts in one packet: what the first of them is.
    private func sniff(_ b: [UInt8]) -> Codec? {
        if b[0] & 0x7f == 0x60, b[1] == 1, b.count > 4 { return EzvizPictures.codec(of: b[4...]) }
        if b[0] & 0x9f == 24, b.count > 5 { return EzvizPictures.codec(of: b[3...]) }
        return nil
    }

    private mutating func endFragment() {
        if let fragment { nals.append(fragment) }
        fragment = nil
    }

    private mutating func split(_ b: [UInt8], from start: Int) {
        fragment = nil
        var i = start
        while i + 2 < b.count {
            let size = Int(b[i]) << 8 | Int(b[i + 1])
            i += 2
            guard size > 0, i + size <= b.count else { return }
            nals.append(Array(b[i..<(i + size)]))
            i += size
        }
    }
}

/// An MPEG program stream (ISO 13818-1).
private struct EzvizProgram {
    private var buffer: [UInt8] = []
    private var at = 0
    private var picture: [UInt8] = []
    private var time: UInt32?
    private var soundKind = EzvizKind.other
    /// The last thing was part of a picture, which may go on for longer than it says.
    private var isInPicture = false

    mutating func add(_ body: ArraySlice<UInt8>, _ pictures: inout EzvizPictures) throws -> [StreamEvent] {
        buffer.append(contentsOf: body)
        var events: [StreamEvent] = []
        while try next(&events, &pictures) {}
        if at > 1 << 16 || at == buffer.count {
            buffer.removeFirst(at)
            at = 0
        }
        return events
    }

    mutating func finish(_ pictures: inout EzvizPictures) throws -> [StreamEvent] {
        // Whatever is left belongs to the last picture, unless it's their goodbye.
        if isInPicture, buffer.count - at > 13 { picture += buffer[at...] }
        (buffer, at) = ([], 0)
        return try finishPicture(&pictures)
    }

    private mutating func finishPicture(_ pictures: inout EzvizPictures) throws -> [StreamEvent] {
        defer { picture = [] }
        guard !picture.isEmpty else { return [] }
        return try pictures.build(stream: picture, time: time ?? 0).map { [.frame($0)] } ?? []
    }

    /// Whether something begins here. Nil if there's too little to tell.
    private func begins(_ i: Int) -> Bool? {
        let b = buffer
        guard i + 4 <= b.count else { return nil }
        guard b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 else { return false }
        switch b[i + 3] {
        case 0xba:
            guard i + 14 <= b.count else { return nil }
            return b[i + 4] & 0xc4 == 0x44 && b[i + 6] & 4 == 4 && b[i + 8] & 4 == 4 && b[i + 12] & 1 == 1 && b[i + 13] & 0xf8 == 0xf8
        case 0xbb, 0xbc, 0xbe, 0xbf: return true
        case 0xbd, 0xc0...0xef:
            guard i + 9 <= b.count else { return nil }
            return b[i + 6] & 0xc0 == 0x80
        default: return false
        }
    }

    /// Takes one thing, or returns false if it isn't all here yet.
    private mutating func next(_ events: inout [StreamEvent], _ pictures: inout EzvizPictures) throws -> Bool {
        guard let isStart = begins(at) else { return false }
        guard isStart else {
            // On to the next start. Up to there it's still the picture.
            var i = at + 1
            search: while true {
                while i + 2 < buffer.count, !(buffer[i] == 0 && buffer[i + 1] == 0 && buffer[i + 2] == 1) { i += 1 }
                switch i + 2 < buffer.count ? begins(i) : nil {
                case nil: break search
                case true?: break search
                case false?: i += 1
                }
            }
            guard i > at else { return false }
            if isInPicture { picture += buffer[at..<i] }
            at = i
            return i + 4 <= buffer.count && begins(i) != nil
        }
        let kind = buffer[at + 3]
        if kind == 0xba {
            let end = at + 14 + Int(buffer[at + 13] & 7)
            guard end <= buffer.count else { return false }
            (at, isInPicture) = (end, false)
            return true
        }
        guard at + 6 <= buffer.count else { return false }
        let size = Int(buffer[at + 4]) << 8 | Int(buffer[at + 5]), end = at + 6 + size
        guard end <= buffer.count, kind < 0xc0 || size > 0 || at + 9 + Int(buffer[at + 8]) <= buffer.count else { return false }
        defer { at = max(at, end) }
        isInPicture = false
        switch kind {
        case 0xbc: readMap(buffer[(at + 6)..<end])
        case 0xc0...0xef:
            let start = at + 9 + Int(buffer[at + 8])
            guard size == 0 || start <= end else { return true }
            let isPicture = kind >= 0xe0
            if isPicture {
                if buffer[at + 7] & 0x80 != 0, start >= at + 14 {
                    let t = buffer[(at + 9)..<(at + 14)].map(UInt32.init)
                    let new = (t[0] >> 1 & 7) << 30 | t[1] << 22 | (t[2] >> 1) << 15 | t[3] << 7 | t[4] >> 1
                    if new != time { events += try finishPicture(&pictures) }
                    time = new
                }
                isInPicture = true
                // With no size it goes on until something else begins.
                if size > 0 { picture += buffer[start..<end] } else { at = start }
            } else if size > 0 {
                let body = buffer[start..<end]
                let sounds = body.first == 0xff ? ReolinkSound.aac(body).compactMap { pictures.open($0) } : soundKind.sounds(body)
                events += sounds.map(StreamEvent.sound)
            }
        default: break
        }
        return true
    }

    /// Says what each part of the stream is.
    private mutating func readMap(_ map: ArraySlice<UInt8>) {
        let b = Array(map)
        guard b.count > 6 else { return }
        var i = 4 + (Int(b[2]) << 8 | Int(b[3])) + 2
        while i + 4 <= b.count - 4 {
            if (0xc0...0xdf).contains(b[i + 1]) { soundKind = EzvizKind(b[i]) }
            i += 4 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
        }
    }
}
