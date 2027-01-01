import XCTest
@testable import Core
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private func note(_ count: Int, rate: Int = TalkTurn.rate, from: Int = 0) -> [Int16] {
    (from..<from + count).map { Int16(12000 * sin(2 * Double.pi * 440 * Double($0) / Double(rate))) }
}

final class TalkTests: XCTestCase {
    func testSqueezesAsTelephonesDo() {
        for sample in stride(from: -32768, through: 32767, by: 37).map({ Int16($0) }) {
            let step = max(8.0, abs(Double(sample)) / 16)
            XCTAssertEqual(Double(G711.aLaw(G711.squeezeALaw(sample))), Double(sample), accuracy: step + 8)
            XCTAssertEqual(Double(G711.muLaw(G711.squeezeMuLaw(sample))), Double(sample), accuracy: step + 8)
        }
        XCTAssertEqual([0x00, 0x80, 0x2a, 0xaa].map { G711.squeezeALaw(G711.aLaw($0)) }, [0x00, 0x80, 0x2a, 0xaa])
        XCTAssertEqual([0x00, 0x80, 0xf0, 0x8f].map { G711.squeezeMuLaw(G711.muLaw($0)) }, [0x00, 0x80, 0xf0, 0x8f])
    }

    func testPacksWhatWasSaid() {
        for format in [TalkFormat(codec: .muLaw), TalkFormat(codec: .aLaw), TalkFormat(codec: .adpcm, rate: 16000, block: 1024), TalkFormat(codec: .adpcm, rate: 8000, block: 512),
                       TalkFormat(codec: .adpcm, rate: 48000, block: 1024)] {
            var packer = TalkPacker(format: format, from: 16000)
            var blocks: [[UInt8]] = [], at = 0
            // However it's cut up
            for count in [1, 700, 0, 3, 4096, 11200] {
                blocks += packer.add(note(count, from: at))
                at += count
            }
            blocks += packer.finish()
            // The very last sample may have to wait for the one after it
            XCTAssertEqual(blocks.count, Int((Double(at - 2) / 16000 * Double(format.rate) / Double(format.block)).rounded(.up)), "\(format)")
            XCTAssertEqual(Set(blocks.map(\.count)), [format.codec == .adpcm ? format.block / 2 + 4 : format.block])
            let samples: [Int16] = blocks.flatMap { block -> [Int16] in
                switch format.codec {
                case .aLaw: return block.map(G711.aLaw)
                case .muLaw: return block.map(G711.muLaw)
                case .adpcm:
                    let package = ReolinkMessage.adpcm(block)
                    XCTAssertEqual(package.count % 8, 0)
                    return ReolinkSound.adpcm(package[8..<8 + block.count + 4]).flatMap { sound in sound.data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) } }
                }
            }
            let spoken = Array(samples.prefix(format.rate * 9 / 10)) // the end is silence
            checkNote([Sound(samples: spoken, rate: format.rate)])
            // Once it has got going, it's close to what was said
            let wanted = note(spoken.count, rate: format.rate)
            let off = zip(spoken, wanted).dropFirst(200).map { abs(Int($0) - Int($1)) }
            XCTAssertLessThan(off.max() ?? 0, 2200, "\(format)")
        }
    }

    func testFindsACamerasSpeaker() {
        func channel(_ id: Int, _ codec: String, _ rest: String) -> String { "<TwoWayAudioChannel version=\"1.0\"><id>\(id)</id><audioCompressionType>\(codec)</audioCompressionType>\(rest)</TwoWayAudioChannel>" }
        let found = TalkChannel.read(Data("""
        <?xml version="1.0"?><TwoWayAudioChannelList version="1.0">\(channel(1, "G.711ulaw", "<associateVideoInputs><enabled>false</enabled><videoInputChannelList><videoInputChannelID>1</videoInputChannelID></videoInputChannelList></associateVideoInputs>"))
        \(channel(2, "G.711alaw", "<associateVideoInputs><enabled>true</enabled><videoInputChannelList><videoInputChannelID>3</videoInputChannelID></videoInputChannelList></associateVideoInputs>"))
        \(channel(3, "AAC", ""))</TwoWayAudioChannelList>
        """.utf8))
        XCTAssertEqual(found, [TalkChannel(id: "1", codec: "G.711ulaw"), TalkChannel(id: "2", codec: "G.711alaw", cameras: [3]), TalkChannel(id: "3", codec: "AAC")])
        XCTAssertEqual(found.map { $0.format?.codec }, [.muLaw, .aLaw, nil])
        XCTAssertEqual(TalkChannel.read(Data("nonsense".utf8)), [])
    }

    func testTriesAWrongPasswordOnce() throws {
        var upload = TalkUpload(address: NVRAddress("10.0.0.2")!, path: "/x", user: "a", password: "b")
        XCTAssert(String(decoding: upload.start(), as: UTF8.self).hasPrefix("PUT /x HTTP/1.1\r\nHost: 10.0.0.2:80\r\n"))
        XCTAssertFalse(upload.canStart)
        XCTAssertGreaterThan(upload.patience, 5, "a slow one is yet to ask for the login")
        let no = Data("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Digest realm=\"r\", nonce=\"n\"\r\nContent-Length: 2\r\n\r\nno".utf8)
        guard case .send(let again)? = try upload.receive(no) else { return XCTFail("should log in") }
        XCTAssert(String(decoding: again, as: UTF8.self).contains("Authorization: Digest username=\"a\""))
        XCTAssertLessThan(upload.patience, 3, "some say nothing once they're listening")
        XCTAssertThrowsError(try upload.receive(no))
        // Hung up on instead of asked again
        var other = TalkUpload(address: NVRAddress("10.0.0.2")!, path: "/x", user: "a", password: "b")
        _ = other.start()
        XCTAssertNil(try other.receive(Data("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\nWWW-Authenticate: Digest realm=\"r\", nonce=\"n\"\r\n\r\n".utf8)))
        XCTAssert(other.canStart)
        XCTAssert(String(decoding: other.start(), as: UTF8.self).contains("Authorization"))
        XCTAssertFalse(other.canStart)
        XCTAssertEqual(try other.receive(Data("HTTP/1.1 200 OK\r\n\r\n".utf8)), .ready)
    }

    // MARK: Against fakenvr

    private struct Heard: Decodable {
        struct Talk: Decodable { let seconds: Double, tone: Double, open: Int }
        let talk: Talk
    }

    private func heard() async throws -> Heard.Talk {
        guard let web = ProcessInfo.processInfo.environment["WEB_TEST"] else { throw XCTSkip("WEB_TEST isn't set") }
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://\(web)/test/stats")!)
        return try JSONDecoder().decode(Heard.self, from: data).talk
    }

    /// Says a note for some seconds, as a phone would hear it.
    private func say(_ seconds: Double, over line: TalkLine) async throws {
        let turn = TalkTurn()
        let mouth = Task {
            let began = Date.now
            for n in 0..<Int(seconds * 10) {
                turn.hear(note(1600, from: n * 1600))
                let wait = began.addingTimeInterval(Double(n + 1) / 10).timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            }
            turn.finish()
        }
        defer { mouth.cancel() }
        try await turn.run(over: line) {}
    }

    func testTalksThroughReolinkCameras() async throws {
        guard let target = ProcessInfo.processInfo.environment["REOLINK_TEST"] else { throw XCTSkip("REOLINK_TEST isn't set") }
        let parts = target.split(separator: ":")
        for digit in [1, 2] { // 2's line has to be closed first
            let hub = ReolinkHub(login: ReolinkLogin(uid: "95270000FAKE000\(digit)", user: "admin", password: "p@ss/w#rd:1"),
                                 servers: [[NetAddress(host: String(parts[0]), port: UInt16(parts[1])!)]])
            let silent = await ReolinkTalk(hub: hub, channel: 1).check()
            XCTAssertFalse(silent)
            let line = ReolinkTalk(hub: hub, channel: 0), canTalk = await line.check()
            XCTAssert(canTalk, hub.trace)
            try await say(2, over: line)
            let heard = try await heard()
            XCTAssertEqual(heard.seconds, 2, accuracy: 0.1, hub.trace)
            XCTAssertEqual(heard.tone, 440, accuracy: 15)
            XCTAssertEqual(heard.open, 0)
            hub.close()
        }
    }

    #if os(Linux)
    func testTalksThroughHikvisionCameras() async throws {
        guard let web = ProcessInfo.processInfo.environment["WEB_TEST"] else { throw XCTSkip("WEB_TEST isn't set") }
        for id in ["2", "3"] {
            try await say(2, over: SocketLine(address: NVRAddress("http://\(web)")!, id: id))
            let heard = try await heard()
            XCTAssertEqual(heard.seconds, 2, accuracy: 0.1)
            XCTAssertEqual(heard.tone, 440, accuracy: 15)
            XCTAssertEqual(heard.open, 0)
        }
    }
    #endif
}

