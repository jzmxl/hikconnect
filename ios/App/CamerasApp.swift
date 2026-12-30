import SwiftUI

@main struct CamerasApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var store = CamerasApp.begin()
    @State private var lock = Lock()
    @AppStorage("theme") private var themeID = ""
    @AppStorage("look") private var look = Look.simple
    @Environment(\.scenePhase) private var phase

    private static func begin() -> Store {
        #if DEBUG
        // A test that broke off may have left anything behind.
        if ProcessInfo.processInfo.environment["START_AFRESH"] != nil, let id = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        #endif
        return Store()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if lock.isLocked {
                    LockView(lock: lock)
                } else if store.sites.isEmpty {
                    SetupView(store: store)
                } else {
                    GridView(store: store, lock: lock)
                }
            }
            .preferredColorScheme(.dark)
            .foregroundStyle(.white)
            .tint(Theme.named(themeID).accent)
            .environment(\.theme, .named(themeID))
            .environment(\.look, look)
            .onOpenURL { Wanted.shared.open($0) }
        }
        .onChange(of: phase, initial: true) {
            switch phase {
            case .active:
                if !lock.isLocked { store.start() }
                Task { await lock.opened() }
            case .background:
                store.recorder.stop()
                store.pause()
                lock.close()
            default: break
            }
        }
        .onChange(of: lock.isOn) { store.share() }
        .onChange(of: themeID) { store.share() }
        .onChange(of: lock.isLocked) { if !lock.isLocked { store.start() } }
    }
}
