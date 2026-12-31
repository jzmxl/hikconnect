import Dispatch
import Foundation

/// Why there's no picture.
enum StreamFailure: Error, Equatable {
    case badLogin, noSuchStream, unsupported, unreachable, localNetworkDenied, refused, lost
    // Only Reolink
    case noServers, serverSilent, unknownRecorder, recorderSilent, noLogin, accountLogin
    // Only EZVIZ
    case noEzviz, cameraOffline, cameraBusy, privacyOn, needsCode, wrongCode

    /// Asking again won't help until something is changed here.
    var isFinal: Bool { [.badLogin, .needsCode, .wrongCode].contains(self) }

    /// How long to leave it at least before asking again.
    var pause: TimeInterval { self == .cameraOffline || self == .privacyOn ? 30 : self == .cameraBusy ? 15 : 0 }

    init(_ error: Error) {
        switch error as? RTSPError {
        case .badLogin: self = .badLogin
        case .noSuchStream: self = .noSuchStream
        case .noVideo: self = .unsupported
        case .refused: self = .refused
        default: self = .lost
        }
    }

    /// In a word or two, if it's about the one camera.
    var brief: String? {
        switch self {
        case .cameraOffline: "Offline"
        case .cameraBusy: "Busy"
        case .privacyOn: "Privacy on"
        case .needsCode: "Needs its code"
        case .wrongCode: "Wrong code"
        default: nil
        }
    }

    var message: String {
        switch self {
        case .badLogin: "The NVR didn’t accept that username and password."
        case .noSuchStream: "The NVR has no camera on that channel."
        case .unsupported: "The camera’s video format isn’t supported. Set it to H.264 or H.265."
        case .unreachable: "Can’t reach the NVR. Check the address. Away from home, turn on Tailscale in Settings, or your VPN."
        case .localNetworkDenied: "This app isn’t allowed on your network. Turn on Local Network for Cameras in Settings, Privacy & Security."
        case .refused: "The NVR refused to send video. It may have too many viewers."
        case .lost: "The connection was lost."
        case .noServers: "Can’t reach Reolink’s servers. Check this phone’s connection, or try without Wi-Fi."
        case .serverSilent: "Reolink’s servers stopped answering. Try again in a minute."
        case .unknownRecorder: "Reolink’s servers can’t find that NVR. Check the UID, and that the NVR works in the Reolink app."
        case .recorderSilent: "Reolink’s servers found the NVR, but it didn’t answer. Check that it works in the Reolink app."
        case .noLogin: "Reached the NVR, but it didn’t finish logging in. Try again in a minute."
        case .accountLogin: "This NVR only accepts Reolink account logins, which this app can’t use."
        case .noEzviz: "Can’t reach EZVIZ’s servers. Check this phone’s connection."
        case .cameraOffline: "The camera isn’t connected to EZVIZ. Check its power and its Wi-Fi."
        case .cameraBusy: "The camera can’t send any more video right now. Close it in the EZVIZ app, or wait a minute."
        case .privacyOn: "The camera is asleep. Turn off its sleep or privacy mode in the EZVIZ app."
        case .needsCode: "This camera’s video is encrypted. Add its code in Settings, under Verification codes."
        case .wrongCode: "That verification code doesn’t fit this camera. Change it in Settings, under Verification codes."
        }
    }
}

enum StreamEvent {
    case playing
    case frame(Frame)
    case sound(Sound)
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
    func feed(channel: Int, quality: Quality, withSound: Bool, queue: DispatchQueue,
              onEvent: @escaping (StreamEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> VideoFeed
    /// Called when a stream has begun and a whole picture would help.
    @MainActor func requestKeyframe(channel: Int, quality: Quality) async
    func close()
}

/// A recording being played, from one moment on.
protocol ReplayFeed: AnyObject {
    /// How many pictures to have ready: it's told to stop reading above the most
    /// and to go on below the least.
    var stock: ClosedRange<Int> { get }
    /// Turn off to leave whatever comes next with the recorder for now.
    var isReading: Bool { get set }
    func start()
    /// Ends without calling `onEnd`.
    func stop()
}

enum ReplayEvent {
    case playing
    case frame(Frame)
    /// Nothing more is coming.
    case finished
}

/// Where a recorder's footage comes from. Times are its wall clock (see NVRTime).
protocol FootageSource: AnyObject, Sendable {
    /// Whether looking for a place is better done in small pictures.
    var hasSmall: Bool { get }
    /// Whether it can be asked for a single picture while it plays something else.
    var canPeek: Bool { get }
    /// As last asked.
    @MainActor var knownClockOffset: TimeInterval? { get }
    /// How far the recorder's wall clock is from GMT.
    func clockOffset() async -> TimeInterval?
    /// What was recorded in a day, or nil if the recorder won't say.
    func footage(channel: Int, day: Date) async -> [Footage]?
    /// Everything reported, which may overlap: all there is so far, each time
    /// there's more. Nothing at all if the recorder won't say. What was before
    /// `since` may be left out.
    func motion(channel: Int, day: Date, since: Date?) -> AsyncStream<[Motion]>
    /// The kinds of motion a camera can tell apart.
    func kinds(channel: Int) async -> Set<Motion.Kind>
    /// `speed` is how many times faster than it happened it's wanted, at least 1.
    /// Not every recorder can. Infinite is to copy it: as fast as it can come,
    /// with nothing left out.
    func replay(channel: Int, span: Footage, quality: Quality, speed: Double, queue: DispatchQueue,
                onEvent: @escaping (ReplayEvent) -> Void, onEnd: @escaping (StreamFailure) -> Void) -> ReplayFeed
}

extension FootageSource {
    var canPeek: Bool { false }
    func kinds(channel _: Int) async -> Set<Motion.Kind> { [.other] }
}
