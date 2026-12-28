import Observation
import QuartzCore
import UIKit

/// How long playback has been taking, for working out what's slow.
@MainActor final class PlaybackTimes {
    private(set) var lines: [String] = []

    func add(_ text: String) {
        lines.append(text)
        if lines.count > 60 { lines.removeFirst() }
    }
}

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
        let quality: Quality
        let queue = DispatchQueue(label: "playback", qos: .userInteractive)
        var feed: ReplayFeed?
        /// With when it was taken, and how long getting this far took, step by step.
        var onPicture: (CVPixelBuffer, Date, String) -> Void = { _, _, _ in }
        /// Everything there was has been shown.
        var onFinish: () -> Void = {}
        private let tape: Tape
        private let decoder = Decoder()
        private var pacer = Pacer()
        /// Where the footage's own clock was last read, and how much had played.
        private var mark: (time: Date, elapsed: TimeInterval)
        private var frames: [Frame] = []
        private var size = 0
        private var isWaiting = false
        private var isStopped = false
        private var isLast = false
        /// Stays on its first picture until let go, leaving the rest with the NVR.
        private var isHeld: Bool
        private let openedAt = CACurrentMediaTime()
        private var steps = ""

        init(start: Date, end: Date, quality: Quality, tape: Tape, isHeld: Bool) {
            (self.start, self.end, self.quality, self.tape, self.isHeld) = (start, end, quality, tape, isHeld)
            mark = (start, 0)
        }

        func handle(_ event: ReplayEvent) {
            switch event {
            case .playing: note("started")
            case .frame(let frame): add(frame)
            case .finished:
                isLast = true
                if frames.isEmpty, !isStopped { onFinish() }
            }
        }

        private func note(_ step: String) { steps += String(format: "%@ %.1f, ", step, CACurrentMediaTime() - openedAt) }

        func letGo() {
            queue.async {
                guard self.isHeld else { return }
                self.isHeld = false
                self.feed?.isReading = true
                self.showNext()
            }
        }

        func stop() {
            queue.async {
                self.isStopped = true
                self.frames = []
                self.feed?.stop()
            }
        }

        private func add(_ frame: Frame) {
            frames.append(frame)
            size += frame.data.count
            // It may come faster than real time. Leave the rest with the NVR.
            if let feed, frames.count >= feed.stock.upperBound || size > 48_000_000 { feed.isReading = false }
            showNext()
        }

        private func showNext() {
            guard !isWaiting, !isStopped, let frame = frames.first else { return }
            let now = CACurrentMediaTime()
            let wait = pacer.due(frame.time, now: now) - now
            // Recordings may have gaps, so go by their own clock where there is one.
            if let taken = frame.taken, abs(taken.timeIntervalSince(mark.time + (pacer.elapsed - mark.elapsed))) > 1.5 { mark = (taken, pacer.elapsed) }
            let taken = mark.time + (pacer.elapsed - mark.elapsed)
            isWaiting = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, !self.isStopped else { return }
                self.isWaiting = false
                self.frames.removeFirst()
                self.size -= frame.data.count
                if let feed = self.feed, self.frames.count < feed.stock.lowerBound, self.size < 24_000_000 { feed.isReading = true }
                if let picture = self.decoder.decode(frame) {
                    self.tape.add(frame)
                    self.onPicture(picture, taken, self.steps)
                    if self.isHeld {
                        self.feed?.isReading = false
                        return
                    }
                }
                if self.isLast, self.frames.isEmpty { return self.onFinish() }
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
    private(set) var motion: [Motion] = []
    private(set) var isScrubbing = false
    @ObservationIgnored var onFailure: (StreamFailure) -> Void = { _ in }
    /// Playback has reached the present.
    @ObservationIgnored var onCaughtUp: () -> Void = {}

    var isActive: Bool { state != .off }

    private let source: FootageSource
    private let times: PlaybackTimes
    /// The connection can't keep up with full quality.
    @ObservationIgnored private var isSlow = false
    private var clockOffset = TimeInterval(TimeZone.current.secondsFromGMT())
    private var known: Set<Date> = [] // days whose footage has been listed
    @ObservationIgnored private var listing: [Date: Task<Void, Never>] = [:] // an NVR that refuses isn't asked again
    /// Where playing began before knowing whether there's footage there.
    @ObservationIgnored private var unsure: Date?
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

    init(id: Int, channel: Int, source: FootageSource, times: PlaybackTimes) {
        (self.id, self.channel, self.source, self.times) = (id, channel, source, times)
        // The next camera is asked for the same moment before the clock is asked again.
        if let offset = source.knownClockOffset { clockOffset = offset }
    }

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
        if let offset = await source.clockOffset() { clockOffset = offset }
        await list(dayOf: now)
        await list(dayOf: now - 86400)
    }

    private func list(dayOf time: Date, again: Bool = false) async {
        let day = NVRTime.startOfDay(time)
        guard day <= now else { return }
        if let task = listing[day], !again { return await task.value }
        let task = Task { await fetch(day) }
        listing[day] = task
        await task.value
    }

    private func fetch(_ day: Date) async {
        let began = Date.now
        let found = await source.footage(channel: channel, day: day)
        times.add("camera \(channel) list: \(found.map { "\($0.count) stretches" } ?? "none") after \(Self.seconds(since: began))")
        guard let found else { return }
        footage = (footage + found).joined()
        known.insert(day)
        // Extra, so it never holds up playing. An NVR that can't tell motion
        // apart may answer with everything, which says nothing.
        Task {
            while state == .loading || isScrubbing { try? await Task.sleep(for: .seconds(0.5)) }
            guard let moved = await source.motion(channel: channel, day: day)?.joined(),
                  moved.map(\.span).length < found.length * 0.95 else { return }
            // Asking again gives the same again, or more.
            motion = (motion.filter { !(day..<day + 86400).contains($0.span.start) } + moved).sorted { $0.span.start < $1.span.start }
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
        unsure = nil
        begin()
        position = min(time, now)
        if listing[NVRTime.startOfDay(time)] == nil { Task { await list(dayOf: time) } }
        next = position
        openNext()
        // Once it rests somewhere, that's the place to have ready, not one
        // passed on the way.
        let place = position
        Task {
            try? await Task.sleep(for: .seconds(0.2))
            guard isScrubbing, next == place, let attempt, !attemptHasPicture, attempt.start != place else { return }
            open(place)
        }
    }

    /// Opens the latest place asked for, once the one before has shown a picture
    /// and a moment has passed. Each is a new connection, and an NVR allows few.
    private func openNext() {
        guard isScrubbing, let next, attempt == nil || attemptHasPicture, attempt?.start != next else { return }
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
        let target = min(time, now)
        let wasScrubbing = isScrubbing
        log.notice("channel \(self.channel) playback: play from \(NVRTime.short(target), privacy: .public)")
        isScrubbing = false
        retries = 0
        begin()
        // Where the timeline stopped is usually open already. Opening it again
        // would take as long again. A point on the timeline is 15 seconds.
        if wasScrubbing, let attempt, attempt.quality == quality, abs(attempt.start.timeIntervalSince(target)) <= 15 {
            next = nil
            position = attempt.start
            lastPictureAt = .now
            state = attemptHasPicture ? .playing : .loading
            attempt.letGo()
            Task { await list(dayOf: target + 86400) }
            return
        }
        position = target
        open(target)
        // Listing a day can take an NVR seconds, so it doesn't wait for that.
        unsure = known.contains(NVRTime.startOfDay(target)) ? nil : target
        Task {
            await list(dayOf: target)
            settle(target)
            await list(dayOf: target + 86400)
        }
    }

    /// Where to go for the motion before or after what's showing.
    func motion(_ isNext: Bool) -> Date? {
        let found = isNext ? motion.next(after: position) : motion.previous(before: position)
        // A little before, to see how it began.
        return found.map { $0.span.start - 3 }
    }

    func motion(on day: Date) -> [Motion] {
        motion.filter { NVRTime.startOfDay($0.span.start) == NVRTime.startOfDay(day) }
    }

    /// Makes sure a day's footage and motion are on their way.
    func look(at day: Date) async { await list(dayOf: day) }

    /// Now that the day's footage is known, moves on if there was none at the
    /// place chosen.
    private func settle(_ target: Date) {
        guard unsure == target else { return }
        unsure = nil
        let isKnown = known.contains(NVRTime.startOfDay(target))
        if attempt == nil, state == .loading {
            if isKnown { open(target) } else { fail(.noSuchStream) }
        } else if isKnown, attempt?.start == target, let found = footage.covering(orAfter: target), found.start > target {
            open(target)
        }
    }

    /// Looking for a place is quicker in small pictures.
    private var quality: Quality { source.hasSmall && (isScrubbing || isSlow) ? .small : .full }

    private func fail(_ failure: StreamFailure) {
        state = failure == .noSuchStream ? .nothing : .failed(failure)
        onFailure(failure)
    }

    private static func seconds(since time: Date) -> String { String(format: "%.1f s", Date.now.timeIntervalSince(time)) }

    func pause() {
        guard isActive else { return }
        isScrubbing = false
        unsure = nil
        close()
        state = .paused
    }

    func resume() { play(from: position) }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        close()
        isScrubbing = false
        unsure = nil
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
        log.notice("channel \(self.channel) playback: opening \(NVRTime.short(stretch.start), privacy: .public)\(self.isScrubbing ? " to look" : "", privacy: .public)")
        let attempt = Attempt(start: stretch.start, end: stretch.end, quality: quality, tape: tape, isHeld: isScrubbing)
        self.attempt = attempt
        let onMain = { [weak self, weak attempt] (action: @escaping @MainActor (Playback) -> Void) in
            DispatchQueue.main.async {
                guard let self, let attempt, self.attempt === attempt else { return }
                action(self)
            }
        }
        attempt.onPicture = { picture, taken, steps in onMain { $0.arrived(picture, from: taken, after: steps) } }
        attempt.onFinish = {
            onMain {
                if !$0.isScrubbing, let attempt = $0.attempt { $0.finished(attempt) } else if !$0.attemptHasPicture { $0.ended(.noSuchStream) }
            }
        }
        let feed = source.replay(
            channel: channel, span: stretch, quality: attempt.quality, queue: attempt.queue,
            onEvent: { [weak attempt] in attempt?.handle($0) },
            onEnd: { failure in onMain { $0.ended(failure) } })
        attempt.queue.async {
            attempt.feed = feed
            feed.start()
        }
    }

    private func arrived(_ picture: CVPixelBuffer, from time: Date, after steps: String) {
        guard attempt != nil else { return }
        if !attemptHasPicture {
            times.add("camera \(channel)\(isScrubbing ? " looking" : ""): \(steps)picture after \(Self.seconds(since: lastOpenedAt))")
            log.notice("channel \(self.channel) playback: first picture after \(Int(Date.now.timeIntervalSince(self.lastPictureAt) * 1000)) ms")
        }
        attemptHasPicture = true
        lastPictureAt = .now
        self.picture = picture
        for case let view as PictureView in views.allObjects { view.show(picture) }
        if !hasPicture { hasPicture = true }
        if state != .playing { state = .playing }
        if isScrubbing {
            // It stays on this picture until the timeline moves on or is let go.
            openNext()
            return
        }
        retries = 0
        if abs(time.timeIntervalSince(position)) >= 0.25 { position = time }
    }

    private func check() {
        guard let attempt, state == .loading || state == .playing else { return }
        let quiet = Date.now.timeIntervalSince(lastPictureAt)
        if isScrubbing {
            if !attemptHasPicture, quiet > (source.hasSmall ? 10 : 4) { ended(.lost) }
            return
        }
        // Not exact: footage starts at the nearest whole picture.
        if attemptHasPicture, attempt.end.timeIntervalSince(position) < 10, quiet > 2 {
            finished(attempt)
        } else if quiet > (attemptHasPicture ? 5 : source.hasSmall ? 14 : 12) {
            ended(.lost)
        }
    }

    /// Reached the end of a stretch: carry on with whatever follows it.
    private func finished(_ attempt: Attempt) {
        close()
        state = .loading
        // Only the last hour's list can be out of date.
        if attempt.end < now - 3600, known.contains(NVRTime.startOfDay(attempt.end)), footage.covering(orAfter: attempt.end) != nil {
            open(attempt.end)
            Task { await list(dayOf: attempt.end + 86400) }
            return
        }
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
        times.add("camera \(channel): \(failure) after \(Self.seconds(since: lastOpenedAt))")
        if failure == .badLogin { loginRejected = true }
        if isScrubbing, !loginRejected {
            let next = next
            close()
            self.next = next
            if next == nil, !attemptHasPicture { state = failure == .noSuchStream ? .nothing : .failed(failure) }
            return openNext()
        }
        if attemptHasPicture, attempt.end.timeIntervalSince(position) < 10 { return finished(attempt) }
        close()
        // Better a small picture than none.
        if failure == .lost, source.hasSmall, !isSlow, !isScrubbing {
            isSlow = true
            return open(position)
        }
        // The list of footage may have arrived since.
        if failure == .noSuchStream, let after = footage.covering(orAfter: position), after.start > position {
            return open(after.start)
        }
        if failure == .noSuchStream, unsure != nil {
            state = .loading // the list will tell
            return
        }
        // An NVR can take a moment to free the connection before this one.
        if failure == .lost || failure == .refused, retries < 3 {
            let wait = [0.3, 0.7, 1.5][retries]
            retries += 1
            state = .loading
            let time = position
            Task {
                try? await Task.sleep(for: .seconds(wait))
                guard self.attempt == nil, state == .loading, !isScrubbing, position == time else { return }
                open(time)
            }
            return
        }
        fail(failure)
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
