import SwiftUI

// What the screens have in common: how things move, large type, round buttons,
// and the panel under the picture.

extension Animation {
    /// Whatever answers a finger overshoots a little, like something with weight.
    /// With Reduce Motion on it only fades.
    @MainActor static var springy: Animation {
        UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.2) : .spring(duration: 0.42, bounce: 0.34)
    }

    /// Pictures only settle into place. They fill the screen's width, so overshooting
    /// would take them over each other and off its edge.
    @MainActor static var settle: Animation {
        UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.2) : .smooth(duration: 0.32)
    }
}

/// Large, tight type for the one thing a screen is about.
private struct Display: ViewModifier {
    @ScaledMetric private var size: Double

    init(_ size: Double) { _size = ScaledMetric(wrappedValue: size, relativeTo: .largeTitle) }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: .bold)).tracking(size * -0.035)
    }
}

extension View {
    func display(_ size: Double) -> some View { modifier(Display(size)).dynamicTypeSize(...DynamicTypeSize.accessibility1) }

    /// Where a camera grows from when it's opened, and goes back to.
    @ViewBuilder func grows(_ id: Int, in space: Namespace.ID, corner: Double) -> some View {
        if #available(iOS 18, *) {
            matchedTransitionSource(id: id, in: space) { $0.clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous)) }
        } else {
            self
        }
    }

    @ViewBuilder func grown(from id: Int, in space: Namespace.ID) -> some View {
        if #available(iOS 18, *), !UIAccessibility.isReduceMotionEnabled {
            // Swipes here change camera and move through time, so none may close it halfway.
            navigationTransition(.zoom(sourceID: id, in: space)).interactiveDismissDisabled()
        } else {
            self
        }
    }
}

/// Gives under the finger and springs back.
struct Press: ButtonStyle {
    var depth = 0.88
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? 1 : 0.35)
            .scaleEffect(configuration.isPressed ? depth : 1)
            .animation(.springy, value: configuration.isPressed)
    }
}

/// The face of a round button, for menus too.
struct RoundFace: View {
    let symbol: String
    var size = 46.0
    /// Plain, for a button that's on glass already. None is glass itself.
    var fill: Color? = Color.white.opacity(0.11)

    var body: some View {
        let face = Image(systemName: symbol)
            .font(.system(size: size * 0.4, weight: .semibold))
            .contentTransition(.symbolEffect(.replace))
            .frame(width: size, height: size)
        Group {
            if let fill { face.background(fill, in: .circle) } else { face.glass(.circle, isInteractive: true) }
        }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
    }
}

struct RoundButton: View {
    let symbol: String
    let label: String
    var size = 46.0
    var fill: Color? = Color.white.opacity(0.11)
    let action: () -> Void

    var body: some View {
        Button(action: action) { RoundFace(symbol: symbol, size: size, fill: fill) }
            .buttonStyle(Press())
            .accessibilityLabel(label)
    }
}

extension View {
    /// A short word or two on a rounded button.
    func pill(_ fill: Color = .white.opacity(0.11), height: Double = 38) -> some View {
        lineLimit(1)
            .padding(.horizontal, 14)
            .frame(minHeight: height)
            .background(fill, in: .capsule)
            .frame(minHeight: 44)
            .contentShape(.rect)
    }
}

/// A panel whose top edge rises around the time.
struct Rise: Shape {
    /// Half the width that's raised.
    var half: Double
    static let height = 20.0
    var animatableData: Double { get { half } set { half = newValue } }

    func path(in rect: CGRect) -> Path {
        let corner = 30.0, slope = 30.0, middle = rect.midX, low = rect.minY + Self.height, top = rect.minY
        let half = max(24, min(half, rect.width / 2 - corner - slope))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: low + corner))
        path.addQuadCurve(to: CGPoint(x: rect.minX + corner, y: low), control: CGPoint(x: rect.minX, y: low))
        path.addLine(to: CGPoint(x: middle - half - slope, y: low))
        path.addCurve(to: CGPoint(x: middle - half + 22, y: top), control1: CGPoint(x: middle - half - 6, y: low), control2: CGPoint(x: middle - half - 4, y: top))
        path.addLine(to: CGPoint(x: middle + half - 22, y: top))
        path.addCurve(to: CGPoint(x: middle + half + slope, y: low), control1: CGPoint(x: middle + half + 4, y: top), control2: CGPoint(x: middle + half + 6, y: low))
        path.addLine(to: CGPoint(x: rect.maxX - corner, y: low))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: low + corner), control: CGPoint(x: rect.maxX, y: low))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// The controls at the bottom of the screen, with the time held at the top.
struct TimePanel<Clock: View, Content: View>: View {
    /// The picture whose light falls on it, if any does
    var light: (() -> CVPixelBuffer?)?
    @ViewBuilder let clock: Clock
    @ViewBuilder let content: Content
    @State private var width = 120.0

    var body: some View {
        let shape = Rise(half: width / 2 + 14)
        VStack(spacing: 0) {
            clock
                .fixedSize()
                .onGeometryChange(for: Double.self) { $0.size.width } action: { new in withAnimation(.springy) { width = new } }
                .padding(.top, 8)
            content
        }
        .frame(maxWidth: .infinity)
        .background { Color.clear.glass(shape).ignoresSafeArea(edges: .bottom) }
        .background {
            if let light {
                Glow(picture: light).blur(radius: 18).opacity(0.55).clipShape(shape).ignoresSafeArea(edges: .bottom)
            }
        }
    }
}

/// The time on the panel, on the colour of what's showing: live, or not.
struct ClockFace: View {
    let text: String
    var isLive = false
    @Environment(\.theme) private var theme

    var body: some View {
        Text(text)
            .font(.callout.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(.black)
            .padding(.horizontal, 15)
            .frame(minHeight: 34)
            .background(isLive ? Color.live : theme.accent, in: .capsule)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

extension Theme {
    /// The same everywhere, so a colour on the timeline can be looked for in the list.
    func hue(of kind: Motion.Kind) -> Color {
        switch kind {
        case .crossing, .zone, .loitering: Color(hex: 0xFF7038)
        case .person: Color(hex: person.hex)
        case .vehicle: Color(hex: 0x1FC0AB)
        case .animal: Color(hex: 0x86D35C)
        case .visitor: Color(hex: 0xFF6E9C)
        case .package, .left, .taken: Color(hex: 0xB78BFF)
        case .other: Color(hex: 0xF5BE3D)
        }
    }
}

/// Goes back to the whole evening after a closer look. Only there while it's of use.
struct ZoomOut: View {
    @Binding var zoom: Double

    var body: some View {
        if BarZoom.isClose(zoom) {
            Button { zoom = BarZoom.normal } label: { Image(systemName: "minus.magnifyingglass").pill() }
                .buttonStyle(Press(depth: 0.92))
                .font(.subheadline.weight(.semibold))
                .accessibilityLabel("Zoom out")
                .transition(.scale(scale: 0.4).combined(with: .opacity))
        }
    }
}

/// What it was, as a symbol on its colour.
struct KindTile: View {
    let kind: Motion.Kind
    var size = 46.0
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.black)
            .frame(width: size, height: size)
            .background(theme.hue(of: kind), in: .rect(cornerRadius: size * 0.32, style: .continuous))
            .accessibilityHidden(true)
    }
}
