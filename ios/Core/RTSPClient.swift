import Foundation

enum RTSPError: Error, Equatable {
    case badLogin
    case noSuchStream
    case refused(Int)
    case noVideo
    case confused
}

/// The conversation that starts a camera stream. It does no networking itself:
/// feed it what arrives, and send what it asks to be sent.
struct RTSPClient {
    enum Event: Equatable {
        case send(Data)
        /// The stream exists. The format may still be missing parts.
        case found(VideoFormat)
        case playing
        case frame(Frame)
        case sound(Sound)
    }

    private struct Request {
        var method: String
        var uri: String
        var headers: [(String, String)] = []
        var loggedIn = false
        var retried = false
    }

    private let url: String
    private let user: String
    private let password: String
    private var parser = RTSPParser()
    private var challenge: LoginChallenge?
    private var loginCount = 0
    private var sequence = 0
    private var pending: [Int: Request] = [:]
    private var session: String?
    private var base = ""
    private var track = ""
    private var videoChannel: UInt8 = 0
    private var assembler: FrameAssembler?
    private let wantsSound: Bool
    /// How many times faster than it happened to ask for a recording. Infinite
    /// is as fast as it can come, with nothing left out.
    private var speed: Double
    private var sound: SDPSound?
    private var soundChannel: UInt8?
    private(set) var keepAliveInterval: TimeInterval = 25

    /// `url` must not contain the login.
    init(url: String, user: String, password: String, wantsSound: Bool = false, speed: Double = 1) {
        self.wantsSound = wantsSound
        self.speed = speed
        self.url = url
        self.user = user
        self.password = password
    }

    mutating func start() -> Data {
        encode(Request(method: "DESCRIBE", uri: url, headers: [("Accept", "application/sdp")]))
    }

    mutating func keepAlive() -> Data {
        encode(Request(method: "OPTIONS", uri: base.isEmpty ? url : base))
    }

    /// Tells the NVR we're leaving, so it frees the stream at once.
    mutating func stop() -> Data? {
        session == nil ? nil : encode(Request(method: "TEARDOWN", uri: base))
    }

    mutating func receive(_ data: some Sequence<UInt8>) throws -> [Event] {
        parser.append(data)
        var events: [Event] = []
        while let message = try parser.next() {
            switch message {
            case .packet(let channel, let bytes):
                if channel == videoChannel {
                    events += assembler?.add(packet: bytes).map(Event.frame) ?? []
                } else if let sound, channel == soundChannel {
                    events += sound.sounds(in: bytes).map(Event.sound)
                }
            case .response(let response):
                events += try handle(response)
            }
        }
        return events
    }

    private mutating func handle(_ response: RTSPResponse) throws -> [Event] {
        guard let id = response["CSeq"].flatMap({ Int($0) }), var request = pending.removeValue(forKey: id) else {
            return []
        }
        let isForSound = request.method == "SETUP" && request.uri == sound?.control
        // Pictures matter more, so nothing about the sound can end the stream.
        if isForSound, response.status != 200 { return [play()] }
        if response.status == 401 {
            guard let new = LoginChallenge.best(of: response.all("WWW-Authenticate")) else { throw RTSPError.badLogin }
            challenge = new
            loginCount = 0
            if request.method == "OPTIONS" || request.method == "TEARDOWN" { return [] }
            // Never guess twice: Hikvision locks out an address after a few wrong logins.
            if request.loggedIn && (request.retried || !new.isStale) { throw RTSPError.badLogin }
            request.retried = request.loggedIn
            return [.send(encode(request))]
        }
        if request.method == "OPTIONS" || request.method == "TEARDOWN" { return [] }
        // Better at its own speed than not at all.
        if request.method == "PLAY", response.status != 200, speed != 1 {
            speed = 1
            return [play()]
        }
        guard response.status == 200 else {
            switch response.status {
            case 403: throw RTSPError.badLogin
            case 400, 404, 415, 454, 459, 461: throw request.method == "DESCRIBE" ? RTSPError.noSuchStream : .refused(response.status)
            default: throw RTSPError.refused(response.status)
            }
        }

        switch request.method {
        case "DESCRIBE":
            base = response["Content-Base"] ?? response["Content-Location"] ?? url
            guard let video = SDPVideo(response.body, base: base) else { throw RTSPError.noVideo }
            track = video.control
            assembler = FrameAssembler(format: video.format)
            sound = wantsSound ? SDPSound(response.body, base: base) : nil
            if sound?.control == track { sound = nil }
            let setup = Request(method: "SETUP", uri: track,
                                headers: [("Transport", "RTP/AVP/TCP;unicast;interleaved=0-1")])
            return [.found(video.format), .send(encode(setup))]
        case "SETUP" where isForSound:
            soundChannel = channel(in: response) ?? 2
            return [play()]
        case "SETUP":
            let parts = (response["Session"] ?? "").split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let id = parts.first else { throw RTSPError.confused }
            session = id
            if let timeout = parts.first(where: { $0.hasPrefix("timeout=") }).flatMap({ TimeInterval($0.dropFirst(8)) }) {
                keepAliveInterval = max(5, timeout / 2 - 5)
            }
            videoChannel = channel(in: response) ?? 0
            guard let sound else { return [play()] }
            return [.send(encode(Request(method: "SETUP", uri: sound.control,
                                         headers: [("Transport", "RTP/AVP/TCP;unicast;interleaved=2-3")])))]
        case "PLAY":
            return [.playing]
        default:
            return []
        }
    }

