import AppIntents
import Observation
import UIKit

/// A camera chosen outside the app, waiting for its screen to open.
@MainActor @Observable final class Wanted {
    static let shared = Wanted()
    var camera: Int?

    func open(_ url: URL) {
        if url.host() == "camera" { camera = Int(url.lastPathComponent) }
    }

    /// Shown when the app's icon is held down.
    static func shortcut(to id: Int, name: String) -> UIApplicationShortcutItem {
        UIApplicationShortcutItem(type: "camera", localizedTitle: name, localizedSubtitle: nil,
                                  icon: UIApplicationShortcutIcon(systemImageName: "video"), userInfo: ["id": id as NSNumber])
    }

    func open(_ item: UIApplicationShortcutItem) { camera = (item.userInfo?["id"] as? NSNumber)?.intValue }
}

struct OpenCamera: OpenIntent {
    static let title: LocalizedStringResource = "Open Camera"
    static let description = IntentDescription("Shows a camera live.")

    @Parameter(title: "Camera") var target: CameraEntity

    @MainActor func perform() async throws -> some IntentResult {
        Wanted.shared.camera = target.id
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
