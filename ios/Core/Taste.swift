import Foundation

/// How someone likes the app: whatever isn't its colours or its layout. Each has a
/// usual value, and anything missing or unknown in what was saved gets that.
struct Taste: Codable, Equatable {
    // The buttons
    var buttons = ButtonLook.auto
    var hidden: Set<Control> = []
    /// Seconds
    var back = 10, forward = 10, replay = 30
    /// A click with each button
    var clicks = false

    // Words
    var letters = Lettering.look
    /// Of the large ones, as a part of their usual size
    var headings = 1.0
    var clock = ClockStyle.phone
    var headline = Headline.cameras
    var ownHeadline = ""

    // The wall
    /// How many across, or 0 for as many as fit
    var columns = 0
    var lead = Lead.look
    var shape = TileShape.wide
    var names = Names.look
    var edge = TileEdge.look
    var backdrop = BackdropStyle.plain
    /// Nil is the look's own.
    var corner: Double?
    var gap: Double?
    var margin: Double?
    var showsSeen = true
    var showsAway = true
    /// The cameras that count for it, or none for all of them
    var awayCameras: Set<Int> = []
    var staysAwake = false
    var hidesInSwitcher = false
    /// A camera to begin with
    var opens: Int?

    // Watching
    var showsStrip = true
    /// Seconds until the controls go by themselves, or 0 for never
    var hidesAfter = 0
    var doubleTap = DoubleTap.zoom
    /// How much a double tap enlarges
    var enlarges = 3.0
    var closesOnSwipe = true
    /// Seconds for each camera when they're shown one after another
    var tour = 10

    // Playback
    /// Seconds before something happens
    var leadIn = 3
    var tickFeel = TickFeel.usual
    var tickGap = TickGap.usual
    /// Colours of what happened, by the names of `EventColour`
    var colours: [String: String] = [:]

    // By the bed
    var bedside = Bedside()

    struct Bedside: Codable, Equatable {
        var camera: Int?
        /// From 0 to 1
        var light = 0.45
        /// Red doesn't keep anyone awake.
        var isRed = true
        var showsPicture = true
    }

    init() {}

    init(from decoder: Swift.Decoder) throws { // the app has another
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ value: inout T) {
            if let new = try? saved.decodeIfPresent(T.self, forKey: key) { value = new }
        }
        func maybe<T: Decodable>(_ key: CodingKeys) -> T? { (try? saved.decodeIfPresent(T.self, forKey: key)) ?? nil }
        read(.buttons, &buttons)
        read(.hidden, &hidden)
        read(.back, &back)
        read(.forward, &forward)
        read(.replay, &replay)
        read(.clicks, &clicks)
        read(.letters, &letters)
        read(.headings, &headings)
        read(.clock, &clock)
        read(.headline, &headline)
        read(.ownHeadline, &ownHeadline)
        read(.columns, &columns)
        read(.lead, &lead)
        read(.shape, &shape)
        read(.names, &names)
        read(.edge, &edge)
        read(.backdrop, &backdrop)
        (corner, gap, margin, opens) = (maybe(.corner), maybe(.gap), maybe(.margin), maybe(.opens))
        read(.showsSeen, &showsSeen)
        read(.showsAway, &showsAway)
        read(.awayCameras, &awayCameras)
        read(.staysAwake, &staysAwake)
        read(.hidesInSwitcher, &hidesInSwitcher)
        read(.showsStrip, &showsStrip)
        read(.hidesAfter, &hidesAfter)
        read(.doubleTap, &doubleTap)
        read(.enlarges, &enlarges)
        read(.closesOnSwipe, &closesOnSwipe)
        read(.tour, &tour)
        read(.leadIn, &leadIn)
        read(.tickFeel, &tickFeel)
        read(.tickGap, &tickGap)
        read(.colours, &colours)
        read(.bedside, &bedside)
        tidy()
    }

    /// What's offered in Settings. A setup from someone else could have anything in it.
    static let skips = [5, 10, 15, 30, 60], leadIns = [0, 3, 5, 10, 20], rests = [0, 3, 5, 10, 30], tours = [5, 10, 20, 30, 60]
    static let headingSizes = 0.7...1.2, corners = 0.0...40.0, gaps = 0.0...24.0, enlargements = 2.0...6.0

    private mutating func tidy() {
        let usual = Taste()
        func one(of all: [Int], _ value: Int, _ usual: Int) -> Int { all.contains(value) ? value : usual }
        func within(_ range: ClosedRange<Double>, _ value: Double) -> Double { value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : range.lowerBound }
        back = one(of: Self.skips, back, usual.back)
        forward = one(of: Self.skips, forward, usual.forward)
        replay = one(of: Self.skips, replay, usual.replay)
        leadIn = one(of: Self.leadIns, leadIn, usual.leadIn)
        hidesAfter = one(of: Self.rests, hidesAfter, usual.hidesAfter)
        tour = one(of: Self.tours, tour, usual.tour)
        columns = one(of: [0, 1, 2, 3, 4], columns, 0)
        headings = within(Self.headingSizes, headings)
        enlarges = within(Self.enlargements, enlarges)
        bedside.light = within(0.1...1, bedside.light)
        corner = corner.map { within(Self.corners, $0) }
        gap = gap.map { within(Self.gaps, $0) }
        margin = margin.map { within(Self.gaps, $0) }
        ownHeadline = String(ownHeadline.prefix(40))
        colours = colours.filter { Paint(text: $0.value) != nil && EventColour(rawValue: $0.key) != nil }
    }

    /// Without what's about the cameras here, which mean nothing on another phone.
    var portable: Taste {
        var new = self
        (new.opens, new.bedside.camera, new.awayCameras) = (nil, nil, [])
        return new
    }

    /// The same, but with the cameras that were chosen here.
    func keepingCameras(of old: Taste) -> Taste {
        var new = self
        (new.opens, new.bedside.camera, new.awayCameras) = (old.opens, old.bedside.camera, old.awayCameras)
        return new
    }
}

