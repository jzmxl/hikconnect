import Observation
import SwiftUI

/// What happened on every camera, put together. Each recorder is asked about one
/// camera at a time, as it has live pictures to send meanwhile.
@MainActor @Observable final class Roundup {
    struct Item: Identifiable {
        let camera: Int
        let name: String
        let motion: Motion
        /// By the phone's clock
        let moment: Date
        var id: String { "\(camera) \(motion.span.start.timeIntervalSinceReferenceDate) \(motion.seen?.id ?? "")" }
    }

    /// The cameras that can be asked. EZVIZ can't say what moved, and looking would wake its cameras.
    let cameras: [CameraModel]
    private(set) var pending: Set<Int> = []
    @ObservationIgnored private let sites: [[(model: CameraModel, playback: Playback)]]
    @ObservationIgnored private var looking: [Task<Void, Never>] = []

    /// What each is called, with its house where another has the same name
    @ObservationIgnored private let names: [Int: String]

    /// Those with someone to ask
    static func able(_ store: Store) -> [Site] {
        store.sites.filter { site in
            if case .ezviz = site.login { return false }
            return !site.loginRejected
        }
    }

    /// Some cameras, as long as any of them are still there. Or else all.
    static func wanted(_ some: Set<Int>, _ store: Store) -> Set<Int> {
        let here = Set(able(store).flatMap(\.models).map(\.id)), left = some.intersection(here)
        return left.isEmpty ? here : left
    }

    /// Of some cameras only, if any of those are still there. Or of all, but with some before the others.
    init(_ store: Store, only: Set<Int> = [], first: Set<Int> = []) {
        let able = Self.able(store), wanted = Self.wanted(only, store)
        sites = able.map { site in
            let models = site.models.filter { wanted.contains($0.id) }
            let sorted = models.filter { first.contains($0.id) } + models.filter { !first.contains($0.id) }
            return sorted.map { (model: $0, playback: site.playback(for: $0, watcher: store.watcher(of: $0.id))) }
        }
        var names: [Int: String] = [:]
        for site in able {
            for model in site.models {
                let name = model.camera.name, isShared = store.models.contains { $0.id != model.id && $0.camera.name == name }
                names[model.id] = isShared && store.sites.count > 1 ? "\(name) at \(site.name)" : name
            }
        }
        self.names = names
        let known = Set(sites.flatMap { $0 }.map(\.model.id))
        cameras = store.models.filter { known.contains($0.id) }
    }

    /// The phone's idea of the recorders' clocks
    static var now: Date { Date.now + Double(TimeZone.current.secondsFromGMT()) }

    /// Today is each recorder's own: its clock can be wrong, or already on tomorrow's date.
    private func day(_ day: Date, of playback: Playback) -> Date { NVRTime.day(day, by: Self.now, on: playback.now) }

    func playback(of camera: Int) -> Playback? { sites.joined().first { $0.model.id == camera }?.playback }

    func look(at days: [Date]) {
        stop()
        pending = Set(cameras.map(\.id))
        looking = sites.map { site in
            Task { [weak self] in
                for (model, playback) in site {
                    await playback.learnClock()
                    for day in days {
                        guard !Task.isCancelled else { return }
                        let its = self?.day(day, of: playback) ?? day
                        await playback.look(at: its)
                        // What moved is asked for once that's back.
                        let start = NVRTime.startOfDay(its), began = Date.now
                        repeat { try? await Task.sleep(for: .seconds(0.3)) } while !Task.isCancelled && playback.searching.contains(start) && Date.now.timeIntervalSince(began) < 45
                    }
                    guard !Task.isCancelled else { return }
                    self?.pending.remove(model.id)
                }
            }
        }
    }

    func stop() {
        for task in looking { task.cancel() }
        (looking, pending) = ([], [])
    }

    /// Latest first
    func items(on days: [Date]) -> [Item] {
        var all: [Item] = []
        for (model, playback) in sites.joined() {
            for day in days {
                for motion in playback.motion(on: self.day(day, of: playback)) {
                    all.append(Item(camera: model.id, name: names[model.id] ?? model.camera.name, motion: motion, moment: playback.moment(of: motion.span.start)))
                }
            }
        }
        return all.sorted { $0.moment > $1.moment }
    }
}

/// When the app was last put away, for telling what's new.
@MainActor @Observable final class Away {
    static let shared = Away()
    private static let key = "leftAt", least = 1800.0
    /// Set for a while after coming back, if it was long enough to miss something.
    private(set) var since: Date?

    func left() { UserDefaults.standard.set(Date.now.timeIntervalSinceReferenceDate, forKey: Self.key) }

    func cameBack() {
        let left = UserDefaults.standard.double(forKey: Self.key)
        guard left > 0 else { return }
        let date = Date(timeIntervalSinceReferenceDate: left)
        if Date.now.timeIntervalSince(date) >= Self.least { since = max(date, .now - 2 * 86400) }
        // Coming and going now doesn't make it any newer.
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    func seen() { since = nil }
}

/// How much happened while nobody looked. It counts by itself a little after the cameras are live.
struct AwayCard: View {
    let store: Store
    let since: Date
    let onOpen: () -> Void
    let onChoose: () -> Void
    @State private var roundup: Roundup?
    /// From when it was asked about
    @State private var asked: Date?
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look

