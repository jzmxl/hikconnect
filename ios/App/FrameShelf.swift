import UIKit

/// Small pictures of a camera's recordings, for the filmstrip. Whatever's played
/// or looked through is kept, and the recorder is asked for others once the strip
/// rests, one at a time, so that playing always comes first.
@MainActor final class FrameShelf {
    /// Something new to draw
    var onNew: () -> Void = {}
    /// Given the time that's shown, and only while a filmstrip is.
    var isWanted: Bool { asked != nil }

    private let channel: Int
    private let source: FootageSource
    private var pictures: [Int: UIImage] = [:]
    /// The oldest is first to go.
    private var order: [Int] = []
    private var wanted: [Date] = []
    /// Those it had nothing for
    private var empty: Set<Int> = []
    private var asked: Task<Void, Never>?
    private var keptAt = Date.distantPast
    private var restsUntil = Date.distantPast
    private static let slot = 5.0, most = 400

    init(channel: Int, source: FootageSource) { (self.channel, self.source) = (channel, source) }

    private func key(_ time: Date) -> Int { Int((time.timeIntervalSinceReferenceDate / Self.slot).rounded(.down)) }

    /// One from the beginning of this stretch, or not long after.
    func picture(from time: Date, for length: TimeInterval) -> UIImage? {
        let first = key(time)
        return (first...first + max(0, min(24, Int(length / Self.slot) - 1))).lazy.compactMap { self.pictures[$0] }.first
    }

    /// The closest there is, within half a minute.
    func picture(near time: Date) -> UIImage? {
        let at = key(time)
        return (0...6).lazy.compactMap { self.pictures[at - $0] ?? self.pictures[at + $0] }.first
    }

    /// Keeps what's on the screen anyway.
    func keep(_ picture: CVPixelBuffer, from time: Date) {
        guard isWanted, pictures[key(time)] == nil, Date.now.timeIntervalSince(keptAt) > 0.4 else { return }
        keptAt = .now
        add(picture, from: time)
    }

    private func add(_ picture: CVPixelBuffer, from time: Date) {
        nonisolated(unsafe) let picture = picture
        Task {
            guard let image = await Task.detached(priority: .utility, operation: { Stills.small(from: picture) }).value else { return }
            let slot = key(time)
            if pictures.updateValue(image, forKey: slot) == nil { order.append(slot) }
            if order.count > Self.most { pictures[order.removeFirst()] = nil }
            onNew()
        }
    }

    /// What the strip has no pictures for, with those that matter most first.
    func want(_ times: [Date]) {
        let times = times.filter { !empty.contains(key($0)) }
        guard times != wanted || asked == nil else { return }
        wanted = times
        guard asked == nil else { return }
        asked = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let before = self.wanted
                try? await Task.sleep(for: .seconds(0.6))
                guard !Task.isCancelled else { return }
                // Only once it rests
                guard self.source.canPeek, before.first == self.wanted.first, let time = before.first, Date.now > self.restsUntil else { continue }
                await self.fetch(time)
            }
        }
    }

    /// The strip has gone.
    func rest() {
        asked?.cancel()
        (asked, wanted) = (nil, [])
    }

    private func fetch(_ time: Date) async {
        switch await peek(source, channel: channel, at: time) {
        case .picture(let picture): add(picture, from: time)
        case .nothing: empty.insert(key(time))
        case .refused: restsUntil = .now + 60 // it has enough to do
        }
        wanted.removeAll { $0 == time }
    }
}

private enum Peeked: @unchecked Sendable { case picture(CVPixelBuffer), nothing, refused }

/// Opens a recording for just the first picture.
private func peek(_ source: FootageSource, channel: Int, at time: Date) async -> Peeked {
    /// Used only on the queue.
    final class Look: @unchecked Sendable {
        let decoder = Decoder()
        var feed: ReplayFeed?
        var waiting: CheckedContinuation<Peeked, Never>?
        func finish(_ result: Peeked) {
            guard let waiting else { return }
            self.waiting = nil
            feed?.stop()
            feed = nil
            waiting.resume(returning: result)
        }
    }
    let queue = DispatchQueue(label: "frames", qos: .utility), look = Look()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            queue.async {
                look.waiting = continuation
                look.feed = source.replay(channel: channel, span: Footage(start: time, end: time + 20), quality: .small, speed: 1, queue: queue, onEvent: { event in
                    switch event {
                    case .playing: break
                    case .frame(let frame): if let picture = look.decoder.decode(frame) { look.finish(.picture(picture)) }
                    case .finished: look.finish(.nothing)
                    }
                }, onEnd: { failure in look.finish(failure == .refused ? .refused : .nothing) })
                look.feed?.start()
                queue.asyncAfter(deadline: .now() + 8) { look.finish(.nothing) }
            }
        }
    } onCancel: { queue.async { look.finish(.nothing) } }
}
