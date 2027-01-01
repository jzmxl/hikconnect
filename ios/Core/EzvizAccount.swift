import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An EZVIZ account as this phone keeps it, all of it secret.
struct EzvizLogin: Codable, Equatable {
    /// An email address or phone number.
    var user: String
    /// EZVIZ is only ever told this much of the password.
    var password: String
    /// What EZVIZ knows this phone by, so it needn't ask for a code each time.
    var phone: String
    /// Each part of the world has its own server.
    var host = Self.firstHost
    var session: String?
    var renewal: String?
    /// Where permission to watch comes from.
    var gate: String?
    /// Cameras' verification codes by serial number.
    var codes: [String: String] = [:]

    static let firstHost = "apiieu.ezvizlife.com"

    init(user: String, password: String, phone: String? = nil) {
        self.user = user
        self.password = md5Hex(password)
        self.phone = phone ?? md5Hex(UUID().uuidString)
    }

    /// How it's kept, in place of a password.
    var secret: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    init?(secret: String) {
        guard let kept = try? JSONDecoder().decode(EzvizLogin.self, from: Data(secret.utf8)) else { return nil }
        self = kept
    }
}

/// A camera on an EZVIZ account, and the way to it.
struct EzvizCamera: Codable, Equatable {
    /// What this app counts it as.
    var number = 0
    var serial: String
    /// Which of a device's cameras.
    var channel: Int
    var name: String
    var host: String
    var port: Int
    var business: String
    var isLocked: Bool
    /// Runs on a battery, so it's only woken when someone wants to see it.
    var sleeps: Bool
    /// Where its clock is set for.
    var zone: String?

    /// Gives new cameras numbers that no other has had.
    static func numbered(_ found: [EzvizCamera], after old: [EzvizCamera]) -> [EzvizCamera] {
        var next = (old.map(\.number).max() ?? -1) + 1
        return found.map { camera in
            var camera = camera
            if let before = old.first(where: { $0.serial == camera.serial && $0.channel == camera.channel }) {
                camera.number = before.number
            } else {
                camera.number = next
                next += 1
            }
            return camera
        }
    }

    /// Reads one page of an account's devices.
    static func read(_ page: [String: Any]) -> [EzvizCamera] {
        let devices = page["deviceInfos"] as? [[String: Any]] ?? [], relays = page["VTM"] as? [String: Any] ?? [:]
        let resources = page["resourceInfos"] as? [[String: Any]] ?? [], states = page["STATUS"] as? [String: Any] ?? [:]
        return devices.flatMap { device -> [EzvizCamera] in
            guard let serial = text(device["deviceSerial"]) else { return [] }
            let state = states[serial] as? [String: Any] ?? [:], more = state["optionals"] as? [String: Any] ?? [:]
            let kind = text(device["deviceCategory"]) ?? ""
            let own = resources.filter { text($0["deviceSerial"]) == serial && text($0["streamBizUrl"]) != nil }
            return own.compactMap { resource -> EzvizCamera? in
                guard let id = text(resource["resourceId"]), let relay = relays[id] as? [String: Any], let (host, port) = place(relay) else { return nil }
                var name = text(device["name"]) ?? "Camera"
                if own.count > 1 { name = text(resource["resourceName"]) ?? name }
                return EzvizCamera(serial: serial, channel: number(resource["localIndex"]) ?? 1, name: name, host: host, port: port,
                                   business: text(resource["streamBizUrl"]) ?? "", isLocked: number(state["isEncrypt"]) == 1,
                                   sleeps: kind.contains("Battery") || kind == "CatEye" || number(more["powerRemaining"]) != nil,
                                   zone: text(more["timeZone"]) ?? text(more["timezone"]))
            }
        }
    }

