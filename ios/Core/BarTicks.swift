import Foundation

/// What's felt while the playback bar moves under a finger, like the notches of a dial.
struct BarTicks {
    enum Tick: Equatable {
        case small
        /// A whole minute, hour or day, whichever is next after the small ones
        case large
        /// Something moved here.
        case event
        /// Now, where the bar ends
        case end
    }

    private static let steps: [(small: Double, large: Double)] = [
        (10, 60), (30, 300), (60, 300), (300, 3600), (900, 3600), (3600, 6 * 3600), (6 * 3600, 86400), (86400, 7 * 86400),
    ]
    /// Closer together than this, in points, they'd be a buzz.
    var apart = 12.0
    /// The phone can't do them any faster.
    private static let rest = 0.03

    private var last = -Double.infinity
    private var isAtEnd = true

    /// Seconds between two of them
    static func step(at zoom: Double, apart: Double = 12) -> (small: Double, large: Double) {
        steps.first { $0.small * zoom >= apart } ?? steps[steps.count - 1]
    }

    /// A finger has come down on it.
    mutating func began(at time: Date, end: Date) { isAtEnd = time >= end }

    /// What was passed on the way from one time to another. Events are when each began.
    mutating func moved(from old: Date, to new: Date, zoom: Double, end: Date, events: [Date], clock: TimeInterval) -> Tick? {
        if new >= end {
            defer { isAtEnd = true }
            return isAtEnd ? nil : .end
        }
        isAtEnd = false
        guard old != new, clock - last >= Self.rest else { return nil }
        let (small, large) = Self.step(at: zoom, apart: apart)
        let a = min(old, new), b = max(old, new)
        func passes(_ step: Double) -> Bool {
            (a.timeIntervalSinceReferenceDate / step).rounded(.down) != (b.timeIntervalSinceReferenceDate / step).rounded(.down)
        }
        let tick: Tick? = events.contains { a < $0 && $0 <= b } ? .event : passes(large) ? .large : passes(small) ? .small : nil
        if tick != nil { last = clock }
        return tick
    }
}
