import Foundation

/// The conversation with a recorder once it can be reached: logging in, listing
/// its cameras and playing any number of them at once.
struct ReolinkSession {
    enum Event {
        case send([UInt8])
        case loggedIn
        case cameras([Camera])
        case playing(UInt16)
        case frame(UInt16, Frame)
        case sound(UInt16, Sound)
        /// The recorder won't play this one.
        case refused(UInt16, StreamFailure)
        /// The code and text that came back for a request.
        case answer(UInt16, UInt16, Tags?)
        case recorded(Int, Frame)
        /// There's no more of a recording, or there never was any.
        case recordingOver(Int, StreamFailure?)
    }

    /// The ways to ask for a recording.
    enum Recording {
        /// One file, from wherever the last seek was to.
        case file(ReolinkFile)
        /// Whatever there is between two times.
        case span(Footage)
    }

    /// Details that differ between recorders. The first suits nearly all.
    struct Manner {
        var channel = ReolinkMessage.wholeRecorder
        var encryption: UInt16 = 0xdc12
    }

    /// Pictures being taken out of messages.
    private struct Flow {
        var isPlaying = false
        var isEncryptedWhole = false
        var video = ReolinkVideo()
    }

    private struct Playing {
        let channel: UInt8
        let quality: Quality
        var flow = Flow()
    }

    private struct Recorded {
        /// How to end it.
        let stop: (command: UInt32, channel: UInt8, header: String, body: String)
        var flow = Flow()
    }

    private enum Stage { case greeting, loggingIn, ready }

    private let user: String, password: String
    private let manner: Manner
    private var stage = Stage.greeting
    private var cipher = ReolinkCipher.pattern
    private var reader = ReolinkMessage.Reader()
    private var lastNumber: UInt16 = 0
    private var began = 0.0, readyAt = 0.0, pingedAt = 0.0
    private var ping: UInt16?
    private var channelCount = 0
    private var isListed: Bool, hasAsked = false
    /// Which camera's name each message asked for, and what came back.
    private var nameAsked: [UInt16: Int] = [:]
    private var names: [Int: String] = [:]
    /// How often each stream was asked for, and the pictures that came.
    private var tally: [String: (asked: Int, pictures: Int)] = [:]
    private var playing: [UInt16: Playing] = [:]
    /// What was asked with each number, until it's answered.
    private var asked: [UInt16: UInt32] = [:]
    /// Files being played go by a handle of ours, and spans by their request's
    /// number. These are the numbers, or the handles plus `handles`.
    private var recorded: [Int: Recorded] = [:]
    /// The number that all of what's said to a camera goes by.
    private var talking: [UInt8: UInt16] = [:]
    private var lastHandle: UInt8 = 100
    private static let handles = 0x10000
    /// Each camera's own UID, which searching its recordings needs.
    private(set) var uids: [Int: String] = [:]
    private(set) var notes: [String] = []

    var isLoggedIn: Bool { stage == .ready }

    /// What each stream came to, for working out what went wrong.
    var summary: [String] {
        tally.sorted { $0.key < $1.key }.map { "\($0.key): asked \($0.value.asked) times, \($0.value.pictures) pictures" }
    }

    init(user: String, password: String, manner: Manner = Manner(), listsCameras: Bool = true) {
        (self.user, self.password, self.manner, isListed) = (user, password, manner, !listsCameras)
    }

    mutating func start(now: Double) -> [Event] {
        began = now
        return [.send(ReolinkMessage(command: 1, channel: manner.channel, number: number(), code: manner.encryption, kind: ReolinkMessage.greeting).bytes)]
    }

    /// Asks for a stream. The number that comes back identifies it from then on.
    mutating func play(channel: Int, quality: Quality) -> (UInt16, [Event]) {
        let id = number(), channel = UInt8(clamping: channel)
        playing[id] = Playing(channel: channel, quality: quality)
        playing[id]?.flow.video.keepsSound = quality == .full
        tally[name(channel, quality), default: (0, 0)].asked += 1
        let message = preview(3, id, channel, quality, "<streamType>\(quality == .full ? "mainStream" : "subStream")</streamType>\n")
        return (id, [.send(message)])
    }

    mutating func stop(_ id: UInt16) -> [Event] {
        guard let old = playing.removeValue(forKey: id) else { return [] }
        return [.send(preview(4, id, old.channel, old.quality, ""))]
    }

    /// Asks for something. `channel` is what the message is addressed to, which
    /// for some is the whole recorder even when they're about one camera.
    mutating func ask(_ command: UInt32, channel: UInt8? = nil, header: String = "", body: String = "") -> (UInt16, [Event]) {
        let id = number()
        asked[id] = command
        return (id, [.send(message(command, channel: channel ?? manner.channel, number: id, header: header, body: body))])
    }

