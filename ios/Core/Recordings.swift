import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The NVR's own clock. It writes local time but labels it UTC ("Z"), so times
/// are kept as it writes them: a Date here is the NVR's wall clock read as GMT.
enum NVRTime {
    static let zone = TimeZone(secondsFromGMT: 0)!
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }()

    /// Reads `2026-12-28T14:05:09Z`, `20261228T140509Z` and the like. Any offset
    /// from UTC is ignored, because the digits before it are the wall clock.
    static func parse(_ text: String) -> Date? {
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix { $0.isNumber || "-T :".contains($0) }.filter(\.isNumber)
        guard digits.count >= 14 else { return nil }
        let d = digits.prefix(14).compactMap(\.wholeNumberValue)
        func number(_ range: Range<Int>) -> Int { d[range].reduce(0) { $0 * 10 + $1 } }
        return calendar.date(from: DateComponents(
            year: number(0..<4), month: number(4..<6), day: number(6..<8),
            hour: number(8..<10), minute: number(10..<12), second: number(12..<14)))
    }

    static func parts(_ date: Date) -> [Int] {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return [c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!]
    }

    /// For the web interface.
    static func long(_ date: Date) -> String {
        String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", arguments: parts(date))
    }

    /// For playback addresses.
    static func short(_ date: Date) -> String {
        String(format: "%04d%02d%02dT%02d%02d%02dZ", arguments: parts(date))
    }

    static func startOfDay(_ date: Date) -> Date { calendar.startOfDay(for: date) }

    /// The day as long ago on another clock, which can have another date: today is today on both.
    static func day(_ day: Date, by mine: Date, on theirs: Date) -> Date {
        theirs - startOfDay(mine).timeIntervalSince(startOfDay(day))
    }
}

/// A stretch of recorded footage.
struct Footage: Hashable {
    var start: Date
    var end: Date
}

extension Array where Element == Footage {
    /// In order, with clips that touch or overlap joined up.
    func joined(within gap: TimeInterval = 5) -> [Footage] {
        var result: [Footage] = []
        for next in sorted(by: { $0.start < $1.start }) where next.end > next.start {
            if let last = result.last, next.start <= last.end + gap {
                result[result.count - 1].end = Swift.max(last.end, next.end)
            } else {
                result.append(next)
            }
        }
        return result
    }

    var length: TimeInterval { reduce(0) { $0 + $1.end.timeIntervalSince($1.start) } }

    /// The stretch playing at a time or, if there's none, the next one.
    func covering(orAfter time: Date) -> Footage? { first { $0.end > time } }
}

/// Something that moved, or someone who came by.
struct Motion: Hashable {
    enum Kind: Int, CaseIterable, Comparable {
        case visitor
        /// Rules a camera can be given: a line that's crossed, and a zone that's
        /// entered or stayed in. Someone drew those, so they matter most.
        case crossing, zone, loitering
        case person, vehicle, animal, package
        /// Things left behind or taken away
        case left, taken
        case other
        static let rules: Set<Kind> = [.crossing, .zone, .loitering]
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    var span: Footage
    var kinds: Set<Kind> = [.other]
    /// Who or what it was, where Frigate watches too.
    var seen: Sighting?

    /// Nothing better than "something moved" is only worth saying alone.
    var known: [Kind] { kinds.count > 1 ? kinds.subtracting([.other]).sorted() : Array(kinds) }
}

extension Array where Element == Motion {
    /// How a day went, as what to draw a dot for in each of its 24 hours. A busy
    /// day has a dot for every few, so that no hour needs more than there's room for.
    func byHour(atMost most: Int) -> [[Motion.Kind]] {
        var hours = [[Motion.Kind]](repeating: [], count: 24)
        for motion in self { hours[NVRTime.calendar.component(.hour, from: motion.span.start)].append(motion.known.first ?? .other) }
        let each = Swift.max(1, ((hours.map(\.count).max() ?? 0) + most - 1) / most)
        return hours.map { hour in stride(from: 0, to: hour.count, by: each).map { hour.sorted()[$0] } }
    }

    /// In order, as one where they're close together.
    func joined(within gap: TimeInterval = 15) -> [Motion] {
        var result: [Motion] = []
        for next in sorted(by: { $0.span.start < $1.span.start }) where next.span.end >= next.span.start {
            if let last = result.last, next.span.start <= last.span.end + gap {
                result[result.count - 1].span.end = Swift.max(last.span.end, next.span.end)
                result[result.count - 1].kinds.formUnion(next.kinds)
            } else {
                result.append(next)
            }
        }
        return result
    }

