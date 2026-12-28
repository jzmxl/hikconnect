import SwiftUI

/// The app's colours. All are dark, and taken from what a camera sees at night.
struct Theme: Identifiable, Equatable {
    let id: String
    let name: String
    let background: Color
    let surface: Color
    let accent: Color

    private init(_ id: String, _ name: String, _ background: UInt32, _ surface: UInt32, _ accent: UInt32) {
        (self.id, self.name) = (id, name)
        (self.background, self.surface, self.accent) = (Color(hex: background), Color(hex: surface), Color(hex: accent))
    }

    static let all = [
        Theme("Black", "Black", 0x000000, 0x1B1B1D, 0xF2F2F2),
        Theme("Moonlight", "Moonlight", 0x14181F, 0x222833, 0xA9C4EA),
        Theme("Dusk", "Dusk", 0x1B1326, 0x2B2039, 0xF4A583),
        Theme("StreetLight", "Street light", 0x1A1108, 0x2C2012, 0xFFB84D),
        Theme("Harbour", "Harbour", 0x06191F, 0x0F2A33, 0x74D2D6),
        Theme("NightVision", "Night vision", 0x08140D, 0x13261A, 0x9BE0A8),
    ]

    static func named(_ id: String) -> Theme { all.first { $0.id == id } ?? all[0] }

    /// A white switch has no visible knob.
    var switchTint: Color { id == "Black" ? .live : accent }
    var icon: String? { id == "Black" ? nil : "Icon\(id)" }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }

    static let live = Color(hex: 0x30D158)
    static let quiet = Color(white: 1, opacity: 0.64)
}

extension Font {
    /// Headings are wide, like the lettering cameras put on their pictures.
    static func wide(_ style: Font.TextStyle) -> Font { .system(style, weight: .semibold).width(.expanded) }
}

extension EnvironmentValues {
    @Entry var theme = Theme.all[0]
}

/// The app's mark: a lens with its light on.
struct Lens: View {
    var theme: Theme
    var size: Double

    var body: some View {
        ZStack {
            Circle().fill(theme.surface)
            Circle().strokeBorder(theme.accent, lineWidth: size * 0.07)
            Circle().fill(theme.accent).frame(width: size * 0.41)
            Circle().fill(Color.live)
                .frame(width: size * 0.15)
                .padding(size * 0.04)
                .background(theme.background, in: .circle)
                .offset(x: size * 0.36, y: -size * 0.36)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
