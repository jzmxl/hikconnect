import Observation
import UIKit

/// What's kept between launches, all but the password.
struct SavedFrigate: Codable, Equatable {
    var address: FrigateAddress
    /// Empty when Frigate doesn't ask for a login.
    var user = ""
    /// Frigate's name for the camera, and which one that is here.
    var camera: String
    var model: Int
}

enum FrigateProblem: Error {
    case unreachable, notFrigate, needsLogin, badLogin

    var message: String {
        switch self {
        case .unreachable: "Can’t reach Frigate there. Check the address. Away from home, turn on Tailscale in Settings, or your VPN."
        case .notFrigate: "Something answered, but it wasn’t Frigate. Check the number after the colon."
        case .needsLogin: "This Frigate asks for a login. Enter its username and password."
        case .badLogin: "Frigate didn’t accept that username and password."
        }
    }
}

/// Talks to Frigate, logging in if it asks.
final class FrigateWeb: Sendable {
    let address: FrigateAddress
    private let user: String
    private let password: String
    /// Remembers the login's cookie, but only while the app runs.
    private let session: WebSession
    @MainActor private var isRejected = false

    init(address: FrigateAddress, user: String, password: String) {
        (self.address, self.user, self.password) = (address, user, password)
        let place = URLComponents(string: address.text)
        session = WebSession(host: place?.host ?? "", port: place?.port ?? (place?.scheme == "https" ? 443 : 80), timeout: 8)
    }

    func close() { session.close() }

    @MainActor func get(_ url: URL) async throws -> Data {
        var (data, status) = try await fetch(URLRequest(url: url))
        if status == 401 {
            // A wrong login is tried once, or Frigate would stop answering.
            guard !user.isEmpty else { throw FrigateProblem.needsLogin }
            guard !isRejected else { throw FrigateProblem.badLogin }
            try await logIn()
            (data, status) = try await fetch(URLRequest(url: url))
        }
        guard status == 200 else { throw FrigateProblem.notFrigate }
        return data
    }

    @MainActor private func logIn() async throws {
        var request = URLRequest(url: address.login)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["user": user, "password": password])
        let (_, status) = try await fetch(request)
        guard status == 200 else {
            isRejected = [400, 401, 403].contains(status)
            throw FrigateProblem.badLogin
        }
    }

    private func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        guard let (data, response) = try? await session.data(for: request) else { throw FrigateProblem.unreachable }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func cameras() async throws -> [String] {
        guard let names = FrigateReply.cameras(try await get(address.config)) else { throw FrigateProblem.notFrigate }
        return names
    }
}

/// Who and what Frigate has seen on one of the cameras.
@MainActor @Observable final class Frigate: SightingSource {
    /// Frigate has no recorder number to keep its password under.
    static let keychainID = -1

    let saved: SavedFrigate
    /// The last few to come, if that was today or so, latest last.
    private(set) var recent: [Sighting] = []
    var latest: Sighting? { recent.last }
    @ObservationIgnored private let web: FrigateWeb
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private let pictures = NSCache<NSString, UIImage>()

    init(_ saved: SavedFrigate, password: String) {
        self.saved = saved
        web = FrigateWeb(address: saved.address, user: saved.user, password: password)
        pictures.countLimit = 300
    }

    nonisolated func sightings(from: Date, to: Date) async -> [Sighting]? { await ask(from, to, limit: 500) }

    private func ask(_ from: Date, _ to: Date, limit: Int) async -> [Sighting]? {
        guard let data = try? await web.get(saved.address.events(camera: saved.camera, from: from, to: to, limit: limit)) else { return nil }
        return FrigateReply.sightings(data)
    }

    /// Small, and cropped to who it was.
    func picture(of seen: Sighting) async -> UIImage? {
        if let known = pictures.object(forKey: seen.id as NSString) { return known }
        guard let data = try? await web.get(saved.address.thumbnail(seen.id)), let image = UIImage(data: data) else { return nil }
        // A better one may be found while they're still there.
        if seen.end != nil { pictures.setObject(image, forKey: seen.id as NSString) }
        return image
    }

    func start() {
        guard watching == nil else { return }
        watching = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let found = await self.ask(.now - 86400, .now + 60, limit: 3), !Task.isCancelled, self.recent != found { self.recent = found }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stop() {
        watching?.cancel()
        watching = nil
    }

    func end() {
        stop()
        web.close()
    }
}
