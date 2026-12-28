import Observation
import QuartzCore
import UIKit

/// One camera's recordings: what there is, and playing it from any moment.
/// Times are the NVR's wall clock (see NVRTime).
@MainActor @Observable final class Playback: PictureSource {
    enum State: Equatable {
        case off, loading, playing, paused, nothing, failed(StreamFailure)
    }

    /// One connection, playing from one moment. Runs off the main thread.
    private final class Attempt: @unchecked Sendable {
        let start: Date
        let end: Date
        let queue = DispatchQueue(label: "playback", qos: .userInteractive)
        var connection: StreamConnection?
        var onPicture: (CVPixelBuffer, TimeInterval) -> Void = { _, _ in }
        private let tape: Tape
        private let decoder = Decoder()
        private var pacer = Pacer()
        private var frames: [Frame] = []
        private var isWaiting = false
        private var isStopped = false

        init(start: Date, end: Date, tape: Tape) { (self.start, self.end, self.tape) = (start, end, tape) }

        func stop() {
            queue.async {
                self.isStopped = true
                self.frames = []
                self.connection?.stop()
            }
        }

        func add(_ frame: Frame) {
            frames.append(frame)
            // The NVR may send faster than real time. Leave the rest with it.
            if frames.count >= 100 { connection?.isReading = false }
            showNext()
        }