    /// What to show of everything that was reported: as one where it's close
    /// together, and only these kinds, if any are chosen. Those are joined
    /// without the rest, so they begin when that kind did. What else it was
    /// meanwhile is still said.
    func shown(only chosen: Set<Motion.Kind>) -> [Motion] {
        let wanted = chosen.isEmpty ? self : filter { !$0.kinds.isDisjoint(with: chosen) }
        // Someone Frigate saw stays apart from the others, and so does a line
        // that's crossed, or it would be lost in whatever went by meanwhile.
        let isRule = { (motion: Motion) in !motion.kinds.isDisjoint(with: Motion.Kind.rules) }
        let all = filter { $0.seen == nil }.sorted { $0.span.start < $1.span.start }
        func meanwhile(_ joined: [Motion]) -> [Motion] {
            var result = joined, first = 0
            for i in result.indices {
                while first < all.count, all[first].span.end < result[i].span.start { first += 1 }
                for other in all[first...] {
                    if other.span.start > result[i].span.end { break }
                    if other.span.end >= result[i].span.start { result[i].kinds.formUnion(other.kinds) }
                }
            }
            return result
        }
        let plain = wanted.filter { $0.seen == nil }
        var rules = meanwhile(plain.filter(isRule).joined())
        // Someone who came by to cross it is the same event.
        let rest = plain.filter { !isRule($0) }.joined().filter { one in
            guard let i = rules.firstIndex(where: { one.span.start >= $0.span.start - 30 && one.span.end <= $0.span.end + 30 }) else { return true }
            rules[i].span = Footage(start: Swift.min(rules[i].span.start, one.span.start), end: Swift.max(rules[i].span.end, one.span.end))
            rules[i].kinds.formUnion(one.kinds)
            return false
        }
        return (rules + (chosen.isEmpty ? rest : meanwhile(rest)) + wanted.filter { $0.seen != nil }).sorted { $0.span.start < $1.span.start }
    }

    /// The first to begin after a time, and not just there already.
    func next(after time: Date) -> Motion? { first { $0.span.start > time + 8 } }

    /// Whether nothing is going on, nor about to be.
    func isQuiet(at time: Date) -> Bool { !contains { ($0.span.start - 5...$0.span.end + 4).contains(time) } }

    /// The one before a time, or the start of the one that's playing if it's
    /// been on for a while.
    func previous(before time: Date) -> Motion? { last { $0.span.start < time - 8 } }
}

extension NVRAddress {
    var footageSearchURL: URL { URL(string: "http://\(host):\(httpPort)/ISAPI/ContentMgmt/search")! }
    var clockURL: URL { URL(string: "http://\(host):\(httpPort)/ISAPI/System/time")! }

    func playbackURL(channel: Int, from start: Date, to end: Date) -> String {
        "rtsp://\(host):\(rtspPort)/Streaming/tracks/\(channel)01/?starttime=\(NVRTime.short(start))&endtime=\(NVRTime.short(end))"
    }
}

/// Finds what was recorded. NVRs return a limited number of clips at a time and
/// some ignore a request for the next page, so each search starts where the
/// last one ended.
struct FootageSearch {
    let channel: Int
    let end: Date
    let motionOnly: Bool
    private(set) var from: Date
    private(set) var found: [Footage] = []

    init(channel: Int, from: Date, to end: Date, motionOnly: Bool = false) {
        (self.channel, self.from, self.end, self.motionOnly) = (channel, from, end, motionOnly)
    }

