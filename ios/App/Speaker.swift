import AVFoundation
import Observation

/// Plays what one camera hears, a moment behind its pictures.
@MainActor @Observable final class Speaker {
    /// Whether anything can be heard yet.
    private(set) var isPlaying = false
    @ObservationIgnored let player = Player()

    init() { player.onPlaying = { [weak self] playing in Task { @MainActor in self?.isPlaying = playing } } }

    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            if !isOn { isPlaying = false }
            player.turn(on: isOn)
        }
    }
}

/// Everything happens on its queue, so it can be given sound from any other.
final class Player: @unchecked Sendable {
    fileprivate var onPlaying: (Bool) -> Void = { _ in }
    private let queue = DispatchQueue(label: "speaker", qos: .userInteractive)
    private var output: Output?

    func turn(on: Bool) {
        queue.async {
            guard on != (self.output != nil) else { return }
            self.output?.stop()
            self.output = on ? Output(onPlaying: self.onPlaying) : nil
            if !on {
                self.onPlaying(false)
                SoundUse.shared.end(.speaker)
            }
        }
    }

    func play(_ sound: Sound) { queue.async { self.output?.play(sound) } }

    /// Forgets what's waiting to be heard, for when another camera is next.
    func clear() { queue.async { self.output?.clear() } }
}

/// The phone's sound, which a floating picture needs too, though it's silent,
/// and talking needs both ways.
final class SoundUse: @unchecked Sendable {
    enum User { case speaker, floating, talk }

    static let shared = SoundUse()
    private let lock = NSLock()
    private var users: Set<User> = []

    func begin(_ user: User) throws {
        try lock.withLock {
            users.insert(user)
            try choose()
            try AVAudioSession.sharedInstance().setActive(true)
        }
    }

    func end(_ user: User) {
        lock.withLock {
            guard users.remove(user) != nil else { return }
            // Whatever else was playing can go on.
            if users.isEmpty { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) } else { try? choose() }
        }
    }

    /// Heard even when the phone is on silent, since it was asked for.
    private func choose() throws {
        if users.contains(.talk) {
            return try AVAudioSession.sharedInstance().setCategory(.playAndRecord, options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
        }
        try AVAudioSession.sharedInstance().setCategory(.playback, options: users.contains(.speaker) ? .duckOthers : .mixWithOthers)
    }
}

private final class Output {
    private let renderer = AVSampleBufferAudioRenderer()
    private let clock = AVSampleBufferRenderSynchronizer()
    private let onPlaying: (Bool) -> Void
    private var decoder: AACDecoder?
    /// When the next sound is due.
    private var next = CMTime.zero
    private var triedAt = Date.distantPast
    private var isPlaying = false
    private var startsAt = CMTime.zero
    private var count = 0, peak = 0

    /// Kept waiting this long, sound arriving unevenly still plays evenly.
    private static let delay = 0.25, most = 0.9

    init(onPlaying: @escaping (Bool) -> Void) {
        self.onPlaying = onPlaying
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        clock.addRenderer(renderer)
        begin()
    }

    func stop() {
        clock.setRate(0, time: .invalid)
        renderer.flush()
    }

    func clear() {
        renderer.flush()
        next = .zero
        decoder = nil
        (count, peak) = (0, 0)
        startsAt = clock.currentTime()
        guard isPlaying else { return }
        isPlaying = false
        onPlaying(false)
    }

    /// Also after a phone call, which stops everything.
    private func begin() {
        guard Date.now.timeIntervalSince(triedAt) > 1 else { return }
        triedAt = .now
        do { try SoundUse.shared.begin(.speaker) } catch { return log.error("sound: \(error)") }
        clock.setRate(1, time: clock.currentTime())
    }

    func play(_ sound: Sound) {
        if clock.rate == 0 { begin() }
        guard let buffer = samples(sound) else { return }
        if renderer.status == .failed {
            log.error("sound: \(String(describing: self.renderer.error))")
            renderer.flush()
        }
        let now = clock.currentTime()
        if (next - now).seconds < 0.02 { next = now + CMTime(seconds: Self.delay, preferredTimescale: 48000) }
        // The camera's clock may be a little fast. Dropping a moment catches up.
        guard (next - now).seconds < Self.most, let sample = sample(buffer, at: next) else { return }
        renderer.enqueue(sample)
        next = next + CMTime(value: CMTimeValue(buffer.frameLength), timescale: CMTimeScale(buffer.format.sampleRate))
        note(buffer, now)
    }

    private func note(_ buffer: AVAudioPCMBuffer, _ now: CMTime) {
        if count < 40, let samples = buffer.int16ChannelData?[0] {
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(Int(samples[i]))) }
            count += 1
            if count == 40 { log.notice("sound: \(Int(buffer.format.sampleRate)) a second, \(self.peak) loud, status \(self.renderer.status.rawValue), at \(now.seconds)") }
        }
        guard !isPlaying, (now - startsAt).seconds > Self.delay * 2, renderer.status == .rendering else { return }
        isPlaying = true
        onPlaying(true)
    }

    private func samples(_ sound: Sound) -> AVAudioPCMBuffer? {
        switch sound.kind {
        case .aac:
            if decoder?.rate != sound.rate || decoder?.channels != sound.channels { decoder = AACDecoder(rate: sound.rate, channels: sound.channels) }
            return decoder?.decode(sound.data)
        case .samples:
            let size = sound.data.count / 2
            guard size > 0, let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sound.rate), channels: 1, interleaved: true),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(size)), let to = buffer.int16ChannelData?[0] else { return nil }
            _ = sound.data.copyBytes(to: UnsafeMutableBufferPointer(start: to, count: size))
            buffer.frameLength = AVAudioFrameCount(size)
            return buffer
        }
    }

    private func sample(_ buffer: AVAudioPCMBuffer, at time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(buffer.format.sampleRate)),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: buffer.format.formatDescription, sampleCount: CMItemCount(buffer.frameLength),
                             sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                             sampleBufferOut: &sample)
        guard let sample, CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr else { return nil }
        return sample
    }
}

private final class AACDecoder {
    let rate: Int, channels: Int
    private let converter: AVAudioConverter

    /// Handed over once, when the converter asks.
    private final class Packet: @unchecked Sendable {
        var buffer: AVAudioCompressedBuffer?
        init(_ buffer: AVAudioCompressedBuffer) { self.buffer = buffer }
    }

    init?(rate: Int, channels: Int) {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
            mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        guard let from = AVAudioFormat(streamDescription: &description),
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: AVAudioChannelCount(channels), interleaved: true),
              let converter = AVAudioConverter(from: from, to: to) else { return nil }
        (self.rate, self.channels, self.converter) = (rate, channels, converter)
    }

    func decode(_ data: Data) -> AVAudioPCMBuffer? {
        guard !data.isEmpty, let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 2048) else { return nil }
        let new = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: 1, maximumPacketSize: data.count)
        data.copyBytes(to: new.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        new.byteLength = UInt32(data.count)
        new.packetCount = 1
        new.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
        let packet = Packet(new)
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            defer { packet.buffer = nil }
            status.pointee = packet.buffer == nil ? .noDataNow : .haveData
            return packet.buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}
