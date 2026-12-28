import SwiftUI

struct SettingsView: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsRemoval = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.models) { model in
                        TextField("Name", text: Binding { model.camera.name } set: { store.rename(model, to: $0) })
                    }
                    .onMove(perform: store.move)
                    .onDelete(perform: store.remove)
                } header: {
                    Text("Cameras")
                } footer: {
                    Text("Tap a name to change it. Use Edit to reorder or hide cameras.")
                }
                Section("NVR") {
                    NavigationLink("Change login or find cameras again") {
                        SetupView(store: store) { dismiss() }.navigationTitle("NVR login")
                    }
                    Button("Remove NVR from this phone", role: .destructive) { confirmsRemoval = true }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Remove the NVR’s address, login and saved pictures from this phone?",
                                isPresented: $confirmsRemoval, titleVisibility: .visible) {
                Button("Remove NVR", role: .destructive) {
                    dismiss()
                    store.forget()
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
