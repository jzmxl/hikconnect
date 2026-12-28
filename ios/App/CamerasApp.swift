import SwiftUI

@main struct CamerasApp: App {
    @State private var store = Store()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if store.login == nil { SetupView(store: store) } else { GridView(store: store) }
            }
            .preferredColorScheme(.dark)
            .tint(.white)
        }
        .onChange(of: phase, initial: true) {
            switch phase {
            case .active: store.start()
            case .background: store.pause()
            default: break
            }
        }
    }
}
