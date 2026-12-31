import SwiftUI

/// Every camera at once.
struct GridView: View {
    let store: Store
    let lock: Lock
    @State private var open: Int?
    /// The camera that was open is still on its way back to its place.
    @State private var isClosing = false
    @State private var closings = 0
    /// Tapped meanwhile, so it's next.
    @State private var next: Int?
    /// Going from camera to camera by itself.
    @State private var isTour = false
    @State private var mover = Mover()
    @State private var showsSettings = false
    /// The only house to show, or all of them.
    @State private var house: Int?
    /// The camera that's open, or was last. It goes back to its place on the wall.
    @State private var grown = 0
    /// Whether pictures have gone under the header, and where it ends.
    @State private var isUnder = false
    @State private var headerEnd = 0.0
    @Namespace private var space
    @AppStorage("largePictures") private var isLarge = true
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look

    private var sites: [Site] { store.sites.filter { house == nil || $0.id == house } }
    /// The cameras on the wall.
    private var models: [CameraModel] { house == nil ? store.models : store.models.filter { store.site(of: $0)?.id == house } }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 0) {
                    if let frigate = store.frigate, !frigate.recent.isEmpty, let camera = models.first(where: { $0.id == frigate.saved.model }) {
                        SeenCard(frigate: frigate, camera: camera.camera.name) { Wanted.shared.show(camera.id, at: $0) }
                            .padding(.horizontal, 12)
                            .padding(.bottom, store.sites.count > 1 && !store.isMixed ? 4 : 10)
                    }
                    walls
                        .padding(.horizontal, look.margin)
                        .background(HoldToMove(mover: mover))
                        .overlay(alignment: .topLeading) { lifted }
                        .coordinateSpace(.named("wall"))
                }
                .onGeometryChange(for: Double.self) { $0.frame(in: .global).minY } action: { top in
                    if isUnder != (top < headerEnd - 6) { isUnder.toggle() }
                }
                .id("top")
            }
            .scrollBounceBehavior(.basedOnSize)
            // The pictures go under the glass.
            .safeAreaInset(edge: .top, spacing: 0) { header }
            .safeAreaInset(edge: .bottom, spacing: 0) { if store.sites.count > 1 { houses } }
            // Another house's cameras are shown from the first.
            .onChange(of: house) { reader.scrollTo("top", anchor: .top) }
        }
        .background { if look == .glow { light } }
        .background { Backdrop() }
        .overlay(alignment: .bottom) { RecorderMessage(recorder: store.recorder).padding(.bottom, store.sites.count > 1 ? 84 : 16) }
        .fullScreenCover(isPresented: Binding { open != nil } set: { if !$0 { open = nil } }, onDismiss: closed) {
            ViewerView(store: store, selection: Binding { open ?? 0 } set: { open = $0 }, isTour: $isTour) { open = nil }
                .environment(\.theme, theme)
                .environment(\.look, look)
                .grown(from: grown, in: space)
        }
        .onChange(of: open) { if let open { grown = open } else { beginClosing() } }
        .onChange(of: store.sites.map(\.id)) { _, new in if let house, !new.contains(house) { self.house = nil } }
        .onChange(of: Wanted.shared.visit, initial: true) { openWanted() }
        .onAppear {
            mover.onMove = { store.move($0, to: $1) }
            mover.onDrop = { wasRefused in
                store.keepOrder()
                if wasRefused { store.recorder.say("To mix cameras from different recorders, choose All together in the menu at the top.", symbol: "hand.draw") }
            }
        }
        // Not as each one goes: it may already be somewhere else on the wall.
        .onChange(of: models.map(\.id)) { _, new in mover.frames = mover.frames.filter { new.contains($0.key) } }
        .sheet(isPresented: $showsSettings) { SettingsView(store: store, lock: lock) }
    }

    private var walls: some View {
        VStack(spacing: 0) {
            if store.isMixed {
                ForEach(sites.filter { $0.loginRejected || $0.problem != nil }) { site in
                    title(site)
                    note(site)
                }
                wall(models)
            } else {
                ForEach(sites) { site in
                    if store.sites.count > 1 { title(site) }
                    note(site)
                    wall(site.models)
                }
            }
        }
    }

    // MARK: Opening one

    /// Opens a camera. One that's tapped while another is still closing waits for
    /// it: iOS would drop both movements, and the screen would flash.
    private func show(_ id: Int) {
        guard !isClosing else { return next = id }
        grown = id
        open = id
    }

    private func beginClosing() {
        isClosing = true
        closings += 1
        let this = closings
        Task { // in case iOS never says that it has closed
            try? await Task.sleep(for: .seconds(1))
            if closings == this { closed() }
        }
    }

    private func closed() {
        guard isClosing else { return }
        isClosing = false
        guard let id = next else { return }
        next = nil
        if store.models.contains(where: { $0.id == id }) { show(id) }
    }

    // MARK: Houses

    /// Which house's cameras to show. The mark slides to the one that's chosen.
    private var houses: some View {
        ViewThatFits(in: .horizontal) {
            houseNames
            ScrollViewReader { reader in
                ScrollView(.horizontal) { houseNames.padding(.trailing, 14) }
                    .scrollIndicators(.hidden)
                    .mask { // there's more that way
                        HStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 30)
                        }
                    }
                    .onChange(of: house) { withAnimation(.settle) { reader.scrollTo(mark(of: house), anchor: .center) } }
            }
        }
        .clipShape(.capsule)
        .glass(.capsule)
        .padding(.horizontal, 16)
        .padding(.top, 28)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(colors: [theme.background.opacity(0), theme.background.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .sensoryFeedback(.selection, trigger: house)
    }

    private var houseNames: some View {
        HStack(spacing: 0) {
            houseName("All", nil)
            ForEach(store.sites) { houseName($0.name, $0.id) }
        }
        // Only one mark, or it would fade as it goes from name to name.
        .background { Capsule().fill(theme.accent).matchedGeometryEffect(id: mark(of: house), in: space, isSource: false) }
        .animation(.settle, value: house)
        .padding(5)
    }

    private func mark(of house: Int?) -> String { house.map { "house-\($0)" } ?? "house-all" }

    private func houseName(_ name: String, _ id: Int?) -> some View {
        let isChosen = house == id
        // The cameras themselves change at once. Moving, they'd pass over each other.
        return Button { house = id } label: {
            Text(name)
                .font(.callout.weight(.semibold))
                .fixedSize() // or it can be cut short when another is added
                .foregroundStyle(isChosen ? .black : .white)
                .padding(.horizontal, 18)
                .frame(minHeight: 46)
                .matchedGeometryEffect(id: mark(of: id), in: space)
                .contentShape(.capsule)
        }
        .id(mark(of: id))
        .buttonStyle(Press(depth: 0.94))
        .accessibilityLabel(id == nil ? "All houses" : "Only \(name)")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    /// A camera chosen outside the app.
    private func openWanted() {
        guard let id = Wanted.shared.visit?.camera else { return }
        guard store.models.contains(where: { $0.id == id }) else { return Wanted.shared.forget() }
        isTour = false
        guard open != id else { return } // and it goes where it's wanted by itself
        guard showsSettings else { return show(id) }
        showsSettings = false
        Task { // one screen can't open while another closes
            try? await Task.sleep(for: .seconds(0.7))
            show(id)
        }
    }

    /// The first camera with a picture lights the top of the screen.
    private var light: some View {
        GeometryReader { place in
            Glow { models.first(where: \.isLive)?.stream.picture }
                .opacity(0.6)
                .frame(height: place.size.height * 0.55)
                .mask { LinearGradient(colors: [.black, .black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom) }
        }
        .ignoresSafeArea()
    }

    /// Whether the first camera is larger than the rest.
    private var hasLead: Bool { look != .simple && columns == 2 && height != .compact }

    private func wall(_ models: [CameraModel]) -> some View {
        Wall(columns: columns, gap: look.gap, hasLead: hasLead) {
            ForEach(models) { model in
                Button {
                    // Letting go of a camera isn't tapping it.
                    guard mover.lifted == nil else { return }
                    isTour = false
                    show(model.id)
                } label: { tile(model, isAlone: isAlone(model, in: models)) }
                    .buttonStyle(Press(depth: look == .simple ? 0.98 : 0.95))
                    .grows(model.id, in: space, corner: look.corner)
                    .geometryGroup() // or its words go ahead of its picture as it changes size
                    .opacity(mover.lifted == model.id ? 0 : 1)
                    .background { // where it will go
                        if mover.lifted == model.id { RoundedRectangle(cornerRadius: look.corner, style: .continuous).fill(theme.surface.opacity(0.6)) }
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("wall")) } action: { mover.frames[model.id] = $0 }
                    .accessibilityIdentifier("camera-\(model.id)")
                    .accessibilityAction(named: "Move earlier") { move(model, in: models, by: -1) }
                    .accessibilityAction(named: "Move later") { move(model, in: models, by: 1) }
            }
        }
    }

    /// Whether a camera has the wall's whole width.
    private func isAlone(_ model: CameraModel, in models: [CameraModel]) -> Bool {
        guard hasLead, let i = models.firstIndex(where: { $0 === model }) else { return columns == 1 }
        return Wall.rows(of: models.count, columns: columns, hasLead: true).contains(i..<i + 1)
    }

    private func tile(_ model: CameraModel, isAlone: Bool) -> some View {
        Tile(model: model, isAlone: isAlone, frigate: store.watcher(of: model.id), house: store.isMixed ? store.site(of: model)?.name : nil)
    }

    private func move(_ model: CameraModel, in models: [CameraModel], by step: Int) {
        guard let i = models.firstIndex(where: { $0 === model }), models.indices.contains(i + step) else { return }
        if store.move(model.id, to: models[i + step].id) { store.keepOrder() }
    }

    /// The camera being moved, over all the rest.
    @ViewBuilder private var lifted: some View {
        if let id = mover.lifted, let model = store.models.first(where: { $0.id == id }) {
            tile(model, isAlone: mover.size.width > 300)
                .frame(width: mover.size.width, height: mover.size.height)
                .clipShape(.rect(cornerRadius: max(10, look.corner)))
                .shadow(color: .black.opacity(0.6), radius: 18, y: 8)
                .scaleEffect(1.05)
                .position(mover.at)
                .transition(.identity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func title(_ site: Site) -> some View {
        Text(site.name).display(24).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, look == .simple ? 16 : 6)
            .padding(.top, site.id == sites.first?.id ? 6 : 28)
            .padding(.bottom, 10)
            .accessibilityAddTraits(.isHeader)
    }

    private var menu: some View {
        Menu {
            if store.sites.count > 1 {
                Section {
                    Picker("Arrange", selection: Binding { store.isTogether } set: { new in withAnimation(.settle) { store.isTogether = new } }) {
                        Label("By recorder", systemImage: "rectangle.grid.1x2").tag(false)
                        Label("All together", systemImage: "square.grid.3x3").tag(true)
                    }
                    .pickerStyle(.inline)
                }
            }
            Section {
                Button {
                    isTour = true
                    if let first = store.models.first(where: \.isLive) ?? store.models.first { show(first.id) }
                } label: { Label("Show one after another", systemImage: "play.rectangle.on.rectangle") }
            }
            Section { Text("To move a camera, hold it and drag") }
        } label: { RoundFace(symbol: "ellipsis", size: 44, fill: .clear) }
            .glass(.circle) // around it, since the label itself becomes the menu
            .accessibilityLabel("Arrange")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Headline(text: headline)
            Spacer(minLength: 0)
            GlassGroup {
                HStack(spacing: 8) {
                    if store.models.count > 1 {
                        RoundButton(symbol: isLarge ? "square.grid.2x2.fill" : "rectangle.grid.1x2.fill", label: isLarge ? "Smaller pictures" : "Larger pictures",
                                    size: 44, fill: nil) { withAnimation(.settle) { isLarge.toggle() } }
                        menu
                    }
                    RoundButton(symbol: "gearshape.fill", label: "Settings", size: 44, fill: nil) { showsSettings = true }
                }
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .padding(.top, 8)
        .padding(.bottom, 14)
        .onGeometryChange(for: Double.self) { $0.frame(in: .global).maxY } action: { headerEnd = $0 }
        .background { Shade(from: .top).padding(.bottom, -14).opacity(isUnder ? 1 : 0).animation(.easeOut(duration: 0.2), value: isUnder).allowsHitTesting(false) }
    }

    private var headline: String {
        // The ones on batteries aren't meant to be.
        let awake = models.filter { !$0.sleeps }, live = awake.filter(\.isLive).count, all = awake.count
        if sites.allSatisfy(\.loginRejected) { return "Paused" }
        if all == 0 { return "Tap to watch" }
        if live == all { return all == 1 ? "Live" : "All \(all) live" }
        return live == 0 ? "Connecting" : "\(live) of \(all) live"
    }

    /// Why a whole house is missing, and what to do about it.
    @ViewBuilder private func note(_ site: Site) -> some View {
        if site.loginRejected {
            VStack(spacing: 14) {
                Text("\(who(site)), so \(store.sites.count > 1 ? "these" : "the") cameras are paused.")
                    .multilineTextAlignment(.center)
                Button("Update login") { showsSettings = true }.buttonStyle(.bordered)
            }
            .padding(24)
        } else if let problem = site.problem, let details = site.connectionDetails {
            VStack(spacing: 14) {
                Text(problem.message).multilineTextAlignment(.center)
                CopyDetails { details }.buttonStyle(.bordered)
            }
            .padding(24)
        }
    }

    private func who(_ site: Site) -> String {
        if case .ezviz = site.login { "EZVIZ wants you to sign in again" } else { "The NVR no longer accepts the saved login" }
    }

    private var columns: Int {
        if store.models.count < 2 { return 1 }
        let isRoomy = width == .regular || height == .compact
        return (isRoomy ? 2 : 1) + (isLarge ? 0 : 1)
    }
}

/// How many are live. A number rolls over to the next, but only within the same
/// words: other words take over at once, or their letters would be mixed up.
private struct Headline: View {
    let text: String

    var body: some View {
        let words = text.filter { !$0.isNumber }
        ZStack(alignment: .leading) {
            Text(text).display(40).lineLimit(1).minimumScaleFactor(0.5)
                // While they connect, it changes faster than a number can roll.
                .contentTransition(words.contains("of") ? .identity : .numericText())
                .animation(.settle, value: text)
                .id(words)
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
        }
        .animation(.easeOut(duration: 0.18), value: words)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityAddTraits([.isHeader, .isStaticText])
        .accessibilityIdentifier("headline")
    }
}

/// Who or what came last to the camera Frigate watches, with those before behind
/// it. Tapping plays it.
private struct SeenCard: View {
    let frigate: Frigate
    let camera: String
    let onPlay: (Date) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look

    var body: some View {
        if let last = frigate.latest {
            Button { onPlay(last.start - 3) } label: {
                HStack(spacing: 16) {
                    pictures.frame(width: 104, height: 66, alignment: .leading)
                    TimelineView(.periodic(from: .now, by: 20)) { _ in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(last.name).font(.title3.weight(.bold)).lineLimit(1)
                            Text("\(camera), \(when(last))").font(.subheadline).foregroundStyle(Color.quiet).lineLimit(2).multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "play.fill").font(.body).foregroundStyle(.black)
                        .frame(width: 46, height: 46)
                        .background(theme.accent, in: .circle)
                }
                .padding(.leading, 16)
                .padding(.trailing, 14)
                .padding(.vertical, 13)
                .background {
                    let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
                    if look == .glow { Color.clear.glass(shape) } else { shape.fill(theme.surface) }
                }
                .contentShape(.rect)
            }
            .buttonStyle(Press(depth: 0.96))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(last.name), \(camera), \(when(last))")
            .accessibilityHint("Plays it")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("last-seen")
        }
    }

    private func when(_ seen: Sighting) -> String {
        if seen.end == nil { return "there now" }
        if Date.now.timeIntervalSince(seen.start) < 60 { return "just now" }
        return seen.start.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }

    /// Fanned out, the latest on top. A new one pushes the others along.
    private var pictures: some View {
        ZStack(alignment: .leading) {
            ForEach(Array(frigate.recent.suffix(3).reversed().enumerated()), id: \.element.id) { i, seen in
                SeenPicture(seen: seen, frigate: frigate, corner: 15)
                    .frame(width: 58, height: 62)
                    .overlay { RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(theme.surface, lineWidth: 2.5) }
                    .rotationEffect(.degrees([-6, 3, 9][min(i, 2)]))
                    .offset(x: Double(i) * 21)
                    .zIndex(Double(-i))
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .animation(.springy, value: frigate.recent.map(\.id))
    }
}

private struct Tile: View {
    let model: CameraModel
    let isAlone: Bool
    let frigate: Frigate?
    /// Whose it is, when that isn't plain from where it is.
    var house: String?
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look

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
                        Text(model.camera.name).font(isAlone ? .headline : .subheadline.weight(.semibold)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Status(model: model, isBrief: true)
                }
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(.horizontal, isAlone ? 16 : 13)
                .padding(.bottom, isAlone ? 13 : 10)
                .padding(.top, 28)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .topLeading) {
                if let seen = frigate?.latest { SeenBadge(seen: seen).padding(isAlone ? 12 : 8) }
            }
            .clipShape(.rect(cornerRadius: look.corner, style: .continuous))
            .overlay {
                // The edge catches a little light.
                if look == .glow { RoundedRectangle(cornerRadius: look.corner, style: .continuous).strokeBorder(.white.opacity(0.12)) }
            }
            .contentShape(.rect)
    }
}

/// "Live", or how old the picture is.
struct Status: View {
    let model: CameraModel
    var isFullQuality = false
    /// Only the green light when it's live.
    var isBrief = false

    private func text(at now: Date) -> String { isFullQuality ? "Live, full quality" : model.status(at: now, isOpen: !isBrief) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let isLive = model.isLive || isFullQuality
            HStack(spacing: 6) {
                if isLive { Circle().fill(Color.live).frame(width: 8, height: 8) }
                if !isLive || !isBrief {
                    Text(text(at: context.date))
                        .foregroundStyle(isBrief ? .white : .quiet)
                        .monospacedDigit()
                }
            }
            .fixedSize()
            .accessibilityElement()
            .accessibilityLabel(text(at: context.date))
            .accessibilityAddTraits(.isStaticText)
        }
    }
}
