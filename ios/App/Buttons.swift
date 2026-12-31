import CoreMotion
import Observation
import SwiftUI

// What buttons are made of. Every one says which part it plays, and the chosen
// material decides how that looks.

enum ButtonPart {
    /// Over the pictures
    case floating
    case usual
    /// The same, but plain if they're solid, where a row would be too much
    case quiet
    /// On a tray, which has the material
    case bare
    /// What's most likely wanted
    case main
    /// It's on.
    case chosen
    /// Back to live
    case live
    /// Under several
    case tray
    /// In the middle of the dial
    case hub
}

extension EnvironmentValues {
    /// For showing one that isn't chosen.
    @Entry var material: ButtonLook?
}

extension View {
    func made(_ part: ButtonPart, in shape: some InsettableShape) -> some View { modifier(Made(part: part, shape: shape)) }
}

private struct Made<S: InsettableShape>: ViewModifier {
    let part: ButtonPart
    let shape: S
    @AppStorage(BarStyle.key) private var bar = BarStyle.drum
    @Environment(\.material) private var shown
    @Environment(\.theme) private var theme

    private var material: ButtonLook { (shown ?? Taste.now.buttons).beside(bar) }

    /// Of the words and symbols. None leaves whatever they'd have anyway.
    private var ink: Color? {
        let isFilled = material == .solid || material == .glass
        switch part {
        case .chosen: return .black
        case .main: return isFilled ? .black : theme.accent
        case .live: return isFilled ? .black : Color(hex: 0x5DEE85)
        case .hub: return material == .lit || material == .line ? theme.accent : .white
        case .floating, .usual, .quiet, .bare, .tray: return material == .lit ? theme.accent : nil
        }
    }

    func body(content: Content) -> some View {
        let isLit = material == .lit && part != .chosen && part != .tray
        let inked = content
            .foregroundStyle(ink.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground))
            .shadow(color: isLit ? (part == .live ? Color.live : theme.accent).opacity(0.8) : .clear, radius: isLit ? 4 : 0)
        if part == .floating, material == .solid || material == .glass {
            inked.glass(shape, isInteractive: true)
        } else {
            inked.background { ButtonBody(part: part, material: material, shape: shape) }
        }
    }
}

private struct ButtonBody<S: InsettableShape>: View {
    let part: ButtonPart
    let material: ButtonLook
    let shape: S
    @Environment(\.theme) private var theme

    var body: some View {
        switch part {
        case .bare: Color.clear
        case .chosen: shape.fill(theme.accent)
        default:
            switch material {
            case .solid, .auto: solid
            case .glass: glass
            case .metal: metal
            case .lit: lit
            case .line: line
            }
        }
    }

    private static var rim: LinearGradient {
        LinearGradient(stops: [.init(color: .white.opacity(0.72), location: 0), .init(color: .white.opacity(0.16), location: 0.45), .init(color: .white.opacity(0.3), location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }

    @ViewBuilder private var solid: some View {
        switch part {
        case .main: shape.fill(theme.accent)
        case .live: shape.fill(Color.live)
        case .quiet: Color.clear
        case .hub: DarkHub(shape: shape)
        case .tray:
            shape.fill(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.08)], startPoint: .top, endPoint: .bottom))
                .overlay {
                    shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0.12), .white.opacity(0.2)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                }
        default: shape.fill(.white.opacity(0.11))
        }
    }

    /// The panel under it is real glass, which can't have more of it on top. So this
    /// is drawn: light in it from above, and a bright edge.
    private var glass: some View {
        let colour: Color? = part == .main ? theme.accent.opacity(0.8) : part == .live ? Color.live.opacity(0.82) : nil
        return shape.fill(colour ?? .clear)
            .overlay {
                shape.fill(LinearGradient(stops: [.init(color: .white.opacity(0.3), location: 0), .init(color: .white.opacity(0.07), location: 0.55),
                                                  .init(color: .white.opacity(0.14), location: 1)], startPoint: .top, endPoint: .bottom))
            }
            .overlay { shape.strokeBorder(Self.rim, lineWidth: 1) }
    }

    @ViewBuilder private var metal: some View {
        if part == .hub {
            DarkHub(shape: shape)
        } else {
            TurnedMetal(shape: shape, isRound: part != .tray && S.self == Circle.self, isDark: part == .main && S.self != Circle.self)
                .overlay {
                    if let ring = (part == .main ? theme.accent : part == .live ? Color.live : nil) {
                        shape.strokeBorder(ring, lineWidth: part == .main ? 2 : 1.5)
                    }
                }
        }
    }

    private var lit: some View {
        let ring = part == .main || part == .hub ? theme.accent : part == .live ? Color.live : nil
        return shape.fill(LinearGradient(colors: [Color(white: 0.12), Color(white: 0.05)], startPoint: .top, endPoint: .bottom))
            .overlay { shape.strokeBorder(ring ?? .white.opacity(0.15), lineWidth: ring == nil ? 1 : 1.5) }
            .shadow(color: (ring ?? .clear).opacity(0.42), radius: ring == nil ? 0 : 7)
    }

    private var line: some View {
        let ring = part == .main || part == .hub ? theme.accent : part == .live ? Color.live : Color.white.opacity(0.36)
        // Over a picture a thin ring alone could be lost.
        return shape.fill(.black.opacity(part == .floating ? 0.3 : 0))
            .overlay { shape.strokeBorder(ring, lineWidth: part == .main || part == .hub ? 2.5 : 1.5) }
    }
}

