import SwiftUI

// Where the app is made one's own. Each page shows what it changes.

/// Changes one thing about the taste, and shows it at once.
@MainActor private func own<T>(_ part: WritableKeyPath<Taste, T>) -> Binding<T> {
    Binding { Taste.now[keyPath: part] } set: { new in withAnimation(.settle) { Tastes.shared.now[keyPath: part] = new } }
}

private struct ChoiceRow<T: Choice>: View {
    let title: String
    @Binding var chosen: T
    var isSegmented = false

    var body: some View {
        if isSegmented {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                Picker(title, selection: $chosen) { ForEach(T.allCases, id: \.self) { Text($0.name).tag($0) } }.pickerStyle(.segmented)
            }
            .padding(.vertical, 6)
        } else {
            Picker(title, selection: $chosen) { ForEach(T.allCases, id: \.self) { Text($0.name).tag($0) } }
        }
    }
}

/// So many seconds
private struct SecondsRow: View {
    let title: String
    let all: [Int]
    var none = "Never"
    @Binding var chosen: Int

    var body: some View {
        Picker(title, selection: $chosen) { ForEach(all, id: \.self) { Text($0 == 0 ? none : "\($0) seconds").tag($0) } }
    }
}

/// A number that may be left to the look.
private struct FrameRow: View {
    let title: String
    let range: ClosedRange<Double>
    let usual: Double
    @Binding var chosen: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                if chosen == nil {
                    Text("As the look has it").foregroundStyle(Color.quiet)
                } else {
                    Button("Reset") { withAnimation(.settle) { chosen = nil } }.buttonStyle(.borderless).accessibilityLabel("Reset \(title.lowercased())")
                }
            }
            .font(.subheadline)
            Slider(value: Binding { chosen ?? usual } set: { chosen = $0.rounded() }, in: range).accessibilityLabel(title)
        }
        .padding(.vertical, 4)
    }
}

/// What all these pages look like
private struct Page<Content: View>: View {
    let title: String
    let theme: Theme
    @ViewBuilder let content: Content

    var body: some View {
        List { Group { content }.listRowBackground(theme.surface) }
            .scrollContentBackground(.hidden)
            .background { Backdrop() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .tint(theme.accent)
            .environment(\.theme, theme)
    }
}

// MARK: All of them

struct CustomPage: View {
    let store: Store
    let theme: Theme
    let look: Look
    @State private var asksToReset = false

    var body: some View {
        Page(title: "Make it yours", theme: theme) {
            Section("How it looks") {
                NavigationLink { ButtonsPage(theme: theme) } label: { row("Buttons", "circle.grid.2x1.fill", Taste.now.buttons.name) }
                NavigationLink { WallPage(store: store, theme: theme, look: look) } label: { row("Camera wall", "square.grid.2x2.fill") }
                NavigationLink { AwayPage(store: store, theme: theme) } label: { row("While you were away", "clock.arrow.circlepath", AwayPage.value(store)) }
                NavigationLink { WordsPage(theme: theme) } label: { row("Lettering and clock", "textformat", Taste.now.letters == .look ? nil : Taste.now.letters.name) }
                NavigationLink { ColoursPage(theme: theme) } label: { row("Event colours", "paintpalette.fill") }
            }
            Section("How it works") {
                NavigationLink { WatchingPage(store: store, theme: theme) } label: { row("Watching", "hand.tap.fill") }
                NavigationLink { PlayingPage(theme: theme) } label: { row("Playback", "play.fill") }
                NavigationLink { ShownPage(theme: theme) } label: { row("Which buttons to show", "eye.fill", Taste.now.hidden.isEmpty ? nil : "\(Taste.now.hidden.count) hidden") }
                NavigationLink { BedsidePage(store: store, theme: theme) } label: { row("Bedside", "moon.zzz.fill") }
            }
            Section {
                ForEach(store.models) { model in
                    NavigationLink { PicturePage(model: model, theme: theme) } label: {
                        LabeledContent(model.camera.name, value: Tastes.shared.picture(of: model.id).isUsual ? "" : "Changed")
                    }
                }
            } header: { Text("Each camera’s picture") } footer: {
                Text("Brightness, contrast and colour, or turned over. Only how it’s shown here: recordings and photos stay as the camera made them.")
            }
            Section {
                Button("Put these back to how they were", role: .destructive) { asksToReset = true }
                    .confirmationDialog("Everything under Make it yours goes back to how it came. Your look, theme, cameras and saved setups stay.", isPresented: $asksToReset, titleVisibility: .visible) {
                        Button("Put them back", role: .destructive) { withAnimation(.settle) { Tastes.shared.now = Taste() } }
                    }
            }
        }
    }

