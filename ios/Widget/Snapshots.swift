import Foundation

/// New pictures from the cameras themselves, kept where the app keeps its last ones.
enum Snapshots {
    /// Waits for whichever answer in time. Small pictures only: a widget has
    /// little memory.
    static func take(_ ids: [Int], in shared: SharedCameras) async {
        guard !shared.isPrivate else { return }
        await withTaskGroup(of: Void.self) { group in
            for site in shared.sites where !site.loginRejected {
                let channels = site.cameras.map(\.channel).filter { ids.contains(site.id * 1000 + $0) }
                guard !channels.isEmpty, let password = Keychain.password(for: site.id, isShared: true) else { continue }
                group.addTask { await take(channels, from: site, password) }
            }
        }
    }

    private static func take(_ channels: [Int], from site: SavedSite, _ password: String) async {
        let source: VideoSource, web: NVRWeb?
        if let address = site.address {
            let login = NVRLogin(address: address, user: site.user, password: password)
            let new = NVRWeb(login: login)
            (source, web) = (HikvisionSource(login: login, web: new), new)
        } else if let uid = site.uid {
            (source, web) = (ReolinkHub(login: ReolinkLogin(uid: uid, user: site.user, password: password), isApart: site.isApart ?? false), nil)
        } else { return }
        await withTaskGroup(of: Void.self) { group in
            for channel in channels {
                group.addTask {
                    let failure = await Snapshot(source: source, channel: channel, id: site.id * 1000 + channel).take()
                    // Recorders lock the phone out after a few wrong logins, so don't
                    // try that one again. The app puts back whatever works.
                    if failure == .badLogin { Keychain.set(nil, for: site.id, isShared: true) }
                }
            }
        }
        source.close()
        web?.close()
    }
}

/// One camera's. Everything happens on its queue.
private final class Snapshot: @unchecked Sendable {
    private let source: VideoSource, channel: Int, id: Int
    private let queue = DispatchQueue(label: "snapshot", qos: .userInitiated)
    private let decoder = Decoder(), slowDecoder = Decoder(isSoftware: true)
    private var feed: VideoFeed?
    private var continuation: CheckedContinuation<StreamFailure?, Never>?

    init(source: VideoSource, channel: Int, id: Int) { (self.source, self.channel, self.id) = (source, channel, id) }

    func take() async -> StreamFailure? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.continuation = continuation
                let feed = self.source.feed(channel: self.channel, quality: .small, withSound: false, queue: self.queue,
                                            onEvent: { self.handle($0) }, onEnd: { self.finish($0) })
                self.feed = feed
                feed.start()
            }
            queue.asyncAfter(deadline: .now() + 14) { self.finish(.lost) }
        }
    }

    private func handle(_ event: StreamEvent) {
        switch event {
        case .playing: Task { [source, channel] in await source.requestKeyframe(channel: channel, quality: .small) }
        case .frame(let frame):
            guard continuation != nil, frame.isKeyframe,
                  let picture = decoder.decode(frame) ?? slowDecoder.decode(frame), let image = Stills.image(from: picture) else { return }
            Stills.save(image, id)
            finish(nil)
        case .sound: break
        }
    }

    private func finish(_ failure: StreamFailure?) {
        guard let continuation else { return }
        self.continuation = nil
        if let failure { log.notice("widget, camera \(self.id): \(String(describing: failure))") }
        feed?.stop()
        feed = nil
        continuation.resume(returning: failure)
    }
}
