import Observation
import SwiftUI

/// Several cameras played back at the same moment, to follow someone from one to
/// the next. Moments are the phone's clock, since recorders' differ.
@MainActor @Observable final class Together {
    struct Screen: Identifiable {
        let model: CameraModel
        let playback: Playback
        var id: Int { model.id }
    }

    static let most = 4
    /// The first is large, and its clock is the timeline's.
    private(set) var screens: [Screen] = []
    private(set) var moment: Date
    private(set) var isPlaying = false
    private(set) var isDragging = false
    /// There's nothing newer to play.
    private(set) var isAtEnd = false
    /// What any of them has, by the first one's clock.
    private(set) var footage: [Footage] = []
    private(set) var motion: [Motion] = []
    @ObservationIgnored private let store: Store
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var movedAt: [Int: Date] = [:]
    @ObservationIgnored private var tally: [Int] = []
    @ObservationIgnored private var timer: Timer?
    private static let key = "together-cameras"

    init(_ store: Store, from camera: Int, at moment: Date) {
        (self.store, self.moment) = (store, moment)
        let all = store.models.map(\.id)
        let saved = (UserDefaults.standard.dictionary(forKey: Self.key)?["\(camera)"] as? [Int])?.filter(all.contains) ?? []
        // Whoever was with it last time or, the first time, those next to it.
        var chosen = saved.contains(camera) ? saved : [camera]
        if chosen.count < 2, let i = all.firstIndex(of: camera) {
            chosen += [i + 1, i - 1, i + 2, i - 2].filter(all.indices.contains).prefix(2).map { all[$0] }
        }
        quieten()
        for id in ([camera] + chosen.filter { $0 != camera }).prefix(Self.most) { add(id) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.keepUp() } }
        play(at: moment)
    }

    var lead: Playback { screens[0].playback }
    /// By the first one's clock.
    var time: Date { lead.time(of: moment) }

    func contains(_ id: Int) -> Bool { screens.contains { $0.id == id } }

    private func add(_ id: Int) {
        guard let model = store.models.first(where: { $0.id == id }), let site = store.site(of: model) else { return }
        let playback = site.playback(for: model, watcher: store.watcher(of: id), isOneOfSeveral: true)
        playback.onCaughtUp = { [weak self] in self?.caughtUp() }
        screens.append(Screen(model: model, playback: playback))
        Task { await playback.prepare() }
    }

    /// Adds a camera, or takes it away.
    func toggle(_ id: Int) {
        if let i = screens.firstIndex(where: { $0.id == id }) {
            guard screens.count > 1 else { return }
            screens.remove(at: i).playback.stop()
        } else if screens.count < Self.most {
            add(id)
            if let new = screens.last?.playback, isPlaying, !isStarting {
                Task {
                    await new.learnClock()
                    guard contains(id), isPlaying, !isDragging else { return }
                    new.play(from: new.time(of: moment + 1.5)) // it takes about that long
                }
            } else if isPlaying {
                play(at: moment)
            } else if let new = screens.last?.playback {
                Task {
                    await new.learnClock()
                    if contains(id), !isPlaying { new.hold(at: new.time(of: moment)) }
                }
            }
        }
        var saved = UserDefaults.standard.dictionary(forKey: Self.key) ?? [:]
        for screen in screens { saved["\(screen.id)"] = screens.map(\.id) }
        UserDefaults.standard.set(saved, forKey: Self.key)
        gather()
    }

    // MARK: Moving about

    /// Each finds the place and waits there for the others, then all go at once.
    func play(at new: Date) {
        turn += 1
        let turn = turn
        moment = min(new, .now - 6)
        (isPlaying, isStarting, isDragging, isAtEnd) = (true, true, false, false)
        movedAt = [:]
        Task {
            await withTaskGroup(of: Void.self) { group in
                for screen in screens { group.addTask { await screen.playback.learnClock() } }
            }
            guard turn == self.turn else { return }
            for screen in screens { screen.playback.hold(at: screen.playback.time(of: moment)) }
            let until = Date.now + 6
            while turn == self.turn, Date.now < until, screens.contains(where: { !$0.playback.isReady }) { try? await Task.sleep(for: .seconds(0.05)) }
            guard turn == self.turn else { return }
            for screen in screens { screen.playback.play(from: screen.playback.time(of: moment)) }
            isStarting = false
        }
    }

    func pause() {
        turn += 1
        (isPlaying, isStarting) = (false, false)
        for screen in screens { screen.playback.pause() }
    }

    /// Only the first follows a finger. It's a new connection for each place, and
    /// recorders allow few.
    func drag(to time: Date) {
        turn += 1
        if !isDragging { for screen in screens.dropFirst() { screen.playback.pause() } }
        (isDragging, isStarting, isAtEnd) = (true, false, false)
        moment = lead.moment(of: time)
        lead.scrub(to: time)
    }

    func play(from time: Date) { play(at: lead.moment(of: time)) }

    func end() {
        turn += 1
        timer?.invalidate()
        for screen in screens { screen.playback.stop() }
        for site in store.sites {
            site.closeSpare()
            site.start()
        }
    }

    /// For when the app is left.
    func rest() {
        pause()
        for site in store.sites { site.closeSpare(forNow: true) }
    }

    /// All the live pictures are out of sight, and take up the connection.
    func quieten() { for site in store.sites { site.quieten() } }

    private func caughtUp() {
        guard isPlaying, !isStarting else { return }
        pause()
        isAtEnd = true
    }

    /// Keeps them at the same moment.
    private func keepUp() {
        gather()
        guard isPlaying, !isStarting, !isDragging else { return }
        let playing = screens.map(\.playback).filter { $0.state == .playing }
        if let first = playing.first {
            moment = first.takenAt
            for (playback, order) in zip(playing, InStep.orders(for: playing.map(\.takenAt))) {
                switch order {
                case .go(let part): playback.nudge(part)
                case .jump: move(playback)
                }
            }
        }
        // Those with nothing recorded come in when there's something again.
        for playback in screens.map(\.playback) where playback.state == .nothing && playback.hasFootage(at: playback.time(of: moment + 1.5)) { move(playback) }
        if playing.isEmpty, screens.allSatisfy({ !$0.playback.isBusy }) { isPlaying = false }
    }

    private func move(_ playback: Playback) {
        guard Date.now.timeIntervalSince(movedAt[playback.id] ?? .distantPast) > 6 else { return }
        movedAt[playback.id] = .now
        playback.play(from: playback.time(of: moment + 1.5))
    }

    /// Puts together what they've found, when there's more of it.
    private func gather() {
        let new = screens.flatMap { [$0.id, $0.playback.footage.count, $0.playback.motion.count] }
        guard new != tally else { return }
        tally = new
        footage = screens.flatMap { screen in
            let by = lead.clockOffset - screen.playback.clockOffset
            return screen.playback.footage.map { Footage(start: $0.start + by, end: $0.end + by) }
        }.joined()
        motion = screens.flatMap { $0.playback.motion.shifted(by: lead.clockOffset - $0.playback.clockOffset) }.sorted { $0.span.start < $1.span.start }
    }
}

