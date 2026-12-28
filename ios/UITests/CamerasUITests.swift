import XCTest

/// Uses the app as a person would, against fakenvr on this Mac's usual ports.
final class CamerasUITests: XCTestCase {
    private let app = XCUIApplication()

    // One run reports everything that's wrong: runs are slow.
    override func setUp() { continueAfterFailure = true }

    private func nvr(_ path: String) -> String {
        let done = expectation(description: path)
        var body = ""
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1/test/\(path)")!) { data, _, _ in
            body = String(decoding: data ?? Data(), as: UTF8.self)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
        return body
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func camera(_ id: Int) -> XCUIElement { app.buttons["camera-\(id)"] }

    private func waitFor(_ element: XCUIElement, label: String, _ timeout: TimeInterval = 15,
                         file: StaticString = #filePath, line: UInt = #line) {
        let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label MATCHES %@", label), object: element)
        if XCTWaiter.wait(for: [match], timeout: timeout) != .completed {
            shot("failure")
            XCTFail("“\(element.exists ? element.label : "missing")” never matched “\(label)”", file: file, line: line)
        }
    }

    private func type(_ text: String, into field: XCUIElement) {
        field.tap()
        if let old = field.value as? String, !old.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        field.typeText(text)
    }

    /// The middle of the screen, as red, green and blue.
    private func middleColour() -> [UInt8] {
        let image = XCUIScreen.main.screenshot().image.cgImage!
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return Array(pixel[0..<3])
    }

    func testEverything() {
        _ = nvr("unlock")
        app.launch()
        type("127.0.0.1", into: app.textFields["address"])
        type("admin", into: app.textFields["user"])
        type("not it", into: app.secureTextFields["password"])
        shot("1 setup")
        app.buttons["Connect"].tap()
        XCTAssert(app.staticTexts["The NVR didn’t accept that username and password."].waitForExistence(timeout: 10))
        XCTAssert(nvr("stats").contains("\"wrong\":1"), "one mistake must count once: \(nvr("stats"))")

        type("p@ss/w#rd:1", into: app.secureTextFields["password"])
        app.buttons["Connect"].tap()
        waitFor(camera(1), label: "Drive, Live")
        waitFor(camera(2), label: "Garden, Live") // H.265
        waitFor(camera(3), label: "Side gate, Live") // has no small stream
        waitFor(camera(4), label: "Street, Live")
        // iOS offers to keep the password too
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 5) { notNow.tap() }
        XCTAssert(notNow.waitForNonExistence(timeout: 5))
        shot("2 grid")

        // Full screen
        camera(1).tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        shot("3 full screen")
        XCTAssert(middleColour().contains { $0 > 60 }, "no picture on screen: \(middleColour())")
        app.swipeLeft()
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        shot("4 next camera")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        sleep(1)
        shot("5 zoomed")
        app.swipeLeft() // moves around the picture, not to the next camera
        waitFor(app.staticTexts["viewer-name"], label: "Garden", 2)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        sleep(1)
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shot("6 landscape")
        XCUIDevice.shared.orientation = .portrait
        sleep(1)
        app.swipeDown(velocity: .fast)
        XCTAssert(camera(1).waitForExistence(timeout: 5))
        waitFor(camera(1), label: "Drive, Live")

        // A camera that freezes mustn't go on claiming to be live
        _ = nvr("freeze?id=102&on=1")
        waitFor(camera(1), label: "Drive, \\d+s ago", 8)
        waitFor(camera(4), label: "Street, Live", 5) // XCTest looks about once a second
        shot("7 frozen")
        _ = nvr("freeze?id=102&on=0")
        waitFor(camera(1), label: "Drive, Live", 20)

        // Leaving and coming back
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        waitFor(camera(1), label: "Drive, Live")
        waitFor(camera(2), label: "Garden, Live")

        // Opening afresh: the login is remembered, and stills come first
        app.terminate()
        app.launch()
        for id in 1...4 { waitFor(camera(id), label: ".*, Live") }

        app.buttons["Settings"].tap()
        XCTAssert(app.staticTexts["Settings"].waitForExistence(timeout: 5))
        shot("8 settings")
        app.buttons["Done"].tap()
        XCTAssert(nvr("stats").contains("\"wrong\":1"), "\(nvr("stats"))")
    }
}