        private func showNext() {
            guard !isWaiting, !isStopped, let frame = frames.first else { return }
            let now = CACurrentMediaTime()
            let wait = pacer.due(frame.time, now: now) - now
            let elapsed = pacer.elapsed
            isWaiting = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, !self.isStopped else { return }
                self.isWaiting = false
                self.frames.removeFirst()
                if self.frames.count < 50 { self.connection?.isReading = true }
                if let picture = self.decoder.decode(frame) {
                    self.tape.add(frame)
                    self.onPicture(picture, elapsed)
                }
                self.showNext()
            }
        }
    }

    /// Which camera on the wall this is.
    let id: Int
    let tape = Tape()
    private let channel: Int
    private(set) var state = State.off
    private(set) var position = Date.distantPast
    private(set) var hasPicture = false
    private(set) var footage: [Footage] = []
    private(set) var motion: [Footage] = []
    private(set) var isScrubbing = false
    @ObservationIgnored var onFailure: (StreamFailure) -> Void = { _ in }
    /// Playback has reached the present.
    @ObservationIgnored var onCaughtUp: () -> Void = {}

    var isActive: Bool { state != .off }

    private let login: NVRLogin
    private let web: NVRWeb
    private var clockOffset = TimeInterval(TimeZone.current.secondsFromGMT())
    private var known: Set<Date> = [] // days whose footage has been listed
    @ObservationIgnored private var asked: Set<Date> = [] // an NVR that refuses isn't asked again
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var attemptHasPicture = false
    @ObservationIgnored private var next: Date?
    @ObservationIgnored private var lastOpenedAt = Date.distantPast
    @ObservationIgnored private var isWaiting = false
    @ObservationIgnored private var loginRejected = false
    @ObservationIgnored private(set) var picture: CVPixelBuffer?
    @ObservationIgnored private var lastPictureAt = Date.now
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var watchdog: Timer?
    @ObservationIgnored private let views = NSHashTable<AnyObject>.weakObjects()

    init(id: Int, channel: Int, login: NVRLogin, web: NVRWeb) { (self.id, self.channel, self.login, self.web) = (id, channel, login, web) }

    /// The time on the NVR's clock.
    var now: Date { Date.now + clockOffset }

    /// When the picture being shown was really taken, by the phone's clock.
    var takenAt: Date { position - clockOffset }

    func attach(_ view: PictureView) {
        guard !views.contains(view) else { return }
        views.add(view)
        if let picture { view.show(picture) }
    }

    func detach(_ view: PictureView) { views.remove(view) }

    // MARK: What there is

    func prepare() async {
        if let offset = await web.clockOffset() { clockOffset = offset }
        await list(dayOf: now)
        await list(dayOf: now - 86400)
    }

    private func list(dayOf time: Date, again: Bool = false) async {
        let day = NVRTime.startOfDay(time)
        guard day <= now, asked.insert(day).inserted || again else { return }
        guard let found = await web.footage(channel: channel, from: day, to: day + 86400) else { return }
        footage = (footage + found).joined()
        known.insert(day)
        // Extra, so it never holds up playing. An NVR that can't tell motion
        // apart may answer with everything, which says nothing.
        Task {
            guard let moved = await web.footage(channel: channel, from: day, to: day + 86400, motionOnly: true),
                  moved.length < found.length * 0.95 else { return }
            motion = (motion + moved).joined()
        }
    }

    /// Where to begin for a chosen time, or nil if nothing was recorded from
    /// then on. Anything uncertain is worth trying.
    private func playable(_ time: Date) -> Footage? {
        let untilNow = Footage(start: time, end: max(time + 10, min(time + 3600, now)))
        guard known.contains(NVRTime.startOfDay(time)) else { return untilNow }
        if let found = footage.covering(orAfter: time) {
            return Footage(start: max(time, found.start), end: found.end)
        }
        // An NVR may list a clip only once it's finished.
        return time > now - 3600 ? untilNow : nil
    }

    // MARK: Moving about

    /// Follows the timeline while it's being dragged, showing a picture from
    /// each place as often as is fair to the NVR.
    func scrub(to time: Date) {
        isScrubbing = true
        begin()
        position = min(time, now)
        if !asked.contains(NVRTime.startOfDay(time)) { Task { await list(dayOf: time) } }
        next = position
        openNext()
    }

    /// Opens the latest place asked for, once the one before has shown a picture
    /// and a moment has passed. Each is a new connection, and an NVR allows few.
    private func openNext() {
        guard isScrubbing, let next, attempt == nil || attemptHasPicture else { return }
        let wait = 0.25 - Date.now.timeIntervalSince(lastOpenedAt)
        guard wait > 0 else { return open(next) }
        guard !isWaiting else { return }
        isWaiting = true
        Task {
            try? await Task.sleep(for: .seconds(wait))
            isWaiting = false
            openNext()
        }
    }

    /// Plays from a time.
    func play(from time: Date) {
        isScrubbing = false
        begin()
        close()
        state = .loading
        let target = min(time, now)
        position = target
        retries = 0
        Task {
            await list(dayOf: target)
            guard !isScrubbing, state == .loading, attempt == nil, position == target else { return }
            open(target)
            await list(dayOf: target + 86400)
        }
    }

    func pause() {
        guard isActive else { return }
        isScrubbing = false
        close()
        state = .paused
    }

    func resume() { play(from: position) }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        close()
        isScrubbing = false
        hasPicture = false
        picture = nil
        state = .off
    }

    private func begin() {
        if state == .off || state == .paused { state = .loading }
        guard watchdog == nil else { return }
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    private func close() {
        attempt?.stop()
        attempt = nil
        next = nil
    }

    private func open(_ time: Date) {
        close()
        // Trying a refused password again can lock the account.
        guard !loginRejected else { return state = .failed(.badLogin) }
        guard let stretch = playable(time), !isScrubbing || stretch.start == time else {
            state = .nothing
            return
        }
        if !isScrubbing { position = stretch.start }
        state = .loading
        attemptHasPicture = false
        lastPictureAt = .now
        lastOpenedAt = .now
        let attempt = Attempt(start: stretch.start, end: stretch.end, tape: tape)
        self.attempt = attempt
        let onMain = { [weak self, weak attempt] (action: @escaping @MainActor (Playback) -> Void) in
            DispatchQueue.main.async {
                guard let self, let attempt, self.attempt === attempt else { return }
                action(self)
            }
        }
        attempt.onPicture = { picture, elapsed in onMain { $0.arrived(picture, at: elapsed) } }
        let connection = StreamConnection(
            login: login, url: login.address.playbackURL(channel: channel, from: stretch.start, to: stretch.end),
            queue: attempt.queue,
            onEvent: { [weak attempt] event in if case .frame(let frame) = event { attempt?.add(frame) } },
            onEnd: { failure in onMain { $0.ended(failure) } })
        attempt.queue.async {
            attempt.connection = connection
            connection.start()
        }
    }

    private func arrived(_ picture: CVPixelBuffer, at elapsed: TimeInterval) {
        guard let attempt else { return }
        if !attemptHasPicture {
            log.notice("channel \(self.channel) playback: first picture after \(Int(Date.now.timeIntervalSince(self.lastPictureAt) * 1000)) ms")
        }
        attemptHasPicture = true
        lastPictureAt = .now
        self.picture = picture
        for case let view as PictureView in views.allObjects { view.show(picture) }
        if !hasPicture { hasPicture = true }
        if state != .playing { state = .playing }
        if isScrubbing {
            // One picture is enough until the timeline moves on.
            attempt.stop()
            openNext()
            return
        }
        retries = 0
        let time = attempt.start + elapsed
        if abs(time.timeIntervalSince(position)) >= 0.25 { position = time }
    }

    private func check() {
        guard let attempt, state == .loading || state == .playing else { return }
        let quiet = Date.now.timeIntervalSince(lastPictureAt)
        if isScrubbing {
            if !attemptHasPicture, quiet > 4 { ended(.lost) }
            return
        }
        // Not exact: footage starts at the nearest whole picture.
        if attemptHasPicture, attempt.end.timeIntervalSince(position) < 10, quiet > 2 {
            finished(attempt)
        } else if quiet > (attemptHasPicture ? 5 : 12) {
            ended(.lost)
        }
    }

    /// Reached the end of a stretch: carry on with whatever follows it.
    private func finished(_ attempt: Attempt) {
        close()
        state = .loading
        Task {
            await list(dayOf: attempt.end, again: true)
            await list(dayOf: attempt.end + 86400)
            guard self.attempt == nil, state == .loading, !isScrubbing else { return }
            if let rest = playable(attempt.end), rest.end.timeIntervalSince(rest.start) <= 10, now.timeIntervalSince(rest.end) < 60 {
                return onCaughtUp()
            }
            open(attempt.end)
        }
    }

    private func ended(_ failure: StreamFailure) {
        log.notice("channel \(self.channel) playback: \(String(describing: failure))")
        guard let attempt else { return }
        if failure == .badLogin { loginRejected = true }
        if isScrubbing, !loginRejected {
            let next = next
            close()
            self.next = next
            if next == nil { state = failure == .noSuchStream ? .nothing : .failed(failure) }
            return openNext()
        }
        if attemptHasPicture, attempt.end.timeIntervalSince(position) < 10 { return finished(attempt) }
        close()
        // The list of footage may have arrived since.
        if failure == .noSuchStream, let after = footage.covering(orAfter: position), after.start > position {
            return open(after.start)
        }
        // An NVR can take a moment to free the connection before this one.
        if failure == .lost || failure == .refused, retries < 3 {
            retries += 1
            state = .loading
            let time = position
            Task {
                try? await Task.sleep(for: .seconds(0.7))
                guard self.attempt == nil, state == .loading, !isScrubbing, position == time else { return }
                open(time)
            }
            return
        }
        state = failure == .noSuchStream ? .nothing : .failed(failure)
        onFailure(failure)
    }
}

/// Times as shown to people.
enum TimeText {
    private static func formatter(_ template: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = NVRTime.calendar
        formatter.timeZone = NVRTime.zone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }

    private static let seconds = formatter("jmmss"), minutes = formatter("jmm"), days = formatter("EEEdMMM")

    static func time(_ date: Date) -> String { seconds.string(from: date) }
    static func short(_ date: Date) -> String { minutes.string(from: date) }

    static func day(_ date: Date, now: Date) -> String {
        if NVRTime.calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if NVRTime.calendar.isDate(date, inSameDayAs: now - 86400) { return "Yesterday" }
        return days.string(from: date)
    }
}
