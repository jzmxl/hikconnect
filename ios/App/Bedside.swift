import SwiftUI

/// The time and one camera, dim enough for a dark room. It stays on until it's closed.
struct BedsideView: View {
    let store: Store
    @State private var isAwake = true
    @State private var touched = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var height

    private var taste: Taste.Bedside { Taste.now.bedside }
    private var model: CameraModel? { store.models.first { $0.id == taste.camera } ?? store.models.first { !$0.sleeps } }

    var body: some View {
        let tint = taste.isRed ? Color(hex: 0xFF4A35) : .white
        ZStack {
            Color.black.ignoresSafeArea()
            let parts = height == .compact ? AnyLayout(HStackLayout(spacing: 28)) : AnyLayout(VStackLayout(spacing: 34))
            parts {
                TimelineView(.everyMinute) { moment in
                    VStack(spacing: 2) {
                        Text(TimeText.here(moment.date)).font(.system(size: height == .compact ? 82 : 96, weight: .thin)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                            .accessibilityIdentifier("bedside-time")
                        Text(TimeText.today(moment.date)).font(.title3)
                    }
                    .foregroundStyle(tint)
                }
                if taste.showsPicture, let model {
                    VStack(spacing: 10) {
                        LiveVideo(stream: model.stream)
                            .aspectRatio(model.aspect, contentMode: .fit)
                            .tuned(model.id)
                            .saturation(taste.isRed ? 0 : 1)
                            .colorMultiply(tint)
                            .clipShape(.rect(cornerRadius: 22, style: .continuous))
                            .opacity(model.isLive ? 1 : 0.2)
                        HStack(spacing: 8) {
                            Text(model.camera.name)
                            // Any other light would spoil the red one.
                            if !taste.isRed || !model.isLive { Status(model: model, isBrief: true) }
                        }
                        .font(.subheadline)
                        .foregroundStyle(tint)
                    }
                }
            }
            .padding(24)
            .opacity(isAwake ? 1 : taste.light)
            if isAwake {
                VStack {
                    HStack {
                        Spacer()
                        RoundButton(symbol: "xmark", label: "Close", part: .floating) { dismiss() }
                    }
                    Spacer()
                }
                .padding(16)
                .transition(.opacity)
            }
        }
        .contentShape(.rect)
        .onTapGesture { touched += 1 }
        .task(id: touched) {
            withAnimation(.easeOut(duration: 0.3)) { isAwake = true }
            guard (try? await Task.sleep(for: .seconds(6))) != nil else { return }
            withAnimation(.easeInOut(duration: 2)) { isAwake = false }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = Taste.now.staysAwake }
    }
}

/// Covers the app, sheets and all, whenever it isn't in front.
@MainActor final class PrivacyWindow {
    static let shared = PrivacyWindow()
    private var window: UIWindow?

    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            guard isOn, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
                window?.isHidden = true
                window = nil
                return
            }
            let defaults = UserDefaults.standard, new = UIWindow(windowScene: scene)
            new.windowLevel = .alert + 1
            let theme = Theme.named(defaults.string(forKey: "theme") ?? "").wearing(defaults.string(forKey: Accent.key) ?? "", .off)
            new.rootViewController = UIHostingController(rootView: Curtain().environment(\.theme, theme))
            new.isHidden = false
            window = new
        }
    }
}
