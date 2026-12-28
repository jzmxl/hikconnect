import Dispatch
import Foundation

struct ReolinkLogin: Equatable {
    var uid: String
    var user: String
    var password: String

    /// UIDs are letters and numbers, but get pasted with spaces and such.
    static func uid(from text: String) -> String? {
        let uid = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        return (12...32).contains(uid.count) && uid.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? uid : nil
    }
}

/// A Reolink recorder. One connection carries all its cameras. It's made when
/// something is first watched and dropped soon after nothing is.
///
/// Everything happens on `queue`, which is what makes it safe to share.
final class ReolinkHub: VideoSource, @unchecked Sendable {
    let patience = 25.0

    private let login: ReolinkLogin
    private let servers: [[NetAddress]]
    private let queue = DispatchQueue(label: "reolink", qos: .userInteractive)
    private var link: Link?
    private var feeds: [ObjectIdentifier: Feed] = [:]
    private var listeners: [CheckedContinuation<[Camera], Error>] = []
    private var cameras: [Camera]?
    private var failures = 0 // since it last worked
    /// Why the recorder won't have us. Asking again with a wrong password would
    /// get the phone locked out.
    private var turnedAway: StreamFailure?
    private var lastTrace: [String] = []

    /// `servers` is for tests.
    init(login: ReolinkLogin, servers: [[NetAddress]]? = nil) {
        self.login = login
        self.servers = servers ?? ReolinkRoute.servers
    }

    /// Connects, logs in and lists the cameras. If a recorder is reached but
    /// won't talk, this goes on to try the other ways of asking.
    func findCameras() async throws -> [Camera] {
        for _ in 0..<2 {
            do { return try await askForCameras() } catch StreamFailure.noLogin, StreamFailure.lost {}
        }
        return try await askForCameras()
    }

    private func askForCameras() async throws -> [Camera] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let cameras = self.cameras, self.link != nil { return continuation.resume(returning: cameras) }
                self.listeners.append(continuation)
                self.connect()
            }
        }
    }

    func feed(channel: Int, quality: Quality, queue: DispatchQueue,
              onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> VideoFeed {
        Feed(hub: self, channel: channel, quality: quality, queue: queue, onEvent: onEvent, onEnd: onEnd)
    }

    /// Reolink recorders begin with a whole picture anyway.
    func requestKeyframe(channel _: Int, quality _: Quality) async {}

    /// Hangs up now. It connects again when something is next watched.
    func close() { queue.async { self.hangUp() } }

    /// What happened while connecting, for working out what went wrong.
    var trace: String {
        queue.sync { (link?.trace ?? lastTrace).joined(separator: "\n") }
    }

    // MARK: On the queue

    private func connect() {
        guard link == nil else { return }
        if let turnedAway { return end(turnedAway) }
        // Whatever stopped the last attempt might not stop a different one.
        let isPlainer = failures % 3 == 2
        let manner = isPlainer ? ReolinkSession.Manner(channel: 0, encryption: 0xdc02) : ReolinkSession.Manner()
        guard let link = Link(login: login, servers: servers, relayOnly: failures % 3 == 1, manner: manner, queue: queue) else { return end(.lost) }
        self.link = link
        link.onEvent = { [weak self, weak link] event in
            guard let self, let link, self.link === link else { return }
            self.receive(event)
        }
        link.onEnd = { [weak self, weak link] failure in
            guard let self, let link, self.link === link else { return }
            self.end(failure)
        }
        link.start()
    }

    private func hangUp() {
        lastTrace = link?.trace ?? lastTrace
        link?.stop()
        link = nil
        cameras = nil
        for feed in feeds.values { feed.id = nil }
    }

    private func end(_ failure: StreamFailure) {
        hangUp()
        failures += 1
        if [.badLogin, .accountLogin].contains(failure) { turnedAway = failure }
        let (oldFeeds, oldListeners) = (feeds, listeners)
        (feeds, listeners) = ([:], [])
        for feed in oldFeeds.values { feed.end(failure) }
        for listener in oldListeners { listener.resume(throwing: failure) }
    }

    private func receive(_ event: ReolinkSession.Event) {
        func feed(_ id: UInt16) -> Feed? { feeds.values.first { $0.id == id } }
        switch event {
        case .loggedIn:
            for feed in feeds.values { play(feed) }
        case .cameras(let found):
            failures = 0
            cameras = found
            for listener in listeners { listener.resume(returning: found) }
            listeners = []
            closeIfIdle()
        case .playing(let id):
            failures = 0
            feed(id)?.pass(.playing)
        case .frame(let id, let frame): feed(id)?.pass(.frame(frame))
        case .refused(let id, let failure):
            guard let feed = feed(id) else { return }
            feeds[ObjectIdentifier(feed)] = nil
            feed.end(failure)
        case .send: break
        }
    }

    private func play(_ feed: Feed) {
        guard feed.id == nil, let link, link.isLoggedIn else { return }
        feed.id = link.play(channel: feed.channel, quality: feed.quality)
    }

    fileprivate func add(_ feed: Feed) {
        queue.async {
            self.feeds[ObjectIdentifier(feed)] = feed
            self.connect()
            self.play(feed)
        }
    }

    fileprivate func remove(_ feed: Feed) {
        queue.async {
            guard self.feeds.removeValue(forKey: ObjectIdentifier(feed)) != nil else { return }
            if let id = feed.id { self.link?.stop(id) }
            self.closeIfIdle()
        }
    }

    private func closeIfIdle() {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.feeds.isEmpty, self.listeners.isEmpty else { return }
            self.hangUp()
        }
    }

    /// One stream of the hub's. `id` belongs to the hub's queue, the rest to its own.
    fileprivate final class Feed: VideoFeed, @unchecked Sendable {
        private weak var hub: ReolinkHub?
        let channel: Int, quality: Quality
        private let queue: DispatchQueue
        private let onEvent: (StreamEvent) -> Void
        private var onEnd: ((StreamFailure) -> Void)?
        var id: UInt16?

        init(hub: ReolinkHub, channel: Int, quality: Quality, queue: DispatchQueue,
             onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) {
            (self.hub, self.channel, self.quality, self.queue, self.onEvent, self.onEnd) = (hub, channel, quality, queue, onEvent, onEnd)
        }

        func start() { hub?.add(self) }

        func stop() {
            onEnd = nil
            hub?.remove(self)
        }

        func pass(_ event: StreamEvent) {
            queue.async { if self.onEnd != nil { self.onEvent(event) } }
        }

        func end(_ failure: StreamFailure) {
            queue.async {
                let onEnd = self.onEnd
                self.onEnd = nil
                onEnd?(failure)
            }
        }
    }
}

