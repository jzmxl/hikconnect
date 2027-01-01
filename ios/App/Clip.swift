import AVKit
import Observation
import SwiftUI

/// Copies one stretch of a recording into a file. Everything happens on its queue.
private final class Copier: @unchecked Sendable {
    private let queue = DispatchQueue(label: "copying", qos: .userInitiated)
    private let source: FootageSource, channel: Int
    /// A little more than what's kept, so it's clear when that has all come.
    private let asked: Footage
    private let onProgress: (Double) -> Void
    private var onEnd: ((Result<URL, StreamFailure>) -> Void)?
    private var gauge: CopyGauge
    private var feed: ReplayFeed?
    private var file: VideoFile?
    private var timer: DispatchSourceTimer?
    private var heardAt = Date.now, toldAt = Date.distantPast

    init(_ source: FootageSource, channel: Int, span: Footage, now: Date, onProgress: @escaping (Double) -> Void,
         onEnd: @escaping (Result<URL, StreamFailure>) -> Void) {
        (self.source, self.channel, self.onProgress, self.onEnd) = (source, channel, onProgress, onEnd)
        asked = Footage(start: span.start, end: max(span.end, min(now, span.end + 3)))
        gauge = CopyGauge(span: span)
    }

    func start() {
        queue.async { [self] in
            guard onEnd != nil else { return }
            let feed = source.replay(channel: channel, span: asked, quality: .full, speed: .infinity, queue: queue,
                                     onEvent: { [weak self] in self?.handle($0) }, onEnd: { [weak self] in self?.failed($0) })
            self.feed = feed
            heardAt = .now
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // Some don't say when they've sent all of it.
                if Date.now.timeIntervalSince(self.heardAt) > (self.gauge.part > 0.9 ? 3 : 20) { self.failed(.lost) }
            }
            timer.resume()
            self.timer = timer
            feed.start()
        }
    }

    func cancel() {
        queue.async {
            guard self.onEnd != nil else { return }
            self.close()
            self.file?.cancel()
        }
    }

    private func close() {
        onEnd = nil
        timer?.cancel()
        feed?.stop()
        feed = nil
    }

    private func handle(_ event: ReplayEvent) {
        guard onEnd != nil else { return }
        heardAt = .now
        switch event {
        case .playing: break
        case .finished: finish()
        case .frame(let frame):
            guard gauge.add(frame) else { return finish() }
            if file == nil {
                guard frame.isKeyframe else { return }
                file = VideoFile(frame.format)
            }
            guard let file else { return end(.failure(.unsupported)) }
            // It can't go on in the same file if the camera's settings changed.
            guard file.format == frame.format, file.write(frame) else { return finish() }
            if Date.now.timeIntervalSince(toldAt) > 0.2 {
                toldAt = .now
                onProgress(gauge.part)
            }
        }
    }

    private func failed(_ failure: StreamFailure) {
        // The last moments aren't worth beginning again for.
        if gauge.part > 0.9 { finish() } else { end(.failure(failure)) }
    }

    private func finish() {
        guard let file else { return end(.failure(.noSuchStream)) }
        let onEnd = onEnd
        close()
        file.finish { finished in
            if let finished { onEnd?(.success(finished)) } else { onEnd?(.failure(.unsupported)) }
        }
    }

    private func end(_ result: Result<URL, StreamFailure>) {
        let onEnd = onEnd
        close()
        file?.cancel()
        onEnd?(result)
    }
}

/// A visit, or whatever else moved, as a video of its own.
@MainActor @Observable final class Clip: Identifiable {
    enum State: Equatable { case fetching(Double), ready(URL), failed(String) }

    nonisolated let id = UUID()
    let motion: Motion
    let camera: String
    /// When it began, by the phone's clock.
    let takenAt: Date
    /// It went on for longer than this fetches.
    let isCut: Bool
    private(set) var state = State.fetching(0)
    private(set) var isSaved = false
    /// What became of saving it, if that wasn't quite as asked.
    private(set) var note: String?
    @ObservationIgnored private let source: FootageSource
    @ObservationIgnored private let channel: Int
    @ObservationIgnored private let span: Footage
    @ObservationIgnored private let now: Date
    @ObservationIgnored private var copier: Copier?
    @ObservationIgnored private var tries = 0
    private static let longest = 600.0
    private static let folder = URL.temporaryDirectory.appending(path: "clips")

    /// `now` and the motion's times are the recorder's clock.
    init(of motion: Motion, camera: String, source: FootageSource, channel: Int, now: Date, clockOffset: TimeInterval) {
        (self.motion, self.camera, self.source, self.channel, self.now) = (motion, camera, source, channel, now)
        // A little before and after, to see them come and go.
        let start = motion.span.start - 4, end = min(now, motion.span.end + 4)
        isCut = end.timeIntervalSince(start) > Self.longest
        span = Footage(start: start, end: min(max(end, start + 2), start + Self.longest))
        takenAt = start - clockOffset
    }

    /// By the recorder's clock, as everywhere else.
    var time: String { TimeText.time(motion.span.start) }
    var name: String { motion.seen?.name ?? motion.name }

