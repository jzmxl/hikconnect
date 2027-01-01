import Network
import Observation
import UIKit

/// The Tailscale that's built into the app, for reaching home from elsewhere
/// without a VPN. Nothing but the app's own connections go through it, and it
/// runs only while the app is open and home can't be reached without it.
@MainActor @Observable final class Tailnet {
    static let shared = Tailnet()

    enum State: Equatable {
        case off, starting, signIn(URL), approval, running, failed(String)

        /// It'll stay this way until someone does something.
        var isStuck: Bool {
            switch self {
            case .signIn, .approval, .failed: true
            default: false
            }
        }
    }

    /// What it has to run for.
    private enum Need { case away, settings }

    /// As told by TailnetState.
    private struct Report: Decodable { var state: String, url: String?, account: String?, routes: [String]?, problem: String? }

    private static let onKey = "tailscale", accountKey = "tailscaleAccount"
    private(set) var isOn = UserDefaults.standard.bool(forKey: onKey)
    /// Whose it is, once someone has signed in.
    private(set) var account = UserDefaults.standard.string(forKey: accountKey)
    private(set) var state = State.off
    /// The home networks that others in the account lead to.
    private(set) var routes: [String] = []
    /// The phone went from one network to another.
    @ObservationIgnored var onMove: () -> Void = {}

    @ObservationIgnored private var needs: Set<Need> = []
    @ObservationIgnored private var proxy: Way?
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// The ways that worked.
    @ObservationIgnored private var ways: [String: Way] = [:]
    @ObservationIgnored private var looking: [String: Task<Way?, Never>] = [:]
    /// Goes up whenever what was known about ways means nothing any more.
    @ObservationIgnored private var era = 0
    /// Something may still be coming this way.
    @ObservationIgnored private var isUsed = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var network: String?
    @ObservationIgnored private var interface = ""
    /// No Wi-Fi and no VPN, so home certainly isn't next door.
    @ObservationIgnored private var isOnlyMobile = false
    /// Calls into the library, one at a time, as some of them wait.
    nonisolated private let queue = DispatchQueue(label: "tailnet", qos: .userInitiated)

    private init() {
        Ways.look = { host, port in await Tailnet.shared.way(to: host, port) }
        Ways.forget = { host in Task { @MainActor in Tailnet.shared.ways[host] = nil } }
        monitor.pathUpdateHandler = { path in
            let interfaces = path.availableInterfaces.map(\.name)
            let isOnlyMobile = path.usesInterfaceType(.cellular) && !path.availableInterfaces.contains { $0.type != .cellular }
            let network = "\(path.status) \(interfaces) \(path.gateways)"
            DispatchQueue.main.async { MainActor.assumeIsolated { Tailnet.shared.moved(to: network, interfaces.first ?? "", isOnlyMobile) } }
        }
        monitor.start(queue: DispatchQueue(label: "network"))
    }

    /// What to say on the main screen when home can't be reached.
    var complaint: String? {
        guard isOn, needs.contains(.away) else { return nil }
        return switch state {
        case .signIn: account == nil ? "To see these cameras away from home, sign in to Tailscale in Settings." : "Tailscale wants you to sign in again. You can do that in Settings."
        case .approval: "Tailscale is waiting for this phone to be approved in your account."
        case .failed: "Tailscale couldn’t start. Check it in Settings."
        default: nil
        }
    }

    func turn(on: Bool) {
        isOn = on
        UserDefaults.standard.set(on, forKey: Self.onKey)
        forgetWays()
        if !on { needs.remove(.away) }
        update()
        onMove()
    }

    /// Settings shows how it's doing, so it runs there even at home.
    func settings(areOpen: Bool) {
        if areOpen { needs.insert(.settings) } else { needs.remove(.settings) }
        update()
    }

    func signOut() {
        (account, isOn, needs) = (nil, false, needs.subtracting([.away]))
        UserDefaults.standard.set(false, forKey: Self.onKey)
        UserDefaults.standard.removeObject(forKey: Self.accountKey)
        end { TailnetSignOut() }
        onMove()
    }