struct RecordedVideo: UIViewRepresentable {
    let playback: Playback

    func makeUIView(context _: Context) -> VideoView { VideoView() }
    func updateUIView(_ view: VideoView, context _: Context) { view.source = playback }
}

struct TogetherView: View {
    let store: Store
    let together: Together
    /// Back to one camera: the one before if it's nil.
    let onClose: (Int?) -> Void
    @State private var picksDay = false
    @State private var zoom = BarZoom.normal
    @AppStorage(BarStyle.key) private var style = BarStyle.drum
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look

    var body: some View {
        VStack(spacing: 0) {
            topBar
            GeometryReader { place in pictures(in: place.size) }
                .padding(.horizontal, look.isWhole ? 0 : 8)
                .padding(.vertical, 6)
            controls
        }
        .sheet(isPresented: $picksDay) {
            DayPicker(day: together.time, now: together.lead.now) { day in
                picksDay = false
                together.play(from: day)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            RoundButton(symbol: "chevron.left", label: "Back to one camera", part: .floating) { onClose(nil) }
            if height == .compact { clock } else {
                let count = together.screens.count
                VStack(alignment: .leading, spacing: 0) {
                    Text(count == 1 ? "1 camera" : "\(count) cameras").display(27).lineLimit(1)
                        .contentTransition(.numericText()).animation(.springy, value: count)
                    Text("At the same moment").font(.subheadline).foregroundStyle(Color.quiet)
                }
            }
            Spacer()
            if BarZoom.isClose(zoom) {
                RoundButton(symbol: "minus.magnifyingglass", label: "Zoom out", part: .floating) { zoom = BarZoom.normal }
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            if height == .compact {
                Menu {
                    ForEach(store.models) { model in
                        Toggle(model.camera.name, isOn: Binding { together.contains(model.id) } set: { _ in together.toggle(model.id) }).disabled(!canToggle(model))
                    }
                } label: { RoundFace(symbol: "rectangle.split.2x2.fill", part: .bare) }
                    .made(.floating, in: Circle())
                    .accessibilityLabel("Choose cameras")
            }
        }
        .animation(.settle, value: BarZoom.isClose(zoom))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .modifier(Bar(edge: .top))
    }

    private var clock: some View {
        Button { picksDay = true } label: {
            ClockFace(text: "\(TimeText.day(together.time, now: together.lead.now)) \(TimeText.time(together.time))")
        }
        .buttonStyle(Press(depth: 0.94))
        .accessibilityIdentifier("together-time")
    }

    // MARK: Pictures

    private func pictures(in size: CGSize) -> some View {
        let places = places(in: size)
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array(together.screens.enumerated()), id: \.element.id) { i, screen in
                if places.indices.contains(i) {
                    Button { onClose(screen.id) } label: { TogetherTile(screen: screen, moment: together.moment, isWaiting: together.isDragging && i > 0) }
                        .buttonStyle(Press(depth: 0.96))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(screen.model.camera.name)
                        .accessibilityValue(state(of: screen.playback))
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("together-\(screen.id)")
                        .frame(width: places[i].width, height: places[i].height)
                        .offset(x: places[i].minX, y: places[i].minY)
                        .transition(.opacity)
                }
            }
        }
        .animation(.springy, value: together.screens.map(\.id))
    }