    mutating func play(_ recording: Recording, channel: Int, quality: Quality, speed: Double = 1) -> (Int, [Event]) {
        let type = quality == .full ? "mainStream" : "subStream", support = quality == .full ? 0 : 1
        let uid = uid(channel)
        switch recording {
        case .file(let file):
            lastHandle = lastHandle >= 240 ? 101 : lastHandle + 1
            let id = Self.handles + Int(lastHandle)
            recorded[id] = Recorded(stop: (7, manner.channel, "", ReolinkFile.list("<channelId>\(channel)</channelId>\n<name>\(file.stopName(channel: channel))</name>\n<streamType>\(type)</streamType>")))
            let body = ReolinkFile.list("<channelId>\(channel)</channelId>\n<Id>\(Tags.escaped(file.id))</Id>\(uid)\n<supportSub>\(support)</supportSub>\n<playSpeed>\(Int(speed))</playSpeed>\n<streamType>\(type)</streamType>")
            return (id, [.send(message(5, channel: lastHandle, body: body))])
        case .span(let span):
            let id = number(), to = UInt8(clamping: channel + 1), header = about(UInt8(clamping: channel))
            recorded[Int(id)] = Recorded(stop: (144, to, header, ""))
            let body = ReolinkFile.list("\(uid)\n<logicChnBitmap>255</logicChnBitmap>\n<channelId>\(channel)</channelId>\n<supportSub>\(support)</supportSub>\n<streamType>\(type)</streamType>\n\(NVRTime.tags(span))")
            return (Int(id), [.send(message(143, channel: to, number: id, header: header, body: body))])
        }
    }

    /// The number is of the answer to expect, once it's really over.
    mutating func stop(recording id: Int) -> (UInt16, [Event])? {
        guard let stop = recorded.removeValue(forKey: id)?.stop else { return nil }
        return ask(stop.command, channel: stop.channel, header: stop.header, body: stop.body)
    }

    /// Sends a moment of what someone says to a camera that's ready for it.
    mutating func talk(_ block: [UInt8], channel: Int) -> [Event] {
        let channel = UInt8(clamping: channel)
        let id = talking[channel] ?? number()
        talking[channel] = id
        let header = "<Extension version=\"1.1\">\n<binaryData>1</binaryData>\n<channelId>\(channel)</channelId>\n</Extension>"
        return [.send(message(202, channel: channel, number: id, header: header, data: ReolinkMessage.adpcm(block)))]
    }

    /// For requests about a camera's recordings.
    func uid(_ channel: Int) -> String { uids[channel].map { "\n<uid>\(Tags.escaped($0))</uid>" } ?? "" }

    func goodbye() -> [Event] {
        guard isLoggedIn else { return [] }
        return [.send(message(2, channel: manner.channel, body: "<body>\n<Logout version=\"1.1\">\n</Logout>\n</body>"))]
    }

    /// Call every now and then.
    mutating func tick(now: Double) throws -> [Event] {
        guard isLoggedIn else {
            if now - began > 10 { throw StreamFailure.noLogin }
            return []
        }
        if readyAt == 0 { (readyAt, pingedAt) = (now, now) }
        var events: [Event] = []
        if !isListed {
            // It should say without being asked. Failing that, ask for each
            // camera's name. Failing that too, count them.
            let channels = 0..<min(max(channelCount, 1), 64)
            if now - readyAt > 5 || (hasAsked && nameAsked.isEmpty) {
                isListed = true
                notes.append("no camera list, \(channelCount) channels, \(names.count) names")
                let named = channels.filter { names[$0] != nil }
                events.append(.cameras((named.isEmpty ? Array(channels) : named).map { Camera(channel: $0, name: names[$0] ?? Camera.unnamed($0)) }))
            } else if now - readyAt > 1.5, !hasAsked {
                hasAsked = true
                events.append(.send(message(145, channel: manner.channel, number: number(), body: "<body>\n</body>")))
                for channel in channels {
                    let id = number()
                    nameAsked[id] = channel
                    events.append(.send(message(44, channel: UInt8(channel), number: id, header: about(UInt8(channel)), body: "")))
                }
            }
        }
        if now - pingedAt > 2.5 {
            pingedAt = now
            ping = number()
            events.append(.send(ReolinkMessage(command: 234, channel: 0, number: ping!).bytes))
        }
        return events
    }

    mutating func receive(_ bytes: [UInt8]) throws -> [Event] {
        reader.append(bytes)
        var events: [Event] = []
        while let message = try reader.next() { events += try handle(message) }
        return events
    }

    // MARK: Messages in

