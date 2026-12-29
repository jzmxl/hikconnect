import AppIntents
import Observation
import UIKit
import WidgetKit

/// A camera as shown: its settings, its small stream and its last still.
@MainActor @Observable final class CameraModel: Identifiable {
    let id: Int
    var camera: Camera
    let stream: CameraStream
    private(set) var still: UIImage?
    private(set) var stillTakenAt: Date?
    @ObservationIgnored private var wasLive = false
    /// It's in the floating picture, so it goes on whatever else stops.
    @ObservationIgnored var isFloating = false
    @ObservationIgnored fileprivate private(set) var saving: Task<Void, Never>?

    var aspect: Double { camera.aspect ?? 16 / 9 }
    var isLive: Bool { stream.state == .live }

    /// Set for recorders whose small pictures are the camera's true shape.
    @ObservationIgnored var onShape: (() -> Void)?

    init(id: Int, _ camera: Camera, source: VideoSource) {
        self.id = id
        self.camera = camera
        stream = CameraStream(id: id, channel: camera.channel, quality: .small, source: source)
        (still, stillTakenAt) = Stills.load(id)
        stream.onStateChange = { [weak self] in self?.streamChanged() }
    }

    func status(at now: Date) -> String {
        if isLive { return "Live" }
        if let stillTakenAt { return age(now.timeIntervalSince(stillTakenAt)) }
        if case .waiting = stream.state { return "No picture" }
        return "Connecting"
    }

    func learnShape(from picture: CVPixelBuffer) {
        camera.aspect = Double(CVPixelBufferGetWidth(picture)) / Double(CVPixelBufferGetHeight(picture))
    }

    func removeStill() {
        Task {
            await saving?.value // or it would turn up afterwards
            Stills.remove(id)
        }
    }

    private func show(_ image: UIImage, from time: Date) {
        if stillTakenAt == time { still = image }
    }

    /// When live video ends, its last picture becomes the still.
    private func streamChanged() {
        if isLive, camera.aspect == nil, let onShape, let picture = stream.picture {
            learnShape(from: picture)
            onShape()
        }
        if wasLive, !isLive, let last = stream.picture {
            // Off the main thread: several cameras often stop at once, and
            // doing this for each in turn freezes the screen.
            nonisolated(unsafe) let picture = last
            let time = Date.now
            stillTakenAt = time
            saving = Task.detached(priority: .userInitiated) { [id] in
                guard let image = Stills.image(from: picture) else { return }
                Stills.save(image, id)
                await self.show(image, from: time)
            }
        }
        wasLive = isLive
    }
}

func age(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    switch s {
    case ..<60: return "\(s)s ago"
    case ..<3600: return "\(s / 60)m ago"
    case ..<86400: return "\(s / 3600)h ago"
    default: return "\(s / 86400)d ago"
    }
}

/// One recorder: its login and its running cameras.
@MainActor @Observable final class Site: Identifiable {
    enum Login: Equatable {
        case hikvision(NVRLogin), reolink(ReolinkLogin)

        var user: String {
            switch self {
            case .hikvision(let login): login.user
            case .reolink(let login): login.user
            }
        }

        var password: String {
            switch self {
            case .hikvision(let login): login.password
            case .reolink(let login): login.password
            }
        }

        func isSameRecorder(as other: Login) -> Bool {
            switch (self, other) {
            case (.hikvision(let a), .hikvision(let b)): a.address == b.address
            case (.reolink(let a), .reolink(let b)): a.uid == b.uid
            default: false
            }
        }
    }

    let id: Int
    var name: String
    let login: Login
    fileprivate(set) var models: [CameraModel] = []
    /// It turned our login down. Nothing connects until it's re-entered, because
    /// repeated wrong logins make recorders lock the phone out.
    fileprivate(set) var loginRejected: Bool
    @ObservationIgnored fileprivate var onChange: () -> Void = {}
    @ObservationIgnored private let source: VideoSource
    @ObservationIgnored private let web: NVRWeb?
    @ObservationIgnored private let footage: FootageSource
    @ObservationIgnored private var spare: ReolinkHub?

    /// Why nothing at all is showing, if that's settled.
    var problem: StreamFailure? {
        guard !loginRejected, case .waiting(let failure)? = models.first?.stream.state,
              models.allSatisfy({ if case .waiting = $0.stream.state { true } else { false } }) else { return nil }
        return failure
    }

