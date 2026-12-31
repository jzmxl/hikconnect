import Foundation

/// Where a camera goes while it's dragged about the wall. It takes the place of
/// whichever one the finger is over, and the others make room.
struct Carry {
    private let id: Int
    /// What the finger was last over.
    private var over: Int?
    /// When and where the finger was as the others last made room.
    private var last: (at: Date, finger: CGPoint)?

    init(_ id: Int) { (self.id, over) = (id, id) }

    /// The camera whose place it should take now, if any.
    mutating func step(to finger: CGPoint, over frames: [Int: CGRect], now: Date) -> Int? {
        // The last move has to finish, or things under the finger are still passing by.
        if let last, now.timeIntervalSince(last.at) <= 0.25 { return nil }
        let under = frames.first { $0.value.contains(finger) }?.key
        if under == over {
            // Still over the one that made room, wherever that is now: either it only
            // reaches this far, or the finger has come back for the place it had.
            guard let under, under != id, let last, distance(finger, last.finger) > 24,
                  let there = frames[under], let here = frames[id], distance(finger, there.middle) < distance(finger, here.middle) else { return nil }
        }
        over = under
        return under == id ? nil : under
    }

    /// The others have just made room.
    mutating func moved(at finger: CGPoint, now: Date) { last = (now, finger) }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(Double(a.x - b.x), Double(a.y - b.y)) }
}

private extension CGRect {
    var middle: CGPoint { CGPoint(x: midX, y: midY) }
}
