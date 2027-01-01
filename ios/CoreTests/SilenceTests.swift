import XCTest
@testable import Core

final class SilenceTests: XCTestCase {
    func testCountsSilence() {
        var silence = Silence(since: 100)
        for i in 1...10 { XCTAssertEqual(silence.length(at: 100 + Double(i), every: 1), Double(i), accuracy: 0.001) }
        silence.heard(at: 110.5)
        XCTAssertEqual(silence.length(at: 111, every: 1), 0.5, accuracy: 0.001)
    }

    func testBeingHeldUpIsNotSilence() {
        var silence = Silence(since: 100)
        _ = silence.length(at: 101, every: 1)
        XCTAssertEqual(silence.length(at: 118, every: 1), 2, accuracy: 0.001) // 16 s late
        XCTAssertEqual(silence.length(at: 119, every: 1), 3, accuracy: 0.001) // still nothing
        silence.heard(at: 119.5)
        XCTAssertEqual(silence.length(at: 140, every: 1), 0.5, accuracy: 0.001)
        silence.heard(at: 149.9) // just before it's looked at, late again
        XCTAssertEqual(silence.length(at: 150, every: 1), 0, accuracy: 0.001) // never less than nothing
    }

    func testBeingPutAwayIs() {
        var silence = Silence(since: 100)
        XCTAssertEqual(silence.length(at: 400, every: 1), 300, accuracy: 0.001)
    }
}