#if os(Linux)
import Glibc

/// The app's way to a Hikvision camera needs Apple's networking, so this is a
/// plain one.
private final class SocketLine: TalkLine, @unchecked Sendable {
    private let address: NVRAddress, id: String
    private var fd: Int32 = -1

    init(address: NVRAddress, id: String) { (self.address, self.id) = (address, id) }

    func check() async -> Bool { true }

    private func ask(_ path: String) throws -> Int32 {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var to = sockaddr_in()
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = in_port_t(address.httpPort).bigEndian
        to.sin_addr.s_addr = inet_addr(address.host)
        _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var upload = TalkUpload(address: address, path: path, user: "admin", password: "p@ss/w#rd:1")
        var out: Data? = upload.start()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if let out { _ = out.withUnsafeBytes { write(fd, $0.baseAddress, out.count) } }
            out = nil
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { throw TalkFailure.lost }
            switch try upload.receive(buffer[0..<n]) {
            case .send(let data)?: out = data
            case .ready?: return fd
            case nil: break
            }
        }
    }

    func open() async throws -> TalkFormat {
        Glibc.close(try ask(address.talkPath("/\(id)/open")))
        fd = try ask(address.talkPath("/\(id)/audioData?sessionId=s77"))
        return TalkFormat(codec: id == "2" ? .muLaw : .aLaw)
    }

    func send(_ block: [UInt8]) throws { _ = write(fd, block, block.count) }

    func close() async {
        Glibc.close(fd)
        if let end = try? ask(address.talkPath("/\(id)/close")) { Glibc.close(end) }
    }
}
#endif

