import SwiftUI

/// One camera at a time, full screen. It shows the small stream at once, then
/// swaps in the full-quality one when that's ready.
struct ViewerView: View {
    let store: Store
    @Binding var selection: Int
    let onClose: () -> Void

    @State private var full: CameraStream?
    @State private var showsBar = true
    @Environment(\.scenePhase) private var phase

    private var current: CameraModel? { store.models.first { $0.id == selection } }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(store.models) { model in
                    ZoomableCamera(model: model, full: full?.channel == model.id ? full : nil,
                                   isCurrent: model.id == selection,
                                   onTap: { withAnimation(.easeOut(duration: 0.15)) { showsBar.toggle() } },
                                   onClose: onClose)
                        .ignoresSafeArea()
                        .tag(model.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if showsBar, let current {
                HStack(spacing: 4) {
                    Button(action: onClose) {
                        Image(systemName: "chevron.left").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Back to all cameras")
                    Text(current.camera.name).font(.headline).lineLimit(1).accessibilityIdentifier("viewer-name")
                    Spacer()
                    Status(model: current, isFullQuality: full?.state == .live).font(.subheadline)
                }
                .padding(.leading, 4)
                .padding(.trailing, 16)
                .background(Color.black.opacity(0.72).ignoresSafeArea())
            }
        }
        .statusBarHidden(!showsBar)
        .persistentSystemOverlays(showsBar ? .automatic : .hidden)
        .onChange(of: selection, initial: true) { sharpen() }
        .onChange(of: phase) {
            if phase == .background { full?.stop() } else if phase == .active { full?.start() }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear {
            full?.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func sharpen() {
        full?.stop()
        full = current.flatMap(store.fullStream)
        if !store.loginRejected { full?.start() }
    }
}
