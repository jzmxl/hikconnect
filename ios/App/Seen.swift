import SwiftUI

extension Sighting {
    /// Where it was, and for how long.
    var detail: String {
        let time: String
        if let end {
            let seconds = Int(max(1, end.timeIntervalSince(start)).rounded())
            time = seconds < 90 ? "\(seconds) seconds" : "\(Int((Double(seconds) / 60).rounded())) minutes"
        } else {
            time = "Still there"
        }
        return (places + [time]).joined(separator: ", ")
    }
}

/// Frigate's picture of who or what it saw.
struct SeenPicture: View {
    let seen: Sighting
    let frigate: Frigate
    var corner = 12.0
    @State private var picture: UIImage?
    /// Its colour and symbol are only for when there's no picture, not for the
    /// moment before it's there, when they'd be a flash.
    @State private var hasNone = false
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            theme.surface
            if let picture {
                Image(uiImage: picture).resizable().scaledToFill()
            } else if hasNone {
                seen.kind.hue
                Image(systemName: seen.kind.symbol).fontWeight(.semibold).foregroundStyle(.black)
            }
        }
        // The picture is cut to the shape it's given, not the other way round.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .clipShape(.rect(cornerRadius: corner, style: .continuous))
        .accessibilityHidden(true)
        .task(id: seen) {
            if let found = await frigate.picture(of: seen) { picture = found } else if !Task.isCancelled { hasNone = true }
        }
    }
}

/// When someone last came, on the camera's picture. It takes the theme's colour
/// while they're there.
struct SeenBadge: View {
    let seen: Sighting
    @Environment(\.theme) private var theme

    var body: some View {
        let isThere = seen.end == nil
        let time = seen.start.formatted(date: .omitted, time: .shortened)
        HStack(spacing: 5) {
            Image(systemName: seen.kind.symbol).imageScale(.small)
            Text(isThere ? seen.name : time).monospacedDigit().lineLimit(1)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(isThere ? .black : .white)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(isThere ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.black.opacity(0.55)), in: .capsule)
        .accessibilityElement()
        .accessibilityLabel(isThere ? "\(seen.name) there now" : "\(seen.name) at \(time)")
    }
}

/// Everyone who came lately, latest first, to play from. Drawn again only when
/// there's someone new, not with each picture.
struct SeenStrip: View, Equatable {
    let playback: Playback
    let frigate: Frigate
    /// Which one is being played back.
    let playing: String?
    let onPick: (Date) -> Void
    @Environment(\.theme) private var theme

    nonisolated static func == (a: SeenStrip, b: SeenStrip) -> Bool {
        a.playback === b.playback && a.frigate === b.frigate && a.playing == b.playing
    }

    var body: some View {
        let all = Array(playback.motion.filter { $0.seen != nil }.suffix(80).reversed())
        if !all.isEmpty {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(all, id: \.seen?.id) { motion in
                        if let seen = motion.seen { item(motion, seen) }
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .frame(height: 84)
            .padding(.bottom, 10)
        }
    }

    private func item(_ motion: Motion, _ seen: Sighting) -> some View {
        let isPlaying = seen.id == playing
        let time = TimeText.brief(motion.span.start, now: playback.now)
        return Button { onPick(motion.span.start - 3) } label: {
            VStack(spacing: 5) {
                SeenPicture(seen: seen, frigate: frigate, corner: 18)
                    .frame(width: 60, height: 60)
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(isPlaying ? theme.accent : .white.opacity(0.14), lineWidth: isPlaying ? 3 : 1)
                    }
                Text(time).font(.caption2.weight(.medium)).monospacedDigit().lineLimit(1).fixedSize()
                    .foregroundStyle(isPlaying ? theme.accent : .quiet)
            }
        }
        .buttonStyle(Press(depth: 0.9))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(seen.name) at \(time)")
        .accessibilityAddTraits(isPlaying ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("seen")
    }
}

/// Where Frigate is, and which camera it watches.
struct FrigateSetup: View {
    let store: Store
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var needsLogin = false
    @State private var problem: String?
    @State private var isConnecting = false
    /// Frigate's names for its cameras, once it has answered.
    @State private var found: [String] = []
    @State private var camera: String?
    @State private var model: Int?
    @State private var connected: FrigateAddress?
    @State private var isFilledIn = false
    @FocusState private var isTyping: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        Form {
            Section {
                TextField("Address, like 192.168.1.60:5000", text: $address)
                    .keyboardType(.URL)
                    .focused($isTyping)
                    .accessibilityIdentifier("frigate-address")
                if needsLogin {
                    TextField("Username", text: $user).textContentType(.username).focused($isTyping).accessibilityIdentifier("frigate-user")
                    SecureField("Password", text: $password).textContentType(.password).focused($isTyping).accessibilityIdentifier("frigate-password")
                }
                Button { connect() } label: {
                    HStack {
                        Text(isConnecting ? "Connecting" : "Connect").fontWeight(.semibold)
                        if isConnecting { Spacer(); ProgressView() }
                    }
                }
                .disabled(isConnecting || address.isEmpty)
            } footer: {
                Text(problem ?? "The address you open Frigate with in a browser at home. It stays on this phone.")
                    .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(red: 1, green: 0.54, blue: 0.5)))
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .listRowBackground(theme.surface)

