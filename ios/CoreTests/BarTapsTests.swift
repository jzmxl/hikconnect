import XCTest
@testable import Core

final class BarTapsTests: XCTestCase {
    private let place = CGPoint(x: 100, y: 40)
    private func at(_ time: Double) -> Date { Date(timeIntervalSinceReferenceDate: time) }

    /// Taps a tenth of a second long, a fifth apart. What the last one, or waiting after it, meant.
    private func tap(_ times: Int, _ choices: BarTaps.Choices = .init()) -> [BarTaps.Act] {
        var taps = BarTaps(), acts: [BarTaps.Act] = [], now = 0.0
        taps.choices = choices
        for _ in 0..<times {
            taps.down(at: place, now: at(now))
            acts.append(taps.up(now: at(now + 0.1)))
            now += 0.2
        }
        acts.append(taps.waited(now: at(now - 0.1 + BarTaps.gap)))
        return acts.filter { $0 != .wait && $0 != .nothing }
    }

    func testOneTwoAndThreeTaps() {
        XCTAssertEqual(tap(1), [.pick])
        XCTAssertEqual(tap(2), [.closer])
        XCTAssertEqual(tap(3), [.wider], "without zooming in on the way")
    }

    func testOnlyWhatWasChosen() {
        XCTAssertEqual(tap(2, .init(twice: false)), [])
        XCTAssertEqual(tap(3, .init(twice: false)), [.wider])
        XCTAssertEqual(tap(1, .init(twice: false, thrice: false, slides: false)), [.pick])
        var taps = BarTaps()
        taps.choices.thrice = false
        taps.down(at: place, now: at(0))
        XCTAssertEqual(taps.up(now: at(0.1)), .wait)
        taps.down(at: place, now: at(0.2))
        XCTAssertEqual(taps.up(now: at(0.3)), .closer, "at once, as there's no third to wait for")
        XCTAssertEqual(taps.waited(now: at(1)), .nothing)
    }

    private func second(_ choices: BarTaps.Choices = .init()) -> BarTaps {
        var taps = BarTaps()
        taps.choices = choices
        taps.down(at: place, now: at(0))
        _ = taps.up(now: at(0.1))
        taps.down(at: place, now: at(0.25))
        return taps
    }

    func testSlidingOnTheSecond() {
        for way in [1.0, -1] {
            var taps = second()
            XCTAssertEqual(taps.waited(now: at(0.4)), .nothing, "the finger is still down")
            XCTAssertEqual(taps.moved(to: CGPoint(x: 101, y: 40 + 3 * way)), .nothing)
            XCTAssertEqual(taps.moved(to: CGPoint(x: 101, y: 40 + 8 * way)), .slideBegan)
            XCTAssertEqual(taps.moved(to: CGPoint(x: 130, y: 40 + 58 * way)), .slide(50 * way))
            XCTAssertEqual(taps.up(now: at(3)), .slideEnded)
            XCTAssertEqual(taps.waited(now: at(4)), .nothing, "it wasn't two taps as well")
        }
        var not = second(.init(slides: false))
        XCTAssertEqual(not.moved(to: CGPoint(x: 100, y: 80)), .nothing)
        XCTAssertEqual(not.up(now: at(0.4)), .nothing)
    }

    func testAnythingElseIsNoTap() {
        // Dragging the bar, on its own or after a tap
        var taps = BarTaps()
        taps.down(at: place, now: at(0))
        XCTAssertEqual(taps.moved(to: CGPoint(x: 140, y: 42)), .nothing)
        XCTAssertEqual(taps.up(now: at(0.2)), .nothing)
        taps = second()
        XCTAssertEqual(taps.moved(to: CGPoint(x: 140, y: 50)), .nothing)
        XCTAssertEqual(taps.moved(to: CGPoint(x: 140, y: 120)), .nothing, "it's a drag already")
        XCTAssertEqual(taps.up(now: at(0.6)), .nothing)
        // Sliding with the first
        taps = BarTaps()
        taps.down(at: place, now: at(0))
        XCTAssertEqual(taps.moved(to: CGPoint(x: 100, y: 90)), .nothing)
        // Resting on it, stopping it, and another finger
        taps.down(at: place, now: at(1))
        XCTAssertEqual(taps.up(now: at(2)), .nothing)
        taps.down(at: place, now: at(3), counts: false)
        XCTAssertEqual(taps.up(now: at(3.1)), .nothing)
        XCTAssertEqual(taps.waited(now: at(4)), .nothing)
        taps = second()
        _ = taps.moved(to: CGPoint(x: 100, y: 60))
        XCTAssertEqual(taps.cancel(), .slideEnded)
    }

    func testSlowOrFarApartAreSeparate() {
        var taps = BarTaps()
        taps.down(at: place, now: at(0))
        _ = taps.up(now: at(0.1))
        XCTAssertEqual(taps.waited(now: at(0.4)), .pick)
        taps.down(at: place, now: at(0.6))
        _ = taps.up(now: at(0.7))
        XCTAssertEqual(taps.waited(now: at(1)), .pick)
        taps.down(at: place, now: at(2))
        _ = taps.up(now: at(2.1))
        taps.down(at: CGPoint(x: 300, y: 40), now: at(2.2))
        XCTAssertEqual(taps.up(now: at(2.3)), .wait)
        XCTAssertEqual(taps.waited(now: at(2.6)), .pick)
    }

    func testSlidingGoesInAndOut() {
        XCTAssertGreaterThan(BarZoom.slid(50, from: BarZoom.normal), BarZoom.normal * 3)
        XCTAssertLessThan(BarZoom.slid(-50, from: 1), 0.4)
        XCTAssertEqual(BarZoom.slid(140, from: BarZoom.normal), 2, accuracy: 0.3)
        XCTAssertEqual(BarZoom.slid(-2000, from: 1), BarZoom.all.lowerBound)
    }
}
