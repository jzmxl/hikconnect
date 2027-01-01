@testable import Core
import Foundation
import XCTest

final class TasteTests: XCTestCase {
    /// One where nothing is as usual
    private var changed: Taste {
        var taste = Taste()
        (taste.buttons, taste.hidden, taste.back, taste.forward, taste.replay, taste.clicks) = (.lit, [.talk, .photo], 5, 30, 60, true)
        (taste.letters, taste.headings, taste.clock, taste.headline, taste.ownHeadline) = (.serif, 0.8, .twentyFour, .own, "Home")
        (taste.columns, taste.lead, taste.shape, taste.names, taste.edge, taste.backdrop) = (3, .on, .square, .tag, .live, .sky)
        (taste.corner, taste.gap, taste.margin, taste.opens, taste.awayCameras) = (12, 4, 0, 1003, [2, 1003])
        (taste.showsSeen, taste.showsAway, taste.staysAwake, taste.hidesInSwitcher) = (false, false, true, true)
        (taste.showsStrip, taste.hidesAfter, taste.doubleTap, taste.enlarges, taste.closesOnSwipe, taste.tour) = (false, 5, .photo, 4, false, 20)
        (taste.leadIn, taste.tickFeel, taste.tickGap, taste.colours) = (10, .strong, .far, ["vehicle": "FF0000"])
        taste.bedside = Taste.Bedside(camera: 2, light: 0.2, isRed: false, showsPicture: false)
        return taste
    }

    func testAllOfItIsKept() throws {
        let new = changed
        // Something added to it and forgotten here would be as usual.
        for (now, usual) in zip(Mirror(reflecting: new).children, Mirror(reflecting: Taste()).children) {
            XCTAssertNotEqual("\(now.value)", "\(usual.value)", now.label ?? "")
        }
        XCTAssertEqual(try JSONDecoder().decode(Taste.self, from: JSONEncoder().encode(new)), new)
    }

    func testWhatIsMissingOrUnknownIsAsUsual() throws {
        func read(_ text: String) throws -> Taste { try JSONDecoder().decode(Taste.self, from: Data(text.utf8)) }
        XCTAssertEqual(try read("{}"), Taste())
        let taste = try read(#"{"buttons":"wood","columns":2,"back":7,"replay":60,"headings":90,"corner":-4,"colours":{"vehicle":"nope","animal":"00FF00","ghost":"00FF00"},"new":1}"#)
        XCTAssertEqual(taste.buttons, .auto)
        XCTAssertEqual(taste.columns, 2)
        XCTAssertEqual(taste.back, 10)
        XCTAssertEqual(taste.replay, 60)
        XCTAssertEqual(taste.headings, 1.2)
        XCTAssertEqual(taste.corner, 0)
        XCTAssertEqual(taste.colours, ["animal": "00FF00"])
    }

    func testSendingASetup() throws {
        var setup = Setup(name: "Mine", look: "monitor", theme: "Phosphor", accent: "FF0000", hint: "more", person: "00FF00", bar: "dial")
        setup.taste = changed
        let sent = try XCTUnwrap(Setup(code: "Try this one:\n\(setup.code)\nIt’s good."))
        XCTAssertTrue(sent.isSame(as: setup))
        XCTAssertEqual(sent.name, "Mine")
        XCTAssertNil(sent.taste.opens, "another phone has other cameras")
        XCTAssertNil(sent.taste.bedside.camera)
        XCTAssertEqual(sent.taste.awayCameras, [])
        XCTAssertEqual(sent.taste.keepingCameras(of: changed).opens, 1003)
        XCTAssertEqual(sent.taste.keepingCameras(of: changed).awayCameras, [2, 1003])
        XCTAssertNil(Setup(code: "hello"))
        XCTAssertNil(Setup(code: "cameras-setup:aGVsbG8="))
    }

    func testReadyOnes() {
        XCTAssertEqual(Set(Setup.ready.map(\.name)).count, Setup.ready.count)
        for setup in Setup.ready {
            XCTAssertNotNil(BarStyle(rawValue: setup.bar), setup.name)
            XCTAssertNotNil(Setup(code: setup.code), setup.name)
        }
        for (i, one) in Setup.ready.enumerated() { for other in Setup.ready[(i + 1)...] { XCTAssertFalse(one.isSame(as: other)) } }
    }

    func testButtonsGoWithTheBar() {
        XCTAssertEqual(ButtonLook.auto.beside(.drum), .metal)
        XCTAssertEqual(ButtonLook.auto.beside(.lens), .glass)
        XCTAssertEqual(ButtonLook.line.beside(.lens), .line)
        for bar in BarStyle.allCases { XCTAssertNotEqual(ButtonLook.auto.beside(bar), .auto) }
    }
}
