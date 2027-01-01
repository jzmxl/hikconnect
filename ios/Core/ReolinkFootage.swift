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
    /// What each camera can tell apart, once asked.
    private var kinds: [Int: Set<Motion.Kind>] = [:]
    /// What each day was searched for already, and until when.
    private var looked: [Day: (motion: Set<Motion>, until: Date)] = [:]
    /// How the searches for motion went, by camera and step, for working out
    /// what went wrong.
    private var reports: [(step: String, text: String)] = []
    /// How many pages are asked for at once.
    private var window = 4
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

    /// Lines and zones first, for the whole day, because they're few and matter
    /// most. Then the rest, a few hours at a time from the latest back: a busy
    /// day has thousands, which take a while to come.
    func motion(channel: Int, day: Date, since: Date?) -> AsyncStream<[Motion]> {
        AsyncStream { continuation in
            let task = Task {
                let day = NVRTime.startOfDay(day), key = Day(channel: channel, day: day, quality: .full), since = since ?? .distantPast
                var offset = self.lock.withLock { self.offset }
                if offset == nil { offset = await self.clockOffset() }
                let now = offset.map { Date.now + $0 } ?? .distantPast
                // What was found before needn't be looked for again.
                let old = self.lock.withLock { self.looked[key] }, known = old?.motion ?? []
                func tell(_ found: Set<Motion>) { continuation.yield(found.filter { $0.span.end >= since }.sorted { $0.span.start < $1.span.start }) }
                if !known.isEmpty { tell(known) }
                if old.map({ $0.until < day + 86400 }) ?? true {
                    let from = max(since, (old?.until ?? .distantPast) - 600)
                    let all = await self.visiting(channel) { await self.look(channel, day, from) { tell(known.union($0)) } } ?? nil
                    if let all, old != nil || since <= day, !Task.isCancelled { self.lock.withLock { self.looked[key] = (known.union(all), now) } }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// How the searches went.
    var report: [String] { lock.withLock { reports.map { "\($0.step): \($0.text)" } } }

    private func note(_ step: String, _ text: String) {
        lock.withLock {
            if let i = reports.firstIndex(where: { $0.step == step }) { reports[i].text = text } else { reports.append((step, text)) }
            if reports.count > 40 { reports.removeFirst() }
        }
    }

    /// All there is in the end, or nil if the recorder won't say.
    private func look(_ channel: Int, _ day: Date, _ since: Date, _ onFound: ([Motion]) -> Void) async -> [Motion]? {
        var found: Set<Motion> = [], lines: Set<Motion> = [], words: [String: Int] = [:]
        var habits = Habits()
        habits.window = lock.withLock { window }
        defer { lock.withLock { window = habits.window } }
        var isPossible = false
        let began = Date.now
        var told = Date.distantPast

        // Every recording says why it was made, though not when in it that was.
        // One that began earlier may be for something from before.
        let files = (await files(channel, day, .full) ?? []).filter { $0.start >= max(day, since) }
        func reasons(_ file: ReolinkFile) -> Set<Motion.Kind> { Set(file.reasons.compactMap(Motion.Kind.init)) }
        let ruled = files.filter { !reasons($0).isDisjoint(with: Motion.Kind.rules) }
        /// What recordings were made for that hasn't been found in them.
        func missing() -> [Motion] {
            let all = found.union(lines).filter { !$0.kinds.isDisjoint(with: Motion.Kind.rules) }
            return ruled.compactMap { file in
                var kinds = reasons(file).intersection(Motion.Kind.rules)
                for one in all where one.span.end >= file.start && one.span.start <= file.end { kinds.subtract(one.kinds) }
                return kinds.isEmpty ? nil : Motion(span: Footage(start: file.start, end: file.end), kinds: kinds)
            }
        }
        func tell(_ more: [Motion] = []) {
            told = .now
            // A short recording is as good as the moment itself until that's known.
            let more = more.isEmpty ? missing().filter { $0.span.end.timeIntervalSince($0.span.start) <= 300 } : more
            let all = Array(found.union(lines)) + more
            if !all.isEmpty { onFound(all.sorted { $0.span.start < $1.span.start }) }
        }
        /// Whether the recorder answers, in one of the ways.
        func add(_ span: Footage, _ ways: [Asking], isSure: Bool = true) async -> Bool {
            for way in ways where !Task.isCancelled {
                let count = found.count
                let answers = await moments(channel, span, way, isSure, &habits) { new, reasons in
                    found.formUnion(new)
                    for reason in reasons { words[reason, default: 0] += 1 }
                    // Often enough to watch, without sorting thousands for every page
                    if !new.isEmpty, Date.now.timeIntervalSince(told) > 0.5 { tell() }
                }
                if answers { isPossible = true }
                if answers, !isSure || found.count > count { return true }
            }
            return false
        }
        let now = lock.withLock { offset }.map { Date.now + $0 } ?? day + 86400
        /// A few hours at a time, from the latest back.
        func addDay(_ ways: [Asking], _ step: String) async {
            for hour in stride(from: 21.0, through: 0, by: -3) where day + hour * 3600 <= now && day + (hour + 3) * 3600 > since && !Task.isCancelled {
                let answers = await add(Footage(start: max(day + hour * 3600, since), end: day + (hour + 3) * 3600 - 1), ways, isSure: false)
                note(step + ", from \(Int(hour)):00")
                if !answers, !isPossible { break }
            }
            tell()
        }
        func list(_ words: [String: Int]) -> String { words.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") }
        func note(_ step: String) {
            self.note("motion of camera \(channel + 1) \(NVRTime.short(day).prefix(8)), \(step.prefix { $0 != "," })", "\(step.drop { $0 != "," }.dropFirst(2)) \(isPossible ? "\(found.count), \(list(words))" : "won't say") after \(habits) in \(Int(Date.now.timeIntervalSince(began))) s")
        }

        tell()
        let asked = Date.now
        _ = await hub.ask(104, about: channel) { _ in (nil, "", "") }
        self.note("camera \(channel + 1) answers", "after \(Int(Date.now.timeIntervalSince(asked) * 1000)) ms")
        self.note("why camera \(channel + 1) recorded", "\(files.count) for \(list(Dictionary(files.flatMap(\.reasons).map { ($0, 1) }, uniquingKeysWith: +)))")
        // Lines first: where the recorder says there were some, or else everywhere.
        let crossed = ruled.filter { reasons($0).contains(.crossing) }
        for file in crossed.reversed().prefix(60) where !Task.isCancelled {
            _ = await add(Footage(start: file.start, end: file.end), Asking.lines)
            if !isPossible { break }
        }
        if crossed.isEmpty { await addDay(Asking.lines, "lines") }
        tell()
        note("lines")
        if isPossible || crossed.isEmpty {
            (words, lines, found) = ([:], found, [])
            await addAll()
            // It tells of the rules among the rest if it told of those lines again.
            let tellsAll = !lines.isEmpty && lines.isSubset(of: found)
            note("all")
            if isPossible, !tellsAll { await addDay(Asking.rules, "rules"); note("rules") }
        }
        guard !Task.isCancelled else { return nil }
        // Looking only there may still find when.
        for one in missing().reversed().prefix(isPossible ? 40 : 0) where !Task.isCancelled {
            for (kind, ways) in [(Motion.Kind.crossing, Asking.lines), (.zone, Asking.zones), (.loitering, Asking.loiterers)] where one.kinds.contains(kind) {
                _ = await add(one.span, ways)
            }
        }
        guard !Task.isCancelled else { return nil }
        note("end")
        // It's all there is if the recorder won't say, or leaves out the rules.
        let rest = isPossible ? missing() : files.filter { !reasons($0).isEmpty }.map { Motion(span: Footage(start: $0.start, end: $0.end), kinds: reasons($0)) }
        tell(rest)
        return isPossible ? Array(found.union(lines)) + rest : nil

        func addAll() async {
            await addDay([Asking.all[0]], "all")
            if found.isEmpty, !files.isEmpty { await addDay([Asking.all[1]], "all") }
        }
    }

    /// Every camera is listed at once, with a bit for each rule it can be given.
    /// One that isn't listed as able is asked about the rule itself, and it's
    /// offered if there's no telling.
    func kinds(channel: Int) async -> Set<Motion.Kind> {
        if let known = lock.withLock({ kinds[channel] }) { return known }
        let header = "<Extension version=\"1.1\">\n<channelId>\(channel)</channelId>\n</Extension>", to = UInt8(clamping: channel + 1)
        let found = await visiting(channel) { () -> Set<Motion.Kind> in
            let listed = await hub.ask(199, about: channel) { _ in (nil, "", "") }?.text?.all("item").first { $0.int("chnID") == channel }?.int("smartAI")
            var found: Set<Motion.Kind> = [.other, .person, .vehicle, .animal]
            for (i, (kind, command)) in [(Motion.Kind.crossing, UInt32(527)), (.zone, 529), (.loitering, 531), (.left, 549), (.taken, 551)].enumerated() {
                if (listed ?? 0) >> (i + 1) & 1 == 1 { found.insert(kind); continue }
                let reply = await hub.ask(command, about: channel, patience: 4) { _ in (to, header, "") }
                if reply.map({ $0.code < 300 && $0.text != nil }) ?? true { found.insert(kind) }
            }
            hub.note("camera \(channel + 1) rules \(listed.map(String.init) ?? "not listed"), \(found.count - 4) offered")
            return found
        }
        guard let found else { return Set(Motion.Kind.allCases).subtracting([.visitor, .package]) }
        lock.withLock { kinds[channel] = found }
        return found
    }

    /// What to ask for. Reolink's app names the kinds twice, and older recorders
    /// were seen to manage with once.
    private struct Asking {
        let alarms: String, events: String

        var tags: String {
            let items = events.split(separator: " ").map { "<i>\($0)</i>" }.joined(separator: "\n")
            return "<alarmType>\(alarms)</alarmType>" + (items.isEmpty ? "" : "\n<eventAlarmType>\n\(items)\n</eventAlarmType>")
        }

        static let all = [
            Asking(alarms: "md, pir, other, package, io, people, face, vehicle, dog_cat, visitor, cry, crossline, intrude, loitering, legacy, loss, answer",
                   events: "md pir other io people face vehicle dog_cat visitor cry crossline intrude loitering legacy loss answer nonmotorveh tamper lmsg"),
            Asking(alarms: "md, pir, io, people, face, vehicle, dog_cat, visitor, other, package, cry, crossline, intrusion, loitering, legacy, loss", events: ""),
        ]
        static let rules = [Asking(alarms: "crossline, intrude, loitering", events: "crossline intrude loitering"),
                            Asking(alarms: "crossline, intrusion, loitering", events: "")]
        static let lines = [Asking(alarms: "crossline", events: "crossline"), Asking(alarms: "crossline", events: "")]
        static let zones = [Asking(alarms: "intrude", events: "intrude"), Asking(alarms: "intrusion", events: "")]
        static let loiterers = [Asking(alarms: "loitering", events: "loitering"), Asking(alarms: "loitering", events: "")]
    }

    /// What a recorder turned out to do while being asked.
    private struct Habits: CustomStringConvertible {
        var searches = 0, pages = 0, empty = 0
        /// Says that was all when it wasn't
        var stopsEarly = false
        /// How often it was asked for more after saying so, and had none
        var timesRight = 0
        /// Pages in a row with nothing before it's taken to be stuck. It may read
        /// through everything that happened, and only send what was asked for.
        var patience = 100
        /// Pages asked for at once, so as not to wait for each to come from far
        var window = 1
        var opening = 0.0, waiting = 0.0, longest = 0.0

        var description: String {
            "\(searches) searches (\(Int(opening * 1000) / max(searches, 1)) ms each to begin), \(pages) pages (\(Int(waiting * 1000) / max(pages, 1)) ms each, \(window) at once, longest \(Int(longest * 1000)) ms), \(empty) empty" + (stopsEarly ? ", stops early" : "") + (patience < 100 ? ", never finishes" : "")
        }
    }

    /// Whether the recorder answers. It may stop part of the way through, even at
    /// the first it finds, whether or not it says that was all. So it's asked
    /// again from beyond what it gave until there's no more, unless it has shown
    /// that it means it.
    private func moments(_ channel: Int, _ span: Footage, _ way: Asking, _ isSure: Bool, _ habits: inout Habits,
                         _ onNew: (Set<Motion>, [String]) -> Void) async -> Bool {
        var found: Set<Motion> = []
        var from = span.start, failures = 0, answers = false, saidAll = false
        for _ in 0..<500 where !Task.isCancelled && from < span.end {
            let count = found.count
            var last = Date.distantPast, end = Date.distantPast
            let outcome = await visiting(channel) {
                await search(channel, Footage(start: from, end: span.end), way, &habits) { rows, words in
                    last = rows.map(\.span.start).max().map { max($0, last) } ?? last
                    end = rows.map(\.span.end).max().map { max($0, end) } ?? end
                    let new = Set(rows).subtracting(found)
                    found.formUnion(new)
                    onNew(new, new.isEmpty ? [] : words)
                }
            } ?? .none
            answers = answers || outcome != .none
            if outcome == .again { continue }
            let hasNew = found.count > count
            if saidAll, hasNew { habits.stopsEarly = true } else if saidAll, outcome == .whole { habits.timesRight += 1 }
            saidAll = outcome == .whole
            if last == .distantPast {
                // Nothing at all: that's the end, unless it was cut off.
                failures += 1
                if outcome == .whole || outcome == .stuck || failures > 1 { break }
                continue
            }
            if saidAll, !habits.stopsEarly, habits.timesRight >= (isSure ? 6 : 2) { break }
            // One that's still going on then is given again.
            let next = (hasNew ? last : end) + 1
            guard next > from else { break }
            (from, failures) = (next, 0)
        }
        return answers
    }

    /// `again` is for one that can't be asked for several pages at once.
    private enum Outcome { case none, again, cutOff, stuck, whole }

    /// One search, page by page.
    private func search(_ channel: Int, _ span: Footage, _ way: Asking, _ habits: inout Habits, _ onPage: ([Motion], [String]) -> Void) async -> Outcome {
        let header = "<Extension version=\"1.1\">\n<channelId>\(channel)</channelId>\n</Extension>", to = UInt8(clamping: channel + 1)
        @Sendable func body(_ inside: String) -> String { "<body>\n<findAlarmVideo version=\"1.1\">\n<channelId>\(channel)</channelId>\(inside)\n</findAlarmVideo>\n</body>" }
        habits.searches += 1
        var asked = Date.now
        guard let opened = await hub.ask(272, about: channel, patience: 15, {
            (to, header, body("\($0.uid(channel))\n<logicChnBitmap>255</logicChnBitmap>\n<streamType>0</streamType>\n<notSearchVideo>0</notSearchVideo>\n\(NVRTime.tags(span))\n\(way.tags)"))
        }), opened.code < 300, let handle = opened.text?.int("fileHandle") else { return .none }
        habits.opening += Date.now.timeIntervalSince(asked)
        let page = body("\n<fileHandle>\(handle)</fileHandle>")
        var outcome = Outcome.cutOff, empty = 0, count = 1 // the first may be all
        while !Task.isCancelled {
            asked = .now
            let replies = await withTaskGroup(of: Tags?.self) { group in
                for _ in 0..<count {
                    group.addTask {
                        guard let reply = await self.hub.ask(273, about: channel, { _ in (to, header, page) }), reply.code < 300 else { return nil }
                        return reply.text
                    }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
            let took = Date.now.timeIntervalSince(asked)
            (habits.waiting, habits.longest) = (habits.waiting + took, max(habits.longest, took))
            habits.pages += count
            for text in replies.compactMap({ $0 }) {
                let items = text.all("alarmVideo")
                var words: [String] = []
                let rows = items.compactMap { item -> Motion? in
                    guard let start = item["startTime"]?.date, let end = item["endTime"]?.date else { return nil }
                    let reasons = ReolinkFile.words(item["alarmType"]?.value ?? "")
                    words += reasons
                    let kinds = Set(reasons.compactMap(Motion.Kind.init))
                    return kinds.isEmpty ? nil : Motion(span: Footage(start: start, end: end), kinds: kinds)
                }
                onPage(rows, words)
                let isFinished = text.int("bFinished")
                if isFinished == 1 || items.isEmpty && isFinished == nil { outcome = .whole }
                // A page may have nothing while it's still looking.
                empty = items.isEmpty ? empty + 1 : 0
                if items.isEmpty { habits.empty += 1 }
            }
            if outcome == .whole { break }
            if replies.contains(where: { $0 == nil }) {
                if count > 1 { (outcome, habits.window) = (.again, 1) }
                break
            }
            if empty >= habits.patience { (outcome, habits.patience) = (.stuck, 5); break }
            count = habits.window
        }
        _ = await hub.ask(274, about: channel, patience: 2) { _ in (to, header, page) }
        return outcome
    }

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
