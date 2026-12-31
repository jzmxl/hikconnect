import AVFoundation
import SwiftUI

/// Shows a stream's pictures, stretched to fill: the frame around it has the
/// camera's true shape, and small streams often don't.
final class VideoView: UIView, PictureView {
    override static var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    /// The camera's true shape, where nothing around the view gives it that.
    var aspect: Double?

    weak var source: PictureSource? {
        didSet {
            guard oldValue !== source else { return }
            oldValue?.detach(self)
            source?.attach(self)
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        display.videoGravity = .resize
        isUserInteractionEnabled = false
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func show(_ picture: CVPixelBuffer) {
        if let aspect {
            let size = CGSize(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture))
            CVBufferSetAttachment(picture, kCVImageBufferPixelAspectRatioKey, [
                kCVImageBufferPixelAspectRatioHorizontalSpacingKey: Int(aspect * size.height), kCVImageBufferPixelAspectRatioVerticalSpacingKey: Int(size.width),
            ] as CFDictionary, .shouldPropagate)
        }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: picture, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: picture, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            list.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        let renderer = display.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }
}

struct LiveVideo: UIViewRepresentable {
    let stream: CameraStream

    func makeUIView(context _: Context) -> VideoView { VideoView() }
    func updateUIView(_ view: VideoView, context _: Context) { view.source = stream }
}

/// A camera filling the screen, with pinch and double-tap zoom.
struct ZoomableCamera: UIViewRepresentable {
    let model: CameraModel
    let full: CameraStream?
    let playback: Playback?
    let isCurrent: Bool
    /// How far up or down to show the picture, where the controls leave it room.
    var lift = 0.0
    let onTap: () -> Void
    /// Tapped twice, if that isn't to zoom
    var onDouble: (DoubleTap) -> Void = { _ in }
    let onClose: () -> Void

    func makeUIView(context _: Context) -> ZoomView { ZoomView() }

    func updateUIView(_ view: ZoomView, context _: Context) {
        view.aspect = model.aspect
        // Never a live picture during playback, nor the other way round.
        let isLive = playback?.isActive != true
        view.still.image = model.still
        view.still.isHidden = !isLive
        view.small.source = model.stream
        view.small.isHidden = !isLive || !model.isLive
        view.full.source = full
        view.full.isHidden = !isLive || full?.state != .live
        view.recorded.source = playback
        view.recorded.isHidden = isLive || playback?.hasPicture != true || playback?.state == .nothing
        // On its way there it's in sight, but not on its way to the screen.
        view.lift(by: lift, isAnimated: isCurrent && view.window != nil)
        let taste = Tastes.shared.picture(of: model.id)
        view.flip = (taste.isMirrored != taste.isUpsideDown, taste.isUpsideDown)
        view.set(Taste.now)
        view.onTap = onTap
        view.onDouble = onDouble
        view.onClose = onClose
        if !isCurrent { view.zoomScale = 1 }
    }
}

final class ZoomView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let still = UIImageView()
    let small = VideoView()
    let full = VideoView()
    let recorded = VideoView()
    var onTap = {}
    var onDouble: (DoubleTap) -> Void = { _ in }
    var onClose = {}
    /// Across and down
    var flip = (false, false) { didSet { if flip != oldValue { turnOver() } } }
    private var twice = DoubleTap.zoom
    private var enlarges = 3.0
    private let double = UITapGestureRecognizer(), down = UISwipeGestureRecognizer()
    var aspect = 16.0 / 9 { didSet { if aspect != oldValue { setNeedsLayout() } } }
    private let content = UIView()
    /// All of them, one over the other
    private let pictures = UIView()
    private var lifted = 0.0
    private var laidOutFor = CGSize.zero
    private var laidOutAspect = 0.0

    init() {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 6
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        still.contentMode = .scaleToFill
        addSubview(content)
        content.addSubview(pictures)
        [still, small, full, recorded].forEach(pictures.addSubview)
        panGestureRecognizer.isEnabled = false // until zoomed, swipes change camera

        double.addTarget(self, action: #selector(doubleTapped))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
        single.require(toFail: double)
        down.addTarget(self, action: #selector(swipedDown))
        down.direction = .down
        down.delegate = self
        [double, single, down].forEach(addGestureRecognizer)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutFor || aspect != laidOutAspect, bounds.width > 0 else { return }
        (laidOutFor, laidOutAspect) = (bounds.size, aspect)
        zoomScale = 1
        content.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
        let picture = AVMakeRect(aspectRatio: CGSize(width: aspect, height: 1), insideRect: content.bounds)
        for view in [still, small, full, recorded] {
            view.transform = .identity // or its frame means nothing
            view.frame = picture
        }
        turnOver()
    }

    private func turnOver() {
        for view in [still, small, full, recorded] { view.transform = CGAffineTransform(scaleX: flip.0 ? -1 : 1, y: flip.1 ? -1 : 1) }
    }

    func set(_ taste: Taste) {
        (twice, enlarges) = (taste.doubleTap, taste.enlarges)
        // With nothing to wait for, one tap is quicker.
        double.isEnabled = twice != .nothing
        down.isEnabled = taste.closesOnSwipe
    }

    func viewForZooming(in _: UIScrollView) -> UIView? { content }
    func scrollViewDidZoom(_: UIScrollView) { panGestureRecognizer.isEnabled = zoomScale > 1.01 }

    /// Only the swipe down shares. This view is also its own pan's delegate, and
    /// sharing that would change camera while moving around a zoomed picture.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool {
        gesture is UISwipeGestureRecognizer
    }

    func lift(by new: Double, isAnimated: Bool) {
        guard new != lifted else { return }
        lifted = new
        let move = { self.pictures.transform = CGAffineTransform(translationX: 0, y: new) }
        guard isAnimated, !UIAccessibility.isReduceMotionEnabled else { return move() }
        UIView.animate(springDuration: 0.42, bounce: 0.25, options: [.allowUserInteraction, .beginFromCurrentState], animations: move)
    }

    @objc private func tapped() { onTap() }
    @objc private func swipedDown() {
        guard zoomScale <= 1.01 else { return }
        letGoOfPages()
        onClose()
    }

    /// A thumb never goes quite straight down, so whatever changes camera has begun to
    /// move as well. It would go on to the next one while this one closes.
    private func letGoOfPages() {
        var view = superview
        while let next = view {
            if let pages = next as? UIScrollView {
                pages.panGestureRecognizer.isEnabled = false
                pages.panGestureRecognizer.isEnabled = true
            }
            view = next.superview
        }
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        if zoomScale > 1.01 { return setZoomScale(1, animated: true) }
        guard twice == .zoom else { return onDouble(twice) }
        let at = tap.location(in: content)
        let size = CGSize(width: bounds.width / enlarges, height: bounds.height / enlarges)
        zoom(to: CGRect(x: at.x - size.width / 2, y: at.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }
}
