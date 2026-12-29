import SwiftUI

/// Everything that moved in a day, latest first, to play from.
struct MotionList: View {
    let playback: Playback
    let frigate: Frigate?
    /// Its name
    let camera: String
    @State var day: Date
    let onPick: (Date) -> Void
    @State private var only: Motion.Kind?
    @State private var isLooking = true
    @State private var clip: Clip?
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    private var all: [Motion] { playback.motion(on: day) }
    private var kinds: [Motion.Kind] { Motion.Kind.allCases.filter { kind in all.contains { $0.known.contains(kind) } } }
    private var shown: [Motion] { all.reversed().filter { only == nil || $0.known.contains(only!) } }

    var body: some View {
        NavigationStack {
            List(shown, id: \.self) { motion in
                HStack(spacing: 6) {
                    Button { onPick(motion.span.start - 3) } label: { row(motion) }.accessibilityIdentifier("motion")
                    Button { clip = playback.clip(of: motion, camera: camera) } label: {
                        Image(systemName: "square.and.arrow.up").foregroundStyle(theme.accent).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Save or send")
                }
                .buttonStyle(.borderless) // or a tap anywhere on the row would press both
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 6))
                .listRowBackground(theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(theme.background)
            .overlay {
                if all.isEmpty {
                    if isLooking { ProgressView() } else { Text(frigate == nil ? "No motion found on this day" : "No events on this day").foregroundStyle(Color.quiet) }
                }
            }
            .safeAreaInset(edge: .top) { if kinds.count > 1 { filter } }
            .navigationTitle(TimeText.day(day, now: playback.now))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { day -= 86400 } label: { Image(systemName: "chevron.left") }.accessibilityLabel("Day before")
                    Button { day = min(day + 86400, playback.now) } label: { Image(systemName: "chevron.right") }
                        .disabled(NVRTime.startOfDay(day) >= NVRTime.startOfDay(playback.now))
                        .accessibilityLabel("Day after")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(theme.accent)
        .clip($clip, from: playback, frigate: frigate)
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
        .task(id: day) {
            (only, isLooking) = (nil, true)
            await playback.look(at: day)
            // The motion comes a little after the footage.
            try? await Task.sleep(for: .seconds(6))
            isLooking = false
        }
    }

    private func row(_ motion: Motion) -> some View {
        HStack(spacing: 14) {
            if let seen = motion.seen, let frigate {
                SeenPicture(seen: seen, frigate: frigate).frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text(seen.name).foregroundStyle(.white)
                    Text(seen.detail).font(.footnote).foregroundStyle(Color.quiet).lineLimit(2)
                }
            } else {
                plain(motion)
            }
            Spacer()
            Text(TimeText.time(motion.span.start)).monospacedDigit().foregroundStyle(Color.quiet)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func plain(_ motion: Motion) -> some View {
        HStack(spacing: 14) {
            Image(systemName: motion.known.first?.symbol ?? "figure.walk.motion").foregroundStyle(theme.accent).frame(width: 28)
            Text(motion.known.map(\.name).formatted(.list(type: .and))).foregroundStyle(.white)
        }
    }

    private var filter: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("All", isOn: only == nil) { only = nil }
                ForEach(kinds, id: \.self) { kind in chip(kind.name, isOn: only == kind) { only = kind } }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .background(theme.background)
    }

    private func chip(_ text: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(text, action: action)
            .font(.subheadline.weight(isOn ? .semibold : .regular))
            .foregroundStyle(isOn ? Color.black : .white)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(isOn ? theme.accent : theme.surface, in: .capsule)
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

extension Motion.Kind {
    var name: String {
        switch self {
        case .visitor: "Visitor"
        case .person: "Person"
        case .vehicle: "Vehicle"
        case .animal: "Animal"
        case .package: "Package"
        case .other: "Motion"
        }
    }

    var symbol: String {
        switch self {
        case .visitor: "bell.fill"
        case .person: "figure.walk"
        case .vehicle: "car.fill"
        case .animal: "pawprint.fill"
        case .package: "shippingbox.fill"
        case .other: "figure.walk.motion"
        }
    }
}
