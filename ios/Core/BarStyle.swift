import Foundation

/// How the playback bar looks. They all work the same way.
enum BarStyle: String, CaseIterable, Codable {
    case drum, glassDrum, dial, lens, liquid, pulse, filmstrip, ribbon, pills, badges, sky, wave, flat

    static let key = "barStyle"

    var name: String {
        switch self {
        case .drum: "Metal drum"
        case .glassDrum: "Glass on metal"
        case .dial: "Remote dial"
        case .lens: "Lens"
        case .liquid: "Liquid Glass"
        case .pulse: "Pulse"
        case .filmstrip: "Filmstrip"
        case .ribbon: "Ribbon"
        case .pills: "Time pills"
        case .badges: "Badges"
        case .sky: "Sky"
        case .wave: "Sound wave"
        case .flat: "Original"
        }
    }

    /// The buttons that go with it, so that they belong together.
    enum Buttons { case row, capsule, wheel }

    var buttons: Buttons {
        switch self {
        case .dial: .wheel
        // A big round button straight under a piece of glass would look like a second one.
        case .glassDrum, .lens, .liquid, .pulse, .filmstrip: .capsule
        default: .row
        }
    }

    /// With the phone upright. The dial is as large as there's room for.
    var height: Double {
        switch self {
        case .pulse: 114
        case .filmstrip: 108
        case .glassDrum, .lens, .liquid: 100
        case .ribbon: 84
        default: 94
        }
    }

    /// Sideways there's no room for a whole dial.
    var sideways: BarStyle { self == .dial ? .drum : self }

    /// Metal turns away at the sides, and the rest is flat.
    var isRound: Bool { self == .drum || self == .glassDrum }

    /// Stands in the light of the camera's own picture.
    var isLit: Bool { [.lens, .ribbon, .pulse, .filmstrip].contains(self) }

    /// The piece of glass in the middle, and how much it enlarges.
    struct Lens: Equatable { var width: Double, height: Double, corner: Double, enlarges: Double }

    /// In a bar with this much room from top to bottom.
    func lens(in room: Double) -> Lens? {
        let lens: Lens? = switch self {
        case .lens: Lens(width: 122, height: 60, corner: 30, enlarges: 1.5)
        case .liquid: Lens(width: 80, height: 66, corner: 33, enlarges: 1.35)
        case .pulse: Lens(width: 76, height: 76, corner: 38, enlarges: 1.5)
        case .filmstrip: Lens(width: 104, height: 68, corner: 18, enlarges: 1)
        case .ribbon: Lens(width: 54, height: 34, corner: 17, enlarges: 1.4)
        case .glassDrum: Lens(width: 92, height: 78, corner: 26, enlarges: 1.3)
        default: nil
        }
        guard var lens, lens.height > room else { return lens }
        let part = room / lens.height
        lens = Lens(width: lens.width * max(part, 0.7), height: room, corner: min(lens.corner, room / 2), enlarges: 1 + (lens.enlarges - 1) * part)
        return lens
    }
}

/// The dial of the TV remote, with the time around its edge. A point along the
/// edge is a point on the other bars.
struct Wheel {
    /// Of the metal. The ring with the events goes around it.
    let radius: Double
    static let ring = 11.0

    /// From straight up, clockwise
    func angle(_ round: Double) -> Double { round / radius }

    /// From the middle, this far out
    func point(_ round: Double, out: Double) -> (x: Double, y: Double) { (sin(angle(round)) * out, -cos(angle(round)) * out) }

    /// How far round from the top a place is, given from the middle.
    func round(x: Double, y: Double) -> Double { atan2(x, -y) * radius }

    /// How far a finger turned it, going from one place to another.
    func turned(from old: (x: Double, y: Double), to new: (x: Double, y: Double)) -> Double {
        // Close to the middle a small move would be a whole turn.
        guard hypot(old.x, old.y) > radius * 0.2, hypot(new.x, new.y) > radius * 0.2 else { return 0 }
        var turn = atan2(new.x, -new.y) - atan2(old.x, -old.y)
        if turn > .pi { turn -= 2 * .pi } else if turn < -.pi { turn += 2 * .pi }
        return turn * radius
    }

    /// Half of what's drawn. More than this would come round again at the bottom.
    var reach: Double { radius * 2.75 }

    /// How well it can be seen there. It fades out towards the bottom, where the
    /// past and the future would meet.
    func fades(_ round: Double) -> Double { min(1, max(0, (reach - abs(round)) / (radius * 0.5))) }

    /// As large as fits on a screen, with the picture above it.
    static func size(width: Double, height: Double) -> Double {
        min(250, width - 140, max(172, height - width * 9 / 16 - 410))
    }
}

/// What's too close together to be drawn apart.
struct Cluster: Equatable {
    var places: Range<Int>
    var middle: Double

