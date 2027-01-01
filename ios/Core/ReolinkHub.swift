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

/// A Reolink recorder. One connection carries all its cameras, or each has its
/// own if the recorder can't do that. They're made when something is first
/// watched and dropped soon after nothing is.
///
/// Everything happens on `queue`, which is what makes it safe to share.
final class ReolinkHub: VideoSource, @unchecked Sendable {
    let patience = 25.0

    private let login: ReolinkLogin
    private let servers: [[NetAddress]]
    private let queue = DispatchQueue(label: "reolink", qos: .userInteractive)
    /// By channel, or just one under `shared`.
    private var links: [Int: Link] = [:]
    private var isApart: Bool
    private var startsApart: Bool
    private var checkedAt = 0.0
    private var feeds: [ObjectIdentifier: Feed] = [:]
    private var listeners: [CheckedContinuation<[Camera], Error>] = []
    private var cameras: [Camera]?
    /// Cameras whose recordings are in use, each as often as it was asked for.
    private var visits: [Int] = []
    private var visitedAt = -Double.infinity
    private var arrivals: [(channel: Int, CheckedContinuation<Void, Error>)] = []
    private var failures = 0 // since it last worked
    /// Why the recorder won't have us. Asking again with a wrong password would
    /// get the phone locked out.
    private var turnedAway: StreamFailure?
    private var lastTrace: [String] = []
    private var onCameras: ([Camera]) -> Void = { _ in }
    private var onApart: () -> Void = {}

    private static let shared = -1

    /// `isApart` is for a recorder known to need a connection for each camera,
    /// which `listen` reports. `servers` is for tests.
    init(login: ReolinkLogin, isApart: Bool = false, servers: [[NetAddress]]? = nil) {
        self.login = login
        (self.isApart, startsApart) = (isApart, isApart)
        self.servers = servers ?? ReolinkRoute.servers
    }

