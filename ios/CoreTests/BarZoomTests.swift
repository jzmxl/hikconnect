import XCTest
@testable import Core

final class BarZoomTests: XCTestCase {
    func testAnEventFillsPartOfTheBar() {
        for length in [0.0, 5, 20, 60, 300, 900] {
            let zoom = BarZoom.fitting(length)
            XCTAssert(BarZoom.isClose(zoom), "\(length) s")
            XCTAssert(BarZoom.all.contains(zoom))
            // Playing begins 3 s before it, in the middle. All of it is in sight.
            XCTAssertLessThan(zoom * (length + 3), 190, "\(length) s")
        }
        XCTAssertGreaterThanOrEqual(BarZoom.fitting(20) * 20, 30, "wide enough for its symbol")
        XCTAssert(BarZoom.isClose(BarZoom.fitting(3600)), "even a long one is looked at more closely")
    }

    func testInAndOut() {
        var zoom = BarZoom.normal
        XCTAssertFalse(BarZoom.isClose(zoom))
        zoom = BarZoom.closer(than: zoom)
        XCTAssert(BarZoom.isClose(zoom))
        zoom = BarZoom.closer(than: zoom)
        XCTAssertEqual(zoom, 2, accuracy: 0.05)
        XCTAssertEqual(BarZoom.closer(than: BarZoom.all.upperBound), BarZoom.all.upperBound)
        zoom = BarZoom.wider(than: zoom)
        XCTAssertEqual(zoom, BarZoom.normal, "back to normal at once")
        for _ in 0..<9 { zoom = BarZoom.wider(than: zoom) }
        XCTAssertEqual(zoom, BarZoom.all.lowerBound)
    }
}