    /// `places` are in order, and each group is at least so far from the next.
    static func group(_ places: [Double], apart: Double) -> [Cluster] {
        var groups: [Cluster] = []
        for (i, place) in places.enumerated() {
            groups.append(Cluster(places: i..<i + 1, middle: place))
            while groups.count > 1, groups[groups.count - 1].middle - groups[groups.count - 2].middle < apart {
                let last = groups.removeLast(), before = groups.removeLast()
                let a = Double(before.places.count), b = Double(last.places.count)
                groups.append(Cluster(places: before.places.lowerBound..<last.places.upperBound, middle: (before.middle * a + last.middle * b) / (a + b)))
            }
        }
        return groups
    }
}

/// When it's light. Good to a few minutes, which is all a drawing of the sky needs.
enum Sun {
    /// About where this is, going by the time zone
    static let place: (latitude: Double, longitude: Double) = {
        let zone = TimeZone.current.identifier
        if ["Europe/London", "Europe/Dublin"].contains(zone) { return (52.9, -1.2) }
        let winter = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: 1_736_000_000))
        return (42, Double(winter) / 240)
    }()

    /// The sky's colour there at a time, higher up and lower down.
    static func sky(on date: Date, in zone: TimeZone = .current) -> (high: (Double, Double, Double), low: (Double, Double, Double)) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let ahead = Double(zone.secondsFromGMT(for: date)) / 3600, day = calendar.ordinality(of: .day, in: .year, for: date) ?? 1
        let sun = hours(on: day, latitude: place.latitude, longitude: place.longitude, ahead: ahead) ?? (6, 18)
        let hour = date.timeIntervalSince(calendar.startOfDay(for: date)) / 3600
        // It's darker overhead, as if it were later in the evening or earlier in the morning.
        let noon = (sun.rise + sun.set) / 2
        return (sky(at: hour + (hour > noon ? 1.2 : -1.2), rise: sun.rise, set: sun.set), sky(at: hour, rise: sun.rise, set: sun.set))
    }

    /// Hours by the clock on the wall. Nil where it doesn't rise or set that day.
    static func hours(on day: Int, latitude: Double, longitude: Double, ahead: Double) -> (rise: Double, set: Double)? {
        let turn = 2 * Double.pi * Double(day - 1) / 365
        let tilt = 0.006918 - 0.399912 * cos(turn) + 0.070257 * sin(turn) - 0.006758 * cos(2 * turn) + 0.000907 * sin(2 * turn)
        let drift = 229.18 * (0.000075 + 0.001868 * cos(turn) - 0.032077 * sin(turn) - 0.014615 * cos(2 * turn) - 0.040849 * sin(2 * turn))
        let up = latitude * .pi / 180, edge = cos(90.833 * .pi / 180) / (cos(up) * cos(tilt)) - tan(up) * tan(tilt)
        guard abs(edge) <= 1 else { return nil }
        let half = acos(edge) * 180 / .pi, noon = 720 - 4 * longitude - drift + ahead * 60
        return ((noon - half * 4) / 60, (noon + half * 4) / 60)
    }

    /// The colour of the sky, from 0 to 1, at an hour between midnight and midnight.
    static func sky(at hour: Double, rise: Double, set: Double) -> (Double, Double, Double) {
        let noon = (rise + set) / 2, half = max(1.5, (set - rise) / 2)
        // Alike in the morning and the evening, but warmer in the evening
        let isEvening = hour > noon, away = isEvening ? hour - set : rise - hour
        let warm: (Double, Double, Double) = isEvening ? (226, 122, 78) : (200, 122, 104)
        let stops: [(Double, (Double, Double, Double))] = [
            (-half, (92, 168, 236)), (min(-1.3, -half * 0.35), (112, 168, 220)), (0, warm), (1.1, (52, 38, 92)), (2.4, (14, 16, 44)), (4, (8, 10, 30)),
        ]
        var result = stops[0].1
        for (a, b) in zip(stops, stops.dropFirst()) where away >= a.0 {
            let part = min(1, max(0, (away - a.0) / max(0.01, b.0 - a.0)))
            result = (a.1.0 + (b.1.0 - a.1.0) * part, a.1.1 + (b.1.1 - a.1.1) * part, a.1.2 + (b.1.2 - a.1.2) * part)
        }
        return (result.0 / 255, result.1 / 255, result.2 / 255)
    }
}

/// How often the filmstrip has a picture.
enum Film {
    private static let steps: [Double] = [5, 10, 15, 30, 60, 120, 300, 600, 1200, 1800, 3600, 7200, 3 * 3600, 6 * 3600, 12 * 3600, 86400]
    static func step(at zoom: Double) -> Double { steps.first { $0 * zoom >= 40 } ?? 86400 }
}
