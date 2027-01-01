import XCTest
@testable import Core

final class LoginTests: XCTestCase {
    func testMD5ReferenceValues() { // RFC 1321
        XCTAssertEqual(md5Hex(""), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(md5Hex("message digest"), "f96b697d7cb7938d525a2f31aaf161d0")
        XCTAssertEqual(md5Hex(String(repeating: "1234567890", count: 8)), "57edf4a22be3c955ac49da2e2107b67a")
    }

    func testDigestReferenceExample() throws { // RFC 2617, section 3.5
        let c = try XCTUnwrap(LoginChallenge(header: """
        Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", \
        opaque="5ccc069c403ebaf9f0171e9517f40e41"
        """))
        let a = c.authorization(user: "Mufasa", password: "Circle Of Life", method: "GET", uri: "/dir/index.html",
                                count: 1, cnonce: "0a4f113b")
        XCTAssertTrue(a.contains("response=\"6629fae49393a05397450978507c4ef1\""), a)
        XCTAssertTrue(a.contains("opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""), a)
    }

    func testPrefersDigestAndSkipsWhatItCannotDo() {
        let best = LoginChallenge.best(of: [
            "Basic realm=\"x\"", "Digest realm=\"a\", nonce=\"n1\", algorithm=SHA-256",
            "Digest realm=\"b, c\", nonce=\"n2\", stale=\"TRUE\"",
        ])
        XCTAssertEqual(best?.realm, "b, c")
        XCTAssertEqual(best?.isStale, true)
        XCTAssertEqual(LoginChallenge.best(of: ["Basic realm=\"x\""])?.isDigest, false)
        XCTAssertNil(LoginChallenge.best(of: ["Negotiate"]))
    }
}

final class ParserTests: XCTestCase {
    private let stream = Array("RTSP/1.0 200 OK\r\nCSeq: 2\r\ncontent-length: 5\r\n\r\nhello".utf8)
        + [0x24, 0, 0, 3, 1, 2, 3] + Array("RTSP/1.0 401 Unauthorized\r\nCSeq: 3\r\nA: x\r\nA: y\r\n\r\n".utf8)

    private func messages(chunk: Int) throws -> [RTSPParser.Message] {
        var parser = RTSPParser()
        var found: [RTSPParser.Message] = []
        for start in stride(from: 0, to: stream.count, by: chunk) {
            parser.append(stream[start..<min(start + chunk, stream.count)])
            while let m = try parser.next() { found.append(m) }
        }
        return found
    }

    func testSameResultHoweverTheBytesArrive() throws {
        let whole = try messages(chunk: stream.count)
        XCTAssertEqual(whole.count, 3)
        XCTAssertEqual(whole[1], .packet(channel: 0, [1, 2, 3]))
        guard case .response(let first) = whole[0], case .response(let last) = whole[2] else { return XCTFail() }
        XCTAssertEqual(first.body, "hello")
        XCTAssertEqual(last.all("a"), ["x", "y"])
        for chunk in 1...9 { XCTAssertEqual(try messages(chunk: chunk), whole, "chunks of \(chunk)") }
    }

    func testRejectsNonsense() {
        var parser = RTSPParser()
        parser.append(Array("HTTP/1.1 200 OK\r\n\r\n".utf8))
        XCTAssertThrowsError(try parser.next())
        parser = RTSPParser()
        parser.append(Array("RTSP/1.0 200 OK\r\nContent-Length: -5\r\n\r\n".utf8))
        XCTAssertThrowsError(try parser.next())
        parser = RTSPParser()
        parser.append([UInt8](repeating: 65, count: 100_000))
        XCTAssertThrowsError(try parser.next())
    }
}

final class FrameTests: XCTestCase {
    private func packet(_ seq: UInt16, time: UInt32, marker: Bool = false, _ body: [UInt8]) -> [UInt8] {
        [0x80, marker ? 0xe0 : 0x60, UInt8(seq >> 8), UInt8(seq & 0xff)]
            + (0..<4).map { UInt8(truncatingIfNeeded: time >> (24 - 8 * UInt32($0))) } + [0, 0, 0, 1] + body
    }
    private let ready = VideoFormat(codec: .h264, sps: [0x67, 1], pps: [0x68, 1])

    func testWaitsForAKeyframe() {
        var a = FrameAssembler(format: ready)
        XCTAssertEqual(a.add(packet: packet(1, time: 1, marker: true, [0x41, 9])), [])
        let key = a.add(packet: packet(2, time: 2, marker: true, [0x65, 9]))
        XCTAssertEqual(key, [Frame(format: ready, isKeyframe: true, data: Data([0, 0, 0, 2, 0x65, 9]), time: 2)])
        XCTAssertEqual(a.add(packet: packet(3, time: 3, marker: true, [0x41, 9])).first?.isKeyframe, false)
    }

    func testJoinsPiecesAndPicksUpNewParameters() {
        var a = FrameAssembler(format: VideoFormat(codec: .h264))
        XCTAssertEqual(a.add(packet: packet(65534, time: 5, [24, 0, 2, 0x67, 7, 0, 2, 0x68, 8])), [])
        XCTAssertEqual(a.add(packet: packet(65535, time: 5, [0x7c, 0x85, 1, 2])), [])
        let frames = a.add(packet: packet(0, time: 5, marker: true, [0x7c, 0x45, 3])) // sequence wraps
        XCTAssertEqual(frames.first?.data, Data([0, 0, 0, 4, 0x65, 1, 2, 3]))
        XCTAssertEqual(frames.first?.format.sps, [0x67, 7])
    }

    func testDropsAPieceWithAGap() {
        var a = FrameAssembler(format: ready)
        _ = a.add(packet: packet(1, time: 1, marker: true, [0x65, 9]))
        _ = a.add(packet: packet(2, time: 2, [0x7c, 0x81, 1]))
        XCTAssertEqual(a.add(packet: packet(4, time: 2, marker: true, [0x7c, 0x41, 3])), [])
    }

    func testEndsAPictureWhenTheTimeChanges() {
        var a = FrameAssembler(format: ready)
        XCTAssertEqual(a.add(packet: packet(1, time: 1, [0x65, 1])), [])
        XCTAssertEqual(a.add(packet: packet(2, time: 2, marker: true, [0x41, 2])).map(\.isKeyframe), [true, false])
    }

    func testH265Pieces() {
        var a = FrameAssembler(format: VideoFormat(codec: .h265, vps: [64, 1], sps: [66, 1], pps: [68, 1]))
        _ = a.add(packet: packet(1, time: 1, [49 << 1, 1, 0x80 | 19, 5, 6]))
        let frames = a.add(packet: packet(2, time: 1, marker: true, [49 << 1, 1, 0x40 | 19, 7]))
        XCTAssertEqual(frames.first?.data, Data([0, 0, 0, 5, 19 << 1, 1, 5, 6, 7]))
        XCTAssertEqual(frames.first?.isKeyframe, true)
    }

    func testSurvivesDamagedPackets() {
        var generator = SystemRandomNumberGenerator()
        for codec in [Codec.h264, .h265] {
            var a = FrameAssembler(format: VideoFormat(codec: codec))
            for _ in 0..<20_000 {
                var bytes = (0..<Int.random(in: 0...40, using: &generator)).map { _ in UInt8.random(in: 0...255) }
                if !bytes.isEmpty { bytes[0] = bytes[0] & 0x3f | 0x80 }
                _ = a.add(packet: bytes)
            }
        }
    }
}

final class SetupTests: XCTestCase {
    func testTrackAddresses() {
        func control(_ line: String, base: String) -> String? {
            SDPVideo("m=audio 0 RTP/AVP 8\r\na=control:a\r\nm=video 0 RTP/AVP 96\r\na=control:\(line)\r\na=rtpmap:96 H264/90000\r\n", base: base)?.control
        }
        XCTAssertEqual(control("rtsp://n/x/trackID=1", base: "rtsp://n/x/"), "rtsp://n/x/trackID=1")
        XCTAssertEqual(control("trackID=1", base: "rtsp://n/x/"), "rtsp://n/x/trackID=1")
        XCTAssertEqual(control("trackID=1", base: "rtsp://n/x"), "rtsp://n/x/trackID=1")
        XCTAssertEqual(control("*", base: "rtsp://n/x"), "rtsp://n/x")
        XCTAssertNil(SDPVideo("m=audio 0 RTP/AVP 8\r\na=rtpmap:8 PCMA/8000\r\n", base: ""))
    }

    func testAddresses() {
        XCTAssertEqual(NVRAddress(" 192.168.1.50 ")?.rtspURL(channel: 3, .small), "rtsp://192.168.1.50:554/Streaming/Channels/302")
        XCTAssertEqual(NVRAddress("nvr.local:8554")?.rtspPort, 8554)
        XCTAssertEqual(NVRAddress("http://192.168.1.50:81/doc/page")?.httpPort, 81)
        XCTAssertEqual(NVRAddress("http://192.168.1.50:81/doc/page")?.rtspPort, 554)
        for bad in ["", "a b", "me@host", "host:0", "host:x", "a:1:2"] { XCTAssertNil(NVRAddress(bad), bad) }
    }

    func testChannelNames() {
        let xml = """
        <?xml version="1.0"?><InputProxyChannelList xmlns="http://www.hikvision.com/ver20/XMLSchema">
        <InputProxyChannel><id>2</id><name></name></InputProxyChannel>
        <InputProxyChannel><id>1</id><name>Front &amp; drive</name><sourceInputPortDescriptor><id>7</id><name>x</name></sourceInputPortDescriptor></InputProxyChannel>
        </InputProxyChannelList>
        """
        XCTAssertEqual(parseChannelList(Data(xml.utf8)).map(\.name), ["Front & drive", "Camera 2"])
        XCTAssertEqual(parseChannelList(Data("<html>login".utf8)), [])
    }

    func testWrongPasswordIsTriedOnlyOnce() throws {
        var client = RTSPClient(url: "rtsp://n/1", user: "u", password: "p")
        _ = client.start()
        let refusal = { (n: Int) in Array("RTSP/1.0 401 No\r\nCSeq: \(n)\r\nWWW-Authenticate: Digest realm=\"r\", nonce=\"n\(n)\"\r\n\r\n".utf8) }
        XCTAssertEqual(try client.receive(refusal(1)).count, 1)
        XCTAssertThrowsError(try client.receive(refusal(2))) { XCTAssertEqual($0 as? RTSPError, .badLogin) }
    }
}

final class PlaybackTests: XCTestCase {
    private func time(_ text: String) -> Date { NVRTime.parse(text)! }

    func testReadsTheRecordersClockAsWritten() {
        XCTAssertEqual(NVRTime.long(time("2026-07-01T14:05:09+01:00")), "2026-07-01T14:05:09Z")
        XCTAssertEqual(NVRTime.short(time("2026-07-01 14:05:09Z")), "20260701T140509Z")
        XCTAssertEqual(time("20260701T140509Z"), time("2026-07-01T14:05:09-06:00"))
        XCTAssertNil(NVRTime.parse("2026-07-01"))
        XCTAssertEqual(parseClock(Data("<Time><localTime>2026-07-01T14:05:09+01:00</localTime></Time>".utf8)), time("20260701T140509Z"))
    }

    /// Just after midnight here, a recorder can still be on the day before, or well into the next.
    func testTodayIsTodayOnEveryClock() {
        let mine = time("2027-01-01T00:24:00Z")
        for (theirs, today, before) in [("2026-12-31T16:24:00Z", "2026-12-31T00:00:00Z", "2026-12-30T00:00:00Z"),
                                        ("2027-01-01T00:20:00Z", "2027-01-01T00:00:00Z", "2026-12-31T00:00:00Z"),
                                        ("2027-01-02T03:00:00Z", "2027-01-02T00:00:00Z", "2027-01-01T00:00:00Z")] {
            let clock = time(theirs)
            XCTAssertEqual(NVRTime.startOfDay(NVRTime.day(mine, by: mine, on: clock)), time(today))
            XCTAssertEqual(NVRTime.startOfDay(NVRTime.day(mine - 86400, by: mine, on: clock)), time(before))
            XCTAssertEqual(NVRTime.startOfDay(NVRTime.day(time("2026-12-31T00:00:00Z"), by: mine, on: clock)), time(before))
        }
    }

    func testPlaybackAddress() {
        XCTAssertEqual(NVRAddress("192.168.1.50")!.playbackURL(channel: 3, from: time("20261228T120000Z"), to: time("20261228T130000Z")),
                       "rtsp://192.168.1.50:554/Streaming/tracks/301/?starttime=20261228T120000Z&endtime=20261228T130000Z")
    }

    func testJoinsClipsAndFindsTheNext() {
        func clip(_ a: Double, _ b: Double) -> Footage { Footage(start: Date(timeIntervalSince1970: a), end: Date(timeIntervalSince1970: b)) }
        let all = [clip(100, 200), clip(0, 98), clip(150, 180), clip(500, 600), clip(700, 700)].joined()
        XCTAssertEqual(all, [clip(0, 200), clip(500, 600)])
        XCTAssertEqual(all.covering(orAfter: Date(timeIntervalSince1970: 50)), clip(0, 200))
        XCTAssertEqual(all.covering(orAfter: Date(timeIntervalSince1970: 200)), clip(500, 600))
        XCTAssertNil(all.covering(orAfter: Date(timeIntervalSince1970: 600)))
    }

    func testSearchContinuesFromTheLastClip() {
        func reply(_ status: String, _ spans: [(String, String)]) -> Data {
            Data(("<CMSearchResult xmlns=\"x\"><responseStatusStrg>\(status)</responseStatusStrg><matchList>" + spans.map {
                "<searchMatchItem><timeSpan><startTime>\($0.0)</startTime><endTime>\($0.1)</endTime></timeSpan></searchMatchItem>"
            }.joined() + "</matchList></CMSearchResult>").utf8)
        }
        var search = FootageSearch(channel: 1, from: time("20261228T000000Z"), to: time("20261229T000000Z"))
        let first = reply("MORE", [("2026-12-28T00:00:00Z", "2026-12-28T01:00:00Z"), ("2026-12-28T01:00:01Z", "2026-12-28T02:00:00Z")])
        XCTAssertEqual(search.receive(first), true)
        XCTAssertTrue(String(decoding: search.body, as: UTF8.self).contains("<startTime>2026-12-28T02:00:00Z</startTime>"))
        XCTAssertEqual(search.receive(first), false, "the same page again must not loop for ever")
        XCTAssertEqual(search.receive(reply("OK", [("2026-12-28T05:00:00Z", "2026-12-28T06:00:00Z")])), false)
        XCTAssertEqual(search.found.map { NVRTime.short($0.end) }, ["20261228T020000Z", "20261228T060000Z"])
        XCTAssertEqual(search.receive(reply("NO MATCHES", [])), false)
        XCTAssertNil(search.receive(Data("<html>".utf8)))
        XCTAssertTrue(String(decoding: search.body, as: UTF8.self).contains(".std-cgi.com</metadataDescriptor>"))
        let motion = FootageSearch(channel: 1, from: .now, to: .now, motionOnly: true)
        XCTAssertTrue(String(decoding: motion.body, as: UTF8.self).contains(".std-cgi.com/motion</metadataDescriptor>"))
        XCTAssertEqual(search.found.length, 3 * 3600)
        XCTAssertNil(search.receive(Data("<ResponseStatus><statusString>Invalid Operation</statusString></ResponseStatus>".utf8)))
    }

    func testMotionEvents() {
        let day = NVRTime.parse("2026-12-28T00:00:00Z")!
        func motion(_ from: Double, _ to: Double, _ kinds: Set<Motion.Kind>) -> Motion { Motion(span: Footage(start: day + from, end: day + to), kinds: kinds) }
        let all = [motion(500, 520, [.vehicle]), motion(100, 110, [.other]), motion(115, 130, [.person])].joined()
        XCTAssertEqual(all, [motion(100, 130, [.other, .person]), motion(500, 520, [.vehicle])])
        XCTAssertEqual(all[0].known, [.person])
        // A car goes by, someone crosses a line in the middle of it, and later another car
        let busy = [motion(100, 200, [.vehicle]), motion(150, 160, [.person]), motion(152, 153, [.crossing]), motion(170, 175, [.person]), motion(900, 910, [.vehicle])]
        let crossed = motion(152, 153, [.vehicle, .person, .crossing])
        XCTAssertEqual(busy.shown(only: []), [motion(100, 200, [.vehicle, .person]), crossed, motion(900, 910, [.vehicle])])
        XCTAssertEqual(crossed.known.first, .crossing)
        // Someone who comes to cross it is one event, from when they came
        XCTAssertEqual([motion(100, 140, [.person]), motion(120, 130, [.crossing])].shown(only: []), [motion(100, 140, [.person, .crossing])])
        XCTAssertEqual(busy.shown(only: [.crossing]), [motion(152, 153, [.vehicle, .person, .crossing])])
        XCTAssertEqual(busy.shown(only: [.person]), [motion(150, 175, [.vehicle, .person, .crossing])])
        XCTAssertEqual(busy.shown(only: [.crossing, .vehicle]).map(\.span.start), [day + 100, day + 152, day + 900])
        XCTAssertEqual(busy.shown(only: [.taken]), [])
        XCTAssertEqual([Motion]().shown(only: [.person]), [])
        XCTAssertEqual(motion(0, 1, [.other]).known, [.other])
        XCTAssertEqual(all.next(after: day + 100)?.span.start, day + 500)
        XCTAssertNil(all.next(after: day + 498))
        XCTAssertEqual(all.previous(before: day + 503)?.span.start, day + 100)
        XCTAssertEqual(all.previous(before: day + 515)?.span.start, day + 500)
    }

    func testPacing() {
        var pacer = Pacer()
        XCTAssertEqual(pacer.due(.max - 1799, now: 10), 10)
        XCTAssertEqual(pacer.due(1800, now: 10), 10.04, accuracy: 0.001) // the clock wrapped round
        XCTAssertEqual(pacer.due(5400, now: 12), 12, accuracy: 0.001) // late
        XCTAssertEqual(pacer.due(9000, now: 12), 12.04, accuracy: 0.001)
        XCTAssertEqual(pacer.due(900_000_000, now: 12), 12.08, accuracy: 0.001) // a new clip
        XCTAssertEqual(pacer.elapsed, 0.16, accuracy: 0.001)
        pacer.speed = 2
        XCTAssertEqual(pacer.due(900_003_600, now: 12), 12.1, accuracy: 0.001)
        XCTAssertEqual(pacer.elapsed, 0.2, accuracy: 0.001)
        pacer.stretch(by: 2)
        XCTAssertEqual(pacer.due(900_005_400, now: 12), 12.12, accuracy: 0.001)
        XCTAssertEqual(pacer.elapsed, 0.44, accuracy: 0.001)
    }

    /// Asked for four times as fast, recorders write the timestamps differently.
    func testWorkingOutWhatTimestampsMean() {
        /// How much a second stands for, and after how many pictures that was known.
        func gauge(usual: Double?, step: Double, every: Double) -> (Double, Int)? {
            var gauge = SpeedGauge(speed: 4, usual: usual)
            for i in 0..<400 {
                if let found = gauge.add(UInt32(Double(i) * step * 90000), now: 5 + Double(i) * every) { return (found, i) }
            }
            return nil
        }
        XCTAssert(gauge(usual: 0.04, step: 0.04, every: 0.01) ?? (0, 0) == (1, 12)) // as recorded
        XCTAssert(gauge(usual: 0.04, step: 0.01, every: 0.01) ?? (0, 0) == (4, 12)) // squeezed
        XCTAssert(gauge(usual: 0.04, step: 0.04, every: 0.04) ?? (0, 0) == (1, 12)) // took no notice
        // Only whole pictures, two seconds of footage apart
        XCTAssertEqual(gauge(usual: 0.04, step: 1.9, every: 0.5)?.0, 1)
        XCTAssertEqual(gauge(usual: 0.04, step: 0.5, every: 0.5)?.0, 4)
        XCTAssertEqual(gauge(usual: nil, step: 0.01, every: 0.01)?.0, 4)
        XCTAssertEqual(gauge(usual: nil, step: 0.04, every: 0.01)?.0, 1)
    }

    func testSkippingWhatIsQuiet() {
        let noon = time("2026-12-28T12:00:00Z")
        let motion = [Motion(span: Footage(start: noon, end: noon + 20)), Motion(span: Footage(start: noon + 600, end: noon + 610))]
        XCTAssertTrue(motion.isQuiet(at: noon - 60))
        XCTAssertFalse(motion.isQuiet(at: noon - 3)) // about to begin
        XCTAssertFalse(motion.isQuiet(at: noon + 22))
        XCTAssertTrue(motion.isQuiet(at: noon + 30))
        XCTAssertEqual(motion.next(after: noon + 30)?.span.start, noon + 600)
        XCTAssertNil(motion.next(after: noon + 620))
    }

    func testFrigateAddresses() {
        XCTAssertEqual(FrigateAddress(" 192.168.1.60 ")?.text, "http://192.168.1.60:5000")
        XCTAssertEqual(FrigateAddress("192.168.1.60:5050/review?x=1")?.text, "http://192.168.1.60:5050")
        XCTAssertEqual(FrigateAddress("https://frigate.example.com/")?.text, "https://frigate.example.com")
        for wrong in ["", "  ", "not an address", "ftp://a", "http://"] { XCTAssertNil(FrigateAddress(wrong), wrong) }
        let at = Date(timeIntervalSince1970: 1_700_000_000.7)
        XCTAssertEqual(FrigateAddress("a")?.events(camera: "front door&x", from: at, to: at + 60, limit: 1).absoluteString,
                       "http://a:5000/api/events?cameras=front%20door%26x&after=1700000000&before=1700000060&limit=1&include_thumbnails=0")
        XCTAssertEqual(FrigateAddress("a")?.thumbnail("1700000000.7-abc").absoluteString, "http://a:5000/api/events/1700000000.7-abc/thumbnail.jpg")
    }

    /// Shaped like version 0.17's.
    func testReadsWhatFrigateSaw() throws {
        let seen = try XCTUnwrap(FrigateReply.sightings(Data("""
        [{"id":"3-c","camera":"front","label":"person","zones":["front_doorstep"],"start_time":1700000300.5,"end_time":null,"has_clip":true,
          "sub_label":null,"top_score":null,"box":null,"data":{"box":[0.4,0.3],"path_data":[[[0.7,0.9],1700000301.1]]}},
         {"id":"2-b","camera":"front","label":"person","zones":[],"start_time":1700000200,"end_time":1700000239.5,"sub_label":"sam"},
         {"id":"1-a","label":"car","zones":["garden_gate","front_doorstep"],"start_time":1700000100,"end_time":1700000110,"sub_label":["blue car",0.9]},
         {"id":"0-x","label":"person"}, 7]
        """.utf8)))
        XCTAssertEqual(seen.map(\.id), ["1-a", "2-b", "3-c"])
        XCTAssertEqual(seen.map(\.name), ["Blue car", "Sam", "Person"])
        XCTAssertEqual(seen.map(\.kind), [.vehicle, .person, .person])
        XCTAssertEqual(seen[0].places, ["Garden gate", "Front doorstep"])
        XCTAssertNil(seen[2].end)
        XCTAssertNil(FrigateReply.sightings(Data("<html>".utf8)))
        XCTAssertEqual(FrigateReply.cameras(Data(#"{"cameras":{"garden":{"a":[1]},"front":{}},"mqtt":{}}"#.utf8)), ["front", "garden"])
        XCTAssertNil(FrigateReply.cameras(Data(#"{"hello":1}"#.utf8)))

        // On the recorder's clock, each by itself however close together
        let now = Date(timeIntervalSince1970: 1_700_000_400)
        let motion = seen.motion(clockOffset: 3600, now: now + 3600)
        XCTAssertEqual(motion.map(\.span.start), seen.map { $0.start + 3600 })
        XCTAssertEqual(motion[1].span.end.timeIntervalSince(motion[1].span.start), 39.5, accuracy: 0.01)
        XCTAssertEqual(motion[2].span.end, now + 3600)
    }

    func testMatchesCamerasByName() {
        let frigate = ["doorbell", "front", "garden", "street_right"]
        XCTAssertEqual(likelyMatch(for: "FRONT DOOR", among: frigate), "front")
        XCTAssertEqual(likelyMatch(for: "Street Right", among: frigate), "street_right")
        XCTAssertNil(likelyMatch(for: "Camera 2", among: frigate))
        XCTAssertNil(likelyMatch(for: "Side", among: ["side_left", "side_right"]))
    }

    func testLinks() throws {
        func link(_ text: String) -> CameraLink? { URL(string: text).flatMap(CameraLink.init) }
        let cameras = [(1, "Drive"), (1001, "Front door"), (2, "1001")]
        func found(_ text: String) -> Int? { link(text)?.find(in: cameras, id: \.0, name: \.1)?.0 }
        XCTAssertEqual(found("cameras-viewer://camera/1"), 1)
        XCTAssertEqual(found("cameras-viewer://camera/1001"), 1001)
        XCTAssertEqual(found("cameras-viewer://camera/front%20DOOR"), 1001)
        XCTAssertNil(found("cameras-viewer://camera/9"))
        XCTAssertNil(link("cameras-viewer://camera"))
        XCTAssertNil(link("cameras-viewer://settings/1"))
        XCTAssertNil(link("cameras-viewer://camera/1")?.moment)
        XCTAssertEqual(link("cameras-viewer://camera/1?at=1735470000.5")?.moment, Date(timeIntervalSince1970: 1735470000.5))
        XCTAssertNil(try XCTUnwrap(link("cameras-viewer://camera/1?at=now")).moment)
    }
}

final class SavedSitesTests: XCTestCase {
    func testReadsWhatTheFirstVersionsSaved() throws {
        let old = Data(#"{"address":{"host":"10.0.0.2","rtspPort":554,"httpPort":80},"user":"admin","cameras":[{"channel":2,"name":"Garden","aspect":1.5},{"channel":1,"name":"Drive"}],"loginRejected":true}"#.utf8)
        let sites = SavedSite.read(nil, orOld: old)
        XCTAssertEqual(sites.count, 1)
        XCTAssertEqual(sites[0].id, 0)
        XCTAssertEqual(sites[0].address, NVRAddress("10.0.0.2"))
        XCTAssertEqual(sites[0].cameras.map(\.name), ["Garden", "Drive"])
        XCTAssertTrue(sites[0].loginRejected)
        var both = sites
        both.append(SavedSite(id: 1, name: "Parents", uid: "ABC", user: "admin", cameras: []))
        XCTAssertEqual(SavedSite.read(try JSONEncoder().encode(both), orOld: old), both)
        XCTAssertEqual(SavedSite.read(nil, orOld: nil), [])
    }

    func testKeepsNamesAndOrder() {
        let old = [Camera(channel: 3, name: "Mine", aspect: 2), Camera(channel: 1, name: "Gone")]
        let merged = merge([Camera(channel: 0, name: "New"), Camera(channel: 3, name: "CH4")], into: old)
        XCTAssertEqual(merged, [Camera(channel: 3, name: "Mine", aspect: 2), Camera(channel: 0, name: "New")])
    }

    /// Hikvision counts its cameras from 1.
    func testNamesThatComeLate() {
        let guessed = [Camera(channel: 1, name: "Camera 1", aspect: 2), Camera(channel: 2, name: "Camera 2", aspect: 1)]
        let found = [Camera(channel: 1, name: "Drive"), Camera(channel: 2, name: "Garden")]
        XCTAssertEqual(named(guessed, by: found, from: 1), [Camera(channel: 1, name: "Drive", aspect: 2), Camera(channel: 2, name: "Garden", aspect: 1)])
        XCTAssertEqual(named(guessed, by: [], from: 1), guessed)
        XCTAssertEqual(named([Camera(channel: 1, name: "Mine")], by: found, from: 1), [Camera(channel: 1, name: "Mine")])
        XCTAssertEqual(merge(found, into: guessed, from: 1).map(\.name), ["Drive", "Garden"])
        XCTAssertTrue(areUnnamed(guessed, from: 1))
        XCTAssertFalse(areUnnamed([guessed[0], Camera(channel: 2, name: "Mine")], from: 1))
        XCTAssertFalse(areUnnamed([], from: 1))
    }

    func testArrangesCameras() {
        let all = [1, 2, 3, 1000, 1001]
        XCTAssertEqual(arranged(all, by: [], id: { $0 }), all)
        // One that's gone is skipped, and new ones come last
        XCTAssertEqual(arranged(all, by: [1001, 77, 2, 1], id: { $0 }), [1001, 2, 1, 3, 1000])
        var list = ["a", "b", "c", "d"]
        list.move(0, to: 2)
        XCTAssertEqual(list, ["b", "c", "a", "d"])
        list.move(3, to: 0)
        XCTAssertEqual(list, ["d", "b", "c", "a"])
        list.move(1, to: 1)
        XCTAssertEqual(list, ["d", "b", "c", "a"])
    }
}

final class DayAtAGlanceTests: XCTestCase {
    private func motion(_ hour: Double, _ kinds: Set<Motion.Kind>) -> Motion {
        let start = NVRTime.parse("2026-12-29T00:00:00")! + hour * 3600
        return Motion(span: Footage(start: start, end: start + 10), kinds: kinds)
    }

    func testADotForEachUntilThereAreTooMany() {
        let few = [motion(0, [.person]), motion(17.2, [.vehicle, .other]), motion(17.9, [.person, .crossing]), motion(23.99, [.other])]
        let hours = few.byHour(atMost: 7)
        XCTAssertEqual(hours.count, 24)
        XCTAssertEqual(hours[0], [.person])
        XCTAssertEqual(hours[17], [.crossing, .vehicle]) // what matters most is at the bottom
        XCTAssertEqual(hours[23], [.other])
        XCTAssertEqual(hours.joined().count, 4)

        let many = few + (0..<20).map { motion(8 + Double($0) * 0.01, [$0 < 10 ? .person : .other]) }
        let busy = many.byHour(atMost: 7) // one for every 3
        XCTAssertEqual(busy[8].count, 7)
        XCTAssertEqual(busy[8].filter { $0 == .person }.count, 4)
        XCTAssertEqual(busy[0], [.person])
        XCTAssertTrue([Motion]().byHour(atMost: 7).allSatisfy(\.isEmpty))
    }
}
