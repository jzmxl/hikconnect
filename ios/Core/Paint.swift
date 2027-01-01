import Foundation

/// A colour as three numbers, for working out others from it.
struct Paint: Hashable, Sendable {
    let hex: UInt32

    init(hex: UInt32) { self.hex = hex & 0xFFFFFF }

    /// Six digits, as `text` gives them.
    init?(text: String) {
        guard text.count == 6, text.allSatisfy(\.isHexDigit), let hex = UInt32(text, radix: 16) else { return nil }
        self.init(hex: hex)
    }

    init(red: Double, green: Double, blue: Double) {
        hex = [red, green, blue].reduce(0) { $0 << 8 | UInt32((min(1, max(0, $1)) * 255).rounded()) }
    }

    var red: Double { Double(hex >> 16 & 255) / 255 }
    var green: Double { Double(hex >> 8 & 255) / 255 }
    var blue: Double { Double(hex & 255) / 255 }

    var text: String {
        let digits = String(hex, radix: 16, uppercase: true)
        return String(repeating: "0", count: 6 - digits.count) + digits
    }

    func mixed(with other: Paint, by part: Double) -> Paint {
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * part }
        return Paint(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }

    /// How bright it looks, from 0 to 1 (WCAG's relative luminance).
    var luminance: Double {
        func linear(_ part: Double) -> Double { part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// The same colour, made light enough for black words on it if it isn't.
    var bright: Paint {
        let white = Paint(hex: 0xFFFFFF)
        return (0...20).lazy.map { mixed(with: white, by: Double($0) / 20) }.first { $0.luminance >= 0.23 } ?? white
    }

    /// The same colour, made dark enough to be behind everything if it isn't.
    var dark: Paint {
        let black = Paint(hex: 0)
        return (0...40).lazy.map { mixed(with: black, by: Double($0) / 40) }.first { $0.luminance <= 0.02 } ?? black
    }

    /// White, or nearly.
    var isWhite: Bool { min(red, green, blue) > 0.85 }
}
