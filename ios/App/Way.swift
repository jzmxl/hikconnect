import Foundation
import Network

/// How to get to a recorder.
enum Way: Hashable, Sendable {
    case straight
    /// Through the Tailscale in the app, which has a proxy on this phone.
    case tailnet(port: UInt16, password: String)

    var proxies: [ProxyConfiguration] {
        guard case .tailnet(let port, let password) = self, let port = NWEndpoint.Port(rawValue: port) else { return [] }
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.applyCredential(username: "cameras", password: password)
        return [proxy]
    }
}

/// Finds the way. Widgets go straight there, as nobody looks for one in them.
enum Ways {
    /// Set once, before anything connects.
    nonisolated(unsafe) static var look: (@Sendable (_ host: String, _ port: Int) async -> Way)?
    nonisolated(unsafe) static var forget: (@Sendable (_ host: String) -> Void)?

    static func find(_ host: String, _ port: Int) async -> Way { await look?(host, port) ?? .straight }

    /// It didn't work, so next time another may be better.
    static func failed(_ host: String) { forget?(host) }
}

extension NWConnection {
    convenience init(to host: String, _ port: Int, by way: Way, timeout: Int = 0) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = timeout
        let parameters = NWParameters(tls: nil, tcp: tcp)
        if way != .straight {
            let context = NWParameters.PrivacyContext(description: "tailnet")
            context.proxyConfigurations = way.proxies
            parameters.setPrivacyContext(context)
        }
        self.init(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: parameters)
    }
}

/// Asks one web server for things, whichever way leads there at the time.
final class WebSession: @unchecked Sendable {
    private let host: String, port: Int, timeout: TimeInterval
    private weak var delegate: URLSessionDelegate?
    private let lock = NSLock()
    private var open: (way: Way, session: URLSession)?
    private var isClosed = false

    init(host: String, port: Int, timeout: TimeInterval) { (self.host, self.port, self.timeout) = (host, port, timeout) }

    /// It keeps the delegate until it's closed.
    func use(_ delegate: URLSessionDelegate) { self.delegate = delegate }

    func close() {
        lock.withLock {
            isClosed = true
            open?.session.invalidateAndCancel()
            open = nil
        }
    }

    private func session(by way: Way) -> URLSession? {
        lock.withLock {
            if isClosed { return nil }
            if let open, open.way == way { return open.session }
            open?.session.finishTasksAndInvalidate()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            configuration.proxyConfigurations = way.proxies
            let new = URLSession(configuration: configuration, delegate: delegate, delegateQueue: .main)
            open = (way, new)
            return new
        }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let session = session(by: await Ways.find(host, port)) else { throw CancellationError() }
        do {
            return try await session.data(for: request)
        } catch {
            if let error = error as? URLError, [.cannotConnectToHost, .timedOut, .networkConnectionLost, .notConnectedToInternet].contains(error.code) { Ways.failed(host) }
            throw error
        }
    }

    func data(from url: URL) async throws -> (Data, URLResponse) { try await data(for: URLRequest(url: url)) }
}
