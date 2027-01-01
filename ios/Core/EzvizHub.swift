import Dispatch
import Foundation

/// The cameras on an EZVIZ account, wherever they are. Each stream is a
/// connection of its own to one of EZVIZ's relays.
final class EzvizHub: VideoSource, @unchecked Sendable {
    let patience = 30.0
    let account: EzvizAccount
    private let lock = NSLock()
    private var cameras: [Int: EzvizCamera]
    private var codes: [String: String]
    private var lines: [String] = []
    private var onChange: @Sendable ([EzvizCamera]) -> Void = { _ in }
    private let began = Date.now

    init(account: EzvizAccount, cameras: [EzvizCamera], codes: [String: String]) {
        self.account = account
        self.cameras = Dictionary(cameras.map { ($0.number, $0) }) { $1 }
        self.codes = codes
    }

    /// Told when the way to a camera has changed.
    func listen(_ onChange: @escaping @Sendable ([EzvizCamera]) -> Void) { lock.withLock { self.onChange = onChange } }

    func feed(channel: Int, quality: Quality, withSound _: Bool, queue: DispatchQueue,
              onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> VideoFeed {
        EzvizFeed(hub: self, number: channel, wish: .live(quality), queue: queue, onEvent: onEvent) { onEnd($0 ?? .lost) }
    }

    /// It begins with a whole picture anyway.
    func requestKeyframe(channel _: Int, quality _: Quality) async {}

    func close() {}

    func set(codes: [String: String]) { lock.withLock { self.codes = codes } }

    /// What happened while connecting, without anything secret.
    var trace: String { lock.withLock { lines.joined(separator: "\n") } }

    func note(_ line: String) {
        lock.withLock {
            lines.append(String(format: "%.1f ", Date.now.timeIntervalSince(began)) + line)
            if lines.count > 80 { lines.removeFirst() }
        }
    }

    func camera(_ number: Int) -> EzvizCamera? { lock.withLock { cameras[number] } }
    fileprivate func code(for camera: EzvizCamera) -> String? { lock.withLock { codes[camera.serial] } }

    /// Finds a camera's relay again.
    fileprivate func refresh(_ camera: EzvizCamera) async throws -> EzvizCamera {
        guard let (host, port) = try await account.place(of: camera), (host, port) != (camera.host, camera.port) else { return camera }
        var camera = camera
        (camera.host, camera.port) = (host, port)
        let (all, onChange) = lock.withLock { () -> ([EzvizCamera], @Sendable ([EzvizCamera]) -> Void) in
            cameras[camera.number] = camera
            return (cameras.values.sorted { $0.number < $1.number }, self.onChange)
        }
        onChange(all)
        return camera
    }
}

/// One camera's video, live or from its card. Everything happens on its queue.
private final class EzvizFeed: VideoFeed, ReplayFeed, @unchecked Sendable {
    enum Wish { case live(Quality), replay(Footage) }

    let stock = 50...100
    /// Between one look at whether anything is still arriving and the next.
    private static let pause = 2.5
    private static var now: Double { Date.now.timeIntervalSinceReferenceDate }
    private let hub: EzvizHub, number: Int, wish: Wish, queue: DispatchQueue
    private let onEvent: (StreamEvent) -> Void
    /// Without a failure if a recording is over.
    private var onEnd: ((StreamFailure?) -> Void)?
    private var socket: TCPSocket?
    private var relay: EzvizRelay?
    private var media: EzvizMedia?
    private var asking: Task<Void, Never>?
    /// Relays that sent us on, and whether we've asked for everything anew.
    private var moves = 0, isSecondTry = false
    private var isReady = false, hasPictures = false
    private var pieces = 0, ticks = 0
    private var silence = Silence(since: EzvizFeed.now)
    private var began = Date.now

    init(hub: EzvizHub, number: Int, wish: Wish, queue: DispatchQueue, onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure?) -> Void) {
        (self.hub, self.number, self.wish, self.queue, self.onEvent, self.onEnd) = (hub, number, wish, queue, onEvent, onEnd)
    }

    var isReading = true {
        didSet {
            socket?.isReading = isReading
            silence.heard(at: Self.now) // nothing was to be heard meanwhile
        }
    }

    func start() {
        began = .now
        ask()
        tick()
    }

    func stop() {
        guard onEnd != nil else { return }
        onEnd = nil
        hangUp()
    }

    private func hangUp() {
        asking?.cancel()
        socket?.stop()
        (asking, socket, relay) = (nil, nil, nil)
    }

