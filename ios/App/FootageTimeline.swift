import CoreMotion
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// A metal drum of time to turn. A line glows where there's footage, and each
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
    private let metal = DrumMetal()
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
        addSubview(metal)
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
        (scroll.frame, strip.frame, metal.frame) = (bounds, bounds, TimelineStrip.drum(in: bounds))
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

    func wear(_ theme: Theme) {
        guard strip.theme != theme else { return }
        strip.theme = theme
        metal.glow = UIColor(theme.accent)
    }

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

fileprivate final class TimelineStrip: UIView {
    var time = Date.now
    var now = Date.now
    var footage: [Footage] = []
    var motion: [Motion] = []
    var line = UIColor.white
    var pointsPerSecond = BarZoom.normal
    var theme = Theme.named("") {
        didSet { (colours, accent) = (Self.colours(theme), UIColor(theme.accent)) }
    }
    private var accent = UIColor.white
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
    /// The block at a place, or beside it: most are narrower than a finger.
    func motion(at place: Double) -> Motion? {
        func distance(_ one: Motion) -> Double {
            let left = x(one.span.start), right = max(left + 6, x(one.span.end))
            return max(0, left - place, place - right)
        }
        // Of two under the finger, the later one is drawn on top.
        return motion.reversed().min { distance($0) < distance($1) }.flatMap { distance($0) <= 16 ? $0 : nil }
    }

    private var drum: Drum { Drum(width: bounds.width) }

    private func x(_ date: Date) -> Double { drum.seen(date.timeIntervalSince(time) * pointsPerSecond) }

    /// The drum itself, without the times under it. It's thinner when the phone is sideways.
    static func drum(in bounds: CGRect) -> CGRect { CGRect(x: 8, y: 8, width: max(0, bounds.width - 16), height: max(0, bounds.height - 30)) }
    static let corner = 14.0
    /// From the drum's rim to the groove that has the events
    static func rim(_ height: Double) -> Double { height > 50 ? 15 : 8 }

    /// Every one of these from the left of the drum to the right, but none that's still to come.
    private func each(_ step: Double, _ body: (Date, Double) -> Void) {
        let reach = drum.reach / pointsPerSecond, middle = time.timeIntervalSinceReferenceDate
        var tick = ((middle - reach) / step).rounded(.up)
        while tick * step <= min(middle + reach, now.timeIntervalSinceReferenceDate) {
            let date = Date(timeIntervalSinceReferenceDate: tick * step)
            body(date, drum.facing(date.timeIntervalSince(time) * pointsPerSecond))
            tick += 1
        }
    }

    override func draw(_: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), bounds.width > 16, bounds.height > 40 else { return }
        let bar = Self.drum(in: bounds), rim = Self.rim(bar.height), groove = bar.insetBy(dx: 0, dy: rim)
        let start = time - drum.reach / pointsPerSecond, end = time + drum.reach / pointsPerSecond
        context.saveGState()
        UIBezierPath(roundedRect: bar, cornerRadius: Self.corner).addClip()

        // A line glows where there's footage.
        for stretch in footage where stretch.end > start && stretch.start < end {
            let left = x(stretch.start), line = CGRect(x: left, y: groove.maxY - 1.5, width: max(1, x(stretch.end) - left), height: 2)
            accent.withAlphaComponent(0.22).setFill()
            UIRectFill(line.insetBy(dx: 0, dy: -1.5))
            accent.withAlphaComponent(0.85).setFill()
            UIRectFill(line)
        }

        let seen = motion.filter { $0.span.end > start && $0.span.start < end }
        // Rules someone drew matter most, so they go on top.
        for isRule in [false, true] {
            for one in seen {
                guard let kind = one.known.first, Motion.Kind.rules.contains(kind) == isRule, let colour = colours[kind] else { continue }
                let left = x(one.span.start), facing = drum.facing(one.span.start.timeIntervalSince(time) * pointsPerSecond)
                let place = CGRect(x: left, y: groove.minY, width: max(2 + 4 * facing, x(one.span.end) - left), height: groove.height - 4)
                let shape = UIBezierPath(roundedRect: place, cornerRadius: min(6, place.width / 2))
                // A gap around each keeps neighbours apart.
                context.setBlendMode(.clear)
                UIBezierPath(roundedRect: place.insetBy(dx: -1.5, dy: 0), cornerRadius: min(6, place.width / 2 + 1.5)).fill()
                context.setBlendMode(.normal)
                colour.setFill()
                context.saveGState()
                // Too many of them to all glow are too close together for it to show.
                if seen.count <= 24 { context.setShadow(offset: .zero, blur: 7, color: colour.withAlphaComponent(0.65).cgColor) }
                shape.fill()
                context.restoreGState()
                if place.width >= 30, place.height >= 22, let symbol = Self.symbols[kind] ?? nil {
                    symbol.draw(at: CGPoint(x: place.midX - symbol.size.width / 2, y: place.midY - symbol.size.height / 2))
                }
            }
        }

        // Notches cut into both rims, just where they're felt
        let steps = BarTicks.step(at: pointsPerSecond)
        each(steps.small) { date, facing in
            let isLarge = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: steps.large) == 0
            let at = x(date), length = rim > 10 ? (isLarge ? 12.0 : 7) : (isLarge ? 6 : 4)
            for top in [bar.minY + 2, bar.maxY - 2 - length] {
                UIColor(white: 0, alpha: 0.8 * facing).setFill()
                UIRectFillUsingBlendMode(CGRect(x: at - 0.9, y: top, width: 1, height: length), .normal)
                UIColor(white: 1, alpha: (isLarge ? 0.85 : 0.42) * facing).setFill()
                UIRectFillUsingBlendMode(CGRect(x: at + 0.1, y: top, width: isLarge ? 1.3 : 0.8, height: length), .normal)
            }
        }

        // It turns away into the dark.
        if let shade = Self.shade {
            context.drawLinearGradient(shade, start: CGPoint(x: bar.minX, y: 0), end: CGPoint(x: bar.maxX, y: 0), options: [])
        }
        context.restoreGState()

        each(Self.steps.first { $0 * pointsPerSecond >= 72 } ?? 86400) { date, facing in
            let isMidnight = NVRTime.startOfDay(date) == date
            var style = Self.label
            style[.foregroundColor] = UIColor(white: 1, alpha: 0.25 + 0.4 * facing)
            let text = NSAttributedString(string: isMidnight ? TimeText.day(date, now: now) : TimeText.short(date), attributes: style)
            let width = text.size().width, at = x(date)
            guard at - width / 2 > 6, at + width / 2 < bounds.width - 6 else { return }
            text.draw(at: CGPoint(x: at - width / 2, y: bar.maxY + 6))
        }

        let needle = CGRect(x: bounds.midX - 1.5, y: 0, width: 3, height: bar.maxY + 3)
        context.setBlendMode(.clear)
        UIRectFill(needle.insetBy(dx: -1.5, dy: 0))
        context.setBlendMode(.normal)
        context.setShadow(offset: .zero, blur: 6, color: line.withAlphaComponent(0.8).cgColor)
        line.setFill()
        UIBezierPath(roundedRect: needle, cornerRadius: 1.5).fill()
        context.setShadow(offset: .zero, blur: 0, color: nil)
    }

    private static let shade: CGGradient? = {
        let stops: [(Double, Double)] = [(0, 0.72), (0.16, 0.22), (0.32, 0), (0.68, 0), (0.84, 0.22), (1, 0.72)]
        return CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops.map { UIColor(white: 0, alpha: $0.1).cgColor } as CFArray, locations: stops.map { CGFloat($0.0) })
    }()
}

