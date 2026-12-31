import AppIntents
import SwiftUI
import WidgetKit

@main struct CameraWidgets: WidgetBundle {
    var body: some Widget {
        CameraWidget()
        SeveralCamerasWidget()
    }
}

/// One camera's latest picture. On the Lock Screen, a way straight to it.
struct CameraWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "camera", intent: ChooseCamera.self, provider: Pictures<ChooseCamera>()) { CameraView(entry: $0) }
            .configurationDisplayName("Camera")
            .description("The latest picture from one camera. Tap it to watch live.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline])
            .contentMarginsDisabled()
    }
}

struct SeveralCamerasWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "cameras", intent: ChooseCameras.self, provider: Pictures<ChooseCameras>()) { SeveralCamerasView(entry: $0) }
            .configurationDisplayName("Cameras")
            .description("The latest pictures from several cameras. Tap one to watch it live.")
            .supportedFamilies([.systemMedium, .systemLarge, .systemExtraLarge])
            .contentMarginsDisabled()
    }
}

// MARK: Choosing

protocol CameraChoice: WidgetConfigurationIntent {
    /// What was chosen, or else the first ones.
    func cameras(of all: [CameraEntity], in family: WidgetFamily) -> [CameraEntity]
}

struct ChooseCamera: CameraChoice {
    static let title: LocalizedStringResource = "Choose Camera"
    @Parameter(title: "Camera") var camera: CameraEntity?

    func cameras(of all: [CameraEntity], in _: WidgetFamily) -> [CameraEntity] {
        // By its name now, which may have changed
        Array((all.filter { $0.id == camera?.id } + all.prefix(1)).prefix(1))
    }
}

struct ChooseCameras: CameraChoice {
    static let title: LocalizedStringResource = "Choose Cameras"
    @Parameter(title: "Cameras") var cameras: [CameraEntity]?

    func cameras(of all: [CameraEntity], in family: WidgetFamily) -> [CameraEntity] {
        let chosen = (cameras ?? []).compactMap { camera in all.first { $0.id == camera.id } }
        return Array((chosen.isEmpty ? all : chosen).prefix(family == .systemMedium ? 2 : family == .systemLarge ? 6 : 8))
    }
}

struct RefreshPictures: AppIntent {
    static let title: LocalizedStringResource = "Refresh Pictures"
    static let isDiscoverable = false

    /// Widgets are always made again after this.
    func perform() async throws -> some IntentResult { .result() }
}

// MARK: Making

struct Shot: Identifiable {
    let camera: CameraEntity
    var picture: UIImage?
    var takenAt: Date?
    var id: Int { camera.id }
}

struct PicturesEntry: TimelineEntry {
    let date: Date
    var shots: [Shot] = []
    var isPrivate = false
    var theme = Theme.named("")
}

struct Pictures<Choice: CameraChoice>: AppIntentTimelineProvider {
    func placeholder(in _: Context) -> PicturesEntry { PicturesEntry(date: .now) }

    func snapshot(for choice: Choice, in context: Context) async -> PicturesEntry { entry(choice, context, SharedCameras.read()) }

    func timeline(for choice: Choice, in context: Context) async -> Timeline<PicturesEntry> {
        let shared = SharedCameras.read()
        let isPlain = [.accessoryCircular, .accessoryRectangular, .accessoryInline].contains(context.family)
        guard !shared.isPrivate, !shared.sites.isEmpty, !isPlain else { return Timeline(entries: [entry(choice, context, shared)], policy: .never) }
        await Snapshots.take(choice.cameras(of: shared.entities, in: context.family).map(\.id), in: shared)
        return Timeline(entries: [entry(choice, context, shared)], policy: .after(.now + 1800))
    }