    private mutating func play() -> Event {
        var headers = [("Range", "npt=0.000-")]
        if speed == .infinity {
            headers.append(("Rate-Control", "no"))
        } else if speed != 1 {
            headers.append(("Scale", String(format: "%.3f", speed)))
        }
        return .send(encode(Request(method: "PLAY", uri: base, headers: headers)))
    }

    private func channel(in response: RTSPResponse) -> UInt8? {
        guard let transport = response["Transport"], let range = transport.range(of: "interleaved=") else { return nil }
        return UInt8(transport[range.upperBound...].prefix(while: \.isNumber))
    }

    private mutating func encode(_ original: Request) -> Data {
        var request = original
        sequence += 1
        var text = "\(request.method) \(request.uri) RTSP/1.0\r\nCSeq: \(sequence)\r\nUser-Agent: Cameras\r\n"
        if let challenge {
            loginCount += 1
            request.loggedIn = true
            let login = challenge.authorization(user: user, password: password, method: request.method,
                                                uri: request.uri, count: loginCount,
                                                cnonce: String(UInt64.random(in: .min ... .max), radix: 16))
            text += "Authorization: \(login)\r\n"
        }
        if let session { text += "Session: \(session)\r\n" }
        for (name, value) in request.headers { text += "\(name): \(value)\r\n" }
        pending[sequence] = request
        return Data((text + "\r\n").utf8)
    }
}

/// The video part of a stream's description.
struct SDPVideo: Equatable {
    var format: VideoFormat
    var control: String

    init?(_ sdp: String, base: String) {
        var isVideo = false
        var codec: Codec?
        var control = "*"
        var parameters: [String: String] = [:]
        for line in sdp.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("m=") {
                if codec != nil { break }
                isVideo = line.hasPrefix("m=video")
            } else if !isVideo {
                continue
            } else if line.hasPrefix("a=rtpmap:") {
                let name = line.split(separator: " ").last?.split(separator: "/").first?.uppercased()
                codec = name == "H264" ? .h264 : name == "H265" || name == "HEVC" ? .h265 : nil
            } else if line.hasPrefix("a=control:") {
                control = String(line.dropFirst(10))
            } else if line.hasPrefix("a=fmtp:"), let space = line.firstIndex(of: " ") {
                parameters = Self.parameters(line[space...])
            }
        }
        guard let codec else { return nil }

        func decode(_ text: some StringProtocol) -> [UInt8] { Data(base64Encoded: String(text)).map(Array.init) ?? [] }
        format = VideoFormat(codec: codec)
        switch codec {
        case .h264:
            for nal in (parameters["sprop-parameter-sets"] ?? "").split(separator: ",").map(decode) {
                switch codec.kind(of: nal) {
                case .sps: format.sps = nal
                case .pps: format.pps = nal
                default: break
                }
            }
        case .h265:
            format.vps = decode(parameters["sprop-vps"] ?? "")
            format.sps = decode(parameters["sprop-sps"] ?? "")
            format.pps = decode(parameters["sprop-pps"] ?? "")
        }

        self.control = Self.address(of: control, base: base)
    }

    static func parameters(_ text: Substring) -> [String: String] {
        var parameters: [String: String] = [:]
        for field in text.split(separator: ";") {
            let pair = field.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2 { parameters[pair[0].lowercased()] = pair[1] }
        }
        return parameters
    }

    static func address(of control: String, base: String) -> String {
        if control == "*" { return base }
        if control.lowercased().hasPrefix("rtsp://") { return control }
        return base.hasSuffix("/") ? base + control : base + "/" + control
    }
}
