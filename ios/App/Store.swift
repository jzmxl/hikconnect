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

    /// Runs on a battery, so it's live only while it's open full screen.
    let sleeps: Bool

    init(id: Int, _ camera: Camera, source: VideoSource, sleeps: Bool = false) {
        (self.id, self.sleeps) = (id, sleeps)
        self.camera = camera
        stream = CameraStream(id: id, channel: camera.channel, quality: .small, source: source)
        (still, stillTakenAt) = Stills.load(id)
        stream.onStateChange = { [weak self] in self?.streamChanged() }
    }

    /// `isOpen` if it's the one on the whole screen.
    func status(at now: Date, isOpen: Bool = false) -> String {
        if isLive { return "Live" }
        if case .waiting(let failure) = stream.state, let brief = failure.brief { return brief }
        if sleeps { return isOpen ? "Waking up" : "Tap to watch" }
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
        if wasLive, !isLive, let last = stream.picture { keep(last) }
        wasLive = isLive
    }

    fileprivate func keep(_ last: CVPixelBuffer) {
        // Off the main thread: several cameras often stop at once, and doing
        // this for each in turn freezes the screen.
        nonisolated(unsafe) let picture = last
        let time = Date.now
        stillTakenAt = time
        saving = Task.detached(priority: .userInitiated) { [id] in
            guard let image = Stills.image(from: picture) else { return }
            Stills.save(image, id)
            await self.show(image, from: time)
        }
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
        case hikvision(NVRLogin), reolink(ReolinkLogin), ezviz(EzvizLogin)

        var user: String {
            switch self {
            case .hikvision(let login): login.user
            case .reolink(let login): login.user
            case .ezviz(let login): login.user
            }
        }

        /// What only the Keychain may have.
        var secret: String {
            switch self {
            case .hikvision(let login): login.password
            case .reolink(let login): login.password
            case .ezviz(let login): login.secret
            }
        }

        /// What its first camera's number is.
        var firstChannel: Int { if case .reolink = self { 0 } else { 1 } }

        func isSameRecorder(as other: Login) -> Bool {
            switch (self, other) {
            case (.hikvision(let a), .hikvision(let b)): a.address == b.address
            case (.reolink(let a), .reolink(let b)): a.uid == b.uid
            case (.ezviz(let a), .ezviz(let b)): a.user.lowercased() == b.user.lowercased()
            default: false
            }
        }
    }

    let id: Int
    var name: String
    /// EZVIZ gives out new ones as it goes.
    private(set) var login: Login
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
        let lines = [(source as? ReolinkHub)?.trace, (source as? EzvizHub)?.trace].compactMap { $0 }.filter { !$0.isEmpty }
            + ((footage as? ReolinkFootage)?.report ?? []) + times.lines
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
    @ObservationIgnored private let times = PlaybackTimes()

    /// Set for a Reolink recorder that turns out to need a connection for each camera.
    fileprivate private(set) var isApart: Bool

    /// The cameras of an EZVIZ account, and the ways to them.
    fileprivate(set) var devices: [EzvizCamera]
    @ObservationIgnored fileprivate var onLogin: () -> Void = {}
    @ObservationIgnored private var account: EzvizAccount?

    fileprivate init(id: Int, name: String, login: Login, cameras: [Camera], devices: [EzvizCamera] = [], loginRejected: Bool = false, isApart: Bool = false,
                     hub: ReolinkHub? = nil, account: EzvizAccount? = nil) {
        (self.isApart, self.devices) = (isApart, devices)
        (self.id, self.name, self.login, self.loginRejected) = (id, name, login, loginRejected)
        switch login {
        case .hikvision(let login):
            let web = NVRWeb(login: login)
            (self.web, source, footage) = (web, HikvisionSource(login: login, web: web), HikvisionFootage(login: login, web: web))
        case .reolink(let login):
            let hub = hub ?? Site.hub(login, isApart: isApart)
            (web, source, footage) = (nil, hub, ReolinkFootage(hub: hub))
        case .ezviz(let login):
            let account = account ?? EzvizAccount(login, server: Site.ezvizServer)
            let hub = EzvizHub(account: account, cameras: devices, codes: login.codes)
            (web, source, footage, self.account) = (nil, hub, EzvizFootage(hub: hub, zone: devices.first?.zone), account)
        }
        models = cameras.map { camera in
            // Unique among all the recorders' cameras
            let model = CameraModel(id: id * 1000 + camera.channel, camera, source: source,
                                    sleeps: devices.contains { $0.number == camera.channel && $0.sleeps })
            model.stream.onFailure = { [weak self] in self?.failed($0) }
            if web == nil { model.onShape = { [weak self] in self?.onChange() } }
            return model
        }
        (source as? ReolinkHub)?.listen(
            onCameras: { [weak self] found in Task { @MainActor in self?.learnNames(found) } },
            onApart: { [weak self] in Task { @MainActor in self?.keepApart() } })
        (source as? EzvizHub)?.listen { [weak self] found in Task { @MainActor in self?.moved(to: found) } }
        if let account = self.account {
            Task { await account.listen { [weak self] login in Task { @MainActor in self?.renewed(login) } } }
        }
    }

    private func renewed(_ new: EzvizLogin) {
        login = .ezviz(new)
        onLogin()
    }

    private func moved(to found: [EzvizCamera]) {
        devices = found
        onChange()
    }

    /// Tests have a server of their own.
    static var ezvizServer: URL? { ProcessInfo.processInfo.environment["EZVIZ_SERVER"].flatMap { URL(string: $0) } }

    /// Changes the codes that undo cameras' encryption, by serial number.
    func set(codes: [String: String]) {
        guard case .ezviz(var login) = login, let hub = source as? EzvizHub else { return }
        login.codes = codes
        renewed(login)
        hub.set(codes: codes)
        Task { await account?.set(codes: codes) }
        // They'd given up.
        for model in models where model.stream.state != .idle {
            model.stream.stop()
            model.stream.start()
        }
    }

    private func learnNames(_ found: [Camera]) {
        let new = named(models.map(\.camera), by: found, from: login.firstChannel)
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
        var wasLive = false
        stream.onStateChange = { [weak self, weak model, weak stream] in
            guard let self, let model, let stream, let picture = stream.picture else { return }
            // Its only pictures are these.
            if model.sleeps, wasLive, stream.state != .live { model.keep(picture) }
            wasLive = stream.state == .live
            guard model.camera.aspect == nil else { return }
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
        case .ezviz: return nil
        }
    }

    func start() {
        guard !loginRejected else { return }
        for model in models where !model.sleeps { model.stream.start() }
        if let web, areUnnamed(models.map(\.camera), from: login.firstChannel) { // it was too busy to say
            Task { learnNames(await web.cameras()) }
        }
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
        if let account { Task { await account.close() } }
    }

    private func failed(_ failure: StreamFailure) {
        if failure == .noServers, let hub = source as? ReolinkHub { log.notice("no servers: \(hub.trace, privacy: .public)") }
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
            guard let self, !self.isActive else { return }
            for site in self.sites { site.stop() }
            Tailnet.shared.sleep()
        }
        floating.onProblem = { [weak self] in self?.recorder.say("The floating picture couldn’t start. Try again in a moment.", symbol: "pip") }
        Tailnet.shared.onMove = { [weak self] in
            guard let self, self.isActive else { return }
            for model in self.models { model.stream.tryAgain() }
        }
        let defaults = UserDefaults.standard
        for saved in SavedSite.read(defaults.data(forKey: Self.key), orOld: defaults.data(forKey: Self.oldKey)) {
            // Passwords stay behind when a phone is replaced.
            let password = Keychain.password(for: saved.id)
            let login: Site.Login
            if let address = saved.address {
                login = .hikvision(NVRLogin(address: address, user: saved.user, password: password ?? ""))
            } else if let uid = saved.uid {
                login = .reolink(ReolinkLogin(uid: uid, user: saved.user, password: password ?? ""))
            } else if saved.ezviz != nil {
                login = .ezviz(password.flatMap(EzvizLogin.init(secret:)) ?? EzvizLogin(user: saved.user, password: ""))
            } else { continue }
            sites.append(watched(Site(id: saved.id, name: saved.name, login: login, cameras: saved.cameras, devices: saved.ezviz ?? [],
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
        case .ezviz: throw StreamFailure.lost // see `add`
        }
        put(login, found, name: name, replacing: old) { id, cameras in
            Site(id: id, name: name, login: login, cameras: cameras, hub: hub)
        }
    }

    /// Adds an EZVIZ account that's signed in, with the cameras found on it.
    func add(_ account: EzvizAccount, _ found: [EzvizCamera], name: String, replacing old: Site? = nil) async {
        let login = Site.Login.ezviz(await account.login)
        let same = old ?? sites.first { $0.login.isSameRecorder(as: login) }
        let devices = EzvizCamera.numbered(found, after: same.map { $0.login.isSameRecorder(as: login) ? $0.devices : [] } ?? [])
        put(login, devices.map { Camera(channel: $0.number, name: $0.name) }, name: name, replacing: same) { id, cameras in
            Site(id: id, name: name, login: login, cameras: cameras, devices: devices, account: account)
        }
    }

    private func put(_ login: Site.Login, _ found: [Camera], name: String, replacing old: Site?, make: (Int, [Camera]) -> Site) {
        let old = old ?? sites.first { $0.login.isSameRecorder(as: login) }
        let id = old?.id ?? (sites.map(\.id).max() ?? -1) + 1
        // Keep the names and order from before if it's the same recorder.
        let before = old.map { $0.login.isSameRecorder(as: login) ? $0.models.map(\.camera) : [] } ?? []
        if let old { end(old) }
        let site = watched(make(id, merge(found, into: before, from: login.firstChannel)))
        if let i = sites.firstIndex(where: { $0.id == id }) { sites[i] = site } else { sites.append(site) }
        Keychain.set(login.secret, for: id)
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
        site.onLogin = { [weak self, weak site] in
            guard let self, let site, self.sites.contains(where: { $0 === site }) else { return } // or it's been removed
            Keychain.set(site.login.secret, for: site.id)
        }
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
        if !models.contains(where: \.isFloating) { Tailnet.shared.sleep() }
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
        let new = SharedCameras(sites: saved.map { site in
            var site = site
            site.ezviz = nil // of no use to them
            return site
        }, order: isMixed ? models.map(\.id) : nil, isPrivate: defaults.bool(forKey: Lock.key), theme: defaults.string(forKey: "theme") ?? "",
        accent: defaults.string(forKey: Accent.key), hint: defaults.string(forKey: Hint.key).flatMap(Hint.init))
        for site in sites {
            var password = new.isPrivate || site.loginRejected ? nil : site.login.secret
            if case .ezviz = site.login { password = nil } // widgets show the app's last pictures of these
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
            case .ezviz: saved.ezviz = site.devices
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