    private func state(of playback: Playback) -> String {
        switch playback.state {
        case .playing: "Playing"
        case .paused: "Paused"
        case .nothing: "Nothing recorded then"
        case .failed(let failure): failure.message
        case .off, .loading: "Loading"
        }
    }

    private func places(in size: CGSize) -> [CGRect] {
        let full = Double(size.width), height = Double(size.height), gap = max(3.0, look.gap * 0.6)
        let rows = InStep.rows(for: together.screens.count, width: full, height: height), gaps = gap * Double(rows.count - 1)
        func tall(_ inRow: Int, _ width: Double) -> Double { (width - gap * Double(inRow - 1)) / Double(inRow) * 9 / 16 }
        let whole: Double = rows.reduce(0.0) { $0 + tall($1, full) }
        let width = full * min(1, max(0, height - gaps) / max(1, whole))
        let used: Double = rows.reduce(gaps) { $0 + tall($1, width) }
        var places: [CGRect] = [], y = max(0, (height - used) / 2)
        for inRow in rows {
            let high = tall(inRow, width), wide = high * 16 / 9
            for i in 0..<inRow {
                let x: Double = (full - width) / 2 + Double(i) * (wide + gap)
                places.append(CGRect(x: x, y: y, width: wide, height: high))
            }
            y += high + gap
        }
        return places
    }

    // MARK: Controls

    @ViewBuilder private var controls: some View {
        if height == .compact {
            VStack(spacing: 2) {
                HStack(spacing: 24) { buttons(44) }
                timeline.frame(height: 64)
            }
            .modifier(Bar(edge: .bottom))
        } else {
            VStack(spacing: 14) {
                chooser
                TimePanel(light: style.isLit ? { together.lead.picture } : nil) { clock } content: {
                    switch style.buttons {
                    case .row:
                        timeline.frame(height: style.height)
                        HStack { buttons(74) }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 24)
                            .padding(.top, 10)
                            .padding(.bottom, 10)
                    case .capsule:
                        timeline.frame(height: style.height)
                        ButtonCapsule {
                            Spacer(minLength: 0)
                            skip("backward.end.fill", "Previous on any camera", to: previous, part: .bare)
                            Spacer(minLength: 0)
                            back(48, part: .bare)
                            Spacer(minLength: 0)
                            CapsulePlay(symbol: playSymbol, label: playLabel, action: playOrPause)
                            Spacer(minLength: 0)
                            forward(48, part: .bare)
                            Spacer(minLength: 0)
                            skip("forward.end.fill", "Next on any camera", to: next, part: .bare)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                    case .wheel:
                        DialPanel { timeline } hub: { HubPlay(symbol: playSymbol, label: playLabel, size: $0, action: playOrPause) } corner: { place in
                            switch place {
                            case .upperLeft: skip("backward.end.fill", "Previous on any camera", to: previous, size: 52)
                            case .upperRight: skip("forward.end.fill", "Next on any camera", to: next, size: 52)
                            case .lowerLeft: back(52)
                            case .lowerRight: forward(52)
                            }
                        }
                        .padding(.bottom, 10)
                    }
                }
            }
        }
    }

    private var timeline: some View {
        let style = height == .compact ? style.sideways : style
        return PlaybackBar(bar: FootageTimeline(time: together.time, now: together.lead.now, footage: together.footage, motion: together.motion, line: theme.accent,
                                                style: style, shelf: together.lead.shelf, zoom: $zoom,
                                                onDrag: { together.drag(to: $0) }, onRelease: { together.play(from: $0) }, onPick: { motion in
                                                    zoom = BarZoom.fitting(motion.span.end.timeIntervalSince(motion.span.start))
                                                    together.play(from: motion.span.start - Double(Taste.now.leadIn))
                                                }), style: style)
    }

