import Foundation

/// A recorder as it's kept between launches, all but its password.
struct SavedSite: Codable, Equatable {
    var id: Int
    var name: String
    /// A Hikvision recorder has an address, and a Reolink one a UID.
    var address: NVRAddress?
    var uid: String?
    var user: String
    var cameras: [Camera]
    var loginRejected = false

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

/// The cameras just found, with the names and order the person gave them before.
func merge(_ found: [Camera], into old: [Camera]) -> [Camera] {
    var new = Dictionary(found.map { ($0.channel, $0) }) { $1 }
    let kept = old.compactMap { before -> Camera? in
        guard let now = new.removeValue(forKey: before.channel) else { return nil }
        return Camera(channel: before.channel, name: before.name, aspect: now.aspect ?? before.aspect)
    }
    return kept + new.values.sorted { $0.channel < $1.channel }
}