    private func row(_ title: String, _ symbol: String, _ value: String? = nil) -> some View {
        LabeledContent { Text(value ?? "") } label: { Label(title, systemImage: symbol) }
    }
}

// MARK: Buttons

private struct ButtonsPage: View {
    let theme: Theme

    var body: some View {
        Page(title: "Buttons", theme: theme) {
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 12)], spacing: 16) {
                    ForEach(ButtonLook.allCases, id: \.self) { sample($0) }
                }
                .padding(.vertical, 10)
                .sensoryFeedback(.selection, trigger: Taste.now.buttons)
            } footer: {
                Text("Match my slider picks what goes with the playback bar: metal with the metal drum, glass with the lens. Recording is red and Go live is green in all of them.")
            }
            Section {
                Toggle("Click with each press", isOn: own(\.clicks)).tint(theme.switchTint)
            } footer: { Text("A light tap from the phone whenever you press a button.") }
        }
    }

    private func sample(_ look: ButtonLook) -> some View {
        let isChosen = Taste.now.buttons == look
        return Button { withAnimation(.springy) { Tastes.shared.now.buttons = look } } label: {
            VStack(spacing: 8) {
                HStack(spacing: 7) {
                    RoundFace(symbol: "gobackward.10", size: 34)
                    RoundFace(symbol: "pause.fill", size: 48, part: .main)
                    RoundFace(symbol: "goforward.10", size: 34)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 84)
                .background(theme.background, in: .rect(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(isChosen ? theme.accent : .white.opacity(0.14), lineWidth: isChosen ? 2.5 : 1)
                }
                Text(look.name).font(.footnote).fontWeight(isChosen ? .semibold : .regular).foregroundStyle(isChosen ? .white : .quiet)
            }
        }
        .buttonStyle(Press(depth: 0.95))
        .environment(\.material, look)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(look.name)
        .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("buttons-\(look.rawValue)")
    }
}

/// Leaves out buttons nobody uses.
private struct ShownPage: View {
    let theme: Theme

    var body: some View {
        Page(title: "Which buttons to show", theme: theme) {
            Section {
                ForEach(Control.allCases, id: \.self) { control in
                    Toggle(isOn: Binding { Taste.now.shows(control) } set: { on in
                        withAnimation(.settle) { if on { Tastes.shared.now.hidden.remove(control) } else { Tastes.shared.now.hidden.insert(control) } }
                    }) { Label(control.name, systemImage: control.symbol) }
                }
                .tint(theme.switchTint)
            } footer: { Text("Play, Go live, the day and the list of events are always there.") }
        }
    }
}

// MARK: The wall

private struct WallPage: View {
    let store: Store
    let theme: Theme
    let look: Look

    private var taste: Taste { Taste.now }