/// Something to choose from in Settings.
protocol Choice: RawRepresentable, CaseIterable, Hashable, Codable where RawValue == String, AllCases == [Self] {
    var name: String { get }
}

/// What the buttons are made of.
enum ButtonLook: String, Choice {
    /// Whatever goes with the playback bar
    case auto
    case solid, glass, metal, lit, line

    var name: String {
        switch self {
        case .auto: "Match my slider"
        case .solid: "Solid"
        case .glass: "Glass"
        case .metal: "Metal"
        case .lit: "Backlit"
        case .line: "Outline"
        }
    }

    func beside(_ bar: BarStyle) -> ButtonLook {
        guard self == .auto else { return self }
        switch bar {
        case .drum, .dial: return .metal
        case .glassDrum, .lens, .liquid, .pulse, .filmstrip, .ribbon: return .glass
        case .pills, .wave: return .lit
        case .badges, .sky, .flat: return .solid
        }
    }
}

/// Buttons that can be left out. The others are needed to find the way back.
enum Control: String, Choice {
    case photo, record, replay, talk, float, events, skips, speed, star, share, together

    var name: String {
        switch self {
        case .photo: "Take photo"
        case .record: "Record"
        case .replay: "Replay the last moments"
        case .talk: "Talk"
        case .float: "Floating picture"
        case .events: "Previous and next event"
        case .skips: "Back and forward"
        case .speed: "Speed"
        case .star: "Save this moment"
        case .share: "Save or send"
        case .together: "With other cameras"
        }
    }

    var symbol: String {
        switch self {
        case .photo: "camera.fill"
        case .record: "record.circle"
        case .replay: "gobackward.30"
        case .talk: "mic.fill"
        case .float: "pip.enter"
        case .events: "forward.end.fill"
        case .skips: "goforward.10"
        case .speed: "gauge.with.dots.needle.67percent"
        case .star: "star.fill"
        case .share: "square.and.arrow.up"
        case .together: "rectangle.split.2x2.fill"
        }
    }
}

enum Lettering: String, Choice {
    case look, standard, rounded, wide, narrow, serif, typewriter

    var name: String {
        switch self {
        case .look: "Goes with the look"
        case .standard: "Standard"
        case .rounded: "Rounded"
        case .wide: "Wide"
        case .narrow: "Narrow"
        case .serif: "Serif"
        case .typewriter: "Typewriter"
        }
    }
}

enum ClockStyle: String, Choice {
    case phone, twelve, twentyFour
    var name: String { self == .phone ? "As on the phone" : self == .twelve ? "12-hour" : "24-hour" }
}

/// What's written large on the main screen.
enum Headline: String, Choice {
    case cameras, time, own, nothing
    var name: String { ["How many are live", "The time", "Your own words", "Nothing"][Self.allCases.firstIndex(of: self)!] }
}

enum Lead: String, Choice {
    case look, on, off
    var name: String { ["Goes with the look", "On", "Off"][Self.allCases.firstIndex(of: self)!] }
}

enum TileShape: String, Choice {
    case wide, classic, square, own
    var name: String { ["Wide", "4:3", "Square", "Each its own"][Self.allCases.firstIndex(of: self)!] }
    /// Across for each one down, or nil for the camera's
    var aspect: Double? { [16.0 / 9, 4.0 / 3, 1, nil][Self.allCases.firstIndex(of: self)!] }
}

/// How a camera's name is written on its picture.
enum Names: String, Choice {
    case look, shade, tag, screen, below, none
    var name: String { ["Goes with the look", "On a shadow", "On glass", "Like a recorder", "Under it", "Leave it out"][Self.allCases.firstIndex(of: self)!] }
}

enum TileEdge: String, Choice {
    case look, none, fine, accent, live
    var name: String { ["Goes with the look", "None", "Fine line", "Accent", "Green while live"][Self.allCases.firstIndex(of: self)!] }
}

enum BackdropStyle: String, Choice {
    case plain, sky
    var name: String { self == .plain ? "Theme colour" : "The sky outside" }
}

