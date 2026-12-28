import Observation
import Security
import UIKit

/// A camera as shown: its settings, its small stream and its last still.
@MainActor @Observable final class CameraModel: Identifiable {
    let id: Int
    var camera: Camera
    let stream: CameraStream
    private(set) var still: UIImage?
    private(set) var stillTakenAt: Date?
    @ObservationIgnored private var wasLive = false

    var aspect: Double { camera.aspect ?? 16 / 9 }
    var isLive: Bool { stream.state == .live }

    init(_ camera: Camera, login: NVRLogin, web: NVRWeb) {
        id = camera.channel
        self.camera = camera
        stream = CameraStream(channel: camera.channel, quality: .small, login: login, web: web)
        (still, stillTakenAt) = Stills.load(channel: camera.channel)
        stream.onStateChange = { [weak self] in self?.streamChanged() }
    }

    func status(at now: Date) -> String {
        if isLive { return "Live" }
        if let stillTakenAt { return age(now.timeIntervalSince(stillTakenAt)) }
        if case .waiting = stream.state { return "No picture" }
        return "Connecting"
    }

    /// When live video ends, its last picture becomes the still.
    private func streamChanged() {
        if wasLive, !isLive, let picture = stream.picture, let image = Stills.image(from: picture) {
            still = image
            stillTakenAt = .now
            Stills.save(image, channel: id)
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

/// The last picture from each camera, so there's something to see at once.
enum Stills {
    private static let folder = URL.cachesDirectory.appending(path: "stills")
    private static let context = CIContext()

    private static func file(_ channel: Int) -> URL { folder.appending(path: "\(channel).jpg") }

    static func load(channel: Int) -> (UIImage?, Date?) {
        guard let image = UIImage(contentsOfFile: file(channel).path(percentEncoded: false)) else { return (nil, nil) }
        let attributes = try? FileManager.default.attributesOfItem(atPath: file(channel).path(percentEncoded: false))
        return (image, attributes?[.modificationDate] as? Date)
    }

    static func image(from picture: CVPixelBuffer) -> UIImage? {
        let image = CIImage(cvPixelBuffer: picture)
        return context.createCGImage(image, from: image.extent).map { UIImage(cgImage: $0) }
    }

    static func save(_ image: UIImage, channel: Int) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.jpegData(compressionQuality: 0.8)?.write(to: file(channel), options: .atomic)
    }

    static func removeAll() { try? FileManager.default.removeItem(at: folder) }
}

/// Holds the NVR's details and the running cameras.
@MainActor @Observable final class Store {
    private struct Saved: Codable {
        var address: NVRAddress
        var user: String
        var cameras: [Camera]
        var loginRejected = false
    }

    private(set) var login: NVRLogin?
    private(set) var models: [CameraModel] = []
    /// The NVR turned our login down. Nothing connects until it's re-entered,
    /// because repeated wrong logins make the NVR lock the phone out.
    private(set) var loginRejected = false
    let recorder = Recorder()
    @ObservationIgnored private var web: NVRWeb?
    @ObservationIgnored private var isActive = false
    private static let key = "nvr"

    init() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let password = Keychain.password else { return }
        loginRejected = saved.loginRejected
        open(NVRLogin(address: saved.address, user: saved.user, password: password), cameras: saved.cameras)
    }

    /// Checks the login, then finds the cameras.
    func connect(_ login: NVRLogin) async throws {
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

        // Keep the names and order from before if it's the same NVR.
        let old = self.login?.address.host == login.address.host ? models.map(\.camera) : []
        var cameras = old.compactMap { before -> Camera? in
            guard let now = found.removeValue(forKey: before.channel) else { return nil }
            return Camera(channel: before.channel, name: before.name, aspect: now.aspect ?? before.aspect)
        }
        cameras += found.values.sorted { $0.channel < $1.channel }

        Keychain.password = login.password
        loginRejected = false
        open(login, cameras: cameras)
        save()
        if isActive { start() }
    }

    private func open(_ login: NVRLogin, cameras: [Camera]) {
        stop()
        web?.close()
        let web = NVRWeb(login: login)
        self.web = web
        self.login = login
        models = cameras.map { camera in
            let model = CameraModel(camera, login: login, web: web)
            model.stream.onFailure = { [weak self] in self?.failed($0) }
            return model
        }
    }

    func forget() {
        stop()
        web?.close()
        (login, models, web, loginRejected) = (nil, [], nil, false)
        Keychain.password = nil
        UserDefaults.standard.removeObject(forKey: Self.key)
        Stills.removeAll()
    }

    func rename(_ model: CameraModel, to name: String) {
        model.camera.name = name
        save()
    }

    func move(from: IndexSet, to: Int) {
        models.move(fromOffsets: from, toOffset: to)
        save()
    }

    func remove(at offsets: IndexSet) {
        for i in offsets { models[i].stream.stop() }
        models.remove(atOffsets: offsets)
        save()
    }

    func fullStream(for model: CameraModel) -> CameraStream? {
        guard let login, let web else { return nil }
        let stream = CameraStream(channel: model.id, quality: .full, login: login, web: web)
        stream.onStateChange = { [weak self, weak model, weak stream] in
            guard let self, let model, let picture = stream?.picture, model.camera.aspect == nil else { return }
            model.camera.aspect = Double(CVPixelBufferGetWidth(picture)) / Double(CVPixelBufferGetHeight(picture))
            self.save()
        }
        stream.onFailure = { [weak self] in self?.failed($0) }
        return stream
    }

    func playback(for model: CameraModel) -> Playback? {
        guard let login, let web else { return nil }
        let playback = Playback(channel: model.id, login: login, web: web)
        playback.onFailure = { [weak self] in self?.failed($0) }
        return playback
    }

    func start() {
        isActive = true
        guard !loginRejected else { return }
        for model in models { model.stream.start() }
    }

    func stop() { for model in models { model.stream.stop() } }

    func pause() {
        isActive = false
        stop()
    }

    private func failed(_ failure: StreamFailure) {
        guard failure == .badLogin, !loginRejected else { return }
        loginRejected = true
        stop()
        save()
    }

    private func save() {
        guard let login else { return }
        let saved = Saved(address: login.address, user: login.user, cameras: models.map(\.camera), loginRejected: loginRejected)
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: Self.key)
    }
}

enum Keychain {
    private static let item: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "nvr", kSecAttrAccount: "password",
    ]

    static var password: String? {
        get {
            var result: CFTypeRef?
            let query = item.merging([kSecReturnData: true]) { $1 }
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(item as CFDictionary)
            guard let newValue else { return }
            let new = item.merging([
                kSecValueData: Data(newValue.utf8), kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]) { $1 }
            SecItemAdd(new as CFDictionary, nil)
        }
    }
}
