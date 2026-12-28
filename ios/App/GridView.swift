import SwiftUI

/// Every camera at once, edge to edge like a wall of monitors.
struct GridView: View {
    let store: Store
    let lock: Lock
    @State private var open: Int?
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
                    ForEach(store.sites) { site in
                        if store.sites.count > 1 {
                            Text(site.name).font(.wide(.headline)).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.top, site.id == store.sites.first?.id ? 4 : 24)
                                .padding(.bottom, 10)
                                .accessibilityAddTraits(.isHeader)
                        }
                        note(site)
                        wall(site.models)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(theme.background)
        .overlay(alignment: .bottom) { RecorderMessage(recorder: store.recorder).padding(.bottom, 16) }
        .fullScreenCover(isPresented: Binding { open != nil } set: { if !$0 { open = nil } }) {
            ViewerView(store: store, selection: Binding { open ?? 0 } set: { open = $0 }) { open = nil }
                .environment(\.theme, theme)
        }
        .onChange(of: Wanted.shared.camera, initial: true) { openWanted() }
        .sheet(isPresented: $showsSettings) { SettingsView(store: store, lock: lock) }
    }

    /// A camera chosen outside the app.
    private func openWanted() {
        guard let id = Wanted.shared.camera else { return }
        Wanted.shared.camera = nil
        guard store.models.contains(where: { $0.id == id }) else { return }
        guard showsSettings else { return open = id }
        showsSettings = false
        Task { // one screen can't open while another closes
            try? await Task.sleep(for: .seconds(0.7))
            open = id
        }
    }

    private func wall(_ models: [CameraModel]) -> some View {
        VStack(spacing: Self.gap) {
            ForEach(rows(models), id: \.first?.id) { row in
                HStack(alignment: .top, spacing: Self.gap) {
                    ForEach(row) { model in
                        Button { open = model.id } label: { Tile(model: model, isAlone: columns == 1) }
                            .buttonStyle(TileStyle())
                            .accessibilityIdentifier("camera-\(model.id)")
                    }
                    // Keeps the last row's pictures the same size as the rest
                    ForEach(row.count..<max(columns, row.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
                }
            }
        }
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

    private func rows(_ models: [CameraModel]) -> [[CameraModel]] {
        stride(from: 0, to: models.count, by: columns).map { Array(models[$0..<min($0 + columns, models.count)]) }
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
                HStack(spacing: 8) {
                    Text(model.camera.name).fontWeight(.semibold).lineLimit(1)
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
