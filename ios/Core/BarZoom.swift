import Foundation

/// How closely the playback bar is looked at, in points for each second.
enum BarZoom {
    /// Not quite two hours across a phone
    static let normal = 4.0 / 60
    static let all = 0.008...2.0

    /// Something that takes this long, with a little before and after it.
    static func fitting(_ length: TimeInterval) -> Double {
        min(all.upperBound, max(normal * 3, 130 / max(1, length)))
    }

    /// A double tap
    static func closer(than zoom: Double) -> Double { min(all.upperBound, zoom * 5.5) }

    /// Back to normal first, and further out from there.
    static func wider(than zoom: Double) -> Double { isClose(zoom) ? normal : max(all.lowerBound, zoom / 3) }

    /// Sliding down a thumb's length goes all the way in from normal, and up out again.
    static func slid(_ points: Double, from zoom: Double) -> Double {
        min(all.upperBound, max(all.lowerBound, zoom * exp(points / 40)))
    }

    static func isClose(_ zoom: Double) -> Bool { zoom > normal * 1.05 }
}
