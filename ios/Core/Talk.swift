import Dispatch
import Foundation

/// How a camera wants to be talked to.
struct TalkFormat: Equatable {
    enum Codec: Equatable { case aLaw, muLaw, adpcm }

    var codec: Codec
    /// Samples a second.
    var rate = 8000
    /// How many samples go together.
    var block = 320
}

enum TalkFailure: Error, Equatable {
    case busy, refused, lost, noMicrophone

    var message: String {
        switch self {
        case .busy: "Someone else is talking through this camera. Try again in a moment."
        case .refused: "The camera wouldn’t let the app talk."
        case .lost: "The connection to the camera was lost."
        case .noMicrophone: "The microphone couldn’t start. Another app may be using it."
        }
    }
}

/// The way to one camera's speaker.
protocol TalkLine: AnyObject, Sendable {
    /// Whether there's a speaker to be heard from.
    func check() async -> Bool
    func open() async throws -> TalkFormat
    func send(_ block: [UInt8]) throws
    func close() async
}

/// One go at talking, from when the button is held until all of it has been
/// heard.
final class TalkTurn: @unchecked Sendable {
    /// What `hear` expects.
    static let rate = 16000

    private let lock = NSLock()
    private var heard: [Int16] = []
    private var isDone = false

    func hear(_ samples: [Int16]) { lock.withLock { if !isDone { heard += samples } } }

    /// Nothing more will be said.
    func finish() { lock.withLock { isDone = true } }

    private func take() -> ([Int16], Bool) {
        lock.withLock {
            defer { heard = [] }
            return (heard, isDone)
        }
    }

    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    private static func pause(_ seconds: Double) async {
        if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    }

    /// Sends it at the pace it was said: what was said while connecting would
    /// otherwise come all at once, and cameras throw away what they can't play yet.
    func run(over line: TalkLine, onOpen: @Sendable () -> Void) async throws {
        do {
            let format = try await line.open()
            onOpen()
            var packer = TalkPacker(format: format, from: Self.rate)
            let length = Double(format.block) / Double(format.rate)
            var due = Self.now
            var isOver = false
            while !isOver {
                let (samples, isDone) = take()
                isOver = isDone
                for block in packer.add(samples) + (isDone ? packer.finish() : []) {
                    await Self.pause(due - 0.2 - Self.now)
                    try line.send(block)
                    due = max(due, Self.now) + length
                }
                if !isOver { await Self.pause(0.02) }
            }
            await Self.pause(due - Self.now + 0.3) // or the last word would be cut off
        } catch {
            await line.close()
            throw error
        }
        await line.close()
    }
}

/// Makes what a phone hears into what a camera can play.
struct TalkPacker {
    let format: TalkFormat
    /// Samples taken in for each that goes out.
    private let ratio: Double
    private var source: [Int16] = []
    private var at = 0.0
    private var ready: [Int16] = []
    private var adpcm = ADPCM()

    init(format: TalkFormat, from rate: Int) {
        self.format = format
        ratio = Double(rate) / Double(format.rate)
    }

    mutating func add(_ samples: [Int16]) -> [[UInt8]] {
        source += samples
        while Int(at + max(1, ratio)) + 1 <= source.count {
            if ratio > 1 {
                // The average of those it stands for, so high sounds don't turn into whistles.
                let from = Int(at), to = max(from + 1, Int(at + ratio))
                ready.append(Int16(source[from..<to].reduce(0) { $0 + Int($1) } / (to - from)))
            } else {
                let from = Int(at), part = at - Double(from)
                ready.append(Int16(Double(source[from]) * (1 - part) + Double(source[from + 1]) * part))
            }
            at += ratio
        }
        let used = min(Int(at), source.count)
        source.removeFirst(used)
        at -= Double(used)
        return blocks()
    }

    /// The last block, made up with silence.
    mutating func finish() -> [[UInt8]] {
        if !ready.isEmpty { ready += [Int16](repeating: 0, count: format.block - ready.count) }
        return blocks()
    }

    private mutating func blocks() -> [[UInt8]] {
        var blocks: [[UInt8]] = []
        while ready.count >= format.block {
            let samples = ready.prefix(format.block)
            switch format.codec {
            case .aLaw: blocks.append(samples.map(G711.squeezeALaw))
            case .muLaw: blocks.append(samples.map(G711.squeezeMuLaw))
            case .adpcm: blocks.append(adpcm.block(samples))
            }
            ready.removeFirst(format.block)
        }
        return blocks
    }
}

