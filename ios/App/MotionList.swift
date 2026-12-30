import SwiftUI

/// Everything that moved in a day, latest first, to play from.
struct MotionList: View {
    let playback: Playback
    let frigate: Frigate?
    /// Its name
    let camera: String
    @State var day: Date
    /// What to send to whoever can help, if it takes long
    let details: () -> String?
    let onPick: (Date) -> Void
    @State private var isSlow = false
    @State private var isLooking = true
    @State private var clip: Clip?
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let shown = Array(playback.motion(on: day).reversed()), choices = playback.choices(on: day)
        let isSearching = playback.searching.contains(NVRTime.startOfDay(day))
        NavigationStack {
            List {
                ForEach(shown, id: \.self) { motion in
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
                // The latest comes first, and the rest after it.
                if isSearching, !shown.isEmpty {
                    HStack(spacing: 10) { ProgressView(); Text("Looking further back").foregroundStyle(Color.quiet) }
                        .listRowBackground(theme.surface)
                }
                if isSlow, !shown.isEmpty { CopyDetails(details: details).listRowBackground(theme.surface) }
            }
            .scrollContentBackground(.hidden)
            .background(theme.background)
            .overlay {
                if shown.isEmpty {
                    if isLooking || isSearching {
                        VStack(spacing: 14) { ProgressView(); Text("Looking through the day").foregroundStyle(Color.quiet)
                            if isSlow { CopyDetails(details: details) }
                        }
                    } else { Text(nothing).foregroundStyle(Color.quiet) }
                }
            }
            .safeAreaInset(edge: .top) { if choices.count > 1 { filter(choices) } }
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
        .task(id: isSearching) {
            guard isSearching, (try? await Task.sleep(for: .seconds(10))) != nil else { return }
            isSlow = true
        }
        .task(id: day) {
            isLooking = true
            await playback.look(at: day)
            // The motion is looked for a little after the footage.
            try? await Task.sleep(for: .seconds(2))
            isLooking = false
        }
    }

    private func row(_ motion: Motion) -> some View {
        HStack(spacing: 14) {
            if let seen = motion.seen, let frigate {
                SeenPicture(seen: seen, frigate: frigate).frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text(seen.name).foregroundStyle(.white)
                    Text(seen.detail).font(.footnote).foregroundStyle(Color.quiet).lineLimit(2).multilineTextAlignment(.leading)
                }
            } else {
                plain(motion)
            }
            Spacer()
            Text(TimeText.time(motion.span.start)).monospacedDigit().foregroundStyle(Color.quiet).lineLimit(1).fixedSize()
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func plain(_ motion: Motion) -> some View {
        HStack(spacing: 14) {
            Image(systemName: motion.known.first?.symbol ?? "figure.walk.motion").foregroundStyle(theme.accent).frame(width: 28)
            Text(motion.name).fontWeight(motion.kinds.isDisjoint(with: Motion.Kind.rules) ? .regular : .semibold)
                .foregroundStyle(.white).multilineTextAlignment(.leading)
        }
    }

    private var nothing: String {
        if !playback.chosen.isEmpty { return "Nothing of that kind on this day" }
        return frigate == nil ? "No motion found on this day" : "No events on this day"
    }

    /// Any number of them together. The timeline shows the same.
    private func filter(_ choices: Set<Motion.Kind>) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("All", isOn: playback.chosen.isEmpty) { playback.chosen = [] }
                ForEach(choices.sorted(), id: \.self) { kind in
                    chip(kind == .other ? "Any motion" : kind.name, symbol: kind.symbol, isOn: playback.chosen.contains(kind)) {
                        playback.chosen.formSymmetricDifference([kind])
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("kinds")
        .background(theme.background)
    }

    private func chip(_ text: String, symbol: String? = nil, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).imageScale(.small).accessibilityHidden(true) }
                Text(text)
            }
        }
        .font(.subheadline.weight(isOn ? .semibold : .regular))
        .foregroundStyle(isOn ? Color.black : .white)
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .background(isOn ? theme.accent : theme.surface, in: .capsule)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

extension Motion {
    /// All it was, as one phrase.
    var name: String {
        let names = known.map(\.name)
        return (names.prefix(1) + names.dropFirst().map { $0.lowercased() }).formatted(.list(type: .and))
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
        case .crossing: "Line crossing"
        case .zone: "Zone intrusion"
        case .loitering: "Zone loitering"
        case .left: "Forgotten object"
        case .taken: "Object removal"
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
        case .crossing: "figure.walk.departure"
        case .zone: "square.dashed"
        case .loitering: "figure.stand"
        case .left: "bag.fill"
        case .taken: "bag.badge.minus"
        case .other: "figure.walk.motion"
        }
    }
}
