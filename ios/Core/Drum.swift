import Foundation

/// A metal drum seen from the front, with the time engraved around it. In the
/// middle a point is a point, and towards the sides it turns away.
struct Drum {
    let width: Double
    var radius: Double { max(1, width * 0.56) }

    /// Where something is seen, this many points round from the middle.
    func seen(_ round: Double) -> Double { width / 2 + radius * sin(min(.pi / 2, max(-.pi / 2, round / radius))) }

    /// How far round from the middle that is.
    func round(at place: Double) -> Double { radius * asin(min(1, max(-1, (place - width / 2) / radius))) }

    /// The furthest round that's still in sight
    var reach: Double { round(at: width) }

    /// How much it faces whoever is looking, from 1 in the middle.
    func facing(_ round: Double) -> Double { max(0, cos(round / radius)) }

    /// The light on the metal there: what it always has, and what it catches
    /// from two lamps, which stay where they are in the room as the phone leans.
    func light(at place: Double, lean: Double) -> (metal: Double, shine: Double) {
        let angle = round(at: place) / radius
        func lamp(_ from: Double, _ narrow: Double, _ strength: Double) -> Double { exp(-pow((angle - from + lean) * narrow, 2)) * strength }
        return (0.035 + 0.1 * pow(max(0, cos(angle)), 1.2), lamp(-0.5, 4.2, 0.3) + lamp(0.62, 5, 0.15))
    }
}