/// One connection to a recorder: the socket, the way there and the conversation.
private final class Link: @unchecked Sendable {
    private let queue: DispatchQueue
    private let socket: UDPSocket
    private var route: ReolinkRoute
    private var session: ReolinkSession
    private var timer: DispatchSourceTimer?
    private var isOver = false
    var onEvent: (ReolinkSession.Event) -> Void = { _ in }
    var onEnd: (StreamFailure) -> Void = { _ in }

    var isLoggedIn: Bool { session.isLoggedIn }
    var trace: [String] { route.trace + session.notes }
    private var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    init?(login: ReolinkLogin, servers: [[NetAddress]], relayOnly: Bool, manner: ReolinkSession.Manner, queue: DispatchQueue) {
        guard let socket = UDPSocket(queue: queue) else { return nil }
        self.queue = queue
        self.socket = socket
        route = ReolinkRoute(uid: login.uid, own: socket.own, relayOnly: relayOnly, servers: servers)
        session = ReolinkSession(user: login.user, password: login.password, manner: manner)
    }

    func start() {
        socket.onPacket = { [weak self] packet, from in
            guard let self, !self.isOver else { return }
            self.handle(self.route.receive(packet, from: from, now: self.now))
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        handle(route.start(now: now))
    }

    func stop() {
        guard !isOver else { return }
        handle(session.goodbye())
        handle(route.close())
        isOver = true
        timer?.cancel()
        socket.stop()
    }

    func play(channel: Int, quality: Quality) -> UInt16 {
        let (id, events) = session.play(channel: channel, quality: quality)
        handle(events)
        return id
    }

    func stop(_ id: UInt16) { handle(session.stop(id)) }

    private func fail(_ failure: StreamFailure) {
        guard !isOver else { return }
        // Otherwise the recorder goes on sending for a while.
        stop()
        onEnd(failure)
    }

    private func tick() {
        guard !isOver else { return }
        handle(route.tick(now: now))
        guard !isOver, route.isOpen else { return }
        do { handle(try session.tick(now: now)) } catch { fail(error as? StreamFailure ?? .lost) }
    }

    private func handle(_ events: [ReolinkRoute.Event]) {
        for event in events where !isOver {
            switch event {
            case .send(let packet, let address): socket.send(packet, to: address)
            case .open: handle(session.start(now: now))
            case .bytes(let bytes):
                do { handle(try session.receive(bytes)) } catch { fail(error as? StreamFailure ?? .lost) }
            case .failed(let failure): fail(failure)
            }
        }
    }

    private func handle(_ events: [ReolinkSession.Event]) {
        for event in events where !isOver {
            if case .send(let bytes) = event { handle(route.write(bytes, now: now)) } else { onEvent(event) }
        }
    }
}
