import SwiftUI

/// Asks for a recorder's details: the first one's, another's, or when they change.
struct SetupView: View {
    enum Make: String, CaseIterable { case hikvision = "Hikvision", reolink = "Reolink" }

    let store: Store
    /// The recorder being changed, if it's not a new one.
    var site: Site?
    var onDone: () -> Void = {}

    @State private var make = Make.hikvision
    @State private var name = ""
    @State private var address = ""
    @State private var uid = ""
    @State private var user = ""
    @State private var password = ""
    @State private var problem: String?
    @State private var details: String?
    @State private var isConnecting = false
    @State private var isFilledIn = false
    @Environment(\.theme) private var theme

    private var isFirst: Bool { store.sites.isEmpty }

    var body: some View {
        Form {
            if isFirst {
                VStack(alignment: .leading, spacing: 20) {
                    Lens(theme: theme, size: 64)
                    Text("See your cameras").font(.wide(.title))
                }
                .padding(.top, 24)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 0))
            }
            if site == nil {
                Picker("Make", selection: $make) {
                    ForEach(Make.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            Section {
                if !isFirst || make == .reolink {
                    TextField("Name, like Parents", text: $name)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("site-name")
                }
                if make == .hikvision {
                    TextField("Address, like 192.168.1.50", text: $address)
                        .keyboardType(.URL)
                        .accessibilityIdentifier("address")
                } else {
                    TextField("UID, 16 letters and numbers", text: $uid)
                        .textInputAutocapitalization(.characters)
                        .accessibilityIdentifier("uid")
                }
                TextField("Username", text: $user)
                    .textContentType(.username)
                    .accessibilityIdentifier("user")
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .accessibilityIdentifier("password")
            } header: {
                Text(isFirst ? "Your NVR" : "NVR")
            } footer: {
                Text(problem ?? hint)
                    .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(red: 1, green: 0.54, blue: 0.5)))
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .listRowBackground(theme.surface)

            Button(action: connect) {
                HStack {
                    Text(isConnecting ? "Finding cameras" : "Connect").fontWeight(.semibold)
                    if isConnecting { Spacer(); ProgressView() }
                }
            }
            .disabled(isConnecting || (make == .hikvision ? address : uid).isEmpty || user.isEmpty || password.isEmpty)
            .listRowBackground(theme.surface)

            if let details {
                Section {
                    CopyDetails(details: details)
                } footer: {
                    Text("Shows how far it got, without the UID, addresses or password.")
                }
                .listRowBackground(theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.background)
        .disabled(isConnecting)
        .onChange(of: make) { suggestUser() }
        .onAppear(perform: fillIn)
    }

    private var hint: String {
        if isConnecting, make == .reolink { return "Finding the NVR through Reolink’s servers. This can take up to a minute." }
        return switch make {
        case .hikvision: "The same login you use on the NVR itself, not your Hik-Connect account. It stays on this phone."
        case .reolink: "The UID is in the Reolink app, in the NVR’s settings under Device Info. Use the NVR’s own username and password, not a Reolink account. They stay on this phone."
        }
    }

    private func fillIn() {
        guard !isFilledIn else { return }
        isFilledIn = true
        guard let site else {
            // Another is most likely for someone else's house.
            if !isFirst { make = .reolink }
            return
        }
        name = site.name
        user = site.login.user
        switch site.login {
        case .hikvision(let login):
            let a = login.address
            address = a.rtspPort == 554 ? a.host : "\(a.host):\(a.rtspPort)"
        case .reolink(let login):
            make = .reolink
            uid = login.uid
        }
    }

    /// Reolink recorders come with this one, and few people change it.
    private func suggestUser() {
        if make == .reolink, user.isEmpty { user = "admin" }
    }

    private func connect() {
        let user = user.trimmingCharacters(in: .whitespaces)
        let login: Site.Login
        switch make {
        case .hikvision:
            guard let nvr = NVRAddress(address) else {
                problem = "That address doesn’t look right. It’s usually four numbers, like 192.168.1.50."
                return
            }
            login = .hikvision(NVRLogin(address: nvr, user: user, password: password))
        case .reolink:
            guard let uid = ReolinkLogin.uid(from: uid) else {
                problem = "That UID doesn’t look right. It’s 16 letters and numbers, with no spaces."
                return
            }
            login = .reolink(ReolinkLogin(uid: uid, user: user, password: password))
        }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        (problem, details, isConnecting) = (nil, nil, true)
        Task {
            do {
                try await store.connect(login, name: typed.isEmpty ? (make == .hikvision ? "Home" : "Reolink") : typed, replacing: site)
                onDone()
            } catch {
                let failure = error as? StreamFailure ?? .lost
                problem = failure.message
                if failure != .badLogin { details = store.failureDetails }
            }
            isConnecting = false
        }
    }
}

/// Copies what happened while connecting, to send to whoever can help.
struct CopyDetails: View {
    let details: String
    @State private var isCopied = false

    var body: some View {
        Button(isCopied ? "Copied" : "Copy connection details") {
            UIPasteboard.general.string = details
            isCopied = true
        }
    }
}
