import Foundation

/// The few things the NVR offers over its web interface. All are optional:
/// the app works without them.
final class NVRWeb: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let login: NVRLogin
    private var keyframesWork = true
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()

    init(login: NVRLogin) { self.login = login }

    func close() { session.invalidateAndCancel() }

    func cameras() async -> [Camera] {
        guard let (data, response) = try? await session.data(from: login.address.channelListURL),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return parseChannelList(data)
    }

    /// Asks for a whole picture now. Without it, video starts at the next
    /// scheduled one, which can be seconds away.
    @MainActor func requestKeyframe(channel: Int, quality: Quality) async {
        guard keyframesWork else { return }
        var request = URLRequest(url: login.address.keyframeURL(channel: channel, quality))
        request.httpMethod = "PUT"
        guard let (_, response) = try? await session.data(for: request) else { return }
        if (response as? HTTPURLResponse)?.statusCode != 200 { keyframesWork = false }
    }

    /// As last asked.
    @MainActor private(set) var knownClockOffset: TimeInterval?

    /// How far the NVR's wall clock is from GMT.
    @MainActor func clockOffset() async -> TimeInterval? {
        guard let (data, response) = try? await session.data(from: login.address.clockURL),
              (response as? HTTPURLResponse)?.statusCode == 200, let clock = parseClock(data) else { return nil }
        knownClockOffset = clock.timeIntervalSince(.now)
        return knownClockOffset
    }

    /// What was recorded between two times, or nil if the NVR won't say.
    @MainActor func footage(channel: Int, from: Date, to: Date, motionOnly: Bool = false) async -> [Footage]? {
        var search = FootageSearch(channel: channel, from: from, to: to, motionOnly: motionOnly)
        for _ in 0..<50 {
            var request = URLRequest(url: login.address.footageSearchURL, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
            request.httpBody = search.body
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200, let more = search.receive(data) else {
                log.notice("channel \(channel): the NVR wouldn't list its footage")
                return nil
            }
            if !more { break }
        }
        return search.found
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Once only: the NVR locks out an address after a few wrong logins.
        guard challenge.previousFailureCount == 0,
              challenge.protectionSpace.authenticationMethod != NSURLAuthenticationMethodServerTrust else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        completionHandler(.useCredential, URLCredential(user: login.user, password: login.password, persistence: .forSession))
    }
}