    private mutating func handle(_ m: ReolinkMessage) throws -> [Event] {
        if stage == .ready, asked[m.number] == m.command {
            asked[m.number] = nil
            if m.command == 145 { learnUIDs(m) }
            return [.answer(m.number, m.code, cipher.text(m.body.isEmpty ? m.header : m.body, channel: m.channel))]
        }
        switch (stage, m.command) {
        case (.greeting, 1):
            guard m.code >> 8 == 0xdd, let nonce = cipher.text(m.header + m.body, channel: m.channel)?["nonce"]?.value else {
                notes.append("odd greeting \(String(m.code, radix: 16))")
                throw StreamFailure.noLogin
            }
            notes.append("encryption \(m.code & 255)")
            let login = cipherForLogin(m.code)
            cipher = m.code & 255 == 0 ? .plain : m.code & 255 == 1 ? .pattern : .aes(ReolinkCipher.key(nonce: nonce, password: password))
            stage = .loggingIn
            func hash(_ text: String) -> String { String(md5Hex(text + nonce).uppercased().prefix(31)) }
            let body = """
            <body>
            <LoginUser version="1.1">
            <userName>\(hash(user))</userName>
            <password>\(hash(password))</password>
            <userVer>1</userVer>
            </LoginUser>
            <LoginNet version="1.1">
            <type>LAN</type>
            <udpPort>0</udpPort>
            </LoginNet>
            </body>
            """
            return [.send(message(1, channel: manner.channel, number: number(), body: body, cipher: login))]
        case (.loggingIn, 1):
            guard m.code == 200 else {
                notes.append("login refused (\(m.code))")
                switch m.code {
                case 400, 401: throw StreamFailure.badLogin
                case 406: throw StreamFailure.accountLogin
                // It greets us again when it only takes logins through an account.
                default: throw m.code >> 8 == 0xdd ? StreamFailure.accountLogin : StreamFailure.noLogin
                }
            }
            stage = .ready
            let about = cipher.text(m.body, channel: m.channel)?["DeviceInfo"]
            channelCount = about?.int("channelNum") ?? 0
            notes.append("logged in, \(about?["typeInfo"]?.value ?? "unknown type"), \(channelCount) channels")
            return [.loggedIn]
        case (_, 145):
            learnUIDs(m)
            guard !isListed, let list = cipher.text(m.header.isEmpty ? m.body : m.body.isEmpty ? m.header : m.body, channel: m.channel) else { return [] }
            let cameras = list.all("ChannelInfo").compactMap { info -> Camera? in
                guard let channel = info.int("channelId"), (0..<250).contains(channel) else { return nil }
                let name = info["devName"]?.value ?? "", state = info["state"]?.value.lowercased()
                // Every unused socket is listed too.
                if state == "none", name.isEmpty, (info["uid"]?.value ?? "").isEmpty { return nil }
                return Camera(channel: channel, name: name.isEmpty ? Camera.unnamed(channel) : name)
            }
            guard !cameras.isEmpty else { return [] }
            isListed = true
            notes.append("\(cameras.count) cameras listed")
            return [.cameras(cameras.sorted { $0.channel < $1.channel })]
        case (.ready, 44):
            guard let channel = nameAsked.removeValue(forKey: m.number), m.code < 400 else { return [] }
            // One that answers without a name is still there.
            let name = cipher.text(m.body, channel: m.channel)?["OsdChannelName"]?["name"]?.value ?? ""
            names[channel] = name.isEmpty ? Camera.unnamed(channel) : name
            return []
        case (.ready, 234):
            // Answered, or it hangs up. But an answer to ours needs none.
            if m.number == ping { return [] }
            return [.send(ReolinkMessage(command: 234, channel: m.channel, stream: m.stream, number: m.number, code: 200, kind: m.kind).bytes)]
        case (.ready, 3): return video(m)
        case (.ready, 5):
            let id = Self.handles + Int(m.channel)
            if recorded[id] != nil { return recording(m, id) }
            // Some may use a handle of their own instead of ours.
            guard !(101...240).contains(m.channel), let only = recorded.keys.first(where: { $0 >= Self.handles }) else { return [] }
            return recording(m, only)
        case (.ready, 143):
            // Some leave the number out.
            guard let id = recorded.keys.first(where: { $0 == Int(m.number) || (m.number == 0 && $0 < Self.handles) }) else { return [] }
            return recording(m, id)
        default: return []
        }
    }

    private mutating func learnUIDs(_ m: ReolinkMessage) {
        for info in cipher.text(m.body.isEmpty ? m.header : m.body, channel: m.channel)?.all("ChannelInfo") ?? [] {
            if let channel = info.int("channelId"), let uid = info["uid"]?.value, !uid.isEmpty { uids[channel] = uid }
        }
    }