    /// Reports the cameras each time it connects, and once if they turn out to
    /// need connections of their own.
    func listen(onCameras: @escaping @Sendable ([Camera]) -> Void = { _ in }, onApart: @escaping @Sendable () -> Void) {
        queue.async { (self.onCameras, self.onApart) = (onCameras, onApart) }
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
                if let cameras = self.cameras, !self.links.isEmpty { return continuation.resume(returning: cameras) }
                self.listeners.append(continuation)
                self.connect()
            }
        }
    }

    /// Sound always comes with the pictures, wanted or not.
    func feed(channel: Int, quality: Quality, withSound _: Bool, queue: DispatchQueue,
              onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> VideoFeed {
        Feed(hub: self, channel: channel, quality: quality, queue: queue, onEvent: onEvent, onEnd: onEnd)
    }

    /// Reolink recorders begin with a whole picture anyway.
    func requestKeyframe(channel _: Int, quality _: Quality) async {}

    /// Hangs up now. It connects again when something is next watched.
    func close() { queue.async { self.hangUp() } }

    /// What happened while connecting, for working out what went wrong.
    var trace: String { queue.sync { (links.isEmpty ? lastTrace : currentTrace).joined(separator: "\n") } }

    // MARK: On the queue

    private var currentTrace: [String] {
        (isApart ? ["one connection for each camera"] : []) + links.sorted { $0.key < $1.key }.flatMap(\.value.trace)
    }

    private func key(_ channel: Int) -> Int { isApart ? channel : Self.shared }

    /// Makes whatever connections are missing.
    private func connect() {
        if let turnedAway { return endAll(turnedAway) }
        var wanted = Set((feeds.values.map(\.channel) + arrivals.map(\.channel)).map(key))
        if !listeners.isEmpty { wanted.insert(key(0)) }
        for key in wanted.sorted() where links[key] == nil {
            // A wrong password must only be tried once.
            guard links.isEmpty || links.values.contains(where: \.isLoggedIn) else { return }
            // Whatever stopped the last attempt might not stop a different one.
            let manner = failures % 3 == 2 ? ReolinkSession.Manner(channel: 0, encryption: 0xdc02) : ReolinkSession.Manner()
            guard let link = Link(login: login, servers: servers, relayOnly: failures % 3 == 1, manner: manner,
                                  listsCameras: !isApart || !listeners.isEmpty, queue: queue) else { return endAll(.lost) }
            links[key] = link
            link.onEvent = { [weak self, weak link] event in
                guard let self, let link, self.links.values.contains(where: { $0 === link }) else { return }
                self.receive(event, link)
            }
            link.onEnd = { [weak self, weak link] failure in
                guard let self, let link, let key = self.links.first(where: { $0.value === link })?.key else { return }
                self.end(key, failure)
            }
            link.start()
        }
    }

    private func hangUp() {
        if !links.isEmpty { lastTrace = currentTrace }
        for link in links.values { link.stop() }
        links = [:]
        cameras = nil
        isApart = startsApart
        for feed in feeds.values { (feed.link, feed.id) = (nil, nil) }
    }

    /// One connection ended.
    private func end(_ key: Int, _ failure: StreamFailure) {
        failures += 1
        if [.badLogin, .accountLogin].contains(failure) {
            turnedAway = failure
            return endAll(failure)
        }
        lastTrace = currentTrace
        links[key] = nil
        endListeners(failure)
        arrive { self.key($0) == key ? .failure(failure) : nil }
        for (id, feed) in feeds where self.key(feed.channel) == key {
            feeds[id] = nil
            feed.end(failure)
        }
        connect()
    }

    private func endAll(_ failure: StreamFailure) {
        hangUp()
        endListeners(failure)
        arrive { _ in .failure(failure) }
        let old = feeds
        feeds = [:]
        for feed in old.values { feed.end(failure) }
    }

    private func endListeners(_ failure: StreamFailure) {
        let old = listeners
        listeners = []
        for listener in old { listener.resume(throwing: failure) }
    }

    private func receive(_ event: ReolinkSession.Event, _ link: Link) {
        func feed(_ id: UInt16) -> Feed? { feeds.values.first { $0.id == id && $0.link === link } }
        switch event {
        case .loggedIn:
            for feed in feeds.values { play(feed) }
            arrive { self.links[self.key($0)] === link ? .success(()) : nil }
            connect()
        case .cameras(let found):
            failures = 0
            cameras = found
            for listener in listeners { listener.resume(returning: found) }
            listeners = []
            onCameras(found)
            closeIfIdle()
        case .playing(let id):
            failures = 0
            feed(id)?.pass(.playing)
        case .frame(let id, let frame):
            guard let feed = feed(id) else { return }
            feed.pictureAt = Link.now
            feed.pass(.frame(frame))
            checkSharing()
        case .sound(let id, let sound): feed(id)?.pass(.sound(sound))
        case .refused(let id, let failure):
            guard let feed = feed(id) else { return }
            if failure == .refused, !isApart, feeds.values.contains(where: { $0.id != nil && $0.quality == feed.quality && $0.channel != feed.channel }) {
                return separate()
            }
            feeds[ObjectIdentifier(feed)] = nil
            feed.end(failure)
        case .send, .answer, .recorded, .recordingOver: break // the link's own
        }
    }

    /// Some recorders play only one small and one full stream over a connection.
    /// Asking for another ends the last, or is refused.
    private func checkSharing() {
        let now = Link.now
        guard now - checkedAt > 1 else { return }
        checkedAt = now
        for quality in [Quality.small, .full] {
            let asked = feeds.values.filter { $0.id != nil && $0.quality == quality }
            let flowing = Set(asked.filter { now - $0.pictureAt < 2 }.map(\.channel))
            if isApart {
                guard flowing.count > 1, !startsApart else { continue }
                startsApart = true // it helped, so do it from the start next time
                onApart()
            } else if flowing.count == 1, asked.contains(where: { !flowing.contains($0.channel) && now - max($0.askedAt, $0.pictureAt) > 5 }) {
                return separate()
            }
        }
    }

    private func separate() {
        guard let old = links[Self.shared] else { return }
        isApart = true
        let first = feeds.values.max { $0.pictureAt < $1.pictureAt }?.channel ?? 0
        links = [first: old]
        for feed in feeds.values {
            if let id = feed.id { old.stop(id) }
            (feed.link, feed.id) = (nil, nil)
        }
        for feed in feeds.values { play(feed) }
        connect()
    }

    private func play(_ feed: Feed) {
        guard feed.id == nil, let link = links[key(feed.channel)], link.isLoggedIn else { return }
        (feed.link, feed.askedAt) = (link, Link.now)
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
            if let id = feed.id { feed.link?.stop(id) }
            self.closeIfIdle()
        }
    }

    private func closeIfIdle() {
        // Longer after looking at recordings: there's often a pause before the next.
        let wait = Link.now - visitedAt < 1 ? 30.0 : 5
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.listeners.isEmpty, self.arrivals.isEmpty, Link.now - self.visitedAt > wait - 0.1 else { return }
            if self.feeds.isEmpty, self.visits.isEmpty { return self.hangUp() }
            for key in self.links.keys where !(self.feeds.values.map(\.channel) + self.visits).contains(where: { self.key($0) == key }) {
                self.links.removeValue(forKey: key)?.stop()
            }
        }
    }

    // MARK: Recordings

    /// Connects if need be. The connection stays until as many calls to `leave`.
    func visit(_ channel: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.visits.append(channel)
                if self.links[self.key(channel)]?.isLoggedIn == true { return continuation.resume() }
                self.arrivals.append((channel, continuation))
                self.connect()
            }
        }
    }

    func leave(_ channel: Int) {
        queue.async {
            if let i = self.visits.firstIndex(of: channel) { self.visits.remove(at: i) }
            self.visitedAt = Link.now
            self.closeIfIdle()
        }
    }

    private func arrive(_ outcome: (Int) -> Result<Void, StreamFailure>?) {
        arrivals.removeAll { channel, continuation in
            guard let outcome = outcome(channel) else { return false }
            continuation.resume(with: outcome.mapError { $0 })
            return true
        }
    }

    /// Asks something over a camera's connection. Nil if there's no answer.
    func ask(_ command: UInt32, about channel: Int, patience: Double = 8,
             _ request: @escaping @Sendable (ReolinkSession) -> (to: UInt8?, header: String, body: String)) async -> (code: UInt16, text: Tags?)? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let link = self.links[self.key(channel)], link.isLoggedIn else { return continuation.resume(returning: nil) }
                link.ask(command, patience: patience, request) { continuation.resume(returning: $0) }
            }
        }
    }

    /// Sends a moment of what someone says. See ReolinkTalk.
    func talk(_ block: [UInt8], channel: Int) { queue.async { self.links[self.key(channel)]?.talk(block, channel: channel) } }

    /// Whether a camera's own UID is known.
    func hasUID(_ channel: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.links[self.key(channel)]?.hasUID(channel) ?? false) }
        }
    }

    /// Plays a recording. `onEvent` is called on the hub's queue, lastly with
    /// an end unless it's stopped. Only one at a time can play on a connection.
    func play(_ recording: ReolinkSession.Recording, channel: Int, quality: Quality, speed: Double = 1,
              onEvent: @escaping @Sendable (RecordingEvent) -> Void) async -> RecordingToken? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let link = self.links[self.key(channel)], link.isLoggedIn else { return continuation.resume(returning: nil) }
                continuation.resume(returning: RecordingToken(link: link, id: link.play(recording, channel: channel, quality: quality, speed: speed, onEvent: onEvent)))
            }
        }
    }

    func stop(_ token: RecordingToken) { queue.async { token.link?.stop(recording: token.id) } }

    /// Waits until a camera's connection isn't playing any recording.
    func clear(_ channel: Int) async {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let link = self.links[self.key(channel)] else { return continuation.resume() }
                link.clear { continuation.resume() }
            }
        }
    }

    func note(_ text: String) { queue.async { self.links.values.first?.note(text) } }

    enum RecordingEvent {
        case frame(Frame), over(StreamFailure?)
    }

    struct RecordingToken: @unchecked Sendable {
        fileprivate weak var link: Link?
        fileprivate let id: Int
    }

    /// One stream of the hub's. The variables belong to the hub's queue, and the
    /// callbacks to its own.
    fileprivate final class Feed: VideoFeed, @unchecked Sendable {
        private weak var hub: ReolinkHub?
        let channel: Int, quality: Quality
        private let queue: DispatchQueue
        private let onEvent: (StreamEvent) -> Void
        private var onEnd: ((StreamFailure) -> Void)?
        /// Set while it's been asked for.
        var id: UInt16?
        weak var link: Link?
        var askedAt = 0.0, pictureAt = 0.0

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
fileprivate final class Link: @unchecked Sendable {
    private let queue: DispatchQueue
    private let socket: UDPSocket
    private var route: ReolinkRoute
    private var session: ReolinkSession
    private var timer: DispatchSourceTimer?
    private var isOver = false
    var onEvent: (ReolinkSession.Event) -> Void = { _ in }
    var onEnd: (StreamFailure) -> Void = { _ in }
    private var asked: [UInt16: (until: Double, onAnswer: ((UInt16, Tags?)?) -> Void)] = [:]
    private var recordings: [Int: (ReolinkHub.RecordingEvent) -> Void] = [:]
    /// Recordings that were told to stop but may not have yet.
    private var stopping = 0
    private var onClear: [() -> Void] = []

    var isLoggedIn: Bool { session.isLoggedIn }
    var trace: [String] { route.trace + session.notes + session.summary }
    static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    init?(login: ReolinkLogin, servers: [[NetAddress]], relayOnly: Bool, manner: ReolinkSession.Manner,
          listsCameras: Bool, queue: DispatchQueue) {
        guard let socket = UDPSocket(queue: queue) else { return nil }
        self.queue = queue
        self.socket = socket
        route = ReolinkRoute(uid: login.uid, own: socket.own, relayOnly: relayOnly, servers: servers)
        session = ReolinkSession(user: login.user, password: login.password, manner: manner, listsCameras: listsCameras)
    }

    func start() {
        socket.onPacket = { [weak self] packet, from in
            guard let self, !self.isOver else { return }
            self.handle(self.route.receive(packet, from: from, now: Self.now))
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        handle(route.start(now: Self.now))
    }

    func stop() {
        guard !isOver else { return }
        handle(session.goodbye())
        handle(route.close())
        isOver = true
        timer?.cancel()
        socket.stop()
        let (asked, recordings) = (asked, recordings)
        (self.asked, self.recordings) = ([:], [:])
        for question in asked.values { question.onAnswer(nil) }
        for onEvent in recordings.values { onEvent(.over(.lost)) }
        cleared()
    }

    // MARK: Recordings

    func hasUID(_ channel: Int) -> Bool { session.uids[channel] != nil }
    func note(_ text: String) { session.note(text) }

    func ask(_ command: UInt32, patience: Double, _ request: (ReolinkSession) -> (to: UInt8?, header: String, body: String),
             onAnswer: @escaping ((UInt16, Tags?)?) -> Void) {
        let request = request(session)
        let (id, events) = session.ask(command, channel: request.to, header: request.header, body: request.body)
        asked[id] = (Self.now + patience, onAnswer)
        handle(events)
    }

    func play(_ recording: ReolinkSession.Recording, channel: Int, quality: Quality, speed: Double, onEvent: @escaping (ReolinkHub.RecordingEvent) -> Void) -> Int {
        let (id, events) = session.play(recording, channel: channel, quality: quality, speed: speed)
        recordings[id] = onEvent
        handle(events)
        return id
    }

    func stop(recording id: Int) {
        guard recordings.removeValue(forKey: id) != nil, let (number, events) = session.stop(recording: id) else { return }
        stopping += 1
        asked[number] = (Self.now + 1.5, { [weak self] _ in
            self?.stopping -= 1
            self?.cleared()
        })
        handle(events)
    }

    func clear(_ then: @escaping () -> Void) {
        for id in recordings.keys { stop(recording: id) }
        onClear.append(then)
        cleared()
    }

    private func cleared() {
        guard isOver || stopping <= 0 else { return }
        let old = onClear
        onClear = []
        for then in old { then() }
    }

    func talk(_ block: [UInt8], channel: Int) { if session.isLoggedIn { handle(session.talk(block, channel: channel)) } }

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
        handle(route.tick(now: Self.now))
        guard !isOver, route.isOpen else { return }
        do { handle(try session.tick(now: Self.now)) } catch { fail(error as? StreamFailure ?? .lost) }
        for (id, question) in asked where question.until < Self.now {
            asked[id] = nil
            question.onAnswer(nil)
        }
    }

    private func handle(_ events: [ReolinkRoute.Event]) {
        for event in events where !isOver {
            switch event {
            case .send(let packet, let address): socket.send(packet, to: address)
            case .open: handle(session.start(now: Self.now))
            case .bytes(let bytes):
                do { handle(try session.receive(bytes)) } catch { fail(error as? StreamFailure ?? .lost) }
            case .failed(let failure): fail(failure)
            }
        }
    }

    private func handle(_ events: [ReolinkSession.Event]) {
        for event in events where !isOver {
            switch event {
            case .send(let bytes): handle(route.write(bytes, now: Self.now))
            case .answer(let id, let code, let text): asked.removeValue(forKey: id)?.onAnswer((code, text))
            case .recorded(let id, let frame): recordings[id]?(.frame(frame))
            case .recordingOver(let id, let failure): recordings.removeValue(forKey: id)?(.over(failure))
            default: onEvent(event)
            }
        }
    }
}
