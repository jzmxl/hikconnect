import SwiftUI

struct GridView: View {
    let store: Store
    let lock: Lock
    @State private var open: Int?
    @State private var showsSettings = false
    @Environment(\.horizontalSizeClass) private var width

    var body: some View {
        NavigationStack {
            ScrollView {
                if store.loginRejected {
                    VStack(spacing: 14) {
                        Text("The NVR no longer accepts the saved login, so the cameras are paused.")
                            .multilineTextAlignment(.center)
                        Button("Update login") { showsSettings = true }.buttonStyle(.bordered)
                    }
                    .padding(24)
                }
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(store.models) { model in
                        Button { open = model.id } label: { Tile(model: model) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("camera-\(model.id)")
                    }
                }
                .padding(.horizontal, 8)
            }
            .background(.black)
            .overlay(alignment: .bottom) { RecorderMessage(recorder: store.recorder).padding(.bottom, 16) }
            .navigationTitle("Cameras")
            .toolbarBackground(.black, for: .navigationBar)
            .toolbar {
                Button("Settings", systemImage: "gearshape") { showsSettings = true }
            }
        }
        .fullScreenCover(isPresented: Binding { open != nil } set: { if !$0 { open = nil } }) {
            ViewerView(store: store, selection: Binding { open ?? 0 } set: { open = $0 }) { open = nil }
        }
        .sheet(isPresented: $showsSettings) { SettingsView(store: store, lock: lock) }
    }

    private var columns: [GridItem] {
        let count = store.models.count < 2 ? 1 : width == .regular ? 3 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
    }
}

private struct Tile: View {
    let model: CameraModel

    var body: some View {
        VStack(spacing: 6) {
            Color(white: 0.055)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    ZStack {
                        if let still = model.still { Image(uiImage: still).resizable() }
                        LiveVideo(stream: model.stream).opacity(model.isLive ? 1 : 0)
                    }
                    .aspectRatio(model.aspect, contentMode: .fit)
                }
                .clipShape(.rect(cornerRadius: 8))
            HStack(spacing: 8) {
                Text(model.camera.name).lineLimit(1)
                Spacer(minLength: 0)
                Status(model: model)
            }
            .font(.subheadline)
            .padding(.horizontal, 4)
        }
        .contentShape(.rect)
    }
}

/// "Live", or how old the picture is.
struct Status: View {
    let model: CameraModel
    var isFullQuality = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 6) {
                if model.isLive || isFullQuality {
                    Circle().fill(Color(red: 0.19, green: 0.82, blue: 0.35)).frame(width: 7, height: 7)
                }
                Text(isFullQuality ? "Live, full quality" : model.status(at: context.date))
                    .foregroundStyle(Color(white: 0.62))
                    .monospacedDigit()
            }
            .fixedSize()
        }
    }
}
