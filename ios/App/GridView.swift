import SwiftUI

/// Every camera at once, edge to edge like a wall of monitors.
struct GridView: View {
    let store: Store
    let lock: Lock
    @State private var open: Int?
    /// Going from camera to camera by itself.
    @State private var isTour = false
    @State private var mover = Mover()
    @State private var showsSettings = false
    @AppStorage("largePictures") private var isLarge = true
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.theme) private var theme

    private static let gap = 3.0

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 0) {
                    if store.isMixed {
                        ForEach(store.sites.filter { $0.loginRejected || $0.problem != nil }) { site in
                            title(site)
                            note(site)
                        }
                        wall(store.models)
                    } else {
                        ForEach(store.sites) { site in
                            if store.sites.count > 1 { title(site) }
                            note(site)
                            wall(site.models)
                        }
                    }
                }
                .background(HoldToMove(mover: mover))
                .overlay(alignment: .topLeading) { lifted }
                .coordinateSpace(.named("wall"))
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(theme.background)
        .overlay(alignment: .bottom) { RecorderMessage(recorder: store.recorder).padding(.bottom, 16) }
        .fullScreenCover(isPresented: Binding { open != nil } set: { if !$0 { open = nil } }) {
            ViewerView(store: store, selection: Binding { open ?? 0 } set: { open = $0 }, isTour: $isTour) { open = nil }
                .environment(\.theme, theme)
        }
        .onChange(of: Wanted.shared.camera, initial: true) { openWanted() }
        .onAppear {
            mover.onMove = { store.move($0, to: $1) }
            mover.onDrop = { wasRefused in
                store.keepOrder()
                if wasRefused { store.recorder.say("To mix cameras from different recorders, choose All together in the menu at the top.", symbol: "hand.draw") }
            }
        }
        // Not as each one goes: it may already be somewhere else on the wall.
        .onChange(of: store.models.map(\.id)) { _, new in mover.frames = mover.frames.filter { new.contains($0.key) } }
        .sheet(isPresented: $showsSettings) { SettingsView(store: store, lock: lock) }
    }

    /// A camera chosen outside the app.
    private func openWanted() {
        guard let id = Wanted.shared.camera else { return }
        Wanted.shared.camera = nil
        guard store.models.contains(where: { $0.id == id }) else { return }
        isTour = false
        guard showsSettings else { return open = id }
        showsSettings = false
        Task { // one screen can't open while another closes
            try? await Task.sleep(for: .seconds(0.7))
            open = id
        }
    }

    private func wall(_ models: [CameraModel]) -> some View {
        Wall(columns: columns, gap: Self.gap) {
            ForEach(models) { model in
                Button {
                    // Letting go of a camera isn't tapping it.
                    guard mover.lifted == nil else { return }
                    isTour = false
                    open = model.id
                } label: { tile(model) }
                    .buttonStyle(TileStyle())
                    .opacity(mover.lifted == model.id ? 0 : 1)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("wall")) } action: { mover.frames[model.id] = $0 }
                    .accessibilityIdentifier("camera-\(model.id)")
                    .accessibilityAction(named: "Move earlier") { move(model, in: models, by: -1) }
                    .accessibilityAction(named: "Move later") { move(model, in: models, by: 1) }
            }
        }
    }

    private func tile(_ model: CameraModel) -> some View {
        Tile(model: model, isAlone: columns == 1, house: store.isMixed ? store.site(of: model)?.name : nil)
    }

    private func move(_ model: CameraModel, in models: [CameraModel], by step: Int) {
        guard let i = models.firstIndex(where: { $0 === model }), models.indices.contains(i + step) else { return }
        if store.move(model.id, to: models[i + step].id) { store.keepOrder() }
    }

    /// The camera being moved, over all the rest.
    @ViewBuilder private var lifted: some View {
        if let id = mover.lifted, let model = store.models.first(where: { $0.id == id }) {
            tile(model)
                .frame(width: mover.size.width, height: mover.size.height)
                .clipShape(.rect(cornerRadius: 10))
                .shadow(color: .black.opacity(0.6), radius: 18, y: 8)
                .scaleEffect(1.04)
                .position(mover.at)
                .transition(.identity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func title(_ site: Site) -> some View {
        Text(site.name).font(.wide(.headline)).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, site.id == store.sites.first?.id ? 4 : 24)
            .padding(.bottom, 10)
            .accessibilityAddTraits(.isHeader)
    }

    private var menu: some View {
        Menu {
            if store.sites.count > 1 {
                Section {
                    Picker("Arrange", selection: Binding { store.isTogether } set: { new in withAnimation(.snappy(duration: 0.3)) { store.isTogether = new } }) {
                        Label("By recorder", systemImage: "rectangle.grid.1x2").tag(false)
                        Label("All together", systemImage: "square.grid.3x3").tag(true)
                    }
                    .pickerStyle(.inline)
                }
            }
            Section {
                Button {
                    isTour = true
                    open = store.models.first(where: \.isLive)?.id ?? store.models.first?.id
                } label: { Label("Show one after another", systemImage: "play.rectangle.on.rectangle") }
            }
            Section { Text("To move a camera, hold it and drag") }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
            .accessibilityLabel("Arrange")
    }

    private var header: some View {
        HStack(spacing: 4) {
            Text(headline).font(.wide(.title2)).lineLimit(1).minimumScaleFactor(0.7).accessibilityIdentifier("headline")
                .contentTransition(.numericText())
            Spacer()
            if store.models.count > 1 {
                Button { withAnimation(.snappy(duration: 0.25)) { isLarge.toggle() } } label: {
                    Image(systemName: isLarge ? "square.grid.2x2" : "rectangle.grid.1x2").frame(width: 44, height: 44)
                }
                .accessibilityLabel(isLarge ? "Smaller pictures" : "Larger pictures")
                menu
            }
            Button { showsSettings = true } label: { Image(systemName: "gearshape").frame(width: 44, height: 44) }
                .accessibilityLabel("Settings")
        }
        .font(.title3)
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
    }

    private var headline: String {
        let live = store.models.filter(\.isLive).count, all = store.models.count
        if store.sites.allSatisfy(\.loginRejected) { return "Paused" }
        if live == all { return all == 1 ? "Live" : "All \(all) live" }
        return live == 0 ? "Connecting" : "\(live) of \(all) live"
    }

    /// Why a whole house is missing, and what to do about it.
    @ViewBuilder private func note(_ site: Site) -> some View {
        if site.loginRejected {
            VStack(spacing: 14) {
                Text("The NVR no longer accepts the saved login, so \(store.sites.count > 1 ? "these" : "the") cameras are paused.")
                    .multilineTextAlignment(.center)
                Button("Update login") { showsSettings = true }.buttonStyle(.bordered)
            }
            .padding(24)
        } else if let problem = site.problem, let details = site.connectionDetails {
            VStack(spacing: 14) {
                Text(problem.message).multilineTextAlignment(.center)
                CopyDetails(details: details).buttonStyle(.bordered)
            }
            .padding(24)
        }
    }

    private var columns: Int {
        if store.models.count < 2 { return 1 }
        let isRoomy = width == .regular || height == .compact
        return (isRoomy ? 2 : 1) + (isLarge ? 0 : 1)
    }
}

private struct TileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct Tile: View {
    let model: CameraModel
    let isAlone: Bool
    /// Whose it is, when that isn't plain from where it is.
    var house: String?
    @Environment(\.theme) private var theme

    var body: some View {
        theme.surface
            // Side by side they match. Alone, a camera gets its own shape.
            .aspectRatio(isAlone ? min(2.4, max(4 / 3, model.aspect)) : 16 / 9, contentMode: .fit)
            .overlay {
                ZStack {
                    // A picture that isn't live has no colour, so it can't be mistaken.
                    if let still = model.still { Image(uiImage: still).resizable().saturation(0).opacity(0.6) }
                    LiveVideo(stream: model.stream).opacity(model.isLive ? 1 : 0)
                }
                .aspectRatio(model.aspect, contentMode: .fit)
            }
            .overlay(alignment: .bottom) {
                HStack(alignment: .lastTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        if let house { Text(house).font(.caption).opacity(0.8).lineLimit(1) }
                        Text(model.camera.name).fontWeight(.semibold).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Status(model: model, isBrief: true)
                }
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(.horizontal, isAlone ? 16 : 10)
                .padding(.bottom, isAlone ? 12 : 8)
                .padding(.top, 28)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
            }
            .clipped()
            .contentShape(.rect)
    }
}

/// "Live", or how old the picture is.
struct Status: View {
    let model: CameraModel
    var isFullQuality = false
    /// Only the green light when it's live.
    var isBrief = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let isLive = model.isLive || isFullQuality
            HStack(spacing: 6) {
                if isLive { Circle().fill(Color.live).frame(width: 8, height: 8) }
                if !isLive || !isBrief {
                    Text(isFullQuality ? "Live, full quality" : model.status(at: context.date))
                        .foregroundStyle(isBrief ? .white : .quiet)
                        .monospacedDigit()
                }
            }
            .fixedSize()
            .accessibilityElement()
            .accessibilityLabel(isFullQuality ? "Live, full quality" : model.status(at: context.date))
            .accessibilityAddTraits(.isStaticText)
        }
    }
}