/// IMA ADPCM: a step up or down for each sample, and how large the steps are
/// follows from the ones before.
struct ADPCM {
    static let steps = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552,
        1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487,
        12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]
    private static let turns = [-1, -1, -1, -1, 2, 4, 6, 8]

    var value = 0, index = 0

    /// The sample that four bits stand for.
    mutating func read(_ code: Int) -> Int16 {
        let step = Self.steps[index]
        let change = step >> 3 + (code & 4 != 0 ? step : 0) + (code & 2 != 0 ? step >> 1 : 0) + (code & 1 != 0 ? step >> 2 : 0)
        value = max(-32768, min(32767, code & 8 != 0 ? value - change : value + change))
        index = max(0, min(88, index + Self.turns[code & 7]))
        return Int16(value)
    }

    /// The four bits that come nearest to a sample.
    private mutating func write(_ sample: Int16) -> Int {
        let step = Self.steps[index]
        var apart = Int(sample) - value, code = 0
        if apart < 0 { (apart, code) = (-apart, 8) }
        for (bit, part) in [(4, step), (2, step >> 1), (1, step >> 2)] where apart >= part {
            code |= bit
            apart -= part
        }
        _ = read(code)
        return code
    }

    /// Where it starts from, then two samples to a byte.
    mutating func block(_ samples: ArraySlice<Int16>) -> [UInt8] {
        let start = UInt16(bitPattern: Int16(value))
        var bytes = [UInt8(start & 255), UInt8(start >> 8), UInt8(index), 0]
        var low: Int?
        for sample in samples {
            let code = write(sample)
            if let first = low {
                bytes.append(UInt8(first | code << 4))
                low = nil
            } else { low = code }
        }
        if let low { bytes.append(UInt8(low)) }
        return bytes
    }
}

extension G711 {
    static func squeezeALaw(_ sample: Int16) -> UInt8 {
        let isNegative = sample < 0
        let size = isNegative ? -Int(sample) - 1 : Int(sample)
        var step = 0
        while size >> (step + 8) > 0 { step += 1 }
        let bits = step > 0 ? size >> (step + 3) : size >> 4
        return UInt8((isNegative ? 0 : 0x80) | step << 4 | bits & 15) ^ 0x55
    }

    static func squeezeMuLaw(_ sample: Int16) -> UInt8 {
        let isNegative = sample < 0
        let size = min(abs(Int(sample)), 32635) + 0x84
        var step = 7
        while step > 0, size & (0x80 << step) == 0 { step -= 1 }
        return ~UInt8((isNegative ? 0x80 : 0) | step << 4 | size >> (step + 3) & 15)
    }
}

// MARK: Reolink

/// Talks through a camera of a Reolink recorder.
final class ReolinkTalk: TalkLine, @unchecked Sendable {
    private let hub: ReolinkHub
    private let channel: Int
    private let lock = NSLock()
    private var ability: Tags?
    private var isVisiting = false

    init(hub: ReolinkHub, channel: Int) { (self.hub, self.channel) = (hub, channel) }

    private var header: String { "<Extension version=\"1.1\">\n<channelId>\(channel)</channelId>\n</Extension>" }

    /// The ways of talking it knows that this knows too.
    private static func format(_ ability: Tags) -> TalkFormat? {
        ability.all("audioConfig").lazy.compactMap { config -> TalkFormat? in
            guard config["audioType"]?.value.lowercased() == "adpcm", let rate = config.int("sampleRate"), (8000...48000).contains(rate),
                  let block = config.int("lengthPerEncoder"), (64...8192).contains(block), block % 8 == 0 else { return nil }
            return TalkFormat(codec: .adpcm, rate: rate, block: block)
        }.first
    }

    func check() async -> Bool { await askAbility().flatMap(Self.format) != nil }

    private func askAbility() async -> Tags? {
        if let known = lock.withLock({ ability }) { return known }
        defer { hub.leave(channel) }
        guard (try? await hub.visit(channel)) != nil else { return nil }
        let header = header, to = UInt8(clamping: channel)
        guard let reply = await hub.ask(10, about: channel, patience: 5, { _ in (to, header, "") }), reply.code < 300 else { return nil }
        lock.withLock { ability = reply.text }
        return reply.text
    }

    func open() async throws -> TalkFormat {
        guard let ability = await askAbility(), let format = Self.format(ability) else { throw TalkFailure.refused }
        do { try await hub.visit(channel) } catch {
            hub.leave(channel)
            throw TalkFailure.lost
        }
        lock.withLock { isVisiting = true }
        let ways = ability.all("duplex").map(\.value), modes = ability.all("audioStreamMode").map(\.value)
        let body = """
        <body>
        <TalkConfig version="1.1">
        <channelId>\(channel)</channelId>
        <duplex>\(ways.contains("FDX") ? "FDX" : ways.first ?? "FDX")</duplex>
        <audioStreamMode>\(modes.contains("followVideoStream") ? "followVideoStream" : modes.first ?? "followVideoStream")</audioStreamMode>
        <audioConfig>
        <priority>0</priority>
        <audioType>adpcm</audioType>
        <sampleRate>\(format.rate)</sampleRate>
        <samplePrecision>16</samplePrecision>
        <lengthPerEncoder>\(format.block)</lengthPerEncoder>
        <soundTrack>mono</soundTrack>
        </audioConfig>
        </TalkConfig>
        </body>
        """
        let header = header, to = UInt8(clamping: channel)
        for attempt in 0..<2 {
            guard let reply = await hub.ask(201, about: channel, patience: 5, { _ in (to, header, body) }) else { throw TalkFailure.lost }
            if reply.code < 300 { return format }
            hub.note("talking refused (\(reply.code))")
            if attempt == 1 { throw reply.code == 422 ? TalkFailure.busy : .refused }
            // It may still have the line open from before.
            _ = await hub.ask(11, about: channel, patience: 2) { _ in (to, header, "") }
        }
        throw TalkFailure.refused
    }