    private var days: [Date] {
        let from = NVRTime.startOfDay(since + Double(TimeZone.current.secondsFromGMT())), to = Roundup.now
        return Array(stride(from: to, through: from, by: -86400))
    }

    var body: some View {
        let wanted = Roundup.wanted(Taste.now.awayCameras, store)
        let items = roundup?.items(on: days).filter { $0.moment > since && wanted.contains($0.camera) } ?? []
        let isDone = roundup?.pending.isDisjoint(with: wanted) == true
        HStack(spacing: 4) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title(items.count, isDone)).font(.headline).contentTransition(.numericText()).animation(.springy, value: items.count)
                    Text(detail(items, isDone)).font(.subheadline).foregroundStyle(Color.quiet).lineLimit(2).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(Press(depth: 0.97))
            .accessibilityIdentifier("away")
            RoundButton(symbol: "line.3.horizontal.decrease", label: "Choose which cameras count", size: 34, part: .quiet, action: onChoose)
            RoundButton(symbol: "xmark", label: "Dismiss", size: 34, part: .quiet) { withAnimation(.settle) { Away.shared.seen() } }
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
        .background(theme.surface, in: .rect(cornerRadius: look.corner(of: 24), style: .continuous))
        .task(id: Count(since: since, cameras: Taste.now.awayCameras)) {
            // At first the cameras need the recorders more. Once they've been chosen, someone is waiting.
            guard (try? await Task.sleep(for: .seconds(roundup == nil ? 4 : 0.5))) != nil else { return }
            let wanted = Roundup.wanted(Taste.now.awayCameras, store)
            // Fewer than were asked about need no more asking.
            if let roundup, asked == since, wanted.isSubset(of: roundup.cameras.map(\.id)) { return }
            roundup?.stop()
            asked = since
            let new = Roundup(store, only: wanted)
            roundup = new
            new.look(at: days)
        }
        .onDisappear { roundup?.stop() }
    }

    private struct Count: Equatable {
        let since: Date
        let cameras: Set<Int>
    }

    private func title(_ count: Int, _ isDone: Bool) -> String {
        if count == 0 { return isDone ? "Nothing happened while you were away" : "While you were away" }
        return "\(count.formatted()) \(count == 1 ? "event" : "events") while you were away"
    }

    private func detail(_ items: [Roundup.Item], _ isDone: Bool) -> String {
        let from = "Since \(TimeText.brief(since + Double(TimeZone.current.secondsFromGMT()), now: Roundup.now))"
        guard !items.isEmpty else { return from }
        let counts: [String: Int] = Dictionary(grouping: items, by: \.name).mapValues(\.count)
        let names: [String] = counts.keys.sorted { a, b in counts[a] == counts[b] ? a < b : counts[a]! > counts[b]! }
        let first = names.prefix(3).map { "\($0): \(counts[$0]!.formatted())" }.joined(separator: ", "), rest = names.count > 3 ? " and more" : ""
        return first + rest + (isDone ? "" : "…")
    }
}

/// Everything that happened in a day on all of the cameras, to look through and play from.
struct EverythingView: View {
    let store: Store
    let onPick: (Roundup.Item) -> Void
    @State private var roundup: Roundup
    @State private var day = Roundup.now
    /// The cameras to show, or none for all
    @State private var only: Set<Int>
    @State private var kinds: Set<Motion.Kind> = []
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look
    @Environment(\.dismiss) private var dismiss

    init(store: Store, only: Set<Int> = [], onPick: @escaping (Roundup.Item) -> Void) {
        (self.store, self.onPick) = (store, onPick)
        let here = only.intersection(Roundup.able(store).flatMap(\.models).map(\.id))
        _only = State(initialValue: here)
        _roundup = State(initialValue: Roundup(store, first: here))
    }

