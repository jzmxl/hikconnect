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
    let onPick: (Motion) -> Void
    @State private var isSlow = false
    @State private var isLooking = true
    @State private var clip: Clip?
    @State private var lapse: Lapse?
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    private var isSearching: Bool { playback.searching.contains(NVRTime.startOfDay(day)) }

    var body: some View {
        let shown = Array(playback.motion(on: day).reversed()), choices = playback.choices(on: day)
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                header(shown.count)
                DayStrip(day: $day, now: playback.now)
                DayChart(hours: shown.byHour(atMost: DayChart.most), day: day) { hour in
                    // The first there was in that hour, or else before it.
                    let from = NVRTime.startOfDay(day) + Double(hour + 1) * 3600
                    guard let found = shown.first(where: { $0.span.start < from }) ?? shown.last else { return }
                    withAnimation(.springy) { reader.scrollTo(found, anchor: .top) }
                }
                .padding(.top, 14)
                if choices.count > 1 { filter(choices).padding(.top, 8) }
                list(shown).padding(.top, choices.count > 1 ? 4 : 16)
            }
        }
        .background { Backdrop() }
        .foregroundStyle(.white)
        .tint(theme.accent)
        .clip($clip, from: playback, frigate: frigate)
        .sheet(isPresented: Binding { lapse != nil } set: { if !$0 { lapse = nil } }) {
            if let lapse {
                LapseView(lapse: lapse, camera: camera, cameraID: playback.id, day: TimeText.day(day, now: playback.now)) { time in
                    self.lapse = nil
                    onPick(Motion(span: Footage(start: time + Double(Taste.now.leadIn), end: time + Double(Taste.now.leadIn) + 600)))
                }
                .environment(\.theme, theme)
            }
        }
        .presentationDetents([.large])
        .presentationCornerRadius(36)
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

    private func header(_ count: Int) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title(count)).display(40).lineLimit(1).minimumScaleFactor(0.5)
                    .contentTransition(.numericText(value: Double(count)))
                    .animation(.springy, value: count)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("day-count")
                Text(camera).font(.subheadline).foregroundStyle(Color.quiet).lineLimit(1)
            }
            Spacer(minLength: 8)
            if playback.canLapse {
                RoundButton(symbol: "timelapse", label: "Time-lapse of the day", size: 44, part: .floating) { lapse = playback.lapse(of: day) }
            }
            RoundButton(symbol: "xmark", label: "Done", size: 44, part: .floating) { dismiss() }
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    private func title(_ count: Int) -> String {
        let day = TimeText.day(day, now: playback.now), when = ["Today", "Yesterday"].contains(day) ? day.lowercased() : "on \(day)"
        if count == 0 { return isLooking || isSearching ? day : "Nothing \(when)" }
        return "\(count) \(when)"
    }

    private func list(_ shown: [Motion]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(shown, id: \.self) { motion in
                    HStack(spacing: 2) {
                        Button { onPick(motion) } label: { row(motion) }
                            .buttonStyle(Press(depth: 0.96))
                            .accessibilityIdentifier("motion")
                        Button { clip = playback.clip(of: motion, camera: camera) } label: {
                            Image(systemName: "square.and.arrow.up").foregroundStyle(Color.quiet).frame(width: 44, height: 44).contentShape(.rect)
                        }
                        .buttonStyle(Press())
                        .accessibilityLabel("Save or send")
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .padding(.vertical, 7)
                    .id(motion)
                    .transition(.opacity)
                }
                // The latest comes first, and the rest after it.
                if isSearching, !shown.isEmpty {
                    HStack(spacing: 10) { ProgressView(); Text("Looking further back").foregroundStyle(Color.quiet) }.padding(16)
                }
                if isSlow, !shown.isEmpty { CopyDetails(details: details).padding(16) }
            }
            .padding(.vertical, shown.isEmpty ? 0 : 7)
            .background(theme.surface, in: .rect(cornerRadius: 28, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .animation(.springy, value: playback.chosen)
        .overlay {
            if shown.isEmpty {
                if isLooking || isSearching {
                    VStack(spacing: 14) { ProgressView(); Text("Looking through the day").foregroundStyle(Color.quiet)
                        if isSlow { CopyDetails(details: details) }
                    }
                } else { Text(nothing).foregroundStyle(Color.quiet) }
            }
        }
    }

    private func row(_ motion: Motion) -> some View {
        HStack(spacing: 14) {
            if let seen = motion.seen, let frigate {
                SeenPicture(seen: seen, frigate: frigate, corner: 17).frame(width: 56, height: 56)
                words(seen.name, TimeText.time(motion.span.start), seen.detail)
            } else {
                KindTile(kind: motion.known.first ?? .other)
                words(motion.name, TimeText.time(motion.span.start))
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func words(_ name: String, _ time: String, _ detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).fontWeight(.semibold).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
            Text(time).font(.subheadline).monospacedDigit().foregroundStyle(Color.quiet)
            if let detail { Text(detail).font(.footnote).foregroundStyle(Color.quiet).lineLimit(2).multilineTextAlignment(.leading) }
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
                    chip(kind == .other ? "Any motion" : kind.name, kind: kind, isOn: playback.chosen.contains(kind)) {
                        playback.chosen.formSymmetricDifference([kind])
                    }
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("kinds")
        .sensoryFeedback(.selection, trigger: playback.chosen)
    }

    private func chip(_ text: String, kind: Motion.Kind? = nil, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button { withAnimation(.springy) { action() } } label: {
            HStack(spacing: 6) {
                if let kind { Image(systemName: kind.symbol).imageScale(.small).foregroundStyle(isOn ? .black : theme.hue(of: kind)).accessibilityHidden(true) }
                Text(text).foregroundStyle(isOn ? .black : .white)
            }
            .font(.subheadline.weight(.semibold))
            .pill(coloured: isOn ? kind.map(theme.hue(of:)) ?? theme.accent : theme.surface)
        }
        .buttonStyle(Press(depth: 0.92))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// The days there may be something from, the latest at the end.
struct DayStrip: View {
    @Binding var day: Date
    let now: Date
    @Namespace private var space
    @Environment(\.theme) private var theme

    var body: some View {
        let today = NVRTime.startOfDay(now), chosen = NVRTime.startOfDay(day)
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 7) {
                    ForEach((0..<Int(TimelineScroller.daysBack)).reversed(), id: \.self) { back in
                        let date = today - Double(back) * 86400, isChosen = date == chosen
                        Button { withAnimation(.springy) { day = back == 0 ? now : date } } label: {
                            VStack(spacing: 1) {
                                Text(TimeText.weekday(date)).font(.caption.weight(.semibold)).opacity(0.7)
                                Text(TimeText.number(ofDay: date)).font(.title3.weight(.bold)).monospacedDigit()
                            }
                            .foregroundStyle(isChosen ? .black : .white)
                            .frame(width: 48, height: 64)
                            .background {
                                let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
                                shape.fill(theme.surface)
                                if isChosen { shape.fill(theme.accent).matchedGeometryEffect(id: "day", in: space) }
                            }
                        }
                        .buttonStyle(Press(depth: 0.9))
                        .id(date)
                        .accessibilityLabel(TimeText.day(date, now: now))
                        .accessibilityAddTraits(isChosen ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
            .onAppear { reader.scrollTo(chosen, anchor: today.timeIntervalSince(chosen) < 4 * 86400 ? .trailing : .center) }
        }
        .frame(height: 66)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .sensoryFeedback(.selection, trigger: chosen)
        .accessibilityIdentifier("days")
    }
}

/// The day at a glance: a dot for each thing that moved, over the hour it did.
/// Touching an hour goes to it in the list.
struct DayChart: View {
    static let most = 7
    let hours: [[Motion.Kind]]
    let day: Date
    let onHour: (Int) -> Void
    @State private var touched: Int?
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { place in
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(hours.indices, id: \.self) { hour in
                        VStack(spacing: 2.5) {
                            Spacer(minLength: 0)
                            ForEach(Array(hours[hour].enumerated().reversed()), id: \.offset) { _, kind in
                                Circle().fill(theme.hue(of: kind)).transition(.scale)
                            }
                            .frame(width: 9.5, height: 9.5)
                            if hours[hour].isEmpty { Circle().fill(.white.opacity(0.14)).frame(width: 9.5, height: 9.5) }
                        }
                        .scaleEffect(touched == hour ? 1.25 : 1, anchor: .bottom)
                        .frame(maxWidth: .infinity)
                        // One hour after another
                        .animation(.springy.delay(Double(hour) * 0.012), value: hours[hour])
                    }
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { touch in
                    let hour = min(23, max(0, Int(touch.location.x / place.size.width * 24)))
                    guard hour != touched else { return }
                    withAnimation(.springy) { touched = hour }
                    onHour(hour)
                }.onEnded { _ in withAnimation(.springy) { touched = nil } })
            }
            // A quiet day doesn't need the room of a busy one.
            .frame(height: Double(min(Self.most, max(3, (hours.map(\.count).max() ?? 0) + 1))) * 12)
            HStack(spacing: 0) {
                ForEach([0, 6, 12, 18], id: \.self) { hour in
                    Text(TimeText.hour(NVRTime.startOfDay(day) + Double(hour) * 3600)).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.quiet)
        }
        .padding(.horizontal, 18)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .sensoryFeedback(.selection, trigger: touched) { _, new in new != nil }
        .accessibilityElement()
        .accessibilityLabel(words)
    }

    private var words: String {
        guard let busiest = hours.indices.max(by: { hours[$0].count < hours[$1].count }), !hours[busiest].isEmpty else { return "A quiet day" }
        return "Busiest around \(TimeText.hour(NVRTime.startOfDay(day) + Double(busiest) * 3600))"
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