    var body: some View {
        Page(title: "Camera wall", theme: theme) {
            Section { preview.listRowInsets(EdgeInsets(top: 14, leading: 0, bottom: 14, trailing: 0)) }
            Section("Frames") {
                FrameRow(title: "Rounded corners", range: Taste.corners, usual: look.ownCorner, chosen: own(\.corner))
                FrameRow(title: "Space between", range: Taste.gaps, usual: look.ownGap, chosen: own(\.gap))
                FrameRow(title: "Space at the sides", range: Taste.gaps, usual: look.ownMargin, chosen: own(\.margin))
                ChoiceRow(title: "Edge", chosen: own(\.edge))
                ChoiceRow(title: "Shape", chosen: own(\.shape))
            }
            Section {
                Picker("Across", selection: own(\.columns)) {
                    Text("As many as fit").tag(0)
                    ForEach(1..<5, id: \.self) { Text("\($0)").tag($0) }
                }
                ChoiceRow(title: "First camera larger", chosen: own(\.lead))
            } header: { Text("Arrangement") } footer: { Text("With a number chosen here, the button for smaller pictures goes from the main screen.") }
            Section("On the pictures") {
                ChoiceRow(title: "Names", chosen: own(\.names))
                if store.frigate != nil { Toggle("When someone last came", isOn: own(\.showsSeen)).tint(theme.switchTint) }
            }
            Section("Behind them") { ChoiceRow(title: "Background", chosen: own(\.backdrop)) }
            Section {
                ChoiceRow(title: "Large words at the top", chosen: own(\.headline))
                if taste.headline == .own { TextField("Your words", text: own(\.ownHeadline)).submitLabel(.done).accessibilityIdentifier("own-headline") }
                NavigationLink { AwayPage(store: store, theme: theme) } label: { LabeledContent("While you were away", value: AwayPage.value(store)) }
            } header: { Text("At the top") }
            Section {
                Toggle("Keep the screen on", isOn: own(\.staysAwake)).tint(theme.switchTint)
                Toggle("Hide it among your other apps", isOn: own(\.hidesInSwitcher)).tint(theme.switchTint)
            } footer: { Text("Keeping the screen on is for a phone that’s charging. Hiding covers the cameras when you switch between apps.") }
        }
    }

