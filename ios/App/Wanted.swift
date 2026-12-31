import AppIntents
import Observation
import UIKit

/// A camera chosen outside the app, waiting for its screen to open.
@MainActor @Observable final class Wanted {
    static let shared = Wanted()
    private(set) var visit: Visit?

    struct Visit: Equatable {
        let camera: Int
        /// To play from, by the phone's clock. Live if there's none.
        var moment: Date?
        /// How long what happened then took, if that's known.
        var length: TimeInterval?
        /// Each is a new one, even to the same camera.
        fileprivate let id = UUID()
    }

    func show(_ camera: Int, at moment: Date? = nil, length: TimeInterval? = nil) { visit = Visit(camera: camera, moment: moment, length: length) }

    /// The visit, if it's to this camera. It's over once taken.
    func take(_ camera: Int) -> Visit? {
        guard let visit, visit.camera == camera else { return nil }
        self.visit = nil
        return visit
    }

    func forget() { visit = nil }

    func open(_ url: URL) {
        guard let link = CameraLink(url), let found = link.find(in: SharedCameras.read().entities, id: \.id, name: \.name) else { return }
        show(found.id, at: link.moment)
    }

    /// Shown when the app's icon is held down.
    static func shortcut(to id: Int, name: String) -> UIApplicationShortcutItem {
        UIApplicationShortcutItem(type: "camera", localizedTitle: name, localizedSubtitle: nil,
                                  icon: UIApplicationShortcutIcon(systemImageName: "video"), userInfo: ["id": id as NSNumber])
    }

    func open(_ item: UIApplicationShortcutItem) {
        if let id = (item.userInfo?["id"] as? NSNumber)?.intValue { show(id) }
    }
}

struct OpenCamera: OpenIntent {
    static let title: LocalizedStringResource = "Open Camera"
    static let description = IntentDescription("Shows a camera live.")

    @Parameter(title: "Camera") var target: CameraEntity

    @MainActor func perform() async throws -> some IntentResult {
        Wanted.shared.show(target.id)
        return .result()
    }
}

struct Shortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenCamera(), phrases: [
            "Open \(\.$target) in \(.applicationName)",
            "Show \(\.$target) in \(.applicationName)",
            "Open a camera in \(.applicationName)",
        ], shortTitle: "Open Camera", systemImageName: "video")
    }
}

/// SwiftUI has no way of its own to say which shortcut was chosen.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { Wanted.shared.open(item) }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_: UIWindowScene, performActionFor item: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        Wanted.shared.open(item)
        completionHandler(true)
    }
}
