import AVFoundation
import Observation
import SwiftUI

/// A whole day in a few seconds, from single pictures spread over what was recorded.
@MainActor @Observable final class Lapse {
    struct Shot {
        let at: Date
        let image: UIImage
    }

    private(set) var shots: [Shot] = []
    private(set) var asked = 0
    let times: [Date]
    @ObservationIgnored private let source: FootageSource
    @ObservationIgnored private let channel: Int
    @ObservationIgnored private var work: Task<Void, Never>?
    var isDone: Bool { asked >= times.count }

    init(source: FootageSource, channel: Int, times: [Date]) { (self.source, self.channel, self.times) = (source, channel, times) }

    func start() {
        guard work == nil else { return }
        // From coarse to fine, so the whole day is there early on
        var order = Array(stride(from: 0, to: times.count, by: 4))
        order += Array(stride(from: 2, to: times.count, by: 4))
        order += Array(stride(from: 1, to: times.count, by: 2))
        work = Task { [weak self] in
            for i in order {
                guard let self, !Task.isCancelled else { return }
                let time = self.times[i]
                if case .picture(let picture) = await peek(self.source, channel: self.channel, at: time), !Task.isCancelled {
                    nonisolated(unsafe) let picture = picture
                    if let image = await Task.detached(priority: .userInitiated, operation: { Stills.small(from: picture, width: 960) }).value {
                        self.shots.insert(Shot(at: time, image: image), at: self.shots.firstIndex { $0.at > time } ?? self.shots.count)
                    }
                }
                self.asked += 1
            }
        }
    }

    func stop() {
        work?.cancel()
        work = nil
    }

    /// As a video, with so many pictures a second.
    func film(rate: Double) async -> URL? {
        let images = shots.compactMap(\.image.cgImage)
        return await Task.detached(priority: .userInitiated) { filmed(images, rate: rate) }.value
    }
}

private func filmed(_ images: [CGImage], rate: Double) -> URL? {
    guard let first = images.first, let writer = try? AVAssetWriter(outputURL: Kept.newFile("mp4"), fileType: .mp4) else { return nil }
    let width = first.width / 2 * 2, height = first.height / 2 * 2
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    guard writer.canAdd(input) else { return nil }
    writer.add(input)
    guard writer.startWriting() else { return nil }
    writer.startSession(atSourceTime: .zero)
    for (i, image) in images.enumerated() {
        var waits = 0
        while !input.isReadyForMoreMediaData, waits < 500 {
            usleep(10_000)
            waits += 1
        }
        guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { break }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { break }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(i) / rate, preferredTimescale: 600))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(seconds: Double(images.count) / rate, preferredTimescale: 600))
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    return writer.status == .completed ? writer.outputURL : nil
}

struct LapseView: View {
    @State var lapse: Lapse
    let camera: String
    let cameraID: Int
    let day: String
    /// To play from there
    let onPick: (Date) -> Void
    @State private var place = 0.0
    @State private var isPlaying = true
    @State private var rate = 8.0
    @State private var note: String?
    @State private var isSaving = false
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    private var index: Int { min(max(0, lapse.shots.count - 1), Int(place)) }

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Time-lapse").display(34)
                    Text("\(camera), \(day)").font(.subheadline).foregroundStyle(Color.quiet)
                }
                Spacer()
                RoundButton(symbol: "xmark", label: "Done", size: 44, part: .floating) { dismiss() }
            }
            Spacer(minLength: 0)
            theme.surface
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if lapse.shots.isEmpty {
                        if lapse.isDone { Text("Nothing could be read from that day").foregroundStyle(Color.quiet) } else { ProgressView().tint(.white) }
                    } else {
                        Image(uiImage: lapse.shots[index].image).resizable().tuned(cameraID)
                    }
                }
                .clipShape(.rect(cornerRadius: 24, style: .continuous))
            if !lapse.shots.isEmpty {
                ClockFace(text: TimeText.short(lapse.shots[index].at)).accessibilityIdentifier("lapse-time")
                Slider(value: Binding { Double(index) } set: { (place, isPlaying) = ($0, false) }, in: 0...Double(max(1, lapse.shots.count - 1)))
                    .accessibilityLabel("Time of day")
                HStack(spacing: 14) {
                    Menu {
                        Picker("Speed", selection: $rate) { ForEach([4.0, 8, 16, 30], id: \.self) { Text("\(Int($0)) a second").tag($0) } }
                    } label: { Text("\(Int(rate)) a second").font(.subheadline.weight(.semibold)).pill() }
                    Spacer(minLength: 0)
                    RoundButton(symbol: isPlaying ? "pause.fill" : "play.fill", label: isPlaying ? "Pause" : "Play", size: 64, part: .main) { isPlaying.toggle() }
                    Spacer(minLength: 0)
                    Button { onPick(lapse.shots[index].at) } label: { Text("Play from here").font(.subheadline.weight(.semibold)).pill() }.buttonStyle(Press(depth: 0.92))
                }
                Button { save() } label: {
                    Label(isSaving ? "Saving" : "Save the video", systemImage: "square.and.arrow.down").font(.subheadline.weight(.semibold)).pill(height: 44)
                }
                .buttonStyle(Press(depth: 0.94))
                .disabled(isSaving || lapse.shots.count < 2)
            }
            Text(note ?? (lapse.isDone ? "\(lapse.shots.count) pictures" : "\(lapse.asked) of \(lapse.times.count) pictures. It fills in as they come."))
                .font(.footnote).monospacedDigit().foregroundStyle(Color.quiet).multilineTextAlignment(.center)
            Spacer(minLength: 0)
        }
        .padding(20)
        .background { Backdrop() }
        .foregroundStyle(.white)
        .tint(theme.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .onAppear { lapse.start() }
        .onDisappear { lapse.stop() }
        .task(id: isPlaying ? rate : 0) {
            guard isPlaying else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1 / rate))
                guard lapse.shots.count > 1 else { continue }
                place = Double((index + 1) % lapse.shots.count)
            }
        }
    }

    private func save() {
        isSaving = true
        Task {
            defer { isSaving = false }
            guard let file = await lapse.film(rate: rate) else { return note = "The video couldn’t be made" }
            switch await Kept.keep(file, as: .video, takenAt: .now, named: "\(camera) time-lapse") {
            case .photos: note = "Video saved to Photos"
            case .files: note = "Video saved in the Files app, under Cameras"
            case .nowhere: note = "The video couldn’t be saved"
            }
        }
    }
}
