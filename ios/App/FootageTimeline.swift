import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// Time to drag through, or to turn if it's a dial, in any of the styles. The line
/// in the middle marks the time being shown, and the right-hand end is now. Tapping
/// and sliding look closer or further away, as chosen in Settings.
struct FootageTimeline: UIViewRepresentable {
    static let twiceKey = "barTwice", thriceKey = "barThrice", slidesKey = "barSlides", ticksKey = "barTicks"
    let time: Date
    let now: Date
    let footage: [Footage]
    let motion: [Motion]
    /// The colour of the line in the middle.
    let line: Color
    var style = BarStyle.drum
    /// Pictures, if the style shows any
    var shelf: FrameShelf?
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
        view.ticks?.apart = Taste.now.tickGap.apart
        view.feel = Taste.now.tickFeel
        view.wear(context.environment.theme, style, shelf)
        view.zoom(to: zoom)
        view.update(time: time, now: now, footage: footage, motion: motion, line: UIColor(line))
    }

    static func dismantleUIView(_ view: TimelineScroller, coordinator _: ()) { view.gone() }
}

final class TimelineScroller: UIView, UIScrollViewDelegate {
    static let daysBack = 180.0

    var onDrag: (Date) -> Void = { _ in }
    var onRelease: (Date) -> Void = { _ in }
    var onPick: (Motion) -> Void = { _ in }
    var onZoom: (Double) -> Void = { _ in }
    private let scroll = UIScrollView()
    private let face = BarFace()
    private let origin: Date
    private var now: Date
    private var isFollowing = false // moved by us, not by a finger
    private var isDragging = false
    /// With two fingers, or one that slides
    private var isPinching = false
    private var slidFrom = BarZoom.normal
    /// None if they aren't wanted
    var ticks: BarTicks? { didSet { if ticks == nil { knocks = [] } } }
    var feel = TickFeel.usual
    /// From the lightest to the firmest, kept ready while the bar moves
    private var knocks: [UIImpactFeedbackGenerator] = []
    private let taps = TapReader(target: nil, action: nil)
    /// How close it is, or will be once it has moved there.
    private var goal = BarZoom.normal
    private var movement: (link: CADisplayLink, from: Double, began: CFTimeInterval)?
    /// A finger that goes round the dial, and how it goes on turning after that
    private let turning = UIPanGestureRecognizer()
    private var spin: (link: CADisplayLink, speed: Double, last: CFTimeInterval)?
    private var heldAt = CGPoint.zero

