import SwiftUI

/// A strip of time to drag through. Hatched stretches have footage, and each
/// block is something that moved, in the colour of what it was. The line in the
/// middle marks the time being shown, and the right-hand end is now. A double tap
/// looks closer, and a tap with two fingers further away.
struct FootageTimeline: UIViewRepresentable {
    let time: Date
    let now: Date
    let footage: [Footage]
    let motion: [Motion]
    /// The colour of the line in the middle.
    let line: Color
    /// Points for each second
    @Binding var zoom: Double
    let onDrag: (Date) -> Void
    let onRelease: (Date) -> Void
    /// One of the blocks was tapped.
    let onPick: (Motion) -> Void

    func makeUIView(context _: Context) -> TimelineScroller { TimelineScroller(now: now) }

    func updateUIView(_ view: TimelineScroller, context: Context) {
        view.onDrag = onDrag
        view.onRelease = onRelease
        view.onPick = onPick
        view.onZoom = { zoom = $0 }
        view.wear(context.environment.theme)
        view.zoom(to: zoom)
        view.update(time: time, now: now, footage: footage, motion: motion, line: UIColor(line))
    }
}

final class TimelineScroller: UIView, UIScrollViewDelegate {
    static let daysBack = 180.0

    var onDrag: (Date) -> Void = { _ in }
    var onRelease: (Date) -> Void = { _ in }
    var onPick: (Motion) -> Void = { _ in }
    var onZoom: (Double) -> Void = { _ in }
    private let scroll = UIScrollView()
    private let strip = TimelineStrip()
    private let origin: Date
    private var now: Date
    private var isFollowing = false // moved by us, not by a finger
    private var isDragging = false
    private var isPinching = false
    /// How close it is, or will be once it has moved there.
    private var goal = BarZoom.normal
    private var movement: (link: CADisplayLink, from: Double, began: CFTimeInterval)?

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
        let closer = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
        closer.numberOfTapsRequired = 2
        let wider = UITapGestureRecognizer(target: self, action: #selector(tappedWithTwo))
        wider.numberOfTouchesRequired = 2
        let pick = UITapGestureRecognizer(target: self, action: #selector(tapped))
        pick.require(toFail: closer)
        for tap in [closer, wider, pick] { addGestureRecognizer(tap) }
        isAccessibilityElement = true
        accessibilityIdentifier = "timeline"
        accessibilityLabel = "Recordings"
        accessibilityHint = "Swipe up or down to move five minutes"
        accessibilityTraits = .adjustable
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Zoom in") { [weak self] _ in self?.tappedTwice(); return true },
            UIAccessibilityCustomAction(name: "Zoom out") { [weak self] _ in self?.tappedWithTwo(); return true },
        ]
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

    func wear(_ theme: Theme) { if strip.theme != theme { strip.theme = theme } }

    // MARK: Closer and further away

    /// Goes there smoothly, with the time in the middle staying where it is.
    func zoom(to new: Double) {
        guard new != goal, !isPinching else { return }
        goal = new
        movement?.link.invalidate()
        movement = nil
        if isDragging { // it was still gliding
            isFollowing = true
            scroll.setContentOffset(scroll.contentOffset, animated: false)
            (isFollowing, isDragging) = (false, false)
        }
        guard window != nil, bounds.width > 0, !UIAccessibility.isReduceMotionEnabled else {
            strip.pointsPerSecond = new
            return follow(strip.time)
        }
        let link = CADisplayLink(target: self, selector: #selector(zoomOn))
        movement = (link, strip.pointsPerSecond, CACurrentMediaTime())
        link.add(to: .main, forMode: .common)
    }

    @objc private func zoomOn() {
        guard let movement else { return }
        let part = min(1, (CACurrentMediaTime() - movement.began) / 0.4), eased = 1 - pow(1 - part, 3)
        strip.pointsPerSecond = part < 1 ? movement.from * pow(goal / movement.from, eased) : goal
        if part == 1 { stopZooming() }
        follow(strip.time)
    }

    private func stopZooming() {
        movement?.link.invalidate()
        movement = nil
    }

    /// Wherever it had got to, a finger has taken over.
    private func keepZoom() {
        stopZooming()
        goal = strip.pointsPerSecond
        onZoom(goal)
    }

    @objc private func tappedTwice() { onZoom(BarZoom.closer(than: goal)) }
    @objc private func tappedWithTwo() { onZoom(BarZoom.wider(than: goal)) }
    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        if let motion = strip.motion(at: tap.location(in: strip).x) { onPick(motion) }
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

    func scrollViewWillBeginDragging(_: UIScrollView) {
        guard !isPinching else { return }
        if movement != nil { keepZoom() }
        isDragging = true
    }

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
            stopZooming()
            isPinching = true
            scroll.panGestureRecognizer.isEnabled = false
        case .changed:
            strip.pointsPerSecond = min(BarZoom.all.upperBound, max(BarZoom.all.lowerBound, strip.pointsPerSecond * pinch.scale))
            pinch.scale = 1
            follow(strip.time)
        default:
            scroll.panGestureRecognizer.isEnabled = true
            isPinching = false
            keepZoom()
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
    var pointsPerSecond = BarZoom.normal
    var theme = Theme.named("") {
        didSet { colours = Self.colours(theme) }
    }
    private var colours = TimelineStrip.colours(.named(""))

    private static let steps: [Double] = [60, 300, 600, 1800, 3600, 3 * 3600, 6 * 3600, 12 * 3600, 86400]
    private static let label: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: UIColor(white: 1, alpha: 0.6),
    ]
    private static func colours(_ theme: Theme) -> [Motion.Kind: UIColor] {
        Dictionary(uniqueKeysWithValues: Motion.Kind.allCases.map { ($0, UIColor(theme.hue(of: $0))) })
    }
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

    /// The block at a place, or beside it: most are narrower than a finger.
    func motion(at place: Double) -> Motion? {
        func distance(_ one: Motion) -> Double {
            let left: Double = bounds.midX + one.span.start.timeIntervalSince(time) * pointsPerSecond
            let right: Double = max(left + 6, bounds.midX + one.span.end.timeIntervalSince(time) * pointsPerSecond)
            return max(0, left - place, place - right)
        }
        // Of two under the finger, the later one is drawn on top.
        return motion.reversed().min { distance($0) < distance($1) }.flatMap { distance($0) <= 16 ? $0 : nil }
    }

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
                guard let kind = one.known.first, Motion.Kind.rules.contains(kind) == isRule, let place = place(one.span, atLeast: 6) else { continue }
                // A gap around each keeps neighbours apart.
                context.setBlendMode(.clear)
                UIBezierPath(roundedRect: place.insetBy(dx: -1.5, dy: 0), cornerRadius: min(9, place.width / 2 + 1.5)).fill()
                context.setBlendMode(.normal)
                colours[kind]?.setFill()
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
