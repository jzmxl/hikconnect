import Dispatch
import Foundation

/// A recording as a recorder keeps it.
struct ReolinkFile: Equatable {
    var id: String
    var name: String
    var start: Date
    var end: Date
    /// Why it was recorded.
    var reasons: Set<String> = []

    /// Reads one page of a search, leaving out files of the other quality.
    static func read(_ page: Tags, quality: Quality) -> [ReolinkFile] {
        page.all("FileInfo").compactMap { info in
            let name = (info["name"] ?? info["fileName"])?.value ?? ""
            guard let id = [info["Id"]?.value, info["id"]?.value, name].compactMap({ $0 }).first(where: { !$0.isEmpty }),
                  let start = info["startTime"]?.date, let end = info["endTime"]?.date, end > start else { return nil }
            if let type = info["streamType"]?.value, type == (quality == .full ? "subStream" : "mainStream") { return nil }
            return ReolinkFile(id: id, name: name, start: start, end: end, reasons: words((info["recordType"] ?? info["alarmType"])?.value ?? ""))
        }
    }

    static func words(_ list: String) -> Set<String> {
        Set(list.lowercased().split { $0 == "," || $0 == " " }.map(String.init))
    }

    /// What to call it when ending it: two digits for the camera, then its start.
    func stopName(channel: Int) -> String {
        let camera = String(format: "%02d", channel + 1)
        if let match = id.firstMatch(of: #/Rec\w{3}(?:_|_DST)(\d{8})_(\d{6})_/#) { return "\(camera)\(match.1)\(match.2)" }
        if name.count == 16, name.allSatisfy(\.isNumber) { return name }
        return camera + NVRTime.short(start).filter(\.isNumber)
    }

    static func list(_ inside: String) -> String {
        "<body>\n<FileInfoList version=\"1.1\">\n<FileInfo>\n\(inside.trimmingCharacters(in: .newlines))\n</FileInfo>\n</FileInfoList>\n</body>"
    }
}

extension Motion.Kind {
    init?(reolink word: String) {
        switch word {
        case "people", "face": self = .person
        case "vehicle", "nonmotorveh": self = .vehicle
        case "dog_cat": self = .animal
        case "visitor": self = .visitor
        case "package": self = .package
        case "crossline": self = .crossing
        case "intrude", "intrusion": self = .zone
        case "loitering": self = .loitering
        case "legacy": self = .left
        case "loss": self = .taken
        case "sched", "manual", "timing", "none": return nil
        default: self = .other
        }
    }
}

extension NVRTime {
    static func tags(_ name: String, _ time: Date) -> String {
        let values = zip(["year", "month", "day", "hour", "minute", "second"], parts(time)).map { "<\($0)>\($1)</\($0)>" }
        return "<\(name)>\n\(values.joined(separator: "\n"))\n</\(name)>"
    }

    static func tags(_ span: Footage) -> String { "\(tags("startTime", span.start))\n\(tags("endTime", span.end))" }
}

extension Tags {
    var date: Date? {
        let values = ["year", "month", "day", "hour", "minute", "second"].compactMap(int)
        guard values.count == 6, values[0] > 1990 else { return nil }
        return NVRTime.calendar.date(from: DateComponents(year: values[0], month: values[1], day: values[2], hour: values[3], minute: values[4], second: values[5]))
    }
}

/// Lets one through at a time, in order.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        await withCheckedContinuation { continuation in
            let isFree = lock.withLock {
                if isBusy { waiting.append(continuation) }
                defer { isBusy = true }
                return !isBusy
            }
            if isFree { continuation.resume() }
        }
    }

    func leave() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if waiting.isEmpty { isBusy = false }
            return waiting.isEmpty ? nil : waiting.removeFirst()
        }?.resume()
    }
}

/// The recordings of a Reolink recorder.
final class ReolinkFootage: FootageSource, @unchecked Sendable {
    /// Recorders differ in which of these they manage.
    fileprivate enum Way { case files, spans }

