import Observation
import SwiftUI

/// What someone has chosen in Settings, there for every screen.
@MainActor @Observable final class Tastes {
    static let shared = Tastes()

    var now: Taste {
        didSet {
            guard now != oldValue else { return }
            Self.write(now, Self.key)
            TimeText.clock = now.clock
        }
    }
    /// The ones they saved
    var setups: [Setup] { didSet { Self.write(setups, Self.setupsKey) } }
    /// How each camera's picture is shown, by its number
    private var pictures: [String: PictureTaste] { didSet { Self.write(pictures, Self.picturesKey) } }
    /// How it was before another setup was put on
    private(set) var before: Setup?

    private static let key = "taste", setupsKey = "setups", picturesKey = "pictures"

    private init() {
        now = Self.read(Self.key) ?? Taste()
        setups = Self.read(Self.setupsKey) ?? []
        pictures = Self.read(Self.picturesKey) ?? [:]
        TimeText.clock = now.clock
    }

    private static func read<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func write(_ value: some Encodable, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    func picture(of camera: Int) -> PictureTaste { pictures["\(camera)"] ?? PictureTaste() }
    func set(_ taste: PictureTaste, of camera: Int) { pictures["\(camera)"] = taste.isUsual ? nil : taste }

    // MARK: Whole setups

    /// Everything as it is now
    func setup(named name: String) -> Setup {
        let defaults = UserDefaults.standard
        func text(_ key: String, _ usual: String) -> String { defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 } ?? usual }
        var setup = Setup(name: name, look: text(Look.key, "bold"), theme: text("theme", "Black"), accent: text(Accent.key, ""), hint: text(Hint.key, "off"),
                          person: text(Theme.personKey, ""), bar: text(BarStyle.key, "drum"))
        setup.taste = now
        return setup
    }

    func wear(_ setup: Setup) {
        before = self.setup(named: "Before")
        put(setup)
    }

    func goBack() {
        guard let before else { return }
        self.before = nil
        put(before)
    }

    private func put(_ setup: Setup) {
        let defaults = UserDefaults.standard
        defaults.set(setup.look, forKey: Look.key)
        defaults.set(setup.theme, forKey: "theme")
        defaults.set(setup.accent, forKey: Accent.key)
        defaults.set(setup.hint, forKey: Hint.key)
        defaults.set(setup.person, forKey: Theme.personKey)
        defaults.set(setup.bar, forKey: BarStyle.key)
        now = setup.taste.keepingCameras(of: now)
    }
}

extension Taste {
    @MainActor static var now: Taste { Tastes.shared.now }
    func shows(_ control: Control) -> Bool { !hidden.contains(control) }
}

// MARK: Lettering

extension Lettering {
    func beside(_ look: Look) -> Lettering { self != .look ? self : look == .monitor ? .typewriter : .standard }

    var design: Font.Design? {
        switch self {
        case .rounded: .rounded
        case .serif: .serif
        case .typewriter: .monospaced
        default: nil
        }
    }

    var width: Font.Width? { self == .wide ? .expanded : self == .narrow ? .condensed : nil }
}

extension View {
    /// Everything in it in the chosen lettering.
    func lettered(_ look: Look) -> some View {
        let letters = Taste.now.letters.beside(look)
        return fontDesign(letters.design).fontWidth(letters.width)
    }
}

extension UIFont {
    private static var made: [String: UIFont] = [:]

    /// For what isn't SwiftUI's. The digits are all as wide.
    @MainActor static func time(_ size: Double, _ weight: UIFont.Weight) -> UIFont {
        let look = Look(rawValue: UserDefaults.standard.string(forKey: Look.key) ?? "") ?? .bold, letters = Taste.now.letters.beside(look)
        let key = "\(letters.rawValue) \(size) \(weight.rawValue)"
        if let font = made[key] { return font }
        var font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        let design: UIFontDescriptor.SystemDesign? = switch letters {
        case .rounded: .rounded
        case .serif: .serif
        case .typewriter: .monospaced
        default: nil
        }
        if let design, let descriptor = font.fontDescriptor.withDesign(design) { font = UIFont(descriptor: descriptor, size: size) }
        made[key] = font
        return font
    }
}

// MARK: Pictures

extension View {
    /// Shown as was chosen for that camera. `flips` is off where the view does that itself.
    @ViewBuilder func tuned(_ camera: Int, flips: Bool = true) -> some View {
        let taste = Tastes.shared.picture(of: camera)
        if taste.isUsual {
            self
        } else {
            brightness(taste.brightness * 0.35)
                .contrast(1 + taste.contrast * 0.6)
                .saturation(1 + taste.colour)
                .scaleEffect(x: flips && taste.isMirrored != taste.isUpsideDown ? -1 : 1, y: flips && taste.isUpsideDown ? -1 : 1)
        }
    }
}

// MARK: Privacy

/// Over everything while the app isn't in front, so that there's nothing to see
/// among the other apps.
struct Curtain: View {
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            theme.background.ignoresSafeArea()
            Lens(theme: theme, size: 92)
        }
        .accessibilityHidden(true)
    }
}
