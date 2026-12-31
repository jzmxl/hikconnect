import XCTest
@testable import Core

final class DrumTests: XCTestCase {
    private let drum = Drum(width: 400)

    func testTheMiddleMovesWithTheFinger() {
        XCTAssertEqual(drum.seen(0), 200)
        XCTAssertEqual(drum.seen(10), 210, accuracy: 0.01)
        XCTAssertEqual(drum.seen(-10), 190, accuracy: 0.01)
    }

    func testItTurnsAwayAtTheSides() {
        XCTAssertLessThan(drum.seen(200) - drum.seen(190), 7)
        XCTAssertEqual(drum.seen(1e9), 200 + drum.radius, "and never comes round again")
        XCTAssertEqual(drum.seen(drum.reach), 400, accuracy: 0.001)
        XCTAssertGreaterThan(drum.facing(drum.reach), 0)
    }

    func testAPlaceIsFoundAgain() {
        for place in stride(from: 0.0, through: 400, by: 25) { XCTAssertEqual(drum.seen(drum.round(at: place)), place, accuracy: 0.001) }
        XCTAssertTrue(Drum(width: 0).seen(5).isFinite)
    }

    func testTheLightStaysInTheRoom() {
        func brightest(_ lean: Double) -> Int { (0...400).max { drum.light(at: Double($0), lean: lean).shine < drum.light(at: Double($1), lean: lean).shine }! }
        XCTAssertLessThan(brightest(0), 200)
        XCTAssertLessThan(brightest(0.2), brightest(0))
    }
}
