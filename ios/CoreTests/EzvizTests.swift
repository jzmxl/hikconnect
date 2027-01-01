import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import Core

/// Set WEB_TEST to the host and port of a fakenvr.
final class EzvizTests: XCTestCase {
    private var server: URL { get throws {
        guard let place = ProcessInfo.processInfo.environment["WEB_TEST"] else { throw XCTSkip("WEB_TEST isn't set") }
        return URL(string: "http://\(place)")!
    } }

    private func ask(_ path: String) async throws -> [String: Int] {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "\(try server)/test/ezviz/\(path)")!)
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    private func account(_ who: String = "me", _ password: String = "p@ss/w#rd:1") throws -> EzvizAccount {
        EzvizAccount(EzvizLogin(user: "\(who)@example.com", password: password), server: try server)
    }

    private func problem(_ action: () async throws -> Void) async -> EzvizProblem? {
        do { try await action() } catch { return error as? EzvizProblem }
        return nil
    }

    // MARK: Without a server

    func testUndoesEncryption() { // FIPS 197, C.1
        var data = [UInt8](0...15).map { $0 * 17 }
        let plain = data
        data = [0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a, 1, 2, 3]
        AES128Inverse(key: [UInt8](0...15)).decrypt(&data, 0..<19)
        XCTAssertEqual(data, plain + [1, 2, 3])
    }

    func testUnpacks() {
        let text = #"[{"B":"2026-12-28T14:05:09","E":"2026-12-28T14:10:09"}]"#
        for packed in ["eAGLrlZyUrJSMjIwMtM1NNI1sggxNLEyMLUysFTSUXLFkDE0AMnUxgIARc8LvA==", "eAEBNwDI/1t7IkIiOiIyMDI2LTEyLTI4VDE0OjA1OjA5IiwiRSI6IjIwMjYtMTItMjhUMTQ6MTA6MDkifV1Fzwu8"] {
            XCTAssertEqual(inflate([UInt8](Data(base64Encoded: packed)!)).map { String(decoding: $0, as: UTF8.self) }, text)
        }
        XCTAssertNil(inflate([0x78, 0x9c, 1, 2, 3, 4, 5, 6, 7]))
    }

    func testKnowsItsServers() {
        XCTAssertEqual(EzvizAccount.host("https://apiius.ezvizlife.com:443/x"), "apiius.ezvizlife.com")
        for no in ["ezvizlife.com.example.com", "https://example.com/.ezvizlife.com", "notezvizlife.com", ""] { XCTAssertNil(EzvizAccount.host(no), no) }
        XCTAssertEqual(EzvizAccount.gateHost(for: "apiieu.ezvizlife.com"), "euauth.ezvizlife.com")
        XCTAssertEqual(EzvizAccount.gateHost(for: "api.ezvizru.com"), "rusauth.ezvizru.com")
    }

    func testReadsClocks() {
        let london = TimeZone(identifier: "Europe/London")!, summer = Date(timeIntervalSince1970: 1_782_000_000), winter = Date(timeIntervalSince1970: 1_798_000_000)
        XCTAssertEqual(EzvizCamera.offset("UTC+00:00", summer, here: london), 3600)
        XCTAssertEqual(EzvizCamera.offset("UTC+00:00", winter, here: london), 0)
        XCTAssertEqual(EzvizCamera.offset("GMT-05:30", summer, here: london), -19800)
        XCTAssertEqual(EzvizCamera.offset("Europe/London", summer, here: .gmt), 3600)
        XCTAssertNil(EzvizCamera.offset("", summer))
    }

    func testNumbersCameras() {
        func camera(_ serial: String, _ number: Int = 0) -> EzvizCamera {
            EzvizCamera(number: number, serial: serial, channel: 1, name: serial, host: "", port: 1, business: "", isLocked: false, sleeps: false)
        }
        let new = EzvizCamera.numbered(["c", "a", "d"].map { camera($0) }, after: [camera("a", 4), camera("b", 7)])
        XCTAssertEqual(new.map(\.number), [8, 4, 9])
    }

    func testReadsFields() {
        var fields = Fields()
        fields.add(1, 5404)
        fields.add(7, "ysproto://ä")
        let (numbers, texts) = Fields.read(fields.bytes[...])
        XCTAssertEqual(numbers, [1: 5404])
        XCTAssertEqual(texts, [7: "ysproto://ä"])
        for end in 0..<fields.bytes.count { _ = Fields.read(fields.bytes[..<end]) }
    }

    func testSurvivesNonsense() {
        var random = SystemRandomNumberGenerator()
        // Things that belong in one, to put together wrongly.
        let sps: [UInt8] = [0x67, 0x4d, 0x40, 0x1e, 0x95, 0xa0, 0x50, 0x7c, 0x84, 0, 0, 3, 0, 4, 0, 0, 3, 0, 0xca, 0x3c]
        let pack: [UInt8] = [0, 0, 1, 0xba, 0x44, 0, 4, 0, 4, 1, 0, 0, 3, 0xf8]
        let parts: [[UInt8]] = [
            [0, 0, 1], [0, 0, 0, 1], sps, [0x68, 0xee, 0x3c, 0x80], [0x65, 0x88], [0x41, 0x9a], [0x42, 1, 1, 1, 0x60, 0, 0], [0x40, 1], [0x26, 1], pack,
            [0, 0, 1, 0xe0, 0, 0, 0x80, 0x80, 5, 0x21, 0, 1, 0, 1], [0, 0, 1, 0xe0, 0, 30, 0x80, 0x80, 5, 0x21, 0, 1, 0, 9], [0, 0, 1, 0xe0, 0, 3, 0x80, 0x80, 0xff],
            [0, 0, 1, 0xc0, 0, 20, 0x80, 0, 0, 0xff, 0xf1, 0x60, 0x40, 1, 0x1f, 0xfc], [0, 0, 1, 0xbc, 0, 10, 0xe0, 0xff, 0, 0, 0, 40, 0x1b, 0xe0], [0, 0, 1, 0xbd, 0, 2, 0x80],
            [0x5c, 0x85], [0x5c, 0x45], [0x62, 1, 0x93], [0x62, 1, 0x53], [0x60, 1, 0, 9], [0x78, 0, 4], [0x24], [],
        ]
        for i in 0..<6000 {
            var media = EzvizMedia(code: Bool.random() ? "ABCDEF" : nil, isSaidLocked: Bool.random())
            for j in 0..<6 {
                let noise = (0..<Int.random(in: 0...8)).flatMap { _ in
                    Bool.random() ? parts.randomElement()! : (0..<Int.random(in: 0...20)).map { _ in UInt8.random(in: 0...(Bool.random() ? 1 : 255), using: &random) }
                }
                // The other way is packets, each with a header.
                let start = i % 3 == 0 ? (j == 0 ? pack : []) : [i % 3 == 1 ? 0x90 : 0x80, UInt8.random(in: 95...97) | (Bool.random() ? 0x80 : 0), 0, UInt8(j), 0, 0, 0, UInt8(j / 2), 0, 0, 0, 7]
                let notes: [UInt8] = i % 3 != 1 ? [] : [0x40, 0, 0, UInt8.random(in: 0...3), 0x45, 2, 0x0f, 95, 0x43, 10, 0, 0]
                _ = try? media.add((start + notes + noise)[...])
            }
            _ = try? media.finish()
        }
    }

    // MARK: Signing in

    func testSignsIn() async throws {
        for who in ["me", "abroad", "old"] {
            let account = try account(who)
            try await account.signIn()
            let login = await account.login
            XCTAssertNotNil(login.session, who)
            XCTAssertEqual(EzvizLogin(secret: login.secret), login)
        }
    }

    func testAsksForWhatItNeeds() async throws {
        let new = try account("new")
        var said = await problem { try await new.signIn() }
        XCTAssertEqual(said, .needsCode)
        try await new.sendCode(byEmail: true)
        said = await problem { try await new.signIn(code: "9999") }
        XCTAssertEqual(said, .wrongCode)
        try await new.signIn(code: "1234")

        let robot = try account("robot")
        said = await problem { try await robot.signIn() }
        guard case .needsLetters(let picture)? = said else { return XCTFail("\(String(describing: said))") }
        XCTAssertEqual(picture.prefix(4), Data([0x89, 0x50, 0x4e, 0x47]))
        try await robot.signIn(letters: "aB3d")
    }

    func testTriesAWrongPasswordOnce() async throws {
        let before = try await ask("stats")["wrong"]!
        let account = try account("me", "nope")
        for _ in 0..<3 {
            let said = await problem { _ = try await account.cameras() }
            XCTAssertEqual(said, .wrongLogin)
        }
        let after = try await ask("stats")["wrong"]!
        XCTAssertEqual(after, before + 1)
    }

    func testFindsCameras() async throws {
        let account = try account(), cameras = try await account.cameras()
        XCTAssertEqual(cameras.map(\.name), ["Hall", "Garage", "Shed", "Loft", "Doorbell"])
        XCTAssertEqual(cameras.map(\.isLocked), [false, true, true, false, false])
        XCTAssertEqual(cameras.map(\.sleeps), [false, false, false, false, true])
        let known = try await account.code(of: cameras[1].serial), secret = try await account.code(of: cameras[2].serial)
        XCTAssertEqual(known, "ABCDEF")
        XCTAssertNil(secret)
    }

    // MARK: Watching

    private final class Watcher: @unchecked Sendable {
        let queue = DispatchQueue(label: "watcher")
        var frames: [Frame] = [], sounds: [Sound] = [], failure: StreamFailure?, isFinished = false, feed: AnyObject?
        func read<T>(_ value: (Watcher) -> T) -> T { queue.sync { value(self) } }
    }

    private func hub(_ codes: [String: String] = ["E00000002": "ABCDEF", "E00000003": "QWERTY"]) async throws -> EzvizHub {
        let account = try account()
        return EzvizHub(account: account, cameras: EzvizCamera.numbered(try await account.cameras(), after: []), codes: codes)
    }

    private func watch(_ hub: EzvizHub, _ number: Int, _ quality: Quality = .full) -> Watcher {
        let watcher = Watcher()
        let feed = hub.feed(channel: number, quality: quality, withSound: true, queue: watcher.queue, onEvent: { [unowned watcher] event in
            switch event {
            case .playing: break
            case .frame(let frame): watcher.frames.append(frame)
            case .sound(let sound): watcher.sounds.append(sound)
            }
        }, onEnd: { [unowned watcher] in watcher.failure = $0 })
        watcher.feed = feed
        watcher.queue.async { feed.start() }
        return watcher
    }

    private func wait(_ seconds: Double = 12, until isDone: () -> Bool) async {
        let end = Date.now + seconds
        while !isDone(), Date.now < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// Every part of every picture in a file, to compare with what arrives.
    private func parts(of name: String) throws -> Set<Data> {
        let data = [UInt8](try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../fakenvr/media/\(name)")))
        var parts: Set<Data> = [], start: Int?
        for i in 0..<(data.count - 2) where data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            if let start { parts.insert(trimmed(data[start..<i])) }
            start = i + 3
        }
        parts.insert(trimmed(data[start!...]))
        return parts
    }

    private func trimmed(_ part: ArraySlice<UInt8>) -> Data {
        var part = part
        while part.last == 0 { part.removeLast() }
        return Data(part)
    }

    private func check(_ frames: [Frame], are name: String, _ what: String) throws {
        let known = try parts(of: name)
        for (i, frame) in frames.enumerated() {
            var at = 0
            while at < frame.data.count {
                let size = frame.data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
                guard known.contains(trimmed([UInt8](frame.data[(at + 4)..<(at + 4 + size)])[...])) else { return XCTFail("\(what): picture \(i) of \(frames.count) isn't right") }
                at += 4 + size
            }
        }
        for (a, b) in zip(frames, frames.dropFirst()) where b.time &- a.time != 3600 { return XCTFail("\(what): \(b.time &- a.time) between pictures") }
    }

    func testPlaysEveryCamera() async throws {
        let hub = try await hub()
        let names = [(0, Quality.full, "wide.h264"), (0, .small, "small.h264"), (1, .full, "small.h265"), (1, .small, "small.h265"),
                     (2, .full, "wide.h264"), (2, .small, "small.h264"), (4, .full, "tall.h264")]
        let watchers = names.map { watch(hub, $0.0, $0.1) }
        await wait(20) { watchers.allSatisfy { $0.read { $0.frames.count >= 130 && $0.sounds.count >= 40 || $0.failure != nil } } }
        for (watcher, (number, quality, name)) in zip(watchers, names) {
            let what = "camera \(number) \(quality)"
            let (frames, sounds, failure) = watcher.read { ($0.frames, $0.sounds, $0.failure) }
            XCTAssertNil(failure, what)
            XCTAssertGreaterThanOrEqual(frames.count, 130, "\(what)\n\(hub.trace)")
            XCTAssertEqual(frames.first?.isKeyframe, true, what)
            try check(frames, are: name, what)
            XCTAssertGreaterThanOrEqual(sounds.count, 40, what)
            XCTAssertTrue(sounds.allSatisfy { $0.kind == .aac && $0.rate == 16000 && $0.channels == 1 }, what)
            // All but the first in the file begin alike.
            XCTAssertLessThan(sounds.filter { $0.data.first! & 0xfe != 0 }.count, sounds.count / 8, what)
            watcher.queue.sync { (watcher.feed as? VideoFeed)?.stop() }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let live = try await ask("stats")["live"]
        XCTAssertEqual(live, 0)
        // Its new relay is remembered.
        XCTAssertNotEqual(hub.camera(0)?.port, 1)
        for secret in ["E0000", "p@ss", "pass", "example", "ABCDEF"] { XCTAssertFalse(hub.trace.contains(secret), "\(secret) in \(hub.trace)") }
    }

    func testStaysConnected() async throws {
        let hub = try await hub(), watcher = watch(hub, 0)
        await wait(14) { watcher.read { $0.failure != nil || $0.frames.count > 300 } }
        XCTAssertNil(watcher.read(\.failure))
        XCTAssertGreaterThan(watcher.read(\.frames.count), 300)
        watcher.queue.sync { (watcher.feed as? VideoFeed)?.stop() }
    }

    /// It asks again if a relay doesn't answer.
    func testMakesDoWithoutAnAnswer() async throws {
        let hub = try await hub()
        _ = try await ask("ignore")
        let watcher = watch(hub, 1)
        await wait { watcher.read { $0.frames.count > 5 || $0.failure != nil } }
        XCTAssertNil(watcher.read(\.failure), hub.trace)
        XCTAssertGreaterThan(watcher.read(\.frames.count), 5, hub.trace)
        XCTAssert(hub.trace.contains("said nothing"), hub.trace)
        watcher.queue.sync { (watcher.feed as? VideoFeed)?.stop() }
    }

    func testReportsWhatWentWrong() async throws {
        for (number, codes, failure) in [(3, [:], StreamFailure.cameraOffline), (1, [:], .needsCode), (2, [:], .needsCode), (2, ["E00000003": "WRONG!"], .wrongCode), (9, [:], .noSuchStream)] {
            let hub = try await hub(codes), watcher = watch(hub, number)
            await wait { watcher.read { $0.failure != nil } }
            XCTAssertEqual(watcher.read(\.failure), failure, "camera \(number)\n\(hub.trace)")
        }
    }

    /// Sessions end. Streams that notice together renew it once.
    func testRenewsItsSession() async throws {
        let hub = try await hub()
        for all in ["", "?all=1"] {
            let before = try await ask("stats")
            _ = try await ask("expire\(all)")
            let watchers = [0, 1, 2].map { watch(hub, $0) }
            await wait { watchers.allSatisfy { $0.read { $0.frames.count > 5 || $0.failure != nil } } }
            for watcher in watchers {
                XCTAssertNil(watcher.read(\.failure), hub.trace)
                watcher.queue.sync { (watcher.feed as? VideoFeed)?.stop() }
            }
            let after = try await ask("stats")
            XCTAssertEqual(after["renewed"]! - before["renewed"]!, all.isEmpty ? 1 : 0)
            XCTAssertEqual(after["logins"]! - before["logins"]!, all.isEmpty ? 0 : 1)
        }
    }

    // MARK: Recordings

    func testPlaysRecordings() async throws {
        let hub = try await hub(), footage = EzvizFootage(hub: hub, zone: "UTC+02:00")
        let clock = await footage.clockOffset()
        XCTAssertEqual(clock, 7200)
        let now = Date.now + 7200, yesterday = NVRTime.startOfDay(now) - 86400
        let whole = await footage.footage(channel: 0, day: yesterday)
        // More than fits in one answer, joined up.
        XCTAssertEqual(whole?.first?.start.timeIntervalSince(yesterday) ?? -1, 0, accuracy: 301)
        XCTAssertGreaterThan(whole?.length ?? 0, 20 * 3600)
        // A relay only hangs up if there's nothing from then.
        let nothing = Watcher(), then = now - 100 * 3600
        let feed = footage.replay(channel: 0, span: Footage(start: then, end: then + 60), quality: .full, speed: 1, queue: nothing.queue, onEvent: { _ in },
                                  onEnd: { [unowned nothing] in nothing.failure = $0 })
        nothing.queue.async { feed.start() }
        await wait { nothing.read { $0.failure != nil } }
        XCTAssertEqual(nothing.read(\.failure), .noSuchStream)
        for number in [0, 2] {
            let watcher = Watcher(), start = now - 3600
            let feed = footage.replay(channel: number, span: Footage(start: start, end: start + 6), quality: .full, speed: 1, queue: watcher.queue, onEvent: { [unowned watcher] event in
                switch event {
                case .playing: break
                case .frame(let frame): watcher.frames.append(frame)
                case .finished: watcher.isFinished = true
                }
            }, onEnd: { [unowned watcher] in watcher.failure = $0 })
            watcher.feed = feed
            watcher.queue.async { feed.start() }
            await wait(4) { watcher.read { $0.frames.count > 20 } }
            // It waits when told to.
            watcher.queue.sync { feed.isReading = false }
            let count = watcher.read(\.frames.count)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(watcher.read(\.frames.count), count)
            watcher.queue.sync { feed.isReading = true }
            await wait { watcher.read { $0.isFinished || $0.failure != nil } }
            XCTAssertTrue(watcher.read(\.isFinished), "camera \(number)\n\(hub.trace)")
            XCTAssertEqual(watcher.read(\.frames.count), 150)
            try check(watcher.read(\.frames), are: "recorded.h264", "camera \(number)")
        }
    }
}
