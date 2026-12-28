import Foundation

/// Why there's no picture.
enum StreamFailure: Error, Equatable {
    case badLogin, noSuchStream, unsupported, unreachable, localNetworkDenied, refused, lost
    // Only Reolink
    case noServers, serverSilent, unknownRecorder, recorderSilent, noLogin, accountLogin

    init(_ error: Error) {
        switch error as? RTSPError {
        case .badLogin: self = .badLogin
        case .noSuchStream: self = .noSuchStream
        case .noVideo: self = .unsupported
        case .refused: self = .refused
        default: self = .lost
        }
    }

    var message: String {
        switch self {
        case .badLogin: "The NVR didn’t accept that username and password."
        case .noSuchStream: "The NVR has no camera on that channel."
        case .unsupported: "The camera’s video format isn’t supported. Set it to H.264 or H.265."
        case .unreachable: "Can’t reach the NVR. Check the address. Away from home, check that your VPN is on."
        case .localNetworkDenied: "This app isn’t allowed on your network. Turn on Local Network for Cameras in Settings, Privacy & Security."
        case .refused: "The NVR refused to send video. It may have too many viewers."
        case .lost: "The connection to the NVR was lost."
        case .noServers: "Can’t reach Reolink’s servers. Check this phone’s connection, or try without Wi-Fi."
        case .serverSilent: "Reolink’s servers stopped answering. Try again in a minute."
        case .unknownRecorder: "Reolink’s servers can’t find that NVR. Check the UID, and that the NVR works in the Reolink app."
        case .recorderSilent: "Reolink’s servers found the NVR, but it didn’t answer. Check that it works in the Reolink app."
        case .noLogin: "Reached the NVR, but it didn’t finish logging in. Try again in a minute."
        case .accountLogin: "This NVR only accepts Reolink account logins, which this app can’t use."
        }
    }
}

enum StreamEvent {
    case playing
    case frame(Frame)
}

/// One stream being received. Both are called on the queue it was made with.
protocol VideoFeed: AnyObject {
    func start()
    /// Ends without calling `onEnd`.
    func stop()
}

/// A recorder that video can come from.
protocol VideoSource: AnyObject, Sendable {
    /// How long a first picture can reasonably take.
    var patience: TimeInterval { get }
    func feed(channel: Int, quality: Quality, queue: DispatchQueue,
              onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> VideoFeed
    /// Called when a stream has begun and a whole picture would help.
    @MainActor func requestKeyframe(channel: Int, quality: Quality) async
    func close()
}