    func start() {
        guard copier == nil else { return }
        try? FileManager.default.removeItem(at: Self.folder) // the last one's
        tries = 0
        fetch()
    }

    private func fetch() {
        state = .fetching(0)
        let new = Copier(source, channel: channel, span: span, now: now, onProgress: { [weak self] part in
            Task { @MainActor in if let self, case .fetching = self.state { self.state = .fetching(part) } }
        }, onEnd: { [weak self] result in Task { @MainActor in await self?.ended(result) } })
        copier = new
        new.start()
    }

    private func ended(_ result: Result<URL, StreamFailure>) async {
        guard copier != nil else { return }
        switch result {
        case .success(let file):
            copier = nil
            // It goes by this name wherever it's sent.
            let place = Self.folder.appending(path: Kept.name(camera, takenAt)).appendingPathExtension("mp4")
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            state = (try? FileManager.default.moveItem(at: file, to: place)) == nil ? .failed("The video couldn’t be saved on this phone. It may be full.") : .ready(place)
        case .failure(let failure):
            log.notice("clip: \(String(describing: failure)), try \(self.tries)")
            // A recorder can take a moment to end the playback before this.
            if failure == .lost || failure == .refused, tries < 2 {
                tries += 1
                try? await Task.sleep(for: .seconds(Double(tries)))
                guard copier != nil else { return }
                return fetch()
            }
            copier = nil
            state = .failed(failure == .noSuchStream ? "The recorder has nothing saved from then." : failure.message)
        }
    }

    func stop() {
        copier?.cancel()
        copier = nil
    }

    func save() async {
        guard case .ready(let file) = state, !isSaved else { return }
        // Keeping it moves it, and it may still be sent.
        let copy = Kept.newFile("mp4")
        guard (try? FileManager.default.copyItem(at: file, to: copy)) != nil else { return note = "The video couldn’t be saved." }
        switch await Kept.keep(copy, as: .video, takenAt: takenAt, named: camera) {
        case .photos: isSaved = true
        case .files: (isSaved, note) = (true, "It’s in the Files app, under Cameras. To use Photos, allow it in the iPhone’s Settings.")
        case .nowhere: note = "The video couldn’t be saved."
        }
    }
}

extension View {
    /// Shows a clip over this. What's being played back waits meanwhile.
    func clip(_ clip: Binding<Clip?>, from playback: Playback?, frigate: Frigate?) -> some View {
        sheet(item: clip, onDismiss: { playback?.clipClosed() }) { ClipSheet(clip: $0, frigate: frigate) }
    }
}

/// Shows a visit as it's fetched, then what can be done with it.
struct ClipSheet: View {
    let clip: Clip
    let frigate: Frigate?
    @State private var player: AVPlayer?
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    picture
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 24, style: .continuous))
                    switch clip.state {
                    case .fetching(let part): fetching(part)
                    case .ready(let file): buttons(file)
                    case .failed(let message):
                        Text(message).multilineTextAlignment(.center).foregroundStyle(Color.quiet)
                        Button("Try again") { clip.start() }.buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(theme.background)
            .navigationTitle("\(clip.name), \(clip.time)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("clip-done") } }
        }
        .tint(theme.accent)
        .presentationDetents([.fraction(0.62), .large])
        .preferredColorScheme(.dark)
        .onAppear { clip.start() }
        .onDisappear {
            player?.pause()
            clip.stop()
        }
        .onChange(of: clip.state) {
            guard case .ready(let file) = clip.state else { return }
            let new = AVPlayer(url: file)
            new.play()
            player = new
        }
    }

    @ViewBuilder private var picture: some View {
        if let player {
            VideoPlayer(player: player).accessibilityIdentifier("clip")
        } else if let seen = clip.motion.seen, let frigate {
            SeenPicture(seen: seen, frigate: frigate, corner: 0)
        } else {
            theme.surface.overlay {
                KindTile(kind: clip.motion.known.first ?? .other, size: 72)
            }
        }
    }

    private func fetching(_ part: Double) -> some View {
        VStack(spacing: 10) {
            ProgressView(value: part).tint(theme.accent)
            Text(part > 0 ? "Getting the video, \(Int(part * 100))%" : "Getting the video from the recorder").monospacedDigit().foregroundStyle(Color.quiet)
        }
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
    }

    private func buttons(_ file: URL) -> some View {
        VStack(spacing: 12) {
            ShareLink(item: file) { wide("Send", "square.and.arrow.up", isMain: true) }
            Button { Task { await clip.save() } } label: {
                wide(clip.isSaved ? "Saved" : "Save to Photos", clip.isSaved ? "checkmark" : "square.and.arrow.down", isMain: false)
            }
            .disabled(clip.isSaved)
            if let note = clip.note ?? (clip.isCut ? "This is the first 10 minutes." : nil) {
                Text(note).font(.footnote).foregroundStyle(Color.quiet).multilineTextAlignment(.center)
            }
        }
        .buttonStyle(Press(depth: 0.95))
        .fontWeight(.semibold)
    }

    private func wide(_ text: String, _ symbol: String, isMain: Bool) -> some View {
        Label(text, systemImage: symbol)
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(isMain ? .black : .white)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(isMain ? theme.accent : theme.surface, in: .capsule)
    }
}
