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
    @State private var talker = Talker()
    /// The way to this camera's speaker, once it's known to have one.
    @State private var line: TalkLine?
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
            theme.background.ignoresSafeArea()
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

    private func leave() {
        store.recorder.stop()
        talker.letGo()
        endTogether()
        full?.stop()
        speaker.isOn = false
        isTour = false
        playback?.stop()
        makeRoom()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private var viewer: some View {
        ZStack {
            if look == .glow { Glow { shown }.opacity(0.5).ignoresSafeArea() }
            TabView(selection: $selection) {
                ForEach(store.models) { model in
                    ZoomableCamera(model: model, full: full?.id == model.id ? full : nil,
                                   playback: playback?.id == model.id ? playback : nil,
                                   isCurrent: model.id == selection,
                                   onTap: { withAnimation(.easeOut(duration: 0.15)) { showsBar.toggle() } },
                                   onClose: onClose)
                        .ignoresSafeArea()
                        .tag(model.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if let playback { PlaybackMessage(playback: playback).allowsHitTesting(false) }
            if let full, playback?.isActive != true { LiveProblem(stream: full).allowsHitTesting(false) }

            VStack(spacing: 0) {
                if showsBar, let current { topBar(current) }
                if let startedAt = store.recorder.startedAt { RecordingTime(startedAt: startedAt).padding(.top, 8) }
                Spacer()
                RecorderMessage(recorder: store.recorder).padding(.bottom, 12)
                TalkStatus(talker: talker).padding(.bottom, 12)
                if showsBar {
                    if height != .compact {
                        // Live pictures don't belong next to old ones.
                        let isLookingBack = playback?.isActive == true
                        ZStack {
                            if store.models.count > 1 {
                                CameraStrip(models: store.models, selection: $selection)
                                    .opacity(isLookingBack ? 0 : 1)
                                    .allowsHitTesting(!isLookingBack)
                                    .accessibilityHidden(isLookingBack)
                            }
                            if isLookingBack, let playback {
                                PastButtons(playback: playback, hasOthers: store.models.count > 1, onClip: copy, onTogether: openTogether)
                            }
                        }
                    }
                    if let playback {
                        ControlBar(playback: playback, frigate: store.watcher(of: selection), recorder: store.recorder, canCapture: canCapture,
                                   camera: current?.camera.name ?? "", details: { site?.connectionDetails }, talker: line == nil ? nil : talker,
                                   onMove: moved, onLive: goLive, onPhoto: takePhoto, onRecord: record, onFloat: float, onTalk: talk)
                    }
                }
            }
        }
    }

    private func topBar(_ current: CameraModel) -> some View {
        HStack(spacing: 4) {
            Button(action: onClose) {
                Image(systemName: "chevron.left").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Back to all cameras")
            Text(current.camera.name).font(.wide(.headline)).lineLimit(1).accessibilityIdentifier("viewer-name")
            Spacer()
            if height == .compact, let playback, playback.isActive {
                PastButtons(playback: playback, hasOthers: store.models.count > 1, isSmall: true, onClip: copy, onTogether: openTogether)
            }
            Group {
                if let playback, playback.isActive {
                    RecordedTime(playback: playback)
                } else {
                    Status(model: current, isFullQuality: full?.state == .live)
                }
            }
            .font(.subheadline)
            if isTour {
                Button { isTour = false } label: {
                    Image(systemName: "pause.rectangle").font(.title3).foregroundStyle(theme.accent).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Stay on this camera")
            }
            if canListen, full?.hasSound == true {
                Button { wantsSound.toggle() } label: {
                    Image(systemName: wantsSound ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.body)
                        .symbolEffect(.pulse, isActive: wantsSound && !speaker.isPlaying)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Sound")
                .accessibilityValue(!wantsSound ? "Off" : speaker.isPlaying ? "On" : "Starting")
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, isTour || (canListen && full?.hasSound == true) ? 6 : 16)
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
            try? await Task.sleep(for: .seconds(10))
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
        if let moment = visit.moment, moment < .now - 5 { go(to: moment) } else if wasTogether || playback?.isActive == true { goLive() }
    }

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
private struct Shade: View {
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

/// What the controls at the top or bottom are on.
struct Bar: ViewModifier {
    let edge: VerticalEdge
    @Environment(\.look) private var look

    func body(content: Content) -> some View {
        if look == .glow {
            let shape = RoundedRectangle(cornerRadius: edge == .top ? 26 : 30, style: .continuous)
            content
                .padding(.vertical, edge == .top ? 4 : 8)
                .clipShape(shape)
                .glass(shape)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
        } else {
            content
                .padding(.top, edge == .top ? 0 : 12)
                .padding(.bottom, edge == .top ? 12 : 4)
                .background(Shade(from: edge))
        }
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
                HStack(spacing: 8) {
                    ForEach(models) { model in
                        let isShown = model.id == selection
                        Button { withAnimation { selection = model.id } } label: {
                            theme.surface
                                .overlay {
                                    ZStack {
                                        if let still = model.still { Image(uiImage: still).resizable().saturation(0).opacity(0.6) }
                                        LiveVideo(stream: model.stream).opacity(model.isLive ? 1 : 0)
                                    }
                                    .aspectRatio(model.aspect, contentMode: .fit)
                                }
                                .frame(width: 84, height: 50)
                                .clipShape(.rect(cornerRadius: 8))
                                .padding(3)
                                .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(isShown ? theme.accent : .clear, lineWidth: 2) }
                        }
                        .buttonStyle(.plain)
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

    var body: some View {
        Text("\(TimeText.day(playback.position, now: playback.now)) \(TimeText.time(playback.position))")
            .monospacedDigit()
            .accessibilityIdentifier("recorded-time")
    }
}

/// What's the matter with a camera, if there's something to do about it.
private struct LiveProblem: View {
    let stream: CameraStream
    @Environment(\.theme) private var theme

    var body: some View {
        if case .waiting(let failure) = stream.state, failure.brief != nil {
            Text(failure.message)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(theme.surface, in: .rect(cornerRadius: 18))
                .padding(32)
                .accessibilityIdentifier("live-problem")
        }
    }
}

private struct PlaybackMessage: View {
    let playback: Playback
    @Environment(\.theme) private var theme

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
            .background(theme.surface, in: .rect(cornerRadius: 18))
            .padding(32)
    }
}

private struct RecordingTime: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 9, height: 9)
                Text(Duration.seconds(max(0, context.date.timeIntervalSince(startedAt))), format: .time(pattern: .minuteSecond))
                    .monospacedDigit()
            }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.72), in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recording-time")
        .allowsHitTesting(false)
    }
}

/// What became of the last recording or photo.
struct RecorderMessage: View {
    let recorder: Recorder
    @Environment(\.theme) private var theme

    var body: some View {
        if let message = recorder.message {
            Label(message, systemImage: recorder.symbol)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(theme.surface, in: .rect(cornerRadius: 18))
                .padding(.horizontal, 24)
                .allowsHitTesting(false)
        }
    }
}

struct BarButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: symbol).font(.title2).frame(width: 48, height: 44) }
            .accessibilityLabel(label)
    }
}

private struct RecordButton: View {
    let isRecording: Bool
    let canCapture: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 2.5).frame(width: 34, height: 34)
                RoundedRectangle(cornerRadius: isRecording ? 3 : 12)
                    .fill(.red)
                    .frame(width: isRecording ? 14 : 24, height: isRecording ? 14 : 24)
            }
            .frame(width: 48, height: 44)
            .opacity(canCapture || isRecording ? 1 : 0.35)
        }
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
    @Environment(\.theme) private var theme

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
            .foregroundStyle(playback.speed == 1 && !playback.skipsQuiet ? .white : theme.accent)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(.white.opacity(0.14), in: .capsule)
            .frame(minHeight: 44)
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
    var isSmall = false
    let onClip: (Motion) -> Void
    let onTogether: () -> Void

    var body: some View {
        HStack(spacing: isSmall ? 0 : 10) {
            if let motion = playback.moving {
                button("Save or send", "square.and.arrow.up") { onClip(motion) }.transition(.opacity)
            }
            if hasOthers { button("With other cameras", "rectangle.split.2x2", action: onTogether) }
        }
        .animation(.easeOut(duration: 0.2), value: playback.moving == nil)
    }

    @ViewBuilder private func button(_ text: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        if isSmall {
            Button(action: action) { Image(systemName: symbol).font(.body).frame(width: 44, height: 44) }.accessibilityLabel(text)
        } else {
            Button(action: action) {
                Label(text, systemImage: symbol)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(.black.opacity(0.6), in: .capsule)
                    .overlay { Capsule().strokeBorder(.white.opacity(0.16)) }
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Photo, playback and record buttons over the timeline, with the day and a way
/// back to live.
private struct ControlBar: View {
    let playback: Playback
    let frigate: Frigate?
    let recorder: Recorder
    let canCapture: Bool
    let camera: String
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
        VStack(spacing: 2) {
            if let frigate, height != .compact { SeenStrip(playback: playback, frigate: frigate, playing: playing, onPick: go).equatable() }
            if height == .compact {
                HStack(spacing: playback.isActive ? 12 : 28) {
                    day.frame(maxWidth: .infinity, alignment: .leading)
                    buttons
                    liveButton.frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.horizontal, 16)
            } else {
                HStack { buttons }.padding(.horizontal, 16).padding(.top, 6)
                HStack {
                    day
                    Spacer()
                    liveButton
                }
                .padding(.horizontal, 16)
            }

            TimelineView(.periodic(from: .now, by: 1)) { _ in
                FootageTimeline(time: playback.isActive ? playback.position : playback.now, now: playback.now,
                                footage: playback.footage, motion: playback.motion, theme: theme,
                                onDrag: drag, onRelease: go)
            }
            .frame(height: 64)
        }
        .modifier(Bar(edge: .bottom))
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
                       details: details) { time in
                showsMotion = false
                go(to: time)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        BarButton(symbol: "camera", label: "Take photo", action: onPhoto).disabled(!canCapture)
        if height != .compact { Spacer() }
        if playback.isActive {
            let isPaused = ![.loading, .playing].contains(playback.state)
            skip("backward.end.fill", hasEvents ? "Previous event" : "Previous motion", isNext: false)
            BarButton(symbol: "gobackward.10", label: "Back 10 seconds") { go(to: playback.position - 10) }
            BarButton(symbol: isPaused ? "play.fill" : "pause.fill", label: isPaused ? "Play" : "Pause") {
                if isPaused { return playback.resume() }
                recorder.stop()
                playback.pause()
            }
            BarButton(symbol: "goforward.10", label: "Forward 10 seconds") { go(to: playback.position + 10) }
            skip("forward.end.fill", hasEvents ? "Next event" : "Next motion", isNext: true)
        } else {
            BarButton(symbol: "gobackward.30", label: "Replay the last 30 seconds") { go(to: playback.now - 30) }
            if FloatingPicture.isPossible {
                if height != .compact { Spacer() }
                BarButton(symbol: "pip.enter", label: "Floating picture", action: onFloat).disabled(!canCapture)
            }
            if let talker {
                if height != .compact { Spacer() }
                TalkButton(talker: talker, onHold: onTalk)
            }
        }
        if height != .compact { Spacer() }
        RecordButton(isRecording: recorder.isRecording, canCapture: canCapture, action: onRecord)
    }

    private func skip(_ symbol: String, _ label: String, isNext: Bool) -> some View {
        let time = playback.motion(isNext)
        return Button { if let time { go(to: time) } } label: { Image(systemName: symbol).font(.body).frame(width: 36, height: 44) }
            .accessibilityLabel(label)
            .disabled(time == nil)
    }

    private var day: some View {
        HStack(spacing: 20) {
            Button { picksDay = true } label: {
                Label(playback.isActive ? TimeText.day(playback.position, now: playback.now) : "Today", systemImage: "calendar")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("day")
            Button { showsMotion = true } label: {
                // Sideways, there's only room for its picture.
                let symbol = !playback.chosen.isEmpty ? "line.3.horizontal.decrease.circle.fill" : hasEvents ? "person.crop.rectangle.stack" : "figure.walk.motion"
                let label = Label(hasEvents ? "Events" : "Motion", systemImage: symbol).frame(minWidth: 30, minHeight: 44)
                if height == .compact { label.labelStyle(.iconOnly) } else { label }
            }
            .accessibilityValue(playback.chosen.isEmpty ? "" : "Only some kinds")
        }
        .font(.subheadline)
        .lineLimit(1)
        .fixedSize()
    }

    @ViewBuilder private var liveButton: some View {
        if playback.isActive {
            HStack(spacing: 14) {
                SpeedMenu(playback: playback, hasEvents: hasEvents, onMove: onMove).equatable()
                Button("Go live", action: onLive).font(.subheadline.weight(.semibold)).foregroundStyle(theme.accent).frame(minHeight: 44)
            }
            .fixedSize()
        } else {
            Text("Drag to look back").font(.subheadline).foregroundStyle(Color.quiet)
        }
    }

    private func drag(_ time: Date) {
        onMove()
        playback.scrub(to: time)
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