/// The metal of the drum, turned on a lathe. The light on it stays where it is
/// while the drum turns, and only moves when the phone leans.
private final class DrumMetal: UIView {
    private let metal = CAGradientLayer(), grooves = CALayer(), edge = CAGradientLayer()
    private let sensor = CMMotionManager()
    private var lean = 0.0
    var glow = UIColor.white { didSet { if glow != oldValue { light() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        (metal.startPoint, metal.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
        edge.colors = [(1.0, 0.2), (1, 0.03), (0, 0), (0, 0.45)].map { UIColor(white: $0.0, alpha: $0.1).cgColor }
        edge.locations = [0, 0.07, 0.9, 1]
        for layer in [metal, grooves, edge] { self.layer.addSublayer(layer) }
        layer.masksToBounds = true
        layer.cornerRadius = TimelineStrip.corner
        layer.cornerCurve = .continuous
        layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
        layer.borderWidth = 0.5
        NotificationCenter.default.addObserver(self, selector: #selector(watch), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rest), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard metal.frame != bounds, bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [metal, grooves, edge] { layer.frame = bounds }
        let size = bounds.size, width: Double = size.width, height: Double = size.height, rim: Double = TimelineStrip.rim(height)
        let picture = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor(white: 1, alpha: 0.05).setFill()
            for y in stride(from: 0.0, to: height, by: 2) { UIRectFillUsingBlendMode(CGRect(x: 0, y: y, width: width, height: 0.5), .normal) }
            // The groove that has the events, and the light on its lower edge
            UIColor(white: 0, alpha: 0.34).setFill()
            UIRectFillUsingBlendMode(CGRect(x: 0, y: rim - 2, width: width, height: height - 2 * rim + 4), .normal)
            UIColor(white: 1, alpha: 0.16).setFill()
            UIRectFillUsingBlendMode(CGRect(x: 0, y: height - rim + 2, width: width, height: 0.7), .normal)
        }
        grooves.contents = picture.cgImage
        grooves.contentsScale = picture.scale
        CATransaction.commit()
        light()
    }

    private func light() {
        guard bounds.width > 0 else { return }
        var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
        glow.getRed(&r, green: &g, blue: &b, alpha: &a)
        // The drum goes on a little past both ends of what's seen of it.
        let width: Double = bounds.width, drum = Drum(width: width + 16)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.colors = (0...40).map { step -> CGColor in
            let place: Double = 8 + width * Double(step) / 40
            let (metal, shine) = drum.light(at: place, lean: lean)
            func part(_ of: Double, _ cool: Double = 1) -> Double { min(1, metal * cool + shine * (0.72 + 0.28 * of)) }
            return UIColor(red: part(r), green: part(g), blue: part(b, 1.1), alpha: 1).cgColor
        }
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { rest() } else { watch() }
    }

    @objc private func watch() {
        guard window != nil, sensor.isDeviceMotionAvailable, !sensor.isDeviceMotionActive,
              !UIAccessibility.isReduceMotionEnabled, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        sensor.deviceMotionUpdateInterval = 1 / 20
        sensor.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let gravity = motion?.gravity else { return }
            MainActor.assumeIsolated { self?.leaned(gravity) }
        }
    }

    @objc private func rest() { sensor.stopDeviceMotionUpdates() }

    private func leaned(_ gravity: CMAcceleration) {
        // Across the screen, whichever way up that is
        let across = switch window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: gravity.y
        case .landscapeRight: -gravity.y
        case .portraitUpsideDown: -gravity.x
        default: gravity.x
        }
        let next = lean + (asin(min(0.6, max(-0.6, across))) - lean) * 0.25
        guard abs(next - lean) > 0.004 else { return }
        lean = next
        light()
    }
}
