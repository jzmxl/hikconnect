import CoreMotion
import UIKit

/// Metal that catches the light differently as the phone leans.
class LeaningMetal: UIView {
    var glow = UIColor.white { didSet { if glow != oldValue { light() } } }
    private(set) var lean = 0.0
    private let sensor = CMMotionManager()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        NotificationCenter.default.addObserver(self, selector: #selector(watch), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rest), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override var isHidden: Bool { didSet { if isHidden { rest() } else { watch() } } }

    func light() {}

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { rest() } else { watch() }
    }

    @objc private func watch() {
        guard window != nil, !isHidden, sensor.isDeviceMotionAvailable, !sensor.isDeviceMotionActive,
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

/// The metal of the drum, turned on a lathe. The light on it stays where it is
/// while the drum turns, and only moves when the phone leans.
final class DrumMetal: LeaningMetal {
    private let metal = CAGradientLayer(), grooves = CALayer(), edge = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        (metal.startPoint, metal.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
        edge.colors = [(1.0, 0.2), (1, 0.03), (0, 0), (0, 0.45)].map { UIColor(white: $0.0, alpha: $0.1).cgColor }
        edge.locations = [0, 0.07, 0.9, 1]
        for layer in [metal, grooves, edge] { self.layer.addSublayer(layer) }
        layer.masksToBounds = true
        layer.cornerRadius = BarFace.corner
        layer.cornerCurve = .continuous
        layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
        layer.borderWidth = 0.5
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard metal.frame != bounds, bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [metal, grooves, edge] { layer.frame = bounds }
        let size = bounds.size, width: Double = size.width, height: Double = size.height, rim: Double = BarFace.rim(height)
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

    override func light() {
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
}

/// The metal of the dial, as in the TV remote: a wedge of light towards the top,
/// a weaker one opposite, and fine grooves from the lathe.
final class WheelMetal: LeaningMetal {
    private let metal = CAGradientLayer(), grooves = CALayer(), hub = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        metal.type = .conic
        (metal.startPoint, metal.endPoint) = (CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.5, y: 0))
        for layer in [metal, grooves, hub] { self.layer.addSublayer(layer) }
        metal.masksToBounds = true
        metal.borderColor = UIColor(white: 1, alpha: 0.1).cgColor
        metal.borderWidth = 0.5
        hub.backgroundColor = UIColor(white: 0.02, alpha: 1).cgColor
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard metal.frame != bounds, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [metal, grooves] { layer.frame = bounds }
        let radius: Double = bounds.width / 2, middle = radius * BarFace.hub + 6
        metal.cornerRadius = radius
        hub.frame = CGRect(x: radius - middle, y: radius - middle, width: middle * 2, height: middle * 2)
        hub.cornerRadius = middle
        let picture = UIGraphicsImageRenderer(size: bounds.size).image { _ in
            UIColor(white: 0, alpha: 0.34).setStroke()
            for ring in stride(from: middle + 3, to: radius - 2, by: 3) {
                let line = UIBezierPath(ovalIn: CGRect(x: radius - ring, y: radius - ring, width: ring * 2, height: ring * 2))
                line.lineWidth = 0.7
                line.stroke()
            }
        }
        grooves.contents = picture.cgImage
        grooves.contentsScale = picture.scale
        CATransaction.commit()
        light()
    }

    override func light() {
        var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
        glow.getRed(&r, green: &g, blue: &b, alpha: &a)
        let (red, green, blue) = (Double(r), Double(g), Double(b))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.colors = (0...96).map { step -> CGColor in
            let facing = cos(Double(step) / 96 * 2 * .pi + lean)
            let shine = pow(max(0, facing), 15) * 0.56 + pow(max(0, -facing), 11) * 0.24
            func part(_ colour: Double, _ dark: Double) -> Double { dark + (colour * 0.88 + 0.12) * shine }
            return UIColor(red: part(red, 0.066), green: part(green, 0.066), blue: part(blue, 0.078), alpha: 1).cgColor
        }
        CATransaction.commit()
    }
}
