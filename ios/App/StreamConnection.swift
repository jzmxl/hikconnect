import Foundation
import Network

enum StreamFailure: Error, Equatable {
    case badLogin, noSuchStream, unsupported, unreachable, localNetworkDenied, refused, lost

    init(_ error: Error) {
        switch error as? RTSPError {
        case .badLogin: self = .badLogin
        case .noSuchStream: self = .noSuchStream
        case .noVideo: self = .unsupported
        case .refused: self = .refused
        default: self = .lost
        }
    }

    var message: String {
        switch self {
        case .badLogin: "The NVR didn’t accept that username and password."
        case .noSuchStream: "The NVR has no camera on that channel."
        case .unsupported: "The camera’s video format isn’t supported. Set it to H.264 or H.265."
        case .unreachable: "Can’t reach the NVR. Check the address. Away from home, check that your VPN is on."
        case .localNetworkDenied: "This app isn’t allowed on your network. Turn on Local Network for Cameras in Settings, Privacy & Security."
        case .refused: "The NVR refused to send video. It may have too many viewers."
        case .lost: "The connection to the NVR was lost."
        }
    }
}

struct NVRLogin: Equatable {
    var address: NVRAddress
    var user: String
    var password: String
}

/// Runs an RTSPClient over the network. Everything happens on `queue`, which is
/// what makes it safe to share.
final class StreamConnection: @unchecked Sendable {
    private let queue: DispatchQueue
    private let connection: NWConnection
    private let onEvent: (RTSPClient.Event) -> Void
    private var onEnd: ((StreamFailure) -> Void)?
    private var client: RTSPClient
    private var waitingFor = StreamFailure.unreachable
    private var isReceiving = false

    /// Turn off to leave whatever comes next with the NVR for now.
    var isReading = true {
        didSet { if isReading, !oldValue, connection.state == .ready { receive() } }
    }

    init(login: NVRLogin, url: String, queue: DispatchQueue,
         onEvent: @escaping (RTSPClient.Event) -> Void, onEnd: @escaping (StreamFailure) -> Void) {
        self.queue = queue
        self.onEvent = onEvent
        self.onEnd = onEnd
        client = RTSPClient(url: url, user: login.user, password: login.password)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: NWEndpoint.Host(login.address.host),
                                  port: NWEndpoint.Port(rawValue: UInt16(login.address.rtspPort))!,
                                  using: NWParameters(tls: nil, tcp: tcp))
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] in self?.changed(to: $0) }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in self?.giveUpConnecting(final: false) }
        // Longer when iOS may be asking the user to allow local network access.
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in self?.giveUpConnecting(final: true) }
    }

    /// Ends without calling `onEnd`.
    func stop() {
        guard onEnd != nil else { return }
        onEnd = nil
        if connection.state == .ready, let goodbye = client.stop() {
            connection.send(content: goodbye, completion: .contentProcessed { [connection] _ in connection.cancel() })
        } else {
            connection.cancel()
        }
    }

    private func end(_ failure: StreamFailure) {
        guard let onEnd else { return }
        self.onEnd = nil
        connection.cancel()
        onEnd(failure)
    }

    private func giveUpConnecting(final: Bool) {
        guard connection.state != .ready, final || waitingFor != .localNetworkDenied else { return }
        end(waitingFor)
    }

    private func changed(to state: NWConnection.State) {
        switch state {
        case .ready:
            send(client.start())
            receive()
            scheduleKeepAlive()
        case .waiting(let error):
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                waitingFor = .localNetworkDenied
            } else if case .posix(.ECONNREFUSED) = error {
                end(.unreachable)
            }
        case .failed:
            end(.lost)
        default:
            break
        }
    }

    private func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.end(.lost) }
        })
    }

    private func receive() {
        guard isReading, !isReceiving, onEnd != nil else { return }
        isReceiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, error in
            guard let self, self.onEnd != nil else { return }
            self.isReceiving = false
            if let data {
                do {
                    for event in try self.client.receive(data) {
                        if case .send(let reply) = event { self.send(reply) } else { self.onEvent(event) }
                        if self.onEnd == nil { return } // stopped while handling the event
                    }
                } catch {
                    return self.end(StreamFailure(error))
                }
            }
            if done || error != nil { self.end(.lost) } else { self.receive() }
        }
    }

    private func scheduleKeepAlive() {
        queue.asyncAfter(deadline: .now() + client.keepAliveInterval) { [weak self] in
            guard let self, self.onEnd != nil else { return }
            self.send(self.client.keepAlive())
            self.scheduleKeepAlive()
        }
    }
}
