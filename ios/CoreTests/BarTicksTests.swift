import XCTest
@testable import Core

final class BarTicksTests: XCTestCase {
    private let noon = Date(timeIntervalSinceReferenceDate: 800_000_000 - 800_000_000.truncatingRemainder(dividingBy: 86400) + 43200)

    /// Drags evenly, a little for each picture on the screen.
    private func drag(from: Double, to: Double, zoom: Double, events: [Double] = [], end: Double = 1e6, in frames: Int = 600) -> [BarTicks.Tick] {
        var ticks = BarTicks(), felt: [BarTicks.Tick] = [], old = noon + from
        ticks.began(at: old, end: noon + end)
        for i in 1...frames {
            let new = min(noon + end, noon + from + (to - from) * Double(i) / Double(frames))
            if let tick = ticks.moved(from: old, to: new, zoom: zoom, end: noon + end, events: events.map { noon + $0 }, clock: Double(i) / 60) { felt.append(tick) }
            old = new
        }
        return felt
    }

    func testTheyAreFurtherApartFromFurtherAway() {
        XCTAssertEqual(BarTicks.step(at: BarZoom.all.upperBound).small, 10)
        XCTAssertEqual(BarTicks.step(at: 0.5).small, 30)
        XCTAssertEqual(BarTicks.step(at: BarZoom.normal).small, 300)
        XCTAssertGreaterThan(BarTicks.step(at: BarZoom.all.lowerBound).small, 900)
    }

    func testEveryTenSecondsAndEachMinute() {
        XCTAssertEqual(drag(from: 5, to: 65, zoom: 2), [.small, .small, .small, .small, .small, .large])
        XCTAssertEqual(drag(from: 65, to: 5, zoom: 2), [.large, .small, .small, .small, .small, .small])
    }

    func testAnEventIsFeltInstead() {
        XCTAssertEqual(drag(from: 1, to: 29, zoom: 2, events: [14]), [.small, .event, .small])
        XCTAssertEqual(drag(from: 1, to: 11, zoom: 2, events: [10]), [.event])
    }

    func testTheEndIsFeltOnce() {
        XCTAssertEqual(drag(from: 21, to: 60, zoom: 2, end: 25), [.end])
        XCTAssertEqual(drag(from: 25, to: 60, zoom: 2, end: 25), [], "it was there already")
    }

    func testAFlickIsNotABuzz() {
        // An hour in a second, zoomed right in
        let felt = drag(from: 0, to: 3600, zoom: 2, in: 60)
        XCTAssertLessThanOrEqual(felt.count, 34)
        XCTAssertGreaterThan(felt.count, 20)
    }
}
