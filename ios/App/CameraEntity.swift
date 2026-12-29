import AppIntents

/// A camera, as chosen in widgets, Siri and Shortcuts.
struct CameraEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Camera"
    static let defaultQuery = CameraQuery()

    let id: Int
    let name: String
    /// Which recorder it's on, if there are several.
    let house: String?

    var displayRepresentation: DisplayRepresentation {
        house.map { DisplayRepresentation(title: "\(name)", subtitle: "\($0)") } ?? DisplayRepresentation(title: "\(name)")
    }

    /// What opens it in the app.
    var url: URL { URL(string: "cameras-viewer://camera/\(id)")! }
}

struct CameraQuery: EntityQuery {
    func entities(for ids: [Int]) async throws -> [CameraEntity] {
        let all = SharedCameras.read().entities
        return ids.compactMap { id in all.first { $0.id == id } }
    }

    func suggestedEntities() async throws -> [CameraEntity] { SharedCameras.read().entities }

    func defaultResult() async -> CameraEntity? { SharedCameras.read().entities.first }
}

extension SharedCameras {
    var entities: [CameraEntity] {
        let all = sites.flatMap { site in
            site.cameras.map { CameraEntity(id: site.id * 1000 + $0.channel, name: $0.name, house: sites.count > 1 ? site.name : nil) }
        }
        return arranged(all, by: order ?? [], id: \.id)
    }
}
