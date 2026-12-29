import SwiftUI

/// How the app is laid out. Themes give either one its colours.
enum Look: String, CaseIterable {
    /// Pictures edge to edge, like a wall of monitors, and nothing else.
    case simple
    /// Rounded pictures and glass controls, lit by what the cameras see.
    case glow

    var name: String { self == .simple ? "Simple" : "Glow" }
    var gap: Double { self == .simple ? 3 : 10 }
    var margin: Double { self == .simple ? 0 : 12 }
    var corner: Double { self == .simple ? 0 : 20 }
}

extension EnvironmentValues {
    @Entry var look = Look.simple
}

extension View {
    /// Glass, for controls that float over pictures.
    @ViewBuilder func glass(_ shape: some Shape) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }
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
        HStack(spacing: 12) {
            ForEach(Look.allCases, id: \.self) { look in
                let isChosen = look == chosen
                Button { chosen = look } label: {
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
                .buttonStyle(.plain)
                .accessibilityLabel(look.name)
                .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .sensoryFeedback(.selection, trigger: chosen)
    }

    private func drawing(_ look: Look) -> some View {
        let isGlow = look == .glow
        let picture = RoundedRectangle(cornerRadius: isGlow ? 6 : 0).fill(isGlow ? theme.accent.opacity(0.42) : theme.surface)
        return VStack(spacing: isGlow ? 5 : 1.5) {
            Capsule().fill(.white.opacity(0.8)).frame(width: 46, height: 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isGlow ? 2 : 8)
                .padding(.bottom, 4)
            picture
            if isGlow { HStack(spacing: 5) { picture; picture } } else { picture }
        }
        .padding(isGlow ? 8 : 0)
        .padding(.top, isGlow ? 4 : 10)
        .background {
            LinearGradient(colors: [isGlow ? theme.accent.opacity(0.4) : .clear, .clear], startPoint: .top, endPoint: .bottom)
        }
        .background(theme.background)
    }
}
