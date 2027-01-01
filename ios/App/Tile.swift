import SwiftUI

/// One camera on the wall.
struct Tile: View {
    let model: CameraModel
    let isAlone: Bool
    let frigate: Frigate?
    /// Whose it is, when that isn't plain from where it is.
    var house: String?
    @Environment(\.theme) private var theme
    @Environment(\.look) private var look

    private var names: Names {
        let names = Taste.now.names
        return names != .look ? names : look == .monitor ? .screen : .shade
    }

    /// Side by side they match. Alone, a camera gets its own shape.
    private var aspect: Double {
        let own = min(2.4, max(0.5, model.aspect)), shape = Taste.now.shape
        return isAlone && shape == .wide ? max(4 / 3, own) : shape.aspect ?? own
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: look.corner, style: .continuous)
        VStack(spacing: 0) {
            picture.clipShape(.rect)
            if names == .below { underneath }
        }
        .background(theme.surface)
        .clipShape(shape)
        .overlay { edge(shape) }
        .contentShape(.rect)
    }

    private var picture: some View {
        theme.surface
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                ZStack {
                    // A picture that isn't live has no colour, so it can't be mistaken.
                    if let still = model.still { Image(uiImage: still).resizable().saturation(0).opacity(0.6) }
                    LiveVideo(stream: model.stream).opacity(model.isLive ? 1 : 0)
                }
                .aspectRatio(model.aspect, contentMode: [.square, .classic].contains(Taste.now.shape) ? .fill : .fit)
                .tuned(model.id)
            }
            .overlay { if look == .monitor { ScanLines().allowsHitTesting(false) } }
            .overlay(alignment: .bottom) { words }
            .overlay(alignment: names == .screen ? .bottomTrailing : .topLeading) {
                if Taste.now.showsSeen, let seen = frigate?.latest { SeenBadge(seen: seen).padding(isAlone ? 12 : 8) }
            }
    }

    // MARK: Words

    @ViewBuilder private var words: some View {
        switch names {
        case .shade, .look:
            line
                .padding(.horizontal, isAlone ? 16 : 13)
                .padding(.bottom, isAlone ? 13 : 10)
                .padding(.top, 28)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
        case .tag:
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Text(model.camera.name).font(.footnote.weight(.semibold)).lineLimit(1)
                    Status(model: model, isBrief: true).font(.footnote)
                }
                .padding(.horizontal, 11)
                .frame(height: 28)
                .glass(.capsule)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(isAlone ? 11 : 8)
        case .screen: ScreenWords(model: model, isAlone: isAlone, house: house)
        case .below, .none:
            // Someone who can't see the picture still needs to know whose it is.
            Color.clear.frame(height: 1).accessibilityElement().accessibilityLabel(names == .none ? "\(model.camera.name), \(model.status(at: .now))" : "")
                .accessibilityHidden(names == .below)
        }
    }

    private var underneath: some View {
        line.padding(.horizontal, 12).padding(.vertical, 9)
    }

    private var line: some View {
        HStack(alignment: .lastTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                if let house { Text(house).font(.caption).opacity(0.8).lineLimit(1) }
                Text(model.camera.name).font(isAlone ? .headline : .subheadline.weight(.semibold)).lineLimit(1)
            }
            Spacer(minLength: 0)
            Status(model: model, isBrief: true)
        }
        .font(.subheadline)
        .foregroundStyle(.white)
    }

    // MARK: The edge

    @ViewBuilder private func edge(_ shape: RoundedRectangle) -> some View {
        switch Taste.now.edge {
        case .look:
            if look == .glow { shape.strokeBorder(.white.opacity(0.12)) } // it catches a little light
            if look == .monitor { Corners().stroke(.white.opacity(0.62), lineWidth: 1.5).padding(isAlone ? 9 : 6) }
        case .none: EmptyView()
        case .fine: shape.strokeBorder(.white.opacity(0.24))
        case .accent: shape.strokeBorder(theme.accent, lineWidth: 2)
        case .live: shape.strokeBorder(model.isLive ? Color.live : .white.opacity(0.16), lineWidth: model.isLive ? 2 : 1)
        }
    }
}

/// The way recorders write on their pictures. The cameras' own date and name are
/// usually at the top left and the bottom right, so those are left alone.
private struct ScreenWords: View {
    let model: CameraModel
    let isAlone: Bool
    let house: String?

    var body: some View {
        let size = isAlone ? 13.0 : 10.0
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if model.isLive {
                    TimelineView(.periodic(from: .now, by: 1)) { moment in Text(TimeText.here(moment.date, seconds: true)).lineLimit(1).fixedSize() }
                        .accessibilityHidden(true)
                }
                Status(model: model, isBrief: true)
            }
            // After the name, as elsewhere
            .accessibilitySortPriority(-1)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 1) {
                if let house { Text(house.uppercased()).opacity(0.75).accessibilityLabel(house) }
                HStack(spacing: size * 0.7) {
                    Text("\(model.camera.channel < 10 ? "0" : "")\(model.camera.channel)").opacity(0.7).accessibilityHidden(true)
                    Text(model.camera.name.uppercased()).accessibilityLabel(model.camera.name)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: size, weight: .semibold, design: .monospaced))
        .foregroundStyle(.white)
        .shadow(color: .black, radius: 1.5)
        .padding(isAlone ? 17 : 12)
        .dynamicTypeSize(.large)
    }
}

/// The four corners of a viewfinder
private struct Corners: Shape {
    func path(in rect: CGRect) -> Path {
        let long = min(18, rect.width * 0.09)
        var path = Path()
        for (x, y) in [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.maxX, rect.maxY), (rect.minX, rect.maxY)] {
            let across: CGFloat = x == rect.minX ? long : -long, down: CGFloat = y == rect.minY ? long : -long
            path.move(to: CGPoint(x: x + across, y: y))
            path.addLine(to: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x, y: y + down))
        }
        return path
    }
}

/// As on an old screen, but only just
private struct ScanLines: View {
    var body: some View {
        Canvas { context, size in
            var lines = Path()
            for y in stride(from: 0, to: size.height, by: 3) { lines.addRect(CGRect(x: 0, y: y, width: size.width, height: 1)) }
            context.fill(lines, with: .color(.black.opacity(0.17)))
        }
        .accessibilityHidden(true)
    }
}
