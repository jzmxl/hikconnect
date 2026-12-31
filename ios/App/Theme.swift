import SwiftUI

/// The app's colours. All are dark, and taken from what a camera sees at night.
struct Theme: Identifiable, Equatable {
    let id: String
    let name: String
    /// What the colours are made of.
    private var base: Paint, raised: Paint, bright: Paint
    private(set) var hint = Hint.off
    /// People on the playback bar, and wherever else they're marked.
    private(set) var person = Theme.blue
    static let blue = Paint(hex: 0x5B8CFF), personKey = "personColour"

    private init(_ id: String, _ name: String, _ background: UInt32, _ surface: UInt32, _ accent: UInt32) {
        (self.id, self.name) = (id, name)
        (base, raised, bright) = (Paint(hex: background), Paint(hex: surface), Paint(hex: accent))
    }

    var background: Color { Color(hex: base.hex) }
    var surface: Color { Color(hex: raised.hex) }
    var accent: Color { Color(hex: bright.hex) }
    /// What glass is tinted with, if it is.
    var glass: Color? { hint == .off ? nil : accent.opacity(hint.glass) }

    /// The same theme with an accent someone chose, as `Paint` writes it, and some
    /// of it in everything else. No accent leaves the theme's own, and people are
    /// blue unless they're given a colour too.
    func wearing(_ chosen: String, _ hint: Hint, person: String = "") -> Theme {
        var new = self
        if let person = Paint(text: person) { new.person = person.bright }
        if let chosen = Paint(text: chosen) { new.bright = chosen.bright }
        new.hint = hint
        new.base = base.mixed(with: new.bright, by: hint.background)
        new.raised = raised.mixed(with: new.bright, by: hint.surface)
        return new
    }

    static let all = [
        Theme("Black", "Black", 0x000000, 0x1B1B1D, 0xF2F2F2),
        Theme("Moonlight", "Moonlight", 0x14181F, 0x222833, 0xA9C4EA),
        Theme("Dusk", "Dusk", 0x1B1326, 0x2B2039, 0xF4A583),
        Theme("StreetLight", "Street light", 0x1A1108, 0x2C2012, 0xFFB84D),
        Theme("Harbour", "Harbour", 0x06191F, 0x0F2A33, 0x74D2D6),
        Theme("NightVision", "Night vision", 0x08140D, 0x13261A, 0x9BE0A8),
        Theme("Phosphor", "Phosphor", 0x010602, 0x0A1A0F, 0x4DFF88),
        Theme("Ember", "Ember", 0x120706, 0x26110F, 0xFF6B57),
        Theme("DeepSea", "Deep sea", 0x050B1E, 0x101B3B, 0x8FAEFF),
        Theme("Orchid", "Orchid", 0x170B18, 0x2A172C, 0xF29BDC),
        Theme("Sand", "Sand", 0x17130C, 0x2A2418, 0xEBD6A4),
        Theme("Steel", "Steel", 0x0E1012, 0x20242A, 0xC3CFDB),
    ]

    static func named(_ id: String) -> Theme {
        all.first { $0.id == id } ?? Paint(text: String(id.dropFirst(ownMark.count))).map { id.hasPrefix(ownMark) ? own($0) : all[0] } ?? all[0]
    }

    // MARK: One's own

    private static let ownMark = "own:"
    static func id(own paint: Paint) -> String { ownMark + paint.text }
    var isOwn: Bool { id.hasPrefix(Self.ownMark) }

    /// Made from one colour, which is behind everything.
    private static func own(_ paint: Paint) -> Theme {
        let base = paint.dark, white = Paint(hex: 0xFFFFFF)
        return Theme(id(own: paint), "Your own", base.hex, base.mixed(with: white, by: 0.1).hex, paint.mixed(with: white, by: 0.72).hex)
    }

    /// A white switch has no visible knob.
    var switchTint: Color { bright.isWhite ? .live : accent }
    var icon: String? { id == "Black" || isOwn ? nil : "Icon\(id)" }
}

/// How much of the accent gets into everything else. All of it stays dark.
enum Hint: String, CaseIterable, Codable {
    case off, hint, more, strong

    static let key = "hint"
    var name: String { rawValue.capitalized }
    /// The parts of it in the background, in what's on that, in glass, and in the
    /// light at the top of the screen.
    private var parts: (Double, Double, Double, Double) {
        switch self {
        case .off: (0, 0, 0, 0)
        case .hint: (0.035, 0.09, 0.14, 0.13)
        case .more: (0.07, 0.16, 0.24, 0.22)
        case .strong: (0.12, 0.25, 0.38, 0.34)
        }
    }
    var background: Double { parts.0 }
    var surface: Double { parts.1 }
    var glass: Double { parts.2 }
    var wash: Double { parts.3 }
}

/// Accents to choose from. Black words can be read on all of them.
struct Accent: Identifiable {
    let name: String
    let paint: Paint
    var id: String { paint.text }

    static let key = "accent"
    static let all = [
        ("White", 0xF2F2F2), ("Sky", 0x64D2FF), ("Blue", 0x6FA8FF), ("Violet", 0xA79BFF), ("Purple", 0xD08CFF), ("Pink", 0xFF7AB2),
        ("Red", 0xFF7B72), ("Orange", 0xFF9F45), ("Yellow", 0xFFD84D), ("Lime", 0xB9E769), ("Mint", 0x63E6BE),
    ].map { Accent(name: $0, paint: Paint(hex: $1)) }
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