/// Like the OK button of the TV remote
private struct DarkHub<S: InsettableShape>: View {
    let shape: S
    @Environment(\.theme) private var theme

    var body: some View {
        shape.fill(LinearGradient(colors: [Color(white: 0.09), Color(white: 0.17)], startPoint: .top, endPoint: .bottom))
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [theme.accent.opacity(0.85), theme.accent.opacity(0.25)], startPoint: .top, endPoint: .bottom), lineWidth: 1.3)
            }
    }
}

/// Fine grooves, as rings
private let turnedGrooves = Gradient(stops: (0..<64).map { ring in Gradient.Stop(color: Color.black.opacity(ring % 2 == 0 ? 0 : 0.26), location: Double(ring) / 64) })

/// Black metal from a lathe. The light on it moves as the phone leans.
private struct TurnedMetal<S: InsettableShape>: View {
    let shape: S
    let isRound: Bool
    /// Only the edge shines.
    let isDark: Bool
    private let lean = Lean.shared

    private static var grooves: Gradient { turnedGrooves }

    private static var shine: Gradient {
        let light: [(grey: Double, at: Double)] = [(0.16, 0), (0.56, 0.11), (0.21, 0.23), (0.1, 0.42), (0.36, 0.58), (0.14, 0.7), (0.1, 0.88), (0.16, 1)]
        return Gradient(stops: light.map { Gradient.Stop(color: Color(red: $0.grey, green: $0.grey, blue: min(1, $0.grey * 1.06)), location: $0.at) })
    }

    private static var brushed: [Gradient.Stop] {
        let light: [(grey: Double, at: Double)] = [(0.11, 0), (0.4, 0.24), (0.17, 0.44), (0.11, 0.62), (0.3, 0.82), (0.12, 1)]
        return light.map { Gradient.Stop(color: Color(white: $0.grey), location: $0.at) }
    }

    var body: some View {
        ZStack {
            if isDark {
                shape.fill(Color(white: 0.07))
            } else if isRound {
                // Drawn a little larger, for its edge not to be seen as it turns.
                shape.fill(AngularGradient(gradient: Self.shine, center: .center, angle: .degrees(-130))).rotationEffect(.radians(lean.angle * 1.6))
                shape.fill(RadialGradient(gradient: Self.grooves, center: .center, startRadius: 0, endRadius: 76))
                // Darker behind the symbol
                shape.fill(RadialGradient(stops: [.init(color: Color(white: 0.06), location: 0.2), .init(color: Color(white: 0.06).opacity(0.62), location: 0.5), .init(color: .clear, location: 0.95)],
                                          center: .center, startRadius: 0, endRadius: 30))
            } else {
                let slip = lean.angle * 0.5
                shape.fill(LinearGradient(stops: Self.brushed, startPoint: UnitPoint(x: -0.1 + slip, y: 0.2), endPoint: UnitPoint(x: 1.1 + slip, y: 0.8)))
                shape.fill(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: Color(white: 0.06).opacity(0.62), location: 0.26),
                                                  .init(color: Color(white: 0.06).opacity(0.62), location: 0.74), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
            }
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.52), .white.opacity(0.1), .white.opacity(0.18)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
        }
        .compositingGroup()
        .shadow(color: .black.opacity(0.55), radius: 2.5, y: 1.5)
        .onAppear { lean.join() }
        .onDisappear { lean.leave() }
    }
}

/// How far the phone leans to one side, for as long as anything shines.
@MainActor @Observable final class Lean {
    static let shared = Lean()
    private(set) var angle = 0.0
    @ObservationIgnored private var users = 0
    @ObservationIgnored private var smooth = 0.0
    @ObservationIgnored private let sensor = CMMotionManager()

    private init() {
        let centre = NotificationCenter.default
        centre.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.rest() } }
        centre.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.watch() } }
    }

    func join() {
        users += 1
        watch()
    }

    func leave() {
        users -= 1
        if users <= 0 { rest() }
    }

    private func rest() { sensor.stopDeviceMotionUpdates() }

    private func watch() {
        guard users > 0, sensor.isDeviceMotionAvailable, !sensor.isDeviceMotionActive,
              !UIAccessibility.isReduceMotionEnabled, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        sensor.deviceMotionUpdateInterval = 1 / 15
        sensor.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let gravity = motion?.gravity else { return }
            MainActor.assumeIsolated { self?.leaned(to: gravity) }
        }
    }

    private func leaned(to gravity: CMAcceleration) {
        // Across the screen, whichever way up that is
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let across = switch scene?.interfaceOrientation {
        case .landscapeLeft: gravity.y
        case .landscapeRight: -gravity.y
        case .portraitUpsideDown: -gravity.x
        default: gravity.x
        }
        smooth += (asin(min(0.6, max(-0.6, across))) - smooth) * 0.25
        // Nothing is drawn again for less than can be seen.
        if abs(smooth - angle) > 0.025 { angle = smooth }
    }
}
