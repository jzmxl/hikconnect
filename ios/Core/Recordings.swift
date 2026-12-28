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
}

/// A stretch of recorded footage.
struct Footage: Equatable {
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
struct Motion: Equatable {
    enum Kind: Int, CaseIterable, Comparable {
        case visitor, person, vehicle, animal, package, other
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    var span: Footage
    var kinds: Set<Kind> = [.other]

    /// Nothing better than "something moved" is only worth saying alone.
    var known: [Kind] { kinds.count > 1 ? kinds.subtracting([.other]).sorted() : Array(kinds) }
}

extension Array where Element == Motion {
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

    /// The first to begin after a time, and not just there already.
    func next(after time: Date) -> Motion? { first { $0.span.start > time + 8 } }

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
    private var last: UInt32?
    private var began: TimeInterval = 0

    /// `now` and the result are on the same clock.
    mutating func due(_ timestamp: UInt32, now: TimeInterval) -> TimeInterval {
        if let last {
            let step = TimeInterval(Int32(bitPattern: timestamp &- last)) / 90000
            // The timestamps jump where one recorded clip ends and the next begins.
            elapsed += (0...2).contains(step) ? step : 0.04
        } else {
            began = now
        }
        last = timestamp
        if began + elapsed < now { began = now - elapsed } // running late: carry on from here
        return began + elapsed
    }
}
