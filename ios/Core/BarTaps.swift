import Foundation

/// Tells what a finger on the playback bar means: one, two or three taps, or a
/// second one that slides up or down. Dragging sideways is for the bar itself.
struct BarTaps {
    /// Which of them to look for. Without the third there's no waiting after the second.
    struct Choices: Equatable {
        var twice = true
        var thrice = true
        var slides = true
    }

    enum Act: Equatable {
        case nothing
        /// Something may still follow. Ask again after `gap`.
        case wait
        case pick, closer, wider
        case slideBegan
        /// How far down it is from where it began, in points.
        case slide(Double)
        case slideEnded
    }

    /// The longest there may be between two taps, and for one.
    static let gap = 0.3, longest = 0.35
    var choices = Choices()
    private var count = 0
    private var finger: (at: CGPoint, since: Date)?
    /// The first tap's place, as the rest have to be near it, and when the last one ended.
    private var last: (at: CGPoint, ended: Date)?
    private var isSliding = false

    /// `counts` is false if it only stops the bar as it glides.
    mutating func down(at place: CGPoint, now: Date, counts: Bool = true) {
        if let last, now.timeIntervalSince(last.ended) > Self.gap || hypot(Double(place.x - last.at.x), Double(place.y - last.at.y)) > 50 { forget() }
        guard counts else { return forget() }
        finger = (place, now)
    }

    mutating func moved(to place: CGPoint) -> Act {
        guard let from = finger?.at else { return .nothing }
        let across = abs(Double(place.x - from.x)), down = Double(place.y - from.y)
        if isSliding { return .slide(down) }
        if count == 1, choices.slides, abs(down) > 6, abs(down) > across {
            isSliding = true
            finger?.at = place // it goes on from here without a jump
            return .slideBegan
        }
        if hypot(across, down) > 12 { forget() }
        return .nothing
    }

    mutating func up(now: Date) -> Act {
        guard let finger else { return .nothing }
        if isSliding {
            forget()
            return .slideEnded
        }
        guard now.timeIntervalSince(finger.since) <= Self.longest else {
            forget()
            return .nothing
        }
        count += 1
        last = (last?.at ?? finger.at, now)
        self.finger = nil
        let most = choices.thrice ? 3 : choices.twice || choices.slides ? 2 : 1
        return count < most ? .wait : settle()
    }

    /// Nothing has followed for a while.
    mutating func waited(now: Date) -> Act {
        guard finger == nil, let last, now.timeIntervalSince(last.ended) >= Self.gap - 0.01 else { return .nothing }
        return settle()
    }

    /// Another finger has joined, or something else has taken over.
    mutating func cancel() -> Act {
        defer { forget() }
        return isSliding ? .slideEnded : .nothing
    }

    private mutating func settle() -> Act {
        defer { forget() }
        switch count {
        case 1: return .pick
        case 2: return choices.twice ? .closer : .nothing
        case 3: return .wider
        default: return .nothing
        }
    }

    private mutating func forget() { (count, finger, last, isSliding) = (0, nil, nil, false) }
}
