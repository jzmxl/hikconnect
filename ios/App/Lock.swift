import LocalAuthentication
import Observation
import SwiftUI

/// Optionally asks for Face ID, or the phone's passcode, each time the app is opened.
@MainActor @Observable final class Lock {
    static let key = "isLockOn"
    private(set) var isOn = UserDefaults.standard.bool(forKey: key)
    private(set) var isLocked = UserDefaults.standard.bool(forKey: key)
    @ObservationIgnored private var hasAsked = false
    @ObservationIgnored private var isAsking = false

    /// Turning it on checks that it works first.
    func turn(on: Bool) async {
        if on, !(await check()) { return }
        isOn = on
        UserDefaults.standard.set(on, forKey: Self.key)
    }

    func close() {
        isLocked = isOn
        hasAsked = false
    }

    /// Asks once by itself. After that it's up to the Unlock button, or
    /// cancelling would only bring the question back.
    func opened() async {
        guard isLocked, !hasAsked else { return }
        await unlock()
    }

    func unlock() async {
        hasAsked = true
        if await check() { isLocked = false }
    }

    private func check() async -> Bool {
        guard !isAsking else { return false }
        isAsking = true
        defer { isAsking = false }
        for attempt in 0...1 {
            do {
                return try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "See your cameras")
            } catch {
                log.notice("unlocking: \(error)")
                let code = (error as? LAError)?.code
                // iOS itself broke off, before anyone could answer. Its part of this starts again by then.
                if attempt == 0, code == .invalidContext { continue }
                // With no passcode on the phone any more, nobody could ever unlock it.
                return isLocked && code == .passcodeNotSet
            }
        }
        return false
    }
}

struct LockView: View {
    let lock: Lock
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 32) {
            Lens(theme: theme, size: 96)
            Button { Task { await lock.unlock() } } label: {
                Text("Unlock").font(.headline).foregroundStyle(.black)
                    .padding(.horizontal, 34)
                    .frame(minHeight: 54)
                    .background(theme.accent, in: .capsule)
            }
            .buttonStyle(Press(depth: 0.93))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Backdrop() }
    }
}
