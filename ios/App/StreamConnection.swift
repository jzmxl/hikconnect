import Foundation
import Network

struct NVRLogin: Equatable {
    var address: NVRAddress
    var user: String
    var password: String
}

/// Runs an RTSPClient over the network. Everything happens on `queue`, which is
/// what makes it safe to share.
final class StreamConnection: VideoFeed, ReplayFeed, @unchecked Sendable {
    private let queue: DispatchQueue
    private let address: NVRAddress
    /// None until there's a way to the recorder.
    private var connection: NWConnection?
    private let onEvent: (RTSPClient.Event) -> Void
    private var onEnd: ((StreamFailure) -> Void)?
    private var client: RTSPClient
    private var waitingFor = StreamFailure.unreachable
    private var isReceiving = false

    /// The NVR may send faster than real time.
    let stock = 50...100

    /// Turn off to leave whatever comes next with the NVR for now.
    var isReading = true {
        didSet { if isReading, !oldValue, connection?.state == .ready { receive() } }
    }

    init(login: NVRLogin, url: String, withSound: Bool = false, speed: Double = 1, queue: DispatchQueue,
         onEvent: @escaping (RTSPClient.Event) -> Void, onEnd: @escaping (StreamFailure) -> Void) {
        self.queue = queue
        self.onEvent = onEvent
        self.onEnd = onEnd
        client = RTSPClient(url: url, user: login.user, password: login.password, wantsSound: withSound, speed: speed)
        address = login.address
    }

    func start() {
        Task { [weak self, address, queue] in
            let way = await Ways.find(address.host, address.rtspPort)
            queue.async { self?.connect(by: way) }
        }
    }

    private func connect(by way: Way) {
        guard onEnd != nil else { return } // stopped meanwhile
        let connection = NWConnection(to: address.host, address.rtspPort, by: way)
        self.connection = connection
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
        if let connection, connection.state == .ready, let goodbye = client.stop() {
            connection.send(content: goodbye, completion: .contentProcessed { [connection] _ in connection.cancel() })
        } else {
            connection?.cancel()
        }
    }

    private func end(_ failure: StreamFailure) {
        guard let onEnd else { return }
        self.onEnd = nil
        connection?.cancel()
        onEnd(failure)
    }

    private func giveUpConnecting(final: Bool) {
        guard onEnd != nil, connection?.state != .ready, final || waitingFor != .localNetworkDenied else { return }
        Ways.failed(address.host)
        end(waitingFor)
    }

    private func changed(to state: NWConnection.State) {
        switch state {
        case .ready:
            send(client.start())
            receive()
            scheduleKeepAlive()
        case .waiting(let error):
            if connection?.currentPath?.unsatisfiedReason == .localNetworkDenied {
                waitingFor = .localNetworkDenied
            } else if case .posix(.ECONNREFUSED) = error {
                Ways.failed(address.host)
                end(.unreachable)
            }
        case .failed:
            end(.lost)
        default:
            break
        }
    }

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.end(.lost) }
        })
    }

    private func receive() {
        guard isReading, !isReceiving, onEnd != nil else { return }
        isReceiving = true
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, error in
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

/// A Hikvision recorder. Each stream is a connection of its own.
final class HikvisionSource: VideoSource {
    /// Finding the way there may take most of it.
    let patience = 20.0
    private let login: NVRLogin
    private let web: NVRWeb

    init(login: NVRLogin, web: NVRWeb) { (self.login, self.web) = (login, web) }

    func feed(channel: Int, quality: Quality, withSound: Bool, queue: DispatchQueue,
              onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> VideoFeed {
        StreamConnection(login: login, url: login.address.rtspURL(channel: channel, quality), withSound: withSound, queue: queue, onEvent: { event in
            switch event {
            case .playing: onEvent(.playing)
            case .frame(let frame): onEvent(.frame(frame))
            case .sound(let sound): onEvent(.sound(sound))
            case .found, .send: break
            }
        }, onEnd: onEnd)
    }

    @MainActor func requestKeyframe(channel: Int, quality: Quality) async {
        await web.requestKeyframe(channel: channel, quality: quality)
    }

    func close() {}
}
