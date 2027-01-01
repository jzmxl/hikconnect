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
        /// How long there is between this camera's pictures.
        var onUsual: (TimeInterval) -> Void = { _ in }
        /// Everything there was has been shown.
        var onFinish: () -> Void = {}
        private let tape: Tape
        private let decoder = Decoder()
        private var pacer = Pacer()
        /// Set while it isn't clear what the timestamps of faster playing mean.
        private var gauge: SpeedGauge?
        /// The time between pictures, from a few of them.
        private var spacing: [TimeInterval] = []
        private var lastTime: UInt32?
        /// How many times faster than it happened the recorder was asked to send.
        let sent: Double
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

        init(start: Date, end: Date, quality: Quality, tape: Tape, isHeld: Bool, speed: Double, sent: Double, usual: TimeInterval?) {
            (self.start, self.end, self.quality, self.tape, self.isHeld, self.sent) = (start, end, quality, tape, isHeld, sent)
            mark = (start, 0)
            pacer.speed = speed
            if sent > 1 { gauge = SpeedGauge(speed: sent, usual: usual) }
        }

        func set(speed: Double) { queue.async { self.pacer.speed = speed } }

        /// Notes how often pictures come, or what the timestamps of these mean.
        private func measure(_ frame: Frame) {
            if let stretch = gauge?.add(frame.time, now: CACurrentMediaTime()) {
                gauge = nil
                if stretch != 1 {
                    log.notice("playback: timestamps are squeezed by \(stretch)")
                    pacer.stretch(by: stretch)
                    mark.elapsed *= stretch
                }
            }
            guard sent == 1, spacing.count < 25 else { return }
            if let lastTime { spacing.append(Pacer.step(from: lastTime, to: frame.time)) }
            lastTime = frame.time
            if spacing.count == 25, let usual = SpeedGauge.middle(spacing) { onUsual(usual) }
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
            measure(frame)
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
    /// What's to be shown of what moved.
    private(set) var motion: [Motion] = []
    /// Everything that was reported.
    private var reported: [Motion] = []
    /// Days with more motion on its way.
    private(set) var searching: Set<Date> = []
    /// The kinds the camera can tell apart.
    private(set) var kinds: Set<Motion.Kind> = []
    /// The kinds to show, on the timeline too, or none for everything.
    var chosen: Set<Motion.Kind> = [] { didSet { if chosen != oldValue { motion = reported.shown(only: chosen) } } }
    private(set) var isScrubbing = false
    @ObservationIgnored var onFailure: (StreamFailure) -> Void = { _ in }
    /// Playback has reached the present.
    @ObservationIgnored var onCaughtUp: () -> Void = {}
    /// The recorder doesn't send as fast as was chosen, but only this fast.
    @ObservationIgnored var onHeldBack: (Double) -> Void = { _ in }

    static let speeds = [0.5, 1, 2, 4]
    /// How many times faster than it happened.
    private(set) var speed = 1.0
    /// Goes straight from one motion to the next.
    var skipsQuiet = false

    var isActive: Bool { state != .off }

    private let source: FootageSource
    /// Played next to others (see Together): it stays at the moment it's given
    /// rather than go on to the next footage, and small pictures will do.
    private let isOneOfSeveral: Bool
    /// The part of its speed it's going at, to stay with the others.
    @ObservationIgnored private var nudged = 1.0
    /// Where it's to wait for them.
    @ObservationIgnored private var held: Date?
    @ObservationIgnored private var resumesAfterClip = false
    /// Knows better what moved, if the camera has one.
    private let watcher: SightingSource?
    private let times: PlaybackTimes
    @ObservationIgnored private var usual: TimeInterval?
    /// The motion last skipped to. It isn't left until it has been shown.
    @ObservationIgnored private var skippedTo: Date?
    /// Where and when playing at this speed began, until it has been checked.
    @ObservationIgnored private var lap: (place: Date, began: Date)?
    @ObservationIgnored private var isChecked = false
    /// The connection can't keep up with full quality.
    @ObservationIgnored private var isSlow = false
    /// A guess, until the recorder has said.
    private(set) var clockOffset = TimeInterval(TimeZone.current.secondsFromGMT()) {
        didSet {
            // Who was seen is asked elsewhere, which may have answered first.
            let by = clockOffset - oldValue
            guard abs(by) >= 1, reported.contains(where: { $0.seen != nil }) else { return }
            reported = reported.map { $0.seen == nil ? $0 : [$0].shifted(by: by)[0] }
            motion = reported.shown(only: chosen)
        }
    }
    private var known: Set<Date> = [] // days whose footage has been listed
    @ObservationIgnored private var looked: Set<Date> = [] // and whose motion has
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
    /// Small pictures from here and there, for the filmstrip
    @ObservationIgnored let shelf: FrameShelf
    @ObservationIgnored private var lastPictureAt = Date.now
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var watchdog: Timer?
    @ObservationIgnored private let views = NSHashTable<AnyObject>.weakObjects()

    init(id: Int, channel: Int, source: FootageSource, watcher: SightingSource? = nil, times: PlaybackTimes, isOneOfSeveral: Bool = false) {
        (self.id, self.channel, self.source, self.watcher, self.times, self.isOneOfSeveral) = (id, channel, source, watcher, times, isOneOfSeveral)
        shelf = FrameShelf(channel: channel, source: source)
        // The next camera is asked for the same moment before the clock is asked again.
        if let offset = source.knownClockOffset { clockOffset = offset }
    }

    /// The time on the NVR's clock.
    var now: Date { Date.now + clockOffset }

    /// When the picture being shown was really taken, by the phone's clock.
    var takenAt: Date { position - clockOffset }

    /// Its own time for a moment by the phone's clock, and the other way round.
    func time(of moment: Date) -> Date { moment + clockOffset }
    func moment(of time: Date) -> Date { time - clockOffset }

    func learnClock() async { if let offset = await source.clockOffset() { clockOffset = offset } }

    func attach(_ view: PictureView) {
        guard !views.contains(view) else { return }
        views.add(view)
        if let picture { view.show(picture) }
    }

    func detach(_ view: PictureView) { views.remove(view) }

    // MARK: Next to others

    /// Shows the picture from a time, and waits there.
    func hold(at time: Date) {
        let isThere = isScrubbing && attemptHasPicture && attempt.map { abs($0.start.timeIntervalSince(time)) <= 1 } == true
        held = time
        guard !isThere else { return }
        pause() // what it's showing isn't from there
        scrub(to: time)
    }

    /// Whether it can go from there, or never will.
    var isReady: Bool {
        switch state {
        case .nothing, .failed: return true
        default: return attemptHasPicture && held.flatMap { held in attempt.map { abs($0.start.timeIntervalSince(held)) <= 1 } } == true
        }
    }

    var isBusy: Bool { state == .loading || state == .playing }

    /// As far as is known.
    func hasFootage(at time: Date) -> Bool { playable(time).map { $0.start <= time + 1 } ?? false }

    /// Lets the others catch up a little.
    func nudge(_ part: Double) {
        guard abs(part - nudged) > 0.03 else { return }
        nudged = part
        attempt?.set(speed: speed * part)
    }

    // MARK: Copying

    /// A video of just this. Recorders play back little at once, so this stops
    /// until `clipClosed`.
    func clip(of motion: Motion, camera: String) -> Clip {
        resumesAfterClip = isBusy
        pause()
        return Clip(of: motion, camera: camera, source: source, channel: channel, now: now, clockOffset: clockOffset)
    }

    func clipClosed() {
        if resumesAfterClip, state == .paused { resume() }
        resumesAfterClip = false
    }

    /// What was moving at the moment being shown.
    var moving: Motion? {
        guard isActive else { return nil }
        return motion.last { ($0.span.start - 4...$0.span.end + 4).contains(position) }
    }

    /// Whether single pictures can be had from anywhere in it
    var canLapse: Bool { source.canPeek }

    /// One picture for every quarter of an hour that was recorded.
    func lapse(of day: Date) -> Lapse? {
        guard canLapse else { return nil }
        let start = NVRTime.startOfDay(day), latest = now - 60
        var times: [Date] = []
        for part in 0..<96 {
            let time: Date = start.addingTimeInterval(Double(part) * 900 + 450), end = time.addingTimeInterval(5)
            if time < latest, footage.contains(where: { $0.start <= time && end < $0.end }) { times.append(time) }
        }
        return Lapse(source: source, channel: channel, times: times)
    }

    // MARK: What there is

    func prepare() async {
        await learnClock()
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
        // Someone else is asked, so it needn't wait for the recorder.
        let seen = Task { await seek(day) }
        let found = await source.footage(channel: channel, day: day)
        times.add("camera \(channel) list: \(found.map { "\($0.count) stretches" } ?? "none") after \(Self.seconds(since: began))")
        guard let found else { return }
        footage = (footage + found).joined()
        known.insert(day)
        // Extra, so it never holds up playing. An NVR that can't tell motion
        // apart may answer with everything, which says nothing.
        Task {
            if await seen.value { return }
            searching.insert(day)
            defer { searching.remove(day) }
            while state == .loading || isScrubbing { try? await Task.sleep(for: .seconds(0.5)) }
            // A recorder may be slow to say, which needn't hold up the rest.
            if watcher == nil, kinds.isEmpty { Task { kinds = await source.kinds(channel: channel) } }
            for await moved in source.motion(channel: channel, day: day, since: nil) where moved.joined().map(\.span).length < found.length * 0.95 {
                // It may have been asked about again meanwhile, and have answered.
                guard !reported.contains(where: { $0.seen != nil && NVRTime.startOfDay($0.span.start) == day }) else { return }
                replaceMotion(of: day, with: moved)
            }
        }
    }

    /// Fills in a day from who and what was recognised. If that's nothing, or
    /// there's no telling, it's left to what the recorder says moved.
    private func seek(_ day: Date) async -> Bool {
        let offset = clockOffset
        guard let watcher, let found = await watcher.sightings(from: day - offset, to: day + 86400 - offset), !found.isEmpty else { return false }
        // If the clock was learned meanwhile, that was another day.
        guard abs(clockOffset - offset) < 1 else { return await seek(day) }
        replaceMotion(of: day, with: found.motion(clockOffset: offset, now: now))
        return true
    }

    /// Asking again gives the same again, or more.
    private func replaceMotion(of day: Date, with new: [Motion]) {
        looked.insert(day)
        // One that began before midnight comes with the day before.
        let today = day..<day + 86400
        reported = reported.filter { !today.contains($0.span.start) } + new.filter { today.contains($0.span.start) }
        motion = reported.shown(only: chosen)
    }

    /// Someone may have come since the day was listed.
    func lookAgain() async { _ = await seek(NVRTime.startOfDay(now)) }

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

    /// How much faster than it happened to ask the recorder for. Playing it slowly
    /// only takes leaving it waiting.
    private var sent: Double { isScrubbing ? 1 : max(1, speed) }

    func set(speed new: Double) {
        guard new != speed else { return }
        speed = new
        (lap, isChecked) = (nil, false)
        guard let attempt, !isScrubbing else { return }
        if attempt.sent == sent, attempt.quality == quality { attempt.set(speed: new) } else { open(position) }
    }

    /// Takes over how the camera before was being looked through.
    func follow(_ other: Playback) { (speed, skipsQuiet) = (other.speed, other.skipsQuiet) }

    func settleDown() { (speed, skipsQuiet) = (1, false) }

    /// Plays from a moment by the phone's clock.
    func play(at moment: Date) {
        begin()
        close()
        (state, position) = (.loading, moment + clockOffset)
        Task {
            if let offset = await source.clockOffset() { clockOffset = offset }
            guard isActive, attempt == nil, !isScrubbing else { return }
            play(from: moment + clockOffset)
        }
    }

    /// Plays from a time.
    func play(from time: Date) {
        let target = min(time, now)
        let wasScrubbing = isScrubbing
        log.notice("channel \(self.channel) playback: play from \(NVRTime.short(target), privacy: .public)")
        isScrubbing = false
        (retries, skippedTo) = (0, nil)
        begin()
        // Where the timeline stopped is usually open already. Opening it again
        // would take as long again. A point on the timeline is 15 seconds.
        if wasScrubbing, let attempt, attempt.quality == quality, attempt.sent == sent, abs(attempt.start.timeIntervalSince(target)) <= 15 {
            next = nil
            position = attempt.start
            lastPictureAt = .now
            state = attemptHasPicture ? .playing : .loading
            attempt.set(speed: speed)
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
        return found.map { $0.span.start - Double(Taste.now.leadIn) }
    }

    func motion(on day: Date) -> [Motion] {
        motion.filter { NVRTime.startOfDay($0.span.start) == NVRTime.startOfDay(day) }
    }

    /// The kinds there are to choose from on a day.
    func choices(on day: Date) -> Set<Motion.Kind> {
        reported.filter { NVRTime.startOfDay($0.span.start) == NVRTime.startOfDay(day) }.reduce(into: kinds.union(chosen)) { $0.formUnion($1.kinds) }
    }

    /// Makes sure a day's footage and motion are on their way.
    func look(at day: Date) async {
        let day = NVRTime.startOfDay(day), isListed = listing[day] != nil
        await list(dayOf: day)
        if isListed, await !seek(day), day == NVRTime.startOfDay(now) { await lookForNews() }
    }

    /// Adds what has moved since today was looked at.
    private func lookForNews() async {
        let day = NVRTime.startOfDay(now), old = reported.filter { NVRTime.startOfDay($0.span.start) == day }
        guard looked.contains(day), !searching.contains(day), let last = old.map(\.span.start).max(), !old.contains(where: { $0.seen != nil }) else { return }
        searching.insert(day)
        defer { searching.remove(day) }
        for await new in source.motion(channel: channel, day: day, since: last - 600) where !new.isEmpty {
            replaceMotion(of: day, with: Array(Set(old).union(new)))
        }
    }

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
    /// So is playing it very fast.
    private var quality: Quality { source.hasSmall && (isScrubbing || isOneOfSeveral || isSlow || speed > 2) ? .small : .full }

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
        guard let stretch = playable(time), !isScrubbing || stretch.start == time, !isOneOfSeveral || stretch.start <= time + 1 else {
            state = .nothing
            return
        }
        if !isScrubbing { position = stretch.start }
        state = .loading
        attemptHasPicture = false
        (lap, nudged) = (nil, 1)
        lastPictureAt = .now
        lastOpenedAt = .now
        log.notice("channel \(self.channel) playback: opening \(NVRTime.short(stretch.start), privacy: .public)\(self.isScrubbing ? " to look" : "", privacy: .public)")
        let attempt = Attempt(start: stretch.start, end: stretch.end, quality: quality, tape: tape, isHeld: isScrubbing,
                              speed: isScrubbing ? 1 : speed, sent: sent, usual: usual)
        self.attempt = attempt
        let onMain = { [weak self, weak attempt] (action: @escaping @MainActor (Playback) -> Void) in
            DispatchQueue.main.async {
                guard let self, let attempt, self.attempt === attempt else { return }
                action(self)
            }
        }
        attempt.onPicture = { picture, taken, steps in onMain { $0.arrived(picture, from: taken, after: steps) } }
        attempt.onUsual = { usual in onMain { $0.usual = usual } }
        attempt.onFinish = {
            onMain {
                if !$0.isScrubbing, let attempt = $0.attempt { $0.finished(attempt) } else if !$0.attemptHasPicture { $0.ended(.noSuchStream) }
            }
        }
        let feed = source.replay(
            channel: channel, span: stretch, quality: attempt.quality, speed: attempt.sent, queue: attempt.queue,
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
        shelf.keep(picture, from: time)
        for case let view as PictureView in views.allObjects { view.show(picture) }
        if !hasPicture { hasPicture = true }
        if state != .playing { state = .playing }
        if isScrubbing {
            // It stays on this picture until the timeline moves on or is let go.
            openNext()
            return
        }
        retries = 0
        if abs(time.timeIntervalSince(position)) >= 0.25 * max(1, speed) { position = time }
        checkSpeed()
        skipQuiet()
    }

    /// Says so once if it's going much slower than chosen.
    private func checkSpeed() {
        guard speed > 1, !isChecked else { return }
        guard let lap else { return self.lap = (position, .now) }
        let took = Date.now.timeIntervalSince(lap.began)
        guard took > 6 else { return }
        isChecked = true
        let real = position.timeIntervalSince(lap.place) / took
        log.notice("channel \(self.channel) playback: \(real) times as fast, for \(self.speed)")
        times.add("camera \(channel): \(String(format: "%.1f", real)) times as fast, asked for \(Int(speed))")
        if real > 0, real < speed * 0.75 { onHeldBack(real) }
    }

    private func skipQuiet() {
        guard skipsQuiet, !motion.isEmpty, motion.isQuiet(at: position), skippedTo.map({ position > $0 }) ?? true else { return }
        if let next = motion.next(after: position)?.span.start {
            play(from: next - Double(Taste.now.leadIn))
            skippedTo = next
        } else if looked.contains(NVRTime.startOfDay(now)) {
            onCaughtUp()
        }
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
        if failure == .noSuchStream, !isOneOfSeveral, let after = footage.covering(orAfter: position), after.start > position {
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
    /// Whether it's 13:00 or 1 PM
    static var clock = ClockStyle.phone { didSet { if clock != oldValue { made = [:] } } }
    private static var made: [String: DateFormatter] = [:]

    private static func formatter(_ template: String, isHere: Bool = false) -> DateFormatter {
        let key = isHere ? template + "here" : template
        if let formatter = made[key] { return formatter }
        let formatter = DateFormatter()
        formatter.calendar = NVRTime.calendar
        formatter.timeZone = isHere ? .current : NVRTime.zone
        // "j" is whichever the phone is set to.
        let hours = clock == .phone ? "j" : clock == .twelve ? "ha" : "HH"
        formatter.setLocalizedDateFormatFromTemplate(template.replacingOccurrences(of: "j", with: hours))
        made[key] = formatter
        return formatter
    }

    static func time(_ date: Date) -> String { formatter("jmmss").string(from: date) }
    /// Only the hour.
    static func hour(_ date: Date) -> String { formatter("j").string(from: date) }
    static func number(ofDay date: Date) -> String { formatter("d").string(from: date) }
    static func weekday(_ date: Date) -> String { formatter("EEE").string(from: date) }
    static func short(_ date: Date) -> String { formatter("jmm").string(from: date) }
    /// By the phone's clock, for times that aren't a recorder's
    static func here(_ date: Date, seconds: Bool = false) -> String { formatter(seconds ? "jmmss" : "jmm", isHere: true).string(from: date) }
    static func today(_ date: Date) -> String { formatter("EEEEdMMMM", isHere: true).string(from: date) }

    /// Without the seconds, and with the day if it isn't today.
    static func brief(_ date: Date, now: Date) -> String {
        NVRTime.calendar.isDate(date, inSameDayAs: now) ? short(date) : weekday(date) + " " + short(date)
    }

    static func day(_ date: Date, now: Date) -> String {
        if NVRTime.calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if NVRTime.calendar.isDate(date, inSameDayAs: now - 86400) { return "Yesterday" }
        return formatter("EEEdMMM").string(from: date)
    }
}
