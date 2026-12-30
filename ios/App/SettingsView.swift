import SwiftUI

struct SettingsView: View {
    let store: Store
    let lock: Lock
    @Environment(\.dismiss) private var dismiss
    @State private var removing: Site?
    @AppStorage("theme") private var themeID = ""
    @AppStorage(Look.key) private var look = Look.bold
    @AppStorage("matchesIcon") private var matchesIcon = false

    private var theme: Theme { .named(themeID) }
    /// The camera that Frigate watches too.
    private var watched: String? { store.models.first { $0.id == store.frigate?.saved.model }?.camera.name }

    var body: some View {
        NavigationStack {
            List {
                Section("Look") { LookPicker(chosen: $look, theme: theme) }
                    .listRowBackground(theme.surface)
                Section("Theme") {
                    ThemePicker(chosen: $themeID)
                    Toggle("Match the app icon", isOn: $matchesIcon).tint(theme.switchTint)
                }
                .listRowBackground(theme.surface)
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
            .background(theme.background)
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
