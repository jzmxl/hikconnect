import XCTest
@testable import Core

/// The imitation recorders all send a 440 Hz note, 12,000 high.
func checkNote(_ sounds: [Sound], file: StaticString = #filePath, line: UInt = #line) {
    let samples = sounds.flatMap { sound in sound.data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) } }
    guard let rate = sounds.first?.rate, samples.count > 1000 else { return XCTFail("no sound", file: file, line: line) }
    let rises = zip(samples, samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
    XCTAssertEqual(Double(rises) * Double(rate) / Double(samples.count), 440, accuracy: 8, file: file, line: line)
    XCTAssertEqual(Double(samples.max()!), 12000, accuracy: 800, file: file, line: line)
    XCTAssertEqual(Double(samples.min()!), -12000, accuracy: 800, file: file, line: line)
}

/// Whether these are exactly the packets that were sent. Turning AAC into sound
/// takes a phone.
func checkAAC(_ sounds: [Sound], file: StaticString = #filePath, line: UInt = #line) throws {
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let tone = try Data(contentsOf: folder.appendingPathComponent("fakenvr/media/tone.aac"))
    let sent = ReolinkSound.aac(Array(tone)[...])
    XCTAssertGreaterThan(sent.count, 60, file: file, line: line)
    XCTAssertEqual(sent.first?.rate, 16000, file: file, line: line)
    XCTAssertEqual(sounds, Array(sent.prefix(sounds.count)), file: file, line: line)
}

final class SoundTests: XCTestCase {
    func testTelephoneReferenceValues() { // ITU-T G.711
        XCTAssertEqual([0x00, 0x80, 0xff, 0x7f, 0xd5, 0x55, 0x2a, 0xaa].map(G711.aLaw), [-5504, 5504, 848, -848, 8, -8, -32256, 32256])
        XCTAssertEqual([0x00, 0x80, 0xff, 0x7f, 0xf0, 0x8f].map(G711.muLaw), [-32124, 32124, 0, 0, 120, 16764])
    }

    func testDescriptions() {
        func sound(_ text: String) -> SDPSound? { SDPSound("v=0\r\nm=video 0 RTP/AVP 96\r\na=control:trackID=1\r\n" + text, base: "rtsp://a/b/") }
        XCTAssertNil(sound(""))
        XCTAssertEqual(sound("m=audio 0 RTP/AVP 0\r\na=control:trackID=2\r\n")?.codec, .muLaw)
        XCTAssertEqual(sound("m=audio 0 RTP/AVP 0\r\na=control:trackID=2\r\n")?.control, "rtsp://a/b/trackID=2")
        XCTAssertNil(sound("m=audio 0 RTP/AVP 98\r\na=control:trackID=2\r\na=rtpmap:98 G7221/16000\r\n"))
        XCTAssertNil(sound("m=audio 0 RTP/AVP 8\r\n")) // no way to ask for it
        let aac = sound("m=audio 0 RTP/AVP 104\r\na=control:trackID=2\r\na=rtpmap:104 mpeg4-generic/16000/1\r\na=fmtp:104 mode=AAC-hbr; config=1190\r\n")
        XCTAssertEqual(aac?.rate, 48000) // the config knows best
        XCTAssertEqual(aac?.channels, 2)
    }

    func testSurvivesNonsense() {
        var random = SystemRandomNumberGenerator()
        for size in 0..<400 {
            let b = (0..<size).map { _ in UInt8.random(in: 0...255, using: &random) }
            _ = ReolinkSound.aac(b[...])
            _ = ReolinkSound.aac(([0xff, 0xf1] + b)[...])
            _ = ReolinkSound.adpcm(([0, 1] + b)[...])
            for codec in ["PCMA/8000", "mpeg4-generic/16000"] {
                let track = SDPSound("m=audio 0 RTP/AVP 9\r\na=control:x\r\na=rtpmap:9 \(codec)\r\n", base: "rtsp://a")
                _ = track?.sounds(in: [0x80, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + b)
            }
        }
    }
}