    init(now: Date) {
        self.now = now
        origin = NVRTime.startOfDay(now - Self.daysBack * 86400)
        super.init(frame: .zero)
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .fast
        scroll.scrollsToTop = false
        scroll.delegate = self
        addSubview(face)
        addSubview(scroll)
        turning.addTarget(self, action: #selector(turned))
        turning.maximumNumberOfTouches = 1
        turning.isEnabled = false
        addGestureRecognizer(turning)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        let two = UITapGestureRecognizer(target: self, action: #selector(goOut))
        two.numberOfTouchesRequired = 2
        addGestureRecognizer(two)
        taps.counts = { [weak self] in self?.isDragging == false && self?.isPinching == false && self?.spin == nil }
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

    private var centre: Date { origin + scroll.contentOffset.x / face.pointsPerSecond }

    override func layoutSubviews() {
        super.layoutSubviews()
        let time = face.time
        (scroll.frame, face.frame) = (bounds, bounds)
        follow(time)
    }

    func update(time: Date, now: Date, footage: [Footage], motion: [Motion], line: UIColor) {
        self.now = now
        face.now = now
        face.footage = footage
        face.motion = motion
        face.line = line
        if isDragging || isPinching { face.redraw() } else { follow(time) }
    }

    func wear(_ theme: Theme, _ style: BarStyle, _ shelf: FrameShelf?) {
        if face.theme != theme { face.theme = theme }
        if face.style != style {
            face.style = style
            letDrag(true)
        }
        let shelf = style == .filmstrip ? shelf : nil
        guard face.shelf !== shelf else { return }
        face.shelf?.rest()
        face.shelf = shelf
        shelf?.onNew = { [weak self] in self?.face.redraw() }
    }

    func gone() {
        stopZooming()
        stopSpinning()
        face.shelf?.rest()
    }

    private func letDrag(_ isAllowed: Bool) {
        scroll.panGestureRecognizer.isEnabled = isAllowed && face.style != .dial
        turning.isEnabled = isAllowed && face.style == .dial
    }

    /// Only the dial itself, and not what's in the corners around it.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard face.style == .dial else { return super.point(inside: point, with: event) }
        let place = fromMiddle(point)
        return hypot(place.x, place.y) < face.dial.radius + BarFace.margin
    }

    // MARK: Turning

    private func fromMiddle(_ point: CGPoint) -> (x: Double, y: Double) {
        let x: Double = point.x - bounds.midX, y: Double = point.y - bounds.midY
        return (x, y)
    }

    @objc private func turned() {
        let place = turning.location(in: self)
        switch turning.state {
        case .began:
            stopSpinning()
            heldAt = place
            scrollViewWillBeginDragging(scroll)
        case .changed:
            turn(by: face.dial.turned(from: fromMiddle(heldAt), to: fromMiddle(place)))
            heldAt = place
        case .ended:
            let speed = turning.velocity(in: self), next = CGPoint(x: place.x + speed.x * 0.01, y: place.y + speed.y * 0.01)
            let round = face.dial.turned(from: fromMiddle(place), to: fromMiddle(next)) * 100
            guard isDragging, abs(round) > 60, !UIAccessibility.isReduceMotionEnabled else { return release() }
            let link = CADisplayLink(target: self, selector: #selector(spinOn))
            spin = (link, min(3000, max(-3000, round)), CACurrentMediaTime())
            link.add(to: .main, forMode: .common)
        case .cancelled, .failed: release()
        default: break
        }
    }

    /// Clockwise brings back what was, as on the other bars a finger that goes right does.
    private func turn(by round: Double) {
        guard isDragging, !isPinching, round != 0 else { return }
        go(to: min(now, max(origin, face.time - round / face.pointsPerSecond)))
    }

    @objc private func spinOn() {
        guard let spin else { return }
        let now = CACurrentMediaTime(), passed = min(0.05, now - spin.last), speed = spin.speed * pow(0.995, passed * 1000)
        self.spin = (spin.link, speed, now)
        turn(by: speed * passed)
        guard abs(speed) < 14 || face.time >= self.now || !isDragging else { return }
        stopSpinning()
        release()
    }

    private func stopSpinning() {
        spin?.link.invalidate()
        spin = nil
    }

    // MARK: Closer and further away

    /// Goes there smoothly, with the time in the middle staying where it is.
    func zoom(to new: Double) {
        guard new != goal, !isPinching else { return }
        goal = new
        movement?.link.invalidate()
        movement = nil
        stopSpinning()
        if isDragging { // it was still gliding
            isFollowing = true
            scroll.setContentOffset(scroll.contentOffset, animated: false)
            (isFollowing, isDragging) = (false, false)
        }
        guard window != nil, bounds.width > 0, !UIAccessibility.isReduceMotionEnabled else {
            face.pointsPerSecond = new
            return follow(face.time)
        }
        let link = CADisplayLink(target: self, selector: #selector(zoomOn))
        movement = (link, face.pointsPerSecond, CACurrentMediaTime())
        link.add(to: .main, forMode: .common)
    }

    @objc private func zoomOn() {
        guard let movement else { return }
        let part = min(1, (CACurrentMediaTime() - movement.began) / 0.4), eased = 1 - pow(1 - part, 3)
        face.pointsPerSecond = part < 1 ? movement.from * pow(goal / movement.from, eased) : goal
        if part == 1 { stopZooming() }
        follow(face.time)
    }

    private func stopZooming() {
        movement?.link.invalidate()
        movement = nil
    }

    /// Wherever it had got to, a finger has taken over.
    private func keepZoom() {
        stopZooming()
        goal = face.pointsPerSecond
        onZoom(goal)
    }

    private func goIn() { onZoom(BarZoom.closer(than: goal)) }
    @objc private func goOut() { onZoom(BarZoom.wider(than: goal)) }
    func choose(_ choices: BarTaps.Choices) { taps.reader.choices = choices }

    private func act(_ act: BarTaps.Act, at place: CGPoint) {
        switch act {
        case .nothing, .wait: break
        case .pick: if let motion = face.motion(at: place) { onPick(motion) }
        case .closer: goIn()
        case .wider: goOut()
        case .slideBegan:
            guard !isPinching else { return }
            beginResizing()
            slidFrom = face.pointsPerSecond
        case .slide(let down):
            guard isPinching else { return }
            face.pointsPerSecond = BarZoom.slid(down, from: slidFrom)
            follow(face.time)
        case .slideEnded: if isPinching { endResizing() }
        }
    }

    private func beginResizing() {
        stopZooming()
        stopSpinning()
        isPinching = true
        letDrag(false)
    }

    private func endResizing() {
        letDrag(true)
        isPinching = false
        keepZoom()
        if isDragging {
            isDragging = false
            onRelease(face.time)
        }
    }

    private func follow(_ time: Date) {
        isFollowing = true
        scroll.contentSize = CGSize(width: now.timeIntervalSince(origin) * face.pointsPerSecond + bounds.width, height: bounds.height)
        scroll.contentOffset.x = max(0, time.timeIntervalSince(origin) * face.pointsPerSecond)
        isFollowing = false
        show(time)
    }

    private func show(_ time: Date) {
        face.time = time
        face.redraw()
        accessibilityValue = "\(TimeText.day(time, now: now)), \(TimeText.time(time))"
    }

    func scrollViewWillBeginDragging(_: UIScrollView) {
        guard !isPinching else { return }
        if movement != nil { keepZoom() }
        isDragging = true
        guard ticks != nil else { return }
        ticks?.began(at: face.time, end: now)
        if knocks.isEmpty { knocks = [.light, .rigid, .medium, .heavy].map { UIImpactFeedbackGenerator(style: $0) } }
        for knock in knocks { knock.prepare() }
    }

    func scrollViewDidScroll(_: UIScrollView) {
        guard !isFollowing, !isPinching, isDragging else { return }
        go(to: min(centre, now))
    }

    private func go(to time: Date) {
        feel(from: face.time, to: time)
        show(time)
        onDrag(time)
    }

    private func feel(from old: Date, to new: Date) {
        guard knocks.count == 4, let tick = ticks?.moved(from: old, to: new, zoom: face.pointsPerSecond, end: now, events: face.motion.map(\.span.start),
                                                         clock: CACurrentMediaTime()) else { return }
        var (which, strength) = switch tick {
        case .small: (0, 0.55)
        case .large: (1, 0.8)
        case .event: (2, 1.0)
        case .end: (3, 1.0)
        }
        switch feel {
        case .soft: strength *= 0.55
        case .usual: break
        case .strong: (which, strength) = (min(3, which + 1), 1)
        }
        let knock = knocks[which]
        knock.impactOccurred(intensity: strength)
        knock.prepare()
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate: Bool) { if !willDecelerate { release() } }
    func scrollViewDidEndDecelerating(_: UIScrollView) { release() }

    private func release() {
        guard isDragging, !isPinching else { return }
        isDragging = false
        // The scroll view knows nothing of a dial that was turned.
        onRelease(face.style == .dial ? face.time : min(centre, now))
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began: beginResizing()
        case .changed:
            face.pointsPerSecond = min(BarZoom.all.upperBound, max(BarZoom.all.lowerBound, face.pointsPerSecond * pinch.scale))
            pinch.scale = 1
            follow(face.time)
        default: if isPinching { endResizing() }
        }
    }

    override func accessibilityIncrement() { onRelease(min(face.time + 300, now)) }
    override func accessibilityDecrement() { onRelease(face.time - 300) }
}

/// Reads taps, and a second one that slides. It never stands in the way of anything
/// else, and nothing else stops it.
private final class TapReader: UIGestureRecognizer {
    var reader = BarTaps()
    /// Whether the next one is a tap, and not only to stop the bar.
    var counts: () -> Bool = { true }
    /// What it meant, and where it was.
    var onAct: (BarTaps.Act, CGPoint) -> Void = { _, _ in }
    private var place = CGPoint.zero

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by _: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first, touches.count == 1, event.touches(for: self)?.count ?? 1 == 1 else { return tell(reader.cancel()) }
        place = touch.location(in: view)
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
