import Foundation

/// Keeps cameras that are played back together at the same moment. Recorders
/// don't all send at the same pace, nor begin exactly where they're asked to.
enum InStep {
    enum Order: Equatable {
        /// This much of the usual speed, for one that's ahead to wait for the rest.
        case go(Double)
        /// Too far out to catch up by playing.
        case jump
    }

    /// What each should do, from the moments they're showing. The first leads.
    static func orders(for moments: [Date]) -> [Order] {
        guard let first = moments.first else { return [] }
        let near = moments.map { abs($0.timeIntervalSince(first)) <= 4 }
        let last = zip(moments, near).filter(\.1).map(\.0).min() ?? first
        return zip(moments, near).map { moment, isNear in
            guard isNear else { return .jump }
            let ahead = moment.timeIntervalSince(last)
            return .go(ahead < 0.4 ? 1 : max(0.2, 1 - ahead * 0.6))
        }
    }

    /// How many pictures to put in each row for them to be largest in a space.
    /// None is wider than those above it.
    static func rows(for count: Int, width: Double, height: Double, aspect: Double = 16 / 9) -> [Int] {
        func ways(_ count: Int, atLeast: Int) -> [[Int]] {
            count == 0 ? [[]] : count < atLeast ? [] : (atLeast...count).flatMap { first in ways(count - first, atLeast: first).map { [first] + $0 } }
        }
        func size(_ rows: [Int]) -> Double {
            // The widths of all of them together, once they fit.
            min(1, height / rows.reduce(0) { $0 + width / Double($1) / aspect }) * Double(rows.count)
        }
        guard count > 0, width > 0, height > 0 else { return [] }
        return ways(count, atLeast: 1).max { size($0) < size($1) - 0.001 } ?? [count]
    }
}

extension Array where Element == Motion {
    /// The same by another recorder's clock.
    func shifted(by seconds: TimeInterval) -> [Motion] {
        guard abs(seconds) >= 1 else { return self }
        return map { motion in
            var motion = motion
            motion.span = Footage(start: motion.span.start + seconds, end: motion.span.end + seconds)
            return motion
        }
    }
}

/// How much of a stretch of footage has come, and when that's all of it.
struct CopyGauge {
    let span: Footage
    private var last: UInt32?
    private(set) var reached: Date

    init(span: Footage) { (self.span, reached) = (span, span.start) }

    /// Takes a picture as it arrives. Says whether it belongs to the stretch.
    mutating func add(_ frame: Frame) -> Bool {
        if let last { reached += Pacer.step(from: last, to: frame.time) }
        last = frame.time
        // It may be more exact, or say that something's missing in between.
        if let taken = frame.taken, taken > span.start - 60, taken < span.end + 60 { reached = taken }
        return reached < span.end
    }

    var part: Double { min(1, max(0, reached.timeIntervalSince(span.start) / max(1, span.end.timeIntervalSince(span.start)))) }
}
