import SwiftUI

/// Holding a camera lifts it off the wall. The others make room as it's dragged.
@MainActor @Observable final class Mover {
    /// The camera that's lifted, where its middle is, and its size.
    private(set) var lifted: Int?
    private(set) var at = CGPoint.zero
    private(set) var size = CGSize.zero
    /// Where each camera is on the wall.
    @ObservationIgnored var frames: [Int: CGRect] = [:]
    /// Moves one camera to another's place, if it can go there.
    @ObservationIgnored var onMove: (Int, Int) -> Bool = { _, _ in false }
    /// It's been put down. True if it was last held over somewhere it can't go.
    @ObservationIgnored var onDrop: (Bool) -> Void = { _ in }

    /// From the finger to the middle of the picture.
    @ObservationIgnored private var grip = CGSize.zero
    @ObservationIgnored private var over: Int?
    @ObservationIgnored private var movedAt = Date.distantPast
    @ObservationIgnored private var isRefused = false

    func lift(at finger: CGPoint) -> Bool {
        guard lifted == nil, let (id, frame) = frames.first(where: { $0.value.contains(finger) }) else { return false }
        grip = CGSize(width: frame.midX - finger.x, height: frame.midY - finger.y)
        at = CGPoint(x: frame.midX, y: frame.midY)
        (size, over, isRefused) = (frame.size, id, false)
        withAnimation(.snappy(duration: 0.2)) { lifted = id }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        return true
    }

    func drag(to finger: CGPoint) {
        guard let lifted else { return }
        let new = CGPoint(x: finger.x + grip.width, y: finger.y + grip.height)
        if new != at { at = new }
        // The last move has to finish, or things under the finger are still passing by.
        guard Date.now.timeIntervalSince(movedAt) > 0.25 else { return }
        let under = frames.first { $0.value.contains(finger) }?.key
        guard under != over else { return }
        over = under
        // Over a gap nothing changes: it's still where it couldn't go.
        guard let under else { return }
        isRefused = false
        guard under != lifted else { return }
        isRefused = !withAnimation(.snappy(duration: 0.25)) { onMove(lifted, under) }
        guard !isRefused else { return }
        movedAt = .now
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func drop() {
        guard let id = lifted else { return }
        withAnimation(.snappy(duration: 0.2)) {
            if let frame = frames[id] { at = CGPoint(x: frame.midX, y: frame.midY) }
        } completion: {
            self.lifted = nil
        }
        onDrop(isRefused)
    }
}

/// Goes behind the wall, and tells the mover about a finger that holds still and
/// then moves. Scrolls when that gets near the top or bottom.
struct HoldToMove: UIViewRepresentable {
    let mover: Mover

    func makeUIView(context _: Context) -> Catcher { Catcher(mover) }
    func updateUIView(_: Catcher, context _: Context) {}

    final class Catcher: UIView, UIGestureRecognizerDelegate {
        private let mover: Mover
        private let hold = UILongPressGestureRecognizer()
        private weak var scroller: UIScrollView?
        private var ticks: CADisplayLink?

        init(_ mover: Mover) {
            self.mover = mover
            super.init(frame: .zero)
            hold.minimumPressDuration = 0.35
            hold.delegate = self
            hold.addTarget(self, action: #selector(held))
        }

        @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            scroller?.removeGestureRecognizer(hold)
            scroller = nil
            guard window != nil else { return finish() }
            var view = superview
            while let next = view, !(next is UIScrollView) { view = next.superview }
            scroller = view as? UIScrollView
            scroller?.addGestureRecognizer(hold)
        }

        /// Taps on cameras are gestures too, and mustn't rule this one out.
        func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other !== scroller?.panGestureRecognizer
        }

        @objc private func held() {
            switch hold.state {
            case .began:
                guard mover.lift(at: hold.location(in: self)) else {
                    hold.isEnabled = false // lets go
                    hold.isEnabled = true
                    return
                }
                scroller?.panGestureRecognizer.isEnabled = false
                ticks = CADisplayLink(target: self, selector: #selector(tick))
                ticks?.add(to: .main, forMode: .common)
            case .ended, .cancelled, .failed: finish()
            default: break
            }
        }

        private func finish() {
            guard ticks != nil else { return }
            ticks?.invalidate()
            ticks = nil
            scroller?.panGestureRecognizer.isEnabled = true
            mover.drop()
        }

        @objc private func tick(_ link: CADisplayLink) {
            if let scroller, let outside = scroller.superview {
                let y = hold.location(in: outside).y, edge = 80.0
                let above = scroller.frame.minY + edge - y, below = y - scroller.frame.maxY + edge
                let speed = above > 0 ? -min(above, edge) : below > 0 ? min(below, edge) : 0
                let top = -scroller.adjustedContentInset.top
                let bottom = max(top, scroller.contentSize.height + scroller.adjustedContentInset.bottom - scroller.bounds.height)
                let new = min(bottom, max(top, scroller.contentOffset.y + speed * 9 * (link.targetTimestamp - link.timestamp)))
                if speed != 0, new != scroller.contentOffset.y { scroller.contentOffset.y = new }
            }
            mover.drag(to: hold.location(in: self))
        }
    }
}

/// Rows of pictures as wide as each other, each row as tall as its tallest.
struct Wall: Layout {
    let columns: Int
    let gap: Double
    /// The first is as wide as the wall. So is the last, if it's left on its own.
    var hasLead = false

    /// Which ones go in each row.
    static func rows(of count: Int, columns: Int, hasLead: Bool) -> [Range<Int>] {
        let lead = hasLead && count > 0 && columns > 1 ? 1 : 0
        return (lead == 1 ? [0..<1] : []) + stride(from: lead, to: count, by: columns).map { $0..<min($0 + columns, count) }
    }

    private func rows(_ subviews: Subviews, all: Double) -> [(range: Range<Int>, width: Double, height: Double)] {
        Self.rows(of: subviews.count, columns: columns, hasLead: hasLead).map { range in
            let across = hasLead && range.count == 1 ? 1 : columns
            let width = (all - gap * Double(across - 1)) / Double(across)
            return (range, width, range.map { subviews[$0].sizeThatFits(ProposedViewSize(width: width, height: nil)).height }.max() ?? 0)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let all = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 0)).width
        let rows = rows(subviews, all: all)
        return CGSize(width: all, height: rows.map(\.height).reduce(0, +) + gap * Double(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, all: bounds.width) {
            for (column, i) in row.range.enumerated() {
                subviews[i].place(at: CGPoint(x: bounds.minX + Double(column) * (row.width + gap), y: y),
                                  proposal: ProposedViewSize(width: row.width, height: nil))
            }
            y += row.height + gap
        }
    }
}