    /// What happened while connecting, for working out what went wrong.
    var connectionDetails: String? {
        let lines = [(source as? ReolinkHub)?.trace].compactMap { $0 } + times.lines
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
    @ObservationIgnored private let times = PlaybackTimes()

    /// Set for a Reolink recorder that turns out to need a connection for each camera.
    fileprivate private(set) var isApart: Bool

    fileprivate init(id: Int, name: String, login: Login, cameras: [Camera], loginRejected: Bool = false, isApart: Bool = false, hub: ReolinkHub? = nil) {
        self.isApart = isApart
        (self.id, self.name, self.login, self.loginRejected) = (id, name, login, loginRejected)
        switch login {
        case .hikvision(let login):
            let web = NVRWeb(login: login)
            (self.web, source, footage) = (web, HikvisionSource(login: login, web: web), HikvisionFootage(login: login, web: web))
        case .reolink(let login):
            let hub = hub ?? Site.hub(login, isApart: isApart)
            (web, source, footage) = (nil, hub, ReolinkFootage(hub: hub))
        }
        models = cameras.map { camera in
            // Unique among all the recorders' cameras
            let model = CameraModel(id: id * 1000 + camera.channel, camera, source: source)
            model.stream.onFailure = { [weak self] in self?.failed($0) }
            if web == nil { model.onShape = { [weak self] in self?.onChange() } }
            return model
        }
        (source as? ReolinkHub)?.listen(
            onCameras: { [weak self] found in Task { @MainActor in self?.learnNames(found) } },
            onApart: { [weak self] in Task { @MainActor in self?.keepApart() } })
    }

    private func learnNames(_ found: [Camera]) {
        let new = named(models.map(\.camera), by: found)
        guard new != models.map(\.camera) else { return }
        for model in models where !new.contains(where: { $0.channel == model.camera.channel }) { model.stream.stop() }
        models = models.compactMap { model in
            guard let camera = new.first(where: { $0.channel == model.camera.channel }) else { return nil }
            model.camera = camera
            return model
        }
        onChange()
    }

    private func keepApart() {
        isApart = true
        onChange()
    }

    /// Tests have servers of their own.
    fileprivate static func hub(_ login: ReolinkLogin, isApart: Bool = false) -> ReolinkHub {
        let server = ProcessInfo.processInfo.environment["REOLINK_SERVER"].map { [[NetAddress(host: $0, port: 9999)]] }
        return ReolinkHub(login: login, isApart: isApart, servers: server)
    }

    func fullStream(for model: CameraModel, player: Player) -> CameraStream {
        let stream = CameraStream(id: model.id, channel: model.camera.channel, quality: .full, source: source, player: player)
        stream.onStateChange = { [weak self, weak model, weak stream] in
            guard let self, let model, let picture = stream?.picture, model.camera.aspect == nil else { return }
            model.learnShape(from: picture)
            self.onChange()
        }
        stream.onFailure = { [weak self] in self?.failed($0) }
        return stream
    }

    func playback(for model: CameraModel, watcher: SightingSource?, isOneOfSeveral: Bool = false) -> Playback {
        var footage = footage
        if isOneOfSeveral, case .reolink(let login) = login {
            // A connection plays only one recording at a time, so these get one each.
            let hub = spare ?? Site.hub(login, isApart: true)
            spare = hub
            footage = ReolinkFootage(hub: hub)
        }
        let playback = Playback(id: model.id, channel: model.camera.channel, source: footage, watcher: watcher, times: times, isOneOfSeveral: isOneOfSeveral)
        playback.onFailure = { [weak self] in self?.failed($0) }
        return playback
    }

    /// Once several are no longer played back together. It opens again by itself
    /// if that's only for now.
    func closeSpare(forNow: Bool = false) {
        spare?.close()
        if !forNow { spare = nil }
    }

    /// The way to a camera's speaker, if it has one.
    func talkLine(for model: CameraModel) -> TalkLine? {
        guard !loginRejected else { return nil }
        switch login {
        case .hikvision(let login): return web.map { HikvisionTalk(login: login, web: $0, channel: model.camera.channel, isAlone: models.count == 1) }
        case .reolink: return (source as? ReolinkHub).map { ReolinkTalk(hub: $0, channel: model.camera.channel) }
        }
    }

    func start() {
        guard !loginRejected else { return }
        for model in models { model.stream.start() }
    }

    /// Stops the live pictures for a while.
    func quieten() {
        for model in models where !model.isFloating { model.stream.stop() }
    }

    func stop() {
        quieten()
        if !models.contains(where: \.isFloating) { source.close() }
    }

    /// Stops for good.
    fileprivate func end() {
        for model in models { model.isFloating = false }
        stop()
        closeSpare()
        web?.close()
    }

    private func failed(_ failure: StreamFailure) {
        guard failure == .badLogin, !loginRejected else { return }
        loginRejected = true
        for model in models { model.isFloating = false }
        stop()
        onChange()
    }
}

/// Holds every recorder.
@MainActor @Observable final class Store {
    private(set) var sites: [Site] = []
    /// Every camera, in the order they're shown.
    var models: [CameraModel] {
        let all = sites.flatMap(\.models)
        return isMixed ? arranged(all, by: order, id: \.id) : all
    }
    /// All the cameras side by side, whichever recorder they're from.
    var isTogether = UserDefaults.standard.bool(forKey: "together") {
        didSet {
            UserDefaults.standard.set(isTogether, forKey: "together")
            share()
        }
    }
    var isMixed: Bool { isTogether && sites.count > 1 }
    /// The arrangement when they're together. Each recorder has its own as well.
    private var order = UserDefaults.standard.array(forKey: "order") as? [Int] ?? []
    let recorder = Recorder()
    let floating = FloatingPicture()
    /// Watches one of the cameras too, if the person has it.
    private(set) var frigate: Frigate?
    @ObservationIgnored private var isActive = false
    /// What happened during the last attempt to add a recorder, if it failed.
    @ObservationIgnored private(set) var failureDetails: String?
    private static let key = "sites", oldKey = "nvr", frigateKey = "frigate"

