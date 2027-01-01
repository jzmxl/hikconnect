import SwiftUI

/// What can be left off the main screen.
enum MainScreen {
    static let latestKey = "showsLatest", filterKey = "showsFilter"
}

struct SettingsView: View {
    let store: Store
    let lock: Lock
    @Environment(\.dismiss) private var dismiss
    @State private var removing: Site?
    @AppStorage("theme") private var themeID = ""
    @AppStorage(Accent.key) private var accent = ""
    @AppStorage(Hint.key) private var hint = Hint.off
    @AppStorage(Theme.personKey) private var person = ""
    @AppStorage(MainScreen.latestKey) private var showsLatest = true
    @AppStorage(MainScreen.filterKey) private var showsFilter = true
    @AppStorage(Look.key) private var look = Look.bold
    @AppStorage("matchesIcon") private var matchesIcon = false

    private var theme: Theme { .named(themeID).wearing(accent, hint, person: person) }
    /// The camera that Frigate watches too.
    private var watched: String? { store.models.first { $0.id == store.frigate?.saved.model }?.camera.name }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { SetupsPage(theme: theme) } label: { Label("Ready-made setups", systemImage: "wand.and.stars") }
                    NavigationLink { CustomPage(store: store, theme: theme, look: look) } label: { Label("Make it yours", systemImage: "slider.horizontal.3") }
                }
                .listRowBackground(theme.surface)
                Section("Look") { LookPicker(chosen: $look, theme: theme) }
                    .listRowBackground(theme.surface)
                Section("Theme") {
                    ThemePicker(chosen: $themeID)
                    OwnThemeRow(chosen: $themeID)
                    Toggle("Match the app icon", isOn: $matchesIcon).tint(theme.switchTint)
                }
                .listRowBackground(theme.surface)
                Section {
                    Swatches(chosen: $accent, own: Theme.named(themeID).accent, ownName: "Theme’s own", kind: "accent")
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Hint of colour")
                        Picker("Hint of colour", selection: $hint.animation(.settle)) {
                            ForEach(Hint.allCases, id: \.self) { Text($0.name).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 6)
                } header: {
                    Text("Colour")
                } footer: {
                    Text("The accent is for buttons and whatever’s chosen. A hint of colour puts a little of it in the glass and the background too.")
                }
                .listRowBackground(theme.surface)
                Section {
                    Swatches(chosen: $person, own: Color(hex: Theme.blue.hex), ownName: "Usual blue", kind: "person colour")
                } header: {
                    Text("People")
                } footer: {
                    Text("Their colour on the playback bar, on the Person label and in the list of events.")
                }
                .listRowBackground(theme.surface)
                PlaybackBarSection().tint(theme.switchTint).listRowBackground(theme.surface)
                if store.frigate != nil || store.sites.count > 1 {
                    Section("Main screen") {
                        if store.frigate != nil { Toggle("Latest event at the top", isOn: $showsLatest.animation(.settle)) }
                        if store.sites.count > 1 { Toggle("House filter at the bottom", isOn: $showsFilter.animation(.settle)) }
                    }
                    .tint(theme.switchTint)
                    .listRowBackground(theme.surface)
                }
                Section {
                    Toggle("Ask for Face ID", isOn: Binding { lock.isOn } set: { on in Task { await lock.turn(on: on) } })
                        .tint(theme.switchTint)
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("Asks for Face ID, Touch ID or your passcode each time you open the app. Widgets then show no pictures.")
                }
                .listRowBackground(theme.surface)
                ForEach(store.sites) { site in recorder(site) }
                Section {
                    NavigationLink { FrigateSetup(store: store).environment(\.theme, theme) } label: {
                        LabeledContent("Frigate", value: watched ?? "Off")
                    }
                } footer: {
                    Text("Shows who and what Frigate saw on one of your cameras.")
                }
                .listRowBackground(theme.surface)
                Section {
                    NavigationLink { TailscaleSetup(store: store).environment(\.theme, theme) } label: {
                        LabeledContent("Tailscale", value: Tailnet.shared.isOn ? "On" : "Off")
                    }
                } footer: {
                    Text("Reaches your cameras from anywhere, without a VPN to turn on.")
                }
                .listRowBackground(theme.surface)
                Section {
                    NavigationLink("Add a recorder") { setup(nil, title: "Add a recorder") }
                } footer: {
                    Text("Another Hikvision NVR, a Reolink one anywhere, or the cameras on an EZVIZ account.")
                    if Shared.group == nil {
                        Text("Widgets can only open the app. Whatever installed it left out the storage they need for pictures.").padding(.top, 12)
                    }
                }
                .listRowBackground(theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background { Backdrop() }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Remove \(isEzviz(removing) ? "EZVIZ’s" : "the NVR’s") details, login and saved pictures from this phone?",
                                isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } },
                                titleVisibility: .visible, presenting: removing) { site in
                Button(isEzviz(site) ? "Remove EZVIZ" : "Remove NVR", role: .destructive) {
                    if store.sites.count == 1 { dismiss() }
                    store.forget(site)
                }
            }
        }
        .tint(theme.accent)
        .environment(\.theme, theme)
        .environment(\.look, look)
        .lettered(look)
        .preferredColorScheme(.dark)
        .onChange(of: themeID) { setIcon() }
        .onChange(of: matchesIcon) { setIcon() }
    }

    /// One recorder's cameras and login.
    private func recorder(_ site: Site) -> some View {
        let isAccount = isEzviz(site)
        return Section {
            if store.sites.count > 1 {
                LabeledContent("Name") {
                    TextField("Name", text: Binding { site.name } set: { store.rename(site, to: $0) }).multilineTextAlignment(.trailing)
                }
            }
            ForEach(site.models) { model in
                TextField("Name", text: Binding { model.camera.name } set: { store.rename(model, to: $0) })
            }
            .onMove { store.move(in: site, from: $0, to: $1) }
            .onDelete { store.remove(in: site, at: $0) }
            NavigationLink("Change login or find cameras again") { setup(site, title: isAccount ? "EZVIZ login" : "NVR login") }
            if isAccount {
                NavigationLink("Verification codes") { EzvizCodes(site: site).environment(\.theme, theme) }
            }
            if let details = site.connectionDetails { CopyDetails { details } }
            Button(isAccount ? "Remove EZVIZ from this phone" : "Remove NVR from this phone", role: .destructive) { removing = site }
        } header: {
            Text(store.sites.count > 1 ? site.name : "Cameras")
        } footer: {
            Text("Tap a name to change it. Use Edit to hide cameras. To move one, hold it on the main screen.")
        }
        .listRowBackground(theme.surface)
    }

    private func isEzviz(_ site: Site?) -> Bool { if case .ezviz? = site?.login { true } else { false } }

    private func setup(_ site: Site?, title: String) -> some View {
        SetupView(store: store, site: site) { dismiss() }
            .navigationTitle(title)
            .environment(\.theme, theme)
    }

    private func setIcon() {
        let icon = matchesIcon ? theme.icon : nil
        let app = UIApplication.shared
        guard app.supportsAlternateIcons, app.alternateIconName != icon else { return }
        app.setAlternateIconName(icon) { error in
            if let error { log.error("icon: \(error)") }
        }
    }
}

