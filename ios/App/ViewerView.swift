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

            if showsBar, let current {
                VStack(spacing: 0) {
                    topBar(current)
                    Spacer()
                    if let playback { PlaybackBar(playback: playback, onStart: goBack, onLive: goLive) }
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

    private func goBack() {
        full?.stop()
        full = nil
    }

    private func goLive() {
        playback?.stop()
        sharpen()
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

/// The timeline, with the day, play or pause, and a way back to live.
private struct PlaybackBar: View {
    let playback: Playback
    let onStart: () -> Void
    let onLive: () -> Void
    @State private var picksDay = false

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Button { picksDay = true } label: {
                    Label(playback.isActive ? TimeText.day(playback.position, now: playback.now) : "Today", systemImage: "calendar")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("day")
                .frame(maxWidth: .infinity, alignment: .leading)

                if playback.isActive {
                    let isPaused = ![.loading, .playing].contains(playback.state)
                    Button { isPaused ? playback.resume() : playback.pause() } label: {
                        Image(systemName: isPaused ? "play.fill" : "pause.fill").font(.title2).frame(width: 56, height: 44)
                    }
                    .accessibilityLabel(isPaused ? "Play" : "Pause")
                }

                Group {
                    if playback.isActive {
                        Button("Go live", action: onLive).frame(minHeight: 44)
                    } else {
                        Text("Drag to look back").foregroundStyle(Color(white: 0.62))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.subheadline)
            .padding(.horizontal, 16)

            TimelineView(.periodic(from: .now, by: 1)) { _ in
                FootageTimeline(time: playback.isActive ? playback.position : playback.now, now: playback.now,
                                footage: playback.footage, onDrag: drag, onRelease: release)
            }
            .frame(height: 64)
        }
        .padding(.bottom, 4)
        .background(Color.black.opacity(0.72).ignoresSafeArea())
        .sheet(isPresented: $picksDay) {
            DayPicker(day: playback.isActive ? playback.position : playback.now, now: playback.now) { day in
                picksDay = false
                release(day)
            }
        }
    }

    private func drag(_ time: Date) {
        if !playback.isActive { onStart() }
        playback.scrub(to: time)
    }

    private func release(_ time: Date) {
        if playback.now.timeIntervalSince(time) < 5 { return onLive() }
        if !playback.isActive { onStart() }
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