    /// The first few cameras, as they'll be
    private var preview: some View {
        let models = Array(store.models.prefix(3)), hasLead = taste.lead == .on || taste.lead == .look && !look.isWhole
        return Wall(columns: taste.columns == 0 ? 2 : taste.columns, gap: look.gap, hasLead: hasLead) {
            ForEach(Array(models.enumerated()), id: \.element.id) { i, model in
                Tile(model: model, isAlone: hasLead && taste.columns != 1 && i == 0, frigate: nil)
            }
        }
        .padding(.horizontal, look.margin)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: While you were away

/// Whether the main screen says what was missed, and on which cameras.
struct AwayPage: View {
    let store: Store
    let theme: Theme

    static func value(_ store: Store) -> String {
        guard Taste.now.showsAway else { return "Off" }
        let count = store.models.filter { Taste.now.awayCameras.contains($0.id) }.count
        return count == 0 ? "On" : count == 1 ? "1 camera" : "\(count) cameras"
    }

    var body: some View {
        let chosen = Taste.now.awayCameras, sites = Roundup.able(store)
        Page(title: "While you were away", theme: theme) {
            Section {
                Toggle("Show it on the main screen", isOn: own(\.showsAway)).tint(theme.switchTint)
            } footer: { Text("After half an hour or more, the main screen says how much happened on your cameras meanwhile.") }
            if Taste.now.showsAway {
                Section {
                    row("Every camera", isOn: chosen.isEmpty) { [] }
                } header: { Text("Cameras that count") } footer: {
                    Text("Or tap the ones you want below. EZVIZ cameras can’t say what moved, so they never count.")
                }
                ForEach(sites) { site in
                    let all = Set(site.models.map(\.id))
                    Section(site.name) {
                        if sites.count > 1, all.count > 1 {
                            row("All at \(site.name)", isOn: all.isSubset(of: chosen)) { all.isSubset(of: chosen) ? chosen.subtracting(all) : chosen.union(all) }
                        }
                        ForEach(site.models) { model in
                            row(model.camera.name, isOn: chosen.contains(model.id)) { chosen.symmetricDifference([model.id]) }
                        }
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: chosen)
    }

    private func row(_ name: String, isOn: Bool, _ next: @escaping () -> Set<Int>) -> some View {
        Button { withAnimation(.settle) { Tastes.shared.now.awayCameras = next() } } label: {
            HStack {
                Text(name).foregroundStyle(.white)
                Spacer(minLength: 8)
                if isOn { Image(systemName: "checkmark").fontWeight(.bold).foregroundStyle(theme.accent) }
            }
            .contentShape(.rect)
        }
        .accessibilityLabel(name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("counts-\(name)")
    }
}

/// The same by itself, from the card.
struct AwaySheet: View {
    let store: Store
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AwayPage(store: store, theme: theme)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .tint(theme.accent)
        .preferredColorScheme(.dark)
    }
}

// MARK: Words

private struct WordsPage: View {
    let theme: Theme
    @Environment(\.look) private var look

    var body: some View {
        Page(title: "Lettering and clock", theme: theme) {
            Section {
                ForEach(Lettering.allCases, id: \.self) { letters in
                    let isChosen = Taste.now.letters == letters, shown = letters.beside(look)
                    Button { withAnimation(.settle) { Tastes.shared.now.letters = letters } } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Front door 14:05").font(.title3.weight(.bold))
                                Text(letters.name).font(.footnote).foregroundStyle(Color.quiet)
                            }
                            Spacer()
                            if isChosen { Image(systemName: "checkmark").fontWeight(.bold).foregroundStyle(theme.accent) }
                        }
                        .fontDesign(shown.design)
                        .fontWidth(shown.width)
                        .foregroundStyle(.white)
                        .contentShape(.rect)
                    }
                    .accessibilityLabel(letters.name)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Large words").font(.subheadline)
                    Slider(value: own(\.headings), in: Taste.headingSizes, step: 0.05) { Text("Large words") } minimumValueLabel: { Text("A").font(.footnote) } maximumValueLabel: { Text("A").font(.title2) }
                }
                .padding(.vertical, 4)
            } footer: { Text("Everything else follows the text size in the iPhone’s own settings.") }
            Section("Clock") { ChoiceRow(title: "Clock", chosen: own(\.clock), isSegmented: true) }
        }
    }
}

// MARK: Colours

private struct ColoursPage: View {
    let theme: Theme

    var body: some View {
        Page(title: "Event colours", theme: theme) {
            Section {
                ForEach(EventColour.allCases, id: \.self) { kind in
                    let chosen = Taste.now.colours[kind.rawValue].flatMap(Paint.init(text:))
                    ColorPicker(selection: Binding { Color(hex: (chosen?.bright ?? kind.usual).hex) } set: { Tastes.shared.now.colours[kind.rawValue] = Paint($0).text }, supportsOpacity: false) {
                        Text(kind.name)
                    }
                }
                if !Taste.now.colours.isEmpty { Button("Use the usual colours") { withAnimation(.settle) { Tastes.shared.now.colours = [:] } } }
            } footer: {
                Text("On the playback bar, on labels and in the lists of events. The colour for people is in the main settings. Dark colours are made light enough to read.")
            }
        }
    }
}

// MARK: Watching and playing

private struct WatchingPage: View {
    let store: Store
    let theme: Theme

    var body: some View {
        Page(title: "Watching", theme: theme) {
            Section {
                Picker("Open on", selection: own(\.opens)) {
                    Text("All cameras").tag(Int?.none)
                    ForEach(store.models) { Text($0.camera.name).tag(Int?.some($0.id)) }
                }
                SecondsRow(title: "Controls hide after", all: Taste.rests, chosen: own(\.hidesAfter))
                Toggle("Other cameras along the bottom", isOn: own(\.showsStrip)).tint(theme.switchTint)
            } footer: { Text("Tap the picture to bring the controls back.") }
            Section("On the picture") {
                ChoiceRow(title: "Double tap", chosen: own(\.doubleTap))
                if Taste.now.doubleTap == .zoom {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Zooms in \(Taste.now.enlarges.formatted(.number.precision(.fractionLength(0...1)))) times").font(.subheadline)
                        Slider(value: own(\.enlarges), in: Taste.enlargements, step: 0.5).accessibilityLabel("How much it zooms in")
                    }
                    .padding(.vertical, 4)
                }
                Toggle("Swipe down to close", isOn: own(\.closesOnSwipe)).tint(theme.switchTint)
            }
            Section { SecondsRow(title: "Each camera for", all: Taste.tours, chosen: own(\.tour)) } header: { Text("One after another") } footer: {
                Text("Start it from the menu on the main screen.")
            }
        }
    }
}

private struct PlayingPage: View {
    let theme: Theme