final class InStepTests: XCTestCase {
    func testKeepsCamerasTogether() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(InStep.orders(for: []), [])
        XCTAssertEqual(InStep.orders(for: [now, now + 0.3]), [.go(1), .go(1)])
        // Those ahead wait for the last, whichever leads
        XCTAssertEqual(InStep.orders(for: [now, now + 1]), [.go(1), .go(0.4)])
        XCTAssertEqual(InStep.orders(for: [now + 3, now, now + 1]), [.go(0.2), .go(1), .go(0.4)])
        // but not for one that's far off
        XCTAssertEqual(InStep.orders(for: [now, now - 30, now + 9]), [.go(1), .jump, .jump])
    }

    /// Two that begin apart, one of which sends no faster than it was taken.
    func testCatchesUp() {
        var moments = [0.0, 2.8, 1.5]
        for _ in 0..<16 {
            let orders = InStep.orders(for: moments.map { Date(timeIntervalSince1970: $0) })
            for (i, order) in orders.enumerated() { if case .go(let speed) = order { moments[i] += 0.5 * speed } }
        }
        XCTAssertLessThan(moments.max()! - moments.min()!, 0.5)
    }

    func testArrangesPictures() {
        XCTAssertEqual((0...4).map { InStep.rows(for: $0, width: 430, height: 560) }, [[], [1], [1, 1], [1, 1, 1], [1, 1, 2]])
        XCTAssertEqual((1...4).map { InStep.rows(for: $0, width: 390, height: 400) }, [[1], [1, 1], [1, 2], [1, 1, 2]])
        // Sideways
        XCTAssertEqual((1...4).map { InStep.rows(for: $0, width: 900, height: 260) }, [[1], [2], [3], [2, 2]])
    }

    func testKnowsWhenAVisitHasBeenCopied() {
        let from = Date(timeIntervalSince1970: 2_000_000_000)
        func frame(_ time: UInt32, taken: Date? = nil) -> Frame { Frame(format: VideoFormat(codec: .h264), isKeyframe: true, data: Data(), time: time, taken: taken) }
        var gauge = CopyGauge(span: Footage(start: from, end: from + 10))
        XCTAssert(gauge.add(frame(0)))
        for n in 1..<249 { XCTAssert(gauge.add(frame(UInt32(n) * 3600))) }
        XCTAssertEqual(gauge.part, 0.99, accuracy: 0.01)
        XCTAssert(gauge.add(frame(249 * 3600)))
        XCTAssertFalse(gauge.add(frame(251 * 3600)))
        // It began a little early, and has a gap
        gauge = CopyGauge(span: Footage(start: from, end: from + 10))
        XCTAssert(gauge.add(frame(0, taken: from - 2)))
        XCTAssertEqual(gauge.part, 0)
        XCTAssertFalse(gauge.add(frame(3600, taken: from + 10)))
    }
}