            if !found.isEmpty {
                Section {
                    Picker("Your camera", selection: $model) {
                        if model == nil { Text("Choose").tag(Int?.none) }
                        ForEach(store.models) { camera in Text(name(of: camera)).tag(Int?.some(camera.id)) }
                    }
                    .accessibilityIdentifier("frigate-model")
                    Picker("In Frigate", selection: $camera) {
                        if camera == nil { Text("Choose").tag(String?.none) }
                        ForEach(found, id: \.self) { Text(FrigateReply.plain($0)).tag(String?.some($0)) }
                    }
                    .accessibilityIdentifier("frigate-camera")
                } footer: {
                    Text(model == nil || camera == nil
                         ? "Choose the same camera in both."
                         : "This camera now shows Frigate’s events instead of plain motion. The others stay as they are.")
                }
                .listRowBackground(theme.surface)
            }

            if store.frigate != nil {
                Button("Stop using Frigate", role: .destructive) {
                    store.watch(nil)
                    (found, camera, model, connected, problem) = ([], nil, nil, nil, nil)
                }
                .listRowBackground(theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .background { Backdrop() }
        .navigationTitle("Frigate")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model) { suggest() }
        .onChange(of: camera) { keep() }
        .onAppear(perform: fillIn)
    }

    private func name(of model: CameraModel) -> String {
        guard store.sites.count > 1, let site = store.site(of: model) else { return model.camera.name }
        return "\(model.camera.name), \(site.name)"
    }

    private func fillIn() {
        guard !isFilledIn else { return }
        isFilledIn = true
        guard let saved = store.frigate?.saved else { return }
        address = saved.address.text.replacingOccurrences(of: "http://", with: "")
        user = saved.user
        password = Keychain.password(for: Frigate.keychainID) ?? ""
        needsLogin = !user.isEmpty
        connect()
    }

    private func connect() {
        guard let place = FrigateAddress(address) else {
            problem = "That address doesn’t look right. It’s usually four numbers, a colon and another, like 192.168.1.60:5000."
            return
        }
        isTyping = false // the keyboard would hide what comes next
        (problem, isConnecting) = (nil, true)
        let user = needsLogin ? user.trimmingCharacters(in: .whitespaces) : ""
        Task {
            let web = FrigateWeb(address: place, user: user, password: password)
            do {
                let cameras = try await web.cameras()
                let saved = store.frigate?.saved
                (found, connected) = (cameras, place)
                if let saved, cameras.contains(saved.camera), store.models.contains(where: { $0.id == saved.model }) {
                    (camera, model) = (saved.camera, saved.model)
                } else if camera == nil, model == nil {
                    guess()
                }
                if cameras.isEmpty { problem = "Frigate has no cameras yet." }
                keep()
            } catch {
                let failure = error as? FrigateProblem ?? .unreachable
                if case .needsLogin = failure { needsLogin = true }
                problem = failure.message
            }
            web.close()
            isConnecting = false
        }
    }

    /// If only one camera here is called much the same as one of Frigate's.
    private func guess() {
        let pairs = store.models.compactMap { model in likelyMatch(for: model.camera.name, among: found).map { (model.id, $0) } }
        guard pairs.count == 1, let pair = pairs.first else { return }
        model = pair.0
        camera = pair.1
    }

    private func suggest() {
        if camera == nil, let model, let name = store.models.first(where: { $0.id == model })?.camera.name {
            camera = likelyMatch(for: name, among: found)
        }
        keep()
    }

    private func keep() {
        guard let connected, let camera, let model else { return }
        let user = needsLogin ? user.trimmingCharacters(in: .whitespaces) : ""
        let new = SavedFrigate(address: connected, user: user, camera: camera, model: model)
        let key = user.isEmpty ? "" : password
        guard new != store.frigate?.saved || key != (Keychain.password(for: Frigate.keychainID) ?? "") else { return }
        store.watch(new, password: key)
    }
}
