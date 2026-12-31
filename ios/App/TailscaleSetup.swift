import AuthenticationServices
import SwiftUI

/// Signing in to the Tailscale that's built in, and whether it gets home.
struct TailscaleSetup: View {
    let store: Store
    @State private var signIn = SignIn()
    @State private var reached: [String: Bool] = [:]
    @State private var isLeaving = false
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var phase

    private var tailnet: Tailnet { .shared }

    /// What it should lead to.
    private struct Place: Hashable { var name: String, host: String, port: Int }

    private var places: [Place] {
        var places = store.sites.compactMap { site -> Place? in
            guard case .hikvision(let login) = site.login, isHomeAddress(login.address.host) else { return nil }
            return Place(name: store.sites.count > 1 ? site.name : "Your NVR", host: login.address.host, port: login.address.rtspPort)
        }
        if let saved = store.frigate?.saved, let url = URLComponents(string: saved.address.text), let host = url.host, isHomeAddress(host) {
            places.append(Place(name: "Frigate", host: host, port: url.port ?? (url.scheme == "https" ? 443 : 80)))
        }
        return places
    }

    var body: some View {
        Form {
            Section {
                Toggle("Use Tailscale", isOn: Binding { tailnet.isOn } set: { tailnet.turn(on: $0) })
                    .tint(theme.switchTint)
                    .accessibilityIdentifier("tailscale")
            } footer: {
                Text("Gets you home without the Tailscale app or a VPN. It runs only while this app is open and you’re away, so it uses no battery the rest of the time.")
            }
            .listRowBackground(theme.surface)
            if tailnet.isOn {
                status.listRowBackground(theme.surface)
                if tailnet.state == .running, !places.isEmpty { reach.listRowBackground(theme.surface) }
                if tailnet.account != nil {
                    Button("Sign out", role: .destructive) { isLeaving = true }
                        .listRowBackground(theme.surface)
                        .confirmationDialog("Sign this app out of Tailscale?", isPresented: $isLeaving, titleVisibility: .visible) {
                            Button("Sign out", role: .destructive) { tailnet.signOut() }
                        }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background { Backdrop() }
        .navigationTitle("Tailscale")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.settle, value: tailnet.isOn)
        .animation(.settle, value: tailnet.state)
        .onChange(of: phase, initial: true) { if phase == .active { tailnet.settings(areOpen: true) } }
        .onDisappear { tailnet.settings(areOpen: false) }
        .onChange(of: tailnet.state) { if case .signIn = tailnet.state {} else { signIn.finish() } }
        .task(id: tailnet.state) { await check() }
    }

    @ViewBuilder private var status: some View {
        switch tailnet.state {
        case .off, .starting:
            HStack {
                Text("Starting")
                Spacer()
                ProgressView()
            }
        case .signIn(let page):
            Section {
                Button(tailnet.account == nil ? "Sign in to Tailscale" : "Sign in again") { signIn.begin(page) }.fontWeight(.semibold)
            } footer: {
                Text("Use the account that your home is in. You only do this once.")
            }
        case .approval:
            Text("Signed in. Your Tailscale account asks for new devices to be approved, which you can do on its Machines page.")
        case .running:
            LabeledContent("Signed in", value: tailnet.account ?? "")
        case .failed(let why):
            Text("It couldn’t start: \(why)")
        }
    }

    private var reach: some View {
        Section {
            ForEach(places, id: \.self) { place in
                HStack {
                    Text(place.name)
                    Spacer()
                    if let isReached = reached[place.host] {
                        Label(isReached ? "Reachable" : "Not reachable", systemImage: isReached ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .foregroundStyle(isReached ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.secondary))
                    } else {
                        ProgressView()
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Through Tailscale")
        } footer: {
            if let lost = places.first(where: { reached[$0.host] == false }) {
                Text(leads(tailnet.routes, to: lost.host)
                     ? "Tailscale knows the way to \(lost.host), but nothing answered there. Check that it and the device that leads to it are on."
                     : "Nothing in your Tailscale leads to \(lost.host). The Tailscale app on Home Assistant has to offer your home network, and you have to approve that on Tailscale’s Machines page.")
            }
        }
    }

    private func check() async {
        guard tailnet.state == .running else { return reached = [:] }
        // Those at home may take a moment to be heard of.
        for attempt in 0..<20 {
            for place in places where reached[place.host] != true {
                let isReached = await tailnet.leadsTo(place.host, place.port)
                guard !Task.isCancelled else { return }
                if isReached || attempt > 1 { withAnimation(.settle) { reached[place.host] = isReached } }
            }
            if places.allSatisfy({ reached[$0.host] == true }) { return }
            guard (try? await Task.sleep(for: .seconds(attempt < 3 ? 1 : 4))) != nil else { return }
        }
    }
}

/// Tailscale's own page to sign in, over the app. The app sees nothing of what's typed.
@MainActor private final class SignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func begin(_ page: URL) {
        session?.cancel()
        // Tailscale doesn't come back by itself: the app notices that it's done.
        let new = ASWebAuthenticationSession(url: page, callbackURLScheme: "cameras-viewer") { _, _ in }
        new.presentationContextProvider = self
        session = new
        new.start()
    }

    func finish() {
        session?.cancel()
        session = nil
    }

    func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }
}