    private var previous: Motion? { together.motion.previous(before: together.time) }
    private var next: Motion? { together.motion.next(after: together.time) }
    private var playSymbol: String { together.isPlaying ? "pause.fill" : "play.fill" }
    private var playLabel: String { together.isPlaying ? "Pause" : "Play" }

    private func playOrPause() { if together.isPlaying { together.pause() } else { together.play(at: together.moment) } }

    private func back(_ size: Double, part: ButtonPart = .usual) -> some View {
        RoundButton(symbol: "gobackward.\(Taste.now.back)", label: "Back \(Taste.now.back) seconds", size: size, part: part) { together.play(at: together.moment - Double(Taste.now.back)) }
    }

    private func forward(_ size: Double, part: ButtonPart = .usual) -> some View {
        RoundButton(symbol: "goforward.\(Taste.now.forward)", label: "Forward \(Taste.now.forward) seconds", size: size, part: part) { together.play(at: together.moment + Double(Taste.now.forward)) }
    }

    @ViewBuilder private func buttons(_ size: Double) -> some View {
        let isSmall = size < 50
        skip("backward.end.fill", "Previous on any camera", to: previous)
        if !isSmall { Spacer(minLength: 0) }
        back(isSmall ? 44 : 52)
        if !isSmall { Spacer(minLength: 0) }
        RoundButton(symbol: playSymbol, label: playLabel, size: size, part: .main, action: playOrPause)
        if !isSmall { Spacer(minLength: 0) }
        forward(isSmall ? 44 : 52)
        if !isSmall { Spacer(minLength: 0) }
        skip("forward.end.fill", "Next on any camera", to: next)
    }

    private func skip(_ symbol: String, _ label: String, to motion: Motion?, size: Double = 44, part: ButtonPart = .usual) -> some View {
        RoundButton(symbol: symbol, label: label, size: size, part: part) { if let motion { together.play(from: motion.span.start - Double(Taste.now.leadIn)) } }.disabled(motion == nil)
    }

    private func canToggle(_ model: CameraModel) -> Bool {
        together.contains(model.id) ? together.screens.count > 1 : together.screens.count < Together.most
    }

    private var chooser: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(store.models) { model in
                    let isOn = together.contains(model.id)
                    Button { together.toggle(model.id) } label: {
                        VStack(alignment: .leading, spacing: 0) {
                            if store.sites.count > 1, let site = store.site(of: model) { Text(site.name).font(.caption2).opacity(0.7) }
                            Text(model.camera.name).font(.subheadline.weight(isOn ? .semibold : .regular))
                        }
                        .lineLimit(1)
                        .foregroundStyle(isOn ? .black : .white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 40)
                        .background(isOn ? theme.accent : theme.surface, in: .capsule)
                    }
                    .buttonStyle(Press(depth: 0.92))
                    .animation(.springy, value: isOn)
                    .disabled(!canToggle(model))
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("with-\(model.id)")
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One of the cameras. Its edge lights up while something moves there, which is
/// where to look.
private struct TogetherTile: View {
    let screen: Together.Screen
    let moment: Date
    let isWaiting: Bool
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look

    var body: some View {
        let playback = screen.playback, shape = RoundedRectangle(cornerRadius: look.corner * 0.8, style: .continuous)
        let isMoving = !playback.motion.isEmpty && !playback.motion.isQuiet(at: playback.time(of: moment))
        let isShown = playback.hasPicture && playback.state != .nothing
        theme.surface
            .overlay {
                RecordedVideo(playback: playback)
                    .aspectRatio(screen.model.aspect, contentMode: .fit)
                    .tuned(screen.id)
                    .opacity(!isShown ? 0 : isWaiting ? 0.35 : 1)
            }
            .overlay {
                switch playback.state {
                case .loading where !isWaiting: ProgressView().tint(.white)
                case .nothing: text("Nothing recorded then")
                case .failed(let failure): text(failure == .refused ? "The recorder won’t play any more at once" : failure.message)
                default: EmptyView()
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(screen.model.camera.name).font(.caption.weight(.semibold)).lineLimit(1)
                    .padding(.horizontal, 8).frame(height: 24)
                    .background(.black.opacity(0.55), in: .capsule)
                    .padding(8)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(theme.accent, lineWidth: 3).opacity(isMoving && isShown ? 1 : 0).animation(.easeOut(duration: 0.3), value: isMoving) }
            .contentShape(.rect)
    }

    private func text(_ text: String) -> some View { Text(text).font(.footnote).multilineTextAlignment(.center).foregroundStyle(Color.quiet).padding(12) }
}
