import AVFoundation
import Observation
import Photos
import UIKit

/// Listens to one camera's video and can write it to a file, exactly as the
/// camera sent it. Video can only begin at a whole picture, so it holds on to
/// everything since the last one: a recording starts there, not after a wait.
final class Tape: @unchecked Sendable {
    private let queue = DispatchQueue(label: "recording", qos: .userInitiated)
    private var recent: [Frame] = []
    private var recentSize = 0
    private var isRecording = false
    private var file: VideoFile?
    private var onBreak: () -> Void = {}

    func add(_ frame: Frame) {
        queue.async {
            if frame.isKeyframe { (self.recent, self.recentSize) = ([], 0) }
            if frame.isKeyframe || !self.recent.isEmpty {
                self.recent.append(frame)
                self.recentSize += frame.data.count
                if self.recentSize > 24_000_000 { self.recent = [] }
            }
            if self.isRecording { self.write(frame) }
        }
    }

    /// `onBreak` is called, on any thread, if the video can't go on in one file.
    func begin(onBreak: @escaping () -> Void) {
        queue.async {
            self.isRecording = true
            self.onBreak = onBreak
            for frame in self.recent { self.write(frame) }
        }
    }

    /// The finished file, or nil if there's nothing to keep.
    func end() async -> URL? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.isRecording = false
                guard let file = self.file else { return continuation.resume(returning: nil) }
                self.file = nil
                file.finish { continuation.resume(returning: $0) }
            }
        }
    }

    private func write(_ frame: Frame) {
        if file == nil, frame.isKeyframe { file = VideoFile(frame.format) }
        guard let file else { return }
        if file.format != frame.format || !file.write(frame) {
            isRecording = false
            onBreak()
        }
    }
}

/// An MP4 being written. Used on one queue only.
final class VideoFile {
    let format: VideoFormat
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let description: CMVideoFormatDescription
    private var pacer = Pacer()
    private var end = -1.0

    init?(_ format: VideoFormat) {
        guard let description = Decoder.describe(format),
              let writer = try? AVAssetWriter(outputURL: Kept.newFile("mp4"), fileType: .mp4) else { return nil }
        (self.format, self.description, self.writer) = (format, description, writer)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: description)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
    }

    func write(_ frame: Frame) -> Bool {
        _ = pacer.due(frame.time, now: 0)
        end = max(end + 0.001, pacer.elapsed)
        guard let sample = sampleBuffer(frame.data, description, at: time(end), isKeyframe: frame.isKeyframe) else { return true }
        var waits = 0
        while !input.isReadyForMoreMediaData, writer.status == .writing, waits < 200 {
            usleep(10_000)
            waits += 1
        }
        return input.isReadyForMoreMediaData && input.append(sample)
    }

    func finish(_ done: @escaping (URL?) -> Void) {
        let writer = writer
        guard writer.status == .writing else {
            log.error("recording failed: \(String(describing: writer.error))")
            return done(nil)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: time(end + 0.04))
        writer.finishWriting {
            if writer.status != .completed { log.error("recording failed: \(String(describing: writer.error))") }
            done(writer.status == .completed ? writer.outputURL : nil)
        }
    }

    func cancel() {
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: writer.outputURL)
    }

    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 90000) }
}

/// Where videos and photos go: the Photos app or, if that's not allowed, this
/// app's folder in Files.
enum Kept {
    enum Place { case photos, files, nowhere }

    private static let temporary = URL.temporaryDirectory.appending(path: "recordings")

    static func newFile(_ type: String) -> URL {
        try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        return temporary.appending(path: "\(UUID().uuidString).\(type)")
    }

    static func askForPhotos() async -> Bool {
        let answer = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return answer == .authorized || answer == .limited
    }

    /// What to call a file, from its camera and when it was taken.
    static func name(_ camera: String, _ takenAt: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(camera.replacing("/", with: "-").replacing(":", with: "-")) \(format.string(from: takenAt))"
    }

    static func keep(_ file: URL, as type: PHAssetResourceType, takenAt: Date, named name: String) async -> Place {
        if await askForPhotos() {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.creationDate = takenAt
                    request.addResource(with: type, fileURL: file, options: nil)
                }
                try? FileManager.default.removeItem(at: file)
                return .photos
            } catch {
                log.error("Photos refused: \(error)")
            }
        }
        let place = URL.documentsDirectory.appending(path: "\(Self.name(name, takenAt)).\(file.pathExtension)")
        do {
            try? FileManager.default.removeItem(at: place)
            try FileManager.default.moveItem(at: file, to: place)
            return .files
        } catch {
            log.error("Files refused: \(error)")
            return .nowhere
        }
    }
}

/// Records video and takes photos, and says what became of them.
@MainActor @Observable final class Recorder {
    private struct Recording {
        let tape: Tape
        let camera: String
        let takenAt: Date
    }

    private(set) var startedAt: Date?
    private(set) var message: String?
    private(set) var symbol = good
    private static let good = "checkmark.circle.fill", bad = "exclamationmark.triangle.fill"
    @ObservationIgnored private var recording: Recording?
    @ObservationIgnored private var messages = 0

    var isRecording: Bool { startedAt != nil }

    func start(_ tape: Tape, camera: String, takenAt: Date) {
        guard recording == nil else { return }
        recording = Recording(tape: tape, camera: camera, takenAt: takenAt)
        startedAt = .now
        message = nil
        tape.begin { [weak self] in Task { @MainActor in self?.stop() } }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        // Asked now, since a recording may end with the phone being locked.
        Task { _ = await Kept.askForPhotos() }
    }

    /// Does nothing if there's no recording.
    func stop() {
        guard let recording else { return }
        self.recording = nil
        startedAt = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        finishing {
            guard let file = await recording.tape.end() else { return self.say("The video couldn’t be saved", symbol: Self.bad) }
            let place = await Kept.keep(file, as: .video, takenAt: recording.takenAt, named: recording.camera)
            self.say("Video", place)
        }
    }

    func takePhoto(_ picture: CVPixelBuffer, camera: String, takenAt: Date) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        finishing {
            let file = Kept.newFile("jpg")
            let isWritten = await Task.detached {
                guard let data = Stills.image(from: picture)?.jpegData(compressionQuality: 0.95) else { return false }
                return (try? data.write(to: file)) != nil
            }.value
            guard isWritten else { return self.say("The photo couldn’t be saved", symbol: Self.bad) }
            self.say("Photo", await Kept.keep(file, as: .photo, takenAt: takenAt, named: camera))
        }
    }

    /// Carries on for a while even if the app is left.
    private func finishing(_ work: @escaping @MainActor () async -> Void) {
        let task = UIApplication.shared.beginBackgroundTask()
        Task {
            await work()
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    private func say(_ what: String, _ place: Kept.Place) {
        switch place {
        case .photos: say("\(what) saved to Photos")
        case .files: say("\(what) saved in the Files app, under Cameras. To use Photos, allow it in the iPhone’s Settings.")
        case .nowhere: say("The \(what.lowercased()) couldn’t be saved", symbol: Self.bad)
        }
    }

    func say(_ text: String, symbol: String = good) {
        self.symbol = symbol
        message = text
        messages += 1
        let number = messages
        Task {
            try? await Task.sleep(for: .seconds(text.count > 40 ? 7 : 3))
            if messages == number { message = nil }
        }
    }
}
