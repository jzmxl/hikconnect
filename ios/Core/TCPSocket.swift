import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One TCP connection. Everything happens on the queue it's given.
final class TCPSocket: @unchecked Sendable {
    private let queue: DispatchQueue
    private var fd: Int32 = -1
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var isWaitingToWrite = false
    private var unsent: [UInt8] = []
    private var isOver = false
    var onOpen: () -> Void = {}
    var onData: (ArraySlice<UInt8>) -> Void = { _ in }
    /// Says whether it ever got through.
    var onEnd: (Bool) -> Void = { _ in }

    /// Turn off to leave whatever comes next with the other side for now.
    var isReading = true {
        didSet {
            guard isReading != oldValue, let reader else { return }
            if isReading { reader.resume() } else { reader.suspend() }
        }
    }

    init(host: String, port: Int, queue: DispatchQueue) {
        self.queue = queue
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = Self.connect(host, port)
            queue.async { [weak self] in
                guard let self = self, !self.isOver else {
                    if fd >= 0 { _ = Self.shut(fd) }
                    return
                }
                if fd < 0 { self.end(false) } else { self.opened(fd) }
            }
        }
    }

    deinit { hangUp() }

    /// Ends without calling `onEnd`.
    func stop() {
        guard !isOver else { return }
        isOver = true
        (onOpen, onData, onEnd) = ({}, { _ in }, { _ in })
        hangUp()
    }

    private func hangUp() {
        let fd = fd
        guard fd >= 0 else { return }
        self.fd = -1
        // Closed only once neither is looking at it any more.
        let both = DispatchGroup()
        both.enter()
        both.enter()
        reader?.setCancelHandler { both.leave() }
        writer?.setCancelHandler { both.leave() }
        if !isReading { reader?.resume() }
        if !isWaitingToWrite { writer?.resume() }
        reader?.cancel()
        writer?.cancel()
        (reader, writer) = (nil, nil)
        both.notify(queue: queue) { _ = Self.shut(fd) }
    }

    private func end(_ wasOpen: Bool) {
        guard !isOver else { return }
        let onEnd = onEnd
        stop()
        onEnd(wasOpen)
    }

    private func opened(_ fd: Int32) {
        self.fd = fd
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue), writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        reader.setEventHandler { [weak self] in self?.read() }
        writer.setEventHandler { [weak self] in self?.write() }
        (self.reader, self.writer) = (reader, writer)
        if isReading { reader.resume() }
        onOpen()
    }

    func send(_ data: [UInt8]) {
        guard fd >= 0 else { return }
        unsent += data
        if !isWaitingToWrite { write() }
    }

    private func write() {
        #if canImport(Darwin)
        let quietly: Int32 = 0 // see SO_NOSIGPIPE
        #else
        let quietly = Int32(MSG_NOSIGNAL)
        #endif
        while !unsent.isEmpty {
            let count = socketSend(fd, unsent, unsent.count, quietly)
            if count > 0 { unsent.removeFirst(count) } else if errno == EAGAIN { break } else if errno != EINTR { return end(true) }
        }
        guard isWaitingToWrite == unsent.isEmpty, let writer else { return }
        isWaitingToWrite.toggle()
        if isWaitingToWrite { writer.resume() } else { writer.suspend() }
    }

    private func read() {
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        let count = recv(fd, &buffer, buffer.count, 0)
        if count > 0 { onData(buffer[..<count]) } else if count == 0 || (errno != EAGAIN && errno != EINTR) { end(true) }
    }

    // MARK: Off the queue

    private static func shut(_ fd: Int32) -> Int32 { close(fd) }

    /// Tries each of a name's addresses. Mobile networks without the older kind
    /// translate them, so even plain numbers are looked up.
    private static func connect(_ host: String, _ port: Int) -> Int32 {
        var hints = addrinfo()
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0 else { return -1 }
        defer { freeaddrinfo(list) }
        for item in sequence(first: list, next: { $0?.pointee.ai_next }).prefix(4) {
            guard let item = item?.pointee else { continue }
            let fd = socket(item.ai_family, item.ai_socktype, item.ai_protocol)
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var yes: Int32 = 1
            setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &yes, 4)
            #if canImport(Darwin)
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
            #endif
            if socketConnect(fd, item.ai_addr, item.ai_addrlen) == 0 { return fd }
            if errno == EINPROGRESS {
                var waiting = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                var problem: Int32 = 0, size = socklen_t(4)
                if poll(&waiting, 1, 6000) == 1, getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &size) == 0, problem == 0 { return fd }
            }
            _ = shut(fd)
        }
        return -1
    }
}

// The class has functions with these names, which would hide the system's.
private func socketSend(_ fd: Int32, _ data: UnsafeRawPointer?, _ count: Int, _ flags: Int32) -> Int { send(fd, data, count, flags) }
private func socketConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ size: socklen_t) -> Int32 { connect(fd, address, size) }
