import XCTest
@testable import Core

/// Dragging cameras about, and the colours they're framed in.
final class WallTests: XCTestCase {
    private let left = CGRect(x: 0, y: 0, width: 200, height: 112), right = CGRect(x: 210, y: 0, width: 200, height: 112)
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    /// Taken from a recording of it going wrong: the finger was back where it
    /// came from before the others had finished making room.
    func testGoingStraightBackPutsThemBack() {
        var carry = Carry(2)
        var frames = [1: left, 2: right]
        XCTAssertNil(carry.step(to: CGPoint(x: 230, y: 50), over: frames, now: start))
        XCTAssertEqual(carry.step(to: CGPoint(x: 190, y: 50), over: frames, now: start + 0.1), 1)
        carry.moved(at: CGPoint(x: 190, y: 50), now: start + 0.1)
        frames = [1: right, 2: left]
        XCTAssertNil(carry.step(to: CGPoint(x: 260, y: 50), over: frames, now: start + 0.2), "they're still passing by")
        XCTAssertEqual(carry.step(to: CGPoint(x: 300, y: 50), over: frames, now: start + 0.5), 1)
    }

    /// The large one's place is as tall as whichever camera is in it, so the
    /// finger can end up over the one that has just made room.
    func testAFingerHeldStillNeverMovesThemTwice() {
        var carry = Carry(2)
        let finger = CGPoint(x: 100, y: 290)
        XCTAssertEqual(carry.step(to: finger, over: [1: CGRect(x: 0, y: 0, width: 410, height: 300), 2: CGRect(x: 0, y: 310, width: 200, height: 112)], now: start), 1)
        carry.moved(at: finger, now: start)
        let after = [2: CGRect(x: 0, y: 0, width: 410, height: 230), 1: CGRect(x: 0, y: 240, width: 200, height: 112)]
        for i in 1...40 { XCTAssertNil(carry.step(to: finger, over: after, now: start + Double(i) * 0.1)) }
    }

    func testGoingOnAcrossTheOneThatMadeRoomLeavesItThere() {
        var carry = Carry(1)
        // The large one is dragged down over a small one, which becomes the large one.
        let finger = CGPoint(x: 100, y: 250)
        XCTAssertEqual(carry.step(to: finger, over: [1: CGRect(x: 0, y: 0, width: 410, height: 230), 2: CGRect(x: 0, y: 240, width: 200, height: 112)], now: start), 2)
        carry.moved(at: finger, now: start)
        let after = [2: CGRect(x: 0, y: 0, width: 410, height: 300), 1: CGRect(x: 0, y: 310, width: 200, height: 112)]
        XCTAssertNil(carry.step(to: CGPoint(x: 100, y: 296), over: after, now: start + 0.5), "it went back up while being dragged down")
    }

    func testOverAGapOrItselfNothingMoves() {
        var carry = Carry(1)
        XCTAssertNil(carry.step(to: CGPoint(x: 205, y: 50), over: [1: left, 2: right], now: start))
        XCTAssertNil(carry.step(to: CGPoint(x: 100, y: 50), over: [1: left, 2: right], now: start))
        XCTAssertEqual(carry.step(to: CGPoint(x: 300, y: 50), over: [1: left, 2: right], now: start), 2)
    }

    // MARK: Colours

    func testPaintIsKeptAsText() {
        XCTAssertEqual(Paint(text: "FF7AB2"), Paint(hex: 0xFF7AB2))
        XCTAssertEqual(Paint(hex: 0x00A0FF).text, "00A0FF")
        for wrong in ["", "blue", "12345", "1234567", "-12345"] { XCTAssertNil(Paint(text: wrong), wrong) }
    }

    func testMixing() {
        XCTAssertEqual(Paint(hex: 0).mixed(with: Paint(hex: 0xFFFFFF), by: 0), Paint(hex: 0))
        XCTAssertEqual(Paint(hex: 0).mixed(with: Paint(hex: 0xFF8000), by: 1), Paint(hex: 0xFF8000))
        XCTAssertEqual(Paint(hex: 0).mixed(with: Paint(hex: 0xFF8000), by: 0.5), Paint(hex: 0x804000))
    }

    /// The words on it are black, whatever colour someone chooses.
    func testAnyAccentCanBeReadOn() {
        for hex: UInt32 in [0x000000, 0x0000FF, 0x400000, 0x123456, 0x777777, 0xFFFFFF, 0xFFB84D] {
            let accent = Paint(hex: hex).bright
            XCTAssertGreaterThanOrEqual((accent.luminance + 0.05) / 0.05, 5.5, accent.text)
        }
        XCTAssertEqual(Paint(hex: 0xFFB84D).bright, Paint(hex: 0xFFB84D), "it was bright enough already")
    }
}
