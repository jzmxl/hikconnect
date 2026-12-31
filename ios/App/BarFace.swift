import SwiftUI
import UIKit

/// The playback bar as it's seen, in whichever style, without any of what it does.
/// Settings shows small ones of these.
final class BarFace: UIView {
    var style = BarStyle.drum { didSet { if style != oldValue { dress() } } }
    var time = Date.now
    var now = Date.now
    var footage: [Footage] = []
    var motion: [Motion] = []
    /// The colour of the line in the middle, unless that's on a piece of glass.
    var line = UIColor.white
    var pointsPerSecond = BarZoom.normal
    /// Pictures for the filmstrip
    var shelf: FrameShelf?
    /// Stands in for all of them, in Settings
    var stand: UIImage?
    var theme = Theme.named("") {
        didSet {
            (colours, accent) = (Self.colours(theme), UIColor(theme.accent))
            (metal.glow, wheel.glow) = (accent, accent)
            canvas.setNeedsDisplay()
        }
    }
    private(set) var accent = UIColor.white
    private(set) var colours = BarFace.colours(.named(""))
    private let metal = DrumMetal(), wheel = WheelMetal(), canvas = Canvas()

    /// The drawing, over the metal if there is any.
    private final class Canvas: UIView {
        override func draw(_: CGRect) {
            guard let face = superview as? BarFace, let context = UIGraphicsGetCurrentContext(), bounds.width > 40, bounds.height > 40 else { return }
            BarDrawing(face, context).draw()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        canvas.isOpaque = false
        canvas.contentMode = .redraw
        for view in [metal, wheel, canvas] { addSubview(view) }
        dress()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    private func dress() {
        metal.isHidden = !style.isRound
        wheel.isHidden = style != .dial
        setNeedsLayout()
        canvas.setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = bounds
        metal.frame = Self.drum(style, in: bounds)
        let radius = dial.radius, x: Double = bounds.midX, y: Double = bounds.midY
        wheel.frame = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
    }

    func redraw() { canvas.setNeedsDisplay() }

    // MARK: Where things are

    static let corner = 14.0
    /// The button in the middle of the dial, as a part of it
    static let hub = 0.34
    /// What there is around the dial, for its ring and the line at the top
    static let margin = 17.0
    /// From the drum's rim to the groove that has the events
    static func rim(_ height: Double) -> Double { height > 50 ? 15 : 8 }

    /// The bar itself, without the times under it. It's thinner when the phone is sideways.
    static func area(in bounds: CGRect) -> CGRect { CGRect(x: 8, y: 8, width: max(0, bounds.width - 16), height: max(0, bounds.height - 30)) }
    /// Glass on top of it stands out a little.
    static func drum(_ style: BarStyle, in bounds: CGRect) -> CGRect { area(in: bounds).insetBy(dx: 0, dy: style == .glassDrum ? 4 : 0) }

    var dial: Wheel {
        let across: Double = min(bounds.width, bounds.height)
        return Wheel(radius: max(20, across / 2 - Self.margin))
    }

    /// How far from the middle a time is seen.
    func x(_ date: Date) -> Double {
        let round = date.timeIntervalSince(time) * pointsPerSecond, width: Double = bounds.width
        return style.isRound ? Drum(width: width).seen(round) : width / 2 + round
    }

    /// The one at a place, or beside it: most are narrower than a finger.
    func motion(at place: CGPoint) -> Motion? {
        var at: Double = place.x
        if style == .dial {
            let x: Double = place.x - bounds.midX, y: Double = place.y - bounds.midY
            guard hypot(x, y) > dial.radius * 0.45 else { return nil }
            at = Double(bounds.width) / 2 + dial.round(x: x, y: y)
        }
        func distance(_ one: Motion) -> Double {
            let left = x(one.span.start), right = max(left + 6, x(one.span.end))
            return max(0, left - at, at - right)
        }
        // Of two under the finger, the later one is drawn on top.
        return motion.reversed().min { distance($0) < distance($1) }.flatMap { distance($0) <= 16 ? $0 : nil }
    }

    private static func colours(_ theme: Theme) -> [Motion.Kind: UIColor] {
        Dictionary(uniqueKeysWithValues: Motion.Kind.allCases.map { ($0, UIColor(theme.hue(of: $0))) })
    }
}

/// Draws a face once.
@MainActor private struct BarDrawing {
    private let face: BarFace
    private let context: CGContext
    private let width: Double, height: Double, middle: Double
    /// Where the bar is, from top to bottom
    private let top: Double, room: Double, centre: Double
    private let zoom: Double
    private let events: [Event]
    /// The footage in sight, as places
    private let spans: [(left: Double, right: Double)]
    private let lens: BarStyle.Lens?