enum DoubleTap: String, Choice {
    case zoom, photo, record, nothing
    var name: String { ["Zoom in", "Take photo", "Record", "Nothing"][Self.allCases.firstIndex(of: self)!] }
}

enum TickFeel: String, Choice {
    case soft, usual, strong
    var name: String { self == .usual ? "Medium" : rawValue.capitalized }
}

enum TickGap: String, Choice {
    case close, usual, far
    var name: String { self == .usual ? "Medium" : rawValue.capitalized }
    /// Points between two of them, at least
    var apart: Double { self == .close ? 7 : self == .usual ? 12 : 26 }
}

/// Kinds that have a colour of their own. People's is kept apart, as it was there first.
enum EventColour: String, Choice {
    case vehicle, animal, visitor, things, rules, other

    var name: String {
        switch self {
        case .vehicle: "Vehicles"
        case .animal: "Animals"
        case .visitor: "Visitors"
        case .things: "Packages and objects"
        case .rules: "Lines and zones"
        case .other: "Any other motion"
        }
    }

    var usual: Paint {
        switch self {
        case .vehicle: Paint(hex: 0x1FC0AB)
        case .animal: Paint(hex: 0x86D35C)
        case .visitor: Paint(hex: 0xFF6E9C)
        case .things: Paint(hex: 0xB78BFF)
        case .rules: Paint(hex: 0xFF7038)
        case .other: Paint(hex: 0xF5BE3D)
        }
    }

    init?(_ kind: Motion.Kind) {
        switch kind {
        case .person: return nil
        case .vehicle: self = .vehicle
        case .animal: self = .animal
        case .visitor: self = .visitor
        case .package, .left, .taken: self = .things
        case .crossing, .zone, .loitering: self = .rules
        case .other: self = .other
        }
    }
}

/// How one camera's picture is shown. Recordings and photos stay as they were.
struct PictureTaste: Codable, Equatable {
    /// From -1 to 1, with 0 as it is
    var brightness = 0.0, contrast = 0.0, colour = 0.0
    var isMirrored = false, isUpsideDown = false
    var isUsual: Bool { self == PictureTaste() }
}

/// All of it together, to go back to or to give to someone.
struct Setup: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var look = "bold", theme = "Black", accent = "", hint = "off", person = "", bar = "drum"
    var taste = Taste()

    private static let mark = "cameras-setup:"

    /// As text that survives being sent
    var code: String {
        var new = self
        new.taste = taste.portable
        return Self.mark + ((try? JSONEncoder().encode(new).base64EncodedString()) ?? "")
    }

    /// Wherever in a message it is
    init?(code: String) {
        guard let start = code.range(of: Self.mark) else { return nil }
        let text = code[start.upperBound...].prefix { $0.isLetter || $0.isNumber || "+/=".contains($0) }
        guard text.count < 60_000, let data = Data(base64Encoded: String(text)), var new = try? JSONDecoder().decode(Setup.self, from: data) else { return nil }
        new.id = UUID()
        new.name = String(new.name.prefix(40))
        self = new
    }

    init(name: String, look: String = "bold", theme: String = "Black", accent: String = "", hint: String = "off", person: String = "", bar: String = "drum",
         _ change: (inout Taste) -> Void = { _ in }) {
        (self.name, self.look, self.theme, self.accent, self.hint, self.person, self.bar) = (name, look, theme, accent, hint, person, bar)
        change(&taste)
    }

    /// Whether they'd look the same. Which one it was doesn't matter.
    func isSame(as other: Setup) -> Bool {
        var a = self, b = other
        (a.id, a.name, a.taste) = (b.id, b.name, a.taste.portable)
        b.taste = b.taste.portable
        return a == b
    }

    /// Ready to wear
    static let ready = [
        Setup(name: "Usual"),
        Setup(name: "Control room", look: "monitor", theme: "Phosphor", bar: "drum") { $0.buttons = .line },
        Setup(name: "TV remote", look: "bold", theme: "Ember", hint: "hint", bar: "dial") { $0.buttons = .metal },
        Setup(name: "Clear glass", look: "glow", theme: "DeepSea", hint: "more", bar: "lens") { ($0.buttons, $0.letters) = (.glass, .rounded) },
        Setup(name: "Night drive", look: "bold", theme: "Black", accent: "FF9F45", bar: "wave") { ($0.buttons, $0.edge) = (.lit, .fine) },
        Setup(name: "Sky", look: "bold", theme: "Moonlight", bar: "sky") { ($0.backdrop, $0.letters, $0.names) = (.sky, .rounded, .tag) },
        Setup(name: "Paper", look: "bold", theme: "Sand", bar: "flat") { ($0.buttons, $0.letters, $0.names, $0.corner) = (.line, .serif, .below, 6) },
        Setup(name: "Bare", look: "simple", theme: "Black", bar: "flat") {
            ($0.buttons, $0.names, $0.headline, $0.hidesAfter) = (.line, .none, .nothing, 10)
            $0.hidden = [.float, .share]
        },
    ]
}