    private struct Day: Hashable {
        let channel: Int, day: Date, quality: Quality
    }

    let hasSmall = true
    fileprivate let hub: ReolinkHub
    private let gate = Gate()
    private let lock = NSLock()
    private var lists: [Day: Task<[ReolinkFile]?, Never>] = [:]
    /// Days that were over when they were listed, so nothing can be added.
    private var final: Set<Day> = []
    private var offset: TimeInterval?
    /// The rules each camera can be given, once asked.
    private var rules: [Int: Int]?
    private var _way = Way.files
    /// Seeking stays in force, and not every recorder can.
    private var _canSeek = true

    init(hub: ReolinkHub) { self.hub = hub }

    @MainActor var knownClockOffset: TimeInterval? { lock.withLock { offset } }

    fileprivate var way: Way {
        get { lock.withLock { _way } }
        set { lock.withLock { _way = newValue } }
    }

    private var canSeek: Bool {
        get { lock.withLock { _canSeek } }
        set { lock.withLock { _canSeek = newValue } }
    }

    // MARK: What there is

    func clockOffset() async -> TimeInterval? {
        guard let text = await visiting(0, { await self.hub.ask(104, about: 0) { _ in (nil, "", "") } })??.text, let clock = text.date else { return nil }
        let new = clock.timeIntervalSince(.now)
        lock.withLock { offset = new }
        return new
    }

    func footage(channel: Int, day: Date) async -> [Footage]? {
        var found = await files(channel, day, .full, again: true)
        let small = Task { await self.files(channel, day, .small, again: true) }
        if found?.isEmpty != false { found = await small.value ?? found }
        return found?.map { Footage(start: $0.start, end: $0.end) }.joined()
    }

    fileprivate func files(_ channel: Int, _ time: Date, _ quality: Quality, again: Bool = false) async -> [ReolinkFile]? {
        let key = Day(channel: channel, day: NVRTime.startOfDay(time), quality: quality)
        let task = lock.withLock {
            if !again || final.contains(key), let task = lists[key] { return task }
            if let offset, Date.now + offset > key.day + 90000 { final.insert(key) }
            let task = Task { await self.list(key) }
            lists[key] = task
            return task
        }
        let found = await task.value
        if found == nil { lock.withLock { if lists[key] == task { (lists[key], _) = (nil, final.remove(key)) } } }
        return found
    }

    /// Connects for as long as something takes. Nil if that isn't possible.
    private func visiting<T>(_ channel: Int, _ action: () async -> T) async -> T? {
        defer { hub.leave(channel) }
        guard (try? await hub.visit(channel)) != nil else { return nil }
        return await action()
    }

    private static let reasons = ["manual", "sched", "io", "md", "people", "face", "vehicle", "dog_cat", "visitor", "other", "package",
                                  "crossline", "intrusion", "loitering", "legacy", "loss"]

    /// One day at a time, because searches past midnight find nothing.
    private func list(_ day: Day) async -> [ReolinkFile]? {
        await visiting(day.channel) { () -> [ReolinkFile]? in
            if await !hub.hasUID(day.channel) { _ = await hub.ask(145, about: day.channel, patience: 2) { _ in (nil, "", "<body>\n</body>") } }
            let span = Footage(start: day.day, end: day.day + 86399), type = day.quality == .full ? "mainStream" : "subStream"
            let about = "<channelId>\(day.channel)</channelId>"
            // These are addressed to the whole recorder, or it refuses.
            guard let opened = await hub.ask(14, about: day.channel, patience: 15, {
                (nil, "", ReolinkFile.list("\($0.uid(day.channel))\n<searchAITrack>1</searchAITrack>\n\(about)\n<logicChnBitmap>255</logicChnBitmap>\n<streamType>\(type)</streamType>\n<recordType>\(Self.reasons.joined(separator: ", "))</recordType>\n\(NVRTime.tags(span))"))
            }) else { return nil }
            guard opened.code < 300, let handle = opened.text?.int("handle") else {
                hub.note("recordings search refused (\(opened.code))")
                return nil
            }
            let page: @Sendable (ReolinkSession) -> (UInt8?, String, String) = {
                (nil, "", ReolinkFile.list("\(about)\($0.uid(day.channel))\n<searchAITrack>1</searchAITrack>\n<handle>\(handle)</handle>"))
            }
            var found: [ReolinkFile] = []
            for _ in 0..<200 {
                guard let reply = await hub.ask(15, about: day.channel, page) else { return nil }
                guard reply.code < 300, let text = reply.text, !text.all("FileInfo").isEmpty else { break }
                found += ReolinkFile.read(text, quality: day.quality)
                if (text.int("bFinished") ?? text.int("finished")) == 1 { break }
            }
            _ = await hub.ask(16, about: day.channel, patience: 2, page)
            var seen: Set<String> = []
            found = found.filter { seen.insert($0.id).inserted }.sorted { $0.start < $1.start }
            hub.note("recordings of camera \(day.channel + 1) \(type): \(found.count)")
            return found
        } ?? nil
    }