    var body: some View {
        Page(title: "Playback", theme: theme) {
            Section("How far the buttons go") {
                SecondsRow(title: "Back", all: Taste.skips, chosen: own(\.back))
                SecondsRow(title: "Forward", all: Taste.skips, chosen: own(\.forward))
                SecondsRow(title: "Replay while live", all: Taste.skips, chosen: own(\.replay))
            }
            Section { SecondsRow(title: "Start events early by", all: Taste.leadIns, none: "Nothing", chosen: own(\.leadIn)) } footer: {
                Text("To see how it began.")
            }
            Section {
                ChoiceRow(title: "How firm the ticks are", chosen: own(\.tickFeel), isSegmented: true)
                ChoiceRow(title: "How far apart they are", chosen: own(\.tickGap), isSegmented: true)
            } header: { Text("Feel of the bar") } footer: { Text("Turn the ticks on or off, and choose the bar itself, under Playback bar in the main settings.") }
        }
    }
}

private struct BedsidePage: View {
    let store: Store
    let theme: Theme

    var body: some View {
        Page(title: "Bedside", theme: theme) {
            Section {
                Toggle("Show a camera", isOn: own(\.bedside.showsPicture)).tint(theme.switchTint)
                if Taste.now.bedside.showsPicture {
                    Picker("Camera", selection: own(\.bedside.camera)) {
                        Text("The first one").tag(Int?.none)
                        ForEach(store.models.filter { !$0.sleeps }) { Text($0.camera.name).tag(Int?.some($0.id)) }
                    }
                }
                Toggle("Red light", isOn: own(\.bedside.isRed)).tint(theme.switchTint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Brightness").font(.subheadline)
                    Slider(value: own(\.bedside.light), in: 0.1...1).accessibilityLabel("Brightness")
                }
                .padding(.vertical, 4)
            } footer: {
                Text("A large clock with one camera under it, for the night. Open it from the menu on the main screen. The screen stays on, so keep the phone charging.")
            }
        }
    }
}

// MARK: One camera's picture

private struct PicturePage: View {
    let model: CameraModel
    let theme: Theme

    private var taste: PictureTaste { Tastes.shared.picture(of: model.id) }

    private func own<T>(_ part: WritableKeyPath<PictureTaste, T>) -> Binding<T> {
        Binding { taste[keyPath: part] } set: { new in
            var changed = taste
            changed[keyPath: part] = new
            Tastes.shared.set(changed, of: model.id)
        }
    }

