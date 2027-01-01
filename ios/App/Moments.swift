import Observation
import SwiftUI

/// A place in a recording to come back to.
struct Moment: Codable, Identifiable, Equatable {
    var id = UUID()
    let camera: Int
    /// What it was called then, in case it's gone
    let cameraName: String
    /// By the phone's clock
    let at: Date
    var note = ""
}

@MainActor @Observable final class Moments {
    static let shared = Moments()
    private(set) var all: [Moment] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: Self.key) }
    }
    private static let key = "moments"
    private static let folder = URL.applicationSupportDirectory.appending(path: "moments")

    private init() {
        all = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Moment].self, from: $0) } ?? []
    }

    private static func file(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).jpg") }

    func add(_ camera: CameraModel, at time: Date, picture: CVPixelBuffer?) {
        let moment = Moment(camera: camera.id, cameraName: camera.camera.name, at: time), file = Self.file(moment.id), folder = Self.folder
        guard let picture else { return all.insert(moment, at: 0) }
        nonisolated(unsafe) let last = picture
        Task {
            await Task.detached(priority: .userInitiated) {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? Stills.small(from: last, width: 640)?.jpegData(compressionQuality: 0.8)?.write(to: file, options: [.atomic, .completeFileProtection])
            }.value
            all.insert(moment, at: 0)
        }
    }

    func remove(_ moment: Moment) {
        all.removeAll { $0.id == moment.id }
        try? FileManager.default.removeItem(at: Self.file(moment.id))
    }

    func note(_ text: String, on moment: Moment) {
        if let i = all.firstIndex(where: { $0.id == moment.id }) { all[i].note = String(text.prefix(80)) }
    }

    func picture(of moment: Moment) -> UIImage? { UIImage(contentsOfFile: Self.file(moment.id).path(percentEncoded: false)) }
}

struct MomentsView: View {
    let store: Store
    let onPick: (Moment) -> Void
    @State private var noting: Moment?
    @State private var note = ""
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let all = Moments.shared.all
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 12)], spacing: 16) {
                    ForEach(all) { card($0) }
                }
                .padding(16)
                if !all.isEmpty {
                    Text("These lead back to the recording, for as long as the recorder keeps it. To keep the video itself, play it and choose Save or send.")
                        .font(.footnote).foregroundStyle(Color.quiet).multilineTextAlignment(.center)
                        .padding(.horizontal, 28).padding(.bottom, 24)
                }
            }
            .overlay {
                if all.isEmpty {
                    ContentUnavailableView("No saved moments", systemImage: "star", description: Text("Tap the star while you’re playing a recording."))
                }
            }
            .background { Backdrop() }
            .navigationTitle("Saved moments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .alert("Note", isPresented: Binding { noting != nil } set: { if !$0 { noting = nil } }) {
                TextField("What was it?", text: $note)
                Button("Save") { if let noting { Moments.shared.note(note, on: noting) } }
                Button("Cancel", role: .cancel) {}
            }
        }
        .tint(theme.accent)
        .preferredColorScheme(.dark)
    }

    private func card(_ moment: Moment) -> some View {
        let camera = store.models.first { $0.id == moment.camera }
        return Button { onPick(moment) } label: {
            VStack(alignment: .leading, spacing: 6) {
                theme.surface
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        if let picture = Moments.shared.picture(of: moment) { Image(uiImage: picture).resizable().scaledToFill() } else {
                            Image(systemName: "star.fill").foregroundStyle(Color.quiet)
                        }
                    }
                    .clipShape(.rect(cornerRadius: look.corner(of: 16), style: .continuous))
                if !moment.note.isEmpty { Text(moment.note).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading) }
                Text(camera?.camera.name ?? moment.cameraName).font(moment.note.isEmpty ? .subheadline.weight(.semibold) : .footnote).lineLimit(1)
                Text("\(moment.at.formatted(.dateTime.day().month().year())), \(TimeText.here(moment.at))").font(.footnote).foregroundStyle(Color.quiet).lineLimit(1)
            }
            .foregroundStyle(.white)
        }
        .buttonStyle(Press(depth: 0.96))
        .disabled(camera == nil)
        .accessibilityIdentifier("moment")
        .contextMenu {
            Button("Add a note", systemImage: "pencil") { (note, noting) = (moment.note, moment) }
            Button("Delete", systemImage: "trash", role: .destructive) { withAnimation { Moments.shared.remove(moment) } }
        }
    }
}
