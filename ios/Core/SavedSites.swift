import Foundation

/// A recorder as it's kept between launches, all but its password. An EZVIZ
/// account counts as one.
struct SavedSite: Codable, Equatable {
    var id: Int
    var name: String
    /// A Hikvision recorder has an address, and a Reolink one a UID.
    var address: NVRAddress?
    var uid: String?
    var user: String
    var cameras: [Camera]
    var loginRejected = false
    /// A Reolink recorder that needs a connection for each camera.
    var isApart: Bool?
    /// What an EZVIZ account has.
    var ezviz: [EzvizCamera]?

    /// Before there could be several, there was one, kept differently.
    private struct Only: Decodable {
        var address: NVRAddress
        var user: String
        var cameras: [Camera]
        var loginRejected: Bool?
    }

    static func read(_ data: Data?, orOld old: Data?) -> [SavedSite] {
        if let data, let sites = try? JSONDecoder().decode([SavedSite].self, from: data) { return sites }
        guard let old, let only = try? JSONDecoder().decode(Only.self, from: old) else { return [] }
        return [SavedSite(id: 0, name: "Home", address: only.address, user: only.user, cameras: only.cameras, loginRejected: only.loginRejected ?? false)]
    }
}

/// Whether none of them has a name of its own yet.
func areUnnamed(_ cameras: [Camera], from first: Int = 0) -> Bool {
    !cameras.isEmpty && cameras.allSatisfy { $0.name == Camera.unnamed($0.channel, from: first) }
}

/// The cameras as they are, once a recorder says what they're called.
/// Names the person gave stay. Empty sockets that were only guessed at go.
func named(_ cameras: [Camera], by found: [Camera], from first: Int = 0) -> [Camera] {
    let names = Dictionary(found.map { ($0.channel, $0.name) }) { $1 }
    guard !found.isEmpty, !areUnnamed(found, from: first) else { return cameras }
    return cameras.compactMap { camera in
        guard camera.name == Camera.unnamed(camera.channel, from: first) else { return camera }
        guard let name = names[camera.channel] else { return camera.aspect == nil ? nil : camera }
        return Camera(channel: camera.channel, name: name, aspect: camera.aspect)
    }
}

/// The cameras just found, with the names and order the person gave them before.
func merge(_ found: [Camera], into old: [Camera], from first: Int = 0) -> [Camera] {
    var new = Dictionary(found.map { ($0.channel, $0) }) { $1 }
    let kept = old.compactMap { before -> Camera? in
        guard let now = new.removeValue(forKey: before.channel) else { return nil }
        return Camera(channel: before.channel, name: before.name == Camera.unnamed(before.channel, from: first) ? now.name : before.name, aspect: now.aspect ?? before.aspect)
    }
    return kept + new.values.sorted { $0.channel < $1.channel }
}

/// Things in the order the person gave them. Any they haven't placed come last.
func arranged<T>(_ all: [T], by order: [Int], id: (T) -> Int) -> [T] {
    let places = Dictionary(order.enumerated().map { ($1, $0) }) { first, _ in first }
    return all.enumerated().sorted { a, b in
        (places[id(a.element)] ?? .max, a.offset) < (places[id(b.element)] ?? .max, b.offset)
    }.map(\.element)
}

extension Array {
    /// Takes one out and puts it where another was. The ones between shuffle along.
    mutating func move(_ from: Int, to place: Int) { insert(remove(at: from), at: place) }
}
