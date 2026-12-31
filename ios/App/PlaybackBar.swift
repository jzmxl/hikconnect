import SwiftUI

/// The playback bar in the chosen style, with its piece of glass if it has one.
struct PlaybackBar: View {
    let bar: FootageTimeline
    let style: BarStyle

    var body: some View {
        bar.glazed(style, line: bar.line)
    }
}

private extension View {
    /// The glass is behind what's drawn, as it would blur the lines on it. Its edge
    /// and the light on that are in front.
    func glazed(_ style: BarStyle, line: Color) -> some View {
        background { if style != .glassDrum { BarGlass(style: style) } }.overlay { BarGlass(style: style, line: line) }
    }
}

/// The glass in the middle, or only the front of it.
private struct BarGlass: View {
    let style: BarStyle
    /// Set for the front
    var line: Color?

    var body: some View {
        GeometryReader { place in
            let room = Double(place.size.height) - 30
            if let lens = style.lens(in: room) {
                let shape = RoundedRectangle(cornerRadius: lens.corner, style: .circular)
                Group {
                    if let line { front(shape, lens, line) } else { Color.clear.modifier(ClearGlass(shape: shape)) }
                }
                .frame(width: lens.width, height: lens.height)
                .position(x: place.size.width / 2, y: 8 + room / 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func front(_ shape: RoundedRectangle, _ lens: BarStyle.Lens, _ line: Color) -> some View {
        shape.fill(LinearGradient(stops: [.init(color: .white.opacity(0.13), location: 0), .init(color: .white.opacity(0.02), location: 0.45),
                                          .init(color: .white.opacity(0.06), location: 1)], startPoint: .top, endPoint: .bottom))
            .overlay { shape.inset(by: 2).strokeBorder(.white.opacity(0.09), lineWidth: 3) }
            .overlay {
                shape.strokeBorder(LinearGradient(stops: [.init(color: .white.opacity(0.9), location: 0), .init(color: .white.opacity(0.32), location: 0.5),
                                                          .init(color: .white.opacity(0.62), location: 1)], startPoint: .top, endPoint: .bottom), lineWidth: 1.2)
            }
            .overlay(alignment: .topTrailing) {
                Ellipse().fill(.white.opacity(0.7)).frame(width: 10, height: 3.5).rotationEffect(.degrees(26))
                    .padding(.top, 6)
                    .padding(.trailing, max(9, lens.corner * 0.36))
            }
            .overlay { Capsule().fill(line).frame(width: 2.5).shadow(color: line.opacity(0.7), radius: 4) }
    }
}

/// Glass to see through, where there is such a thing.
private struct ClearGlass<S: Shape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        if #available(iOS 26, *) { content.glassEffect(.clear, in: shape) } else { content }
    }
}

// MARK: The buttons

/// Buttons as one piece, for the bars that have glass.
struct ButtonCapsule<Content: View>: View {
    var height = 62.0
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background {
                Capsule().fill(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.08)], startPoint: .top, endPoint: .bottom))
                    .overlay {
                        Capsule().strokeBorder(LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0.12), .white.opacity(0.2)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    }
            }
    }
}

/// Play or pause, made to sit in a capsule.
struct CapsulePlay: View {
    let symbol: String
    let label: String
    var height = 50.0
    let action: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .bold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(.black)
                .frame(width: 64, height: height)
                .background(theme.accent, in: .capsule)
        }
        .buttonStyle(Press(depth: 0.92))
        .accessibilityLabel(label)
    }
}

/// Play or pause in the middle of the dial, like the remote's OK.
struct HubPlay: View {
    let symbol: String
    let label: String
    let size: Double
    let action: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.36, weight: .bold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background {
                    Circle().fill(LinearGradient(colors: [Color(white: 0.09), Color(white: 0.17)], startPoint: .top, endPoint: .bottom))
                    Circle().strokeBorder(LinearGradient(colors: [theme.accent.opacity(0.85), theme.accent.opacity(0.25)], startPoint: .top, endPoint: .bottom), lineWidth: 1.3)
                }
        }
        .buttonStyle(Press(depth: 0.93))
        .accessibilityLabel(label)
    }
}

/// Around the dial
enum DialCorner: CaseIterable {
    case upperLeft, upperRight, lowerLeft, lowerRight

    var alignment: Alignment {
        switch self {
        case .upperLeft: .topLeading
        case .upperRight: .topTrailing
        case .lowerLeft: .bottomLeading
        case .lowerRight: .bottomTrailing
        }
    }
}

