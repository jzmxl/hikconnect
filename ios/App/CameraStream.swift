import Observation
import UIKit

/// Something that shows live pictures.
@MainActor protocol PictureView: AnyObject {
    func show(_ picture: CVPixelBuffer)
}

/// Something views can show pictures from.
@MainActor protocol PictureSource: AnyObject {
    func attach(_ view: PictureView)
    func detach(_ view: PictureView)
}

/// One live stream, kept running until it's stopped. It says it's live only
/// while pictures are actually arriving.
@MainActor @Observable final class CameraStream: PictureSource {
    enum State: Equatable {
        case idle, connecting, live, stalled, waiting(StreamFailure)
    }

    /// One connection attempt, run off the main thread.
    private final class Attempt: @unchecked Sendable {
        let queue = DispatchQueue(label: "stream", qos: .userInteractive)
        let decoder = Decoder()
        var feed: VideoFeed?
        var hasSound = false
        func stop() { queue.async { self.feed?.stop() } }
    }

    private(set) var state = State.idle
    /// Whether the camera has a microphone that's on.
    private(set) var hasSound = false
    @ObservationIgnored private(set) var picture: CVPixelBuffer?
    /// How many pictures there have been, how much they were, and how often they broke off.
    @ObservationIgnored private(set) var count = 0
    @ObservationIgnored private(set) var bytes = 0
    @ObservationIgnored private(set) var breaks = 0
    @ObservationIgnored var onStateChange: () -> Void = {}
    @ObservationIgnored var onFailure: (StreamFailure) -> Void = { _ in }

    /// Which camera on the wall this is.
    let id: Int
    let tape = Tape()
    /// Given what the camera hears, if there is one.
    private let player: Player?
    /// Off if a recorder seems to mind being asked.
    @ObservationIgnored private var asksForSound: Bool
    private let channel: Int
    private(set) var quality: Quality
    private let source: VideoSource
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var startedAt = Date.now
    @ObservationIgnored private var silence = Silence(since: CameraStream.now)
    @ObservationIgnored private var watchdog: Timer?
    @ObservationIgnored private let views = NSHashTable<AnyObject>.weakObjects()

    private static let stallAfter = 3.0, reconnectAfter = 8.0, lookEvery = 0.5
    private static var now: Double { Date.now.timeIntervalSinceReferenceDate }

    init(id: Int, channel: Int, quality: Quality, source: VideoSource, player: Player? = nil) {
        (self.player, asksForSound) = (player, player != nil)
        (self.id, self.channel, self.quality, self.source) = (id, channel, quality, source)
    }

    func start() {
        guard state == .idle else { return }
        failures = 0
        startedAt = .now
        watchdog = Timer.scheduledTimer(withTimeInterval: Self.lookEvery, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        connect()
    }

    func stop() {
        guard state != .idle else { return }
        watchdog?.invalidate()
        attempt?.stop()
        attempt = nil
        set(.idle)
        picture = nil
    }

    /// There's another network now, so there's no point in waiting any longer.
    func tryAgain() {
        guard case .waiting(let failure) = state, !failure.isFinal, attempt == nil else { return }
        failures = 0
        connect()
    }

    /// Joins a view to the stream. It gets the latest picture straight away.
    func attach(_ view: PictureView) {
        guard !views.contains(view) else { return }
        views.add(view)
        if let picture { view.show(picture) }
    }

    func detach(_ view: PictureView) { views.remove(view) }

    private func set(_ new: State) {
        guard state != new else { return }
        state = new
        onStateChange()
    }

    private func connect() {
        let attempt = Attempt()
        self.attempt = attempt
        silence.heard(at: Self.now)
        if case .waiting = state {} else { set(.connecting) }
        let onMain = { [weak self, weak attempt] (action: @escaping @MainActor (CameraStream) -> Void) in
            DispatchQueue.main.async {
                guard let self, let attempt, self.attempt === attempt else { return }
                action(self)
            }
        }
        let feed = source.feed(
            channel: channel, quality: quality, withSound: asksForSound, queue: attempt.queue,
            onEvent: { [decoder = attempt.decoder, tape, player, weak attempt] event in
                switch event {
                case .playing: onMain { $0.askForKeyframe() }
                case .frame(let frame):
                    if let picture = decoder.decode(frame) {
                        tape.add(frame)
                        let size = frame.data.count
                        onMain { $0.arrived(picture, size) }
                    }
                case .sound(let sound):
                    player?.play(sound)
                    guard let attempt, !attempt.hasSound else { return }
                    attempt.hasSound = true
                    onMain { $0.hasSound = true }
                }
            },
            onEnd: { failure in onMain { $0.failed(failure) } })
        attempt.feed = feed
        attempt.queue.async { feed.start() }
    }

    private func askForKeyframe() {
        Task { await source.requestKeyframe(channel: channel, quality: quality) }
    }

    private func arrived(_ picture: CVPixelBuffer, _ size: Int) {
        count += 1
        bytes += size
        self.picture = picture
        silence.heard(at: Self.now)
        for case let view as PictureView in views.allObjects { view.show(picture) }
        if state != .live {
            if state == .connecting {
                log.notice("camera \(self.id) quality \(self.quality.rawValue): first picture after \(Int(Date.now.timeIntervalSince(self.startedAt) * 1000)) ms")
            }
            failures = 0
            set(.live)
        }
    }

    private func check() {
        let quiet = silence.length(at: Self.now, every: Self.lookEvery)
        switch state {
        case .live where quiet > Self.stallAfter: set(.stalled)
        case .stalled where quiet > Self.reconnectAfter, .connecting where quiet > source.patience,
             .waiting where attempt != nil && quiet > source.patience: failed(.lost)
        default: break
        }
    }

    private func failed(_ failure: StreamFailure) {
        log.notice("camera \(self.id) quality \(self.quality.rawValue): \(String(describing: failure))")
        attempt?.stop()
        attempt = nil
        if state == .live || state == .stalled { breaks += 1 }
        if state == .connecting, failure == .lost || failure == .refused { asksForSound = false }
        if failure == .noSuchStream, quality == .small {
            quality = .full // some cameras have no small stream
            return connect()
        }
        set(.waiting(failure))
        onFailure(failure)
        guard !failure.isFinal, state != .idle else { return }
        let wait = max(failure.pause, min(8, 0.5 * pow(2, Double(failures))))
        failures += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.attempt == nil, case .waiting = self.state else { return }
            self.connect()
        }
    }
}

/// Used only on the probe's queue.
private final class Holder: @unchecked Sendable { var connection: StreamConnection? }

/// Connects just long enough to learn a stream's format.
func probe(_ login: NVRLogin, channel: Int, quality: Quality) async throws -> VideoFormat {
    let queue = DispatchQueue(label: "probe")
    let holder = Holder()
    defer { queue.async { holder.connection?.stop() } }
    return try await withCheckedThrowingContinuation { continuation in
        var waiting: CheckedContinuation<VideoFormat, Error>? = continuation
        let new = StreamConnection(
            login: login, url: login.address.rtspURL(channel: channel, quality), queue: queue,
            onEvent: { event in
                if case .found(let format) = event {
                    waiting?.resume(returning: format)
                    waiting = nil
                }
            },
            onEnd: { failure in
                waiting?.resume(throwing: failure)
                waiting = nil
            })
        queue.async {
            holder.connection = new
            new.start()
        }
    }
}
