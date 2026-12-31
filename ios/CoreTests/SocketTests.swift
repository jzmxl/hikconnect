import Dispatch
import Foundation
import XCTest
@testable import Core

/// iOS lends every part of an app the same few threads. Finding a recorder mustn't wait for one.
final class SocketTests: XCTestCase {
    /// Every one of those threads is busy until this is let go of.
    private func busy() -> DispatchSemaphore {
        let over = DispatchSemaphore(value: 0)
        for _ in 0..<600 {
            DispatchQueue.global(qos: .userInitiated).async {
                over.wait()
                over.signal()
            }
        }
        return over
    }

    func testAPacketIsSentWhileEverythingIsBusy() throws {
        let queue = DispatchQueue(label: "test")
        let one = try XCTUnwrap(UDPSocket(queue: queue)), other = try XCTUnwrap(UDPSocket(queue: queue))
        let arrived = expectation(description: "arrived")
        arrived.assertForOverFulfill = false // one packet for each of the name's addresses
        let port = other.own.port
        let over = busy()
        defer { over.signal() }
        queue.sync {
            other.onPacket = { packet, _ in if packet == [1, 2, 3] { arrived.fulfill() } }
            one.send([1, 2, 3], to: NetAddress(host: "127.0.0.1", port: port))
        }
        wait(for: [arrived], timeout: 2)
        queue.sync { [one, other].forEach { $0.stop() } }
    }

    func testAConnectionIsAnsweredWhileEverythingIsBusy() {
        let queue = DispatchQueue(label: "test")
        let ended = expectation(description: "refused")
        let over = busy()
        defer { over.signal() }
        let socket = queue.sync {
            let socket = TCPSocket(host: "127.0.0.1", port: 1, queue: queue) // nobody's
            socket.onEnd = { wasOpen in if !wasOpen { ended.fulfill() } }
            return socket
        }
        wait(for: [ended], timeout: 2)
        queue.sync { socket.stop() }
    }
}