    func motion(channel: Int, day: Date) async -> [Motion]? {
        let span = Footage(start: NVRTime.startOfDay(day), end: NVRTime.startOfDay(day) + 86399)
        if let found = await visiting(channel, { await moments(channel, span) }) ?? nil { return found }
        // Roughly, then, from why each file was recorded.
        return await files(channel, day, .full)?.compactMap { file in
            let kinds = Set(file.reasons.compactMap(Motion.Kind.init))
            return kinds.isEmpty ? nil : Motion(span: Footage(start: file.start, end: file.end), kinds: kinds)
        }
    }

    /// Every camera is listed at once, with a bit for each rule it can be given.
    func kinds(channel: Int) async -> Set<Motion.Kind> {
        let basic: Set<Motion.Kind> = [.other, .person, .vehicle, .animal]
        let known = lock.withLock { rules }
        var all = known
        if all == nil {
            guard let reply = await visiting(channel, { await self.hub.ask(199, about: channel) { _ in (nil, "", "") } }) ?? nil,
                  reply.code < 300, let text = reply.text else { return basic }
            all = Dictionary(text.all("item").compactMap { item in item.int("chnID").map { ($0, item.int("smartAI") ?? 0) } }, uniquingKeysWith: { first, _ in first })
            lock.withLock { rules = all }
        }
        let bits = all?[channel] ?? 0
        return basic.union([Motion.Kind.crossing, .zone, .loitering, .left, .taken].enumerated().filter { bits >> ($0.offset + 1) & 1 == 1 }.map(\.element))
    }

    /// What Reolink's app asks for, then what older recorders were seen to take.
    private static let alarms = ["md, pir, other, package, io, people, face, vehicle, dog_cat, visitor, cry, crossline, intrude, loitering, legacy, loss, answer",
                                 "md, pir, io, people, face, vehicle, dog_cat, visitor, other, package, cry, crossline, intrusion, loitering, legacy, loss"]

