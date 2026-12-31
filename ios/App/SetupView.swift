import SwiftUI

/// Asks for a recorder's details: the first one's, another's, or when they change.
struct SetupView: View {
    enum Make: String, CaseIterable { case hikvision = "Hikvision", reolink = "Reolink", ezviz = "EZVIZ" }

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
    @State private var signIn = EzvizSignIn()
    @Environment(\.theme) private var theme

    private var isFirst: Bool { store.sites.isEmpty }
    /// EZVIZ has a question before it goes on.
    private var isPartWay: Bool { make == .ezviz && signIn.step != .login }
    private var said: String? { make == .ezviz ? signIn.message : problem }
    private var isWrong: Bool { make == .ezviz ? signIn.isProblem : problem != nil }

    private var isFilled: Bool {
        guard !user.isEmpty, !password.isEmpty else { return false }
        return switch make {
        case .hikvision: !address.isEmpty
        case .reolink: !uid.isEmpty
        case .ezviz: signIn.canGoOn
        }
    }

    var body: some View {
        Form {
            if isFirst {
                VStack(alignment: .leading, spacing: 20) {
                    Lens(theme: theme, size: 64)
                    Text("See your\ncameras").display(46).lineSpacing(-6)
                }
                .padding(.top, 24)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 0))
                .listRowSeparator(.hidden)
            }
            if site == nil, !isPartWay {
                Picker("Make", selection: $make) {
                    ForEach(Make.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            Section {
                if isPartWay {
                    EzvizStep(signIn: signIn)
                } else {
                    if !isFirst || make != .hikvision {
                        TextField("Name, like Parents", text: $name)
                            .textInputAutocapitalization(.words)
                            .accessibilityIdentifier("site-name")
                    }
                    if make == .hikvision {
                        TextField("Address, like 192.168.1.50", text: $address)
                            .keyboardType(.URL)
                            .accessibilityIdentifier("address")
                    } else if make == .reolink {
                        TextField("UID, 16 letters and numbers", text: $uid)
                            .textInputAutocapitalization(.characters)
                            .accessibilityIdentifier("uid")
                    }
                    TextField(make == .ezviz ? "Email or phone number" : "Username", text: $user)
                        .keyboardType(make == .ezviz ? .emailAddress : .default)
                        .textContentType(.username)
                        .accessibilityIdentifier("user")
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .accessibilityIdentifier("password")
                }
            } header: {
                Text(isPartWay ? "EZVIZ" : make == .ezviz ? "EZVIZ account" : isFirst ? "Your NVR" : "NVR")
            } footer: {
                if isWrong {
                    Text(said ?? "").foregroundStyle(Color(red: 1, green: 0.54, blue: 0.5))
                } else {
                    Text(said ?? hint)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .listRowBackground(theme.surface)

            Button(action: connect) {
                HStack {
                    Text(isConnecting ? "Finding cameras" : isPartWay ? "Continue" : "Connect").fontWeight(.semibold)
                    if isConnecting { ProgressView().padding(.leading, 6) }
                }
                .frame(maxWidth: .infinity)
                .foregroundStyle(isFilled && !isConnecting ? AnyShapeStyle(.black) : AnyShapeStyle(Color.quiet))
            }
            .disabled(isConnecting || !isFilled)
            .listRowBackground(isFilled && !isConnecting ? theme.accent : theme.surface)
            if isPartWay {
                Button("Start again") { signIn.startOver() }.listRowBackground(theme.surface)
            }

            if let details {
                Section {
                    CopyDetails { details }
                } footer: {
                    Text("Shows how far it got, without the UID, addresses or password.")
                }
                .listRowBackground(theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.background)
        .disabled(isConnecting)
        .onChange(of: make) {
            problem = nil
            suggestUser()
        }
        .onAppear(perform: fillIn)
    }

    private var hint: String {
        if isConnecting, make == .reolink { return "Finding the NVR through Reolink’s servers. This can take up to a minute." }
        return switch make {
        case .hikvision: "The same login you use on the NVR itself, not your Hik-Connect account. It stays on this phone."
        case .reolink: "The UID is in the Reolink app, in the NVR’s settings under Device Info. Use the NVR’s own username and password, not a Reolink account. They stay on this phone."
        case .ezviz: "What you use to sign in to the EZVIZ app. Only EZVIZ is told, and it’s kept on this phone."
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
        case .ezviz: make = .ezviz
        }
    }

    /// Reolink recorders come with this one, and few people change it.
    private func suggestUser() {
        if make == .reolink, user.isEmpty { user = "admin" }
        if make == .ezviz, user == "admin" { user = "" }
    }

    private func connect() {
        (problem, details, isConnecting) = (nil, nil, true)
        Task {
            // When the phone is busy, a tap can come before what was just typed is
            // in place, and sending the old password again counts towards a lockout.
            try? await Task.sleep(for: .milliseconds(100))
            send()
        }
    }

    private func send() {
        let user = user.trimmingCharacters(in: .whitespaces)
        let login: Site.Login
        switch make {
        case .hikvision:
            guard let nvr = NVRAddress(address) else {
                (problem, isConnecting) = ("That address doesn’t look right. It’s usually four numbers, like 192.168.1.50.", false)
                return
            }
            login = .hikvision(NVRLogin(address: nvr, user: user, password: password))
        case .reolink:
            guard let uid = ReolinkLogin.uid(from: uid) else {
                (problem, isConnecting) = ("That UID doesn’t look right. It’s 16 letters and numbers, with no spaces.", false)
                return
            }
            login = .reolink(ReolinkLogin(uid: uid, user: user, password: password))
        case .ezviz: return signInToEzviz(user)
        }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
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

extension SetupView {
    private func signInToEzviz(_ user: String) {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var known: [String: String] = [:]
        if case .ezviz(let login)? = site?.login { known = login.codes }
        Task {
            let isDone = await signIn.goOn(user: user, password: password, known: known) { account, cameras in
                await store.add(account, cameras, name: typed.isEmpty ? "EZVIZ" : typed, replacing: site)
            }
            isConnecting = false
            if isDone { onDone() }
        }
    }
}

/// Copies what happened while connecting, to send to whoever can help.
struct CopyDetails: View {
    let details: () -> String?
    @State private var isCopied = false

    var body: some View {
        Button(isCopied ? "Copied" : "Copy connection details") {
            UIPasteboard.general.string = details()
            isCopied = true
        }
    }
}
