import XCTest
@testable import Core

final class BarStyleTests: XCTestCase {
    func testTheSkyOutside() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/London")), start = Date(timeIntervalSince1970: 1_782_000_000) // 21 June 2026
        func bright(_ hour: Double) -> Double { let sky = Sun.sky(on: start + (hour - 1) * 3600, in: zone).low; return sky.0 + sky.1 + sky.2 }
        XCTAssertGreaterThan(bright(13), 1.7)
        XCTAssertLessThan(bright(1.5), 0.5)
    }

    func testTheGlassAlwaysFits() {
        for style in BarStyle.allCases {
            for room in [style.height - 22, 42.0] {
                guard let lens = style.lens(in: room) else { continue }
                XCTAssertLessThanOrEqual(lens.height, room, style.name)
                XCTAssertLessThanOrEqual(lens.corner, lens.height / 2 + 0.01, style.name)
                XCTAssertGreaterThanOrEqual(lens.enlarges, 1, style.name)
            }
        }
        XCTAssertEqual(Set(BarStyle.allCases.map(\.name)).count, BarStyle.allCases.count)
    }

    func testAWheelTurnsWithTheFinger() {
        let wheel = Wheel(radius: 100)
        XCTAssertEqual(wheel.turned(from: (0, -90), to: (9, -89.55)), 10, accuracy: 0.2)
        XCTAssertLessThan(wheel.turned(from: (0, 90), to: (9, 89.55)), -9, "at the bottom, right is back")
        // Past the bottom, where the angle starts again
        XCTAssertEqual(wheel.turned(from: (5, 90), to: (-5, 90)), 11, accuracy: 0.3)
        XCTAssertEqual(wheel.turned(from: (1, 1), to: (-1, 1)), 0)
        for round in [-200.0, -50, 0, 120] {
            let point = wheel.point(round, out: 80)
            XCTAssertEqual(wheel.round(x: point.x, y: point.y), round, accuracy: 0.001)
        }
        XCTAssertEqual(wheel.fades(0), 1)
        XCTAssertEqual(wheel.fades(wheel.reach), 0)
        XCTAssertLessThan(wheel.angle(wheel.reach), .pi)
    }

    func testAWheelLeavesRoomForThePicture() {
        XCTAssertEqual(Wheel.size(width: 440, height: 956), 250)
        let usual = Wheel.size(width: 402, height: 874)
        XCTAssert((225...250).contains(usual), "\(usual)")
        XCTAssertEqual(Wheel.size(width: 375, height: 667), 172)
    }

    func testCloseBadgesBecomeOne() {
        let groups = Cluster.group([10, 20, 100, 200, 215, 230], apart: 34)
        XCTAssertEqual(groups.map(\.places), [0..<2, 2..<3, 3..<6])
        XCTAssertEqual(groups.map(\.middle), [15, 100, 215])
        XCTAssertEqual(Cluster.group([], apart: 34), [])
        for (a, b) in zip(Cluster.group((0..<200).map { Double($0) * 7 }, apart: 34), Cluster.group((0..<200).map { Double($0) * 7 }, apart: 34).dropFirst()) {
            XCTAssertGreaterThanOrEqual(b.middle - a.middle, 34)
        }
    }

    func testSunInNottingham() throws {
        let winter = try XCTUnwrap(Sun.hours(on: 355, latitude: 52.95, longitude: -1.15, ahead: 0))
        XCTAssertEqual(winter.rise, 8.25, accuracy: 0.15) // 08:15
        XCTAssertEqual(winter.set, 15.85, accuracy: 0.15) // 15:51
        let summer = try XCTUnwrap(Sun.hours(on: 172, latitude: 52.95, longitude: -1.15, ahead: 1))
        XCTAssertEqual(summer.rise, 4.7, accuracy: 0.15) // 04:42
        XCTAssertEqual(summer.set, 21.57, accuracy: 0.15) // 21:34
        XCTAssertNil(Sun.hours(on: 172, latitude: 75, longitude: 0, ahead: 0))
    }

    func testTheSkyIsDarkAtNightAndNeverJumps() {
        let night = Sun.sky(at: 1, rise: 8, set: 16), day = Sun.sky(at: 12, rise: 8, set: 16)
        XCTAssertLessThan(night.2, 0.2)
        XCTAssertGreaterThan(day.2, 0.8)
        for (rise, set) in [(8.0, 16.0), (4.7, 21.6)] {
            var last = Sun.sky(at: 0, rise: rise, set: set)
            for minute in 1..<1440 {
                let next = Sun.sky(at: Double(minute) / 60, rise: rise, set: set)
                XCTAssertLessThan(abs(next.0 - last.0) + abs(next.1 - last.1) + abs(next.2 - last.2), 0.06, "\(minute) \(rise)")
                last = next
            }
        }
    }

    func testFilmHasRoomForEachPicture() {
        for zoom in stride(from: BarZoom.all.lowerBound, through: BarZoom.all.upperBound, by: 0.01) {
            let width = Film.step(at: zoom) * zoom
            XCTAssert((40...125).contains(width), "\(zoom): \(width)")
        }
    }
}
