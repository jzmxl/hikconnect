import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// A strip of time to drag through. Hatched stretches have footage, and each
/// block is something that moved, in the colour of what it was. The line in the
/// middle marks the time being shown, and the right-hand end is now. Tapping
/// and sliding look closer or further away, as chosen in Settings.
struct FootageTimeline: UIViewRepresentable {
    static let twiceKey = "barTwice", thriceKey = "barThrice", slidesKey = "barSlides", ticksKey = "barTicks"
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
    @AppStorage(twiceKey) private var twice = true
    @AppStorage(thriceKey) private var thrice = true
    @AppStorage(slidesKey) private var slides = true
    @AppStorage(ticksKey) private var ticks = true

    func makeUIView(context _: Context) -> TimelineScroller { TimelineScroller(now: now) }

    func updateUIView(_ view: TimelineScroller, context: Context) {
        view.onDrag = onDrag
        view.onRelease = onRelease
        view.onPick = onPick
        view.onZoom = { zoom = $0 }
        view.choose(BarTaps.Choices(twice: twice, thrice: thrice, slides: slides))
        view.ticks = ticks ? view.ticks ?? BarTicks() : nil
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
    /// With two fingers, or one that slides
    private var isPinching = false
    private var slidFrom = BarZoom.normal
    /// None if they aren't wanted
    var ticks: BarTicks? { didSet { if ticks == nil { knocks = [] } } }
    /// From the lightest to the firmest, kept ready while the bar moves
    private var knocks: [UIImpactFeedbackGenerator] = []
    private let taps = TapReader(target: nil, action: nil)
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
        let two = UITapGestureRecognizer(target: self, action: #selector(goOut))
        two.numberOfTouchesRequired = 2
        addGestureRecognizer(two)
        taps.counts = { [weak self] in self?.isDragging == false && self?.isPinching == false }
        taps.onAct = { [weak self] in self?.act($0, at: $1) }
        addGestureRecognizer(taps)
        isAccessibilityElement = true
        accessibilityIdentifier = "timeline"
        accessibilityLabel = "Recordings"
        accessibilityHint = "Swipe up or down to move five minutes"
        accessibilityTraits = .adjustable
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Zoom in") { [weak self] _ in self?.goIn(); return true },
            UIAccessibilityCustomAction(name: "Zoom out") { [weak self] _ in self?.goOut(); return true },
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

    private func goIn() { onZoom(BarZoom.closer(than: goal)) }
    @objc private func goOut() { onZoom(BarZoom.wider(than: goal)) }
    func choose(_ choices: BarTaps.Choices) { taps.reader.choices = choices }

    private func act(_ act: BarTaps.Act, at place: Double) {
        switch act {
        case .nothing, .wait: break
        case .pick: if let motion = strip.motion(at: place) { onPick(motion) }
        case .closer: goIn()
        case .wider: goOut()
        case .slideBegan:
            guard !isPinching else { return }
            beginResizing()
            slidFrom = strip.pointsPerSecond
        case .slide(let down):
            guard isPinching else { return }
            strip.pointsPerSecond = BarZoom.slid(down, from: slidFrom)
            follow(strip.time)
        case .slideEnded: if isPinching { endResizing() }
        }
    }

    private func beginResizing() {
        stopZooming()
        isPinching = true
        scroll.panGestureRecognizer.isEnabled = false
    }

    private func endResizing() {
        scroll.panGestureRecognizer.isEnabled = true
        isPinching = false
        keepZoom()
        if isDragging {
            isDragging = false
            onRelease(strip.time)
        }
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
        guard ticks != nil else { return }
        ticks?.began(at: strip.time, end: now)
        if knocks.isEmpty { knocks = [.light, .rigid, .medium, .heavy].map { UIImpactFeedbackGenerator(style: $0) } }
        for knock in knocks { knock.prepare() }
    }

    func scrollViewDidScroll(_: UIScrollView) {
        guard !isFollowing, !isPinching, isDragging else { return }
        let time = min(centre, now)
        feel(from: strip.time, to: time)
        show(time)
        onDrag(time)
    }

    private func feel(from old: Date, to new: Date) {
        guard knocks.count == 4, let tick = ticks?.moved(from: old, to: new, zoom: strip.pointsPerSecond, end: now, events: strip.motion.map(\.span.start),
                                                         clock: CACurrentMediaTime()) else { return }
        let (knock, strength) = switch tick {
        case .small: (knocks[0], 0.55)
        case .large: (knocks[1], 0.8)
        case .event: (knocks[2], 1.0)
        case .end: (knocks[3], 1.0)
        }
        knock.impactOccurred(intensity: strength)
        knock.prepare()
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
        case .began: beginResizing()
        case .changed:
            strip.pointsPerSecond = min(BarZoom.all.upperBound, max(BarZoom.all.lowerBound, strip.pointsPerSecond * pinch.scale))
            pinch.scale = 1
            follow(strip.time)
        default: if isPinching { endResizing() }
        }
    }

    override func accessibilityIncrement() { onRelease(min(strip.time + 300, now)) }
    override func accessibilityDecrement() { onRelease(strip.time - 300) }
}

/// Reads taps, and a second one that slides. It never stands in the way of anything
/// else, and nothing else stops it.
private final class TapReader: UIGestureRecognizer {
    var reader = BarTaps()
    /// Whether the next one is a tap, and not only to stop the bar.
    var counts: () -> Bool = { true }
    /// What it meant, and how far across it was.
    var onAct: (BarTaps.Act, Double) -> Void = { _, _ in }
    private var place = 0.0

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by _: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first, touches.count == 1, event.touches(for: self)?.count ?? 1 == 1 else { return tell(reader.cancel()) }
        place = touch.location(in: view).x
        reader.down(at: touch.location(in: nil), now: time(touch.timestamp), counts: counts())
    }

    /// When it really happened, however busy the phone was since.
    private func time(_ since: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: since) }

    override func touchesMoved(_ touches: Set<UITouch>, with _: UIEvent) {
        if let touch = touches.first { tell(reader.moved(to: touch.location(in: nil))) }
    }

    override func touchesEnded(_: Set<UITouch>, with event: UIEvent) { tell(reader.up(now: time(event.timestamp))) }
    override func touchesCancelled(_: Set<UITouch>, with _: UIEvent) { tell(reader.cancel()) }

    private func tell(_ act: BarTaps.Act) {
        if act == .wait {
            DispatchQueue.main.asyncAfter(deadline: .now() + BarTaps.gap) { [weak self] in
                guard let self else { return }
                tell(reader.waited(now: time(ProcessInfo.processInfo.systemUptime)))
            }
        } else if act != .nothing {
            onAct(act, place)
        }
    }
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

    private static let steps: [Double] = [60, 120, 300, 600, 1800, 3600, 3 * 3600, 6 * 3600, 12 * 3600, 86400]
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
