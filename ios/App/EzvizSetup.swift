import SwiftUI

/// Signing in to EZVIZ, which may ask a thing or two before it lets anyone in.
@MainActor @Observable final class EzvizSignIn {
    enum Step: Equatable { case login, code, letters, cameras }

    private(set) var step = Step.login
    /// What to say about it, and whether that's something that went wrong.
    private(set) var message: String?
    private(set) var isProblem = false
    var code = ""
    var letters = ""
    private(set) var picture: UIImage?
    private(set) var cameras: [EzvizCamera] = []
    /// Cameras' verification codes by serial number.
    var codes: [String: String] = [:]
    @ObservationIgnored private var account: EzvizAccount?
    @ObservationIgnored private var isByEmail = true

    /// Those that need a code nobody could tell us.
    var unknown: [EzvizCamera] {
        var seen: Set<String> = []
        return cameras.filter { $0.isLocked && seen.insert($0.serial).inserted }
    }

    var canGoOn: Bool {
        switch step {
        case .login, .cameras: true
        case .code: code.count >= 4
        case .letters: !letters.isEmpty
        }
    }

    func startOver() {
        if let account { Task { await account.close() } }
        (account, step, message, code, letters, picture, cameras) = (nil, .login, nil, "", "", nil, [])
    }

    /// Goes on with whatever has been entered. True once it's all done.
    func goOn(user: String, password: String, known: [String: String], finish: (EzvizAccount, [EzvizCamera]) async -> Void) async -> Bool {
        (message, isProblem) = (nil, false)
        do {
            switch step {
            case .login:
                codes = known
                isByEmail = user.contains("@")
                var login = EzvizLogin(user: user, password: password, phone: Self.phone)
                login.codes = known
                account = EzvizAccount(login, server: Site.ezvizServer)
                try await account?.signIn()
            case .code: try await account?.signIn(code: code.trimmingCharacters(in: .whitespaces), byEmail: isByEmail)
            case .letters: try await account?.signIn(letters: letters.trimmingCharacters(in: .whitespaces))
            case .cameras: return await end(finish)
            }
            guard let account else { return false }
            let found = try await account.cameras()
            guard !found.isEmpty else { throw EzvizProblem.noCameras }
            for serial in Set(found.filter(\.isLocked).map(\.serial)) where codes[serial] == nil {
                codes[serial] = try? await account.code(of: serial)
            }
            cameras = found
            guard unknown.contains(where: { codes[$0.serial] == nil }) else { return await end(finish) }
            cameras = found.filter { !$0.isLocked || codes[$0.serial] == nil } + found.filter { $0.isLocked && codes[$0.serial] != nil }
            step = .cameras
            message = "These cameras’ video is encrypted. The code is on each camera’s label, usually 6 capital letters. Leave one empty to add it later."
        } catch {
            await handle(error as? EzvizProblem ?? .unreachable)
        }
        return false
    }

    private func end(_ finish: (EzvizAccount, [EzvizCamera]) async -> Void) async -> Bool {
        guard let account else { return false }
        await account.set(codes: codes.compactMapValues { EzvizCodes.tidy($0) })
        await finish(account, cameras)
        return true
    }

    private func handle(_ problem: EzvizProblem) async {
        switch problem {
        case .needsCode where step != .code: await sendCode()
        case .needsLetters(let data):
            isProblem = step == .letters
            (step, letters, picture) = (.letters, "", UIImage(data: data))
            message = isProblem ? "Those weren’t the letters. Try these." : problem.message
        default:
            (message, isProblem) = (problem.message, true)
            if problem == .wrongLogin { step = .login }
        }
    }

    func sendCode() async {
        do {
            try await account?.sendCode(byEmail: isByEmail)
            (step, code, isProblem) = (.code, "", false)
            message = "EZVIZ wants to check it’s you. Enter the code it just sent you by \(isByEmail ? "email" : "text message")."
        } catch { (message, isProblem) = ((error as? EzvizProblem ?? .unreachable).message, true) }
    }

    /// What EZVIZ knows this phone by. A new one each time would soon be too many.
    private static var phone: String {
        let key = "ezvizPhone"
        if let phone = UserDefaults.standard.string(forKey: key) { return phone }
        let new = md5Hex(UUID().uuidString)
        UserDefaults.standard.set(new, forKey: key)
        return new
    }
}

/// Whatever EZVIZ wants to know next.
struct EzvizStep: View {
    @Bindable var signIn: EzvizSignIn

    var body: some View {
        switch signIn.step {
        case .login: EmptyView()
        case .code:
            TextField("Code", text: $signIn.code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .accessibilityIdentifier("ezviz-code")
            Button("Send another code") { Task { await signIn.sendCode() } }
        case .letters:
            if let picture = signIn.picture {
                Image(uiImage: picture).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 90).accessibilityLabel("Letters to type")
            }
            TextField("Letters in the picture", text: $signIn.letters).accessibilityIdentifier("ezviz-letters")
        case .cameras:
            ForEach(signIn.unknown, id: \.serial) { camera in CodeField(camera: camera, codes: $signIn.codes) }
        }
    }
}

private struct CodeField: View {
    let camera: EzvizCamera
    @Binding var codes: [String: String]

    var body: some View {
        LabeledContent(camera.name) {
            TextField("Code", text: Binding { codes[camera.serial] ?? "" } set: { codes[camera.serial] = $0 })
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .monospaced()
                .accessibilityIdentifier("code-\(camera.name)")
        }
    }
}

/// The codes that undo cameras' encryption, to change at any time.
struct EzvizCodes: View {
    let site: Site
    @State private var codes: [String: String] = [:]
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    private var known: [String: String] { if case .ezviz(let login) = site.login { login.codes } else { [:] } }
    private var tidied: [String: String] { codes.compactMapValues(Self.tidy) }

    nonisolated static func tidy(_ code: String) -> String? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? nil : code
    }

    var body: some View {
        Form {
            Section {
                ForEach(site.devices.filter { camera in site.devices.first { $0.serial == camera.serial } == camera }, id: \.serial) {
                    CodeField(camera: $0, codes: $codes)
                }
            } footer: {
                Text("Only for cameras with video encryption on. The code is on the camera’s label, usually 6 capital letters. If you changed it in the EZVIZ app, use the new one.")
            }
            .listRowBackground(theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(theme.background)
        .navigationTitle("Verification codes")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    site.set(codes: tidied)
                    dismiss()
                }
                .disabled(tidied == known)
            }
        }
        .onAppear { if codes.isEmpty { codes = known } }
    }
}