    var body: some View {
        Page(title: model.camera.name, theme: theme) {
            Section {
                theme.surface
                    .aspectRatio(model.aspect, contentMode: .fit)
                    .overlay {
                        ZStack {
                            if let still = model.still { Image(uiImage: still).resizable() }
                            LiveVideo(stream: model.stream).opacity(model.isLive ? 1 : 0)
                        }
                        .tuned(model.id)
                    }
                    .clipShape(.rect(cornerRadius: 16, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            }
            Section {
                slider("Brightness", own(\.brightness))
                slider("Contrast", own(\.contrast))
                slider("Colour", own(\.colour))
            }
            Section {
                Toggle("Mirror it", isOn: own(\.isMirrored))
                Toggle("Upside down", isOn: own(\.isUpsideDown))
            }
            .tint(theme.switchTint)
            if !taste.isUsual { Section { Button("Show it as it comes") { Tastes.shared.set(PictureTaste(), of: model.id) } } }
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            // It rests in the middle, where the picture is as it comes.
            Slider(value: Binding { value.wrappedValue } set: { value.wrappedValue = abs($0) < 0.04 ? 0 : $0 }, in: -1...1).accessibilityLabel(title)
        }
        .padding(.vertical, 4)
    }
}

// MARK: Setups

/// The whole look at once: ready-made, one's own, or someone else's.
struct SetupsPage: View {
    let theme: Theme
    @State private var isNaming = false
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        let tastes = Tastes.shared, now = tastes.setup(named: "")
        Page(title: "Setups", theme: theme) {
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 12)], spacing: 16) {
                    ForEach(Setup.ready) { card($0, isWorn: $0.isSame(as: now)) }
                }
                .padding(.vertical, 10)
                if tastes.before != nil { Button("Go back to how it was") { withAnimation(.settle) { tastes.goBack() } } }
            } header: { Text("Ready to wear") } footer: { Text("Each changes the look, colours, slider, buttons and lettering together. Save yours first if you want to keep it.") }
            Section {
                ForEach(tastes.setups) { setup in
                    HStack {
                        Button { withAnimation(.settle) { tastes.wear(setup) } } label: {
                            HStack {
                                Text(setup.name).foregroundStyle(.white)
                                Spacer()
                                if setup.isSame(as: now) { Image(systemName: "checkmark").fontWeight(.bold).foregroundStyle(theme.accent) }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        ShareLink(item: setup.code, preview: SharePreview(setup.name)) { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Send \(setup.name)")
                    }
                }
                .onDelete { tastes.setups.remove(atOffsets: $0) }
                Button("Save how it is now") { (name, isNaming) = ("", true) }
                PasteButton(payloadType: String.self) { texts in
                    let found = texts.lazy.compactMap(Setup.init(code:)).first
                    Task { @MainActor in
                        if let found { withAnimation(.settle) { Tastes.shared.setups.append(found) } }
                        problem = found == nil ? "There’s no setup in what you copied." : nil
                    }
                }
                if let problem { Text(problem).foregroundStyle(.orange) }
            } header: { Text("Your setups") } footer: {
                Text("Send one to someone with this app, or copy one they sent and tap Paste. It has no cameras, addresses or passwords in it.")
            }
        }
        .alert("Name this setup", isPresented: $isNaming) {
            TextField("Name", text: $name)
            Button("Save") {
                let name = name.trimmingCharacters(in: .whitespaces)
                withAnimation(.settle) { tastes.setups.append(tastes.setup(named: name.isEmpty ? "My setup" : String(name.prefix(40)))) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// A tiny picture of the app wearing it
    private func card(_ setup: Setup, isWorn: Bool) -> some View {
        let worn = Theme.named(setup.theme).wearing(setup.accent, Hint(rawValue: setup.hint) ?? .off), look = Look(rawValue: setup.look) ?? .bold
        let corner = setup.taste.corner ?? look.ownCorner, letters = setup.taste.letters.beside(look)
        return Button { withAnimation(.settle) { Tastes.shared.wear(setup) } } label: {
            VStack(spacing: 8) {
                VStack(spacing: 7) {
                    HStack(spacing: max(1, look.ownGap / 4)) {
                        ForEach(0..<2, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: corner / 4).fill(look == .glow ? worn.accent.opacity(0.4) : .white.opacity(0.18)).frame(height: 28)
                        }
                    }
                    .padding(.horizontal, look.ownMargin / 2)
                    Text("14:05").font(.caption.weight(.bold)).fontDesign(letters.design).fontWidth(letters.width).foregroundStyle(worn.accent)
                    HStack(spacing: 4) {
                        RoundFace(symbol: "backward.end.fill", size: 22).frame(width: 26, height: 24)
                        RoundFace(symbol: "play.fill", size: 30, part: .main).frame(width: 34, height: 30)
                        RoundFace(symbol: "forward.end.fill", size: 22).frame(width: 26, height: 24)
                    }
                }
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background { if setup.taste.backdrop == .sky { LinearGradient(colors: [Color(hex: 0x1B2F55), Color(hex: 0x7A4A48)], startPoint: .top, endPoint: .bottom) } else { worn.background } }
                .clipShape(.rect(cornerRadius: 16, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(isWorn ? theme.accent : .white.opacity(0.16), lineWidth: isWorn ? 2.5 : 1) }
                .environment(\.theme, worn)
                .environment(\.material, setup.taste.buttons.beside(BarStyle(rawValue: setup.bar) ?? .drum))
                Text(setup.name).font(.footnote).fontWeight(isWorn ? .semibold : .regular).foregroundStyle(isWorn ? .white : .quiet)
            }
        }
        .buttonStyle(Press(depth: 0.95))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(setup.name)
        .accessibilityAddTraits(isWorn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("setup-\(setup.name)")
    }
}