    /// The app was opened. While someone's proving who they are, there's time to get ready.
    func wake() {
        guard isOn, account != nil, isOnlyMobile else { return }
        needs.insert(.away)
        update()
    }

    /// The app isn't open any more, so nothing may go on running.
    func sleep() {
        needs = []
        guard state != .off else { return forgetWays() }
        let task = UIApplication.shared.beginBackgroundTask()
        end {
            Thread.sleep(forTimeInterval: 0.4) // for the recorder to hear that nobody's watching any more
            TailnetStop()
        }
        queue.async { DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) } }
    }

    // MARK: Running

    private func update() {
        if isOn, !needs.isEmpty {
            begin()
        } else if state != .off, !isUsed || !isOn {
            end { TailnetStop() }
        }
    }

    private func begin() {
        guard state == .off else { return }
        state = .starting
        let folder = URL.applicationSupportDirectory.appending(path: "tailnet")
        var control = ""
        #if DEBUG
        control = ProcessInfo.processInfo.environment["TAILNET_CONTROL"] ?? ""
        if ProcessInfo.processInfo.environment["START_AFRESH"] != nil, account == nil { try? FileManager.default.removeItem(at: folder) }
        #endif
        let name = "Cameras on \(UIDevice.current.model)", interface = interface
        queue.async { [control] in
            // Who this phone is in the account is for this phone only, and stays here.
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var folder = folder, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            TailnetMoved(interface)
            TailnetStart(folder.path(percentEncoded: false), name, control)
        }
        let began = Date.now
        watching = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let report = await self.report(), !Task.isCancelled { await self.heard(report, began) }
                try? await Task.sleep(for: .seconds(self.state == .running ? 3 : 0.1))
            }
        }
    }

    private func end(_ how: @escaping @Sendable () -> Void) {
        watching?.cancel()
        (watching, proxy, isUsed, state, routes) = (nil, nil, false, .off, [])
        forgetWays()
        queue.async(execute: how)
    }

    private nonisolated func report() async -> Report? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let text = TailnetState() else { return continuation.resume(returning: nil) }
                defer { TailnetFree(text) }
                continuation.resume(returning: try? JSONDecoder().decode(Report.self, from: Data(String(cString: text).utf8)))
            }
        }
    }

    private nonisolated func openProxy() async -> Way? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let text = TailnetProxy() else { return continuation.resume(returning: nil) }
                defer { TailnetFree(text) }
                let parts = String(cString: text).split(separator: " ")
                guard parts.count == 2, let port = UInt16(parts[0]) else { return continuation.resume(returning: nil) }
                continuation.resume(returning: .tailnet(port: port, password: String(parts[1])))
            }
        }
    }

    private func heard(_ report: Report, _ began: Date) async {
        let new: State
        switch report.state {
        case "running":
            if proxy == nil {
                let opened = await openProxy()
                guard !Task.isCancelled, let opened else { return }
                proxy = opened
                log.notice("tailscale: ready after \(Int(Date.now.timeIntervalSince(began) * 1000)) ms")
            }
            new = .running
            routes = report.routes ?? []
            if let account = report.account, !account.isEmpty, account != self.account {
                self.account = account
                UserDefaults.standard.set(account, forKey: Self.accountKey)
            }
        case "login": new = report.url.flatMap(URL.init(string:)).map(State.signIn) ?? .starting
        case "approval": new = .approval
        case "failed": new = .failed(report.problem ?? "")
        case "off": return // it hasn't begun yet
        default: new = .starting
        }
        guard state != new else { return }
        let wasStuck = state.isStuck
        state = new
        if wasStuck, new == .running {
            forgetWays()
            onMove()
        }
    }

    // MARK: Finding the way

    private func forgetWays() {
        era += 1
        ways = [:]
        for task in looking.values { task.cancel() }
        looking = [:]
    }

    private func moved(to network: String, _ interface: String, _ isOnlyMobile: Bool) {
        (self.interface, self.isOnlyMobile) = (interface, isOnlyMobile)
        guard self.network != network else { return }
        let isFirst = self.network == nil
        self.network = network
        guard !isFirst else { return }
        forgetWays()
        if state != .off { queue.async { TailnetMoved(interface) } }
        onMove()
    }

    private func way(to host: String, _ port: Int) async -> Way {
        guard isHomeAddress(host) else { return .straight }
        while isOn {
            if let known = ways[host] { return known }
            let began = era, task = looking[host] ?? Task { await look(for: host, port) }
            looking[host] = task
            let found = await task.value
            guard began == era else { continue } // the phone has moved meanwhile
            if looking[host] == task { looking[host] = nil }
            guard let found else { return .straight }
            ways[host] = found
            if found == .straight {
                // At home. It needn't run, unless something still uses it.
                if !isUsed, looking.isEmpty { needs.remove(.away); update() }
            } else {
                isUsed = true
            }
            return found
        }
        return .straight
    }

    /// Whichever answers first. Nil if neither does.
    private func look(for host: String, _ port: Int) async -> Way? {
        enum Found { case way(Way), nothing }
        let isOnlyMobile = isOnlyMobile
        return await withTaskGroup(of: Found?.self) { group in
            if !isOnlyMobile { group.addTask { await answers(host, port, by: .straight) ? .way(.straight) : nil } }
            group.addTask {
                // At home the answer comes well before this, and it's never even started.
                if !isOnlyMobile { try? await Task.sleep(for: .seconds(0.3)) }
                while !Task.isCancelled {
                    guard let way = await self.ready() else { return isOnlyMobile ? .nothing : nil }
                    if await answers(host, port, by: way) { return .way(way) }
                    try? await Task.sleep(for: .seconds(0.25)) // it takes a moment to hear who else is there
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(9))
                return .nothing
            }
            defer { group.cancelAll() }
            for await found in group {
                switch found {
                case .way(let way): return way
                case .nothing: return nil
                case nil: continue
                }
            }
            return nil
        }
    }

    /// Waits until it's up. Nil if that takes someone's help.
    private func ready() async -> Way? {
        while !Task.isCancelled, isOn {
            needs.insert(.away)
            update()
            if state == .running, let proxy { return proxy }
            if state.isStuck { return nil }
            try? await Task.sleep(for: .seconds(0.05))
        }
        return nil
    }

    /// For Settings: whether it leads to a recorder, even if that's next door.
    func leadsTo(_ host: String, _ port: Int) async -> Bool {
        guard state == .running, let proxy else { return false }
        return await answers(host, port, by: proxy)
    }
}

/// Whether anything answers there. It hangs up at once.
private func answers(_ host: String, _ port: Int, by way: Way) async -> Bool {
    let probe = Probe(NWConnection(to: host, port, by: way, timeout: 6))
    return await withTaskCancellationHandler { await probe.run() } onCancel: { probe.finish(false) }
}

private final class Probe: @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var result: Bool?
    private var waiting: CheckedContinuation<Bool, Never>?

    init(_ connection: NWConnection) { self.connection = connection }

    func run() async -> Bool {
        await withCheckedContinuation { continuation in
            let known: Bool? = lock.withLock {
                if result == nil { waiting = continuation }
                return result
            }
            if let known { return continuation.resume(returning: known) }
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.finish(true)
                case .failed, .cancelled: self?.finish(false)
                // Refused, or it's not allowed yet. A network may still come.
                case .waiting(let error): if case .posix(.ECONNREFUSED) = error { self?.finish(false) }
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            if lock.withLock({ result != nil }) { connection.cancel() }
        }
    }

    func finish(_ answered: Bool) {
        let waiting: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = answered
            defer { self.waiting = nil }
            return self.waiting
        }
        connection.cancel()
        waiting?.resume(returning: answered)
    }
}
