import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Does something that may have to wait, on a thread of its own. The system's shared
/// ones are few: when they're all taken nothing gets looked up, and a few names that
/// never answer are enough to take them all.
func aside(_ work: @escaping @Sendable () -> Void) {
    let thread = Thread(block: work)
    thread.qualityOfService = .userInitiated
    thread.start()
}

/// One UDP socket that talks to many addresses. Apple's own networking gives a
/// socket to each, but routers only let a recorder reach us through one that
/// has already spoken to Reolink's servers.
///
/// Everything happens on the queue it's given.
final class UDPSocket: @unchecked Sendable {
    private let queue: DispatchQueue
    private let fd: Int32
    /// Nearly always. Without it only the older addresses work.
    private let isIPv6: Bool
    private var source: DispatchSourceRead?
    private var known: [String: [in6_addr]] = [:]
    private var waiting: [String: [(packet: [UInt8], port: UInt16)]] = [:]
    var onPacket: ([UInt8], NetAddress) -> Void = { _, _ in }

    init?(queue: DispatchQueue) {
        self.queue = queue
        #if canImport(Darwin)
        let kind = SOCK_DGRAM
        #else
        let kind = Int32(SOCK_DGRAM.rawValue)
        #endif
        let modern = socket(AF_INET6, kind, 0)
        isIPv6 = modern >= 0
        fd = isIPv6 ? modern : socket(AF_INET, kind, 0)
        guard fd >= 0 else { return nil }
        var no: Int32 = 0, room: Int32 = 2 << 20
        if isIPv6 { setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &no, 4) } // speaks the older kind too
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, 4)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let bound = Self.withAddress(in6_addr(), 0, isIPv6) { bind(fd, $0, $1) }
        guard bound == 0 else {
            _ = Self.shut(fd)
            return nil
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { [fd] in _ = Self.shut(fd) }
        source.resume()
        self.source = source
    }

    deinit { source?.cancel() }

    private static func shut(_ fd: Int32) -> Int32 { close(fd) }

    func stop() {
        source?.cancel()
        source = nil
    }

    /// This phone's address on its network, and this socket's port.
    var own: NetAddress {
        var address = sockaddr_in6(), size = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        // The port is in the same place in both kinds.
        return NetAddress(host: Self.localHost() ?? "0.0.0.0", port: UInt16(bigEndian: address.sin6_port))
    }

    private static func localHost() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, host: String)] = []
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let item = item?.pointee, let address = item.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  item.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            found.append((String(cString: item.ifa_name), String(cString: host)))
        }
        // Wi-Fi first: a VPN's address is no use to a recorder in the same house.
        return (found.first { $0.name.hasPrefix("en") } ?? found.first { !$0.name.hasPrefix("utun") } ?? found.first)?.host
    }

    // MARK: Sending

    func send(_ packet: [UInt8], to address: NetAddress) {
        if let hosts = known[address.host] {
            for host in hosts { send(packet, host, address.port) }
            return
        }
        waiting[address.host, default: []].append((packet, address.port))
        guard waiting[address.host]?.count == 1 else { return }
        let host = address.host
        aside {
            let found = Self.lookUp(host)
            self.queue.async { [weak self] in
                guard let self else { return }
                // An empty answer isn't remembered, so it's looked up again.
                if !found.isEmpty { self.known[host] = found }
                for (packet, port) in self.waiting.removeValue(forKey: host) ?? [] {
                    for host in found { self.send(packet, host, port) }
                }
            }
        }
    }

    private func send(_ packet: [UInt8], _ host: in6_addr, _ port: UInt16) {
        guard source != nil else { return }
        _ = Self.withAddress(host, port, isIPv6) { sendto(fd, packet, packet.count, 0, $0, $1) }
    }

    private static func withAddress<R>(_ host: in6_addr, _ port: UInt16, _ isIPv6: Bool, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        func pass<T>(_ address: T) -> R {
            withUnsafePointer(to: address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<T>.size)) } }
        }
        if isIPv6 {
            var address = sockaddr_in6()
            (address.sin6_family, address.sin6_port, address.sin6_addr) = (sa_family_t(AF_INET6), port.bigEndian, host)
            return pass(address)
        }
        var address = sockaddr_in()
        (address.sin_family, address.sin_port) = (sa_family_t(AF_INET), port.bigEndian)
        withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: bytes(of: host).suffix(4)) }
        return pass(address)
    }

    /// Mobile networks without the older kind of address translate it, and only
    /// the system knows how. So even plain numbers are looked up, and if it
    /// gives both kinds, both are tried.
    private static func lookUp(_ host: String) -> [in6_addr] {
        var hints = addrinfo()
        hints.ai_flags = AI_ADDRCONFIG
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_DGRAM
        #else
        hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        var found: [in6_addr] = []
        var numeric = in_addr()
        if inet_pton(AF_INET, host, &numeric) == 1 { found.append(mapped(numeric)) }
        if getaddrinfo(host, nil, &hints, &list) == 0 {
            for item in sequence(first: list, next: { $0?.pointee.ai_next }) {
                guard let address = item?.pointee.ai_addr else { continue }
                switch Int32(address.pointee.sa_family) {
                case AF_INET: found.append(mapped(address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }))
                case AF_INET6: found.append(address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr })
                default: break
                }
            }
            freeaddrinfo(list)
        }
        var seen: Set<[UInt8]> = []
        return found.filter { seen.insert(bytes(of: $0)).inserted }.prefix(4).map { $0 }
    }

    private static func bytes(of address: in6_addr) -> [UInt8] { withUnsafeBytes(of: address) { Array($0) } }

    /// ::ffff:1.2.3.4
    private static func mapped(_ address: in_addr) -> in6_addr {
        var result = in6_addr()
        withUnsafeMutableBytes(of: &result) { to in
            (to[10], to[11]) = (255, 255)
            withUnsafeBytes(of: address) { from in for i in 0..<4 { to[12 + i] = from[i] } }
        }
        return result
    }

    // MARK: Receiving

    private func read() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var address = sockaddr_in6()
        // A limit, so that timers get a turn.
        for _ in 0..<256 {
            var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let count = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, 2048, 0, $0, &size) }
            }
            guard count > 0 || (count < 0 && errno == ECONNREFUSED) else { return }
            guard count > 0 else { continue }
            if !isIPv6 { address.sin6_addr = withUnsafeBytes(of: &address) { Self.mapped($0.load(as: sockaddr_in.self).sin_addr) } }
            let b = Self.bytes(of: address.sin6_addr)
            let host: String
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 255, b[11] == 255 {
                host = b[12...].map(String.init).joined(separator: ".")
            } else {
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                inet_ntop(AF_INET6, &address.sin6_addr, &text, socklen_t(text.count))
                host = String(cString: text)
            }
            // Answering doesn't need a lookup.
            if known[host] == nil { known[host] = [address.sin6_addr] }
            onPacket(Array(buffer[..<count]), NetAddress(host: host, port: UInt16(bigEndian: address.sin6_port)))
            if source == nil { return }
        }
    }
}
