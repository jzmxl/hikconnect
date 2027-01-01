import Foundation

enum Codec: Equatable {
    case h264, h265

    func type<C: Collection>(of nal: C) -> Int where C.Element == UInt8 {
        guard let first = nal.first else { return -1 }
        return self == .h264 ? Int(first & 0x1f) : Int(first >> 1 & 0x3f)
    }

    enum Kind { case keyframe, picture, vps, sps, pps, other }

    func kind<C: Collection>(of nal: C) -> Kind where C.Element == UInt8 {
        switch (self, type(of: nal)) {
        case (.h264, 5), (.h265, 16...21): .keyframe
        case (.h264, 1...4), (.h265, 0...9): .picture
        case (.h264, 7), (.h265, 33): .sps
        case (.h264, 8), (.h265, 34): .pps
        case (.h265, 32): .vps
        default: .other
        }
    }
}

/// What a decoder needs before it can show anything.
struct VideoFormat: Equatable {
    var codec: Codec
    var vps: [UInt8] = []
    var sps: [UInt8] = []
    var pps: [UInt8] = []

    var isComplete: Bool { !sps.isEmpty && !pps.isEmpty && (codec == .h264 || !vps.isEmpty) }
    var parameterSets: [[UInt8]] { codec == .h264 ? [sps, pps] : [vps, sps, pps] }
}

/// One whole picture, with each part preceded by its 4-byte length.
struct Frame: Equatable {
    var format: VideoFormat
    var isKeyframe: Bool
    var data: Data
    /// The camera's clock, 90,000 ticks a second.
    var time: UInt32 = 0
    /// When it was taken by the recorder's wall clock (see NVRTime), to the
    /// second. Only Reolink says, and only with whole pictures.
    var taken: Date?
}

/// One packet of a camera's video or sound (RFC 3550).
struct RTPPacket {
    let isLast: Bool
    let sequence: UInt16
    let time: UInt32
    let body: ArraySlice<UInt8>

    init?(_ p: [UInt8]) {
        guard p.count >= 12, p[0] >> 6 == 2 else { return nil }
        var start = 12 + Int(p[0] & 0x0f) * 4
        if p[0] & 0x10 != 0 {
            guard p.count >= start + 4 else { return nil }
            start += 4 + (Int(p[start + 2]) << 8 | Int(p[start + 3])) * 4
        }
        let end = p[0] & 0x20 != 0 ? p.count - Int(p[p.count - 1]) : p.count
        guard start < end else { return nil }
        isLast = p[1] & 0x80 != 0
        sequence = UInt16(p[2]) << 8 | UInt16(p[3])
        time = p[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        body = p[start..<end]
    }
}

/// Rebuilds pictures from RTP packets (RFC 6184 for H.264, RFC 7798 for H.265).
struct FrameAssembler {
    private var builder: FrameBuilder
    private var nals: [[UInt8]] = []
    private var fragment: [UInt8]?
    private var timestamp: UInt32?
    private var lastSequence: UInt16?
    var format: VideoFormat { builder.format }

    init(format: VideoFormat) { builder = FrameBuilder(format: format) }

    /// Usually returns nothing or one frame. Returns two when a packet both
    /// reveals that the last picture ended and completes one itself.
    mutating func add(packet p: [UInt8]) -> [Frame] {
        guard let p = RTPPacket(p) else { return [] }
        var frames: [Frame] = []
        if let timestamp, timestamp != p.time { frames += finish() }
        timestamp = p.time
        if let lastSequence, p.sequence != lastSequence &+ 1 { fragment = nil }
        lastSequence = p.sequence

        unpack(p.body)
        if p.isLast { frames += finish() }
        return frames
    }

    private mutating func unpack(_ body: ArraySlice<UInt8>) {
        let b = Array(body)
        switch (format.codec, format.codec.type(of: b)) {
        case (.h264, 24): split(b, from: 1)
        case (.h265, 48): split(b, from: 2)
        case (.h264, 28):
            guard b.count > 2 else { return }
            join(b[2...], header: [b[0] & 0xe0 | b[1] & 0x1f], flags: b[1])
        case (.h265, 49):
            guard b.count > 3 else { return }
            join(b[3...], header: [b[0] & 0x81 | (b[2] & 0x3f) << 1, b[1]], flags: b[2])
        case (.h264, 1...23), (.h265, 0...40): nals.append(b)
        default: break
        }
    }

    /// Several small parts in one packet.
    private mutating func split(_ b: [UInt8], from start: Int) {
        var i = start
        while i + 2 < b.count {
            let size = Int(b[i]) << 8 | Int(b[i + 1])
            i += 2
            guard size > 0, i + size <= b.count else { return }
            nals.append(Array(b[i..<(i + size)]))
            i += size
        }
    }

    /// One large part over several packets.
    private mutating func join(_ piece: ArraySlice<UInt8>, header: [UInt8], flags: UInt8) {
        if flags & 0x80 != 0 { fragment = header }
        guard fragment != nil else { return }
        fragment?.append(contentsOf: piece)
        if flags & 0x40 != 0, let whole = fragment {
            nals.append(whole)
            fragment = nil
        }
    }

    private mutating func finish() -> [Frame] {
        defer { nals = [] }
        return builder.build(nals, time: timestamp ?? 0).map { [$0] } ?? []
    }
}

/// Makes frames of a picture's parts, keeping the decoder's settings up to date.
struct FrameBuilder {
    private(set) var format: VideoFormat
    private var started = false // a decoder can only begin at a keyframe

    init(format: VideoFormat) { self.format = format }

    mutating func build<S: Sequence>(_ nals: S, time: UInt32) -> Frame? where S.Element: RandomAccessCollection, S.Element.Element == UInt8, S.Element.Index == Int {
        var data = Data()
        var isKeyframe = false
        for nal in nals {
            let kind = format.codec.kind(of: nal)
            switch kind {
            case .vps: format.vps = Array(nal)
            case .sps: format.sps = Array(nal)
            case .pps: format.pps = Array(nal)
            case .other: break
            case .keyframe, .picture:
                if kind == .keyframe { isKeyframe = true }
                withUnsafeBytes(of: UInt32(nal.count).bigEndian) { data.append(contentsOf: $0) }
                data.append(contentsOf: nal)
            }
        }
        guard !data.isEmpty, format.isComplete, started || isKeyframe else { return nil }
        started = true
        return Frame(format: format, isKeyframe: isKeyframe, data: data, time: time)
    }
}