    var body: some View {
        let all = roundup.items(on: [day]).filter { only.isEmpty || only.contains($0.camera) }
        let choices = all.reduce(into: kinds) { $0.formUnion($1.motion.known) }
        let shown = kinds.isEmpty ? all : all.filter { !$0.motion.kinds.isDisjoint(with: kinds) }
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                header(shown.count)
                DayStrip(day: $day, now: Roundup.now)
                DayChart(hours: shown.map(\.motion).byHour(atMost: DayChart.most), day: day) { hour in
                    guard let found = shown.first(where: { NVRTime.calendar.component(.hour, from: $0.motion.span.start) <= hour }) ?? shown.last else { return }
                    withAnimation(.springy) { reader.scrollTo(found.id, anchor: .top) }
                }
                .padding(.top, 14)
                filters(choices).padding(.vertical, 8)
                list(shown)
            }
        }
        .background { Backdrop() }
        .foregroundStyle(.white)
        .tint(theme.accent)
        .presentationDetents([.large])
        .presentationCornerRadius(36)
        .preferredColorScheme(.dark)
        .onChange(of: NVRTime.startOfDay(day), initial: true) { roundup.look(at: [day]) }
        .onDisappear { roundup.stop() }
    }

    private func header(_ count: Int) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title(count)).display(40).lineLimit(1).minimumScaleFactor(0.5)
                    .contentTransition(.numericText(value: Double(count)))
                    .animation(.springy, value: count)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("everything-count")
                Text(roundup.pending.isEmpty ? (only.isEmpty ? "On every camera" : "On \(chosenName)") : "Looking through \(roundup.pending.count) more").font(.subheadline).foregroundStyle(Color.quiet)
            }
            Spacer(minLength: 8)
            RoundButton(symbol: "xmark", label: "Done", size: 44, part: .floating) { dismiss() }
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.top, 22)
        .padding(.bottom, 14)
    }

    private var chosenName: String {
        let chosen = roundup.cameras.filter { only.contains($0.id) }
        return chosen.count == 1 ? chosen[0].camera.name : "\(chosen.count) cameras"
    }

    private func title(_ count: Int) -> String {
        let day = TimeText.day(day, now: Roundup.now), when = ["Today", "Yesterday"].contains(day) ? day.lowercased() : "on \(day)"
        if count == 0 { return roundup.pending.isEmpty ? "Nothing \(when)" : day }
        return "\(count) \(when)"
    }

    private func filters(_ choices: Set<Motion.Kind>) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Menu {
                    Toggle("Every camera", isOn: Binding { only.isEmpty } set: { _ in only = [] })
                    ForEach(Roundup.able(store)) { site in
                        Section(store.sites.count > 1 ? site.name : "") {
                            ForEach(site.models) { model in
                                Toggle(model.camera.name, isOn: Binding { only.contains(model.id) } set: { _ in only.formSymmetricDifference([model.id]) })
                            }
                        }
                    }
                } label: {
                    Label(only.isEmpty ? "Every camera" : chosenName, systemImage: "video.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(only.isEmpty ? .white : .black)
                        .pill(coloured: only.isEmpty ? theme.surface : theme.accent)
                }
                // Several can be chosen without opening it again.
                .menuActionDismissBehavior(.disabled)
                .accessibilityIdentifier("which-camera")
                if choices.count > 1 || !kinds.isEmpty {
                    ForEach(choices.sorted(), id: \.self) { kind in
                        let isOn = kinds.contains(kind)
                        Button { withAnimation(.springy) { kinds.formSymmetricDifference([kind]) } } label: {
                            HStack(spacing: 6) {
                                Image(systemName: kind.symbol).imageScale(.small).foregroundStyle(isOn ? .black : theme.hue(of: kind)).accessibilityHidden(true)
                                Text(kind.name).foregroundStyle(isOn ? .black : .white)
                            }
                            .font(.subheadline.weight(.semibold))
                            .pill(coloured: isOn ? theme.hue(of: kind) : theme.surface)
                        }
                        .buttonStyle(Press(depth: 0.92))
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func list(_ shown: [Roundup.Item]) -> some View {
        let since = Away.shared.since, firstOld = shown.first { item in since.map { item.moment <= $0 } ?? false }?.id
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(shown) { item in
                    if item.id == firstOld, item.id != shown.first?.id {
                        Text("Before you left").font(.footnote.weight(.semibold)).foregroundStyle(Color.quiet)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                    }
                    Button { onPick(item) } label: { row(item) }
                        .buttonStyle(Press(depth: 0.97))
                        .accessibilityIdentifier("everything")
                        .id(item.id)
                }
            }
            .padding(.vertical, shown.isEmpty ? 0 : 7)
            .background(theme.surface, in: .rect(cornerRadius: look.corner(of: 28), style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .overlay {
            if shown.isEmpty {
                if roundup.pending.isEmpty {
                    Text(roundup.cameras.isEmpty ? "None of your recorders can say what moved" : "No events on this day").foregroundStyle(Color.quiet)
                } else {
                    VStack(spacing: 14) { ProgressView(); Text("Asking your recorders").foregroundStyle(Color.quiet) }
                }
            }
        }
    }

    private func row(_ item: Roundup.Item) -> some View {
        HStack(spacing: 14) {
            if let seen = item.motion.seen, let frigate = store.watcher(of: item.camera) {
                SeenPicture(seen: seen, frigate: frigate, corner: 15).frame(width: 48, height: 48)
            } else {
                KindTile(kind: item.motion.known.first ?? .other, size: 48)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.motion.seen?.name ?? item.motion.name).fontWeight(.semibold).lineLimit(1)
                Text(item.name).font(.subheadline).foregroundStyle(Color.quiet).lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(TimeText.time(item.motion.span.start)).font(.subheadline).monospacedDigit().foregroundStyle(Color.quiet)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
