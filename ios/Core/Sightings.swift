import Foundation

/// Someone or something Frigate recognised on a camera. Times are true ones,
/// not a recorder's wall clock.
struct Sighting: Hashable, Identifiable, Sendable {
    let id: String
    /// "Person", or who it was if Frigate knows.
    let name: String
    let kind: Motion.Kind
    /// Which of the camera's zones it went into, first to last.
    let places: [String]
    let start: Date
    /// Nil while it's still there.
    let end: Date?
}

/// Where there may be more to know about what a camera saw than its recorder says.
protocol SightingSource: AnyObject, Sendable {
    /// What began between two times, or nil if it can't be asked.
    func sightings(from: Date, to: Date) async -> [Sighting]?
}

/// Frigate's web interface.
struct FrigateAddress: Codable, Equatable, Sendable {
    /// As typed, but tidied.
    let text: String

    init?(_ typed: String) {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        guard var parts = URLComponents(string: text), ["http", "https"].contains(parts.scheme?.lowercased()),
              let host = parts.host, !host.isEmpty, !host.contains(" ") else { return nil }
        // Frigate's own, unless it's behind something with a name and a certificate.
        if parts.port == nil, parts.scheme == "http" { parts.port = 5000 }
        // Only where it is: not a page of it, nor a login.
        (parts.path, parts.query, parts.fragment, parts.user, parts.password) = ("", nil, nil, nil, nil)
        guard let tidy = parts.string else { return nil }
        self.text = tidy
    }

    private func url(_ path: String, _ query: [URLQueryItem] = []) -> URL {
        var parts = URLComponents(string: text)!
        parts.path = "/api/" + path
        if !query.isEmpty { parts.queryItems = query }
        return parts.url!
    }

    var config: URL { url("config") }
    var login: URL { url("login") }

    func events(camera: String, from: Date, to: Date, limit: Int = 500) -> URL {
        url("events", [
            URLQueryItem(name: "cameras", value: camera),
            URLQueryItem(name: "after", value: String(Int(from.timeIntervalSince1970))),
            URLQueryItem(name: "before", value: String(Int(to.timeIntervalSince1970))),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "include_thumbnails", value: "0"),
        ])
    }

    func thumbnail(_ id: String) -> URL { url("events/\(id)/thumbnail.jpg") }
}

enum FrigateReply {
    /// What it calls its cameras, or nil if this isn't Frigate.
    static func cameras(_ data: Data) -> [String]? {
        struct Config: Decodable {
            struct Anything: Decodable { init(from _: Swift.Decoder) {} }
            let cameras: [String: Anything]
        }
        return (try? JSONDecoder().decode(Config.self, from: data))?.cameras.keys.sorted()
    }

    /// Oldest first. Anything that makes no sense is left out.
    static func sightings(_ data: Data) -> [Sighting]? {
        guard let events = try? JSONDecoder().decode([Event].self, from: data) else { return nil }
        return events.compactMap(\.sighting).sorted { $0.start < $1.start }
    }

    private struct Event: Decodable {
        let sighting: Sighting?

        private enum Key: String, CodingKey { case id, label, sub_label, zones, start_time, end_time }

        init(from decoder: Swift.Decoder) throws {
            guard let all = try? decoder.container(keyedBy: Key.self), let id = try? all.decode(String.self, forKey: .id),
                  let label = try? all.decode(String.self, forKey: .label),
                  let start = try? all.decode(Double.self, forKey: .start_time) else {
                sighting = nil
                return
            }
            // Before 0.14 it came with how sure Frigate was.
            let who = (try? all.decode(String.self, forKey: .sub_label)) ?? (try? all.decode([First].self, forKey: .sub_label))?.first?.text
            sighting = Sighting(id: id, name: plain(who.flatMap { $0.isEmpty ? nil : $0 } ?? label), kind: kind(of: label),
                                places: ((try? all.decode([String].self, forKey: .zones)) ?? []).map(plain),
                                start: Date(timeIntervalSince1970: start),
                                end: (try? all.decode(Double.self, forKey: .end_time)).map { Date(timeIntervalSince1970: max(start, $0)) })
        }
    }

    private struct First: Decodable {
        let text: String?
        init(from decoder: Swift.Decoder) { text = try? decoder.singleValueContainer().decode(String.self) }
    }

    /// "front_doorstep" as someone would write it.
    static func plain(_ name: String) -> String {
        let words = name.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    static func kind(of label: String) -> Motion.Kind {
        switch label {
        case "person", "face": .person
        case "car", "truck", "bus", "motorcycle", "bicycle", "license_plate", "boat", "train", "airplane": .vehicle
        case "dog", "cat", "bird", "horse", "sheep", "cow", "bear", "deer", "fox", "rabbit", "raccoon", "squirrel", "goat", "skunk", "kangaroo": .animal
        case "package", "amazon", "usps", "ups", "fedex", "dhl", "an_post", "purolator", "postnl", "nzpost", "postnord", "gls", "dpd", "royal_mail": .package
        default: .other
        }
    }
}

extension Array where Element == Sighting {
    /// As motion on a recorder's timeline. Each stays apart, to be told from the
    /// others. One that's still there goes on until now.
    func motion(clockOffset: TimeInterval, now: Date) -> [Motion] {
        map { seen in
            let start = seen.start + clockOffset
            return Motion(span: Footage(start: start, end: Swift.max(start, seen.end.map { $0 + clockOffset } ?? now)), kinds: [seen.kind], seen: seen)
        }
    }
}

/// Which of Frigate's cameras is most likely the one with this name.
func likelyMatch(for name: String, among cameras: [String]) -> String? {
    func words(_ text: String) -> Set<String> { Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)) }
    let wanted = words(name)
    let ranked = cameras.map { camera -> (String, Double) in
        let has = words(camera), both = Double(has.intersection(wanted).count)
        return (camera, both / Double(Swift.max(1, has.union(wanted).count)))
    }.sorted { $0.1 > $1.1 }
    guard let best = ranked.first, best.1 > 0, ranked.count < 2 || ranked[1].1 < best.1 else { return nil }
    return best.0
}