    init() {
        floating.onEnd = { [weak self] in
            // Nothing else is being shown, so nothing need go on.
            if let self, !self.isActive { for site in self.sites { site.stop() } }
        }
        floating.onProblem = { [weak self] in self?.recorder.say("The floating picture couldn’t start. Try again in a moment.", symbol: "pip") }
        let defaults = UserDefaults.standard
        for saved in SavedSite.read(defaults.data(forKey: Self.key), orOld: defaults.data(forKey: Self.oldKey)) {
            // Passwords stay behind when a phone is replaced.
            let password = Keychain.password(for: saved.id)
            let login: Site.Login
            if let address = saved.address {
                login = .hikvision(NVRLogin(address: address, user: saved.user, password: password ?? ""))
            } else if let uid = saved.uid {
                login = .reolink(ReolinkLogin(uid: uid, user: saved.user, password: password ?? ""))
            } else { continue }
            sites.append(watched(Site(id: saved.id, name: saved.name, login: login, cameras: saved.cameras,
                                      loginRejected: saved.loginRejected || password == nil, isApart: saved.isApart ?? false)))
        }
        frigate = defaults.data(forKey: Self.frigateKey).flatMap { try? JSONDecoder().decode(SavedFrigate.self, from: $0) }
            .map { Frigate($0, password: Keychain.password(for: Frigate.keychainID) ?? "") }
    }

    /// Whoever else watches a camera.
    func watcher(of id: Int?) -> Frigate? { frigate?.saved.model == id ? frigate : nil }

    /// Changes which Frigate there is, or that there is one.
    func watch(_ new: SavedFrigate?, password: String = "") {
        frigate?.end()
        frigate = new.map { Frigate($0, password: password) }
        UserDefaults.standard.set(new.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.frigateKey)
        Keychain.set(password.isEmpty ? nil : password, for: Frigate.keychainID)
        if isActive { frigate?.start() }
    }

    func site(of model: CameraModel) -> Site? { sites.first { $0.models.contains { $0 === model } } }

    /// Checks the login, then finds the cameras. Replaces `old`, or whatever
    /// had the same recorder.
    func connect(_ login: Site.Login, name: String, replacing old: Site? = nil) async throws {
        let found: [Camera]
        var hub: ReolinkHub?
        failureDetails = nil
        switch login {
        case .hikvision(let login): found = try await cameras(login)
        case .reolink(let login):
            let new = Site.hub(login)
            do { found = try await new.findCameras() } catch {
                failureDetails = new.trace
                throw error
            }
            hub = new
        }
        let old = old ?? sites.first { $0.login.isSameRecorder(as: login) }
        let id = old?.id ?? (sites.map(\.id).max() ?? -1) + 1
        // Keep the names and order from before if it's the same recorder.
        let before = old.map { $0.login.isSameRecorder(as: login) ? $0.models.map(\.camera) : [] } ?? []
        if let old { end(old) }
        let site = watched(Site(id: id, name: name, login: login, cameras: merge(found, into: before), hub: hub))
        if let i = sites.firstIndex(where: { $0.id == id }) { sites[i] = site } else { sites.append(site) }
        Keychain.set(login.password, for: id)
        save()
        if isActive { site.start() }
    }

