import CoreMedia
import VideoToolbox

/// Turns compressed frames into pictures using the phone's video hardware.
final class Decoder {
    private var session: VTDecompressionSession?
    private var description: CMVideoFormatDescription?
    private var format: VideoFormat?
    private var needsKeyframe = true
    /// Slower, for when the video hardware can't be used.
    private let isSoftware: Bool

    init(isSoftware: Bool = false) { self.isSoftware = isSoftware }

    deinit { reset() }

    func decode(_ frame: Frame) -> CVPixelBuffer? {
        if frame.format != format || session == nil {
            guard frame.isKeyframe, open(frame.format) else { return nil }
        }
        if needsKeyframe && !frame.isKeyframe { return nil }
        needsKeyframe = false
        guard let session, let description, let sample = sampleBuffer(frame.data, description) else { return nil }
        var picture: CVPixelBuffer?
        // Without the asynchronous flag this returns after the handler has run.
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, image, _, _ in
            if status == noErr { picture = image }
        }
        if status != noErr || picture == nil {
            needsKeyframe = true
            if status == kVTInvalidSessionErr { reset() }
        }
        return picture
    }

    private func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        needsKeyframe = true
    }

    private func open(_ new: VideoFormat) -> Bool {
        reset()
        guard let description = Self.describe(new) else { return false }
        let output = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ] as CFDictionary
        let choice = isSoftware ? [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false] as CFDictionary : nil
        var session: VTDecompressionSession?
        VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: choice,
                                     imageBufferAttributes: output, outputCallback: nil,
                                     decompressionSessionOut: &session)
        guard let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        (self.session, self.description, format) = (session, description, new)
        return true
    }

    static func describe(_ format: VideoFormat) -> CMVideoFormatDescription? {
        guard format.isComplete else { return nil }
        let sets = format.parameterSets
        let copies = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            copy.initialize(from: set, count: set.count)
            return copy
        }
        defer { copies.forEach { $0.deallocate() } }
        let pointers = copies.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var description: CMVideoFormatDescription?
        switch format.codec {
        case .h264:
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        case .h265:
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        }
        return description
    }

    static func aspect(_ format: VideoFormat) -> Double? {
        guard let description = describe(format) else { return nil }
        let size = CMVideoFormatDescriptionGetPresentationDimensions(description, usePixelAspectRatio: true, useCleanAperture: true)
        return size.height > 0 ? size.width / size.height : nil
    }
}

/// Wraps a compressed frame for the system's video code.
func sampleBuffer(_ data: Data, _ description: CMVideoFormatDescription, at time: CMTime? = nil, isKeyframe: Bool = true) -> CMSampleBuffer? {
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
        offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
    ) == noErr, let block else { return nil }
    let copied = data.withUnsafeBytes {
        CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
    }
    guard copied == noErr else { return nil }
    var sample: CMSampleBuffer?
    var size = data.count
    let timing = time.map { [CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: $0, decodeTimeStamp: .invalid)] }
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1,
                              sampleTimingEntryCount: timing?.count ?? 0, sampleTimingArray: timing,
                              sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
    if !isKeyframe, let sample,
       let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
        attachments.first?[kCMSampleAttachmentKey_NotSync] = true
    }
    return sample
}