    private struct Event {
        var kind: Motion.Kind, colour: UIColor
        /// How far from the middle it begins, and how long it is there.
        var start: Double, length: Double
    }

    init(_ face: BarFace, _ context: CGContext) {
        (self.face, self.context) = (face, context)
        let width = Double(face.bounds.width), height = Double(face.bounds.height), zoom = face.pointsPerSecond, time = face.time
        (self.width, self.height, self.middle, self.zoom) = (width, height, width / 2, zoom)
        (top, room, centre) = (8, height - 30, 8 + (height - 30) / 2)
        lens = face.style.lens(in: height - 30)
        let reach = face.style == .dial ? face.dial.reach : face.style.isRound ? Drum(width: width).reach : width / 2 + 40
        func place(_ date: Date) -> Double { date.timeIntervalSince(time) * zoom }
        // Rules someone drew matter most, so they go on top.
        let seen = face.motion.compactMap { one -> Event? in
            guard let kind = one.known.first, let colour = face.colours[kind] else { return nil }
            let start = place(one.span.start), end = place(one.span.end)
            return end > -reach && start < reach ? Event(kind: kind, colour: colour, start: start, length: end - start) : nil
        }
        events = seen.filter { !Motion.Kind.rules.contains($0.kind) } + seen.filter { Motion.Kind.rules.contains($0.kind) }
        spans = face.footage.compactMap { stretch in
            let left = max(-reach, place(stretch.start)), right = min(reach, place(stretch.end))
            return right > left ? (left, right) : nil
        }
    }

    // MARK: Helpers

    private func white(_ alpha: Double) -> UIColor { UIColor(white: 1, alpha: alpha) }

    private func fill(_ x: Double, _ y: Double, _ width: Double, _ height: Double, _ corner: Double, _ colour: UIColor) {
        guard width > 0, height > 0 else { return }
        colour.setFill()
        UIBezierPath(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: min(corner, width / 2, height / 2)).fill()
    }

    private func circle(_ x: Double, _ y: Double, _ radius: Double, _ colour: UIColor) {
        colour.setFill()
        UIBezierPath(ovalIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)).fill()
    }

    private func erase(_ path: UIBezierPath) {
        context.setBlendMode(.clear)
        path.fill()
        context.setBlendMode(.normal)
    }

    /// Whether there's footage this far from the middle.
    private func isRecorded(_ round: Double) -> Bool { spans.contains { $0.left <= round && round <= $0.right } }

    /// Where now is, after which there's nothing.
    private var end: Double { face.now.timeIntervalSince(face.time) * zoom }

    private static let spacings: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 28800, 86400]

    /// The least of these that leaves so many points between two.
    private func spacing(_ apart: Double) -> Double { Self.spacings.first { $0 * zoom >= apart } ?? 86400 }

    /// Each whole step in sight, with which one it is and how far it is from the middle.
    private func each(_ step: Double, within reach: Double, _ body: (_ index: Double, _ round: Double) -> Void) {
        let time = face.time.timeIntervalSinceReferenceDate, far = reach / zoom
        var index = ((time - far) / step).rounded(.up)
        let last = min(time + far, face.now.timeIntervalSinceReferenceDate)
        while index * step <= last {
            body(index, (index * step - time) * zoom)
            index += 1
        }
    }

