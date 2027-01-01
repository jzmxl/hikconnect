import SwiftUI

/// How the app is laid out. Themes give each its colours, and controls are glass in all.
enum Look: String, CaseIterable {
    /// Large type and rounded pictures on plain colour.
    case bold
    /// The same, lit by what the cameras see.
    case glow
    /// Pictures edge to edge, and little else.
    case simple
    /// A guard's desk: screens side by side that say what a recorder says.
    case monitor

    static let key = "style"
    var name: String { rawValue.capitalized }
    /// Whether its pictures reach both sides of the screen, unless something else was chosen
    var isWhole: Bool { self == .simple || self == .monitor }
    var ownGap: Double { self == .monitor ? 2 : isWhole ? 3 : 10 }
    var ownMargin: Double { isWhole ? 0 : 12 }
    var ownCorner: Double { isWhole ? 0 : 24 }
    @MainActor var gap: Double { Taste.now.gap ?? ownGap }
    @MainActor var margin: Double { Taste.now.margin ?? ownMargin }
    @MainActor var corner: Double { Taste.now.corner ?? ownCorner }
    /// For cards and the like
    func corner(of usual: Double) -> Double { self == .monitor ? 3 : usual }
}

extension EnvironmentValues {
    @Entry var look = Look.bold
}

extension View {
    /// Liquid Glass, for what floats over the pictures, with a little of the theme's
    /// colour if that's wanted. `isInteractive` if it's touched itself.
    func glass(_ shape: some Shape, isInteractive: Bool = false) -> some View {
        modifier(Glazed(shape: shape, isInteractive: isInteractive))
    }
}

private struct Glazed<S: Shape>: ViewModifier {
    let shape: S
    let isInteractive: Bool
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.tint(theme.glass).interactive(isInteractive), in: shape)
        } else {
            content
                .background(theme.glass ?? .clear, in: shape)
                .background(.ultraThinMaterial, in: shape)
        }
    }
}

/// Glass can't see other glass, so what's side by side is drawn as one.
struct GlassGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing: 4) { content } } else { content }
    }
}

/// Behind everything: the theme's colour, with light from above if there's a hint of colour.
struct Backdrop: View {
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            theme.background
            if Taste.now.backdrop == .sky { SkyOutside() }
        }
            .overlay {
                LinearGradient(stops: [.init(color: theme.accent.opacity(theme.hint.wash), location: 0),
                                       .init(color: theme.accent.opacity(theme.hint.wash * 0.3), location: 0.3),
                                       .init(color: theme.accent.opacity(0), location: 0.65)], startPoint: .top, endPoint: .bottom)
            }
            .ignoresSafeArea()
    }
}

/// The sky as it is about now, dark enough for white words on it.
private struct SkyOutside: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { moment in
            let sky = Sun.sky(on: moment.date)
            let high = colour(sky.high), low = colour(sky.low)
            LinearGradient(stops: [.init(color: high, location: 0), .init(color: low, location: 0.55), .init(color: low.opacity(0.35), location: 1)], startPoint: .top, endPoint: .bottom)
                .overlay { Color.black.opacity(0.42) }
        }
        .accessibilityHidden(true)
    }

    private func colour(_ parts: (Double, Double, Double)) -> Color { Color(red: parts.0, green: parts.1, blue: parts.2) }
}

/// The light a camera's picture casts on the wall behind it. It's grey when the
/// picture is, and follows it a moment behind.
struct Glow: View {
    /// Asked every so often. Nil leaves things dark.
    let picture: () -> CVPixelBuffer?
    @State private var light: Light?
    @Environment(\.accessibilityReduceTransparency) private var isPlain

    private struct Light: Equatable {
        let id: Int
        let image: UIImage
    }

    var body: some View {
        ZStack {
            if let light, !isPlain {
                Image(uiImage: light.image)
                    .resizable()
                    .interpolation(.high)
                    .id(light.id)
                    .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task {
            var id = 0
            while !Task.isCancelled {
                id += 1
                nonisolated(unsafe) let now = picture()
                let image = await Task.detached(priority: .utility) { now.flatMap(Stills.light(from:)) }.value
                withAnimation(.linear(duration: light == nil ? 0.5 : 1.4)) { light = image.map { Light(id: id, image: $0) } }
                try? await Task.sleep(for: .seconds(light == nil ? 0.5 : 1.5))
            }
        }
    }
}

/// Each look as a tiny drawing of the main screen.
struct LookPicker: View {
    @Binding var chosen: Look
    let theme: Theme

    var body: some View {
        HStack(spacing: 10) {
            ForEach(Look.allCases, id: \.self) { look in
                let isChosen = look == chosen
                Button { withAnimation(.springy) { chosen = look } } label: {
                    VStack(spacing: 8) {
                        drawing(look)
                            .frame(height: 132)
                            .clipShape(.rect(cornerRadius: 12))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(isChosen ? theme.accent : .white.opacity(0.14), lineWidth: isChosen ? 2.5 : 1)
                            }
                        Text(look.name).font(.footnote).fontWeight(isChosen ? .semibold : .regular)
                            .foregroundStyle(isChosen ? .white : .quiet)
                    }
                }
                .buttonStyle(Press(depth: 0.94))
                .accessibilityLabel(look.name)
                .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .sensoryFeedback(.selection, trigger: chosen)
    }

    private func drawing(_ look: Look) -> some View {
        let isSimple = look.isWhole
        let picture = RoundedRectangle(cornerRadius: isSimple ? 0 : 6).fill(look == .glow ? theme.accent.opacity(0.42) : Color.white.opacity(0.2))
        return VStack(spacing: isSimple ? 1.5 : 4) {
            RoundedRectangle(cornerRadius: look == .monitor ? 0 : 3.5).fill(look == .monitor ? theme.accent : .white).frame(width: 44, height: look == .monitor ? 5 : 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isSimple ? 8 : 2)
                .padding(.bottom, 4)
            if look == .monitor {
                ForEach(0..<3, id: \.self) { _ in HStack(spacing: 1.5) { screen; screen } }
            } else {
                picture
                if isSimple { picture } else { HStack(spacing: 4) { picture; picture } }
            }
        }
        .padding(isSimple ? 0 : 7)
        .padding(.top, isSimple ? 11 : 4)
        .background {
            LinearGradient(colors: [look == .glow ? theme.accent.opacity(0.4) : .clear, .clear], startPoint: .top, endPoint: .bottom)
        }
        .background(theme.background)
    }

    private var screen: some View {
        Rectangle().fill(.white.opacity(0.16))
            .overlay(alignment: .topLeading) { Rectangle().fill(.white.opacity(0.7)).frame(width: 11, height: 1.5).padding(3) }
            .overlay(alignment: .bottomTrailing) { Circle().fill(Color.live).frame(width: 3, height: 3).padding(3) }
    }
}
