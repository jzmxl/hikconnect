import XCTest
@testable import Core

final class ReolinkTests: XCTestCase {
    private func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex.filter { $0 != " " })
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! }
    }

    func testEncryptionReferenceValues() { // NIST SP 800-38A, F.3.13
        let aes = AES128(key: bytes("2b7e151628aed2a6abf7158809cf4f3c")), iv = bytes("000102030405060708090a0b0c0d0e0f")
        let plain = bytes("6bc1bee22e409f96e93d7e117393172a ae2d8a571e03ac9c9eb76fac45af8e51 30c81c46a35ce411e5fbc1191a0a52ef")
        let secret = bytes("3b3fd92eb72dad20333449f8e83cfb4a c8a64537a0b3a93fcde3cdad9f1ce58b 26751f67a3cbb140b1808cf187a4f4df")
        XCTAssertEqual(aes.encrypt(plain, iv: iv), secret)
        for count in 0...48 { XCTAssertEqual(aes.decrypt(secret.prefix(count), iv: iv), Array(plain.prefix(count))) }
        XCTAssertEqual(aes.decrypt(([1, 2, 3] + secret)[3...], iv: iv), plain)
    }

    func testPacketsSurviveTheTrip() {
        let packets: [ReolinkPacket] = [
            .hello(tid: 0xffff_fff0, xml: "<P2P><C2D_HB><cid>1</cid></C2D_HB></P2P>"),
            .ack(connection: -5, upTo: 7, more: [1, 0, 1]), .ack(connection: 1, upTo: ReolinkPacket.nothingYet, more: []),
            .data(connection: 9, id: 3, [1, 2, 3]),
        ]
        for packet in packets {
            XCTAssertEqual(ReolinkPacket(packet.bytes), packet)
            for count in 0..<packet.bytes.count { XCTAssertNil(ReolinkPacket(Array(packet.bytes.prefix(count)))) }
        }
        XCTAssertEqual(ReolinkPacket.ack(connection: 1, upTo: ReolinkPacket.nothingYet, more: []).bytes[12..<20], [255, 255, 255, 255, 255, 255, 255, 255])
        XCTAssertEqual(ReolinkPacket.checksum(Array("123456789".utf8)), 0x2dfd_2d88)
        var damaged = packets[0].bytes
        damaged[25] ^= 1
        XCTAssertNil(ReolinkPacket(damaged))
    }

    func testReadsTags() {
        let xml = Tags("<?xml?><body><A version=\"1.1\"><id>1</id><n>a &amp;lt; b</n></A><Ab/><A><id> 2 </id></A><A/></body>")
        XCTAssertEqual(xml.all("A").map { $0.int("id") }, [1, 2])
        XCTAssertEqual(xml["n"]?.value, "a &lt; b")
        XCTAssertNil(xml["Ab"])
        XCTAssertNil(xml["missing"])
    }

    func testTidiesUIDs() {
        XCTAssertEqual(ReolinkLogin.uid(from: " 9527 0000-fake0001\n"), "95270000FAKE0001")
        XCTAssertNil(ReolinkLogin.uid(from: "192.168.1.50"))
        XCTAssertNil(ReolinkLogin.uid(from: "admin"))
    }

    // MARK: The way to a recorder

    private let server = NetAddress(host: "s", port: 9999), registrar = NetAddress(host: "g", port: 1)
    private let relay = NetAddress(host: "r", port: 2), house = NetAddress(host: "h", port: 3)

    private func sent(_ events: [ReolinkRoute.Event]) -> [(NetAddress, ReolinkPacket)] {
        events.compactMap { if case .send(let b, let to) = $0 { ReolinkPacket(b).map { (to, $0) } } else { nil } }
    }

    private func hello(_ xml: String, tid: UInt32 = 1) -> [UInt8] { ReolinkPacket.hello(tid: tid, xml: "<P2P>\(xml)</P2P>").bytes }

    /// A route that's been introduced to a recorder, and its connection's id.
    private func introduced(ways: String) throws -> (ReolinkRoute, Int32) {
        var route = ReolinkRoute(uid: "U", own: NetAddress(host: "1.1.1.1", port: 5), servers: [[server]])
        XCTAssertEqual(sent(route.start(now: 0)).map(\.0), [server])
        let asked = sent(route.receive(hello("<M2C_Q_R><reg><ip>g</ip><port>1</port></reg><relay><ip>r</ip><port>2</port></relay></M2C_Q_R>"), from: server, now: 0.1))
        guard case .hello(let tid, let xml)? = asked.first?.1 else { throw XCTSkip("nothing asked") }
        XCTAssertEqual(asked.first?.0, registrar)
        let cid = try XCTUnwrap(Tags(xml).int("cid"))
        _ = route.receive(hello("<R2C_C_R><rsp>0</rsp><sid>8</sid>\(ways)</R2C_C_R>", tid: tid), from: registrar, now: 0.2)
        return (route, Int32(cid))
    }

    func testWaitsBeforeUsingTheRelay() throws {
        var (route, cid) = try introduced(ways: "<dev><ip>h</ip><port>3</port></dev><relay><ip>r</ip><port>2</port></relay>")
        XCTAssertEqual(sent(route.tick(now: 0.8)).map(\.0), [house])
        XCTAssertEqual(Set(sent(route.tick(now: 1.4)).map(\.0)), [house, relay])
        // Someone else's confirmation doesn't count
        XCTAssertTrue(route.receive(hello("<D2C_CFM><sid>9</sid><conn>relay</conn><cid>\(cid)</cid><did>4</did></D2C_CFM>"), from: relay, now: 1.5).isEmpty)
        XCTAssertEqual(route.receive(hello("<D2C_CFM><sid>8</sid><conn>relay</conn><cid>\(cid)</cid><did>4</did></D2C_CFM>"), from: relay, now: 1.5).first, .open)
        XCTAssertEqual(route.way, .relay)
    }

    func testAnswersRecordersThatCallBack() throws {
        var (route, cid) = try introduced(ways: "<dmap><ip>h</ip><port>9</port></dmap>")
        let offer = hello("<D2C_T><sid>8</sid><conn>map</conn><cid>\(cid)</cid><did>4</did></D2C_T>", tid: 77)
        let answer = sent(route.receive(offer, from: house, now: 0.3))
        guard case .hello(77, let xml)? = answer.first?.1 else { return XCTFail("\(answer)") }
        XCTAssertNotNil(Tags(xml)["C2D_A"])
        XCTAssertEqual(answer.first?.0, house)
        XCTAssertEqual(route.receive(hello("<D2C_CFM><sid>8</sid><conn>map</conn><cid>\(cid)</cid><did>4</did></D2C_CFM>", tid: 77), from: house, now: 0.4).first, .open)
    }

    func testKeepsBytesInOrder() throws {
        var (route, cid) = try introduced(ways: "<dev><ip>h</ip><port>3</port></dev>")
        _ = route.receive(hello("<D2C_CFM><sid>8</sid><cid>\(cid)</cid><did>4</did></D2C_CFM>"), from: house, now: 0.3)
        func arrive(_ id: UInt32, _ body: [UInt8]) -> [ReolinkRoute.Event] {
            route.receive(ReolinkPacket.data(connection: cid, id: id, body).bytes, from: house, now: 0.4)
        }
        func ack(_ now: Double) -> ReolinkPacket? { sent(route.tick(now: now)).map(\.1).first { if case .ack = $0 { true } else { false } } }
        XCTAssertEqual(ack(0.45), .ack(connection: 4, upTo: ReolinkPacket.nothingYet, more: []))
        XCTAssertEqual(arrive(0, [1]), [.bytes([1])])
        XCTAssertEqual(arrive(2, [3]), [])
        XCTAssertEqual(arrive(4, [5]), [])
        XCTAssertEqual(ack(0.5), .ack(connection: 4, upTo: 0, more: [0, 1, 0, 1]))
        XCTAssertEqual(arrive(1, [2]), [.bytes([2, 3])])
        XCTAssertEqual(arrive(1, [2]), [], "once is enough")

        // Ours are sent again until they're acknowledged
        let packets = sent(route.write([UInt8](repeating: 7, count: 3000), now: 1)).map(\.1)
        XCTAssertEqual(packets.count, 3)
        _ = route.receive(ReolinkPacket.ack(connection: cid, upTo: 0, more: [0, 1]).bytes, from: house, now: 1.1)
        let again = sent(route.tick(now: 1.6)).map(\.1).filter { if case .data = $0 { true } else { false } }
        XCTAssertEqual(again, [packets[1]])

        // Nothing after a missing packet for too long, or silence, is the end
        _ = arrive(9, [9])
        _ = route.receive(ReolinkPacket.ack(connection: cid, upTo: 9, more: []).bytes, from: house, now: 6)
        XCTAssertEqual(route.tick(now: 6.6).last, .failed(.lost))
    }

    func testSaysHowFarItGot() {
        var route = ReolinkRoute(uid: "U", own: NetAddress(host: "1.1.1.1", port: 5), servers: [[server]])
        _ = route.start(now: 0)
        XCTAssertEqual(route.tick(now: 13), [.failed(.noServers)])
        route = ReolinkRoute(uid: "U", own: NetAddress(host: "1.1.1.1", port: 5), servers: [[server]])
        _ = route.start(now: 0)
        _ = route.receive(hello("<M2C_Q_R><rsp>-1</rsp></M2C_Q_R>"), from: server, now: 1)
        XCTAssertEqual(route.tick(now: 13), [.failed(.unknownRecorder)])
        XCTAssertTrue(route.tick(now: 14).isEmpty)
    }

    // MARK: Video

    private func item(_ magic: UInt32, _ body: [UInt8], h265: Bool = false, extra: [UInt8] = [], time: UInt32) -> [UInt8] {
        magic.littleEndianBytes + Array((h265 ? "H265" : "H264").utf8) + UInt32(body.count).littleEndianBytes + UInt32(extra.count).littleEndianBytes
            + time.littleEndianBytes + [0, 0, 0, 0] + extra + body + [UInt8](repeating: 0, count: (8 - body.count % 8) % 8)
    }

    func testUnpacksVideoHoweverItArrives() {
        let key: [UInt8] = [0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 1, 0x65, 9, 9, 9]
        let about = UInt32(0x3130_3031).littleEndianBytes + UInt32(32).littleEndianBytes + [UInt8](repeating: 0, count: 24)
        let sound = UInt32(0x6277_3530).littleEndianBytes + [3, 0, 3, 0, 1, 2, 3, 0, 0, 0, 0, 0]
        let stream = about + item(0x6364_3132, [0, 0, 0, 1, 0x41, 1], time: 0) // before any keyframe
            + item(0x6364_3032, key, extra: [1, 2, 3, 4], time: 0xffff_ff00) + sound
            + [UInt8](repeating: 0xab, count: 528) // something unknown
            + item(0x6364_3132, [0, 0, 0, 1, 0x41, 7, 7], time: 0x0000_8f00)
        var results: [[Frame]] = []
        for size in [1, 7, 100, stream.count] {
            var video = ReolinkVideo()
            results.append(stride(from: 0, to: stream.count, by: size).flatMap { video.add(Array(stream[$0..<min($0 + size, stream.count)])) })
        }
        for result in results { XCTAssertEqual(result, results[0]) }
        XCTAssertEqual(results[0].map(\.isKeyframe), [true, false])
        XCTAssertEqual(results[0].first?.data, Data([0, 0, 0, 4, 0x65, 9, 9, 9]))
        XCTAssertEqual(results[0].first?.format.sps, [0x67, 1, 2])
        let ticks = results[0][1].time &- results[0][0].time
        XCTAssertEqual(Double(ticks), Double(0x9000) * 0.09, accuracy: 1, "the clock wrapped round")
    }

    func testReadsMessagesOfEveryKind() throws {
        var reader = ReolinkMessage.Reader()
        let a = ReolinkMessage(command: 3, channel: 2, stream: 1, number: 9, code: 200, header: [1, 2], body: [3])
        let b = ReolinkMessage(command: 1, code: 0xdc12, kind: ReolinkMessage.greeting)
        for byte in a.bytes + b.bytes + a.bytes { reader.append([byte]) }
        XCTAssertEqual(try reader.next(), a)
        XCTAssertEqual(try reader.next(), b)
        XCTAssertEqual(try reader.next(), a)
        XCTAssertNil(try reader.next())
        reader.append([UInt8](repeating: 1, count: 30))
        XCTAssertThrowsError(try reader.next())
    }

    // MARK: All of it together, against fakenvr

    private func hub(_ digit: Int, password: String = "p@ss/w#rd:1") throws -> ReolinkHub {
        guard let target = ProcessInfo.processInfo.environment["REOLINK_TEST"] else { throw XCTSkip("REOLINK_TEST isn't set") }
        let parts = target.split(separator: ":")
        return ReolinkHub(login: ReolinkLogin(uid: "95270000FAKE000\(digit)", user: "admin", password: password),
                          servers: [[NetAddress(host: String(parts[0]), port: UInt16(parts[1])!)]])
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _isSet = false
        var isSet: Bool { lock.withLock { _isSet } }
        func set() { lock.withLock { _isSet = true } }
    }

    private final class Watcher: @unchecked Sendable {
        private let lock = NSLock()
        private var _frames: [Frame] = [], _failure: StreamFailure?
        var feed: VideoFeed?
        var frames: [Frame] { lock.withLock { _frames } }
        var failure: StreamFailure? { lock.withLock { _failure } }
        private var _sounds: [Sound] = []
        var sounds: [Sound] { lock.withLock { _sounds } }
        func add(_ sound: Sound) { lock.withLock { _sounds.append(sound) } }
        func add(_ frame: Frame) { lock.withLock { _frames.append(frame) } }
        func fail(_ failure: StreamFailure) { lock.withLock { _failure = failure } }

        init(_ hub: ReolinkHub, _ channel: Int, _ quality: Quality) {
            feed = hub.feed(channel: channel, quality: quality, withSound: true, queue: DispatchQueue(label: "watch"),
                            onEvent: { [weak self] in
                                if case .frame(let frame) = $0 { self?.add(frame) }
                                if case .sound(let sound) = $0 { self?.add(sound) }
                            },
                            onEnd: { [weak self] in self?.fail($0) })
            feed?.start()
        }
    }

    private func until(_ seconds: Double = 15, _ condition: () -> Bool) async throws {
        let end = Date.now + seconds
        while !condition(), Date.now < end { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testPlaysEveryCameraOverEachWay() async throws {
        for digit in 1...3 {
            let hub = try hub(digit)
            let cameras = try await hub.findCameras()
            XCTAssertEqual(cameras.map(\.name), ["Porch & path", "Drive", "Back garden"])
            XCTAssertTrue(hub.trace.contains(["(local)", "(map)", "(relay)"][digit - 1]), hub.trace)

            let watchers = [Watcher(hub, 0, .small), Watcher(hub, 0, .full), Watcher(hub, 1, .small), Watcher(hub, 2, .full), Watcher(hub, 2, .small)]
            try await until { watchers[..<4].allSatisfy { $0.frames.count >= 60 } }
            for (watcher, codec) in zip(watchers, [Codec.h264, .h264, .h265, .h265]) {
                let frames = watcher.frames
                XCTAssertGreaterThanOrEqual(frames.count, 60)
                XCTAssertNil(watcher.failure)
                XCTAssertEqual(frames.first?.isKeyframe, true)
                XCTAssertEqual(frames.first?.format.codec, codec)
                // Every single one, in order, despite the losses
                for (a, b) in zip(frames, frames.dropFirst()) { XCTAssertEqual(Double(b.time &- a.time), 3600, accuracy: 1) }
                if digit == 1, let folder = ProcessInfo.processInfo.environment["DUMP"], let i = watchers.firstIndex(where: { $0 === watcher }) {
                    try annexB(frames).write(to: URL(fileURLWithPath: "\(folder)/reolink\(i).\(codec)"))
                }
            }
            XCTAssertEqual(watchers[4].failure, .noSuchStream)

            // Sound comes with the full pictures only
            XCTAssertEqual(watchers[0].sounds, [])
            let sounds = watchers[1].sounds
            XCTAssertGreaterThan(sounds.count, 12)
            if digit == 2 { checkNote(sounds) } else { try checkAAC(sounds) }

            // Stopping one leaves the rest alone
            watchers[0].feed?.stop()
            try await Task.sleep(nanoseconds: 200_000_000)
            let (stopped, going) = (watchers[0].frames.count, watchers[1].frames.count)
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertEqual(watchers[0].frames.count, stopped)
            XCTAssertGreaterThan(watchers[1].frames.count, going + 5)
            watchers.forEach { $0.feed?.stop() }
            hub.close()
        }
    }

    /// All the small pictures at once, however the recorder treats them.
    private func playTogether(_ digit: Int) async throws {
        let isApart = Flag()
        guard let target = ProcessInfo.processInfo.environment["REOLINK_TEST"] else { throw XCTSkip("REOLINK_TEST isn't set") }
        let parts = target.split(separator: ":")
        let hub = ReolinkHub(login: ReolinkLogin(uid: "95270000FAKE000\(digit)", user: "admin", password: "p@ss/w#rd:1"),
                             servers: [[NetAddress(host: String(parts[0]), port: UInt16(parts[1])!)]])
        hub.listen { isApart.set() }
        let cameras = try await hub.findCameras()
        XCTAssertEqual(cameras.map(\.name), ["Porch & path", "Drive", "Back garden"])
        // The third has only a full stream
        for _ in 0..<2 {
            let watchers = [Watcher(hub, 0, .small), Watcher(hub, 1, .small), Watcher(hub, 2, .full), Watcher(hub, 0, .full)]
            try await until { watchers.allSatisfy { $0.frames.count >= 60 } }
            let counts = watchers.map(\.frames.count)
            XCTAssert(counts.allSatisfy { $0 >= 60 }, "\(counts) \(watchers.map(\.failure))\n\(hub.trace)")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            for (watcher, count) in zip(watchers, counts) { XCTAssertGreaterThan(watcher.frames.count, count + 20, "all of them must go on") }
            XCTAssert(hub.trace.contains("camera 1 small: asked"), hub.trace)
            watchers.forEach { $0.feed?.stop() }
            hub.close()
        }
        XCTAssertEqual(isApart.isSet, digit > 5)
    }

    func testPlaysTogetherOnOneConnection() async throws { try await playTogether(1) }
    func testPlaysTogetherWhenStreamsReplaceEachOther() async throws { try await playTogether(6) }
    func testPlaysTogetherWhenStreamsAreRefused() async throws { try await playTogether(7) }

    func testKeepsNamesPeopleGave() {
        let cameras = [Camera(channel: 0, name: "Camera 1", aspect: 1.5), Camera(channel: 1, name: "Mine"),
                       Camera(channel: 2, name: "Camera 3", aspect: 1), Camera(channel: 7, name: "Camera 8")]
        let found = [Camera(channel: 0, name: "Drive"), Camera(channel: 1, name: "Street")]
        XCTAssertEqual(named(cameras, by: found), [Camera(channel: 0, name: "Drive", aspect: 1.5), Camera(channel: 1, name: "Mine"), Camera(channel: 2, name: "Camera 3", aspect: 1)])
        XCTAssertEqual(named(cameras, by: []), cameras)
        XCTAssertEqual(named(cameras, by: [Camera(channel: 0, name: "Camera 1")]), cameras)
        XCTAssertEqual(merge(found, into: cameras).map(\.name), ["Drive", "Mine"])
    }

    func testComesBackAfterClosing() async throws {
        let hub = try hub(1)
        for _ in 0..<2 {
            let watcher = Watcher(hub, 1, .full)
            try await until { watcher.frames.count > 5 }
            XCTAssertGreaterThan(watcher.frames.count, 5)
            watcher.feed?.stop()
            hub.close()
        }
    }

    func testStaysConnected() async throws {
        let hub = try hub(3), watcher = Watcher(hub, 1, .small)
        try await until { watcher.frames.count > 5 }
        let before = watcher.frames.count
        try await Task.sleep(nanoseconds: 9_000_000_000) // longer than it takes to be hung up on
        XCTAssertNil(watcher.failure)
        XCTAssertGreaterThan(watcher.frames.count, before + 200)
        watcher.feed?.stop()
        hub.close()
    }

    func testCountsTheCamerasOfARecorderThatWontSay() async throws {
        let cameras = try await hub(5).findCameras()
        XCTAssertEqual(cameras, [Camera(channel: 0, name: "Camera 1")])
    }

    // MARK: Recordings, whose clock is two hours ahead of UTC

    func testReadsAPageOfRecordings() {
        func time(_ name: String, _ minute: Int) -> String {
            "<\(name)><year>2026</year><month>9</month><day>18</day><hour>18</hour><minute>\(minute)</minute><second>8</second></\(name)>"
        }
        let page = Tags("<body><FileInfoList version=\"1.1\"><FileInfo><name>0120260918181308</name><Id>/mnt/a/RecM01_DST20260918_181308_181408_x.mp4</Id><streamType>mainStream</streamType><recordType>md, people</recordType>\(time("startTime", 13))\(time("endTime", 14))</FileInfo>"
            + "<FileInfo><name>s</name><streamType>subStream</streamType>\(time("startTime", 13))\(time("endTime", 14))</FileInfo></FileInfoList></body>")
        let files = ReolinkFile.read(page, quality: .full)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.start, NVRTime.parse("2026-09-18T18:13:08Z"))
        XCTAssertEqual(files.first?.end, NVRTime.parse("2026-09-18T18:14:08Z"))
        XCTAssertEqual(files.first?.reasons, ["md", "people"])
        XCTAssertEqual(files.first?.stopName(channel: 1), "0220260918181308")
        var other = files[0]
        other.id = "odd"
        XCTAssertEqual(other.stopName(channel: 1), "0120260918181308")
        other.name = "odd"
        XCTAssertEqual(other.stopName(channel: 1), "0220260918181308")
    }

    private final class Player: @unchecked Sendable {
        private let lock = NSLock()
        private var _frames: [Frame] = [], _failure: StreamFailure?, _isFinished = false
        var feed: ReplayFeed?
        private let began = Date.now
        private var _firstAt: Double?
        var firstAt: Double? { lock.withLock { _firstAt } }
        var frames: [Frame] { lock.withLock { _frames } }
        var failure: StreamFailure? { lock.withLock { _failure } }
        var isFinished: Bool { lock.withLock { _isFinished } }

        init(_ footage: FootageSource, _ span: Footage, _ quality: Quality, channel: Int = 0, speed: Double = 1) {
            feed = footage.replay(channel: channel, span: span, quality: quality, speed: speed, queue: DispatchQueue(label: "player"), onEvent: { [weak self] event in
                self?.lock.withLock {
                    if case .frame(let frame) = event {
                        self?._frames.append(frame)
                        if let self, self._firstAt == nil { self._firstAt = Date.now.timeIntervalSince(self.began) }
                    }
                    if case .finished = event { self?._isFinished = true }
                }
            }, onEnd: { [weak self] failure in self?.lock.withLock { self?._failure = failure } })
            feed?.start()
        }

        /// When each picture was taken.
        var times: [Date] {
            var time: Date?, last: UInt32 = 0
            return frames.compactMap { frame in
                let step = Double(Int32(bitPattern: frame.time &- last)) / 90000
                last = frame.time
                // The recorder's clock starts again when playing does.
                time = time.map { $0 + ((0...1).contains(step) ? step : 0.04) }
                if let taken = frame.taken, abs(taken.timeIntervalSince(time ?? .distantPast)) > 1 { time = taken }
                return time
            }
        }
    }

    private var recorderNow: Date { .now + 7200 }

    private func footage(_ digit: Int) throws -> (ReolinkHub, ReolinkFootage) {
        let hub = try hub(digit)
        return (hub, ReolinkFootage(hub: hub))
    }

    func testListsRecordings() async throws {
        for digit in [1, 6] {
            let (hub, footage) = try footage(digit)
            let offset = await footage.clockOffset()
            XCTAssertEqual(offset ?? 0, 7200, accuracy: 3)
            // Two days ago there was no gap
            let day = NVRTime.startOfDay(recorderNow - 2 * 86400)
            let found = await footage.footage(channel: 0, day: day)
            XCTAssertFalse(found?.isEmpty ?? true, hub.trace)
            XCTAssertGreaterThan(found?.length ?? 0, 20 * 3600)
            var steps: [[Motion]] = []
            for await found in footage.motion(channel: 0, day: day, since: nil) { steps.append(found) }
            let motion = steps.last ?? []
            // All of the day, though each search stops early
            XCTAssertLessThan(motion.first?.span.start ?? .distantFuture, day + 1800)
            XCTAssertGreaterThan(motion.last?.span.start ?? .distantPast, day + 86400 - 1800)
            if digit == 1 {
                // Lines before anything else
                let first = steps.first { $0.contains { !$0.kinds.isSubset(of: Motion.Kind.rules) } } ?? []
                XCTAssertEqual(first.filter { $0.kinds.contains(.crossing) }.count, 24, accuracy: 1)
                XCTAssertEqual(motion.filter { $0.kinds == [.crossing] }.count, 24, accuracy: 1)
            }
            XCTAssertGreaterThan(motion.count, 60)
            let rules: Set<Motion.Kind> = [.crossing, .zone, .loitering, .left, .taken], basic: Set<Motion.Kind> = [.person, .vehicle, .animal, .other]
            XCTAssertEqual(Set(motion.flatMap(\.kinds)), rules.union(basic))
            let report = footage.report.joined(separator: "\n")
            XCTAssertTrue(report.contains(digit == 1 ? "crossline " : "won't say"), report)
            // Only what's new since
            var late: [Motion] = []
            for await found in ReolinkFootage(hub: hub).motion(channel: 0, day: day, since: day + 86400 - 7200) { late = found }
            XCTAssertEqual(late.last?.span, motion.last?.span)
            if digit == 1 { XCTAssertGreaterThan(late.first?.span.end ?? .distantPast, day + 86400 - 7201) }
            // What each camera can tell apart
            let kinds = [await footage.kinds(channel: 0), await footage.kinds(channel: 1), await footage.kinds(channel: 2)]
            XCTAssertEqual(kinds, [rules.union(basic), basic.union([.crossing]), basic])
            // A rule's moment, rather than all of what set it off
            if digit == 1 { XCTAssertEqual(motion.shown(only: [.crossing]).first.map { $0.span.end.timeIntervalSince($0.span.start) }, 10) }
            XCTAssertLessThan(motion.first.map { $0.span.end.timeIntervalSince($0.span.start) } ?? 0, digit == 1 ? 60 : 301)
            hub.close()
        }
    }

    /// Most of the pages of one that reads through everything have nothing. Its
    /// second camera doesn't say of a recording that a line was crossed in it.
    func testShowsLinesBeforeTheWholeDayIsRead() async throws {
        for camera in [0, 1] {
            let (hub, footage) = try footage(2)
            let day = NVRTime.startOfDay(recorderNow - 2 * 86400), began = Date.now
            _ = await footage.footage(channel: camera, day: day)
            var last: [Motion] = [], times: [Int: TimeInterval] = [:]
            for await found in footage.motion(channel: camera, day: day, since: nil) {
                let lines = found.filter { $0.kinds == [.crossing] }
                XCTAssertGreaterThanOrEqual(lines.count, last.filter { $0.kinds == [.crossing] }.count, "some went again")
                // The latest first
                if last.isEmpty { XCTAssertGreaterThan(lines.last?.span.start ?? .distantPast, day + 22 * 3600) }
                if times[lines.count] == nil { times[lines.count] = Date.now.timeIntervalSince(began) }
                last = found
            }
            let took = Date.now.timeIntervalSince(began)
            print("camera \(camera): lines after", times.sorted { $0.key < $1.key }.map { "\($0.key): \(Int($0.value * 1000)) ms" }, "all after \(took) s")
            print(footage.report.joined(separator: "\n"))
            // It's there at once the next time.
            let again = Date.now
            var first: [Motion]?
            for await found in footage.motion(channel: camera, day: day, since: nil) { first = first ?? found }
            XCTAssertEqual(first?.count, last.count)
            XCTAssertLessThan(Date.now.timeIntervalSince(again), 0.2)
            XCTAssertLessThan(times.values.min() ?? 99, 3, hub.trace)
            XCTAssertLessThan(took, 30, hub.trace)
            // When exactly, not just in which recording
            XCTAssertEqual(last.filter { $0.kinds == [.crossing] && $0.span.end.timeIntervalSince($0.span.start) == 10 }.count, 24, accuracy: 1, hub.trace)
            XCTAssertEqual(last.filter { $0.kinds == [.person] }.count, 24, accuracy: 1, hub.trace)
            hub.close()
        }
    }

    /// One that never lists the lines crossed still says so of its recordings.
    func testFindsRulesInRecordings() async throws {
        let (hub, footage) = try footage(3)
        var motion: [Motion] = []
        for await found in footage.motion(channel: 0, day: NVRTime.startOfDay(recorderNow - 2 * 86400), since: nil) { motion = found }
        XCTAssertEqual(motion.filter { $0.kinds == [.crossing] }.count, 24, accuracy: 1, hub.trace)
        XCTAssertEqual(motion.filter { $0.kinds == [.person] }.count, 24, accuracy: 1, hub.trace)
        // It refuses to be asked for several pages at once.
        XCTAssertTrue(footage.report.last?.contains("1 at once") == true, "\(footage.report)")
        hub.close()
    }

    /// Whichever way a recorder manages, it plays from the moment chosen and on
    /// into the next file without missing or repeating a picture.
    private func playRecording(_ digit: Int, _ quality: Quality = .full) async throws {
        let (hub, footage) = try footage(digit)
        // Five seconds before a file ends
        let files = await footage.footage(channel: 0, day: recorderNow - 86400)
        let base = files?.first?.start ?? NVRTime.startOfDay(recorderNow - 86400)
        let from = digit == 7 ? base + 7200 : base + 7200 - 6
        let player = Player(footage, Footage(start: from, end: from + 3600), quality)
        try await until(25) { player.frames.count >= 300 || player.failure != nil }
        XCTAssertNil(player.failure, hub.trace)
        print("recorder \(digit): first picture after \(player.firstAt ?? 99) s")
        let times = player.times
        XCTAssertGreaterThanOrEqual(times.count, 300, hub.trace)
        guard times.count >= 300 else { return }
        XCTAssertEqual(player.frames[0].isKeyframe, true)
        XCTAssertEqual(times[0].timeIntervalSince(from), 0, accuracy: 3.1, hub.trace)
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertEqual(b.timeIntervalSince(a), 0.04, accuracy: 1.1) }
        XCTAssertEqual(times[299].timeIntervalSince(times[0]), 299 * 0.04, accuracy: 2.1)

        // Told to wait, it does, then goes on exactly where it was
        player.feed?.isReading = false
        try await Task.sleep(nanoseconds: 600_000_000)
        let count = player.frames.count
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(player.frames.count, count)
        player.feed?.isReading = true
        try await until { player.frames.count >= count + 100 }
        XCTAssertGreaterThanOrEqual(player.frames.count, count + 100, hub.trace)
        let all = player.frames
        // The stand-in's pictures repeat, but not within its loop
        for i in max(1, count - 20)..<min(all.count, count + 20) {
            XCTAssertNotEqual(all[i].data, all[i - 1].data, "\(i - count)")
        }
        if all.count > count + 1 {
            let times = player.times
            XCTAssertEqual(times[count + 1].timeIntervalSince(times[count - 1]), 0.08, accuracy: 1.1)
        }

        // The next place, as when dragging
        player.feed?.stop()
        let next = Player(footage, Footage(start: from - 3000, end: from), .small)
        try await until { next.frames.count > 3 || next.failure != nil }
        XCTAssertEqual(next.times.first.map { $0.timeIntervalSince(from - 3000) } ?? 99, 0, accuracy: 3.1, hub.trace)
        next.feed?.stop()
        XCTAssertFalse(hub.trace.contains("already"), hub.trace)
        hub.close()
    }

    /// A connection plays only one at a time, so each camera has its own.
    func testPlaysTwoCamerasRecordingsTogether() async throws {
        guard let target = ProcessInfo.processInfo.environment["REOLINK_TEST"] else { throw XCTSkip("REOLINK_TEST isn't set") }
        let parts = target.split(separator: ":")
        let hub = ReolinkHub(login: ReolinkLogin(uid: "95270000FAKE0001", user: "admin", password: "p@ss/w#rd:1"), isApart: true,
                             servers: [[NetAddress(host: String(parts[0]), port: UInt16(parts[1])!)]])
        let footage = ReolinkFootage(hub: hub), from = recorderNow - 86400
        let players = [0, 1].map { Player(footage, Footage(start: from, end: from + 600), .small, channel: $0) }
        try await until(20) { players.allSatisfy { $0.frames.count > 250 } }
        for player in players {
            XCTAssertNil(player.failure)
            XCTAssertGreaterThan(player.frames.count, 250, hub.trace)
            player.feed?.stop()
        }
        hub.close()
    }

    /// The last second of a file has no whole picture in it.
    func testBeginsAtTheVeryEndOfAFile() async throws {
        let (hub, footage) = try footage(1)
        let base = await footage.footage(channel: 0, day: recorderNow - 86400)?.first?.start ?? recorderNow
        let from = base + 7200 - 1
        let player = Player(footage, Footage(start: from, end: from + 3600), .full)
        try await until { player.frames.count > 0 || player.failure != nil }
        XCTAssertLessThan(player.firstAt ?? 99, 4, hub.trace)
        XCTAssertEqual(player.times.first?.timeIntervalSince(from) ?? 99, 0, accuracy: 3)
        player.feed?.stop()
        hub.close()
    }

    func testPlaysRecordingsFaster() async throws {
        let (hub, footage) = try footage(1)
        // Not across the end of a file, which takes a moment
        let from = (await footage.footage(channel: 0, day: recorderNow - 86400)?.first?.start ?? recorderNow) + 7260
        for (speed, least) in [(1.0, 30), (4.0, 120)] {
            let player = Player(footage, Footage(start: from, end: from + 3600), .small, speed: speed)
            try await until { player.frames.count > 0 || player.failure != nil }
            let count = player.frames.count
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let came = player.frames.count - count
            XCTAssertGreaterThan(came, least * 2 * 8 / 10, "\(speed)")
            if speed == 1 { XCTAssertLessThan(came, 100) }
            player.feed?.stop()
        }
        hub.close()
    }

    func testPlaysRecordingsByFile() async throws { try await playRecording(1) }
    func testPlaysSmallRecordings() async throws { try await playRecording(1, .small) }
    func testPlaysWhenSmallOnesAreNotKept() async throws { try await playRecording(2, .small) }
    func testPlaysRecordingsStampedInUTC() async throws { try await playRecording(3) }
    func testPlaysWhenItCannotSeek() async throws { try await playRecording(5) }
    func testPlaysByTime() async throws { try await playRecording(6) }
    func testPlaysWithoutAList() async throws { try await playRecording(7) }

    /// Pictures on their way when it's told to wait mustn't confuse where it goes on.
    func testWaitsOftenWithoutLosingItsPlace() async throws {
        let runs = [1, 5, 5, 5, 6].map { digit in
            Task {
                let (hub, footage) = try self.footage(digit)
                let day = await footage.footage(channel: 0, day: self.recorderNow - 86400)
                let from = (day?.first?.start ?? self.recorderNow - 86400) + 7200
                let player = Player(footage, Footage(start: from, end: from + 3600), .full)
                for i in 1...12 {
                    let count = player.frames.count
                    try await self.until { player.frames.count > count + 40 }
                    player.feed?.isReading = false
                    try await Task.sleep(nanoseconds: UInt64(20_000_000 * (i % 4 + 1)))
                    player.feed?.isReading = true
                }
                let times = player.times
                XCTAssertGreaterThan(times.count, 400, "\(digit)\n" + hub.trace)
                for (a, b) in zip(times, times.dropFirst()) where abs(b.timeIntervalSince(a) - 0.04) > 1.1 {
                    XCTFail("recorder \(digit) went \(b.timeIntervalSince(a)) s")
                }
                player.feed?.stop()
                hub.close()
            }
        }
        for run in runs { try await run.value }
    }

    func testGoesThroughManyPlacesQuickly() async throws {
        let (hub, footage) = try footage(1)
        _ = await footage.footage(channel: 0, day: recorderNow - 86400)
        let base = recorderNow - 86400
        var players: [Player] = []
        for i in 0..<12 {
            players.last?.feed?.stop()
            players.append(Player(footage, Footage(start: base + Double(i) * 60, end: base + 7200), .small))
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        let last = players[11]
        try await until { last.frames.count > 5 }
        XCTAssertEqual(last.times.first.map { $0.timeIntervalSince(base + 660) } ?? 99, 0, accuracy: 3.1, hub.trace)
        last.feed?.stop()
        hub.close()
    }

    func testReportsWhatWentWrong() async throws {
        for (digit, password, expected) in [(1, "wrong", StreamFailure.badLogin), (9, "x", .unknownRecorder), (4, "x", .recorderSilent)] {
            let hub = try hub(digit, password: password)
            for _ in 0..<(expected == .badLogin ? 2 : 1) {
                do {
                    _ = try await hub.findCameras()
                    XCTFail("connected")
                } catch { XCTAssertEqual(error as? StreamFailure, expected) }
            }
            XCTAssertFalse(hub.trace.contains("FAKE"), "nothing private in here: \(hub.trace)")
            XCTAssertFalse(hub.trace.contains("127.0"), hub.trace)
        }
    }
}

func annexB(_ frames: [Frame]) -> Data {
    var out = Data()
    for frame in frames {
        if frame.isKeyframe { for set in frame.format.parameterSets { out += [0, 0, 0, 1] + set } }
        var i = frame.data.startIndex
        while i < frame.data.endIndex {
            let size = frame.data[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) }
            out += [0, 0, 0, 1] + frame.data[(i + 4)..<(i + 4 + size)]
            i += 4 + size
        }
    }
    return out
}