    private func moments(_ channel: Int, _ span: Footage) async -> [Motion]? {
        let header = "<Extension version=\"1.1\">\n<channelId>\(channel)</channelId>\n</Extension>", to = UInt8(clamping: channel + 1)
        @Sendable func body(_ inside: String) -> String { "<body>\n<findAlarmVideo version=\"1.1\">\n<channelId>\(channel)</channelId>\(inside)\n</findAlarmVideo>\n</body>" }
        var opened: Int?
        for alarms in Self.alarms where opened == nil {
            guard let reply = await hub.ask(272, about: channel, patience: 15, {
                (to, header, body("\($0.uid(channel))\n<logicChnBitmap>255</logicChnBitmap>\n<streamType>0</streamType>\n<notSearchVideo>0</notSearchVideo>\n\(NVRTime.tags(span))\n<alarmType>\(alarms)</alarmType>"))
            }) else { return nil }
            if reply.code < 300 { opened = reply.text?.int("fileHandle") }
        }
        guard let handle = opened else { return nil }
        let page = body("\n<fileHandle>\(handle)</fileHandle>")
        var found: [Motion] = []
        for _ in 0..<200 {
            guard let reply = await hub.ask(273, about: channel, { _ in (to, header, page) }), reply.code < 300, let text = reply.text else { break }
            let new = text.all("alarmVideo").compactMap { item -> Motion? in
                guard let start = item["startTime"]?.date, let end = item["endTime"]?.date else { return nil }
                let kinds = Set(ReolinkFile.words(item["alarmType"]?.value ?? "").compactMap(Motion.Kind.init))
                return kinds.isEmpty ? nil : Motion(span: Footage(start: start, end: end), kinds: kinds)
            }
            found += new
            if text.int("bFinished") != 0 || text.all("alarmVideo").isEmpty { break }
        }
        _ = await hub.ask(274, about: channel, patience: 2) { _ in (to, header, page) }
        return found
    }

    // MARK: Playing

