import SwiftUI

/// How each camera is doing: its pictures now, and whether it has recorded today.
struct HealthView: View {
    let store: Store
    @State private var roundup: Roundup
    @State private var last: [Int: (count: Int, bytes: Int, at: Date)] = [:]
    @State private var rates: [Int: (pictures: Double, bits: Double)] = [:]
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    init(store: Store) {
        self.store = store
        _roundup = State(initialValue: Roundup(store))
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.sites) { site in
                    Section(site.name) {
                        if site.loginRejected { Label("The login was turned down, so nothing connects", systemImage: "key.slash").foregroundStyle(.orange) }
                        ForEach(site.models) { row($0) }
                    }
                    .listRowBackground(theme.surface)
                }
                Section {} footer: {
                    Text("The bar is today, from midnight to midnight. The lit part has been recorded. Cameras that only record when something moves have gaps in it, which is as it should be.")
                }
            }
            .scrollContentBackground(.hidden)
            .background { Backdrop() }
            .navigationTitle("Camera health")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .tint(theme.accent)
        .preferredColorScheme(.dark)
        .task {
            roundup.look(at: [Roundup.now])
            while !Task.isCancelled {
                measure()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onDisappear { roundup.stop() }
    }

    private func measure() {
        for model in store.models {
            let now = (count: model.stream.count, bytes: model.stream.bytes, at: Date.now)
            if let old = last[model.id], now.at > old.at, now.count >= old.count {
                let passed = now.at.timeIntervalSince(old.at)
                rates[model.id] = (Double(now.count - old.count) / passed, Double(now.bytes - old.bytes) * 8 / passed)
            }
            last[model.id] = now
        }
    }

    private func row(_ model: CameraModel) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(model.camera.name).fontWeight(.semibold)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Circle().fill(model.isLive ? Color.live : model.sleeps ? Color.quiet : .orange).frame(width: 8, height: 8)
                    Text(model.sleeps && !model.isLive ? "Asleep, to save its battery" : model.status(at: .now)).font(.subheadline)
                }
            }
            Text(numbers(model)).font(.footnote).monospacedDigit().foregroundStyle(Color.quiet)
            if let playback = roundup.playback(of: model.id) {
                let today = NVRTime.startOfDay(playback.now), spans = playback.footage.filter { $0.end > today && $0.start < today + 86400 }
                RecordedStrip(spans: spans, day: today, now: playback.now).frame(height: 10)
                Text(recorded(spans, since: today, now: playback.now, isKnown: !roundup.pending.contains(model.id))).font(.footnote).foregroundStyle(Color.quiet)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("health-\(model.id)")
    }

    private func numbers(_ model: CameraModel) -> String {
        var parts: [String] = []
        if let picture = model.stream.picture { parts.append("\(CVPixelBufferGetWidth(picture)) × \(CVPixelBufferGetHeight(picture))") }
        if model.isLive, let rate = rates[model.id] {
            parts.append("\(Int(rate.pictures.rounded())) pictures a second")
            parts.append(rate.bits >= 1_000_000 ? String(format: "%.1f Mb/s", rate.bits / 1_000_000) : "\(Int(rate.bits / 1000)) kb/s")
        }
        let breaks = model.stream.breaks
        parts.append(breaks == 0 ? "no breaks" : breaks == 1 ? "1 break" : "\(breaks) breaks")
        return parts.joined(separator: ", ")
    }

    private func recorded(_ spans: [Footage], since start: Date, now: Date, isKnown: Bool) -> String {
        guard !spans.isEmpty else { return isKnown ? "Nothing recorded today" : "Looking at today’s recordings" }
        var length = 0.0
        for span in spans { length += min(span.end, now).timeIntervalSince(max(span.start, start)) }
        let passed: Double = max(1, now.timeIntervalSince(start))
        let latest = spans.map(\.end).max() ?? start
        let ago = now.timeIntervalSince(latest) < 1800 ? "" : ", the last at \(TimeText.short(latest))"
        let part = Int(min(100, (length / passed * 100).rounded()))
        return "\(part)% of today is recorded\(ago)"
    }
}

/// A day, with what was recorded lit
private struct RecordedStrip: View {
    let spans: [Footage]
    let day: Date
    let now: Date
    @Environment(\.theme) private var theme

    var body: some View {
        Canvas { context, size in
            func x(_ time: Date) -> Double { min(1, max(0, time.timeIntervalSince(day) / 86400)) * Double(size.width) }
            context.fill(Path(CGRect(x: 0, y: 0, width: x(now), height: Double(size.height))), with: .color(.white.opacity(0.14)))
            for span in spans {
                let left = x(span.start)
                context.fill(Path(CGRect(x: left, y: 0, width: max(1, x(span.end) - left), height: Double(size.height))), with: .color(theme.accent.opacity(0.85)))
            }
        }
        .background(.white.opacity(0.05))
        .clipShape(.capsule)
        .accessibilityHidden(true)
    }
}