    private func end(_ failure: StreamFailure?) {
        guard let onEnd else { return }
        self.onEnd = nil
        hangUp()
        note(failure.map { "ended: \($0)" } ?? "ended")
        onEnd(failure)
    }

    private func note(_ line: String) {
        let what = switch wish {
        case .live(let quality): quality == .full ? "full" : "small"
        case .replay: "recording"
        }
        hub.note("camera \(number) \(what), \(String(format: "%.1f", Date.now.timeIntervalSince(began))) s: \(line)")
    }

    // MARK: Getting there

    /// Finds out where to go and gets permission, both of which are usually known.
    private func ask() {
        guard let camera = hub.camera(number) else { return end(.noSuchStream) }
        let hub = hub
        if media == nil {
            let code = hub.code(for: camera)
            media = EzvizMedia(code: code, isSaidLocked: camera.isLocked)
        }
        asking = Task { [weak self, queue, isSecondTry] in
            let result: Result<(EzvizCamera, String), Error>
            do {
                async let place = isSecondTry ? hub.refresh(camera) : camera
                async let pass = hub.account.pass(isFresh: isSecondTry)
                result = .success((try await place, try await pass))
            } catch { result = .failure(error) }
            queue.async { [weak self] in
                guard let self, self.onEnd != nil else { return }
                switch result {
                case .success(let (camera, pass)): self.connect(to: self.address(of: camera, pass), key: nil)
                case .failure(let error):
                    let problem = error as? EzvizProblem ?? .unreachable
                    self.note("\(problem == .unreachable ? "no answer from EZVIZ" : "EZVIZ said \(problem)".prefix(60).description)")
                    self.end(problem.isRefusal ? .badLogin : problem == .unreachable ? .noEzviz : .refused)
                }
            }
        }
    }

