import Foundation

/// How EZVIZ cameras scramble their pictures: the beginning of each part, with
/// the verification code on the camera's label as the key.
struct EzvizLock {
    private static let covered = 4096
    private let cipher: AES128Inverse

    init?(code: String) {
        let key = Array(code.utf8.prefix(16))
        guard !key.isEmpty else { return nil }
        cipher = AES128Inverse(key: key + [UInt8](repeating: 0, count: 16 - key.count))
    }

    /// `header` is how many bytes at the start are never scrambled.
    func open(_ nal: [UInt8], header: Int) -> [UInt8] {
        guard nal.count > header else { return nal }
        var nal = nal
        cipher.decrypt(&nal, header..<min(nal.count, header + Self.covered))
        return nal
    }

    func open(_ sound: Sound) -> Sound {
        var sound = sound, bytes = Array(sound.data)
        cipher.decrypt(&bytes, 0..<bytes.count)
        sound.data = Data(bytes)
        return sound
    }
}

/// Makes frames of what an EZVIZ camera sends. Whether that's scrambled shows in
/// the pictures themselves, so a camera's settings needn't be believed.
struct EzvizPictures {
    enum Trouble: Error { case needsCode, wrongCode }

    private enum Cover: Equatable { case unknown, none, after(Int) }

    private let lock: EzvizLock?
    /// What the camera's settings say, for when the pictures don't.
    private let isSaidLocked: Bool
    private var builder: FrameBuilder?
    private var cover = Cover.unknown
    private(set) var codec: Codec?

    init(code: String?, isSaidLocked: Bool) {
        lock = code.flatMap(EzvizLock.init)
        self.isSaidLocked = isSaidLocked
    }

    /// Sound may be scrambled or not, whatever the pictures are. AAC begins with
    /// the same few bits each time, which tells.
    private var opensSound: Bool?

    mutating func open(_ sound: Sound) -> Sound? {
        guard sound.kind == .aac, let lock else { return sound }
        func makesSense(_ sound: Sound) -> Bool { sound.data.first.map { $0 & 0xfe == (sound.channels == 2 ? 0x20 : 0) } ?? false }
        let opened = lock.open(sound), isClear = makesSense(sound), isOpen = makesSense(opened)
        if isClear != isOpen { opensSound = isOpen }
        return opensSound.map { $0 ? opened : sound }
    }

    /// The settings for a decoder always begin with one of these.
    static func codec(of nal: some RandomAccessCollection<UInt8>) -> Codec? {
        guard nal.count > 2 else { return nil }
        let first = nal[nal.startIndex], second = nal[nal.index(after: nal.startIndex)]
        if first == 0x40 || first == 0x42 || first == 0x44, second == 1 { return .h265 }
        return first & 0x9f == 7 ? .h264 : nil
    }

    // MARK: Pictures

    /// One picture's parts, as they came.
    mutating func build(_ nals: [[UInt8]], time: UInt32) throws -> Frame? {
        if codec == nil { codec = nals.lazy.compactMap(Self.codec).first }
        if cover == .unknown { try settle(nals) }
        guard let codec, cover != .unknown else { return nil }
        if builder == nil { builder = FrameBuilder(format: VideoFormat(codec: codec)) }
        if case .after(let header) = cover, let lock { return builder?.build(nals.map { lock.open($0, header: header) }, time: time) }
        return builder?.build(nals, time: time)
    }

    /// One picture in one piece.
    mutating func build(stream: [UInt8], time: UInt32) throws -> Frame? {
        if cover == .unknown {
            // Settings come first and are too short to hold a false start.
            let nals = split(stream, limit: 6)
            if codec == nil { codec = nals.lazy.compactMap(Self.codec).first }
            try settle(nals)
        }
        return try build(split(stream), time: time)
    }

    private mutating func settle(_ nals: [[UInt8]]) throws {
        guard let sps = nals.first(where: { codec?.kind(of: $0) == .sps }) else {
            // Some hide even what each part is. One could look like settings by
            // chance, but not with the other kind next to it.
            guard codec != .h265, let lock else { return }
            let opened = nals.map { lock.open($0, header: 0) }
            guard opened.contains(where: { $0[0] & 0x9f == 7 && Self.makesSense($0, .h264) }), opened.contains(where: { $0[0] & 0x9f == 8 }) else { return }
            (codec, cover) = (.h264, .after(0))
            return
        }
        guard let codec else { return }
        let header = codec == .h264 ? 1 : 2
        // Too short to be scrambled, so they're no help.
        guard sps.count - header >= 16 else {
            if isSaidLocked, lock == nil { throw Trouble.needsCode }
            cover = isSaidLocked ? .after(header) : .none
            return
        }
        let isClear = Self.makesSense(sps, codec), opens = lock.map { Self.makesSense($0.open(sps, header: header), codec) } ?? false
        if isClear, !(isSaidLocked && opens) {
            cover = .none
        } else if opens {
            cover = .after(header)
        } else {
            throw lock == nil ? Trouble.needsCode : Trouble.wrongCode
        }
    }

    /// Whether these are settings a camera could have.
    private static func makesSense(_ sps: [UInt8], _ codec: Codec) -> Bool {
        guard sps.count > 8 else { return false }
        switch codec {
        case .h264:
            return [66, 77, 88, 100, 110, 118, 122, 128, 244].contains(sps[1]) && sps[2] & 3 == 0 && (9...62).contains(sps[3])
        case .h265:
            let layers = sps[2] >> 1 & 7, profile = Int(sps[3] & 31)
            return layers < 7 && (layers > 0 || sps[2] & 1 == 1) && sps[3] >> 6 == 0 && (1...11).contains(profile)
                && sps[4 + profile / 8] & 0x80 >> UInt8(profile % 8) != 0
        }
    }

    // MARK: Finding the parts

    /// Each part begins with 0, 0, 1. Scrambled bytes can happen to say so too.
    private func split(_ b: [UInt8], limit: Int = .max) -> [[UInt8]] {
        var nals: [[UInt8]] = []
        var start: Int?
        var i = 0
        let count = b.count
        b.withUnsafeBufferPointer { b in
            while i + 3 < count {
                if b[i + 2] > 1 { i += 3; continue }
                guard b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 else { i += 1; continue }
                if let start, !isStart(b, i + 3, within: start) { i += 1; continue }
                if let start, start < i { nals.append(Array(b[start..<(b[i - 1] == 0 && i - 1 > start ? i - 1 : i)])) }
                start = nil
                if nals.count == limit { return }
                start = i + 3
                i += 3
            }
        }
        if let start, start < count { nals.append(Array(b[start...])) }
        return nals
    }

    private func isStart(_ b: UnsafeBufferPointer<UInt8>, _ i: Int, within start: Int) -> Bool {
        guard case .after(let header) = cover, let codec, start < i, i < b.count, i - start < header + 4096 else { return true }
        func head(_ at: Int) -> [UInt8] {
            let head = Array(b[at..<min(b.count, at + 16)])
            return header == 0 ? lock?.open(head, header: 0) ?? head : head
        }
        let now = head(start), next = head(i)
        // After a piece of a picture come only more like it.
        switch codec.kind(of: now) {
        case .picture, .keyframe: return now.prefix(max(1, header)) == next.prefix(max(1, header))
        default: return next[0] & 0x80 == 0 && (codec == .h264 || next.count > 1 && next[1] == 1)
        }
    }
}