/// What tapping and sliding on the playback bar do.
private struct PlaybackBarSection: View {
    @AppStorage(FootageTimeline.twiceKey) private var twice = true
    @AppStorage(FootageTimeline.thriceKey) private var thrice = true
    @AppStorage(FootageTimeline.slidesKey) private var slides = true
    @AppStorage(FootageTimeline.ticksKey) private var ticks = true
    @AppStorage(BarStyle.key) private var style = BarStyle.drum
    @Environment(\.theme) private var theme

    var body: some View {
        Section {
            NavigationLink { BarStylePicker().environment(\.theme, theme) } label: { LabeledContent("Slider style", value: style.name) }
            Toggle("Feel the time go by", isOn: $ticks)
        } header: {
            Text("Playback bar")
        } footer: {
            Text("A small tick every 10 seconds when you’re zoomed in, and further apart when you’re not. Whole minutes or hours are firmer, and so is the start of an event.")
        }
        Section {
            Toggle("Double tap to zoom in", isOn: $twice)
            Toggle("Triple tap to zoom out", isOn: $thrice)
            Toggle("Double tap and slide", isOn: $slides)
        } footer: {
            Text("To slide, keep your finger down on the second tap. Down zooms in and up zooms out. Double tap is quickest with triple tap off, as it needn’t wait for a third. Pinching always works.")
        }
    }
}