    private mutating func video(_ m: ReolinkMessage) -> [Event] {
        guard var stream = playing[m.number] else { return [] }
        if m.body.isEmpty || (!stream.flow.isPlaying && m.code >= 400) {
            if m.code == 200 || m.code == 0 { return [] }
            guard !stream.flow.isPlaying else { return [] }
            playing[m.number] = nil
            note("\(name(stream.channel, stream.quality)) refused (\(m.code))")
            return [.refused(m.number, m.code == 400 ? .noSuchStream : .refused)]
        }
        playing[m.number] = nil // so that what follows changes it in place
        defer { playing[m.number] = stream }

        var events = pictures(m, &stream.flow).map { Event.frame(m.number, $0) }
        tally[name(stream.channel, stream.quality)]?.pictures += events.count
        if !stream.flow.isPlaying, !events.isEmpty {
            stream.flow.isPlaying = true
            events.insert(.playing(m.number), at: 0)
        }
        events += stream.flow.video.takeSounds().map { .sound(m.number, $0) }
        return events
    }

    private mutating func recording(_ m: ReolinkMessage, _ id: Int) -> [Event] {
        guard var stream = recorded.removeValue(forKey: id) else { return [] }
        if m.code >= 300 || (m.body.isEmpty && stream.flow.isPlaying) {
            note("recording by \(id < Self.handles ? "time" : "file") \(m.code >= 300 ? "refused" : "ended") (\(m.code))")
            return [.recordingOver(id, m.code < 300 ? nil : m.code == 400 ? .noSuchStream : .refused)]
        }
        defer { recorded[id] = stream }
        guard !m.body.isEmpty else { return [] } // it's on its way
        let frames = pictures(m, &stream.flow)
        if !frames.isEmpty { stream.flow.isPlaying = true }
        return frames.map { .recorded(id, $0) }
    }

    private func pictures(_ m: ReolinkMessage, _ flow: inout Flow) -> [Frame] {
        let data: [UInt8]
        if let length = m.header.isEmpty ? nil : cipher.text(m.header, channel: m.channel)?.int("encryptLen"), length > 0 {
            data = cipher.decrypt(m.body.prefix(length), channel: m.channel) + m.body.dropFirst(length)
            flow.isEncryptedWhole = false
        } else if case .aes = cipher, !ReolinkVideo.startsItem(m.body) {
            // Without saying so, some encrypt all of a message or none of it.
            let plain = cipher.decrypt(m.body[...], channel: m.channel)
            let starts = ReolinkVideo.startsItem(plain)
            if starts { flow.isEncryptedWhole = true }
            data = starts || (flow.video.isMidway && flow.isEncryptedWhole) || plain.starts(with: Array("<?xml".utf8)) ? plain : m.body
        } else {
            data = m.body
            flow.isEncryptedWhole = false
        }
        return data.starts(with: Array("<?xml".utf8)) ? [] : flow.video.add(data)
    }

    // MARK: Messages out

    mutating func note(_ text: String) {
        if !notes.contains(text) { notes.append(text) }
    }

    private func name(_ channel: UInt8, _ quality: Quality) -> String { "camera \(channel + 1) \(quality == .full ? "full" : "small")" }

    private func about(_ channel: UInt8) -> String { "<Extension version=\"1.1\">\n<channelId>\(channel)</channelId>\n</Extension>" }

    private mutating func number() -> UInt16 {
        repeat { lastNumber = lastNumber == .max ? 1 : lastNumber + 1 } while playing[lastNumber] != nil || nameAsked[lastNumber] != nil || asked[lastNumber] != nil || recorded[Int(lastNumber)] != nil || talking.values.contains(lastNumber)
        return lastNumber
    }

    private func cipherForLogin(_ code: UInt16) -> ReolinkCipher { code & 255 == 0 ? .plain : .pattern }

    private func preview(_ command: UInt32, _ id: UInt16, _ channel: UInt8, _ quality: Quality, _ type: String) -> [UInt8] {
        // The handle tells the streams of a connection apart. Two with the same
        // one can't play together.
        message(command, channel: channel, stream: quality == .full ? 0 : 1, number: id, header: about(channel),
                body: "<body>\n<Preview version=\"1.0\">\n<channelId>\(channel)</channelId>\n<handle>\((quality == .full ? 0 : 256) + Int(channel))</handle>\n\(type)</Preview>\n</body>")
    }

    private func message(_ command: UInt32, channel: UInt8, stream: UInt8 = 0, number: UInt16 = 0,
                         header: String = "", body: String = "", data: [UInt8]? = nil, cipher: ReolinkCipher? = nil) -> [UInt8] {
        func encode(_ xml: String) -> [UInt8] {
            xml.isEmpty ? [] : (cipher ?? self.cipher).encrypt(Array(("<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\n" + xml).utf8), channel: channel)
        }
        return ReolinkMessage(command: command, channel: channel, stream: stream, number: number, header: encode(header), body: data ?? encode(body)).bytes
    }
}
