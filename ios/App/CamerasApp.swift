import SwiftUI

@main struct CamerasApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var store = CamerasApp.begin()
    @State private var lock = Lock()
    @AppStorage("theme") private var themeID = ""
    @AppStorage(Accent.key) private var accent = ""
    @AppStorage(Hint.key) private var hint = Hint.off
    @AppStorage(Theme.personKey) private var person = ""
    @AppStorage(Look.key) private var look = Look.bold
    @Environment(\.scenePhase) private var phase

    private var theme: Theme { .named(themeID).wearing(accent, hint, person: person) }

    private static func begin() -> Store {
        #if DEBUG
        // A test that broke off may have left anything behind.
        if ProcessInfo.processInfo.environment["START_AFRESH"] != nil, let id = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        Freeze.watch()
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
            .lettered(look)
            .preferredColorScheme(.dark)
            .foregroundStyle(.white)
            .tint(theme.accent)
            .environment(\.theme, theme)
            .environment(\.look, look)
            .task(id: theme) { // for the widgets, once someone has settled on a colour
                guard (try? await Task.sleep(for: .seconds(0.5))) != nil else { return }
                store.share()
            }
            .onOpenURL { Wanted.shared.open($0) }
            .onChange(of: phase, initial: true) { _, phase in PrivacyWindow.shared.isOn = phase != .active && Taste.now.hidesInSwitcher }
        }
        .onChange(of: phase, initial: true) {
            switch phase {
            case .active:
                Away.shared.cameBack()
                Tailnet.shared.wake()
                if !lock.isLocked { store.start() }
                Task { await lock.opened() }
            case .background:
                Away.shared.left()
                store.recorder.stop()
                store.pause()
                lock.close()
            default: break
            }
        }
        .onChange(of: lock.isOn) { store.share() }
        .onChange(of: lock.isLocked) { if !lock.isLocked { store.start() } }
    }
}
