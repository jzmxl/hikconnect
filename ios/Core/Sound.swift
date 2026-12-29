import Foundation

/// A moment of what a camera hears.
struct Sound: Equatable {
    enum Kind {
        /// 16-bit samples, as this phone keeps numbers.
        case samples
        /// One packet of AAC, without a header.
        case aac
    }

    var kind: Kind
    var rate: Int
    var channels = 1
    var data: Data

    init(kind: Kind, rate: Int, channels: Int = 1, data: Data) {
        (self.kind, self.rate, self.channels, self.data) = (kind, rate, channels, data)
    }

    init(samples: [Int16], rate: Int) {
        self.init(kind: .samples, rate: rate, data: samples.withUnsafeBytes { Data($0) })
    }
}

/// The sound part of an RTSP stream's description, if it's a kind we can play.
struct SDPSound: Equatable {
    enum Codec: Equatable { case aLaw, muLaw, aac }

    var codec: Codec
    var rate: Int
    var channels = 1
    var control: String

    init?(_ sdp: String, base: String) {
        var isSound = false
        var name = "", rate = 8000, channels = 1, control = "*"
        var parameters: [String: String] = [:]
        for line in sdp.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("m=") {
                if isSound { break }
                isSound = line.hasPrefix("m=audio")
                // These two numbers need no explaining.
                let number = line.split(separator: " ").dropFirst(3).first
                name = number == "0" ? "PCMU" : number == "8" ? "PCMA" : ""
            } else if !isSound {
                continue
            } else if line.hasPrefix("a=rtpmap:") {
                let parts = (line.split(separator: " ").last ?? "").split(separator: "/")
                name = parts.first?.uppercased() ?? ""
                if parts.count > 1 { rate = Int(parts[1]) ?? rate }
                if parts.count > 2 { channels = Int(parts[2]) ?? 1 }
            } else if line.hasPrefix("a=control:") {
                control = String(line.dropFirst(10))
            } else if line.hasPrefix("a=fmtp:"), let space = line.firstIndex(of: " ") {
                parameters = SDPVideo.parameters(line[space...])
            }
        }
        guard isSound, control != "*" else { return nil }
        self.control = SDPVideo.address(of: control, base: base)
        switch name {
        case "PCMA": codec = .aLaw
        case "PCMU": codec = .muLaw
        case "MPEG4-GENERIC":
            guard parameters["sizelength"] ?? "13" == "13", parameters["indexlength"] ?? "3" == "3" else { return nil }
            codec = .aac
            // The kind, rate and channels, as they really are.
            if let config = parameters["config"].flatMap({ UInt16($0.prefix(4), radix: 16) }) {
                guard config >> 11 == 2 else { return nil }
                if let real = aacRate(Int(config >> 7 & 15)) { rate = real }
                channels = Int(config >> 3 & 15)
            }
        default: return nil
        }
        guard (1...2).contains(channels), (4000...96000).contains(rate), codec == .aac || channels == 1 else { return nil }
        (self.rate, self.channels) = (rate, channels)
    }

    /// Takes the sound out of an RTP packet.
    func sounds(in packet: [UInt8]) -> [Sound] {
        guard let body = RTPPacket(packet)?.body else { return [] }
        switch codec {
        case .aLaw: return [Sound(samples: body.map(G711.aLaw), rate: rate)]
        case .muLaw: return [Sound(samples: body.map(G711.muLaw), rate: rate)]
        case .aac:
            // Sizes first, then what they're the sizes of (RFC 3640).
            guard body.count > 4 else { return [] }
            let count = Int(body.u16BE(0)) / 16
            var at = 2 + count * 2
            guard count > 0, at < body.count else { return [] }
            return (0..<count).compactMap { i in
                let size = Int(body.u16BE(2 + i * 2)) >> 3
                guard size > 0, at + size <= body.count else { return nil }
                defer { at += size }
                let start = body.startIndex + at
                return Sound(kind: .aac, rate: rate, channels: channels, data: Data(body[start..<start + size]))
            }
        }
    }
}

private extension ArraySlice<UInt8> {
    func u16BE(_ i: Int) -> UInt16 { UInt16(self[startIndex + i]) << 8 | UInt16(self[startIndex + i + 1]) }
}

private func aacRate(_ index: Int) -> Int? {
    let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000]
    return rates.indices.contains(index) ? rates[index] : nil
}

/// How telephones squeeze sound into half the space (ITU-T G.711).
enum G711 {
    static func aLaw(_ byte: UInt8) -> Int16 {
        let a = Int(byte ^ 0x55), step = a >> 4 & 7
        let size = (a & 15) << 4 + (step == 0 ? 8 : 0x108)
        let sample = step > 1 ? size << (step - 1) : size
        return Int16(a & 0x80 != 0 ? sample : -sample)
    }

    static func muLaw(_ byte: UInt8) -> Int16 {
        let u = Int(~byte)
        let sample = ((u & 15) << 3 + 0x84) << (u >> 4 & 7) - 0x84
        return Int16(u & 0x80 != 0 ? -sample : sample)
    }
}

/// The sound in a Reolink stream.
enum ReolinkSound {
    /// AAC packets, each with its own header (ADTS).
    static func aac(_ data: ArraySlice<UInt8>) -> [Sound] {
        var sounds: [Sound] = []
        var b = data
        while b.count > 7, b[b.startIndex] == 0xff, b[b.startIndex + 1] & 0xf6 == 0xf0 {
            let h = b.prefix(7).map(Int.init)
            let size = (h[3] & 3) << 11 | h[4] << 3 | h[5] >> 5, header = h[1] & 1 == 1 ? 7 : 9
            let channels = (h[2] & 1) << 2 | h[3] >> 6
            guard size > header, size <= b.count, h[2] >> 6 == 1, let rate = aacRate(h[2] >> 2 & 15), (1...2).contains(channels) else { break }
            sounds.append(Sound(kind: .aac, rate: rate, channels: channels, data: Data(b.dropFirst(header).prefix(size - header))))
            b = b.dropFirst(size)
        }
        return sounds
    }

    private static let steps = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552,
        1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487,
        12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]
    private static let turns = [-1, -1, -1, -1, 2, 4, 6, 8]

    /// Older cameras send IMA ADPCM, a step up or down for each sample. Every
    /// block says where it starts from.
    static func adpcm(_ data: ArraySlice<UInt8>) -> [Sound] {
        guard data.count > 8, data.u16(0) == 0x0100 else { return [] }
        var value = Int(Int16(bitPattern: data.u16(4))), index = min(88, Int(data[data.startIndex + 6]))
        var samples: [Int16] = []
        samples.reserveCapacity(data.count * 2)
        for byte in data.dropFirst(8) {
            for code in [Int(byte & 15), Int(byte >> 4)] {
                let step = steps[index]
                let change = step >> 3 + (code & 4 != 0 ? step : 0) + (code & 2 != 0 ? step >> 1 : 0) + (code & 1 != 0 ? step >> 2 : 0)
                value = max(-32768, min(32767, code & 8 != 0 ? value - change : value + change))
                index = max(0, min(88, index + turns[code & 7]))
                samples.append(Int16(value))
            }
        }
        return [Sound(samples: samples, rate: 8000)]
    }
}
