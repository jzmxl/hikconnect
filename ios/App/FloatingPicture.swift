import AVKit
import CoreImage
import Observation
import UIKit

/// One camera, live in a small picture that stays on top of other apps.
@MainActor @Observable final class FloatingPicture: NSObject {
    static let isPossible = AVPictureInPictureController.isPictureInPictureSupported()

    private(set) var camera: CameraModel?
    /// It has gone, and its camera needn't go on for it.
    @ObservationIgnored var onEnd: () -> Void = {}
    @ObservationIgnored var onProblem: () -> Void = {}
    @ObservationIgnored private let view = VideoView()
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var watching: Task<Void, Never>?

    func start(_ model: CameraModel) {
        camera?.isFloating = false
        camera = model
        model.isFloating = true
        view.aspect = model.aspect
        view.source = model.stream
        guard controller == nil else { return } // already up, so it only changes camera
        do { try SoundUse.shared.begin(.floating) } catch { log.error("floating: \(error)") }
        // It has to be on a screen to begin with, but not where it can be seen.
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        view.frame = CGRect(x: 0, y: 0, width: 160, height: 160 / model.aspect)
        window?.insertSubview(view, at: 0)
        let new = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: view.display, playbackDelegate: self))
        new.delegate = self
        new.requiresLinearPlayback = true // nothing to skip through
        controller = new
        watching = Task { await watch(new) }
    }

    func stop() {
        guard let controller else { return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
        end()
    }

    private func watch(_ controller: AVPictureInPictureController) async {
        // It takes a picture or two before it can start.
        for _ in 0..<50 where !controller.isPictureInPicturePossible { try? await Task.sleep(for: .seconds(0.1)) }
        guard !Task.isCancelled else { return }
        guard controller.isPictureInPicturePossible else { return fail("not possible") }
        controller.startPictureInPicture()
        // A picture that isn't live has no colour, so it can't be mistaken.
        var isGrey = false
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(0.5))
            guard let camera else { return }
            if camera.isLive { isGrey = false } else if !isGrey, let old = camera.stream.picture, let grey = Self.grey(old) {
                view.show(grey)
                isGrey = true
            }
        }
    }

    private func fail(_ why: String) {
        log.error("floating: \(why)")
        end()
        onProblem()
    }

    private func end() {
        guard controller != nil else { return }
        watching?.cancel()
        controller = nil
        view.source = nil
        view.removeFromSuperview()
        camera?.isFloating = false
        camera = nil
        SoundUse.shared.end(.floating)
        onEnd()
    }

    // Other apps have the graphics hardware meanwhile.
    private static let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

    private static func grey(_ picture: CVPixelBuffer) -> CVPixelBuffer? {
        let old = CIImage(cvPixelBuffer: picture)
        let small = old.transformed(by: CGAffineTransform(scaleX: min(1, 640 / old.extent.width), y: min(1, 640 / old.extent.width)))
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputBrightnessKey: -0.25])
        var new: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(small.extent.width), Int(small.extent.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &new)
        guard let new else { return nil }
        context.render(small, to: new)
        return new
    }
}

extension FloatingPicture: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_: AVPictureInPictureController) { log.notice("floating: started") }

    func pictureInPictureController(_: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) { fail("\(error)") }

    func pictureInPictureController(_: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        if let camera { Wanted.shared.show(camera.id) }
        completionHandler(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ stopped: AVPictureInPictureController) { if stopped === controller { end() } }
}

/// It's live, so there's no pausing or skipping.
extension FloatingPicture: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_: AVPictureInPictureController, setPlaying _: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_: AVPictureInPictureController) -> Bool { false }

    func pictureInPictureController(_: AVPictureInPictureController, didTransitionToRenderSize _: CMVideoDimensions) {}

    func pictureInPictureController(_: AVPictureInPictureController, skipByInterval _: CMTime, completion: @escaping () -> Void) { completion() }
}
