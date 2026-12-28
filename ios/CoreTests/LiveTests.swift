#if os(Linux)
import Glibc
import XCTest
@testable import Core

/// Runs the engine over a real connection. Set RTSP_TEST to host:port.
final class LiveTests: XCTestCase {
    private struct Outcome {
        var format: VideoFormat?
        var frames: [Frame] = []
        var error: RTSPError?
    }

    private func watch(_ path: String, password: String = "p@ss/w#rd:1", frames wanted: Int = 60) throws -> Outcome {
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
        var client = RTSPClient(url: "rtsp://\(target)\(path)", user: "admin", password: password)
        var outcome = Outcome()
        send(client.start())
        var buffer = [UInt8](repeating: 0, count: 65536)
        while outcome.frames.count < wanted {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            do {
                for event in try client.receive(buffer[0..<n]) {
                    switch event {
                    case .send(let data): send(data)
                    case .found(let format): outcome.format = format
                    case .playing: send(client.keepAlive())
                    case .frame(let frame): outcome.frames.append(frame)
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

    func testPlaysH264AndH265() throws {
        for (path, codec) in [("/Streaming/Channels/101", Codec.h264), ("/Streaming/Channels/202", .h265)] {
            let o = try watch(path)
            XCTAssertNil(o.error)
            XCTAssertEqual(o.format?.codec, codec)
            XCTAssertGreaterThanOrEqual(o.frames.count, 60, path)
            XCTAssertEqual(o.frames.first?.isKeyframe, true)
            if let folder = ProcessInfo.processInfo.environment["DUMP"] {
                var annexB = Data()
                for frame in o.frames {
                    if frame.isKeyframe { for set in frame.format.parameterSets { annexB += [0, 0, 0, 1] + set } }
                    var i = frame.data.startIndex
                    while i < frame.data.endIndex {
                        let size = frame.data[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) }
                        annexB += [0, 0, 0, 1] + frame.data[(i + 4)..<(i + 4 + size)]
                        i += 4 + size
                    }
                }
                try annexB.write(to: URL(fileURLWithPath: folder + (codec == .h264 ? "/out.h264" : "/out.h265")))
            }
        }
    }

    func testReportsWhatWentWrong() throws {
        XCTAssertEqual(try watch("/Streaming/Channels/302").error, .noSuchStream)
        XCTAssertEqual(try watch("/Streaming/Channels/101", password: "wrong").error, .badLogin)
    }
}
#endif
