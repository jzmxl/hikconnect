import Foundation

/// The few things the NVR offers over its web interface. All are optional:
/// the app works without them.
final class NVRWeb: NSObject, URLSessionTaskDelegate {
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