    /// Something that looks like chance, but is always the same for the same number.
    private func chance(_ index: Double) -> Double {
        let value = sin(index.truncatingRemainder(dividingBy: 9973) * 127.1) * 43758.5453
        return value - value.rounded(.down)
    }

    private static let labelSteps: [Double] = [60, 120, 300, 600, 1800, 3600, 3 * 3600, 6 * 3600, 12 * 3600, 86400]

    private func words(for index: Double, step: Double) -> String {
        let date = Date(timeIntervalSinceReferenceDate: index * step)
        return NVRTime.startOfDay(date) == date ? TimeText.day(date, now: face.now) : TimeText.short(date)
    }

    private func label(_ text: String, _ alpha: Double, size: Double = 11) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: .medium), .foregroundColor: white(alpha)])
    }

    private static var symbols: [String: UIImage] = [:]

    private func symbol(_ kind: Motion.Kind, _ size: Double, x: Double, y: Double) {
        let key = "\(kind.rawValue) \(Int(size))"
        let image = Self.symbols[key] ?? UIImage(systemName: kind.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size.rounded(.down), weight: .semibold))?
            .withTintColor(.black, renderingMode: .alwaysOriginal)
        guard let image else { return }
        Self.symbols[key] = image
        let wide: Double = image.size.width, tall: Double = image.size.height
        image.draw(at: CGPoint(x: x - wide / 2, y: y - tall / 2))
    }

    // MARK: All of it

    func draw() {
        if face.style == .dial { return dial() }
        context.saveGState()
        content(isEnlarged: false)
        context.restoreGState()
        if let lens {
            let shape = UIBezierPath(roundedRect: CGRect(x: middle - lens.width / 2, y: centre - lens.height / 2, width: lens.width, height: lens.height), cornerRadius: lens.corner)
            erase(shape)
            context.saveGState()
            shape.addClip()
            context.translateBy(x: middle, y: centre)
            context.scaleBy(x: lens.enlarges, y: lens.enlarges)
            context.translateBy(x: -middle, y: -centre)
            content(isEnlarged: true)
            context.restoreGState()
        }
        times()
        if lens == nil { needle(to: top + room + 3) }
    }

    private func content(isEnlarged: Bool) {
        switch face.style {
        case .drum, .glassDrum: drum(isEnlarged)
        case .lens: ruler()
        case .liquid: liquid(isEnlarged)
        case .pulse: pulse()
        case .filmstrip: isEnlarged ? frame() : filmstrip()
        case .ribbon: ribbon()
        case .pills: pills()
        case .badges: badges()
        case .sky: sky()
        case .wave: wave()
        case .flat: flat()
        case .dial: break
        }
    }

    private func times() {
        let step = Self.labelSteps.first { $0 * zoom >= 72 } ?? 86400
        let drum = Drum(width: width), isRound = face.style.isRound
        each(step, within: width / 2 + 20) { index, round in
            let text = label(words(for: index, step: step), isRound ? 0.25 + 0.4 * drum.facing(round) : 0.62)
            let wide: Double = text.size().width, left = (isRound ? drum.seen(round) : middle + round) - wide / 2
            guard left > 6, left + wide < width - 6 else { return }
            text.draw(at: CGPoint(x: left, y: top + room + 6))
        }
    }

    /// Hangs from the time at the top of the panel.
    private func needle(to bottom: Double) {
        erase(UIBezierPath(rect: CGRect(x: middle - 3, y: 0, width: 6, height: bottom)))
        context.saveGState()
        context.setShadow(offset: .zero, blur: 6, color: face.line.withAlphaComponent(0.8).cgColor)
        fill(middle - 1.5, 0, 3, bottom, 1.5, face.line)
        context.restoreGState()
    }

    // MARK: Metal

    private func drum(_ isEnlarged: Bool) {
        let area = BarFace.drum(face.style, in: face.bounds), rim = BarFace.rim(area.height), drum = Drum(width: width)
        let upper: Double = area.minY, lower: Double = area.maxY, groove = upper + rim, deep = lower - upper - 2 * rim
        // Seen through the glass it's flat.
        func x(_ round: Double) -> Double { isEnlarged ? middle + round : drum.seen(round) }
        func facing(_ round: Double) -> Double { isEnlarged ? 1 : drum.facing(round) }
        if !isEnlarged { UIBezierPath(roundedRect: area, cornerRadius: BarFace.corner).addClip() }

        // A line glows where there's footage.
        for span in spans {
            let left = x(span.left), long = max(1, x(span.right) - left)
            fill(left, groove + deep - 3, long, 5, 0, face.accent.withAlphaComponent(0.22))
            fill(left, groove + deep - 1.5, long, 2, 0, face.accent.withAlphaComponent(0.85))
        }
        for event in events {
            let left = x(event.start), long = max(2 + 4 * facing(event.start), x(event.start + event.length) - left)
            // A gap around each keeps neighbours apart.
            erase(UIBezierPath(roundedRect: CGRect(x: left - 1.5, y: groove, width: long + 3, height: deep - 4), cornerRadius: min(6, long / 2 + 1.5)))
            context.saveGState()
            // Too many of them to all glow are too close together for it to show.
            if events.count <= 24 { context.setShadow(offset: .zero, blur: 7, color: event.colour.withAlphaComponent(0.65).cgColor) }
            fill(left, groove, long, deep - 4, 6, event.colour)
            context.restoreGState()
            if long >= 30, deep >= 26, !isEnlarged { symbol(event.kind, 15, x: left + long / 2, y: groove + deep / 2 - 2) }
        }
        // Notches cut into both rims, just where they're felt
        let steps = BarTicks.step(at: zoom)
        each(steps.small, within: drum.reach) { index, round in
            let isLarge = (index * steps.small).truncatingRemainder(dividingBy: steps.large) == 0
            let long: Double = rim > 10 ? (isLarge ? 12 : 7) : (isLarge ? 6 : 4), at = x(round), seen = facing(round)
            for y in [upper + 2, lower - 2 - long] {
                fill(at - 0.9, y, 1, long, 0, UIColor(white: 0, alpha: 0.8 * seen))
                fill(at + 0.1, y, isLarge ? 1.3 : 0.8, long, 0, white((isLarge ? 0.85 : 0.42) * seen))
            }
        }
        // It turns away into the dark.
        if !isEnlarged, let shade = Self.shade {
            context.drawLinearGradient(shade, start: CGPoint(x: area.minX, y: 0), end: CGPoint(x: area.maxX, y: 0), options: [])
        }
    }

    private static func gradient(_ stops: [(Double, UIColor)]) -> CGGradient? {
        CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops.map { $0.1.cgColor } as CFArray, locations: stops.map { CGFloat($0.0) })
    }

    private static let shade = gradient([(0, 0.72), (0.16, 0.22), (0.32, 0), (0.68, 0), (0.84, 0.22), (1, 0.72)].map { ($0.0, UIColor(white: 0, alpha: $0.1)) })

    /// The TV remote's dial. Its ring has the events, and the metal under this turns the light.
    private func dial() {
        let wheel = face.dial, radius = wheel.radius, x = middle, y = height / 2, ring = radius + Wheel.ring
        func arc(_ from: Double, _ to: Double, _ wide: Double, _ colour: UIColor) {
            let line = UIBezierPath(arcCenter: CGPoint(x: x, y: y), radius: ring, startAngle: wheel.angle(from) - .pi / 2, endAngle: wheel.angle(to) - .pi / 2, clockwise: true)
            line.lineWidth = wide
            line.lineCapStyle = .round
            colour.setStroke()
            line.stroke()
        }
        arc(-wheel.reach, wheel.reach, 2, white(0.1))
        for span in spans { arc(span.left, span.right, 2, face.accent.withAlphaComponent(0.55)) }
        for event in events {
            let start = max(-wheel.reach, event.start), stop = min(wheel.reach, max(event.start + event.length, event.start + 3)), seen = max(0.15, wheel.fades(start))
            arc(start, stop, 9, event.colour.withAlphaComponent(0.25 * seen))
            arc(start, stop, 4.5, event.colour.withAlphaComponent(seen))
        }
        let steps = BarTicks.step(at: zoom)
        each(steps.small, within: wheel.reach) { index, round in
            let isLarge = (index * steps.small).truncatingRemainder(dividingBy: steps.large) == 0
            let inner = wheel.point(round, out: radius - (isLarge ? 17 : 10)), outer = wheel.point(round, out: radius - 4)
            let line = UIBezierPath()
            line.move(to: CGPoint(x: x + inner.x, y: y + inner.y))
            line.addLine(to: CGPoint(x: x + outer.x, y: y + outer.y))
            line.lineWidth = isLarge ? 1.8 : 1.1
            white((isLarge ? 0.75 : 0.32) * wheel.fades(round)).setStroke()
            line.stroke()
        }
        let step = Self.labelSteps.first { $0 * zoom >= 66 } ?? 86400
        each(step, within: radius * 1.95) { index, round in
            let at = wheel.point(round, out: radius - 30), text = label(words(for: index, step: step), 0.8 * wheel.fades(round), size: radius > 100 ? 12 : 11)
            context.saveGState()
            context.translateBy(x: x + at.x, y: y + at.y)
            context.rotate(by: wheel.angle(round))
            let size = text.size()
            text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
            context.restoreGState()
        }
        needle(to: BarFace.margin + 18)
    }

    // MARK: Glass

    /// Fine lines, with the felt ones longer.
    private func ruler() {
        let steps = BarTicks.step(at: zoom), parts = [5.0, 4, 3, 2].first { steps.small / $0 * zoom >= 5.5 } ?? 1, fine = steps.small / parts
        each(fine, within: width / 2) { index, round in
            let time = index * fine
            let isLarge = time.truncatingRemainder(dividingBy: steps.large) == 0, isSmall = index.truncatingRemainder(dividingBy: parts) == 0
            let long: Double = isLarge ? 24 : isSmall ? 14 : 7, seen: Double = isRecorded(round) ? 1 : 0.35
            fill(middle + round - 0.7, centre - long / 2, 1.4, long, 0.7, white((isLarge ? 0.95 : 0.62) * seen))
        }
        for event in events { fill(middle + event.start, centre - 17, max(4, event.length), 34, 2, event.colour) }
    }

    private func liquid(_ isEnlarged: Bool) {
        let tall = min(52, room - 6), upper = centre - tall / 2, left = 10.0, long = width - 20
        if !isEnlarged {
            let shape = UIBezierPath(roundedRect: CGRect(x: left, y: upper, width: long, height: tall), cornerRadius: tall / 2)
            white(0.07).setFill()
            shape.fill()
            context.saveGState()
            white(0.22).setStroke()
            shape.lineWidth = 1
            shape.stroke()
            context.restoreGState()
            shape.addClip()
        }
        for span in spans { fill(middle + span.left, upper, span.right - span.left, tall, 0, white(0.06)) }
        let steps = BarTicks.step(at: zoom)
        each(steps.small, within: width / 2) { index, round in
            let isLarge = (index * steps.small).truncatingRemainder(dividingBy: steps.large) == 0
            fill(middle + round - 1, centre - (isLarge ? 5 : 2), 2, isLarge ? 10 : 4, 1, white(isRecorded(round) ? 0.45 : 0.2))
        }
        for event in events { fill(middle + event.start, centre - tall / 2 + 10, max(9, event.length), tall - 20, 10, event.colour) }
    }

    /// Bars that are taller where something moved. A recorder only says when, and
    /// not how much, so the others are only there for looks.
    private func bars(_ tallest: Double, _ body: (_ round: Double, _ wide: Double, _ tall: Double, _ colour: UIColor) -> Void) {
        let step = spacing(5.5), wide = min(5, step * zoom * 0.58)
        each(step, within: width / 2 + 4) { index, round in
            let some = chance(index)
            var tall = 5 + some * 8, colour = white(isRecorded(round) ? 0.42 : 0.16)
            for event in events {
                let half = max(event.length, 4) / 2, away = abs(round - event.start - half) / (half + 9)
                let risen = away < 1 ? (0.3 + 0.7 * cos(away * 1.3)) * tallest * (0.82 + some * 0.18) : 0
                if risen > tall { (tall, colour) = (risen, event.colour) }
            }
            body(round, wide, tall, colour)
        }
    }

    private func pulse() {
        let base = centre + min(18, room * 0.24)
        bars(min(40, room * 0.55)) { round, wide, tall, colour in fill(middle + round - wide / 2, base - tall, wide, tall, wide / 2, colour) }
    }

    private func wave() {
        bars(room * 0.86) { round, wide, tall, colour in
            let near = max(0, 1 - abs(round) / 80), tall = min(room, tall * (1 + near * 0.25))
            fill(middle + round - wide / 2, centre - tall / 2, wide, tall, wide / 2, colour)
        }
    }

    private func ribbon() {
        let y = centre + 5
        fill(0, y - 0.75, max(0, min(width, middle + end)), 1.5, 0, white(0.2))
        for span in spans {
            if span.left < 0 { fill(middle + span.left, y - 2, min(0, span.right) - span.left, 4, 2, face.accent) }
            if span.right > 0 { fill(middle + max(0, span.left), y - 2, span.right - max(0, span.left), 4, 2, white(0.4)) }
        }
        for event in events { fill(middle + event.start, y - 21, max(5, event.length), 9, 3, event.colour) }
    }

    // MARK: Film

    private func picture(_ image: UIImage, in place: CGRect) {
        let size = image.size, part: Double = max(place.width / max(1, size.width), place.height / max(1, size.height))
        let wide = Double(size.width) * part, tall = Double(size.height) * part, x: Double = place.midX, y: Double = place.midY
        image.draw(in: CGRect(x: x - wide / 2, y: y - tall / 2, width: wide, height: tall))
    }

    /// What's there until its picture comes: a little light from above.
    private static let blank = gradient([(0, UIColor(white: 1, alpha: 0.16)), (1, UIColor(white: 1, alpha: 0.06))])

    private func filmstrip() {
        let step = Film.step(at: zoom), wide = step * zoom, tall = min(48, room - 12), upper = centre - tall / 2 - 2
        var missing: [Date] = []
        each(step, within: width / 2 + wide) { index, round in
            // Halfway through a frame there may be no more footage, but it began with some.
            let date = Date(timeIntervalSinceReferenceDate: index * step), place = CGRect(x: middle + round + 1, y: upper, width: wide - 2, height: tall)
            let shape = UIBezierPath(roundedRect: place, cornerRadius: 6)
            context.saveGState()
            defer { context.restoreGState() }
            guard isRecorded(round + 1) else {
                white(0.12).setStroke()
                shape.lineWidth = 1
                shape.setLineDash([3, 3], count: 2, phase: 0)
                return shape.stroke()
            }
            shape.addClip()
            if let image = face.shelf?.picture(from: date, for: step) ?? face.stand {
                picture(image, in: place)
            } else {
                missing.append(date)
                if let blank = Self.blank { context.drawLinearGradient(blank, start: place.origin, end: CGPoint(x: place.minX, y: place.maxY), options: []) }
            }
            white(0.2).setStroke()
            shape.lineWidth = 1.5
            shape.stroke()
        }
        for event in events { fill(middle + event.start, upper + tall + 4, max(8, event.length), 3.5, 1.75, event.colour) }
        // From the middle outwards
        let time = face.time
        face.shelf?.want(missing.sorted { abs($0.timeIntervalSince(time)) < abs($1.timeIntervalSince(time)) })
    }

    /// In the glass, the picture of now or then
    private func frame() {
        guard let lens else { return }
        let place = CGRect(x: middle - lens.width / 2, y: centre - lens.height / 2, width: lens.width, height: lens.height)
        if let image = face.shelf?.picture(near: face.time) ?? face.stand {
            picture(image, in: place)
        } else if let blank = Self.blank {
            context.drawLinearGradient(blank, start: place.origin, end: CGPoint(x: place.minX, y: place.maxY), options: [])
        }
    }

    // MARK: Flat

    private func pills() {
        let step = spacing(12), wide = step * zoom, tallest = min(50, room - 4)
        each(step, within: width / 2 + wide) { _, round in
            let half = round + wide / 2, near = max(0, 1 - abs(half) / 64), swell = near * near * (3 - 2 * near)
            let event = events.last { $0.start < round + wide - 1 && $0.start + max(3, $0.length) > round + 1 }
            let tall = min(room, (event == nil ? tallest * 0.5 : tallest) * (1 + swell * 0.2))
            fill(middle + round + 1.5, centre - tall / 2, wide - 3, tall, 6, event?.colour ?? white(isRecorded(half) ? 0.15 + swell * 0.18 : 0.06))
        }
    }

    private func badges() {
        fill(0, centre - 1, max(0, min(width, middle + end)), 2, 0, white(0.1))
        for span in spans { fill(middle + span.left, centre - 3, span.right - span.left, 6, 3, white(0.2)) }
        for event in events { fill(middle + event.start, centre - 3, max(6, event.length), 6, 3, event.colour) }
        let small = min(15, room / 2 - 4), sorted = events.sorted { $0.start + $0.length / 2 < $1.start + $1.length / 2 }
        for group in Cluster.group(sorted.map { $0.start + $0.length / 2 }, apart: small * 2 + 8) {
            let near = max(0, 1 - abs(group.middle) / 60), radius = small + near * min(7, room / 2 - small - 1), x = middle + group.middle
            guard let main = sorted[group.places].min(by: { $0.kind < $1.kind }) else { continue }
            erase(UIBezierPath(ovalIn: CGRect(x: x - radius - 3, y: centre - radius - 3, width: radius * 2 + 6, height: radius * 2 + 6)))
            circle(x, centre, radius, main.colour)
            if group.places.count == 1 {
                symbol(main.kind, radius * 0.95, x: x, y: centre)
            } else {
                let text = NSAttributedString(string: "\(group.places.count)", attributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: radius * 1.05, weight: .bold), .foregroundColor: UIColor.black,
                ]), wide: Double = text.size().width, tall: Double = text.size().height
                text.draw(at: CGPoint(x: x - wide / 2, y: centre - tall / 2))
            }
        }
    }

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

    /// As it was at first: hatched where there's footage, with a block for each event.
    private func flat() {
        fill(0, centre - 1, max(0, min(width, middle + end)), 2, 0, white(0.14))
        // The lines move with the footage.
        let phase = (-face.time.timeIntervalSinceReferenceDate * zoom + middle).truncatingRemainder(dividingBy: Self.hatchSize)
        context.setPatternPhase(CGSize(width: phase, height: 0))
        for span in spans {
            let shape = UIBezierPath(roundedRect: CGRect(x: middle + span.left, y: top, width: max(1.5, span.right - span.left), height: room), cornerRadius: 9)
            erase(shape)
            Self.hatch.setFill()
            shape.fill()
        }
        for event in events {
            let left = middle + event.start, long = max(6, event.length)
            erase(UIBezierPath(roundedRect: CGRect(x: left - 1.5, y: top, width: long + 3, height: room), cornerRadius: min(9, long / 2 + 1.5)))
            fill(left, top, long, room, 9, event.colour)
            if long >= 30 { symbol(event.kind, 15, x: left + long / 2, y: centre) }
        }
    }

    // MARK: Sky

    /// Roughly where the phone is, going by its clock. It needn't ask for more than that.
    private static let place: (latitude: Double, longitude: Double) = {
        let zone = TimeZone.current.identifier
        if ["Europe/London", "Europe/Dublin"].contains(zone) { return (52.9, -1.2) }
        let winter = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: 1_736_000_000))
        return (42, Double(winter) / 240)
    }()

    private func sky() {
        UIBezierPath(roundedRect: CGRect(x: 6, y: top, width: width - 12, height: room), cornerRadius: 18).addClip()
        let time = face.time.timeIntervalSinceReferenceDate
        let days = NVRTime.calendar.ordinality(of: .day, in: .year, for: face.time) ?? 1
        let ahead = Double(TimeZone.current.secondsFromGMT(for: face.time)) / 3600
        let sun = Sun.hours(on: days, latitude: Self.place.latitude, longitude: Self.place.longitude, ahead: ahead) ?? (6, 18)
        func hour(_ round: Double) -> Double {
            let hour = ((time + round / zoom) / 3600).truncatingRemainder(dividingBy: 24)
            return hour < 0 ? hour + 24 : hour
        }
        for x in stride(from: 0, to: width, by: 2) {
            let colour = Sun.sky(at: hour(x - middle), rise: sun.rise, set: sun.set)
            fill(x, top, 2.5, room, 0, UIColor(red: colour.0, green: colour.1, blue: colour.2, alpha: 1))
        }
        let sparse = spacing(5)
        each(sparse, within: width / 2) { index, round in
            let some = chance(index)
            guard some > 0.45, Sun.sky(at: hour(round), rise: sun.rise, set: sun.set).2 < 0.26 else { return }
            circle(middle + round, top + 4 + chance(index + 3) * room * 0.5, 0.8, white(0.3 + chance(index + 9) * 0.7))
        }
        let midnight = (time / 86400).rounded(.down) * 86400
        for day in [-1.0, 0, 1, 2] {
            let noon = middle + (midnight + (day * 24 + (sun.rise + sun.set) / 2) * 3600 - time) * zoom
            circle(noon, top + 19, 17, UIColor(red: 1, green: 0.94, blue: 0.75, alpha: 0.28))
            circle(noon, top + 19, 11, UIColor(red: 1, green: 0.95, blue: 0.77, alpha: 1))
            let moon = middle + (midnight + day * 86400 - time) * zoom
            circle(moon, top + 19, 9, UIColor(red: 0.91, green: 0.92, blue: 1, alpha: 1))
            circle(moon + 5, top + 16, 8, UIColor(red: 8 / 255, green: 10 / 255, blue: 30 / 255, alpha: 1))
        }
        // Roofs along the bottom, which end where the footage does
        let roof = spacing(18), low = min(20, room * 0.3)
        each(roof, within: width / 2 + 60) { index, round in
            let tall = low * (0.55 + chance(index) * 0.45)
            fill(middle + round, top + room - tall, roof * zoom + 0.5, tall, 0, UIColor(red: 0.02, green: 0.03, blue: 0.06, alpha: 0.8))
        }
        var dark = -middle
        for span in spans.sorted(by: { $0.left < $1.left }) + [(left: middle, right: middle)] {
            fill(middle + dark, top, span.left - dark, room, 0, UIColor(white: 0, alpha: 0.6))
            dark = max(dark, span.right)
        }
        let tall = min(26, room * 0.45)
        for event in events {
            let left = middle + event.start, long = max(8, event.length)
            fill(left - 3, top + room - tall - 11, long + 6, tall + 6, 8, event.colour.withAlphaComponent(0.3))
            fill(left, top + room - tall - 8, long, tall, 5, event.colour)
        }
    }
}
