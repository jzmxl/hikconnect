import SwiftUI

/// Asks for the NVR's details, the first time or when they change.
struct SetupView: View {
    let store: Store
    var onDone: () -> Void = {}

    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var problem: String?
    @State private var isConnecting = false
    @Environment(\.theme) private var theme

    var body: some View {
        Form {
            if store.login == nil {
                VStack(alignment: .leading, spacing: 20) {
                    Lens(theme: theme, size: 64)
                    Text("See your cameras").font(.wide(.title))
                }
                .padding(.top, 24)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 0))
            }
            Section {
                TextField("Address, like 192.168.1.50", text: $address)
                    .keyboardType(.URL)
                    .accessibilityIdentifier("address")
                TextField("Username", text: $user)
                    .textContentType(.username)
                    .accessibilityIdentifier("user")
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .accessibilityIdentifier("password")
            } header: {
                Text("Your NVR")
            } footer: {
                Text(problem ?? "The same login you use on the NVR itself, not your Hik-Connect account. It stays on this phone.")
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
            .disabled(isConnecting || address.isEmpty || user.isEmpty || password.isEmpty)
            .listRowBackground(theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(theme.background)
        .disabled(isConnecting)
        .onAppear {
            guard let login = store.login, address.isEmpty else { return }
            let a = login.address
            address = a.rtspPort == 554 ? a.host : "\(a.host):\(a.rtspPort)"
            user = login.user
        }
    }

    private func connect() {
        guard let nvr = NVRAddress(address) else {
            problem = "That address doesn’t look right. It’s usually four numbers, like 192.168.1.50."
            return
        }
        problem = nil
        isConnecting = true
        Task {
            do {
                try await store.connect(NVRLogin(address: nvr, user: user.trimmingCharacters(in: .whitespaces), password: password))
                onDone()
            } catch {
                problem = (error as? StreamFailure ?? .lost).message
            }
            isConnecting = false
        }
    }
}