    static func place(_ relay: [String: Any]) -> (String, Int)? {
        guard let host = text(relay["externalIp"]) ?? text(relay["domain"]) ?? text(relay["internalIp"]),
              let port = number(relay["port"]), (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    /// Reads `Europe/London`, `UTC+01:00` and the like.
    static func offset(_ zone: String?, _ now: Date, here: TimeZone = .current) -> Int? {
        guard let zone else { return nil }
        if zone.contains("/") { return TimeZone(identifier: zone)?.secondsFromGMT(for: now) }
        guard let sign = zone.firstIndex(where: { $0 == "+" || $0 == "-" }) else { return ["UTC", "GMT"].contains(zone.uppercased()) ? standard(0, now, here) : nil }
        let parts = zone[zone.index(after: sign)...].split(separator: ":").compactMap { Int($0) }
        guard let hours = parts.first else { return nil }
        let seconds = hours > 99 ? (hours / 100 * 60 + hours % 100) * 60 : (hours * 60 + (parts.count > 1 ? parts[1] : 0)) * 60
        return standard(zone[sign] == "-" ? -seconds : seconds, now, here)
    }

    /// These leave out summer time. If it's the phone's own zone, that's known.
    private static func standard(_ seconds: Int, _ now: Date, _ here: TimeZone) -> Int {
        let own = here.secondsFromGMT(for: now)
        return seconds == own - Int(here.daylightSavingTimeOffset(for: now)) ? own : seconds
    }

    private static func text(_ value: Any?) -> String? {
        switch value {
        case let text as String: text.isEmpty || text == "null" ? nil : text
        case let number as NSNumber: number.stringValue
        default: nil
        }
    }

    private static func number(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue ?? (value as? String).flatMap { Int($0) } }
}

/// What came of signing in, other than being signed in.
enum EzvizProblem: Error, Equatable {
    case wrongLogin, needsCode, needsLetters(Data), wrongCode, tooManyCodes, tooManyPhones, locked(minutes: Int?), wrongClock
    case unreachable, noCameras, other(Int)

    init(code: Int, minutes: Int? = nil) {
        self = switch code {
        case 1013, 1014, 1226: .wrongLogin
        case 6002: .needsCode
        case 1011, 1012: .wrongCode
        case 1006, 1026, 1041, 1043: .tooManyCodes
        case 1069: .tooManyPhones
        case 1400: .locked(minutes: minutes)
        case 1407: .wrongClock
        default: .other(code)
        }
    }

    var message: String {
        switch self {
        case .wrongLogin: "EZVIZ didn’t accept that email or phone number and password."
        case .needsCode: "EZVIZ wants to check it’s you. Enter the code it just sent you."
        case .needsLetters: "EZVIZ wants to check you’re a person. Type the letters in the picture."
        case .wrongCode: "That code is wrong or too old. Ask for a new one."
        case .tooManyCodes: "EZVIZ has sent too many codes for now. Try again later."
        case .tooManyPhones: "The account is signed in on too many phones. Remove one in the EZVIZ app, under Login Management."
        case .locked(let minutes): "EZVIZ has locked the account for \(minutes.map { "\($0) minutes" } ?? "a while") after too many wrong passwords."
        case .wrongClock: "This phone’s clock is wrong. Set it to change by itself in the Settings app."
        case .unreachable: "Can’t reach EZVIZ’s servers. Check this phone’s connection."
        case .noCameras: "There are no cameras on that account."
        case .other(let code): "EZVIZ refused, with number \(code). Try again in a minute."
        }
    }

    /// Whether the person has to do something about it.
    var isRefusal: Bool {
        switch self {
        case .unreachable, .noCameras, .other: false
        default: true
        }
    }
}

/// Signs in to EZVIZ and asks it for things, which only the owner of the cameras
/// may. Its web address and messages are as the EZVIZ app uses them.
actor EzvizAccount {
    private(set) var login: EzvizLogin
    private let server: URL?
    private let web: URLSession
    private var renewing: Task<Void, Error>?
    /// It won't have us, and asking again would only lock the account.
    private var refusal: EzvizProblem?
    /// After it failed in some other way, it's left alone for a minute.
    private var restsUntil = Date.distantPast
    private var passes: [String] = []
    private var passesAt = Date.distantPast
    private var onChange: @Sendable (EzvizLogin) -> Void = { _ in }

    /// `server` is for tests.
    init(_ login: EzvizLogin, server: URL? = nil) {
        (self.login, self.server) = (login, server)
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 15
        web = URLSession(configuration: settings)
    }

    /// Told whenever there's something new to keep.
    func listen(_ onChange: @escaping @Sendable (EzvizLogin) -> Void) { self.onChange = onChange }

    func close() { web.invalidateAndCancel() }

    // MARK: Asking

    private struct Reply {
        var status = 0
        var values: [String: Any] = [:]
        /// 200 is good.
        var code: Int {
            let meta = values["meta"] as? [String: Any]
            return (meta?["code"] as? NSNumber)?.intValue ?? (meta?["code"] as? String).flatMap { Int($0) } ?? (status == 200 ? 0 : status)
        }
    }

    private static func encode(_ values: [(String, String)]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return values.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }.joined(separator: "&")
    }

    private func fetch(_ method: String, _ path: String, _ values: [(String, String)], on base: String? = nil) async throws -> (Data, Int) {
        let host = server?.absoluteString ?? base ?? "https://\(login.host)"
        let text = Self.encode(values)
        guard let url = URL(string: host + path + (method == "GET" && !text.isEmpty ? "?\(text)" : "")) else { throw EzvizProblem.unreachable }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if method != "GET" {
            request.httpBody = Data(text.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in [
            ("featureCode", login.phone), ("clientType", "3"), ("osVersion", ""), ("clientVersion", ""), ("netType", "WIFI"), ("customno", "1000001"),
            ("ssid", ""), ("clientNo", "web_site"), ("appId", "ys7"), ("language", "en_GB"), ("lang", "en"), ("sessionId", login.session ?? ""),
            ("User-Agent", "okhttp/3.12.1"),
        ] { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, reply) = try await web.data(for: request)
            return (data, (reply as? HTTPURLResponse)?.statusCode ?? 0)
        } catch { throw EzvizProblem.unreachable }
    }

    private func ask(_ method: String, _ path: String, _ values: [(String, String)] = [], on base: String? = nil) async throws -> Reply {
        let (data, status) = try await fetch(method, path, values, on: base)
        return Reply(status: status, values: (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    /// Asks as someone signed in, signing in again if that has run out.
    private func askSignedIn(_ method: String, _ path: String, on base: String? = nil, _ values: @escaping (EzvizLogin) -> [(String, String)]) async throws -> [String: Any] {
        if login.session == nil { try await renew(from: nil) }
        for attempt in 0..<2 {
            let used = login.session
            let reply = try await ask(method, path, values(login), on: base)
            if attempt == 0, reply.status == 401 || reply.code == 401 {
                try await renew(from: used)
                continue
            }
            guard reply.status == 200 else { throw EzvizProblem.unreachable }
            return reply.values
        }
        throw EzvizProblem.unreachable
    }

    // MARK: Signing in

    /// Whoever finds out first that the session has run out renews it for all.
    private func renew(from used: String?) async throws {
        if let refusal { throw refusal }
        if login.session != used { return }
        if let renewing { return try await renewing.value }
        guard Date.now >= restsUntil else { throw EzvizProblem.other(0) }
        let task = Task {
            if let renewal = login.renewal {
                let reply = try await ask("PUT", "/v3/apigateway/login", [("refreshSessionId", renewal), ("featureCode", login.phone), ("cuName", Self.name)])
                let new = reply.values["sessionInfo"] as? [String: Any] ?? [:]
                if reply.status == 200, let session = new["sessionId"] as? String, !session.isEmpty {
                    login.session = session
                    login.renewal = new["refreshSessionId"] as? String ?? renewal
                    return onChange(login)
                }
                guard reply.status < 500 else { throw EzvizProblem.unreachable }
            }
            try await signIn()
        }
        renewing = task
        defer { renewing = nil }
        do { try await task.value } catch {
            if let problem = error as? EzvizProblem, problem.isRefusal { refusal = problem } else if error as? EzvizProblem != .unreachable { restsUntil = .now + 60 }
            throw error
        }
    }

    /// What EZVIZ lists this phone as.
    private static let name = Data("Cameras".utf8).base64EncodedString()

    /// `code` is what EZVIZ sent to check who it is, and `letters` what's in its picture.
    func signIn(code: String? = nil, byEmail: Bool = true, letters: String? = nil) async throws {
        var usesOldWay = false
        for _ in 0..<5 {
            var password = login.password, path = "/v3/users/login/v5"
            if !usesOldWay, let key = try await ask("GET", "/v3/users/publickey").values["publicKey"] as? String, let key = RSAKey(key),
               let sealed = key.encrypt(Array("\(password),\(Int(Date.now.timeIntervalSince1970))".utf8)) {
                (password, path) = (Data(sealed).base64EncodedString(), "/v3/users/login/v6")
            } else { usesOldWay = true }
            var form = [("account", login.user), ("password", password), ("featureCode", login.phone), ("cuName", Self.name),
                        ("msgType", code == nil ? "0" : byEmail ? "3" : "1"), ("bizType", code == nil ? "" : "TERMINAL_BIND")]
            if let code { form.append(("smsCode", code)) }
            if let letters { form.append(("imageCode", letters)) }
            login.session = nil
            let reply = try await ask("POST", path, form)
            let place = reply.values["loginArea"] as? [String: Any], new = reply.values["loginSession"] as? [String: Any]
            switch reply.code {
            case 200:
                guard let session = new?["sessionId"] as? String, !session.isEmpty else { throw EzvizProblem.other(200) }
                (login.session, login.renewal, login.gate, refusal) = (session, new?["rfSessionId"] as? String, nil, nil)
                if let host = Self.host(place?["apiDomain"]) { login.host = host }
                return onChange(login)
            case 1100: // another part of the world
                guard let host = Self.host(place?["apiDomain"]), host != login.host else { throw EzvizProblem.other(1100) }
                login.host = host
            case 1015, 1101, 1141:
                let (picture, status) = try await fetch("GET", "/v3/captcha", [("account", login.user), ("featureCode", login.phone)])
                guard status == 200, picture.count > 100 else { throw EzvizProblem.other(reply.code) }
                throw EzvizProblem.needsLetters(picture)
            default:
                let problem = EzvizProblem(code: reply.code, minutes: (reply.values["lockMinutes"] as? NSNumber)?.intValue)
                // Some servers may not know the newer way, or have changed it.
                guard case .other = problem, !usesOldWay else { throw problem }
                usesOldWay = true
            }
        }
        throw EzvizProblem.other(0)
    }

    /// Only EZVIZ's own servers may be told the password.
    static func host(_ value: Any?) -> String? {
        guard var host = value as? String else { return nil }
        if let scheme = host.range(of: "://") { host = String(host[scheme.upperBound...]) }
        host = host.prefix { $0 != "/" && $0 != ":" }.lowercased()
        return host.hasSuffix(".ezvizlife.com") || host.hasSuffix(".ezvizru.com") ? host : nil
    }

    /// Has EZVIZ send a code to check who it is.
    func sendCode(byEmail: Bool) async throws {
        let reply = try await ask("POST", "/v3/users/checkcode/mt/unlogin/v5", [
            ("from", login.user), ("bizType", "TERMINAL_BIND"), ("msgType", byEmail ? "3" : "1"), ("imageCode", ""),
        ])
        if reply.code == 200 { return }
        let other = try await ask("POST", "/v3/sms/nologin/checkcode", [("from", login.user), ("bizType", "TERMINAL_BIND")])
        guard other.code == 200 else { throw EzvizProblem(code: reply.code) }
    }

    // MARK: Cameras

    func cameras() async throws -> [EzvizCamera] {
        var found: [EzvizCamera] = []
        for page in 0..<20 {
            let reply = try await askSignedIn("GET", "/v3/userdevices/v1/resources/pagelist") { _ in
                [("groupId", "-1"), ("limit", "50"), ("offset", "\(page * 50)"), ("filter", "CLOUD,CONNECTION,STATUS,VTM")]
            }
            found += EzvizCamera.read(reply)
            guard (reply["page"] as? [String: Any])?["hasNext"] as? Bool == true else { break }
        }
        return found
    }

    /// The relay a camera is at now, which can change.
    func place(of camera: EzvizCamera) async throws -> (String, Int)? {
        let reply = try await askSignedIn("GET", "/v3/streaming/vtm/\(camera.serial)/\(max(1, camera.channel))") { _ in [] }
        return (reply["streamServerConfig"] as? [String: Any]).flatMap(EzvizCamera.place)
    }

    /// The code that undoes a camera's encryption, if EZVIZ will tell.
    func code(of serial: String) async throws -> String? {
        let reply = try await askSignedIn("POST", "/api/device/query/encryptkey") { login in
            [("serial", serial), ("clientNo", "web_site"), ("clientType", "3"), ("netType", "WIFI"), ("featureCode", login.phone), ("sessionId", login.session ?? "")]
        }
        guard "\(reply["resultCode"] ?? "")" == "0", let code = reply["encryptkey"] as? String, !code.isEmpty else { return nil }
        return code
    }

    func set(codes: [String: String]) {
        login.codes = codes
        onChange(login)
    }

    // MARK: Watching

    /// One is needed for each stream.
    func pass(isFresh: Bool = false) async throws -> String {
        if isFresh || Date.now.timeIntervalSince(passesAt) > 300 { passes = [] }
        if passes.isEmpty {
            let gate = try await gate()
            // Part of it can only be read out of the session itself.
            let reply = try await askSignedIn("GET", "/vtdutoken2", on: gate) { login in
                [("ssid", login.session ?? ""), ("sign", Self.sign(login.session ?? "") ?? "")]
            }
            guard "\(reply["retcode"] ?? "")" == "0", let new = reply["tokens"] as? [String], !new.isEmpty else {
                login.gate = nil
                throw EzvizProblem.other((reply["retcode"] as? NSNumber)?.intValue ?? 0)
            }
            (passes, passesAt) = (new, .now)
        }
        return passes.count > 1 ? passes.removeFirst() : passes[0]
    }

    static func sign(_ session: String) -> String? {
        let parts = session.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var text = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        return Data(base64Encoded: text).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["s"] as? String
    }

    private func gate() async throws -> String {
        if let gate = login.gate { return gate }
        let reply = try await askSignedIn("GET", "/v3/configurations/system/info") { _ in [] }
        let told = Self.host((reply["systemConfigInfo"] as? [String: Any])?["authAddr"])
        let gate = "https://" + (told ?? Self.gateHost(for: login.host))
        login.gate = gate
        onChange(login)
        return gate
    }

    static func gateHost(for host: String) -> String {
        if host.hasSuffix(".ezvizru.com") { return "rusauth.ezvizru.com" }
        let area = host.dropLast(".ezvizlife.com".count)
        return "\(area.hasPrefix("apii") ? area.dropFirst(4) : "eu")auth.ezvizlife.com"
    }

    // MARK: Recordings

    /// What's on a camera's card, or nil if EZVIZ won't say. Times are the
    /// camera's wall clock (see NVRTime).
    func recordings(of camera: EzvizCamera, _ span: Footage) async throws -> [Footage]? {
        var found: [Footage] = [], waiting = [span], asked = 0
        // Some number a camera's only channel from nought here.
        var channels = camera.channel == 1 ? [1, 0] : [camera.channel]
        while let next = waiting.popLast(), asked < 40 {
            asked += 1
            let channel = channels[0]
            let reply = try await askSignedIn("GET", "/v3/streaming/v2/records") { _ in
                [("deviceSerial", camera.serial), ("channelNo", "\(channel)"), ("startTime", String(NVRTime.long(next.start).dropLast())),
                 ("stopTime", String(NVRTime.long(next.end).dropLast())), ("size", "100"), ("sortBy", "0"), ("requireLabel", "0")]
            }
            guard let records = Self.records(in: reply) else { return nil }
            if records.isEmpty, found.isEmpty, channels.count > 1 {
                channels.removeFirst()
                waiting.append(next)
                continue
            }
            if records.count >= 100, next.end.timeIntervalSince(next.start) > 60 {
                // There may be more than fit, so half at a time.
                let middle = next.start + (next.end.timeIntervalSince(next.start) / 2).rounded()
                waiting += [Footage(start: middle, end: next.end), Footage(start: next.start, end: middle)]
                continue
            }
            if !records.isEmpty { channels = [channel] }
            found += records.compactMap { record in
                func time(_ names: [String]) -> Date? { names.lazy.compactMap { record[$0] as? String }.first.flatMap(NVRTime.parse) }
                guard let start = time(["B", "begin", "startTime"]), let end = time(["E", "end", "stopTime"]), end > start else { return nil }
                return Footage(start: start, end: end)
            }
        }
        return found.joined()
    }

    static func records(in value: Any) -> [[String: Any]]? {
        switch value {
        case let list as [Any]: return list.compactMap { $0 as? [String: Any] }
        case let text as String:
            guard let data = Data(base64Encoded: text), let plain = inflate([UInt8](data)) else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(plain))).flatMap(records)
        case let values as [String: Any]:
            for name in ["records", "record", "files", "fileList", "videos", "videoList", "data"] {
                if let inside = values[name], !(inside is NSNull), let found = records(in: inside) { return found }
            }
            return nil
        default: return nil
        }
    }
}
