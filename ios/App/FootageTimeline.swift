import SwiftUI

/// A strip of time to drag through. Hatched stretches have footage, and each
/// block is something that moved, in the colour of what it was. The line in the
/// middle marks the time being shown, and the right-hand end is now.
struct FootageTimeline: UIViewRepresentable {
    let time: Date
    let now: Date
    let footage: [Footage]
    let motion: [Motion]
    /// The colour of the line in the middle.
    let line: Color
    let onDrag: (Date) -> Void
    let onRelease: (Date) -> Void

    func makeUIView(context _: Context) -> TimelineScroller { TimelineScroller(now: now) }

    func updateUIView(_ view: TimelineScroller, context _: Context) {
        view.onDrag = onDrag
        view.onRelease = onRelease
        view.update(time: time, now: now, footage: footage, motion: motion, line: UIColor(line))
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

    func update(time: Date, now: Date, footage: [Footage], motion: [Motion], line: UIColor) {
        self.now = now
        strip.now = now
        strip.footage = footage
        strip.motion = motion
        strip.line = line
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
    var motion: [Motion] = []
    var line = UIColor.white
    var pointsPerSecond = 4.0 / 60

    private static let steps: [Double] = [60, 300, 600, 1800, 3600, 3 * 3600, 6 * 3600, 12 * 3600, 86400]
    private static let label: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: UIColor(white: 1, alpha: 0.6),
    ]
    private static let colours = Dictionary(uniqueKeysWithValues: Motion.Kind.allCases.map { ($0, UIColor($0.hue)) })
    private static let symbols = Dictionary(uniqueKeysWithValues: Motion.Kind.allCases.map {
        ($0, UIImage(systemName: $0.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))?.withTintColor(.black, renderingMode: .alwaysOriginal))
    })
    private static let hatchSize = 7.0
    private static let hatch: UIColor = {
        let size = hatchSize
        return UIColor(patternImage: UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { _ in
            UIColor(white: 1, alpha: 0.09).setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: size, height: size))
            let lines = UIBezierPath()
            for x in [-size, 0, size] {
                lines.move(to: CGPoint(x: x - 1, y: size + 1))
                lines.addLine(to: CGPoint(x: x + size + 1, y: -1))
            }
            lines.lineWidth = 1.6
            UIColor(white: 1, alpha: 0.1).setStroke()
            lines.stroke()
        })
    }()

    override func draw(_: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let middle = bounds.midX
        func x(_ date: Date) -> Double { middle + date.timeIntervalSince(time) * pointsPerSecond }
        let bar = CGRect(x: 0, y: 8, width: bounds.width, height: bounds.height - 30)

        // Time goes on where nothing was recorded.
        UIColor(white: 1, alpha: 0.14).setFill()
        UIRectFill(CGRect(x: 0, y: bar.midY - 1, width: max(0, min(bounds.width, x(now))), height: 2))

        /// The part of it that's in sight, and a little more so its ends stay out of sight.
        func place(_ span: Footage, atLeast least: Double) -> CGRect? {
            let left = max(-30, x(span.start)), right = min(bounds.width + 30, x(span.end))
            guard right >= left, right > -30, left < bounds.width + 30 else { return nil }
            return CGRect(x: left, y: bar.minY, width: max(least, right - left), height: bar.height)
        }
        // The lines move with the footage.
        context.setPatternPhase(CGSize(width: x(Date(timeIntervalSinceReferenceDate: 0)).truncatingRemainder(dividingBy: Self.hatchSize), height: 0))
        for stretch in footage {
            guard let place = place(stretch, atLeast: 1.5) else { continue }
            let shape = UIBezierPath(roundedRect: place, cornerRadius: min(9, place.width / 2))
            context.setBlendMode(.clear)
            shape.fill()
            context.setBlendMode(.normal)
            Self.hatch.setFill()
            shape.fill()
        }

        // Rules someone drew matter most, so they go on top.
        for isRule in [false, true] {
            for one in motion {
                guard let kind = one.known.first, Motion.Kind.rules.contains(kind) == isRule, let place = place(one.span, atLeast: 5) else { continue }
                // A gap around each keeps neighbours apart.
                context.setBlendMode(.clear)
                UIBezierPath(roundedRect: place.insetBy(dx: -1.5, dy: 0), cornerRadius: min(9, place.width / 2 + 1.5)).fill()
                context.setBlendMode(.normal)
                Self.colours[kind]?.setFill()
                UIBezierPath(roundedRect: place, cornerRadius: min(9, place.width / 2)).fill()
                if place.width >= 30, let symbol = Self.symbols[kind] ?? nil {
                    symbol.draw(at: CGPoint(x: place.midX - symbol.size.width / 2, y: place.midY - symbol.size.height / 2))
                }
            }
        }

        let step = Self.steps.first { $0 * pointsPerSecond >= 72 } ?? 86400
        var tick = (time.timeIntervalSinceReferenceDate - middle / pointsPerSecond) / step
        tick.round(.down)
        while true {
            let date = Date(timeIntervalSinceReferenceDate: tick * step)
            let at = x(date)
            if at > bounds.width + 40 || date > now { break }
            let isMidnight = NVRTime.startOfDay(date) == date
            let text = NSAttributedString(string: isMidnight ? TimeText.day(date, now: now) : TimeText.short(date), attributes: Self.label)
            text.draw(at: CGPoint(x: at - text.size().width / 2, y: bar.maxY + 6))
            tick += 1
        }

        let needle = CGRect(x: middle - 1.5, y: 0, width: 3, height: bar.maxY + 3)
        context.setBlendMode(.clear)
        UIRectFill(needle.insetBy(dx: -1.5, dy: 0))
        context.setBlendMode(.normal)
        line.setFill()
        UIBezierPath(roundedRect: needle, byRoundingCorners: [.bottomLeft, .bottomRight], cornerRadii: CGSize(width: 1.5, height: 1.5)).fill()
    }
}

extension View {
    /// Time runs on past both edges of the screen.
    func fadingEdges() -> some View {
        mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.07),
                                   .init(color: .black, location: 0.93), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
        }
    }
}