    /// "searchResultPostion" is how the NVR spells it.
    var body: Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <CMSearchDescription><searchID>\(UUID().uuidString)</searchID>\
        <trackList><trackID>\(channel)01</trackID></trackList>\
        <timeSpanList><timeSpan><startTime>\(NVRTime.long(from))</startTime><endTime>\(NVRTime.long(end))</endTime></timeSpan></timeSpanList>\
        <maxResults>40</maxResults><searchResultPostion>0</searchResultPostion>\
        <metadataList><metadataDescriptor>//recordType.meta.std-cgi.com\(motionOnly ? "/motion" : "")</metadataDescriptor></metadataList></CMSearchDescription>
        """.utf8)
    }

    /// Takes a reply. Returns whether to search again, or nil if it made no sense.
    mutating func receive(_ xml: Data) -> Bool? {
        guard let reply = XMLValues(xml, wanted: ["startTime", "endTime", "responseStatusStrg"]),
              let status = reply["responseStatusStrg"].first else { return nil }
        let clips = zip(reply["startTime"], reply["endTime"]).compactMap { start, end -> Footage? in
            guard let start = NVRTime.parse(start), let end = NVRTime.parse(end) else { return nil }
            return Footage(start: start, end: end)
        }
        found = (found + clips).joined()
        guard status.uppercased() == "MORE", let last = clips.map(\.end).max(), last > from, last < end else { return false }
        from = last
        return true
    }
}

/// The NVR's wall clock, from its reply about the time.
func parseClock(_ xml: Data) -> Date? {
    XMLValues(xml, wanted: ["localTime"])?["localTime"].first.flatMap(NVRTime.parse)
}

/// The text of certain elements, wherever they are.
private struct XMLValues {
    private var values: [String: [String]] = [:]

    init?(_ xml: Data, wanted: Set<String>) {
        final class Reader: NSObject, XMLParserDelegate {
            var values: [String: [String]] = [:]
            var text = ""
            func parser(_: XMLParser, didStartElement _: String, namespaceURI _: String?, qualifiedName _: String?,
                        attributes _: [String: String] = [:]) { text = "" }
            func parser(_: XMLParser, foundCharacters characters: String) { text += characters }
            func parser(_: XMLParser, didEndElement element: String, namespaceURI _: String?, qualifiedName _: String?) {
                values[element, default: []].append(text.trimmingCharacters(in: .whitespacesAndNewlines))
                text = ""
            }
        }
        let reader = Reader()
        let parser = XMLParser(data: xml)
        parser.delegate = reader
        guard parser.parse() else { return nil }
        values = reader.values.filter { wanted.contains($0.key) }
    }

    subscript(_ name: String) -> [String] { values[name] ?? [] }
}

/// Decides when each recorded picture is due, from the camera's own timestamps,
/// however fast or unevenly they arrive.
struct Pacer {
    /// Seconds of footage so far.
    private(set) var elapsed: TimeInterval = 0
    /// How many times faster than it happened.
    var speed = 1.0
    /// How much footage each second of the timestamps stands for.
    private(set) var stretch = 1.0
    private var last: UInt32?
    private var lastDue: TimeInterval = 0

    /// `now` and the result are on the same clock.
    mutating func due(_ timestamp: UInt32, now: TimeInterval) -> TimeInterval {
        if let last {
            let step = Self.step(from: last, to: timestamp) * stretch
            elapsed += step
            lastDue = max(now, lastDue + step / speed) // running late: carry on from here
        } else {
            lastDue = now
        }
        last = timestamp
        return lastDue
    }

    /// The timestamps turn out to have been squeezed together, all along.
    mutating func stretch(by factor: Double) {
        stretch = factor
        elapsed *= factor
    }

    /// The timestamps jump where one recorded clip ends and the next begins.
    static func step(from last: UInt32, to next: UInt32) -> TimeInterval {
        let step = TimeInterval(Int32(bitPattern: next &- last)) / 90000
        return (0...2).contains(step) ? step : 0.04
    }
}

/// Works out what the timestamps mean when a recorder was asked to go faster.
/// Some keep them as they were recorded. Others write them as if it had all
/// happened that fast, so each second of them is several of footage.
struct SpeedGauge {
    let speed: Double
    /// Seconds between this camera's pictures at the usual speed, if known.
    let usual: TimeInterval?
    private var steps: [TimeInterval] = []
    private var last: UInt32?
    private var began: TimeInterval = 0

    init(speed: Double, usual: TimeInterval?) { (self.speed, self.usual) = (speed, usual) }

    /// Takes a picture's timestamp and when it arrived. Returns how much footage
    /// each second stands for, once that's clear.
    mutating func add(_ timestamp: UInt32, now: TimeInterval) -> Double? {
        defer { last = timestamp }
        guard let last else {
            began = now
            return nil
        }
        steps.append(Pacer.step(from: last, to: timestamp))
        if steps.count >= 12, let usual, let middle = Self.middle(steps) {
            if abs(middle / usual - 1) < 0.2 { return 1 }
            if abs(middle * speed / usual - 1) < 0.2 { return speed }
        }
        // Perhaps only the whole pictures come. Then go by how fast they do.
        guard now - began >= 2 else { return nil }
        return steps.reduce(0, +) / (now - began) < speed.squareRoot() ? speed : 1
    }

    static func middle(_ steps: [TimeInterval]) -> TimeInterval? { steps.isEmpty ? nil : steps.sorted()[steps.count / 2] }
}
