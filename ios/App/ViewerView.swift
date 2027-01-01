import SwiftUI

/// One camera at a time, full screen. It shows the small stream at once, then
/// swaps in the full-quality one when that's ready. Dragging the timeline goes
/// back through what the NVR recorded.
struct ViewerView: View {
    let store: Store
    @Binding var selection: Int
    /// Moves on to the next camera by itself every few seconds.
    @Binding var isTour: Bool
    let onClose: () -> Void

    @State private var speaker = Speaker()
    @State private var wantsSound = false
    /// The controls go once. After that they come and go with a tap, or they'd
    /// vanish while being reached for.
    @State private var hasCleared = false
    @State private var full: CameraStream?
    @State private var playback: Playback?
    @State private var showsBar = true
    /// The recorder whose live pictures are off while looking back.
    @State private var quiet: Site?
    /// Several cameras played back at once, instead of the one.
    @State private var together: Together?
    /// Where the next camera is to begin.
    @State private var resumeAt: Date?
    @State private var clip: Clip?
    /// How closely the playback bar is looked at.
    @State private var zoom = BarZoom.normal
    @State private var talker = Talker()
    /// The way to this camera's speaker, once it's known to have one.
    @State private var line: TalkLine?
    /// Where the controls leave room for the picture, on the screen.
    @State private var above = 0.0
    @State private var below = 0.0
    @State private var room = CGSize.zero
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.scenePhase) private var phase

    private var current: CameraModel? { store.models.first { $0.id == selection } }
    private var site: Site? { current.flatMap(store.site) }

    var body: some View {
        screen
            .onChange(of: selection, initial: true) { cameraChanged() }
            .onChange(of: Wanted.shared.visit) { if let visit = Wanted.shared.take(selection) { go(to: visit) } }
            .onChange(of: playback?.isActive) { makeRoom() }
            .onChange(of: phase) { phaseChanged() }
            .onChange(of: canListen && wantsSound && talker.state == .off) { _, isOn in speaker.isOn = isOn }
            .onChange(of: talker.state) { if talker.state == .off { wantsSound = true } } // to hear the answer
            .task(id: TourStop(camera: selection, isOn: isTour && canTour)) { await goOn() }
            .task(id: selection) { await findSpeaker() }
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                talker.onSay = { store.recorder.say($0, symbol: "mic") }
            }
            .onDisappear(perform: leave)
    }

    private var screen: some View {
        ZStack {
            Backdrop()
            if let together {
                TogetherView(store: store, together: together, onClose: closeTogether).transition(.opacity)
            } else {
                viewer.transition(.opacity)
            }
        }
        .tint(.white)
        .foregroundStyle(.white)
        .statusBarHidden(!showsBar)
        .persistentSystemOverlays(showsBar ? .automatic : .hidden)
        .clip($clip, from: playback, frigate: store.watcher(of: selection))
    }

    private func phaseChanged() {
        if phase == .background {
            full?.stop()
            playback?.pause()
            together?.rest()
            talker.letGo()
        } else if phase == .active {
            if together == nil { full?.start() }
            Task { // everything has just started again
                quiet?.quieten()
                together?.quieten()
            }
        }
    }

    /// Nobody has touched it for a while.
    private func rest() {
        guard showsBar, !store.recorder.isRecording, talker.state == .off, clip == nil, playback?.state != .paused, !UIAccessibility.isVoiceOverRunning else { return }
        withAnimation(.springy) { showsBar = false }
    }

    private func leave() {
        store.recorder.stop()
        talker.letGo()
        endTogether()
        full?.stop()
        speaker.isOn = false
        isTour = false
        playback?.stop()
        makeRoom()
        UIApplication.shared.isIdleTimerDisabled = Taste.now.staysAwake
    }

    /// How far the picture moves to be in the middle of what the controls leave.
    private func lift(_ aspect: Double) -> Double {
        guard showsBar, height != .compact, below > above, room.height > 0 else { return 0 }
        let lift = (above + below - room.height) / 2
        // One that's a little too tall for that goes under what's below it, and not over its name.
        let top = (room.height - min(room.height, room.width / aspect)) / 2 + lift
        return lift + min(24, max(0, above - top))
    }

    private var viewer: some View {
        ZStack {
            if look == .glow { Glow { shown }.opacity(0.5).ignoresSafeArea() }
            TabView(selection: $selection) {
                ForEach(store.models) { model in
                    ZoomableCamera(model: model, full: full?.id == model.id ? full : nil,
                                   playback: playback?.id == model.id ? playback : nil,
                                   isCurrent: model.id == selection, lift: lift(model.aspect),
                                   onTap: { withAnimation(.springy) { showsBar.toggle() } },
                                   onDouble: { $0 == .photo ? takePhoto() : record() },
                                   onClose: onClose)
                        .tuned(model.id, flips: false)
                        .ignoresSafeArea()
                        .tag(model.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { room = $0 }
            .ignoresSafeArea()

            Group {
                if let playback { PlaybackMessage(playback: playback) }
                if let full, playback?.isActive != true { LiveProblem(stream: full) }
            }
            .frame(maxHeight: .infinity)
            .ignoresSafeArea()
            .offset(y: lift(current?.aspect ?? 16 / 9))
            .allowsHitTesting(false)

            if Taste.now.hidesAfter > 0 { TouchWatch(after: Double(Taste.now.hidesAfter), onRest: rest).allowsHitTesting(false).accessibilityHidden(true) }

            VStack(spacing: 0) {
                if showsBar, let current {
                    topBar(current)
                        .onGeometryChange(for: Double.self) { $0.frame(in: .global).maxY } action: { above = $0 }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let startedAt = store.recorder.startedAt { RecordingTime(startedAt: startedAt).padding(.top, 8) }
                Spacer()
                RecorderMessage(recorder: store.recorder).padding(.bottom, 12)
                TalkStatus(talker: talker).padding(.bottom, 12)
                if showsBar { bottom.transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
        }
    }

    private var hasStrip: Bool { store.models.count > 1 && Taste.now.showsStrip }

    private var bottom: some View {
        VStack(spacing: 0) {
            let isLookingBack = playback?.isActive == true
            if height != .compact, hasStrip || isLookingBack {
                // Live pictures don't belong next to old ones.
                ZStack {
                    if hasStrip {
                        CameraStrip(models: store.models, selection: $selection)
                            .opacity(isLookingBack ? 0 : 1)
                            .scaleEffect(isLookingBack ? 0.94 : 1)
                            .allowsHitTesting(!isLookingBack)
                            .accessibilityHidden(isLookingBack)
                    }
                    if isLookingBack, let motion = playback?.moving {
                        MotionName(motion: motion).id(motion.span.start).transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .frame(minHeight: 66)
                .padding(.bottom, 12)
                .animation(.springy, value: playback?.moving?.span.start)
                .animation(.springy, value: isLookingBack)
            }
            if let playback {
                ControlBar(playback: playback, frigate: store.watcher(of: selection), recorder: store.recorder, zoom: $zoom, canCapture: canCapture,
                           camera: current?.camera.name ?? "", picture: { shown }, details: { site?.connectionDetails }, talker: line == nil ? nil : talker,
                           onMove: moved, onLive: goLive, onPhoto: takePhoto, onRecord: record, onFloat: float, onTalk: talk)
            }
        }
        .onGeometryChange(for: Double.self) { $0.frame(in: .global).minY } action: { below = $0 }
    }

    private func topBar(_ current: CameraModel) -> some View {
        let isLookingBack = playback?.isActive == true
        return HStack(spacing: 8) {
            RoundButton(symbol: "chevron.left", label: "Back to all cameras", part: .floating, action: onClose)
            // Sideways there's only room for one line.
            let words = height == .compact ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            words {
                Text(current.camera.name).display(height == .compact ? 20 : 27).lineLimit(1).minimumScaleFactor(0.6)
                    .accessibilityIdentifier("viewer-name")
                    .contentTransition(.opacity)
                Group {
                    if let playback, isLookingBack {
                        if height == .compact { RecordedTime(playback: playback) } else { Text("Recorded").foregroundStyle(Color.quiet) }
                    } else {
                        Status(model: current, isFullQuality: full?.state == .live)
                    }
                }
                .font(.subheadline)
            }
            .padding(.leading, 4)
            Spacer(minLength: 0)
            if let playback, isLookingBack {
                PastButtons(playback: playback, hasOthers: store.models.count > 1, onStar: star, onClip: copy, onTogether: openTogether)
            }
            if canListen, full?.hasSound == true {
                RoundButton(symbol: wantsSound ? "speaker.wave.2.fill" : "speaker.slash.fill", label: "Sound", part: .floating) { wantsSound.toggle() }
                    .symbolEffect(.pulse, isActive: wantsSound && !speaker.isPlaying)
                    .accessibilityValue(!wantsSound ? "Off" : speaker.isPlaying ? "On" : "Starting")
            }
            // Last, for it to stay put while cameras with sound and without come and go
            if isTour {
                RoundButton(symbol: "pause.rectangle.fill", label: "Stay on this camera", part: .floating) { isTour = false }.foregroundStyle(theme.accent)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .padding(.top, 4)
        .modifier(Bar(edge: .top))
    }

    // MARK: Listening, and going from camera to camera

    private var canListen: Bool { phase != .background && playback?.isActive != true && together == nil }

    /// Not for cameras only passed on the way to another.
    private func findSpeaker() async {
        line = nil
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, let current, let new = site?.talkLine(for: current), await new.check(), !Task.isCancelled else { return }
        withAnimation(.snappy(duration: 0.2)) { line = new }
    }

    private func talk(_ isHeld: Bool) {
        guard isHeld else { return talker.letGo() }
        if let line { talker.hold(line) }
    }

    // MARK: Several cameras, and copies

    private func openTogether() {
        guard let playback, playback.isActive, together == nil else { return }
        let moment = playback.takenAt
        isTour = false
        moved()
        let new = Together(store, from: selection, at: moment)
        withAnimation(.easeOut(duration: 0.2)) { together = new }
        playback.stop()
    }

    private func endTogether() {
        guard let together else { return }
        together.end()
        withAnimation(.easeOut(duration: 0.2)) { self.together = nil }
        quiet = nil // its live pictures are back
    }

    /// Goes on with one camera, at the same moment.
    private func closeTogether(_ id: Int?) {
        guard let moment = together?.moment else { return }
        endTogether()
        if let id, id != selection {
            resumeAt = moment
            selection = id
        } else {
            go(to: moment)
            if playback?.isActive != true { sharpen() }
        }
    }

    private func star() {
        guard let current, let playback, playback.isActive else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Moments.shared.add(current, at: playback.takenAt, picture: playback.picture)
        store.recorder.say("Moment saved. Find it in the menu on the main screen.", symbol: "star.fill")
    }

    private func copy(_ motion: Motion) {
        store.recorder.stop()
        clip = playback?.clip(of: motion, camera: current?.camera.name ?? "Camera")
    }

    private struct TourStop: Equatable {
        let camera: Int
        let isOn: Bool
    }

    private var canTour: Bool { phase == .active && playback?.isActive != true && !store.recorder.isRecording && talker.state == .off }

    /// Waits a while, then shows the next camera with a picture.
    private func goOn() async {
        guard isTour, canTour else { return }
        if !hasCleared {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            hasCleared = true
            withAnimation(.easeOut(duration: 0.3)) { showsBar = false }
        }
        while true {
            try? await Task.sleep(for: .seconds(Taste.now.tour))
            let all = store.models
            guard !Task.isCancelled, let i = all.firstIndex(where: { $0.id == selection }) else { return }
            guard let next = (all[(i + 1)...] + all[..<i]).first(where: \.isLive) else { continue }
            return withAnimation { selection = next.id }
        }
    }

    /// The next camera shows the same moment when looking back.
    private func cameraChanged() {
        store.recorder.stop()
        talker.letGo()
        endTogether()
        let visit = Wanted.shared.take(selection), moment = visit == nil ? resumeAt : visit?.moment
        resumeAt = nil
        let old = playback
        let time = old?.isActive == true && visit == nil ? old?.position : nil
        if let visit { look(at: visit) } else if time == nil, moment == nil { zoom = BarZoom.normal }
        old?.stop()
        full?.stop()
        full = nil
        playback = current.flatMap { site?.playback(for: $0, watcher: store.watcher(of: selection)) }
        playback?.onCaughtUp = goLive
        playback?.onHeldBack = { real in
            let real = real.formatted(.number.precision(.fractionLength(0...1)))
            store.recorder.say("The NVR isn’t sending this any faster than about \(real)×.", symbol: "gauge.with.dots.needle.33percent")
        }
        guard site?.loginRejected == false else { return }
        if let playback { Task { await playback.prepare() } }
        if let time, let old, let playback {
            playback.follow(old)
            playback.play(from: time)
        } else if let moment, moment < .now - 5 {
            go(to: moment)
        } else {
            sharpen()
        }
        makeRoom()
    }

    /// Recordings come over the same connection as the live pictures, which are
    /// out of sight while looking back.
    private func makeRoom() {
        guard together == nil else { return } // it does so itself
        let site = playback?.isActive == true ? site : nil
        guard quiet !== site else { return }
        quiet?.start()
        quiet = site
        site?.quieten()
    }

    private func sharpen() {
        full?.stop()
        speaker.player.clear()
        full = current.flatMap { site?.fullStream(for: $0, player: speaker.player) }
        if site?.loginRejected == false { full?.start() }
    }

    /// The time being shown is about to change, which ends any recording.
    private func moved() {
        store.recorder.stop()
        guard full != nil else { return }
        full?.stop()
        full = nil
    }

    /// Where a link leads: the moment something happened, or live.
    private func go(to visit: Wanted.Visit) {
        let wasTogether = together != nil
        endTogether()
        look(at: visit)
        if let moment = visit.moment, moment < .now - 5 { go(to: moment) } else if wasTogether || playback?.isActive == true { goLive() }
    }

    /// Something that happened is looked at closely.
    private func look(at visit: Wanted.Visit) { zoom = visit.moment == nil ? BarZoom.normal : BarZoom.fitting(visit.length ?? 30) }

    private func go(to moment: Date) {
        guard moment < .now - 5, let playback else { return }
        moved()
        playback.settleDown()
        playback.play(at: moment)
    }

    private func float() {
        guard let current else { return }
        // Its battery would run down while nobody is looking.
        guard !current.sleeps else { return store.recorder.say("Battery cameras only stay awake while they’re open.", symbol: "battery.50percent") }
        if store.floating.camera === current { store.floating.stop() } else { store.floating.start(current) }
    }

    private func goLive() {
        store.recorder.stop()
        playback?.settleDown()
        playback?.stop()
        zoom = BarZoom.normal
        sharpen()
    }

    // MARK: Keeping things

    /// The live stream on show, the best there is.
    private var live: CameraStream? { full?.state == .live ? full : current?.isLive == true ? current?.stream : nil }

    private var canCapture: Bool {
        guard let playback, playback.isActive else { return live != nil }
        return playback.state == .playing && !playback.isScrubbing
    }

    /// The picture on the screen.
    private var shown: CVPixelBuffer? { playback?.isActive == true ? playback?.picture : live?.picture }

    private func takePhoto() {
        guard let current, let picture = shown else { return }
        store.recorder.takePhoto(picture, camera: current.camera.name, takenAt: takenAt)
    }

    private func record() {
        if store.recorder.isRecording { return store.recorder.stop() }
        guard canCapture, let current, let tape = playback?.isActive == true ? playback?.tape : live?.tape else { return }
        store.recorder.start(tape, camera: current.camera.name, takenAt: takenAt)
    }

    private var takenAt: Date { playback?.isActive == true ? playback?.takenAt ?? .now : .now }
}

/// Darkens the picture behind the controls, fading out towards the middle.
struct Shade: View {
    let from: VerticalEdge
    @Environment(\.theme) private var theme

    var body: some View {
        LinearGradient(stops: [.init(color: theme.background.opacity(0.88), location: 0),
                               .init(color: theme.background.opacity(0.7), location: 0.7),
                               .init(color: theme.background.opacity(0), location: 1)],
                       startPoint: from == .top ? .top : .bottom, endPoint: from == .top ? .bottom : .top)
            .ignoresSafeArea()
    }
}

/// Behind the controls that are over the picture.
struct Bar: ViewModifier {
    let edge: VerticalEdge

    func body(content: Content) -> some View {
        content
            .padding(.top, edge == .top ? 0 : 12)
            .padding(.bottom, edge == .top ? 12 : 4)
            .background(Shade(from: edge))
    }
}

/// All the cameras, small and live, to change between.
private struct CameraStrip: View {
    let models: [CameraModel]
    @Binding var selection: Int
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(models) { model in
                        let isShown = model.id == selection
                        Button { withAnimation(.springy) { selection = model.id } } label: {
                            theme.surface
                                .overlay {
                                    ZStack {
                                        if let still = model.still { Image(uiImage: still).resizable().saturation(0).opacity(0.6) }
                                        LiveVideo(stream: model.stream).opacity(model.isLive ? 1 : 0)
                                    }
                                    .aspectRatio(model.aspect, contentMode: .fit)
                                    .tuned(model.id)
                                }
                                .frame(width: isShown ? 98 : 78, height: isShown ? 58 : 46)
                                .clipShape(.rect(cornerRadius: isShown ? 14 : 12, style: .continuous))
                                .padding(4)
                                .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(theme.accent, lineWidth: 2.5).opacity(isShown ? 1 : 0) }
                        }
                        .buttonStyle(Press(depth: 0.92))
                        .animation(.springy, value: isShown)
                        .accessibilityLabel("Show \(model.camera.name)")
                        .accessibilityAddTraits(isShown ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .defaultScrollAnchor(.center)
            .onAppear { reader.scrollTo(selection, anchor: .center) }
            .onChange(of: selection) { withAnimation { reader.scrollTo(selection, anchor: .center) } }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RecordedTime: View {
    let playback: Playback
    var isOnPanel = false

    var body: some View {
        let text = "\(TimeText.day(playback.position, now: playback.now)) \(TimeText.time(playback.position))"
        Group {
            if isOnPanel { ClockFace(text: text) } else { Text(text).monospacedDigit() }
        }
        .accessibilityIdentifier("recorded-time")
    }
}

/// What it was that's being played back, on its colour.
private struct MotionName: View {
    let motion: Motion
    @Environment(\.theme) private var theme

    var body: some View {
        let kind = motion.known.first ?? .other
        Label(motion.seen?.name ?? motion.name, systemImage: kind.symbol)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(.black)
            .padding(.horizontal, 18)
            .frame(minHeight: 42)
            .background(theme.hue(of: kind), in: .capsule)
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("playing-motion")
    }
}

/// What's the matter with a camera, if there's something to do about it.
private struct LiveProblem: View {
    let stream: CameraStream

    var body: some View {
        if case .waiting(let failure) = stream.state, failure.brief != nil {
            Text(failure.message)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glass(.rect(cornerRadius: 22, style: .continuous))
                .padding(32)
                .accessibilityIdentifier("live-problem")
        }
    }
}

private struct PlaybackMessage: View {
    let playback: Playback

    var body: some View {
        switch playback.state {
        case .loading where !playback.isScrubbing: ProgressView().controlSize(.large).tint(.white)
        case .nothing: message("Nothing recorded at this time")
        case .failed(let failure): message(failure.message)
        default: EmptyView()
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glass(.rect(cornerRadius: 22, style: .continuous))
            .padding(32)
    }
}

private struct RecordingTime: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            HStack(spacing: 6) {
                Circle().fill(.white).frame(width: 8, height: 8)
                Text(Duration.seconds(max(0, context.date.timeIntervalSince(startedAt))), format: .time(pattern: .minuteSecond))
                    .monospacedDigit()
            }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // All one colour, as it can be partly over the picture and partly above it
        .background(.red, in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recording-time")
        .allowsHitTesting(false)
    }
}

/// What became of the last recording or photo.
struct RecorderMessage: View {
    let recorder: Recorder

    var body: some View {
        ZStack {
            if let message = recorder.message {
                Label(message, systemImage: recorder.symbol)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .glass(.rect(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 24)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
            }
        }
        .animation(.springy, value: recorder.message)
        .allowsHitTesting(false)
    }
}

private struct RecordButton: View {
    let isRecording: Bool
    let canCapture: Bool
    let size: Double
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: size * 0.055)
                RoundedRectangle(cornerRadius: isRecording ? size * 0.09 : size * 0.4, style: .continuous)
                    .fill(.red)
                    .frame(width: size * (isRecording ? 0.4 : 0.78), height: size * (isRecording ? 0.4 : 0.78))
            }
            .frame(width: size, height: size)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .animation(.springy, value: isRecording)
        }
        .buttonStyle(Press())
        .disabled(!canCapture && !isRecording)
        .accessibilityLabel(isRecording ? "Stop recording" : "Record")
    }
}

/// How fast it plays, and whether it stops for anything but motion. It's apart
/// from the other controls because they're drawn again with each picture, and an
/// open menu that's drawn again can't be tapped.
private struct SpeedMenu: View, Equatable {
    let playback: Playback
    let hasEvents: Bool
    let onMove: () -> Void

    nonisolated static func == (a: SpeedMenu, b: SpeedMenu) -> Bool { a.playback === b.playback && a.hasEvents == b.hasEvents }

    var body: some View {
        Menu {
            Picker("Speed", selection: Binding { playback.speed } set: { new in
                onMove() // it's another connection, so a recording can't go on
                playback.set(speed: new)
            }) {
                ForEach(Playback.speeds, id: \.self) { Text(Self.name(ofSpeed: $0)).tag($0) }
            }
            .pickerStyle(.inline)
            Toggle(hasEvents ? "Skip to events" : "Skip to motion", systemImage: "forward.end", isOn: Binding { playback.skipsQuiet } set: { playback.skipsQuiet = $0 })
                .disabled(playback.motion.isEmpty)
        } label: {
            HStack(spacing: 3) {
                if playback.skipsQuiet { Image(systemName: "forward.end.fill").imageScale(.small) }
                Text(Self.name(ofSpeed: playback.speed)).monospacedDigit()
            }
            .font(.subheadline.weight(.semibold))
            .pill(playback.speed == 1 && !playback.skipsQuiet ? .usual : .chosen)
        }
        .accessibilityLabel("Speed")
        .accessibilityValue(Self.name(ofSpeed: playback.speed) + (!playback.skipsQuiet ? "" : hasEvents ? ", skipping to events" : ", skipping to motion"))
    }

    private static func name(ofSpeed speed: Double) -> String { speed == 0.5 ? "½×" : "\(Int(speed))×" }
}

/// What else can be done with the moment being played back.
private struct PastButtons: View {
    let playback: Playback
    let hasOthers: Bool
    let onStar: () -> Void
    let onClip: (Motion) -> Void
    let onTogether: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if Taste.now.shows(.star) { RoundButton(symbol: "star.fill", label: "Save this moment", part: .floating, action: onStar) }
            if let motion = playback.moving, Taste.now.shows(.share) {
                RoundButton(symbol: "square.and.arrow.up", label: "Save or send", part: .floating) { onClip(motion) }
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            if hasOthers, Taste.now.shows(.together) { RoundButton(symbol: "rectangle.split.2x2.fill", label: "With other cameras", part: .floating, action: onTogether) }
        }
        .animation(.springy, value: playback.moving == nil)
    }
}

/// Photo, playback and record buttons over the timeline, with the day and a way
/// back to live.
private struct ControlBar: View {
    let playback: Playback
    let frigate: Frigate?
    let recorder: Recorder
    @Binding var zoom: Double
    let canCapture: Bool
    let camera: String
    /// What's on the screen
    let picture: () -> CVPixelBuffer?
    let details: () -> String?
    /// Set if the camera can be talked through.
    let talker: Talker?
    let onMove: () -> Void
    let onLive: () -> Void
    let onPhoto: () -> Void
    let onRecord: () -> Void
    let onFloat: () -> Void
    let onTalk: (Bool) -> Void
    @State private var picksDay = false
    @State private var showsMotion = false
    @AppStorage(BarStyle.key) private var style = BarStyle.drum
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.theme) private var theme

    /// Frigate says what happened, where a recorder only knows that something moved.
    private var hasEvents: Bool { frigate != nil }

    /// Which of them is being played back.
    private var playing: String? {
        guard playback.isActive else { return nil }
        let at = playback.position
        return playback.motion.last { $0.seen != nil && ($0.span.start - 4...$0.span.end + 4).contains(at) }?.seen?.id
    }

    var body: some View {
        Group {
            if height == .compact {
                VStack(spacing: 2) {
                    HStack(spacing: playback.isActive ? 12 : 28) {
                        HStack(spacing: 8) { day; ZoomOut(zoom: $zoom) }.frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 6) { buttons }
                        liveButton.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .padding(.horizontal, 16)
                    timeline.frame(height: 64)
                }
                .modifier(Bar(edge: .bottom))
            } else {
                VStack(spacing: 0) {
                    if let frigate { SeenStrip(playback: playback, frigate: frigate, playing: playing, onPick: open).equatable() }
                    TimePanel(light: style.isLit ? picture : nil) { clock } content: {
                        switch style.buttons {
                        case .row:
                            timeline.frame(height: style.height)
                            HStack(spacing: 0) { buttons }
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                                .animation(.springy, value: playback.isActive)
                            below
                        case .capsule:
                            timeline.frame(height: style.height)
                            capsule
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                                .animation(.springy, value: playback.isActive)
                            below
                        case .wheel:
                            wheel.animation(.springy, value: playback.isActive)
                            belowWheel
                        }
                    }
                }
            }
        }
        .onChange(of: frigate?.latest) { Task { await playback.lookAgain() } }
        .onAppear { Task { await playback.lookAgain() } } // it may have been out of sight
        .sheet(isPresented: $picksDay) {
            DayPicker(day: playback.isActive ? playback.position : playback.now, now: playback.now) { day in
                picksDay = false
                go(to: day)
            }
        }
        .sheet(isPresented: $showsMotion) {
            MotionList(playback: playback, frigate: frigate, camera: camera, day: playback.isActive ? playback.position : playback.now,
                       details: details) { motion in
                showsMotion = false
                open(motion)
            }
        }
    }

    @ViewBuilder private var clock: some View {
        if playback.isActive {
            RecordedTime(playback: playback, isOnPanel: true)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { _ in ClockFace(text: TimeText.time(playback.now), isLive: true) }
                .accessibilityIdentifier("clock")
        }
    }

    private var timeline: some View {
        let style = height == .compact ? style.sideways : style
        return TimelineView(.periodic(from: .now, by: 1)) { moment in
            PlaybackBar(bar: FootageTimeline(time: playback.isActive ? playback.position : playback.now, now: playback.now,
                                             footage: playback.footage, motion: playback.motion, line: playback.isActive ? theme.accent : .live,
                                             style: style, shelf: playback.shelf,
                                             zoom: $zoom, onDrag: drag, onRelease: go, onPick: open), style: style)
                .onChange(of: moment.date) {
                    // The filmstrip goes on with what's live.
                    if style == .filmstrip, !playback.isActive, let picture = picture() { playback.shelf.keep(picture, from: playback.now) }
                }
        }
    }

    /// The day, the events and the way back to live
    private var below: some View {
        HStack(spacing: 8) {
            day
            ZoomOut(zoom: $zoom)
            Spacer(minLength: 0)
            liveButton
        }
        .animation(.settle, value: BarZoom.isClose(zoom))
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    // MARK: As one piece

    @ViewBuilder private var capsule: some View {
        if playback.isActive {
            HStack(spacing: 7) {
                if taste.shows(.photo) { RoundButton(symbol: "camera.fill", label: "Take photo", size: 46, action: onPhoto).disabled(!canCapture) }
                ButtonCapsule {
                    if taste.shows(.events) { skip("backward.end.fill", hasEvents ? "Previous event" : "Previous motion", isNext: false, part: .bare) }
                    gap
                    if taste.shows(.skips) {
                        back(44, part: .bare)
                        gap
                    }
                    CapsulePlay(symbol: isPaused ? "play.fill" : "pause.fill", label: isPaused ? "Play" : "Pause", action: playOrPause)
                    gap
                    if taste.shows(.skips) {
                        forward(44, part: .bare)
                        gap
                    }
                    if taste.shows(.events) { skip("forward.end.fill", hasEvents ? "Next event" : "Next motion", isNext: true, part: .bare) }
                }
                if showsRecord { RecordButton(isRecording: recorder.isRecording, canCapture: canCapture, size: 46, action: onRecord) }
            }
        } else {
            ButtonCapsule(height: 70) {
                beside {
                    if taste.shows(.photo) { RoundButton(symbol: "camera.fill", label: "Take photo", size: 50, part: .bare, action: onPhoto).disabled(!canCapture) }
                    if !isBare, taste.shows(.replay) { replay(50, part: .bare) }
                }
                if showsRecord { RecordButton(isRecording: recorder.isRecording, canCapture: canCapture, size: 58, action: onRecord) }
                beside {
                    if isBare, taste.shows(.replay) { replay(50, part: .bare) }
                    if let talker, taste.shows(.talk) { TalkButton(talker: talker, size: 50, part: .bare, onHold: onTalk) }
                    if hasFloat { float(50, part: .bare) }
                }
            }
        }
    }

    // MARK: Around the dial

    /// What goes on its right while it's live: whichever two there are.
    private enum Extra { case float, talk, events, day }

    private var extras: [Extra] {
        var all: [Extra] = []
        if hasFloat { all.append(.float) }
        if talker != nil, taste.shows(.talk) { all.append(.talk) }
        return Array((all + [.events, .day]).prefix(2))
    }

    private var wheel: some View {
        DialPanel { timeline } hub: { size in
            if playback.isActive {
                HubPlay(symbol: isPaused ? "play.fill" : "pause.fill", label: isPaused ? "Play" : "Pause", size: size, action: playOrPause)
            } else if showsRecord {
                RecordButton(isRecording: recorder.isRecording, canCapture: canCapture, size: size, action: onRecord)
            } else {
                HubPlay(symbol: "gobackward", label: "Replay", size: size) { go(to: playback.now - Double(taste.replay)) }
            }
        } corner: { place in
            if playback.isActive {
                switch place {
                case .upperLeft: if taste.shows(.events) { skip("backward.end.fill", hasEvents ? "Previous event" : "Previous motion", isNext: false, size: 52) }
                case .upperRight: if taste.shows(.events) { skip("forward.end.fill", hasEvents ? "Next event" : "Next motion", isNext: true, size: 52) }
                case .lowerLeft: if taste.shows(.skips) { back(52) }
                case .lowerRight: if taste.shows(.skips) { forward(52) }
                }
            } else {
                switch place {
                case .upperLeft: if taste.shows(.photo) { RoundButton(symbol: "camera.fill", label: "Take photo", size: 52, action: onPhoto).disabled(!canCapture) }
                case .lowerLeft: if taste.shows(.replay) { replay(52) }
                case .upperRight: extra(extras[0])
                case .lowerRight: extra(extras[1])
                }
            }
        }
        .overlay(alignment: .leading) { ZoomOut(zoom: $zoom).padding(.leading, 12) }
        .animation(.settle, value: BarZoom.isClose(zoom))
    }

    @ViewBuilder private func extra(_ which: Extra) -> some View {
        switch which {
        case .float: float(52)
        case .talk: if let talker { TalkButton(talker: talker, size: 52, onHold: onTalk) }
        case .events: RoundButton(symbol: eventsSymbol, label: hasEvents ? "Events" : "Motion", size: 52) { showsMotion = true }
        case .day: RoundButton(symbol: "calendar", label: "Today", size: 52) { picksDay = true }.accessibilityIdentifier("day")
        }
    }

    private var belowWheel: some View {
        HStack(spacing: 7) {
            if playback.isActive {
                if taste.shows(.photo) {
                    Button(action: onPhoto) { Image(systemName: "camera.fill").pill() }
                        .buttonStyle(Press(depth: 0.92))
                        .font(.subheadline.weight(.semibold))
                        .disabled(!canCapture)
                        .accessibilityLabel("Take photo")
                }
                days(isPlain: true)
                Spacer(minLength: 0)
                if showsRecord { RecordButton(isRecording: recorder.isRecording, canCapture: canCapture, size: 40, action: onRecord) }
                Spacer(minLength: 0)
            } else {
                days(isPlain: false, without: extras)
                Spacer(minLength: 0)
            }
            liveButton
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    /// Sideways they're smaller, over the picture.
    private var isSmall: Bool { height == .compact }

    @ViewBuilder private var buttons: some View {
        if playback.isActive { pastButtons } else { liveButtons }
    }

    /// Recording is in the middle, with the rest shared out on either side.
    @ViewBuilder private var liveButtons: some View {
        let size = isSmall ? 44.0 : 52.0
        beside {
            if taste.shows(.photo) { RoundButton(symbol: "camera.fill", label: "Take photo", size: size, action: onPhoto).disabled(!canCapture) }
            if !isBare, taste.shows(.replay) { replay(size) }
        }
        if showsRecord { RecordButton(isRecording: recorder.isRecording, canCapture: canCapture, size: isSmall ? 44 : 74, action: onRecord) }
        beside {
            if isBare, taste.shows(.replay) { replay(size) }
            if let talker, taste.shows(.talk) { TalkButton(talker: talker, size: size, onHold: onTalk) }
            if hasFloat { float(size) }
        }
    }

    private func float(_ size: Double, part: ButtonPart = .usual) -> some View {
        RoundButton(symbol: "pip.enter", label: "Floating picture", size: size, part: part, action: onFloat).disabled(!canCapture)
    }

    /// Neither a microphone nor a floating picture to go on the other side.
    private var isBare: Bool { (talker == nil || !taste.shows(.talk)) && !hasFloat }
    private var hasFloat: Bool { FloatingPicture.isPossible && taste.shows(.float) }
    /// There has to be a way to stop one, too.
    private var showsRecord: Bool { taste.shows(.record) || recorder.isRecording }
    private var taste: Taste { Taste.now }

    private func replay(_ size: Double, part: ButtonPart = .usual) -> some View {
        RoundButton(symbol: "gobackward.\(taste.replay)", label: "Replay the last \(taste.replay) seconds", size: size, part: part) { go(to: playback.now - Double(taste.replay)) }
    }

    @ViewBuilder private func beside<Buttons: View>(@ViewBuilder _ buttons: () -> Buttons) -> some View {
        if isSmall { buttons() } else { Evenly { buttons() }.frame(maxWidth: .infinity) }
    }

    @ViewBuilder private var pastButtons: some View {
        let size = 44.0
        if taste.shows(.photo) {
            RoundButton(symbol: "camera.fill", label: "Take photo", size: size, part: .quiet, action: onPhoto).disabled(!canCapture)
        }
        gap
        if taste.shows(.events) {
            skip("backward.end.fill", hasEvents ? "Previous event" : "Previous motion", isNext: false)
            gap
        }
        if taste.shows(.skips) {
            back(size)
            gap
        }
        RoundButton(symbol: isPaused ? "play.fill" : "pause.fill", label: isPaused ? "Play" : "Pause", size: isSmall ? 44 : 74, part: .main, action: playOrPause)
        gap
        if taste.shows(.skips) {
            forward(size)
            gap
        }
        if taste.shows(.events) {
            skip("forward.end.fill", hasEvents ? "Next event" : "Next motion", isNext: true)
            gap
        }
        if showsRecord { RecordButton(isRecording: recorder.isRecording, canCapture: canCapture, size: 40, action: onRecord) }
    }

    private var isPaused: Bool { ![.loading, .playing].contains(playback.state) }

    private func playOrPause() {
        if isPaused { return playback.resume() }
        recorder.stop()
        playback.pause()
    }

    private func back(_ size: Double, part: ButtonPart = .usual) -> some View {
        RoundButton(symbol: "gobackward.\(taste.back)", label: "Back \(taste.back) seconds", size: size, part: part) { go(to: playback.position - Double(taste.back)) }
    }

    private func forward(_ size: Double, part: ButtonPart = .usual) -> some View {
        RoundButton(symbol: "goforward.\(taste.forward)", label: "Forward \(taste.forward) seconds", size: size, part: part) { go(to: playback.position + Double(taste.forward)) }
    }

    @ViewBuilder private var gap: some View { if !isSmall { Spacer(minLength: 0) } }

    private func skip(_ symbol: String, _ label: String, isNext: Bool, size: Double = 44, part: ButtonPart = .usual) -> some View {
        let time = playback.motion(isNext)
        return RoundButton(symbol: symbol, label: label, size: size, part: part) { if let time { go(to: time) } }.disabled(time == nil)
    }

    private var eventsSymbol: String {
        !playback.chosen.isEmpty ? "line.3.horizontal.decrease" : hasEvents ? "person.crop.rectangle.stack" : "figure.walk.motion"
    }

    // Sideways, there's only room for pictures.
    private var day: some View { days(isPlain: isSmall) }

    /// The way to another day, and to the list of events. `isPlain` leaves out the words.
    private func days(isPlain: Bool, without hidden: [Extra] = []) -> some View {
        HStack(spacing: 8) {
            if !hidden.contains(.day) {
                Button { picksDay = true } label: {
                    // Looking back, the day is with the time already.
                    let label = Label(playback.isActive ? TimeText.day(playback.position, now: playback.now) : "Today", systemImage: "calendar")
                    if playback.isActive || isPlain { label.labelStyle(.iconOnly).pill() } else { label.pill() }
                }
                .accessibilityIdentifier("day")
            }
            if !hidden.contains(.events) {
                Button { showsMotion = true } label: {
                    let isPicky = !playback.chosen.isEmpty
                    let label = Label(hasEvents ? "Events" : "Motion", systemImage: eventsSymbol)
                    Group { if isPlain { label.labelStyle(.iconOnly) } else { label } }.pill(isPicky ? .chosen : .usual)
                }
                .accessibilityValue(playback.chosen.isEmpty ? "" : "Only some kinds")
            }
        }
        .buttonStyle(Press(depth: 0.92))
        .font(.subheadline.weight(.semibold))
        .fixedSize()
    }

    @ViewBuilder private var liveButton: some View {
        if playback.isActive {
            HStack(spacing: 8) {
                if taste.shows(.speed) { SpeedMenu(playback: playback, hasEvents: hasEvents, onMove: onMove).equatable() }
                Button(action: onLive) { Text("Go live").pill(.live) }
                    .buttonStyle(Press(depth: 0.92))
                    .font(.subheadline.weight(.bold))
            }
            .fixedSize()
        } else if !BarZoom.isClose(zoom) {
            Text(style == .dial && !isSmall ? "Turn to look back" : "Drag to look back").font(.subheadline).lineLimit(1).minimumScaleFactor(0.6).foregroundStyle(Color.quiet)
        }
    }

    private func drag(_ time: Date) {
        onMove()
        playback.scrub(to: time)
    }

    /// From a little before, to see how it began.
    private func open(_ motion: Motion) {
        zoom = BarZoom.fitting(motion.span.end.timeIntervalSince(motion.span.start))
        go(to: motion.span.start - Double(taste.leadIn))
    }

    private func go(to time: Date) {
        if playback.now.timeIntervalSince(time) < 5 {
            if playback.isActive { onLive() }
            return
        }
        onMove()
        playback.play(from: time)
    }
}

/// The same space before, between and after.
private struct Evenly: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let least: CGFloat = sizes.map(\.width).reduce(0, +)
        return CGSize(width: max(least, proposal.width ?? least), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let used: CGFloat = sizes.map(\.width).reduce(0, +)
        let gap = max(0, bounds.width - used) / CGFloat(subviews.count + 1)
        var x = bounds.minX + gap
        for (view, size) in zip(subviews, sizes) {
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            x += size.width + gap
        }
    }
}

/// Picks a day and time to jump to.
struct DayPicker: View {
    @State var day: Date
    let now: Date
    let onPick: (Date) -> Void

    var body: some View {
        NavigationStack {
            DatePicker("Day", selection: $day, in: (now - (TimelineScroller.daysBack - 1) * 86400)...now)
                .datePickerStyle(.graphical)
                .environment(\.timeZone, NVRTime.zone)
                .environment(\.calendar, NVRTime.calendar)
                .padding(.horizontal)
                .navigationTitle("Go to")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Play") { onPick(day) } }
                }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}
