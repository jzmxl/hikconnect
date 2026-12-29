#if os(Linux)
import Glibc
import XCTest
@testable import Core

/// Runs the engine over a real connection. Set RTSP_TEST to host:port.
final class LiveTests: XCTestCase {
    private struct Outcome {
        var format: VideoFormat?
        var frames: [Frame] = []
        var sounds: [Sound] = []
        var error: RTSPError?
        var took = 0.0
    }

    private func watch(_ path: String, password: String = "p@ss/w#rd:1", frames wanted: Int = 60, speed: Double = 1) throws -> Outcome {
        guard let target = ProcessInfo.processInfo.environment["RTSP_TEST"] else { throw XCTSkip("RTSP_TEST isn't set") }
        let parts = target.split(separator: ":")
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(parts[1])!.bigEndian
        address.sin_addr.s_addr = inet_addr(String(parts[0]))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(connected, 0)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        func send(_ data: Data) { _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) } }
        var client = RTSPClient(url: "rtsp://\(target)\(path)", user: "admin", password: password, wantsSound: true, speed: speed)
        var outcome = Outcome()
        send(client.start())
        var buffer = [UInt8](repeating: 0, count: 65536), began = Date.now
        while outcome.frames.count < wanted {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            do {
                for event in try client.receive(buffer[0..<n]) {
                    switch event {
                    case .send(let data): send(data)
                    case .found(let format): outcome.format = format
                    case .playing: send(client.keepAlive())
                    case .frame(let frame):
                        if outcome.frames.isEmpty { began = Date.now }
                        outcome.took = Date.now.timeIntervalSince(began)
                        outcome.frames.append(frame)
                    case .sound(let sound): outcome.sounds.append(sound)
                    }
                }
            } catch {
                outcome.error = error as? RTSPError
                break
            }
        }
        if let goodbye = client.stop() { send(goodbye) }
        return outcome
    }

    /// Only fakenvr has recordings. Its clock is two hours ahead of UTC.
    func testPlaysRecordings() throws {
        func path(hoursAgo: Double) -> String {
            let start = Date.now + 7200 - hoursAgo * 3600
            return "/Streaming/tracks/101/?starttime=\(NVRTime.short(start))&endtime=\(NVRTime.short(start + 4))"
        }
        let o = try watch(path(hoursAgo: 1), frames: 100)
        XCTAssertNil(o.error)
        XCTAssertGreaterThanOrEqual(o.frames.count, 100)
        XCTAssertEqual(o.frames.first?.isKeyframe, true)
        var pacer = Pacer()
        for frame in o.frames.prefix(100) { _ = pacer.due(frame.time, now: 0) }
        XCTAssertEqual(pacer.elapsed, 99 * 0.04, accuracy: 0.01)
        XCTAssertEqual(try watch(path(hoursAgo: 2.5)).error, .noSuchStream)
    }

    /// Whatever a recorder makes of being asked to go faster, it plays.
    /// All of it, and sooner than it took.
    func testCopiesRecordings() throws {
        let from = Date.now + 7200 - 86400
        let outcome = try watch("/Streaming/tracks/101/?starttime=\(NVRTime.short(from))&endtime=\(NVRTime.short(from + 20))", frames: 501, speed: .infinity)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.frames.count, 500, accuracy: 2)
        XCTAssertLessThan(outcome.took, 8)
    }

    func testPlaysFaster() throws {
        // How long 100 pictures take, and how far apart their timestamps are
        for (track, took, apart) in [(1, 1.0, 0.01), (2, 1.0, 0.04), (3, 0.0, 0.04), (4, 4.0, 0.04)] {
            let start = Date.now + 7200 - 3600
            let o = try watch("/Streaming/tracks/\(track)01/?starttime=\(NVRTime.short(start))&endtime=\(NVRTime.short(start + 60))", frames: 100, speed: 4)
            XCTAssertNil(o.error)
            guard o.frames.count >= 100 else { return XCTFail("\(track): only \(o.frames.count)") }
            XCTAssertEqual(o.took, took, accuracy: 0.5, "\(track)")
            XCTAssertEqual(Pacer.step(from: o.frames[50].time, to: o.frames[51].time), apart, accuracy: 0.001, "\(track)")
        }
    }

    func testPlaysH264AndH265() throws {
        for (path, codec) in [("/Streaming/Channels/101", Codec.h264), ("/Streaming/Channels/202", .h265)] {
            let o = try watch(path)
            XCTAssertNil(o.error)
            XCTAssertEqual(o.format?.codec, codec)
            XCTAssertGreaterThanOrEqual(o.frames.count, 60, path)
            XCTAssertEqual(o.frames.first?.isKeyframe, true)
            if let folder = ProcessInfo.processInfo.environment["DUMP"] {
                try annexB(o.frames).write(to: URL(fileURLWithPath: folder + (codec == .h264 ? "/out.h264" : "/out.h265")))
            }
        }
    }

    /// Every camera hears the same note.
    func testHearsEveryKindOfSound() throws {
        for (channel, kind) in [(101, Sound.Kind.samples), (201, .samples), (401, .aac)] {
            let o = try watch("/Streaming/Channels/\(channel)")
            XCTAssertNil(o.error)
            XCTAssertGreaterThan(o.sounds.count, 20, "\(channel)")
            XCTAssertTrue(o.sounds.allSatisfy { $0.kind == kind })
            if kind == .samples { checkNote(o.sounds) } else { try checkAAC(o.sounds) }
        }
        // One that won't send sound still sends pictures
        let o = try watch("/Streaming/Channels/301")
        XCTAssertNil(o.error)
        XCTAssertGreaterThanOrEqual(o.frames.count, 60)
        XCTAssertEqual(o.sounds, [])
    }

    func testReportsWhatWentWrong() throws {
        XCTAssertEqual(try watch("/Streaming/Channels/302").error, .noSuchStream)
        XCTAssertEqual(try watch("/Streaming/Channels/101", password: "wrong").error, .badLogin)
    }
}
#endif
