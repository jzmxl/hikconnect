import XCTest

/// Uses the app as a person would, against fakenvr on this Mac's usual ports.
final class CamerasUITests: XCTestCase {
    private let app = XCUIApplication()

    /// Set once a test has failed, for the next to begin with nothing.
    private static var isAfresh = false

    override func tearDown() { if testRun?.hasSucceeded == false { Self.isAfresh = true } }

    // One run reports everything that's wrong: runs are slow.
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait // a test that broke off may have left it sideways
    }

    private func nvr(_ path: String) -> String {
        // The Mac is busy, and can leave it without an answer for most of a minute.
        for _ in 0..<4 {
            let done = XCTestExpectation(description: path)
            var body: String?
            let asked = URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1/test/\(path)")!) { data, _, _ in
                body = data.map { String(decoding: $0, as: UTF8.self) }
                done.fulfill()
            }
            asked.resume()
            if XCTWaiter.wait(for: [done], timeout: 20) == .completed, let body { return body }
            asked.cancel()
            sleep(1)
        }
        XCTFail("the pretend recorder doesn't answer \(path)")
        return ""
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
            // On a busy Mac it may have looked only once, and long ago.
            if element.exists, NSPredicate(format: "SELF MATCHES %@", label).evaluate(with: element.label) { return }
            shot("failure")
            XCTFail("“\(element.exists ? element.label : "missing")” never matched “\(label)”", file: file, line: line)
        }
    }

    private func type(_ text: String, into field: XCUIElement) {
        // Now and then the first tap doesn't take.
        for _ in 0..<3 {
            field.tap()
            let hasFocus = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
            if XCTWaiter.wait(for: [hasFocus], timeout: 3) == .completed { break }
        }
        if let old = field.value as? String, !old.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        field.typeText(text)
    }

    /// Colours from across the middle of the screen, as red, green and blue.
    private func colours() -> [[UInt8]] {
        // Upright, a camera on its own is above the middle, between its name and its controls.
        let down = app.staticTexts["viewer-name"].exists && app.frame.height > app.frame.width ? 0.36 : 0.5
        let image = XCUIScreen.main.screenshot().image.cgImage!
        return stride(from: 0.1, to: 1, by: 0.2).map { colour(of: image, at: $0, down) }
    }

    private func colour(of image: CGImage, at across: Double, _ down: Double) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -Int(Double(image.width) * across), y: -Int(Double(image.height) * (1 - down)), width: image.width, height: image.height))
        return Array(pixel[0..<3])
    }

    private func isColourful(_ colours: [[UInt8]]) -> Bool { colours.contains { $0.max()! - $0.min()! > 60 } }
    /// The fake recordings are grey.
    private func isGrey(_ colours: [[UInt8]]) -> Bool {
        !isColourful(colours) && colours.contains { $0.max()! > 60 }
    }

    /// Moves the timeline back by some points, without a flick.
    private func dragBack(_ points: CGFloat) {
        let from = app.descendants(matching: .any)["timeline"].coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6))
        from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: points, dy: 0)), withVelocity: .default, thenHoldForDuration: 0.5)
    }

    /// How long before the NVR's present the last playback began.
    private func playedAgo() -> TimeInterval {
        guard let stats = try? JSONSerialization.jsonObject(with: Data(nvr("stats").utf8)) as? [String: Any] else { return -1 }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        guard let played = format.date(from: stats["played"] as! String) else { return -1 }
        return format.date(from: stats["clock"] as! String)!.timeIntervalSince(played)
    }

    private func signIn() {
        _ = nvr("unlock")
        app.launchEnvironment["REOLINK_SERVER"] = "127.0.0.1"
        app.launchEnvironment["EZVIZ_SERVER"] = "http://127.0.0.1"
        app.launchEnvironment["TALK_TONE"] = "1"
        app.launchEnvironment["TAILNET_CONTROL"] = "http://127.0.0.1:8099"
        if Self.isAfresh { app.launchEnvironment["START_AFRESH"] = "1" }
        app.launch()
        (Self.isAfresh, app.launchEnvironment["START_AFRESH"]) = (false, nil)
        if app.textFields["address"].waitForExistence(timeout: 3) {
            type("127.0.0.1", into: app.textFields["address"])
            type("admin", into: app.textFields["user"])
            type("p@ss/w#rd:1", into: app.secureTextFields["password"])
            tap(app.buttons["Connect"], until: camera(1))
            let notNow = app.buttons["Not Now"]
            if notNow.waitForExistence(timeout: 8) { // it covers everything
                notNow.tap()
                _ = notNow.waitForNonExistence(timeout: 10)
                sleep(1) // taps are ignored while it fades away
            }
        }
        waitFor(camera(1), label: "Drive, Live")
    }

    /// Now and then this Mac loses a tap. Those are in the log, in case it's the
    /// app that loses them.
    private func tap(_ button: XCUIElement, until next: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        button.tap()
        for _ in 0..<2 where !next.waitForExistence(timeout: 10) && button.isHittable {
            print("TEST lost a tap at line \(line)")
            button.tap()
        }
        XCTAssert(next.waitForExistence(timeout: 10), "nothing came of a tap", file: file, line: line)
    }

    /// On through a list, or back up it. iOS may only offer to save a password now,
    /// over everything else, however long ago that was typed.
    private func scroll(up: Bool = false) {
        let notNow = app.buttons["Not Now"]
        if notNow.exists { notNow.tap(); _ = notNow.waitForNonExistence(timeout: 10) }
        up ? app.swipeDown() : app.swipeUp()
    }

    private func openSettings(line: UInt = #line) { tap(app.buttons["Settings"], until: app.navigationBars["Settings"], line: line) }

    private func openFirstCamera() {
        camera(1).tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
    }

    /// Answers one of iOS's own questions, if it comes up.
    private func allow(_ timeout: TimeInterval = 5) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for name in ["Allow", "OK"] where springboard.buttons[name].waitForExistence(timeout: timeout) {
            springboard.buttons[name].tap()
            // A slow Mac can take 10 seconds to notice, and the app waits for that.
            _ = springboard.buttons[name].waitForNonExistence(timeout: 30)
            return
        }
    }

    /// The recorded time on screen, in seconds.
    private func shownTime() -> Int {
        let numbers = app.staticTexts["recorded-time"].label.split { !$0.isNumber }.compactMap { Int($0) }.suffix(3)
        return numbers.reduce(0) { $0 * 60 + $1 }
    }

    // MARK: Arranging

    /// Holds a camera, drags it and lets go. CI takes pictures meanwhile.
    private func hold(_ camera: XCUIElement, dragTo place: XCUICoordinate, for time: TimeInterval = 1.5) {
        _ = nvr("shoot?on=1")
        camera.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .press(forDuration: 0.8, thenDragTo: place, withVelocity: .default, thenHoldForDuration: time)
        _ = nvr("shoot?on=0")
        sleep(1)
        XCTAssertFalse(app.buttons["Back to all cameras"].exists, "letting go opened a camera")
    }

    private func middle(_ element: XCUIElement) -> XCUICoordinate { element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }

    private func isAt(_ element: XCUIElement, _ frame: CGRect, file: StaticString = #filePath, line: UInt = #line) {
        // The large one at the top is as tall as its own picture.
        XCTAssertEqual(element.frame.minX, frame.minX, accuracy: 3, file: file, line: line)
        XCTAssertEqual(element.frame.minY, frame.minY, accuracy: 3, file: file, line: line)
        XCTAssertEqual(element.frame.width, frame.width, accuracy: 3, file: file, line: line)
    }

    /// The cameras' numbers in the order they're on the wall.
    private func order(_ ids: [Int]) -> [Int] {
        let frames = ids.map { ($0, camera($0).frame) }
        return frames.sorted { abs($0.1.minY - $1.1.minY) > 5 ? $0.1.minY < $1.1.minY : $0.1.minX < $1.1.minX }.map(\.0)
    }

    func testMovingCameras() {
        signIn()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        app.buttons["Smaller pictures"].tap()
        XCTAssert(app.buttons["Larger pictures"].waitForExistence(timeout: 3))
        sleep(1)
        XCTAssertEqual(order([1, 2, 3, 4]), [1, 2, 3, 4])
        let first = camera(1).frame
        hold(camera(4), dragTo: middle(camera(1)))
        XCTAssertEqual(order([1, 2, 3, 4]), [4, 1, 2, 3])
        isAt(camera(4), first)
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        shot("wh arranged")

        // Holding without moving does nothing, and it's all still there next time
        hold(camera(1), dragTo: middle(camera(1)), for: 0.5)
        app.terminate()
        app.launch()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        XCTAssertEqual(order([1, 2, 3, 4]), [4, 1, 2, 3])
        hold(camera(4), dragTo: middle(camera(3)))
        XCTAssertEqual(order([1, 2, 3, 4]), [1, 2, 3, 4])

        // Dragged to the edge, the wall moves too
        app.buttons["Larger pictures"].tap()
        sleep(1)
        let screen = app.windows.firstMatch
        hold(camera(1), dragTo: screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)), for: 4)
        XCTAssertEqual(order([1, 2, 3, 4]), [2, 3, 4, 1])
        XCTAssert(camera(1).isHittable)
        hold(camera(1), dragTo: screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.17)), for: 4)
        XCTAssertEqual(order([1, 2, 3, 4]), [1, 2, 3, 4])
        // Scrolling still works, and so do taps
        app.swipeUp()
        XCTAssertLessThan(camera(1).frame.minY, 60)
        app.swipeDown()
        openFirstCamera()
        app.buttons["Back to all cameras"].tap()
    }

    func testListening() {
        signIn()
        openFirstCamera()
        let sound = app.buttons["Sound"]
        XCTAssert(sound.waitForExistence(timeout: 5))
        XCTAssertEqual(sound.value as? String, "Off")
        sound.tap()
        func waitForSound(_ what: String) {
            let isOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'On'"), object: sound)
            XCTAssertEqual(XCTWaiter.wait(for: [isOn], timeout: 15), .completed, "\(what): \(sound.exists ? String(describing: sound.value) : "no button")")
        }
        waitForSound("the first")
        sleep(3)
        shot("wi listening")
        app.buttons["Show Street"].tap() // AAC
        waitFor(app.staticTexts["viewer-name"], label: "Street")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        XCTAssert(sound.waitForExistence(timeout: 5))
        waitForSound("AAC")
        sleep(3)
        tap(app.buttons["Show Side gate"], until: app.staticTexts.matching(NSPredicate(format: "identifier == 'viewer-name' AND label == 'Side gate'")).firstMatch) // won't send any
        waitFor(app.staticTexts["viewer-name"], label: "Side gate")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        XCTAssertFalse(sound.exists)

        // Not while looking back
        app.buttons["Show Drive"].tap()
        XCTAssert(sound.waitForExistence(timeout: 10))
        app.buttons["Replay the last 30 seconds"].tap()
        XCTAssert(sound.waitForNonExistence(timeout: 5))
        app.buttons["Go live"].tap()
        XCTAssert(sound.waitForExistence(timeout: 10))
        waitForSound("back again")
        app.buttons["Back to all cameras"].tap()
    }

    /// The other look, then back to the first.
    func testLooks() {
        signIn()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        openSettings()
        XCTAssert(app.buttons["Glow"].waitForExistence(timeout: 5))
        XCTAssert(app.buttons["Bold"].isSelected)
        app.buttons["Simple"].tap()
        app.buttons["Done"].tap()
        sleep(2)
        shot("xaa simple, large")
        app.buttons["Smaller pictures"].tap()
        XCTAssert(app.buttons["Larger pictures"].waitForExistence(timeout: 3))
        sleep(1)
        shot("xab simple, small")
        XCTAssertEqual(camera(1).frame.width, camera(2).frame.width, accuracy: 1)
        app.buttons["Larger pictures"].tap()
        openSettings()
        app.buttons["Glow"].tap()
        sleep(1)
        shot("xa looks")
        app.buttons["Done"].tap()
        sleep(3)
        shot("xb glow, large")
        app.buttons["Smaller pictures"].tap()
        XCTAssert(app.buttons["Larger pictures"].waitForExistence(timeout: 3))
        sleep(2)
        shot("xc glow, small")
        // The first and last are as wide as the wall, with the others between
        XCTAssertEqual(order([1, 2, 3, 4]), [1, 2, 3, 4])
        XCTAssertGreaterThan(camera(1).frame.width, camera(2).frame.width * 1.8)
        XCTAssertEqual(camera(2).frame.minY, camera(3).frame.minY, accuracy: 1)
        XCTAssertEqual(camera(4).frame.width, camera(1).frame.width, accuracy: 1)
        hold(camera(3), dragTo: middle(camera(1)))
        XCTAssertEqual(order([1, 2, 3, 4]), [3, 1, 2, 4])
        hold(camera(3), dragTo: middle(camera(2)))
        XCTAssertEqual(order([1, 2, 3, 4]), [1, 2, 3, 4])

        openFirstCamera()
        sleep(3)
        shot("xd glow, one camera")
        XCTAssert(isColourful(colours()))
        dragBack(300)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(3)
        shot("xe glow, playing back")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(3)
        shot("xf glow, sideways")
        XCUIDevice.shared.orientation = .portrait
        app.buttons["Go live"].tap()
        app.buttons["Back to all cameras"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(3)
        shot("xg glow, wall sideways")
        XCUIDevice.shared.orientation = .portrait
        app.buttons["Larger pictures"].tap()

        openSettings()
        for theme in ["Dusk", "Black"] {
            app.buttons[theme].tap()
            app.buttons["Done"].tap()
            sleep(2)
            shot("xh glow, \(theme)")
            openSettings()
        }
        app.buttons["Bold"].tap()
        app.buttons["Done"].tap()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
    }

    /// What alerts from elsewhere open.
    func testLinks() {
        signIn()
        let time = app.staticTexts["recorded-time"]
        // However long the Mac takes over it
        func check(_ ago: TimeInterval, since asked: Date, line: UInt = #line) {
            XCTAssertEqual(playedAgo(), ago + Date.now.timeIntervalSince(asked), accuracy: 5, line: line)
        }
        var asked = Date.now
        app.open(URL(string: "cameras-viewer://camera/garden?at=\(Date.now.timeIntervalSince1970 - 1200)")!)
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        XCTAssert(time.waitForExistence(timeout: 5))
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(3)
        shot("ya from an alert")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        check(1200, since: asked)
        // Another, while that's on the screen, then the same camera live
        asked = .now
        app.open(URL(string: "cameras-viewer://camera/1?at=\(Date.now.timeIntervalSince1970 - 600)")!)
        waitFor(app.staticTexts["viewer-name"], label: "Drive")
        sleep(3)
        XCTAssert(time.exists)
        check(600, since: asked)
        asked = .now
        app.open(URL(string: "cameras-viewer://camera/1?at=\(Date.now.timeIntervalSince1970 - 1200)")!)
        sleep(4)
        check(1200, since: asked)
        app.open(URL(string: "cameras-viewer://camera/1")!)
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        XCTAssertFalse(time.exists)
        app.buttons["Back to all cameras"].tap()
        // From nothing
        app.terminate()
        app.open(URL(string: "cameras-viewer://camera/2?at=\(Date.now.timeIntervalSince1970 - 1200)")!)
        waitFor(app.staticTexts["viewer-name"], label: "Garden", 20)
        XCTAssert(time.waitForExistence(timeout: 10))
        app.buttons["Back to all cameras"].tap()
    }

    /// The recorder decides how to go faster, so each camera's does it differently.
    func testSpeed() {
        signIn()
        openFirstCamera()
        dragBack(300)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        let speed = app.buttons["Speed"]
        func choose(_ name: String) {
            speed.tap()
            XCTAssert(app.buttons[name].waitForExistence(timeout: 3), name)
            sleep(1) // while it opens
            if name == "4×" { shot("za speeds") }
            app.buttons[name].tap()
            sleep(3)
            XCTAssert(app.buttons["Pause"].exists)
        }
        /// How much footage passes each second.
        func pace() -> Double {
            /// What's shown, and when. A busy Mac can take seconds to say, and then nobody knows when it was.
            func look() -> (Double, Date) {
                var before = Date.now, shown = shownTime(), took = Date.now.timeIntervalSince(before)
                for _ in 0..<10 where took > 0.6 {
                    before = .now
                    shown = shownTime()
                    took = Date.now.timeIntervalSince(before)
                }
                return (Double(shown), before + took / 2)
            }
            let (from, began) = look()
            sleep(6)
            let (to, ended) = look()
            return (to - from) / ended.timeIntervalSince(began)
        }
        choose("4×")
        XCTAssertEqual(speed.value as? String, "4×")
        XCTAssertEqual(pace(), 4, accuracy: 0.8)
        shot("zb four times as fast")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        choose("½×")
        XCTAssertEqual(pace(), 0.5, accuracy: 0.35)
        choose("2×")
        XCTAssertEqual(pace(), 2, accuracy: 0.6)
        // It goes on like that on the next camera
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)))
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        sleep(3)
        XCTAssertEqual(speed.value as? String, "2×")
        XCTAssertEqual(pace(), 2, accuracy: 0.6)
        choose("1×")
        XCTAssertEqual(pace(), 1, accuracy: 0.4)

        // Motion is 10 minutes into each hour's footage, so this is some minutes before one. Nothing is skipped during one.
        app.buttons["Previous motion"].tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(2)
        dragBack(32)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(2)
        let before = shownTime()
        choose("Skip to motion")
        sleep(3)
        XCTAssertEqual(speed.value as? String, "1×, skipping to motion")
        shot("zc skipping")
        XCTAssertGreaterThan(shownTime() - before, 300)
        app.buttons["Go live"].tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        app.buttons["Back to all cameras"].tap()

        // This one takes no notice of being asked to hurry
        camera(4).tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        dragBack(300)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        choose("4×")
        XCTAssert(app.staticTexts["The NVR isn’t sending this any faster than about 1×."].waitForExistence(timeout: 10))
        shot("zd held back")
        app.buttons["Back to all cameras"].tap()
    }

    /// Not every simulated iPhone can float a picture.
    func testWatchingInAFloatingPicture() {
        signIn()
        openFirstCamera()
        let float = app.buttons["Floating picture"]
        guard float.waitForExistence(timeout: 3) else { return shot("wz no floating picture here") }
        float.tap()
        sleep(4)
        shot("wx floating")
        XCUIDevice.shared.press(.home)
        sleep(6)
        shot("wy floating over the home screen")
        app.activate()
        XCTAssert(float.waitForExistence(timeout: 5))
        float.tap() // away again
        sleep(2)
        shot("wz floated")
        app.buttons["Back to all cameras"].tap()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
    }

    /// Who and what Frigate saw, on the one camera it's set up for.
    /// None of the buttons may be over another, or partly off the screen.
    private func checkButtons(_ names: [String], _ when: String) {
        let screen = app.windows.firstMatch.frame
        let found = names.map { name in (name, app.buttons[name].firstMatch) }
        for (name, button) in found { XCTAssert(button.exists, "\(when): no \(name)") }
        let frames = found.filter { $0.1.exists }.map { ($0.0, $0.1.frame) }
        for (i, one) in frames.enumerated() {
            XCTAssert(screen.contains(one.1), "\(when): \(one.0) is off the screen at \(one.1)")
            for other in frames[(i + 1)...] {
                let both = one.1.intersection(other.1)
                XCTAssert(both.isNull || both.width < 1 || both.height < 1, "\(when): \(one.0) and \(other.0) are over each other")
            }
        }
    }

    /// Starts the app with some of the choices made already.
    private func start(liking taste: String, _ others: [String] = []) {
        app.terminate()
        app.launchArguments = ["-taste", "<" + Data(taste.utf8).map { String(format: "%02x", $0) }.joined() + ">"] + others
        app.launch()
        XCTAssert(camera(1).waitForExistence(timeout: 15))
        sleep(3)
    }

    private func find(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<10 where !(element.exists && element.isHittable) { app.swipeUp() }
        XCTAssert(element.exists && element.isHittable, "can't find it", file: file, line: line)
    }

    private func goBack() { app.navigationBars.buttons.firstMatch.tap() }

    /// Waits for the controls to hide, and brings them back. They're gone again after ten
    /// seconds, and a busy Mac can take longer than that to look once.
    private func bringBack(_ control: XCUIElement, line: UInt = #line) {
        for _ in 0..<3 {
            XCTAssert(control.waitForNonExistence(timeout: 30), "the controls stayed", line: line)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
            if control.waitForExistence(timeout: 5) { return }
        }
        XCTFail("the controls didn't come back", line: line)
    }

    func testSetups() {
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        signIn()
        for name in ["Control room", "TV remote", "Clear glass", "Night drive", "Sky", "Paper", "Bare", "Usual"] {
            openSettings()
            app.buttons["Ready-made setups"].tap()
            let card = app.buttons["setup-\(name)"]
            XCTAssert(card.waitForExistence(timeout: 5), name)
            find(card)
            card.tap()
            sleep(1)
            XCTAssert(card.isSelected, name)
            if name == "Control room" { shot("cu setups") }
            goBack()
            app.buttons["Done"].tap()
            sleep(3)
            shot("cu \(name) wall")
            XCTAssert(camera(1).label.contains("Drive"), "\(name): \(camera(1).label)")
            camera(1).tap()
            sleep(3)
            shot("cu \(name) live")
            if name == "Bare" {
                // They're gone again after ten seconds, so no looking for the bar first: a busy Mac takes longer.
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.757)), bar = app.descendants(matching: .any)["timeline"]
                var isPlaying = false
                for _ in 0..<3 where !isPlaying {
                    XCTAssert(bar.waitForNonExistence(timeout: 30), "the controls stayed")
                    middle.tap()
                    sleep(1) // they're still sliding in
                    from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 200, dy: 0)), withVelocity: .default, thenHoldForDuration: 0.5)
                    sleep(3)
                    bringBack(bar)
                    isPlaying = app.buttons["Pause"].exists
                }
                XCTAssert(isPlaying, "the bar couldn't be dragged")
            } else {
                dragBack(200)
                sleep(4)
            }
            shot("cu \(name) playing")
            let back = app.buttons["Back to all cameras"]
            if !back.exists { middle.tap() }
            back.tap()
            sleep(1)
        }
    }

    func testMakingItYours() {
        signIn()
        // What the buttons are made of, on the bars they were drawn for
        for (look, bar) in [("solid", "drum"), ("glass", "lens"), ("metal", "drum"), ("metal", "dial"), ("lit", "wave"), ("lit", "dial"), ("line", "lens")] {
            start(liking: "{\"buttons\":\"\(look)\"}", ["-barStyle", bar])
            openFirstCamera()
            shot("cu buttons \(look) \(bar) live")
            checkButtons(["Take photo", "Record", "Replay the last 30 seconds"], look)
            app.buttons["Replay the last 30 seconds"].tap()
            XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
            sleep(2)
            shot("cu buttons \(look) \(bar)")
            checkButtons(["Take photo", "Record", "Back 10 seconds", "Forward 10 seconds", "Previous motion", "Next motion", "Pause", "Go live", "day"], look)
        }
        // Other choices, all at once
        start(liking: "{\"columns\":3,\"shape\":\"square\",\"names\":\"tag\",\"corner\":40,\"gap\":14,\"margin\":20,\"edge\":\"live\",\"letters\":\"rounded\",\"headline\":\"time\",\"clock\":\"twentyFour\",\"back\":30,\"forward\":60,\"replay\":15,\"hidden\":[\"photo\",\"events\"],\"hidesAfter\":10}")
        shot("cu many wall")
        XCTAssertEqual(camera(1).frame.minY, camera(3).frame.minY, accuracy: 1)
        XCTAssertFalse(app.buttons["Smaller pictures"].exists)
        camera(1).tap()
        let replay = app.buttons["Replay the last 15 seconds"]
        _ = replay.waitForExistence(timeout: 10)
        bringBack(replay)
        // The rest with controls that stay, as a busy Mac can take longer than they'd wait.
        start(liking: "{\"back\":30,\"forward\":60,\"replay\":15,\"hidden\":[\"photo\",\"events\"]}")
        camera(1).tap()
        XCTAssert(replay.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Take photo"].exists)
        replay.tap()
        XCTAssert(app.buttons["Back 30 seconds"].waitForExistence(timeout: 10))
        XCTAssert(app.buttons["Forward 60 seconds"].exists)
        XCTAssertFalse(app.buttons["Next motion"].exists)
        shot("cu many playing")
        start(liking: "{\"names\":\"below\",\"letters\":\"serif\",\"headline\":\"own\",\"ownHeadline\":\"Home sweet home\",\"backdrop\":\"sky\",\"corner\":8,\"lead\":\"off\"}")
        shot("cu names below")
        app.launchArguments = []
        app.terminate()
        app.launch()
        waitFor(camera(1), label: "Drive, Live")

        // Changed in Settings, and there from then on
        openSettings()
        app.buttons["Make it yours"].tap()
        XCTAssert(app.navigationBars["Make it yours"].waitForExistence(timeout: 5))
        sleep(1)
        shot("cu make it yours")
        for page in ["Camera wall", "While you were away", "Lettering and clock", "Event colours", "Watching", "Playback", "Which buttons to show", "Bedside"] {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", page)).firstMatch
            row.tap()
            XCTAssert(app.navigationBars[page].waitForExistence(timeout: 5), page)
            sleep(1)
            shot("cu page \(page)")
            goBack()
            XCTAssert(app.navigationBars["Make it yours"].waitForExistence(timeout: 5))
        }
        // In the list, not the one on the wall behind it
        let camera = app.collectionViews.buttons.containing(.staticText, identifier: "Drive").firstMatch
        let buttons = app.collectionViews.buttons.containing(.staticText, identifier: "Buttons").firstMatch
        find(camera)
        camera.tap()
        XCTAssert(app.sliders["Colour"].waitForExistence(timeout: 5))
        app.sliders["Colour"].adjust(toNormalizedSliderPosition: 0)
        app.switches["Mirror it"].switches.firstMatch.tap()
        sleep(2)
        shot("cu page picture")
        goBack()
        XCTAssert(app.navigationBars["Make it yours"].waitForExistence(timeout: 5))
        // Once it's at the top, another swipe would close Settings.
        for _ in 0..<5 where !(buttons.exists && buttons.isHittable) { scroll(up: true) }
        buttons.tap()
        XCTAssert(app.buttons["buttons-line"].waitForExistence(timeout: 5))
        shot("cu page Buttons")
        app.buttons["buttons-line"].tap()
        XCTAssert(app.buttons["buttons-line"].isSelected)
        goBack()
        goBack()
        app.buttons["Done"].tap()
        sleep(1)
        shot("cu grey and mirrored")
        openFirstCamera()
        sleep(1)
        shot("cu grey and mirrored, open")
        XCTAssertFalse(isColourful(colours()), "still in colour: \(colours())")
        app.terminate()
        app.launch()
        waitFor(self.camera(1), label: "Drive, Live")
        openSettings()
        app.buttons["Make it yours"].tap()
        XCTAssert(buttons.waitForExistence(timeout: 5))
        XCTAssert(buttons.label.contains("Outline") || buttons.staticTexts["Outline"].exists, "it wasn't kept")
        // And back as it was
        let reset = app.buttons["Put these back to how they were"]
        find(reset)
        reset.tap()
        app.buttons["Put them back"].tap()
        sleep(1)
        find(camera)
        camera.tap()
        find(app.buttons["Show it as it comes"])
        app.buttons["Show it as it comes"].tap()
        goBack()
        goBack()
        app.buttons["Done"].tap()
        openFirstCamera()
        sleep(1)
        XCTAssert(isColourful(colours()), "no colour: \(colours())")
    }

    private func choose(fromMenu name: String) {
        app.buttons["Arrange"].tap()
        let item = app.buttons[name]
        XCTAssert(item.waitForExistence(timeout: 5), name)
        sleep(1)
        item.tap()
    }

    func testEverythingElse() {
        signIn()
        // On every camera, and to one of them
        tap(app.buttons["Arrange"], until: app.buttons["Events on every camera"])
        sleep(1)
        shot("cu menu")
        app.buttons["Events on every camera"].tap()
        let events = app.buttons.matching(identifier: "everything")
        XCTAssert(events.firstMatch.waitForExistence(timeout: 20))
        sleep(6)
        shot("cu events")
        XCTAssertGreaterThan(events.count, 2)
        events.element(boundBy: 1).tap()
        XCTAssert(app.staticTexts["recorded-time"].waitForExistence(timeout: 15))
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
        // Kept, and come back to
        let kept = shownTime()
        app.buttons["Save this moment"].tap()
        sleep(1)
        shot("cu moment saved")
        // The day in a few seconds
        app.buttons.matching(NSPredicate(format: "label == 'Motion' OR label == 'Events'")).firstMatch.tap()
        let lapse = app.buttons["Time-lapse of the day"]
        XCTAssert(lapse.waitForExistence(timeout: 10))
        lapse.tap()
        XCTAssert(app.staticTexts["lapse-time"].waitForExistence(timeout: 40))
        sleep(10)
        shot("cu time-lapse")
        app.buttons["Save the video"].tap()
        allow()
        XCTAssert(app.staticTexts["Video saved to Photos"].waitForExistence(timeout: 30))
        app.buttons["Play from here"].tap()
        XCTAssert(app.staticTexts["recorded-time"].waitForExistence(timeout: 15))
        app.buttons["Back to all cameras"].tap()
        sleep(1)
        choose(fromMenu: "Saved moments")
        let moment = app.buttons["moment"].firstMatch
        XCTAssert(moment.waitForExistence(timeout: 5))
        sleep(1)
        shot("cu moments")
        moment.tap()
        XCTAssert(app.staticTexts["recorded-time"].waitForExistence(timeout: 15))
        sleep(2)
        XCTAssertLessThan(abs(shownTime() - kept), 25)
        app.buttons["Back to all cameras"].tap()
        sleep(1)
        choose(fromMenu: "Camera health")
        XCTAssert(app.navigationBars["Camera health"].waitForExistence(timeout: 5))
        sleep(8)
        shot("cu health")
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'pictures a second'")).firstMatch.exists
            || app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'pictures a second'")).firstMatch.exists)
        app.buttons["Done"].tap()
        sleep(1)
        choose(fromMenu: "Bedside")
        XCTAssert(app.staticTexts["bedside-time"].waitForExistence(timeout: 5))
        sleep(2)
        shot("cu bedside")
        sleep(8)
        shot("cu bedside, dim")
        app.staticTexts["bedside-time"].tap()
        XCTAssert(app.buttons["Close"].waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
        XCTAssert(camera(1).waitForExistence(timeout: 5))
        // Away for a few hours, as far as it knows
        app.terminate()
        app.launchArguments = ["-leftAt", "\(Date.now.timeIntervalSinceReferenceDate - 5 * 3600)"]
        app.launch()
        XCTAssert(app.buttons["away"].waitForExistence(timeout: 15))
        waitFor(app.buttons["away"], label: "[0-9]+ events? while you were away.*", 40)
        sleep(3)
        shot("cu away")
        // Only one camera counts, and its list opens with that one
        let whole = app.buttons["away"].label
        let one = ["Drive", "Garden", "Side gate", "Street"].first { whole.contains("\($0): ") } ?? "Drive"
        app.buttons["Choose which cameras count"].tap()
        XCTAssert(app.buttons["counts-\(one)"].waitForExistence(timeout: 5))
        XCTAssert(app.buttons["counts-Every camera"].isSelected)
        app.buttons["counts-\(one)"].tap()
        XCTAssert(app.buttons["counts-\(one)"].isSelected)
        XCTAssertFalse(app.buttons["counts-Every camera"].isSelected)
        sleep(1)
        shot("cu away cameras")
        app.buttons["Done"].tap()
        waitFor(app.buttons["away"], label: "[0-9]+ events? while you were away, \(one): [0-9]+", 40)
        sleep(1)
        shot("cu away, one camera")
        app.buttons["away"].tap()
        XCTAssert(app.buttons["which-camera"].waitForExistence(timeout: 10))
        XCTAssert(app.buttons["which-camera"].label.contains(one), app.buttons["which-camera"].label)
        XCTAssert(events.firstMatch.waitForExistence(timeout: 20))
        sleep(3)
        XCTAssert(events.allElementsBoundByIndex.prefix(4).allSatisfy { $0.label.contains(one) })
        // Another as well, from the list
        app.buttons["which-camera"].tap()
        let other = ["Drive", "Garden"].first { $0 != one }!
        let item = app.buttons.matching(NSPredicate(format: "label == %@", other)).firstMatch
        XCTAssert(item.waitForExistence(timeout: 5))
        sleep(1)
        shot("cu events menu")
        item.tap()
        // The menu stays for another, until something else is touched.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92)).tap()
        XCTAssert(item.waitForNonExistence(timeout: 5))
        XCTAssert(app.buttons["which-camera"].waitForExistence(timeout: 5))
        waitFor(app.buttons["which-camera"], label: "2 cameras", 10)
        sleep(1)
        shot("cu events of two")
        app.buttons["Done"].tap()
        XCTAssert(app.buttons["which-camera"].waitForNonExistence(timeout: 5))
        sleep(1)
        // Put away for now
        app.buttons["Dismiss"].tap()
        XCTAssert(app.buttons["away"].waitForNonExistence(timeout: 5))
        // And for good
        app.terminate()
        app.launch()
        XCTAssert(app.buttons["Choose which cameras count"].waitForExistence(timeout: 15))
        app.buttons["Choose which cameras count"].tap()
        let shows = app.switches["Show it on the main screen"]
        XCTAssert(shows.waitForExistence(timeout: 5))
        XCTAssert(app.buttons["counts-\(one)"].isSelected, "it wasn't kept")
        shows.switches.firstMatch.tap()
        XCTAssert(app.buttons["counts-\(one)"].waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssert(app.buttons["away"].waitForNonExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssert(camera(1).waitForExistence(timeout: 15))
        sleep(3)
        XCTAssertFalse(app.buttons["away"].exists, "it's still there")
        app.launchArguments = []
    }

    func testSliderStyles() {
        signIn()
        // Chosen in Settings
        openSettings()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Slider style'")).firstMatch
        for _ in 0..<8 where !(row.exists && row.isHittable) { app.swipeUp() }
        row.tap()
        XCTAssert(app.buttons["bar-drum"].waitForExistence(timeout: 5))
        XCTAssert(app.buttons["bar-drum"].isSelected)
        sleep(2)
        shot("sl a styles")
        app.swipeUp()
        sleep(1)
        shot("sl b more styles")
        app.buttons["bar-sky"].tap()
        XCTAssert(app.buttons["bar-sky"].isSelected)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssert(row.waitForExistence(timeout: 5))
        XCTAssert(row.label.contains("Sky"), row.label)
        app.buttons["Done"].tap()

        let bar = app.descendants(matching: .any)["timeline"].firstMatch
        for style in ["drum", "glassDrum", "dial", "lens", "liquid", "pulse", "filmstrip", "ribbon", "pills", "badges", "sky", "wave", "flat"] {
            app.terminate()
            app.launchArguments = ["-barStyle", style]
            app.launch()
            waitFor(camera(1), label: "Drive, Live")
            openFirstCamera()
            XCTAssert(bar.waitForExistence(timeout: 10))
            sleep(1)
            shot("sl \(style) live")
            checkButtons(["Take photo", "Record", "Replay the last 30 seconds"], "\(style) live")
            // The dial turns, and the others are dragged.
            let from = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)), before = bar.value as? String
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 60, dy: style == "dial" ? 30 : 0)), withVelocity: .default, thenHoldForDuration: 0.3)
            XCTAssert(app.buttons["Go live"].waitForExistence(timeout: 10), style)
            XCTAssertNotEqual(bar.value as? String, before, style)
            XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10), style)
            sleep(style == "filmstrip" ? 14 : 3)
            shot("sl \(style)")
            checkButtons(["Take photo", "Record", "Back 10 seconds", "Forward 10 seconds", "Previous motion", "Next motion", "Pause", "Go live", "day"], style)
            if ["dial", "lens"].contains(style) {
                app.buttons["Pause"].tap()
                XCTAssert(app.buttons["Play"].waitForExistence(timeout: 5))
                app.buttons["Play"].tap()
                XCUIDevice.shared.orientation = .landscapeLeft
                sleep(3)
                shot("sl \(style) sideways")
                XCUIDevice.shared.orientation = .portrait
                sleep(2)
                app.buttons["With other cameras"].tap()
                XCTAssert(app.buttons["Next on any camera"].waitForExistence(timeout: 10), style)
                sleep(4)
                shot("sl \(style) together")
                checkButtons(["Previous on any camera", "Back 10 seconds", "Pause", "Forward 10 seconds", "Next on any camera"], "\(style) together")
                continue // the next one starts the app again
            }
            app.buttons["Go live"].tap()
            app.buttons["Back to all cameras"].tap()
        }
        app.launchArguments = []
    }

    /// How many devices are in the pretend Tailscale account at the moment. Home always is.
    private func devicesOnTailscale() -> String {
        let done = expectation(description: "account")
        var body = ""
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:8099/open")!) { data, _, _ in
            body = String(decoding: data ?? Data(), as: UTF8.self)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        return body
    }

    private func waitForDevicesOnTailscale(_ count: String, _ why: String) {
        for _ in 0..<40 where devicesOnTailscale() != count { sleep(1) }
        XCTAssertEqual(devicesOnTailscale(), count, why)
    }

    func testTailscale() {
        signIn()
        waitForDevicesOnTailscale("1", "home isn't ready, or the app uses Tailscale without being asked")
        openSettings()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tailscale'")).firstMatch
        for _ in 0..<8 where !(row.exists && row.isHittable) { scroll() }
        row.tap()
        let use = app.switches["tailscale"].firstMatch
        XCTAssert(use.waitForExistence(timeout: 5))
        use.switches.firstMatch.exists ? use.switches.firstMatch.tap() : use.tap()
        let begin = app.buttons["Sign in to Tailscale"]
        XCTAssert(begin.waitForExistence(timeout: 30))
        shot("ts asked to sign in")
        begin.tap()
        // iOS asks first
        let go = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Continue"]
        if go.waitForExistence(timeout: 10) { go.tap() }
        // Opening the page is all it takes here, and then it goes away by itself.
        XCTAssert(app.staticTexts["Signed in"].waitForExistence(timeout: 40))
        XCTAssert(app.buttons["Sign out"].waitForExistence(timeout: 20))
        shot("ts signed in")
        app.navigationBars.buttons.firstMatch.tap()

        // An NVR that this Mac can't get to in any other way
        let add = app.buttons["Add a recorder"]
        for _ in 0..<6 where !(add.exists && add.isHittable) { scroll() }
        add.tap()
        app.buttons["Hikvision"].tap()
        XCTAssert(app.textFields["address"].waitForExistence(timeout: 5))
        type("Cabin", into: app.textFields["site-name"])
        type("192.168.77.10", into: app.textFields["address"])
        type("admin", into: app.textFields["user"])
        type("p@ss/w#rd:1", into: app.secureTextFields["password"])
        app.buttons["Connect"].tap()
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 10) { notNow.tap() }
        XCTAssert(app.staticTexts["Cabin"].waitForExistence(timeout: 40))
        waitFor(app.staticTexts["headline"], label: "All 8 live", 40)
        shot("ts both houses live")
        waitForDevicesOnTailscale("2", "it isn't in use")
        openSettings()
        for _ in 0..<8 where !(row.exists && row.isHittable) { scroll() }
        row.tap()
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Cabin' AND label ENDSWITH 'Reachable' AND NOT label CONTAINS 'Not'")).firstMatch
            .waitForExistence(timeout: 30))
        shot("ts reaches the NVR")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Done"].tap()
        waitFor(app.staticTexts["headline"], label: "All 8 live", 20)
        XCUIDevice.shared.press(.home)
        waitForDevicesOnTailscale("1", "it goes on running while the app isn't open")
        app.activate()
        waitFor(app.staticTexts["headline"], label: "All 8 live", 20)
        waitForDevicesOnTailscale("2", "it didn't start again")
    }

    func testFrigate() {
        signIn()
        func openSetup() {
            openSettings()
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frigate'")).firstMatch
            for _ in 0..<6 where !(row.exists && row.isHittable) { scroll() }
            row.tap()
            XCTAssert(app.textFields["frigate-address"].waitForExistence(timeout: 5))
        }
        openSetup()
        type("127.0.0.1:5051", into: app.textFields["frigate-address"])
        app.buttons["Connect"].tap()
        XCTAssert(app.staticTexts["This Frigate asks for a login. Enter its username and password."].waitForExistence(timeout: 10))
        type("viewer", into: app.textFields["frigate-user"])
        type("wrong", into: app.secureTextFields["frigate-password"])
        app.buttons["Connect"].tap()
        XCTAssert(app.staticTexts["Frigate didn’t accept that username and password."].waitForExistence(timeout: 10))
        type("frigate pass", into: app.secureTextFields["frigate-password"])
        app.buttons["Connect"].tap()
        let mine = app.buttons["frigate-model"]
        XCTAssert(mine.waitForExistence(timeout: 10))
        mine.tap()
        XCTAssert(app.buttons["Garden"].waitForExistence(timeout: 3))
        app.buttons["Garden"].tap()
        // Its other half is found by name
        XCTAssert(app.staticTexts["This camera now shows Frigate’s events instead of plain motion. The others stay as they are."].waitForExistence(timeout: 5))
        shot("fa setting up Frigate")
        app.navigationBars.buttons.firstMatch.tap()
        // iOS offers to save the password, over everything else
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 5) { notNow.tap() }
        let isSet = app.buttons["Frigate, Garden"]
        // It may have been pushed down, off the screen.
        for _ in 0..<4 where !isSet.waitForExistence(timeout: 3) { scroll() }
        XCTAssert(isSet.exists)
        app.buttons["Done"].tap()

        waitFor(camera(2), label: "Garden, Live.*Dog at .*|.*Dog at .*Garden, Live")
        _ = nvr("visit?on=1")
        waitFor(camera(2), label: ".*Person there now.*", 25)
        shot("fb someone's there")
        _ = nvr("visit?on=0")
        waitFor(camera(2), label: ".*Person at .*", 25)
        XCTAssertEqual(camera(1).label, "Drive, Live")

        // Who came last, played from the top of the wall
        let last = app.buttons["last-seen"]
        XCTAssert(last.label.hasPrefix("Person, Garden, "), last.label)
        last.tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["viewer-name"].label, "Garden")
        app.buttons["Back to all cameras"].tap()

        camera(2).tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        let seen = app.buttons.matching(identifier: "seen")
        XCTAssert(seen.firstMatch.waitForExistence(timeout: 10))
        sleep(2)
        shot("fc who came")
        XCTAssert(seen.element(boundBy: 0).label.hasPrefix("Person at "), seen.element(boundBy: 0).label)
        let dog = seen.element(boundBy: 1)
        XCTAssert(dog.label.hasPrefix("Dog at "), dog.label)
        let came = dog.label.split { !$0.isNumber }.compactMap { Int($0) }.suffix(2).reduce(0) { $0 * 60 + $1 } * 60
        dog.tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(2)
        shot("fd the dog, played back")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        // The label has no seconds, and playing began just before
        XCTAssertEqual(Double(shownTime() - came), 30, accuracy: 45)

        XCTAssertFalse(app.buttons["Motion"].exists)
        app.buttons["Events"].tap()
        let rows = app.buttons.matching(identifier: "motion")
        XCTAssert(rows.firstMatch.waitForExistence(timeout: 5))
        sleep(2)
        shot("fe the day's list")
        XCTAssert(rows.element(boundBy: 0).label.contains("Front doorstep"), rows.element(boundBy: 0).label)
        app.buttons["Vehicle"].tap()
        sleep(1)
        XCTAssertEqual(rows.count, 1)
        XCTAssert(rows.firstMatch.label.contains("Garden gate, Front doorstep, 4 minutes"), rows.firstMatch.label)
        rows.firstMatch.tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(2)
        let car = shownTime()
        // Skipping keeps to the kinds chosen, and there's no other vehicle.
        app.buttons["Events"].tap()
        XCTAssert(app.buttons["All"].waitForExistence(timeout: 5))
        app.buttons["All"].tap()
        app.buttons["Done"].tap()
        app.buttons["Next event"].tap()
        sleep(3)
        // From 70 minutes before the tests to 25
        XCTAssertEqual(Double(shownTime() - car), 2700, accuracy: 15)
        app.buttons["Back to all cameras"].tap()

        // People in another colour, and nothing at the top of the wall
        openSettings()
        choose(app.buttons["Pink person colour"])
        XCTAssert(app.buttons["Pink person colour"].isSelected)
        sleep(1)
        shot("ff people in pink")
        choose(app.switches["Latest event at the top"].switches.firstMatch)
        sleep(1)
        shot("fg main screen settings")
        app.buttons["Done"].tap()
        XCTAssert(last.waitForNonExistence(timeout: 5))
        shot("fh nothing at the top")
        camera(2).tap()
        XCTAssert(seen.firstMatch.waitForExistence(timeout: 10))
        seen.firstMatch.tap()
        XCTAssert(app.staticTexts["playing-motion"].waitForExistence(timeout: 15) || app.descendants(matching: .any)["playing-motion"].exists)
        XCTAssert(app.buttons["Zoom out"].exists)
        sleep(1)
        shot("fi a person in pink")
        app.buttons["Back to all cameras"].tap()

        openFirstCamera()
        sleep(3)
        XCTAssertFalse(seen.firstMatch.exists, "on a camera that Frigate doesn't watch")
        XCTAssert(app.buttons["Motion"].exists)
        XCTAssertFalse(app.buttons["Events"].exists)
        app.buttons["Back to all cameras"].tap()

        // It's remembered, and goes when told to
        app.terminate()
        app.launch()
        waitFor(camera(2), label: ".*Person at .*", 25)
        openSetup()
        app.buttons["Stop using Frigate"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        let isOff = app.buttons["Frigate, Off"]
        for _ in 0..<4 where !isOff.waitForExistence(timeout: 3) { scroll(up: true) }
        XCTAssert(isOff.exists)
        app.buttons["Done"].tap()
        waitFor(camera(2), label: "Garden, Live")
    }

    private func recorded(_ key: String) -> Any? {
        (try? JSONSerialization.jsonObject(with: Data(nvr("stats").utf8)) as? [String: Any])?[key]
    }

    /// One visit as a video of its own, from the list and while it's played back.
    func testSavingAVisit() {
        signIn()
        openFirstCamera()
        XCTAssertFalse(app.buttons["Save or send"].exists)
        app.buttons["Motion"].tap()
        let rows = app.buttons.matching(identifier: "motion")
        XCTAssert(rows.element(boundBy: 1).waitForExistence(timeout: 15))
        shot("ga the list")
        let row = rows.element(boundBy: 1).label
        let time = row.range(of: "\\d+:\\d\\d", options: .regularExpression).map { String(row[$0]) } ?? "no time"
        rows.element(boundBy: 1).tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        let save = app.buttons["Save or send"]
        XCTAssert(save.waitForExistence(timeout: 5))
        sleep(3)
        shot("gb a visit, played back")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        save.tap()
        let keep = app.buttons["Save to Photos"]
        XCTAssert(keep.waitForExistence(timeout: 60))
        XCTAssert(app.buttons["Send"].exists)
        sleep(2)
        shot("gc the visit")
        XCTAssert(app.navigationBars.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", ", \(time)")).firstMatch.exists, "not called \(time)")
        keep.tap()
        allow()
        XCTAssert(app.buttons["Saved"].waitForExistence(timeout: 15))
        app.buttons["Send"].tap()
        // iOS can take a while to open this. It's closed however this version does that.
        let close = first([app.buttons["header.closeButton"].firstMatch, app.buttons["Close"].firstMatch], 20)
        sleep(2)
        shot("gd sending")
        if let close { close.tap() } else { app.swipeDown(velocity: .fast) }
        sleep(1)
        let done = app.buttons["clip-done"]
        if done.waitForExistence(timeout: 10) { done.tap() }
        // It goes on from where it was
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
        XCTAssertGreaterThan(recorded("copies") as? Int ?? 0, 0)

        // From the list, given up on
        app.buttons["Motion"].tap()
        XCTAssert(rows.firstMatch.waitForExistence(timeout: 5))
        sleep(1)
        app.buttons.matching(identifier: "Save or send").allElementsBoundByIndex.first { $0.isHittable }?.tap()
        XCTAssert(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssert(done.waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
        app.buttons["Back to all cameras"].tap()
    }

    /// Several cameras at the same moment, then one of them alone.
    func testPlayingSeveralTogether() {
        signIn()
        openFirstCamera()
        XCTAssertFalse(app.buttons["With other cameras"].exists)
        dragBack(300)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(2)
        let before = shownTime()
        app.buttons["With other cameras"].tap()
        func tile(_ id: Int) -> XCUIElement { app.buttons["together-\(id)"] }
        func waitForAll(_ ids: [Int], _ timeout: TimeInterval = 20) {
            for id in ids {
                let isPlaying = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Playing'"), object: tile(id))
                XCTAssertEqual(XCTWaiter.wait(for: [isPlaying], timeout: timeout), .completed, "camera \(id): \(tile(id).exists ? String(describing: tile(id).value) : "missing")")
            }
        }
        waitForAll([1, 2, 3])
        XCTAssertFalse(tile(4).exists)
        sleep(3)
        shot("ha three together")
        XCTAssert(isGrey(colours()), "not the recordings: \(colours())")
        app.buttons["with-4"].tap()
        waitForAll([1, 2, 3, 4])
        sleep(3)
        shot("hb four together")
        for id in 1...3 { XCTAssertFalse(tile(id).frame.intersects(tile(id + 1).frame), "\(id) is over the next") }

        /// The time over all of them, in seconds.
        func time() -> Int {
            app.buttons["together-time"].label.split { !$0.isNumber }.compactMap { Int($0) }.suffix(3).reduce(0) { $0 * 60 + $1 }
        }
        XCTAssertEqual(Double(time() - before), 20, accuracy: 25)
        let from = time()
        sleep(5)
        XCTAssertEqual(Double(time() - from), 5.5, accuracy: 2.5)
        // Moving the timeline moves them all
        dragBack(100)
        waitForAll([1, 2, 3, 4])
        XCTAssertLessThan(time(), from - 300)
        app.buttons["Next on any camera"].tap()
        waitForAll([1, 2, 3, 4])
        sleep(4) // to when something moves
        shot("hc something moves")
        app.buttons["Pause"].tap()
        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 3))
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(3)
        shot("hd together, sideways")
        XCUIDevice.shared.orientation = .portrait
        app.buttons["Play"].tap()
        waitForAll([1, 2, 3, 4])

        // One of them alone, at the same moment, and back to live
        let moment = time()
        tile(3).tap()
        waitFor(app.staticTexts["viewer-name"], label: "Side gate")
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
        sleep(2)
        XCTAssertEqual(Double(shownTime() - moment), 5, accuracy: 10)
        shot("he one alone")
        // It remembers who was with it
        app.buttons["With other cameras"].tap()
        waitForAll([1, 2, 3, 4])
        app.buttons["with-2"].tap()
        XCTAssert(tile(2).waitForNonExistence(timeout: 3))
        app.buttons["Back to one camera"].tap()
        waitFor(app.staticTexts["viewer-name"], label: "Side gate")
        app.buttons["Go live"].tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        app.buttons["Back to all cameras"].tap()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
    }

    /// The recorder says how long it was talked to and what it heard, which is a
    /// note here: a simulated iPhone has nobody to listen to.
    private func talk(for time: TimeInterval, _ name: String, slowly: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons["Hold to talk"]
        XCTAssert(button.waitForExistence(timeout: 12), "no way to talk", file: file, line: line)
        shot("\(name) can be talked through")
        var heard: [String: Any] = [:]
        // When the Mac freezes for a second or two, what's said meanwhile comes all at
        // once and spills, even three times in a row. If the app sent it too fast, that
        // would happen every time.
        for _ in 0..<6 {
            _ = nvr("hush")
            if slowly { _ = nvr("ponder") }
            button.press(forDuration: time)
            // What's been said is still on its way for a moment, and for longer on a busy Mac.
            sleep(2)
            heard = recorded("talk") as! [String: Any]
            for _ in 0..<10 where heard["open"] as! Int != 0 || heard["seconds"] as! Double == 0 {
                sleep(1)
                heard = recorded("talk") as! [String: Any]
            }
            if heard["spilt"] as! Double == 0 { break }
            print("TEST some of what was said spilt: \(heard)")
        }
        XCTAssertEqual(heard["seconds"] as! Double, time, accuracy: 0.8, file: file, line: line)
        XCTAssertEqual(heard["tone"] as! Double, 440, accuracy: 20, file: file, line: line)
        XCTAssertEqual(heard["open"] as! Int, 0, "it must be put down again", file: file, line: line)
        // Then the camera is listened to, for the answer
        let isOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'On'"), object: app.buttons["Sound"])
        XCTAssertEqual(XCTWaiter.wait(for: [isOn], timeout: 30), .completed, file: file, line: line)
    }

    func testTalking() {
        signIn()
        openFirstCamera()
        sleep(3)
        XCTAssertFalse(app.buttons["Hold to talk"].exists, "this one has no speaker")
        app.buttons["Show Garden"].tap()
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        talk(for: 3, "ia Garden")
        app.buttons["Show Street"].tap() // in another code
        waitFor(app.staticTexts["viewer-name"], label: "Street")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        talk(for: 3, "ib Street")
        talk(for: 3, "id Street, slow to answer,", slowly: true)
        // Too short. It says so for only a few seconds, which a busy Mac can miss.
        let hint = app.staticTexts["Hold the button while you talk."]
        var wasSaid = false
        for _ in 0..<5 where !wasSaid {
            app.buttons["Hold to talk"].tap()
            wasSaid = hint.waitForExistence(timeout: 3)
        }
        XCTAssert(wasSaid)
        shot("ic too short")
        sleep(1)
        app.buttons["Back to all cameras"].tap()
    }

    func testShowingOneAfterAnother() {
        signIn()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        app.buttons["Arrange"].tap()
        XCTAssert(app.buttons["Show one after another"].waitForExistence(timeout: 3))
        shot("wj arrange menu")
        app.buttons["Show one after another"].tap()
        sleep(18)
        XCTAssertFalse(app.staticTexts["viewer-name"].exists) // only pictures
        shot("wk one after another")
        middle(app.windows.firstMatch).tap()
        waitFor(app.staticTexts["viewer-name"], label: "Garden|Side gate|Street")
        sleep(5) // the controls wait to be used
        let stay = app.buttons["Stay on this camera"], edge = app.windows.firstMatch.frame.maxX
        XCTAssertGreaterThan(stay.frame.maxX, edge - 30, "it must be in the same place for every camera")
        stay.tap()
        let name = app.staticTexts["viewer-name"].label
        sleep(12)
        XCTAssertEqual(app.staticTexts["viewer-name"].label, name)
        app.buttons["Back to all cameras"].tap()
    }

    // CI looks at what this leaves in Photos.
    func testRecording() {
        signIn()
        openFirstCamera()
        let time = app.descendants(matching: .any)["recording-time"]

        // Live
        app.buttons["Record"].tap()
        allow()
        XCTAssert(time.waitForExistence(timeout: 3))
        sleep(5)
        shot("h recording")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssert(app.buttons["Stop recording"].waitForNonExistence(timeout: 3))
        XCTAssert(time.exists, "it must show it's recording even without the buttons")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssert(app.buttons["Stop recording"].waitForExistence(timeout: 3))
        app.buttons["Stop recording"].tap()
        XCTAssert(app.staticTexts["Video saved to Photos"].waitForExistence(timeout: 10))
        shot("i saved")
        XCTAssertFalse(time.exists)
        // It says so for four seconds, which a busy Mac can miss. Once seen is enough:
        // it may be gone by a second look.
        var photoSaved = false
        for _ in 0..<3 where !photoSaved {
            app.buttons["Take photo"].tap()
            photoSaved = app.staticTexts["Photo saved to Photos"].waitForExistence(timeout: 10)
        }
        XCTAssert(photoSaved)

        // Played back
        dragBack(300)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(2)
        app.buttons["Record"].tap()
        sleep(4)
        shot("j recording playback")
        app.buttons["Stop recording"].tap()
        XCTAssert(app.staticTexts["Video saved to Photos"].waitForExistence(timeout: 10))

        // Pausing ends a recording, and skipping moves ten seconds
        app.buttons["Record"].tap()
        XCTAssert(time.waitForExistence(timeout: 3))
        sleep(2)
        app.buttons["Pause"].tap()
        XCTAssert(app.staticTexts["Video saved to Photos"].waitForExistence(timeout: 10))
        XCTAssertFalse(time.exists)
        let before = shownTime()
        app.buttons["Back 10 seconds"].tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        app.buttons["Pause"].tap()
        let back = shownTime()
        XCTAssertLessThan(back, before)
        app.buttons["Forward 10 seconds"].tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(shownTime(), back + 10)

        // H.265, ended by leaving the app
        app.buttons["Back to all cameras"].tap()
        waitFor(camera(4), label: "Street, Live")
        camera(4).tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        app.buttons["Record"].tap()
        sleep(4)
        XCUIDevice.shared.press(.home)
        sleep(3)
        app.activate()
        XCTAssert(app.buttons["Record"].waitForExistence(timeout: 5))
        XCTAssertFalse(time.exists)

        XCUIDevice.shared.orientation = .landscapeLeft
        dragBack(200)
        sleep(2)
        shot("k landscape")
        XCUIDevice.shared.orientation = .portrait
    }

    func testThemes() {
        signIn()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        shot("n large pictures")
        app.buttons["Smaller pictures"].tap()
        XCTAssert(app.buttons["Larger pictures"].waitForExistence(timeout: 3))
        sleep(1)
        shot("o small pictures")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shot("p sideways")
        XCUIDevice.shared.orientation = .portrait
        app.buttons["Larger pictures"].tap()

        for (letter, theme) in [("q", "Moonlight"), ("r", "Dusk"), ("s", "Street light"), ("t", "Harbour"), ("u", "Night vision")] {
            openSettings()
            XCTAssert(app.buttons[theme].waitForExistence(timeout: 5))
            app.buttons[theme].tap()
            sleep(1)
            if theme == "Dusk" { shot("v theme settings") }
            app.buttons["Done"].tap()
            openFirstCamera()
            dragBack(200)
            sleep(2)
            shot("\(letter) \(theme)")
            app.buttons["Back to all cameras"].tap()
        }
        shot("w themed wall")

        // The strip changes camera, and a replay ends up live again
        openFirstCamera()
        app.buttons["Show Street"].tap()
        waitFor(app.staticTexts["viewer-name"], label: "Street")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        shot("x strip")
        let asked = Date.now
        app.buttons["Replay the last 30 seconds"].tap()
        let tapped = Date.now
        XCTAssert(app.staticTexts["recorded-time"].waitForExistence(timeout: 5))
        sleep(2)
        XCTAssert(isGrey(colours()), "no replay: \(colours())")
        // A busy Mac can take long to tap it: that was somewhere between the two.
        let ago = playedAgo(), now = Date.now
        XCTAssertGreaterThan(ago, 30 + now.timeIntervalSince(tapped) - 5)
        XCTAssertLessThan(ago, 30 + now.timeIntervalSince(asked) + 5)
        app.buttons["Go live"].tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        app.buttons["Back to all cameras"].tap()

        openSettings()
        choose(app.switches["Match the app icon"].switches.firstMatch)
        sleep(2)
        shot("y icon changed")
        let ok = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["OK"]
        if ok.waitForExistence(timeout: 3) { ok.tap() }
        let black = app.buttons["Black"].firstMatch
        for _ in 0..<5 where !(black.exists && black.isHittable) { scroll(up: true) }
        black.tap()
        if ok.waitForExistence(timeout: 3) { ok.tap() }
        app.buttons["Done"].tap()
        waitFor(camera(1), label: "Drive, Live")
    }

    /// A recorder that's too busy to say what its cameras are called is asked again.
    func testNamesThatComeLate() {
        _ = nvr("shy")
        Self.isAfresh = true
        signIn() // which waits for a name
        waitFor(camera(2), label: "Garden, Live")
        waitFor(app.staticTexts["headline"], label: "All 4 live")
    }

    /// Something that's scrolled to in Settings.
    private func choose(_ element: XCUIElement) {
        for _ in 0..<6 where !(element.exists && element.isHittable) { scroll() }
        element.tap()
    }

    /// Taps on the playback bar, and slides on the second if that's not 0. XCTest is
    /// too slow between two gestures of its own, so this goes through what it's built on.
    private func tapThenSlide(_ points: CGFloat, on element: XCUIElement) {
        let place = CGPoint(x: element.frame.midX + 60, y: element.frame.midY - 10)
        func new(_ name: String) -> NSObject {
            (NSClassFromString(name) as! NSObject.Type).perform(NSSelectorFromString("alloc")).takeUnretainedValue() as! NSObject
        }
        func call<T>(_ object: NSObject, _ name: String, as _: T.Type) -> (T, Selector) {
            let selector = NSSelectorFromString(name)
            return (unsafeBitCast(object.method(for: selector), to: T.self), selector)
        }
        typealias Begin = @convention(c) (NSObject, Selector, CGPoint, Double) -> Unmanaged<NSObject>
        typealias Move = @convention(c) (NSObject, Selector, CGPoint, Double) -> Void
        typealias Lift = @convention(c) (NSObject, Selector, Double) -> Void
        typealias Named = @convention(c) (NSObject, Selector, NSString) -> Unmanaged<NSObject>
        typealias Send = @convention(c) (NSObject, Selector, UnsafeMutableRawPointer?) -> Bool
        func path(from start: Double, down: CGFloat) -> NSObject {
            let blank = new("XCPointerEventPath"), (begin, initial) = call(blank, "initForTouchAtPoint:offset:", as: Begin.self)
            let path = begin(blank, initial, place, start).takeUnretainedValue()
            let (move, moving) = call(path, "moveToPoint:atOffset:", as: Move.self), (lift, lifting) = call(path, "liftUpAtOffset:", as: Lift.self)
            var end = start + 0.06
            if down != 0 {
                for i in 1...20 { move(path, moving, CGPoint(x: place.x, y: place.y + down * CGFloat(i) / 20), start + 0.05 + Double(i) * 0.03) }
                end = start + 0.8
            }
            lift(path, lifting, end)
            return path
        }
        let blank = new("XCSynthesizedEventRecord"), (named, naming) = call(blank, "initWithName:", as: Named.self)
        let event = named(blank, naming, "tap and slide").takeUnretainedValue()
        for path in [path(from: 0, down: 0), path(from: 0.18, down: points)] { event.perform(NSSelectorFromString("addPointerEventPath:"), with: path) }
        let (send, sending) = call(event, "synthesizeWithError:", as: Send.self)
        XCTAssert(send(event, sending, nil))
    }

    /// Each way of zooming, and that it's gone once turned off.
    func testTappingAndSlidingOnThePlaybackBar() {
        signIn()
        openFirstCamera()
        let bar = app.descendants(matching: .any)["timeline"], out = app.buttons["Zoom out"]
        tapThenSlide(120, on: bar)
        XCTAssert(out.waitForExistence(timeout: 3), "down is in")
        sleep(1)
        shot("zf slid in")
        XCTAssert(app.staticTexts["Live, full quality"].exists)
        tapThenSlide(-170, on: bar)
        XCTAssert(out.waitForNonExistence(timeout: 3), "up is out")
        sleep(1)
        shot("zg slid out")
        bar.doubleTap()
        XCTAssert(out.waitForExistence(timeout: 3))
        bar.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        XCTAssert(out.waitForNonExistence(timeout: 3), "three are out")
        XCTAssert(app.staticTexts["Live, full quality"].exists)
        // Dragging is as it was
        dragBack(200)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
        XCTAssertEqual(playedAgo(), 50 * 60, accuracy: 10 * 60)
        app.buttons["Back to all cameras"].tap()

        openSettings()
        for name in ["Double tap to zoom in", "Triple tap to zoom out", "Double tap and slide"] { choose(app.switches[name].switches.firstMatch) }
        sleep(1)
        shot("zh playback bar settings")
        app.buttons["Done"].tap()
        openFirstCamera()
        bar.doubleTap()
        sleep(1)
        tapThenSlide(120, on: bar)
        sleep(1)
        XCTAssertFalse(out.exists, "they're all off")
    }

    /// Two taps look closer, and so does choosing something that happened.
    func testLookingCloselyAtThePlaybackBar() {
        signIn()
        openFirstCamera()
        let bar = app.descendants(matching: .any)["timeline"], out = app.buttons["Zoom out"]
        XCTAssertFalse(out.exists)
        bar.doubleTap()
        XCTAssert(out.waitForExistence(timeout: 3))
        XCTAssert(app.staticTexts["Live, full quality"].exists, "looking closer isn't going back")
        sleep(1)
        shot("za closer, live")
        out.tap() // two fingers do the same, but XCTest can't put two on something this low
        XCTAssert(out.waitForNonExistence(timeout: 3))

        app.buttons["Motion"].tap()
        let rows = app.buttons.matching(identifier: "motion")
        XCTAssert(rows.element(boundBy: 1).waitForExistence(timeout: 15))
        rows.element(boundBy: 1).tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        XCTAssert(out.waitForExistence(timeout: 3))
        sleep(1)
        shot("zb closer, from the list")
        // From further away again, the same one is just right of the middle.
        out.tap()
        XCTAssert(out.waitForNonExistence(timeout: 3))
        sleep(1)
        shot("zc as it was")
        bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).withOffset(CGVector(dx: 4, dy: 0)).tap()
        XCTAssert(out.waitForExistence(timeout: 5))
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(1)
        shot("zd closer, from the bar")
        // Closer still, a drag goes back only seconds
        let before = shownTime()
        dragBack(60)
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 10))
        XCTAssertLessThan(abs(shownTime() - before), 400)
        app.buttons["Go live"].tap()
        XCTAssert(out.waitForNonExistence(timeout: 3))
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
    }

    /// Thumbs never go quite straight down, so the swipe that closes a camera is
    /// partly the one that goes to the next.
    func testSwipingACameraAway() {
        signIn()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        for across in [0, -0.1, 0.1, -0.2, 0.2, -0.3, 0.3] {
            camera(2).tap() // has others on both sides
            XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5 - across / 2, dy: 0.3))
            from.press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5 + across / 2, dy: 0.62)),
                       withVelocity: .fast, thenHoldForDuration: 0)
            sleep(2)
            let back = app.buttons["Back to all cameras"]
            XCTAssertFalse(back.exists, "still open, or again, after a swipe \(across) across")
            if back.exists { back.tap() }
            XCTAssert(camera(2).waitForExistence(timeout: 5))
        }
    }

    /// An accent and a hint of it everywhere, on the wall and with one camera.
    func testColours() {
        signIn()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        func choose(_ button: String) {
            for _ in 0..<3 where !app.buttons[button].exists || !app.buttons[button].isHittable { scroll() }
            app.buttons[button].tap()
        }
        for (accent, hint) in [("Sky", "Hint"), ("Violet", "More"), ("Orange", "Strong")] {
            openSettings()
            choose("\(accent) accent")
            XCTAssert(app.buttons["\(accent) accent"].isSelected)
            choose(hint)
            sleep(1)
            shot("ca settings, \(accent)")
            app.buttons["Done"].tap()
            sleep(2)
            shot("cb wall, \(accent)")
            app.swipeUp()
            sleep(1)
            shot("cc under the glass, \(accent)")
            app.swipeDown()
            openFirstCamera()
            sleep(1)
            shot("cd one camera, \(accent)")
            app.buttons["Back to all cameras"].tap()
        }

        // It's still there next time, and can all be undone
        app.terminate()
        app.launch()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        openSettings()
        choose("Theme’s own accent")
        choose("Off")
        sleep(1)
        XCTAssertFalse(app.buttons["Orange accent"].isSelected)
        app.buttons["Done"].tap()
        waitFor(camera(1), label: "Drive, Live")
    }

    /// Someone else's Reolink recorder goes underneath, and can be taken away.
    func testReolink() {
        signIn()
        openSettings()
        let add = app.buttons["Add a recorder"]
        for _ in 0..<6 where !add.isHittable { scroll() }
        add.tap()
        XCTAssert(app.textFields["uid"].waitForExistence(timeout: 5))
        type("Parents", into: app.textFields["site-name"])
        type("9527 0000 FAKE 0009", into: app.textFields["uid"]) // nobody's
        type("p@ss/w#rd:1", into: app.secureTextFields["password"])
        shot("za add a recorder")
        let connect = app.buttons["Connect"]
        connect.tap()
        XCTAssert(app.buttons["Copy connection details"].waitForExistence(timeout: 40))
        shot("zb unknown uid")
        type("95270000FAKE0001", into: app.textFields["uid"])
        connect.tap()
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 8) { notNow.tap() }

        let porch = camera(1000), drive = camera(1001), garden = camera(1002)
        XCTAssert(app.staticTexts["Parents"].waitForExistence(timeout: 30))
        waitFor(app.staticTexts["headline"], label: "All 7 live", 30)
        app.buttons["Smaller pictures"].tap()
        sleep(1)
        shot("zc two houses")
        for _ in 0..<4 where !garden.isHittable { scroll() }
        waitFor(porch, label: "Porch & path, Live")
        waitFor(drive, label: "Drive, Live") // H.265
        waitFor(garden, label: "Back garden, Live") // has no small stream

        // Each house's cameras stay with it, until they're all together
        for _ in 0..<3 where !camera(4).isHittable { scroll(up: true) }
        XCTAssert(porch.isHittable, "the two have to be on the screen together")
        hold(porch, dragTo: middle(camera(4)))
        XCTAssert(app.staticTexts["To mix cameras from different recorders, choose All together in the menu at the top."].exists)
        XCTAssertGreaterThan(porch.frame.minY, camera(4).frame.maxY)

        // One house at a time
        app.buttons["Only Parents"].tap()
        waitFor(app.staticTexts["headline"], label: "All 3 live")
        XCTAssertFalse(camera(1).exists)
        shot("zca one house")
        // Without the names to choose from, every house is there
        let filter = app.switches["House filter at the bottom"]
        openSettings()
        choose(filter.switches.firstMatch)
        app.buttons["Done"].tap()
        waitFor(app.staticTexts["headline"], label: "All 7 live")
        XCTAssertFalse(app.buttons["All houses"].exists)
        shot("zcb no filter")
        openSettings()
        choose(filter.switches.firstMatch)
        app.buttons["Done"].tap()
        XCTAssert(app.buttons["Only Parents"].waitForExistence(timeout: 5))
        app.buttons["All houses"].tap()
        waitFor(app.staticTexts["headline"], label: "All 7 live")
        for _ in 0..<3 where !camera(1).isHittable { scroll(up: true) }
        func arrange(_ how: String) {
            app.buttons["Arrange"].tap()
            app.buttons[how].tap()
            sleep(1)
        }
        arrange("All together")
        let first = camera(1).frame
        hold(porch, dragTo: middle(camera(1)))
        isAt(porch, first)
        XCTAssertEqual(order([1, 2, 3, 4, 1000, 1001, 1002]), [1000, 1, 2, 3, 4, 1001, 1002])
        waitFor(porch, label: "Parents, Porch & path, Live")
        shot("wl all together")
        app.buttons["Arrange"].tap()
        sleep(1)
        shot("wm arrange menu, two houses")
        app.buttons["By recorder"].tap()
        sleep(1)
        XCTAssertGreaterThan(porch.frame.minY, camera(4).frame.maxY)
        arrange("All together")
        XCTAssertEqual(order([1, 2, 3, 4, 1000, 1001, 1002]), [1000, 1, 2, 3, 4, 1001, 1002])
        arrange("By recorder")
        for _ in 0..<4 where !porch.isHittable { scroll() }

        porch.tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 15))
        XCTAssert(app.buttons["Sound"].waitForExistence(timeout: 5))
        XCTAssert(isColourful(colours()), "no live picture: \(colours())")
        XCTAssert(app.descendants(matching: .any)["timeline"].exists)
        // The strip opens at the camera being watched
        XCTAssert(app.buttons["Show Porch & path"].isHittable)
        app.buttons["Take photo"].tap()
        let photoSaved = app.staticTexts["Photo saved to Photos"]
        if !photoSaved.waitForExistence(timeout: 3) { // iOS asks the first time
            allow()
            XCTAssert(photoSaved.waitForExistence(timeout: 10))
        }
        app.buttons["Record"].tap()
        sleep(4)
        shot("zd reolink full screen")
        app.buttons["Stop recording"].tap()
        XCTAssert(app.staticTexts["Video saved to Photos"].waitForExistence(timeout: 10))
        talk(for: 3, "zdd Porch")
        app.buttons["Show Porch & path"].swipeLeft()
        sleep(1)
        app.buttons["Show Back garden"].tap()
        waitFor(app.staticTexts["viewer-name"], label: "Back garden")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 15))
        app.buttons["Back to all cameras"].tap()

        // Leaving and coming back, then opening afresh
        XCUIDevice.shared.press(.home)
        sleep(3)
        app.activate()
        waitFor(porch, label: "Porch & path, Live", 20)
        app.terminate()
        app.launch()
        waitFor(app.staticTexts["headline"], label: "All 7 live", 30)
        app.buttons["Larger pictures"].tap()

        // A second one, which won't send its cameras over one connection
        openSettings()
        for _ in 0..<8 where !add.isHittable { scroll() }
        add.tap()
        XCTAssert(app.textFields["uid"].waitForExistence(timeout: 5))
        type("In-laws", into: app.textFields["site-name"])
        type("95270000FAKE0006", into: app.textFields["uid"])
        type("p@ss/w#rd:1", into: app.secureTextFields["password"])
        connect.tap()
        if notNow.waitForExistence(timeout: 8) { notNow.tap() }
        XCTAssert(notNow.waitForNonExistence(timeout: 5))
        waitFor(app.staticTexts["headline"], label: "All 10 live", 40)
        sleep(1) // taps are ignored while that question fades away
        app.buttons["Smaller pictures"].tap()
        sleep(1)
        for _ in 0..<4 where !camera(2002).isHittable { scroll() }
        shot("zf three houses")
        waitFor(camera(2002), label: "Back garden, Live")
        app.buttons["Larger pictures"].tap()
        app.terminate()
        app.launch()
        waitFor(app.staticTexts["headline"], label: "All 10 live", 20)

        openSettings()
        for house in ["In-laws", "Parents"] {
            for _ in 0..<8 where !add.isHittable { scroll() }
            shot("ze settings \(house)")
            app.buttons.matching(identifier: "Remove NVR from this phone").allElementsBoundByIndex.last!.tap()
            app.buttons["Remove NVR"].tap()
            XCTAssert(app.buttons["Remove NVR"].waitForNonExistence(timeout: 5))
        }
        app.buttons["Done"].tap()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        XCTAssertFalse(porch.exists)
        XCTAssert(nvr("stats").contains("\"reolink\":{\"wrong\":0"), nvr("stats"))
    }

    /// The cameras on an EZVIZ account go underneath too.
    func testEzviz() {
        signIn()
        openSettings()
        let add = app.buttons["Add a recorder"]
        for _ in 0..<6 where !add.isHittable { scroll() }
        add.tap()
        app.buttons["EZVIZ"].tap()
        type("Villa", into: app.textFields["site-name"])
        type("new@example.com", into: app.textFields["user"])
        type("wrong", into: app.secureTextFields["password"])
        shot("ea add ezviz")
        app.buttons["Connect"].tap()
        XCTAssert(app.staticTexts["EZVIZ didn’t accept that email or phone number and password."].waitForExistence(timeout: 15))
        shot("eb wrong password")
        type("p@ss/w#rd:1", into: app.secureTextFields["password"])
        app.buttons["Connect"].tap()

        // It sends a code to check who it is
        let code = app.textFields["ezviz-code"], shed = app.textFields["code-Shed"], notNow = app.buttons["Not Now"]
        XCTAssert(code.waitForExistence(timeout: 15))
        if notNow.waitForExistence(timeout: 5) { notNow.tap() }
        type("1234", into: code)
        shot("ec code from ezviz")
        app.buttons["Continue"].tap()
        // It tells one camera's verification code, but not the other's
        XCTAssert(shed.waitForExistence(timeout: 15))
        XCTAssertEqual(app.textFields["code-Garage"].value as? String, "ABCDEF")
        type("QWERTY", into: shed)
        shot("ed verification codes")
        app.buttons["Continue"].tap()
        if notNow.waitForExistence(timeout: 5) { notNow.tap() }

        // Four at home and three of these. One is offline, and the doorbell sleeps.
        let hall = camera(1000), garage = camera(1001), loft = camera(1003), doorbell = camera(1004)
        XCTAssert(app.staticTexts["Villa"].waitForExistence(timeout: 10))
        waitFor(app.staticTexts["headline"], label: "7 of 8 live", 30)
        sleep(1)
        for _ in 0..<6 where !doorbell.isHittable { scroll() }
        waitFor(doorbell, label: "Doorbell, Tap to watch")
        waitFor(loft, label: "Loft, Offline")
        shot("ee ezviz cameras")
        XCTAssertEqual(ezviz("woken"), 0, "the doorbell was woken for nothing")
        doorbell.tap()
        let isSharp = app.staticTexts["Live, full quality"], back = app.buttons["Back to all cameras"]
        XCTAssert(isSharp.waitForExistence(timeout: 20))
        XCTAssert(isColourful(colours()), "no live picture: \(colours())")
        shot("ef doorbell")
        back.tap()
        waitFor(doorbell, label: "Doorbell, Tap to watch")
        XCTAssertEqual(ezviz("woken"), 1)
        for _ in 0..<4 where !loft.isHittable { scroll(up: true) }
        loft.tap()
        XCTAssert(app.staticTexts["live-problem"].waitForExistence(timeout: 20))
        shot("eg offline")
        back.tap()

        // What's on its card
        for _ in 0..<4 where !hall.isHittable { scroll(up: true) }
        waitFor(hall, label: "Hall, Live")
        hall.tap()
        XCTAssert(isSharp.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Talk"].exists)
        dragBack(200)
        print("EZVIZ playing after \(wait()) s")
        XCTAssertEqual(playedAgo(), 50 * 60, accuracy: 25 * 60)
        sleep(1)
        shot("eh ezviz recording")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        back.tap()

        // It's all still there the next time, without signing in again
        let logins = ezviz("logins")
        app.terminate()
        app.launch()
        waitFor(app.staticTexts["headline"], label: "7 of 8 live", 30)
        XCTAssertEqual(ezviz("logins"), logins)

        // A wrong code, and the right one again
        func change(_ code: String) {
            openSettings()
            let codes = app.buttons["Verification codes"]
            XCTAssert(app.staticTexts["Settings"].waitForExistence(timeout: 5))
            for _ in 0..<8 where !codes.isHittable { scroll() }
            codes.tap()
            let field = app.textFields["code-Garage"]
            XCTAssert(field.waitForExistence(timeout: 5))
            // Its text is at the right, and deleting begins where it's tapped.
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + code)
            let isTyped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", code), object: field)
            XCTAssertEqual(XCTWaiter.wait(for: [isTyped], timeout: 10), .completed, "\(field.value ?? "nothing")")
            shot("ei codes \(code)")
            app.buttons["Save"].tap()
            let done = app.buttons["Done"]
            XCTAssert(done.waitForExistence(timeout: 5))
            done.tap()
            for _ in 0..<6 where !garage.isHittable { scroll() }
        }
        change("WRONG1")
        waitFor(garage, label: "Garage, Wrong code")
        change("ABCDEF")
        waitFor(garage, label: "Garage, Live")

        openSettings()
        let remove = app.buttons["Remove EZVIZ from this phone"]
        XCTAssert(app.staticTexts["Settings"].waitForExistence(timeout: 5))
        for _ in 0..<8 where !remove.isHittable { scroll() }
        remove.tap()
        app.buttons["Remove EZVIZ"].tap()
        XCTAssert(app.buttons["Remove EZVIZ"].waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
        XCTAssertEqual(ezviz("wrong"), 1)
    }

    private func ezviz(_ what: String) -> Int? { (try? JSONSerialization.jsonObject(with: Data(nvr("ezviz/stats").utf8)) as? [String: Int])?[what] }

    func testReolinkPlayback() {
        signIn()
        openSettings()
        let add = app.buttons["Add a recorder"]
        for _ in 0..<6 where !add.isHittable { scroll() }
        add.tap()
        XCTAssert(app.textFields["uid"].waitForExistence(timeout: 5))
        type("Parents", into: app.textFields["site-name"])
        type("95270000FAKE0001", into: app.textFields["uid"])
        type("p@ss/w#rd:1", into: app.secureTextFields["password"])
        app.buttons["Connect"].tap()
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 8) { notNow.tap() }
        waitFor(app.staticTexts["headline"], label: "All 7 live", 30)
        sleep(1)
        let porch = camera(1000)
        for _ in 0..<6 where !porch.isHittable { scroll() }
        porch.tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 15))

        // Something that moved
        app.buttons["Motion"].tap()
        let motion = app.buttons.matching(identifier: "motion")
        XCTAssert(app.buttons["Person"].waitForExistence(timeout: 15))
        if notNow.waitForExistence(timeout: 2) { // its offer came late
            notNow.tap()
            XCTAssert(notNow.waitForNonExistence(timeout: 5))
        }
        sleep(1)
        shot("na what moved")
        let row = app.scrollViews["kinds"], removal = row.buttons["Object removal"], crossing = row.buttons["Line crossing"]
        // By the names, because the row begins well above them
        func drag(from: Double, to: Double) {
            row.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.8)).press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.8)))
        }
        // There's no telling if one can be tapped that's out of sight.
        let screen = app.frame
        let person = row.buttons["Person"], vehicle = row.buttons["Vehicle"]
        func bring(_ kind: XCUIElement) {
            for _ in 0..<8 where !screen.contains(kind.frame) {
                if kind.frame.midX > screen.midX { drag(from: 0.7, to: 0.3) } else { drag(from: 0.3, to: 0.7) }
            }
        }
        bring(person)
        person.tap()
        sleep(1)
        shot("nb people only")
        XCTAssert(motion.firstMatch.label.lowercased().contains("person"), motion.firstMatch.label)
        // Two kinds together, then only one, from the far end of the row
        bring(vehicle)
        vehicle.tap()
        waitFor(motion.element(boundBy: 0), label: ".*(erson|ehicle).*")
        bring(person)
        person.tap()
        bring(vehicle)
        vehicle.tap()
        for _ in 0..<5 where !screen.contains(removal.frame) { drag(from: 0.85, to: 0.15) }
        XCTAssert(removal.isHittable)
        shot("nba more kinds")
        for _ in 0..<5 where !screen.contains(crossing.frame) { drag(from: 0.15, to: 0.85) }
        crossing.tap()
        sleep(1)
        shot("nbb line crossing")
        XCTAssert(motion.firstMatch.label.contains("Line crossing"), motion.firstMatch.label)
        motion.firstMatch.tap()
        let time = app.staticTexts["recorded-time"], pause = app.buttons["Pause"]
        XCTAssert(time.waitForExistence(timeout: 5))
        XCTAssertLessThan(wait(), 5)
        sleep(1)
        shot("nc reolink recording")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        let first = time.label
        sleep(3)
        XCTAssertNotEqual(time.label, first, "the time must move on")

        // The timeline, then the motion before that. The first was up to an hour ago.
        app.buttons["Zoom out"].tap()
        XCTAssert(app.buttons["Zoom out"].waitForNonExistence(timeout: 3))
        sleep(1)
        let crossed = playedAgo()
        dragBack(200)
        print("Reolink playing after \(wait()) s")
        XCTAssert(pause.exists)
        XCTAssertEqual(playedAgo(), crossed + 50 * 60, accuracy: 10 * 60)
        app.buttons["Previous motion"].tap()
        XCTAssertLessThan(wait(), 5)
        sleep(1)
        shot("nd motion before")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        pause.tap()
        let play = app.buttons["Play"]
        XCTAssert(play.waitForExistence(timeout: 3))
        sleep(1)
        play.tap()
        XCTAssert(pause.waitForExistence(timeout: 5))
        XCTAssertLessThan(wait(), 5)

        app.buttons["Go live"].tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 15))
        app.buttons["Back to all cameras"].tap()
        waitFor(app.staticTexts["headline"], label: "All 7 live", 20)

        // The other tests have only the first recorder
        openSettings()
        for _ in 0..<8 where !add.isHittable { scroll() }
        app.buttons.matching(identifier: "Remove NVR from this phone").allElementsBoundByIndex.last!.tap()
        app.buttons["Remove NVR"].tap()
        XCTAssert(app.buttons["Remove NVR"].waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        waitFor(app.staticTexts["headline"], label: "All 4 live")
    }

    private let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    /// Waits for one of several things on the Home Screen, whose names vary with iOS.
    private func first(_ found: [XCUIElement], _ timeout: TimeInterval = 6) -> XCUIElement? {
        let end = Date.now + timeout
        repeat {
            if let element = found.first(where: { $0.exists && $0.isHittable }) { return element }
            usleep(200_000)
        } while Date.now < end
        return nil
    }

    func testWidgets() {
        signIn()
        waitFor(app.staticTexts["headline"], label: "All 4 live", 20)
        XCUIDevice.shared.press(.home)
        sleep(3)

        // Straight to a camera from the app's icon
        let icon = home.icons["Cameras"].firstMatch
        XCTAssert(icon.waitForExistence(timeout: 5))
        var garden: XCUIElement?
        for (i, time) in [1.5, 1, 1.5, 2].enumerated() where garden == nil {
            // On a slow Mac it can count as a tap, which opens the app, or as so long that
            // the icons can be moved. This ends either.
            if i > 0 {
                XCUIDevice.shared.press(.home)
                sleep(3)
            }
            icon.press(forDuration: time)
            garden = first([home.buttons["Garden"], home.staticTexts["Garden"]])
        }
        shot("wa held icon")
        XCTAssertNotNil(garden)
        garden?.tap()
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        XCUIDevice.shared.press(.home)
        sleep(2)

        // A widget, as a person would add it
        home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).press(forDuration: 2)
        first([home.buttons["Edit"]])?.tap()
        first([home.buttons["Add Widget"], home.buttons["Add widget"]])?.tap()
        let search = home.searchFields.firstMatch
        XCTAssert(search.waitForExistence(timeout: 8))
        shot("wb widgets")
        search.tap()
        search.typeText("Cameras")
        sleep(2)
        shot("wc found")
        first([home.cells["Cameras"], home.collectionViews.cells.containing(.staticText, identifier: "Cameras").firstMatch,
               home.staticTexts["Cameras"].firstMatch])?.tap()
        sleep(3)
        shot("wd one camera")
        home.swipeLeft()
        sleep(1)
        shot("we wider")
        home.swipeLeft()
        home.swipeLeft()
        sleep(1)
        shot("wf several cameras")
        first([home.buttons[" Add Widget"], home.buttons["Add Widget"]])?.tap()
        sleep(1)
        first([home.buttons["Done"]])?.tap()
        sleep(12)
        shot("wg on the home screen")
        // A widget's own parts count as covered, so tap where it is.
        let drive = home.icons.containing(.staticText, identifier: "Drive").staticTexts["Drive"].firstMatch
        XCTAssert(drive.waitForExistence(timeout: 10), home.debugDescription)
        drive.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        waitFor(app.staticTexts["viewer-name"], label: "Drive")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 15))
    }

    // It locks the app.
    func testUnlocking() {
        signIn()
        _ = nvr("face?on=1")
        openSettings()
        let toggle = app.switches["Ask for Face ID"]
        func findToggle() {
            for _ in 0..<6 where !(toggle.exists && toggle.isHittable) { scroll() }
            XCTAssert(toggle.waitForExistence(timeout: 5))
        }
        findToggle()
        shot("l settings")
        toggle.switches.firstMatch.tap()
        allow()
        let isOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [isOn], timeout: 60), .completed)
        app.buttons["Done"].tap()

        // Nothing to see until the right face turns up
        _ = nvr("face?on=0")
        sleep(15) // one already on its way has taken 11 s to turn up on a busy Mac
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        sleep(3)
        shot("m locked")
        XCTAssertFalse(camera(1).exists)
        _ = nvr("face?on=1")
        waitFor(camera(1), label: "Drive, Live", 60)

        app.terminate()
        app.launch()
        waitFor(camera(1), label: "Drive, Live", 60)

        openSettings()
        findToggle()
        toggle.switches.firstMatch.tap()
        let isOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [isOff], timeout: 60), .completed)
    }

    func testPlayback() {
        signIn()
        camera(1).tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        sleep(1)
        shot("a timeline")

        // An hour and a quarter back
        dragBack(300)
        let time = app.staticTexts["recorded-time"]
        XCTAssert(time.waitForExistence(timeout: 5))
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(2)
        shot("b playing back")
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        XCTAssertFalse(app.staticTexts["Live, full quality"].exists)
        XCTAssertEqual(playedAgo(), 75 * 60, accuracy: 10 * 60)
        let first = time.label
        sleep(3)
        XCTAssertNotEqual(time.label, first, "the time must move on")

        app.buttons["Pause"].tap()
        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 3))
        let paused = time.label
        sleep(2)
        XCTAssertEqual(time.label, paused)
        app.buttons["Play"].tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))

        // Into the hour with nothing recorded: it moves on to the next footage
        dragBack(300)
        sleep(3)
        shot("c after a gap")
        XCTAssert(isGrey(colours()), "no recording after the gap: \(colours())")
        XCTAssertGreaterThan(playedAgo(), 2 * 3600 - 10)
        XCTAssertLessThan(playedAgo(), 2 * 3600 + 25 * 60)

        // The next camera, at the same moment
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)))
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        sleep(3)
        shot("d other camera")
        XCTAssert(time.exists)
        XCTAssert(isGrey(colours()), "no recording on the next camera: \(colours())")

        // A chosen day
        app.buttons["day"].tap()
        XCTAssert(app.navigationBars["Go to"].waitForExistence(timeout: 5))
        sleep(1)
        shot("e choose a day")
        app.navigationBars["Go to"].buttons["Play"].tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))

        // Flicking far back, then live again
        let timeline = app.descendants(matching: .any)["timeline"]
        timeline.swipeRight(velocity: .fast)
        sleep(4)
        shot("f after a flick")
        app.buttons["Go live"].tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        sleep(1)
        XCTAssert(isColourful(colours()), "not live again: \(colours())")
        shot("g live again")
        XCTAssert(nvr("stats").contains("\"wrong\":0"), nvr("stats"))
    }

    /// Seconds until a recording is playing: up to the last look that found it
    /// wasn't, as one look can take a busy Mac longer than the app takes.
    private func wait() -> Double {
        let began = Date.now
        let photo = app.buttons["Take photo"]
        var waited = 0.0
        while waited < 20 {
            let now = Date.now.timeIntervalSince(began)
            if photo.isEnabled { break }
            waited = now
            usleep(50_000)
        }
        return waited
    }

    /// How soon playback starts when the NVR takes its time.
    func testSlowPlayback() {
        signIn()
        _ = nvr("slow?on=1")
        defer { _ = nvr("slow?on=0") }
        camera(1).tap()
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        sleep(8)

        dragBack(100)
        let release = wait()
        sleep(3)
        XCTAssert(isGrey(colours()), "not the recording: \(colours())")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)))
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        let swipe = wait()
        XCTAssertLessThan(playedAgo(), 3600, "not the same moment on the next camera")
        sleep(2)
        XCTAssert(isGrey(colours()), "no recording on the next camera: \(colours())")
        shot(String(format: "h slow NVR, release %.1f, swipe %.1f", release, swipe))
        XCTAssertLessThan(release, 1.5, "after letting go")
        XCTAssertLessThan(swipe, 2.5, "on the next camera")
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
        tap(app.buttons["Connect"], until: camera(1))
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
        if !app.staticTexts["viewer-name"].waitForExistence(timeout: 5), notNow.exists { // its offer came late
            notNow.tap()
            XCTAssert(notNow.waitForNonExistence(timeout: 5))
            camera(1).tap()
        }
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        shot("3 full screen")
        XCTAssert(isColourful(colours()), "no live picture on screen: \(colours())")
        app.swipeLeft()
        if notNow.waitForExistence(timeout: 3) { // later still, and in the way of the swipe
            notNow.tap()
            XCTAssert(notNow.waitForNonExistence(timeout: 5))
            if app.staticTexts["viewer-name"].label == "Drive" { app.swipeLeft() }
        }
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
        XCTAssert(app.staticTexts["Live, full quality"].waitForExistence(timeout: 10))
        shot("4 next camera")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        sleep(1)
        shot("5 zoomed")
        app.swipeLeft() // moves around the picture, not to the next camera
        waitFor(app.staticTexts["viewer-name"], label: "Garden")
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
        waitFor(camera(1), label: "Drive, \\d+s ago", 20)
        waitFor(camera(4), label: "Street, Live", 5) // XCTest looks about once a second
        shot("7 frozen")
        _ = nvr("freeze?id=102&on=0")
        waitFor(camera(1), label: "Drive, Live", 20)

        // Leaving and coming back
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        waitFor(camera(1), label: "Drive, Live", 30)
        waitFor(camera(2), label: "Garden, Live", 30)

        // Opening afresh: the login is remembered, and stills come first
        app.terminate()
        app.launch()
        for id in 1...4 { waitFor(camera(id), label: ".*, Live") }

        openSettings()
        shot("8 settings")
        app.buttons["Done"].tap()
        XCTAssert(nvr("stats").contains("\"wrong\":1"), "\(nvr("stats"))")
    }
}
