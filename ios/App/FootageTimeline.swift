import SwiftUI

/// A strip of time to drag through. Lighter stretches have footage, and bright
/// ones have motion. The line in the middle marks the time being shown, and the
/// right-hand end is now.
struct FootageTimeline: UIViewRepresentable {
    let time: Date
    let now: Date
    let footage: [Footage]
    let motion: [Motion]
    let theme: Theme
    let onDrag: (Date) -> Void
    let onRelease: (Date) -> Void

    func makeUIView(context _: Context) -> TimelineScroller { TimelineScroller(now: now) }

    func updateUIView(_ view: TimelineScroller, context _: Context) {
        view.onDrag = onDrag
        view.onRelease = onRelease
        view.update(time: time, now: now, footage: footage, motion: motion.map(\.span), accent: UIColor(theme.accent))
    }
}

final class TimelineScroller: UIView, UIScrollViewDelegate {
    static let daysBack = 180.0

    var onDrag: (Date) -> Void = { _ in }
    var onRelease: (Date) -> Void = { _ in }
    private let scroll = UIScrollView()
    private let strip = TimelineStrip()
    private let origin: Date
    private var now: Date
    private var isFollowing = false // moved by us, not by a finger
    private var isDragging = false
    private var isPinching = false

    init(now: Date) {
        self.now = now
        origin = NVRTime.startOfDay(now - Self.daysBack * 86400)
        super.init(frame: .zero)
        strip.isOpaque = false
        strip.isUserInteractionEnabled = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .fast
        scroll.scrollsToTop = false
        scroll.delegate = self
        addSubview(strip)
        addSubview(scroll)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        isAccessibilityElement = true
        accessibilityIdentifier = "timeline"
        accessibilityLabel = "Recordings"
        accessibilityHint = "Swipe up or down to move five minutes"
        accessibilityTraits = .adjustable
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    private var centre: Date { origin + scroll.contentOffset.x / strip.pointsPerSecond }

    override func layoutSubviews() {
        super.layoutSubviews()
        let time = strip.time
        (scroll.frame, strip.frame) = (bounds, bounds)
        follow(time)
    }

    func update(time: Date, now: Date, footage: [Footage], motion: [Footage], accent: UIColor) {
        self.now = now
        strip.now = now
        strip.footage = footage
        strip.motion = motion
        strip.accent = accent
        if isDragging || isPinching { strip.setNeedsDisplay() } else { follow(time) }
    }

    private func follow(_ time: Date) {
        isFollowing = true
        scroll.contentSize = CGSize(width: now.timeIntervalSince(origin) * strip.pointsPerSecond + bounds.width, height: bounds.height)
        scroll.contentOffset.x = max(0, time.timeIntervalSince(origin) * strip.pointsPerSecond)
        isFollowing = false
        show(time)
    }

    private func show(_ time: Date) {
        strip.time = time
        strip.setNeedsDisplay()
        accessibilityValue = "\(TimeText.day(time, now: now)), \(TimeText.time(time))"
    }

    func scrollViewWillBeginDragging(_: UIScrollView) { if !isPinching { isDragging = true } }

    func scrollViewDidScroll(_: UIScrollView) {
        guard !isFollowing, !isPinching, isDragging else { return }
        let time = min(centre, now)
        show(time)
        onDrag(time)
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate: Bool) { if !willDecelerate { release() } }
    func scrollViewDidEndDecelerating(_: UIScrollView) { release() }

    private func release() {
        guard isDragging, !isPinching else { return }
        isDragging = false
        onRelease(min(centre, now))
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            isPinching = true
            scroll.panGestureRecognizer.isEnabled = false
        case .changed:
            strip.pointsPerSecond = min(2, max(0.008, strip.pointsPerSecond * pinch.scale))
            pinch.scale = 1
            follow(strip.time)
        default:
            scroll.panGestureRecognizer.isEnabled = true
            isPinching = false
            if isDragging {
                isDragging = false
                onRelease(strip.time)
            }
        }
    }

    override func accessibilityIncrement() { onRelease(min(strip.time + 300, now)) }
    override func accessibilityDecrement() { onRelease(strip.time - 300) }
}

private final class TimelineStrip: UIView {
    var time = Date.now
    var now = Date.now
    var footage: [Footage] = []
    var motion: [Footage] = []
    var accent = UIColor.white
    var pointsPerSecond = 4.0 / 60

    private static let steps: [Double] = [60, 300, 600, 1800, 3600, 3 * 3600, 6 * 3600, 12 * 3600, 86400]
    private static let label: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: UIColor(white: 0.7, alpha: 1),
    ]

    override func draw(_: CGRect) {
        let middle = bounds.midX
        func x(_ date: Date) -> Double { middle + date.timeIntervalSince(time) * pointsPerSecond }
        let bar = CGRect(x: 0, y: 22, width: bounds.width, height: bounds.height - 30)

        UIColor(white: 1, alpha: 0.1).setFill()
        UIRectFill(CGRect(x: 0, y: bar.minY, width: max(0, min(bounds.width, x(now))), height: bar.height))
        func fill(_ stretch: Footage) {
            let left = max(0, x(stretch.start)), right = min(bounds.width, x(stretch.end))
            if right > left { UIRectFill(CGRect(x: left, y: bar.minY, width: max(1.5, right - left), height: bar.height)) }
        }
        accent.withAlphaComponent(0.34).setFill()
        footage.forEach(fill)
        accent.setFill()
        motion.forEach(fill)

        let step = Self.steps.first { $0 * pointsPerSecond >= 64 } ?? 86400
        var tick = (time.timeIntervalSinceReferenceDate - middle / pointsPerSecond) / step
        tick.round(.down)
        while true {
            let date = Date(timeIntervalSinceReferenceDate: tick * step)
            let at = x(date)
            if at > bounds.width + 40 || date > now { break }
            UIColor(white: 0, alpha: 0.5).setFill()
            UIRectFill(CGRect(x: at, y: bar.minY, width: 1, height: bar.height))
            let isMidnight = NVRTime.startOfDay(date) == date
            let text = NSAttributedString(string: isMidnight ? TimeText.day(date, now: now) : TimeText.short(date), attributes: Self.label)
            text.draw(at: CGPoint(x: at - text.size().width / 2, y: 4))
            tick += 1
        }

        UIColor.white.setFill()
        UIBezierPath(roundedRect: CGRect(x: middle - 1.5, y: bar.minY - 4, width: 3, height: bar.height + 8), cornerRadius: 1.5).fill()
    }
}