    private func entry(_ choice: Choice, _ context: Context, _ shared: SharedCameras) -> PicturesEntry {
        let cameras = choice.cameras(of: shared.entities, in: context.family)
        let shots = cameras.map { camera in
            guard !shared.isPrivate else { return Shot(camera: camera) }
            let (picture, takenAt) = Stills.load(camera.id, width: cameras.count > 2 ? 500 : 900)
            return Shot(camera: camera, picture: picture, takenAt: takenAt)
        }
        return PicturesEntry(date: .now, shots: shots, isPrivate: shared.isPrivate, theme: .named(shared.theme).wearing(shared.accent ?? "", shared.hint ?? .off))
    }
}

// MARK: Showing

struct CameraView: View {
    let entry: PicturesEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let shot = entry.shots.first
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "video.fill").font(.title2)
                }
                .accessibilityLabel(shot?.camera.name ?? "Cameras")
            case .accessoryInline: Label(shot?.camera.name ?? "Cameras", systemImage: "video.fill")
            case .accessoryRectangular:
                Label(shot?.camera.name ?? "Cameras", systemImage: "video.fill").font(.headline).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            default:
                if let shot { ShotView(shot: shot, entry: entry, isAlone: true) } else { Nothing() }
            }
        }
        .foregroundStyle(.white)
        .widgetURL(shot?.camera.url)
        .containerBackground(entry.theme.background, for: .widget)
    }
}

struct SeveralCamerasView: View {
    let entry: PicturesEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let columns = entry.shots.count < 2 ? 1 : family == .systemExtraLarge && entry.shots.count > 4 ? 3 : 2
        let rows = stride(from: 0, to: entry.shots.count, by: columns).map { Array(entry.shots[$0..<min($0 + columns, entry.shots.count)]) }
        VStack(spacing: 2) {
            if rows.isEmpty { Nothing() }
            ForEach(rows, id: \.first?.id) { row in
                HStack(spacing: 2) {
                    ForEach(row) { shot in Link(destination: shot.camera.url) { ShotView(shot: shot, entry: entry, isAlone: false) } }
                }
            }
        }
        .overlay(alignment: .topTrailing) { if !entry.isPrivate, !rows.isEmpty { RefreshButton() } }
        .foregroundStyle(.white)
        .containerBackground(entry.theme.background, for: .widget)
    }
}

/// A picture with whose it is and when it was taken: it's never live.
private struct ShotView: View {
    let shot: Shot
    let entry: PicturesEntry
    let isAlone: Bool

    var body: some View {
        entry.theme.surface
            .overlay {
                if let picture = shot.picture {
                    Image(uiImage: picture).resizable().inFullColour().scaledToFill()
                } else {
                    Image(systemName: entry.isPrivate ? "lock.fill" : "video.fill").font(.title2).foregroundStyle(Color.quiet)
                }
            }
            .clipped()
            .overlay(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(shot.camera.name).font(isAlone ? .subheadline : .caption).fontWeight(.semibold).lineLimit(1)
                    if let takenAt = shot.takenAt {
                        // The day too: a picture may be older than it looks.
                        Text(takenAt, format: .dateTime.weekday().hour().minute()).font(isAlone ? .caption : .caption2).monospacedDigit().opacity(0.85)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isAlone ? 14 : 10)
                .padding(.bottom, isAlone ? 12 : 8)
                .padding(.top, 24)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .topTrailing) { if isAlone, !entry.isPrivate { RefreshButton() } }
            .accessibilityElement(children: .contain)
    }
}

private struct RefreshButton: View {
    var body: some View {
        Button(intent: RefreshPictures()) {
            Image(systemName: "arrow.clockwise").font(.footnote.weight(.semibold))
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.5), in: .circle)
                .padding(10)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Refresh")
    }
}

/// No cameras yet, or no way to know of them.
private struct Nothing: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "video.fill").font(.title2)
            Text(Shared.group == nil ? "Open Cameras" : "Open Cameras to set up").font(.footnote).multilineTextAlignment(.center)
        }
        .foregroundStyle(Color.quiet)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension Image {
    /// Even on a Home Screen whose icons are tinted.
    @ViewBuilder func inFullColour() -> some View {
        if #available(iOS 18, *) { widgetAccentedRenderingMode(.fullColor) } else { self }
    }
}
