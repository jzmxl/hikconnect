import AVFoundation
import Network
import Observation
import SwiftUI

/// Hears what's said to the phone, 16,000 samples a second. Everything happens
/// on its queue.
private final class Microphone: @unchecked Sendable {
    private let queue = DispatchQueue(label: "microphone", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var hum: DispatchSourceTimer?

    /// Tests have nobody to speak, so they get a note instead.
    static let isPretend = ProcessInfo.processInfo.environment["TALK_TONE"] != nil

    /// Handed over once, when the converter asks.
    private final class Piece: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    }

    func start(_ onSamples: @escaping @Sendable ([Int16]) -> Void, onFailure: @escaping @Sendable () -> Void) {
        queue.async {
            guard self.engine == nil, self.hum == nil else { return }
            if Self.isPretend { return self.pretend(onSamples) }
            do { try self.listen(onSamples) } catch {
                log.error("microphone: \(error)")
                self.end()
                onFailure()
            }
        }
    }

    func stop() { queue.async { self.end() } }

    private func end() {
        hum?.cancel()
        hum = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        SoundUse.shared.end(.talk)
    }

    private func listen(_ onSamples: @escaping @Sendable ([Int16]) -> Void) throws {
        try SoundUse.shared.begin(.talk)
        let engine = AVAudioEngine()
        self.engine = engine
        let from = engine.inputNode.outputFormat(forBus: 0)
        // Without a microphone there are no samples a second, which can't be converted.
        guard from.sampleRate > 0, from.channelCount > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(TalkTurn.rate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: from, to: to) else { throw TalkFailure.noMicrophone }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: from) { buffer, _ in
            let room = AVAudioFrameCount(Double(buffer.frameLength) * to.sampleRate / from.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: room) else { return }
            let piece = Piece(buffer)
            converter.convert(to: out, error: nil) { _, status in
                defer { piece.buffer = nil }
                status.pointee = piece.buffer == nil ? .noDataNow : .haveData
                return piece.buffer
            }
            if let samples = out.int16ChannelData?[0], out.frameLength > 0 { onSamples(Array(UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))) }
        }
        engine.prepare()
        try engine.start()
    }

    private func pretend(_ onSamples: @escaping @Sendable ([Int16]) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        var at = 0
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler {
            onSamples((at..<at + 800).map { Int16(12000 * sin(2 * Double.pi * 440 * Double($0) / 16000)) })
            at += 800
        }
        timer.resume()
        hum = timer
    }
}

/// Talking through one camera at a time, for as long as a button is held.
@MainActor @Observable final class Talker {
    enum State: Equatable { case off, connecting, talking, finishing }

    private(set) var state = State.off
    @ObservationIgnored var onSay: (String) -> Void = { _ in }
    @ObservationIgnored private let microphone = Microphone()
    @ObservationIgnored private var turn: TalkTurn?
    @ObservationIgnored private var heldAt = Date.now
    @ObservationIgnored private var isAsking = false

    var isHeld: Bool { state == .connecting || state == .talking }

    func hold(_ line: TalkLine) {
        guard state == .off, !isAsking else { return }
        if !Microphone.isPretend {
            switch AVAudioApplication.shared.recordPermission {
            case .undetermined: return ask()
            case .denied: return onSay("To talk, allow the microphone for Cameras in the iPhone’s Settings.")
            default: break
            }
        }
        let turn = TalkTurn()
        self.turn = turn
        (state, heldAt) = (.connecting, .now)
        // What's said while it connects isn't lost.
        microphone.start({ turn.hear($0) }, onFailure: { [weak self] in
            turn.finish()
            Task { @MainActor [weak self] in self?.onSay(TalkFailure.noMicrophone.message) }
        })
        Task {
            do {
                try await turn.run(over: line) { Task { @MainActor [weak self] in if self?.state == .connecting { self?.state = .talking } } }
            } catch {
                log.error("talking: \(String(describing: error))")
                onSay((error as? TalkFailure ?? .lost).message)
            }
            microphone.stop()
            self.turn = nil
            state = .off
        }
    }

    private func ask() {
        isAsking = true
        Task {
            let isAllowed = await AVAudioApplication.requestRecordPermission()
            isAsking = false
            onSay(isAllowed ? "Now hold the button and talk." : "To talk, allow the microphone for Cameras in the iPhone’s Settings.")
        }
    }

    func letGo() {
        guard isHeld, let turn else { return }
        if Date.now.timeIntervalSince(heldAt) < 0.4 { onSay("Hold the button while you talk.") }
        state = .finishing
        Task { // people let go a little early
            try? await Task.sleep(for: .seconds(0.2))
            microphone.stop()
            turn.finish()
        }
    }
}

struct TalkButton: View {
    let talker: Talker
    var size = 52.0
    let onHold: (Bool) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: size * 0.4, weight: .semibold))
            .foregroundStyle(talker.isHeld ? .black : .white)
            .frame(width: size, height: size)
            .background(talker.isHeld ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.white.opacity(0.11)), in: .circle)
            .scaleEffect(talker.isHeld ? 1.25 : 1)
            .animation(.springy, value: talker.isHeld)
            .contentShape(.rect)
            .onLongPressGesture(minimumDuration: 600, maximumDistance: 400, perform: {}, onPressingChanged: onHold)
            .sensoryFeedback(.impact, trigger: talker.isHeld)
            .accessibilityElement()
            .accessibilityLabel("Hold to talk")
            .accessibilityAddTraits(.isButton)
            // Holding is awkward with VoiceOver, so there it starts and stops.
            .accessibilityAction { onHold(!talker.isHeld) }
    }
}

