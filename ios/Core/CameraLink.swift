import Foundation

/// What a `cameras-viewer://` address asks for, such as `camera/2`,
/// `camera/Front%20door` or `camera/2?at=1735470000`.
struct CameraLink: Equatable {
    /// Its number or its name.
    var camera: String
    /// Plays from this moment, or shows it live if there's none.
    var moment: Date?

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.host == "camera" else { return nil }
        camera = parts.path.split(separator: "/").joined(separator: "/")
        guard !camera.isEmpty else { return nil }
        moment = parts.queryItems?.first { $0.name == "at" }?.value.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    /// Which one of these is meant: the first with the number, or else the name.
    func find<T>(in all: [T], id: (T) -> Int, name: (T) -> String) -> T? {
        all.first { Int(camera) == id($0) } ?? all.first { name($0).localizedCaseInsensitiveCompare(camera) == .orderedSame }
    }
}