    private func cameras(_ login: NVRLogin) async throws -> [Camera] {
        var found: [Int: Camera] = [:]
        // One attempt first, so a wrong password counts once with the NVR.
        do {
            found[1] = Camera(channel: 1, name: "Camera 1", aspect: Decoder.aspect(try await probe(login, channel: 1, quality: .full)))
        } catch StreamFailure.noSuchStream, StreamFailure.unsupported, StreamFailure.refused {}

        let web = NVRWeb(login: login)
        let listed = await web.cameras()
        web.close()
        for camera in listed.isEmpty ? (1...8).map({ Camera(channel: $0, name: "Camera \($0)") }) : listed {
            var camera = camera
            camera.aspect = found[camera.channel]?.aspect
            if camera.aspect == nil {
                let format = try? await probe(login, channel: camera.channel, quality: .full)
                if format == nil && listed.isEmpty { continue }
                camera.aspect = format.flatMap(Decoder.aspect)
            }
            found[camera.channel] = camera
        }
        // Without a list of names, channel 1 may still be a guess worth keeping.
        if !listed.isEmpty { found = found.filter { id, _ in listed.contains { $0.channel == id } } }
        guard !found.isEmpty else { throw StreamFailure.noSuchStream }
        return Array(found.values)
    }

    private func watched(_ site: Site) -> Site {
        site.onChange = { [weak self] in self?.save() }
        return site
    }

    private func end(_ site: Site) {
        if site.models.contains(where: \.isFloating) { floating.stop() }
        site.end()
    }

    func forget(_ site: Site) {
        end(site)
        for model in site.models { model.removeStill() }
        Keychain.set(nil, for: site.id)
        Keychain.set(nil, for: site.id, isShared: true)
        sites.removeAll { $0 === site }
        // The next one may get its number.
        order.removeAll { $0 / 1000 == site.id }
        if let frigate, frigate.saved.model / 1000 == site.id { watch(nil) }
        keepOrder()
    }

    func rename(_ site: Site, to name: String) {
        site.name = name
        save()
    }

    func rename(_ model: CameraModel, to name: String) {
        model.camera.name = name
        save()
    }

    /// Puts a camera in another's place, as shown. Within their recorder, unless
    /// they're all together. `keepOrder` makes it last.
    func move(_ id: Int, to other: Int) -> Bool {
        if isMixed {
            var new = models.map(\.id)
            guard let from = new.firstIndex(of: id), let place = new.firstIndex(of: other) else { return false }
            new.move(from, to: place)
            order = new
            return true
        }
        guard let site = sites.first(where: { $0.models.contains { $0.id == id } }),
              let from = site.models.firstIndex(where: { $0.id == id }), let place = site.models.firstIndex(where: { $0.id == other }) else { return false }
        site.models.move(from, to: place)
        return true
    }

    func keepOrder() {
        UserDefaults.standard.set(order, forKey: "order")
        save()
    }

    func move(in site: Site, from: IndexSet, to: Int) {
        site.models.move(fromOffsets: from, toOffset: to)
        save()
    }

    func remove(in site: Site, at offsets: IndexSet) {
        for i in offsets {
            if site.models[i].isFloating { floating.stop() }
            site.models[i].stream.stop()
        }
        site.models.remove(atOffsets: offsets)
        save()
    }

    func start() {
        isActive = true
        share()
        for site in sites { site.start() }
        frigate?.start()
    }

    func pause() {
        isActive = false
        frigate?.stop()
        for site in sites { site.stop() }
        // The widgets get the pictures just taken.
        let models = models, task = UIApplication.shared.beginBackgroundTask()
        Task {
            for model in models { await model.saving?.value }
            WidgetCenter.shared.reloadAllTimelines()
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    /// Lets widgets, Siri and the app's icon know which cameras there are. While
    /// the app asks for Face ID, they get no pictures.
    func share() {
        let defaults = UserDefaults.standard
        let new = SharedCameras(sites: saved, order: isMixed ? models.map(\.id) : nil, isPrivate: defaults.bool(forKey: Lock.key), theme: defaults.string(forKey: "theme") ?? "")
        for site in sites {
            let password = new.isPrivate || site.loginRejected ? nil : site.login.password
            if Keychain.password(for: site.id, isShared: true) != password { Keychain.set(password, for: site.id, isShared: true) }
        }
        let old = SharedCameras.read()
        guard new != old else { return }
        new.write()
        // Otherwise they wait until the app is left.
        if new.isPrivate != old.isPrivate { WidgetCenter.shared.reloadAllTimelines() }
        guard new.sites != old.sites || new.order != old.order else { return }
        Shortcuts.updateAppShortcutParameters()
        UIApplication.shared.shortcutItems = models.prefix(4).map { Wanted.shortcut(to: $0.id, name: $0.camera.name) }
    }

    private var saved: [SavedSite] {
        sites.map { site in
            var saved = SavedSite(id: site.id, name: site.name, user: site.login.user, cameras: site.models.map(\.camera), loginRejected: site.loginRejected)
            switch site.login {
            case .hikvision(let login): saved.address = login.address
            case .reolink(let login): (saved.uid, saved.isApart) = (login.uid, site.isApart)
            }
            return saved
        }
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: Self.key)
        UserDefaults.standard.removeObject(forKey: Self.oldKey)
        share()
    }
}
