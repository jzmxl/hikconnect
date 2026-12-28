import Observation
import UIKit
import os

let log = Logger(subsystem: "app.cameras.viewer", category: "stream")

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
        var connection: StreamConnection?
        func stop() { queue.async { self.connection?.stop() } }
    }

    private(set) var state = State.idle
    @ObservationIgnored private(set) var picture: CVPixelBuffer?
    @ObservationIgnored var onStateChange: () -> Void = {}
    @ObservationIgnored var onFailure: (StreamFailure) -> Void = { _ in }

    let channel: Int
    let tape = Tape()
    private(set) var quality: Quality
    private let login: NVRLogin
    private let web: NVRWeb
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var startedAt = Date.now
    @ObservationIgnored private var lastPictureAt = Date.now
    @ObservationIgnored private var watchdog: Timer?
    @ObservationIgnored private let views = NSHashTable<AnyObject>.weakObjects()

    private static let stallAfter = 3.0, reconnectAfter = 8.0, firstPictureWithin = 12.0

    init(channel: Int, quality: Quality, login: NVRLogin, web: NVRWeb) {
        (self.channel, self.quality, self.login, self.web) = (channel, quality, login, web)
    }

    func start() {
        guard state == .idle else { return }
        failures = 0
        startedAt = .now
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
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
        lastPictureAt = .now
        if case .waiting = state {} else { set(.connecting) }
        let onMain = { [weak self, weak attempt] (action: @escaping @MainActor (CameraStream) -> Void) in
            DispatchQueue.main.async {
                guard let self, let attempt, self.attempt === attempt else { return }
                action(self)
            }
        }
        let connection = StreamConnection(
            login: login, url: login.address.rtspURL(channel: channel, quality), queue: attempt.queue,
            onEvent: { [decoder = attempt.decoder, tape] event in
                switch event {
                case .playing: onMain { $0.askForKeyframe() }
                case .frame(let frame):
                    if let picture = decoder.decode(frame) {
                        tape.add(frame)
                        onMain { $0.arrived(picture) }
                    }
                case .found, .send: break
                }
            },
            onEnd: { failure in onMain { $0.failed(failure) } })
        attempt.connection = connection
        attempt.queue.async { connection.start() }
    }

    private func askForKeyframe() {
        Task { await web.requestKeyframe(channel: channel, quality: quality) }
    }

    private func arrived(_ picture: CVPixelBuffer) {
        self.picture = picture
        lastPictureAt = .now
        for case let view as PictureView in views.allObjects { view.show(picture) }
        if state != .live {
            if state == .connecting {
                log.notice("channel \(self.channel) quality \(self.quality.rawValue): first picture after \(Int(Date.now.timeIntervalSince(self.startedAt) * 1000)) ms")
            }
            failures = 0
            set(.live)
        }
    }

    private func check() {
        let quiet = Date.now.timeIntervalSince(lastPictureAt)
        switch state {
        case .live where quiet > Self.stallAfter: set(.stalled)
        case .stalled where quiet > Self.reconnectAfter, .connecting where quiet > Self.firstPictureWithin: failed(.lost)
        default: break
        }
    }

    private func failed(_ failure: StreamFailure) {
        log.notice("channel \(self.channel) quality \(self.quality.rawValue): \(String(describing: failure))")
        attempt?.stop()
        attempt = nil
        if failure == .noSuchStream, quality == .small {
            quality = .full // some cameras have no small stream
            return connect()
        }
        set(.waiting(failure))
        onFailure(failure)
        guard failure != .badLogin, state != .idle else { return }
        let wait = min(8, 0.5 * pow(2, Double(failures)))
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
