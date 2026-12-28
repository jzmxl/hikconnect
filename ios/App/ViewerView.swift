import SwiftUI

/// One camera at a time, full screen. It shows the small stream at once, then
/// swaps in the full-quality one when that's ready. Dragging the timeline goes
/// back through what the NVR recorded.
struct ViewerView: View {
    let store: Store
    @Binding var selection: Int
    let onClose: () -> Void

    @State private var full: CameraStream?
    @State private var playback: Playback?
    @State private var showsBar = true
    @Environment(\.scenePhase) private var phase

    private var current: CameraModel? { store.models.first { $0.id == selection } }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(store.models) { model in
                    ZoomableCamera(model: model, full: full?.channel == model.id ? full : nil,
                                   playback: playback?.channel == model.id ? playback : nil,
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

            VStack(spacing: 0) {
                if showsBar, let current { topBar(current) }
                if let startedAt = store.recorder.startedAt { RecordingTime(startedAt: startedAt).padding(.top, 8) }
                Spacer()
                RecorderMessage(recorder: store.recorder).padding(.bottom, 12)
                if showsBar, let playback {
                    ControlBar(playback: playback, recorder: store.recorder, canCapture: canCapture,
                               onMove: moved, onLive: goLive, onPhoto: takePhoto, onRecord: record)
                }
            }
        }
        .statusBarHidden(!showsBar)
        .persistentSystemOverlays(showsBar ? .automatic : .hidden)
        .onChange(of: selection, initial: true) { cameraChanged() }
        .onChange(of: phase) {
            if phase == .background {
                full?.stop()
                playback?.pause()
            } else if phase == .active {
                full?.start()
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear {
            store.recorder.stop()
            full?.stop()
            playback?.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func topBar(_ current: CameraModel) -> some View {
        HStack(spacing: 4) {
            Button(action: onClose) {
                Image(systemName: "chevron.left").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Back to all cameras")
            Text(current.camera.name).font(.headline).lineLimit(1).accessibilityIdentifier("viewer-name")
            Spacer()
            Group {
                if let playback, playback.isActive {
                    RecordedTime(playback: playback)
                } else {
                    Status(model: current, isFullQuality: full?.state == .live)
                }
            }
            .font(.subheadline)
        }
        .padding(.leading, 4)
        .padding(.trailing, 16)
        .background(Color.black.opacity(0.72).ignoresSafeArea())
    }

    /// The next camera shows the same moment when looking back.
    private func cameraChanged() {
        store.recorder.stop()
        let time = playback?.isActive == true ? playback?.position : nil
        playback?.stop()
        full?.stop()
        full = nil
        playback = current.flatMap(store.playback)
        playback?.onCaughtUp = goLive
        guard !store.loginRejected else { return }
        if let playback { Task { await playback.prepare() } }
        if let time {
            playback?.play(from: time)
        } else {
            sharpen()
        }
    }

    private func sharpen() {
        full?.stop()
        full = current.flatMap(store.fullStream)
        if !store.loginRejected { full?.start() }
    }

    /// The time being shown is about to change, which ends any recording.
    private func moved() {
        store.recorder.stop()
        guard full != nil else { return }
        full?.stop()
        full = nil
    }

    private func goLive() {
        store.recorder.stop()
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

    private func takePhoto() {
        guard let current, let picture = playback?.isActive == true ? playback?.picture : live?.picture else { return }
        store.recorder.takePhoto(picture, camera: current.camera.name, takenAt: takenAt)
    }

    private func record() {
        if store.recorder.isRecording { return store.recorder.stop() }
        guard canCapture, let current, let tape = playback?.isActive == true ? playback?.tape : live?.tape else { return }
        store.recorder.start(tape, camera: current.camera.name, takenAt: takenAt)
    }

    private var takenAt: Date { playback?.isActive == true ? playback?.takenAt ?? .now : .now }
}

private struct RecordedTime: View {
    let playback: Playback

    var body: some View {
        Text("\(TimeText.day(playback.position, now: playback.now)) \(TimeText.time(playback.position))")
            .monospacedDigit()
            .accessibilityIdentifier("recorded-time")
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
            .background(Color.black.opacity(0.72), in: .rect(cornerRadius: 10))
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

    var body: some View {
        if let message = recorder.message {
            Text(message)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(white: 0.16), in: .rect(cornerRadius: 18))
                .padding(.horizontal, 24)
                .allowsHitTesting(false)
        }
    }
}

/// Photo, playback and record buttons over the timeline, with the day and a way
/// back to live.
private struct ControlBar: View {
    let playback: Playback
    let recorder: Recorder
    let canCapture: Bool
    let onMove: () -> Void
    let onLive: () -> Void
    let onPhoto: () -> Void
    let onRecord: () -> Void
    @State private var picksDay = false
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        VStack(spacing: 2) {
            if height == .compact {
                HStack(spacing: 28) {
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
                                footage: playback.footage, onDrag: drag, onRelease: go)
            }
            .frame(height: 64)
        }
        .padding(.bottom, 4)
        .background(Color.black.opacity(0.72).ignoresSafeArea())
        .sheet(isPresented: $picksDay) {
            DayPicker(day: playback.isActive ? playback.position : playback.now, now: playback.now) { day in
                picksDay = false
                go(to: day)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        button("camera", "Take photo", action: onPhoto).disabled(!canCapture)
        if height != .compact { Spacer() }
        if playback.isActive {
            let isPaused = ![.loading, .playing].contains(playback.state)
            button("gobackward.10", "Back 10 seconds") { go(to: playback.position - 10) }
            button(isPaused ? "play.fill" : "pause.fill", isPaused ? "Play" : "Pause") {
                if isPaused { return playback.resume() }
                recorder.stop()
                playback.pause()
            }
            button("goforward.10", "Forward 10 seconds") { go(to: playback.position + 10) }
            if height != .compact { Spacer() }
        }
        Button(action: onRecord) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 2.5).frame(width: 34, height: 34)
                RoundedRectangle(cornerRadius: recorder.isRecording ? 3 : 12)
                    .fill(.red)
                    .frame(width: recorder.isRecording ? 14 : 24, height: recorder.isRecording ? 14 : 24)
            }
            .frame(width: 48, height: 44)
            .opacity(canCapture || recorder.isRecording ? 1 : 0.35)
        }
        .disabled(!canCapture && !recorder.isRecording)
        .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Record")
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.title2).frame(width: 48, height: 44) }
            .accessibilityLabel(label)
    }

    private var day: some View {
        Button { picksDay = true } label: {
            Label(playback.isActive ? TimeText.day(playback.position, now: playback.now) : "Today", systemImage: "calendar")
                .frame(minHeight: 44)
        }
        .font(.subheadline)
        .accessibilityIdentifier("day")
    }

    @ViewBuilder private var liveButton: some View {
        if playback.isActive {
            Button("Go live", action: onLive).font(.subheadline).frame(minHeight: 44)
        } else {
            Text("Drag to look back").font(.subheadline).foregroundStyle(Color(white: 0.62))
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
private struct DayPicker: View {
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