    private func address(of camera: EzvizCamera, _ pass: String) -> String {
        let now = Int(Date.now.timeIntervalSince1970 * 1000)
        var values = camera.business.split(separator: "&").map { part -> (String, String) in
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            return (pair[0], pair.count > 1 ? pair[1].removingPercentEncoding ?? pair[1] : "")
        }
        func set(_ name: String, _ value: String) {
            values.removeAll { $0.0 == name }
            values.append((name, value))
        }
        set("dev", camera.serial)
        set("chn", "\(camera.channel)")
        set("stream", "1")
        set("isp", "0")
        set("auth", "1")
        set("ssn", pass)
        set("timestamp", "\(now)")
        let path: String
        switch wish {
        case .live(let quality):
            path = "live"
            set("stream", "\(quality.rawValue)")
            set("cln", "9")
            set("vip", "0")
        case .replay(let span):
            path = "playback"
            set("cln", "3")
            set("begin", NVRTime.short(span.start))
            set("end", NVRTime.short(span.end))
            set("serial", camera.serial)
            set("etp", "1")
            set("rnd", "\(now & 0x7fffffff)")
        }
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        let host = camera.host.contains(":") ? "[\(camera.host)]" : camera.host
        return "ysproto://\(host):\(camera.port)/\(path)?" + values.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }.joined(separator: "&")
    }

    private func connect(to address: String, key: String?) {
        // The end of it may hold things that aren't allowed in one.
        guard let place = URLComponents(string: String(address.prefix { $0 != "?" })), let host = place.host, let port = place.port else { return again(.lost) }
        socket?.stop()
        var isReplay = false
        if case .replay = wish { isReplay = true }
        relay = EzvizRelay(url: address, key: key, isReplay: isReplay)
        let socket = TCPSocket(host: host.trimmingCharacters(in: ["[", "]"]), port: port, queue: queue)
        self.socket = socket
        silence.heard(at: Self.now)
        socket.isReading = isReading
        socket.onOpen = { [weak self] in
            guard let self, let relay = self.relay else { return }
            self.socket?.send(relay.start())
        }
        socket.onData = { [weak self] in self?.receive($0) }
        socket.onEnd = { [weak self] wasOpen in
            guard let self else { return }
            self.note(wasOpen ? "the relay hung up" : "the relay didn't answer")
            if self.hasPictures { self.finish(.lost) } else { self.again(!wasOpen ? .noEzviz : isReplay && self.isReady ? .noSuchStream : .lost) }
        }
    }

    /// Whatever was known may be out of date, so all of it is asked for again, once.
    private func again(_ failure: StreamFailure) {
        guard !isSecondTry else { return end(failure) }
        (isSecondTry, moves, media) = (true, 0, nil)
        hangUp()
        silence.heard(at: Self.now)
        ask()
    }

    /// Recordings just stop when they're over.
    private func finish(_ failure: StreamFailure) {
        guard case .replay = wish else { return end(failure) }
        for event in (try? media?.finish()) ?? [] { onEvent(event) }
        end(nil)
    }

    // MARK: Receiving

    private func receive(_ data: ArraySlice<UInt8>) {
        silence.heard(at: Self.now)
        do {
            for event in try relay?.receive(data) ?? [] {
                switch event {
                case .send(let reply): socket?.send(reply)
                case .goTo(let address, let key):
                    moves += 1
                    guard moves <= 3 else { return end(.refused) }
                    note("sent on to another relay")
                    return connect(to: address, key: key)
                case .refused(let code):
                    note("the relay said \(code)")
                    let failure = StreamFailure(ezviz: code)
                    // Permission runs out, and cameras move.
                    if failure == .refused { return again(failure) }
                    return end(failure)
                case .playing:
                    note("the relay is ready")
                    isReady = true
                    onEvent(.playing)
                case .media(let body):
                    pieces += 1
                    if pieces <= 4 { note("\(body.count) bytes: " + body.prefix(24).map { String(format: "%02x", $0) }.joined()) }
                    for event in try media?.add(body) ?? [] {
                        if case .frame = event, !hasPictures {
                            hasPictures = true
                            note("first picture")
                        }
                        onEvent(event)
                        if onEnd == nil { return }
                    }
                }
            }
        } catch {
            switch error as? EzvizPictures.Trouble {
            case .needsCode: end(.needsCode)
            case .wrongCode: end(.wrongCode)
            case nil: end(.lost)
            }
        }
    }

    private func tick() {
        queue.asyncAfter(deadline: .now() + Self.pause) { [weak self] in
            guard let self, self.onEnd != nil else { return }
            self.ticks += 1
            if self.ticks % 2 == 0, let hello = self.relay?.keepAlive() { self.socket?.send(hello) }
            let quiet = self.silence.length(at: Self.now, every: Self.pause)
            if self.isReading, self.socket != nil, !self.isReady, quiet > 5 {
                // It should answer at once, even if the camera takes a while.
                self.note("the relay said nothing for \(Int(quiet)) s")
                self.again(.noEzviz)
                self.tick()
            } else if self.isReading, self.socket != nil, quiet > (self.hasPictures ? 8 : 25) {
                self.note("nothing for \(Int(quiet)) s")
                self.finish(.cameraOffline)
            } else if !self.hasPictures, self.pieces > 200, Date.now.timeIntervalSince(self.began) > 25 {
                self.note("\(self.pieces) pieces, but no picture")
                self.end(.unsupported)
            } else { self.tick() }
        }
    }
}

/// What EZVIZ cameras keep on their cards.
final class EzvizFootage: FootageSource, @unchecked Sendable {
    let hasSmall = false
    private let hub: EzvizHub
    private let zone: String?

    /// Cameras' clocks can't be asked for, only where in the world the first is.
    init(hub: EzvizHub, zone: String?) { (self.hub, self.zone) = (hub, zone) }

    private var offset: TimeInterval { TimeInterval(EzvizCamera.offset(zone, .now) ?? TimeZone.current.secondsFromGMT()) }
    @MainActor var knownClockOffset: TimeInterval? { offset }
    func clockOffset() async -> TimeInterval? { offset }

    func footage(channel: Int, day: Date) async -> [Footage]? {
        guard let camera = hub.camera(channel) else { return nil }
        return try? await hub.account.recordings(of: camera, Footage(start: day, end: day + 86399))
    }

    /// There's no telling what moved apart from what was recorded.
    func motion(channel _: Int, day _: Date, since _: Date?) -> AsyncStream<[Motion]> { AsyncStream { $0.finish() } }

    func replay(channel: Int, span: Footage, quality _: Quality, speed _: Double, queue: DispatchQueue,
                onEvent: @escaping (ReplayEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> ReplayFeed {
        EzvizFeed(hub: hub, number: channel, wish: .replay(span), queue: queue, onEvent: { event in
            switch event {
            case .playing: onEvent(.playing)
            case .frame(let frame): onEvent(.frame(frame))
            case .sound: break
            }
        }, onEnd: { failure in if let failure { onEnd(failure) } else { onEvent(.finished) } })
    }
}