/// The dial, with a button in its middle and one in each corner around it.
struct DialPanel<Dial: View, Hub: View, Corner: View>: View {
    @ViewBuilder let dial: Dial
    /// Given how wide it is.
    @ViewBuilder let hub: (Double) -> Hub
    @ViewBuilder let corner: (DialCorner) -> Corner

    /// As large as fits under the picture.
    @MainActor static var size: Double {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let room = scene?.keyWindow?.bounds.size ?? scene?.screen.bounds.size ?? CGSize(width: 390, height: 844)
        return Wheel.size(width: room.width, height: room.height)
    }

    var body: some View {
        let size = Self.size
        dial
            .frame(height: size + BarFace.margin * 2)
            .overlay { hub((size * BarFace.hub).rounded()) }
            .overlay {
                ZStack {
                    ForEach(DialCorner.allCases, id: \.self) { place in
                        corner(place).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: place.alignment)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            }
    }
}

// MARK: Choosing one

/// Each style at work on the same evening.
struct BarStylePicker: View {
    @AppStorage(BarStyle.key) private var chosen = BarStyle.drum
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 12)], spacing: 16) {
                ForEach(BarStyle.allCases, id: \.self) { style in
                    let isChosen = style == chosen
                    Button { withAnimation(.springy) { chosen = style } } label: {
                        VStack(spacing: 8) {
                            BarSample(style: style)
                                .frame(height: 104)
                                .frame(maxWidth: .infinity)
                                .background(theme.surface)
                                .clipShape(.rect(cornerRadius: 18, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .strokeBorder(isChosen ? theme.accent : .white.opacity(0.12), lineWidth: isChosen ? 2.5 : 1)
                                }
                            Text(style.name).font(.footnote).fontWeight(isChosen ? .semibold : .regular)
                                .foregroundStyle(isChosen ? .white : .quiet)
                        }
                    }
                    .buttonStyle(Press(depth: 0.96))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(style.name)
                    .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("bar-\(style.rawValue)")
                }
            }
            .padding(16)
            Text("The buttons change to go with the slider. Sideways there’s no room for the dial, so it’s the metal drum there.")
                .font(.footnote).foregroundStyle(Color.quiet)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
        }
        .background { Backdrop() }
        .navigationTitle("Slider style")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: chosen)
    }
}

/// A real one, but smaller, and only to look at.
private struct BarSample: View {
    let style: BarStyle
    @Environment(\.theme) private var theme

    var body: some View {
        GeometryReader { place in
            let wide = 300.0, tall = style == .dial ? 220.0 : style.height, part = Double(place.size.width) / wide
            let y: Double = style == .dial ? tall * part / 2 + 6 : Double(place.size.height) / 2 + 4
            SampleFace(style: style, theme: theme)
                .glazed(style, line: theme.accent)
                .overlay {
                    if style == .dial { HubPlay(symbol: "pause.fill", label: "", size: (tall / 2 - BarFace.margin) * 2 * BarFace.hub) {} }
                }
                .frame(width: wide, height: tall)
                .scaleEffect(part)
                .position(x: place.size.width / 2, y: y)
        }
        .allowsHitTesting(false)
    }
}

private struct SampleFace: UIViewRepresentable {
    let style: BarStyle
    let theme: Theme

    func makeUIView(context _: Context) -> BarFace { BarFace() }

    func updateUIView(_ face: BarFace, context _: Context) {
        let day = NVRTime.startOfDay(Date.now + Double(TimeZone.current.secondsFromGMT())), time = day + 17.5 * 3600
        // The sky is only worth seeing from further away.
        let zoom = style == .sky ? 0.009 : style == .dial ? 0.5 : 0.42
        func event(_ from: Double, _ long: Double, _ kind: Motion.Kind) -> Motion {
            Motion(span: Footage(start: time + from / zoom, end: time + (from + long) / zoom), kinds: [kind])
        }
        face.style = style
        face.theme = theme
        if style == .filmstrip, face.stand == nil, let site = SharedCameras.read().sites.first, let camera = site.cameras.first {
            face.stand = Stills.load(site.id * 1000 + camera.channel, width: 300).0
        }
        (face.time, face.now, face.pointsPerSecond, face.line) = (time, day + 86400, zoom, UIColor(theme.accent))
        face.footage = [Footage(start: time - 200 / zoom, end: time + 175 / zoom)]
        face.motion = [event(-128, 10, .vehicle), event(-62, 28, .person), event(58, 9, .animal), event(108, 34, .person)]
        face.redraw()
    }
}