/// What it is if nothing's chosen, the accents, and any colour at all.
struct Swatches: View {
    @Binding var chosen: String
    let own: Color
    let ownName: String
    /// What the colour is for.
    let kind: String

    /// Whatever was chosen that isn't one of these.
    private var custom: Paint? { Accent.all.contains { $0.id == chosen } ? nil : Paint(text: chosen) }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 10) {
            swatch(ownName, own, "", symbol: "circle.lefthalf.filled")
            ForEach(Accent.all) { swatch($0.name, Color(hex: $0.paint.hex), $0.id) }
        }
        .padding(.vertical, 8)
        .sensoryFeedback(.selection, trigger: chosen)
        ColorPicker(selection: Binding { Color(hex: (custom ?? Paint(hex: 0x64D2FF)).hex) } set: { chosen = Paint($0).text }, supportsOpacity: false) {
            HStack {
                Text("Another colour")
                if custom != nil { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.tint) }
            }
        }
    }

    private func swatch(_ name: String, _ colour: Color, _ id: String, symbol: String? = nil) -> some View {
        let isChosen = chosen == id
        return Button { withAnimation(.settle) { chosen = id } } label: {
            Circle().fill(colour)
                .frame(width: 32, height: 32)
                .overlay {
                    if isChosen || symbol != nil {
                        Image(systemName: isChosen ? "checkmark" : symbol ?? "").font(.footnote.weight(.heavy)).foregroundStyle(.black)
                    }
                }
                .padding(4)
                .overlay { Circle().strokeBorder(colour, lineWidth: 2).opacity(isChosen ? 1 : 0) }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(Press())
        .accessibilityLabel("\(name) \(kind)")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

extension Paint {
    init(_ colour: Color) {
        var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        UIColor(colour).getRed(&red, green: &green, blue: &blue, alpha: nil)
        self.init(red: red, green: green, blue: blue)
    }
}

/// Any colour, made dark enough to be behind everything.
private struct OwnThemeRow: View {
    @Binding var chosen: String

    var body: some View {
        let theme = Theme.named(chosen)
        ColorPicker(selection: Binding { theme.isOwn ? theme.background : Color(hex: 0x1D2B3A) } set: { chosen = Theme.id(own: Paint($0)) }, supportsOpacity: false) {
            HStack {
                Text("Your own background")
                if theme.isOwn { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.tint) }
            }
        }
    }
}

/// Each theme as a tiny picture of the app wearing it.
private struct ThemePicker: View {
    @Binding var chosen: String

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 14) {
            ForEach(Theme.all) { theme in
                let isChosen = theme == .named(chosen)
                Button { withAnimation(.springy) { chosen = theme.id } } label: {
                    VStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(theme.background)
                            .overlay { Lens(theme: theme, size: 38) }
                            .frame(height: 72)
                            .overlay {
                                RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(isChosen ? theme.accent : .white.opacity(0.14), lineWidth: isChosen ? 2.5 : 1)
                            }
                        Text(theme.name).font(.footnote).fontWeight(isChosen ? .semibold : .regular)
                            .foregroundStyle(isChosen ? .white : .quiet)
                    }
                }
                .buttonStyle(Press(depth: 0.94))
                .accessibilityLabel(theme.name)
                .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .sensoryFeedback(.selection, trigger: chosen)
    }
}