/// Whether what's being said can be heard yet.
struct TalkStatus: View {
    let talker: Talker
    @Environment(\.theme) private var theme

    var body: some View {
        if talker.state != .off {
            let isOpen = talker.state != .connecting
            HStack(spacing: 8) {
                Image(systemName: isOpen ? "waveform" : "ellipsis").symbolEffect(.variableColor.iterative, isActive: true)
                Text(isOpen ? "Talking" : "Connecting")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isOpen ? .black : .white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(isOpen ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.black.opacity(0.72)), in: .capsule)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("talking")
            .allowsHitTesting(false)
        }
    }
}

/// Talks through a camera of a Hikvision recorder, or one by itself. The sound
/// goes over a connection of its own, as it is.
final class HikvisionTalk: TalkLine, @unchecked Sendable {
    private let login: NVRLogin, web: NVRWeb, channel: Int, isAlone: Bool
    private let queue = DispatchQueue(label: "talking", qos: .userInteractive)
    private let lock = NSLock()
    private var found: TalkChannel?
    private var connection: NWConnection?
    private var isLost = false

    /// `isAlone` if it's the only camera at that address.
    init(login: NVRLogin, web: NVRWeb, channel: Int, isAlone: Bool) {
        (self.login, self.web, self.channel, self.isAlone) = (login, web, channel, isAlone)
    }

    func check() async -> Bool { await find()?.format != nil }

    private func find() async -> TalkChannel? {
        if let known = lock.withLock({ found }) { return known }
        let new = await web.talkChannel(for: channel, isAlone: isAlone)
        lock.withLock { found = new }
        return new
    }

    private func ask(_ what: String, _ speaker: TalkChannel) async -> (Data, Int)? {
        await web.put(login.address.talkPath("/\(speaker.id)/\(what)"))
    }

    func open() async throws -> TalkFormat {
        guard let speaker = await find(), let format = speaker.format else { throw TalkFailure.refused }
        guard var reply = await ask("open", speaker) else { throw TalkFailure.lost }
        if reply.1 != 200 { // perhaps it was left open
            _ = await ask("close", speaker)
            guard let again = await ask("open", speaker) else { throw TalkFailure.lost }
            reply = again
        }
        guard reply.1 == 200 else { throw reply.1 == 503 ? TalkFailure.busy : .refused }
        let session = Tags(String(decoding: reply.0, as: UTF8.self))["sessionId"]?.value ?? ""
        let path = login.address.talkPath("/\(speaker.id)/audioData") + (session.isEmpty ? "" : "?sessionId=\(session)")
        var upload = TalkUpload(address: login.address, path: path, user: login.user, password: login.password)
        // It may hang up to be asked again with a login.
        let new = try await connect(&upload)
        lock.withLock {
            connection = new
            isLost = false
        }
        return format
    }

    private func connect(_ upload: inout TalkUpload) async throws -> NWConnection {
        for _ in 0..<2 {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 5
            let connection = NWConnection(host: NWEndpoint.Host(login.address.host), port: NWEndpoint.Port(rawValue: UInt16(login.address.httpPort))!,
                                          using: NWParameters(tls: nil, tcp: tcp))
            connection.start(queue: queue)
            do {
                try await send(upload.start(), over: connection)
                while let data = try await receive(from: connection) {
                    switch try upload.receive(data) {
                    case .send(let more)?: try await send(more, over: connection)
                    case .ready?: return connection
                    case nil: break
                    }
                }
                // Some say nothing until the end.
                if !upload.canStart { return connection }
            } catch {
                connection.cancel()
                guard upload.canStart else { throw error as? TalkFailure ?? .lost }
                continue
            }
            connection.cancel()
        }
        throw TalkFailure.lost
    }

    private func send(_ data: Data, over connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Nil if nothing comes for a while.
    private func receive(from connection: NWConnection) async throws -> Data? {
        final class Once: @unchecked Sendable { var isDone = false } // the queue's
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                guard !once.isDone else { return }
                once.isDone = true
                if let data, !data.isEmpty { continuation.resume(returning: data) } else { continuation.resume(throwing: error ?? TalkFailure.lost) }
            }
            queue.asyncAfter(deadline: .now() + 2) {
                guard !once.isDone else { return }
                once.isDone = true
                continuation.resume(returning: nil)
            }
        }
    }

    func send(_ block: [UInt8]) throws {
        let open: NWConnection? = lock.withLock { isLost ? nil : connection }
        guard let open else { throw TalkFailure.lost }
        open.send(content: Data(block), completion: .contentProcessed { [weak self] error in
            guard error != nil, let self else { return }
            self.lock.withLock { self.isLost = true }
        })
    }

    func close() async {
        let old: NWConnection? = lock.withLock {
            defer { connection = nil }
            return connection
        }
        old?.cancel()
        if old != nil, let speaker = await find() { _ = await ask("close", speaker) }
    }
}