    func replay(channel: Int, span: Footage, quality: Quality, speed: Double, queue: DispatchQueue,
                onEvent: @escaping (ReplayEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> ReplayFeed {
        ReolinkReplay(self, channel: channel, span: span, quality: quality, speed: speed, queue: queue, onEvent: onEvent, onEnd: onEnd)
    }

    /// Begins a recording once the one before has ended. Nil if it's no longer wanted.
    fileprivate func open(_ recording: ReolinkSession.Recording, at time: Date, channel: Int, quality: Quality, speed: Double, isWanted: () -> Bool,
                          onEvent: @escaping @Sendable (ReolinkHub.RecordingEvent) -> Void) async -> ReolinkHub.RecordingToken? {
        await gate.enter()
        defer { gate.leave() }
        guard isWanted() else { return nil }
        await hub.clear(channel)
        if case .file = recording, canSeek, isWanted() {
            let reply = await hub.ask(123, about: channel, patience: 2) { _ in
                (nil, "", "<body>\n<ReplaySeek version=\"1.1\">\n<channelId>\(channel)</channelId>\n<seq>\(Int(Date.now.timeIntervalSince1970))</seq>\n\(NVRTime.tags("seekTime", time))\n</ReplaySeek>\n</body>")
            }
            if let reply, reply.code >= 300 {
                canSeek = false
                hub.note("can't seek (\(reply.code))")
            }
        }
        guard isWanted() else { return nil }
        return await hub.play(recording, channel: channel, quality: quality, speed: speed, onEvent: onEvent)
    }
}

/// Plays one stretch of footage from file to file. A recorder can't be told to
/// wait, so not reading means stopping, and reading on means finding the place
/// again.
final class ReolinkReplay: ReplayFeed, @unchecked Sendable {
    let stock = 250...1200

    private enum Outcome { case stopped, waiting, over, nothing(StreamFailure), lost }

    private let footage: ReolinkFootage
    private let channel: Int, span: Footage, quality: Quality, speed: Double
    private let queue: DispatchQueue
    private let onEvent: (ReplayEvent) -> Void
    private var onEnd: ((StreamFailure) -> Void)? // the queue's
    private let lock = NSLock()
    // All of these are guarded by the lock.
    private var isStopped = false
    private var _isReading = true
    private var token: ReolinkHub.RecordingToken?
    private var place: Place
    /// Which opening of a recording is current. Some of the last one goes on
    /// arriving after it's stopped, and mustn't count as the next one's.
    private var turn = 0

    /// How far one recording has got.
    private struct Place {
        /// Where to begin.
        var from: Date
        /// Pictures after the whole one at `from` that were already passed on.
        var skip = 0
        var bounds: Footage
        var hasBegun = false
        /// The whole picture last seen, and how many came with it since.
        var key: Date?
        var since = 0
        var keyTime: UInt32 = 0
        /// Up to where pictures have come.
        var reached: Date
        /// Added to the recorder's times, if they aren't its wall clock's.
        var shift: TimeInterval = 0
        var isOver = false
        var failure: StreamFailure?
        var heardAt = ReolinkReplay.now
    }

    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    init(_ footage: ReolinkFootage, channel: Int, span: Footage, quality: Quality, speed: Double = 1, queue: DispatchQueue,
         onEvent: @escaping (ReplayEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) {
        // Going faster, some leave pictures out.
        let speed = speed == .infinity ? 1 : speed
        (self.footage, self.channel, self.span, self.quality, self.speed, self.queue) = (footage, channel, span, quality, speed, queue)
        (self.onEvent, self.onEnd) = (onEvent, onEnd)
        place = Place(from: span.start, bounds: span, reached: span.start)
    }

    var isReading: Bool {
        get { lock.withLock { _isReading } }
        set { lock.withLock { _isReading = newValue } }
    }

    func start() { Task { await self.run() } }

    func stop() {
        onEnd = nil
        let token = lock.withLock {
            isStopped = true
            return self.token
        }
        if let token { footage.hub.stop(token) }
    }

    private var isWanted: Bool { lock.withLock { !isStopped } }

    private func pass(_ event: ReplayEvent) { queue.async { if self.onEnd != nil { self.onEvent(event) } } }

    private func end(_ failure: StreamFailure) {
        queue.async {
            let onEnd = self.onEnd
            self.onEnd = nil
            onEnd?(failure)
        }
    }

    private func run() async {
        defer { footage.hub.leave(channel) }
        do { try await footage.hub.visit(channel) } catch { return end(error as? StreamFailure ?? .lost) }
        var quality = quality, hasSwitched = false, hasPlayed = false
        var file: ReolinkFile?
        while isWanted {
            guard isReading else {
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            let from = lock.withLock { place.from }
            var way = footage.way
            if file == nil {
                file = await next(from, after: nil, quality)
                // Small recordings aren't always kept.
                if file == nil, quality == .small, let other = await next(from, after: nil, .full) { (file, quality) = (other, .full) }
                if file == nil { way = .spans }
                // The last moments of a file may hold no whole picture to begin with.
                if let old = file, old.end.timeIntervalSince(from) < 3, let new = await next(from, after: old, quality), new.start < old.end + 5 { file = new }
            }
            if way == .files, let file {
                lock.withLock {
                    place.bounds = Footage(start: file.start, end: file.end)
                    if place.from < file.start { place.from = file.start }
                }
            }
            switch await play(way == .files ? file.map { .file($0) } ?? .span(span) : .span(Footage(start: from, end: span.end)), quality) {
            case .stopped: return
            case .waiting:
                hasPlayed = true
                lock.withLock {
                    guard let key = place.key else { return }
                    place = Place(from: key, skip: place.since + place.skip, bounds: place.bounds, reached: place.reached, shift: place.shift)
                }
            case .over:
                hasPlayed = true
                let reached = lock.withLock { place.reached }
                if way == .files, let old = file, let new = await next(reached + 1, after: old, quality) {
                    file = new
                    lock.withLock { place = Place(from: max(new.start, reached), bounds: span, reached: reached) }
                } else if way == .spans, reached > from + 5, reached < span.end - 5 {
                    // Some stop early. The rest is there for the asking.
                    lock.withLock { place = Place(from: reached, bounds: span, reached: reached) }
                } else {
                    return pass(.finished)
                }
            case .nothing(let failure):
                // The other way of asking may work, unless this one has.
                guard !hasPlayed, !hasSwitched, way == .files || file != nil else { return end(failure) }
                hasSwitched = true
                footage.way = way == .files ? .spans : .files
                footage.hub.note("playing \(way == .files ? "files" : "by time") didn't work")
                lock.withLock { place = Place(from: from, bounds: span, reached: from) }
            case .lost: return end(.lost)
            }
        }
    }

    /// The file playing at a time, or the next.
    private func next(_ time: Date, after old: ReolinkFile?, _ quality: Quality) async -> ReolinkFile? {
        for day in [time, time + 86400] where NVRTime.startOfDay(day) < span.end {
            if let file = await footage.files(channel, day, quality)?.first(where: { $0.end > time && $0.start < span.end && $0.id != old?.id && $0.start >= old?.start ?? .distantPast }) { return file }
        }
        return nil
    }

    private func play(_ recording: ReolinkSession.Recording, _ quality: Quality) async -> Outcome {
        let (from, turn) = lock.withLock {
            self.turn += 1
            return (place.from, self.turn)
        }
        defer { lock.withLock { self.turn += 1 } }
        let token = await footage.open(recording, at: from, channel: channel, quality: quality, speed: speed, isWanted: { isWanted }) { [weak self] event in
            switch event {
            case .frame(let frame): self?.add(frame, turn)
            case .over(let failure): self?.over(failure, turn)
            }
        }
        guard let token else { return isWanted ? .lost : .stopped }
        let isLate = lock.withLock {
            self.token = token
            place.heardAt = Self.now
            return isStopped
        }
        defer { footage.hub.stop(token) }
        if isLate { return .stopped }
        let began = Self.now
        while true {
            try? await Task.sleep(nanoseconds: 30_000_000)
            let (place, isStopped, isReading) = lock.withLock { (self.place, self.isStopped, _isReading) }
            if isStopped { return .stopped }
            if !isReading, place.hasBegun { return .waiting }
            let quiet = Self.now - place.heardAt
            if place.hasBegun {
                // Nothing says when a file has ended.
                if place.isOver { return place.failure == .lost ? .lost : .over }
                if quiet > 0.8, place.reached > place.bounds.end - 3 { return .over }
                if quiet > 5 { return .lost }
            } else {
                if place.isOver { return place.failure == .lost ? .lost : .nothing(place.failure ?? .noSuchStream) }
                // It may be running through a file it can't begin in the middle of.
                let isGettingThere = place.key != nil && quiet < 2 && place.reached.timeIntervalSince(place.bounds.start) > 4 * (Self.now - began)
                if Self.now - began > (isGettingThere ? 25 : 6) { return .nothing(.lost) }
            }
        }
    }

    // MARK: On the hub's queue

    private func over(_ failure: StreamFailure?, _ turn: Int) {
        lock.withLock { if turn == self.turn { (place.isOver, place.failure) = (true, failure) } }
    }

    private func add(_ frame: Frame, _ turn: Int) {
        var frame = frame
        let isFirst: Bool? = lock.withLock {
            guard !isStopped, turn == self.turn else { return nil }
            place.heardAt = Self.now
            if frame.isKeyframe {
                if let taken = frame.taken {
                    // Should be the wall clock's, but in case it's off by a time zone…
                    if place.key == nil, place.shift == 0, taken < place.bounds.start - 120 || taken > place.bounds.end + 120 {
                        place.shift = (place.from.timeIntervalSince(taken) / 900).rounded() * 900
                    }
                    place.key = taken + place.shift
                } else if place.key == nil {
                    place.key = place.from // no telling, so take its word
                } else {
                    place.key = place.reached
                }
                (place.since, place.keyTime) = (0, frame.time)
                frame.taken = place.key
            }
            guard let key = place.key else { return nil }
            place.since += 1
            place.reached = key + Double(frame.time &- place.keyTime) / 90000
            var isFirst = false
            if !place.hasBegun {
                // Whole pictures come every few seconds, and it begins at one nearby.
                guard frame.isKeyframe, key >= place.from - (place.skip > 0 ? 0 : 3) else { return nil }
                place.hasBegun = true
                isFirst = place.skip == 0
                if key > place.from + 0.5 { place.skip = 0 } // already past them
            }
            if place.skip > 0 {
                place.skip -= 1
                return nil
            }
            return isFirst
        }
        guard let isFirst else { return }
        if isFirst { pass(.playing) }
        pass(.frame(frame))
    }
}