    func send(_ block: [UInt8]) throws { hub.talk(block, channel: channel) }

    func close() async {
        guard lock.withLock({
            defer { isVisiting = false }
            return isVisiting
        }) else { return }
        let header = header, to = UInt8(clamping: channel)
        _ = await hub.ask(11, about: channel, patience: 2) { _ in (to, header, "") }
        hub.leave(channel)
    }
}

extension ReolinkMessage {
    /// Sound packaged the way recorders package their own.
    static func adpcm(_ block: [UInt8]) -> [UInt8] {
        let size = UInt16(clamping: block.count + 4), half = UInt16(clamping: (block.count - 4) / 2)
        func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8)] }
        return Array("01wb".utf8) + bytes(size) + bytes(size) + bytes(0x0100) + bytes(half) + block + [UInt8](repeating: 0, count: (8 - Int(size) % 8) % 8)
    }
}

// MARK: Hikvision

/// One of a Hikvision device's speakers.
struct TalkChannel: Equatable {
    var id: String
    var codec: String
    /// The cameras it belongs to. A recorder's own speaker has none.
    var cameras: [Int] = []

    var format: TalkFormat? {
        switch codec.lowercased().filter({ $0.isLetter || $0.isNumber }) {
        case "g711ulaw", "g711mulaw", "g711u": TalkFormat(codec: .muLaw)
        case "g711alaw", "g711a": TalkFormat(codec: .aLaw)
        default: nil
        }
    }

    static func read(_ xml: Data) -> [TalkChannel] {
        // These tags have no attributes that matter, so any plain reader will do.
        Tags(String(decoding: xml, as: UTF8.self)).all("TwoWayAudioChannel").compactMap { item in
            guard let id = item["id"]?.value, !id.isEmpty else { return nil }
            let codec = item["audioCompressionType"]?.value ?? ""
            let isTied = item["associateVideoInputs"]?["enabled"]?.value.lowercased() != "false"
            return TalkChannel(id: id, codec: codec, cameras: isTied ? item.all("videoInputChannelID").compactMap { Int($0.value) } : [])
        }
    }
}

extension NVRAddress {
    /// About its speakers, or one of them.
    func talkPath(_ rest: String = "") -> String { "/ISAPI/System/TwoWayAudio/channels\(rest)" }

    func web(_ path: String) -> URL { URL(string: "http://\(host):\(httpPort)\(path)")! }
}

/// Opens a connection that sound can then be written to as it is. It does no
/// networking itself.
struct TalkUpload {
    enum Step: Equatable { case send(Data), ready }

    private let address: NVRAddress, path: String, user: String, password: String
    private var parser = RTSPParser(scheme: "HTTP/")
    private var challenge: LoginChallenge?
    private(set) var hasLoggedIn = false

    init(address: NVRAddress, path: String, user: String, password: String) {
        (self.address, self.path, self.user, self.password) = (address, path, user, password)
    }

    /// Again if the connection was closed for want of a login.
    mutating func start() -> Data {
        parser = RTSPParser(scheme: "HTTP/")
        var text = "PUT \(path) HTTP/1.1\r\nHost: \(address.host):\(address.httpPort)\r\nUser-Agent: Cameras\r\nConnection: keep-alive\r\nContent-Type: application/octet-stream\r\nContent-Length: 0\r\n"
        if let challenge {
            hasLoggedIn = true
            text += "Authorization: \(challenge.authorization(user: user, password: password, method: "PUT", uri: path, count: 1, cnonce: String(UInt64.random(in: .min ... .max), radix: 16)))\r\n"
        }
        return Data((text + "\r\n").utf8)
    }

    /// Whether it's worth connecting again.
    var canStart: Bool { challenge != nil && !hasLoggedIn }

    /// How long no answer can still be one on its way. Once logged in, some say nothing until the end.
    /// But before that what's said would be taken for nonsense, by one that's only slow to ask for a login.
    var patience: Double { hasLoggedIn ? 2 : 8 }

    mutating func receive(_ data: some Sequence<UInt8>) throws -> Step? {
        parser.append(data)
        guard case .response(let response)? = try parser.next() else { return nil }
        if response.status == 401 {
            // A wrong login is only tried once.
            guard !hasLoggedIn, let new = LoginChallenge.best(of: response.all("WWW-Authenticate")) else { throw TalkFailure.refused }
            challenge = new
            guard response["Connection"]?.lowercased() != "close" else { return nil }
            return .send(start())
        }
        guard (200..<300).contains(response.status) else { throw response.status == 503 ? TalkFailure.busy : .refused }
        return .ready
    }
}
