import XCTest

/// Runs the real app against the real host on this Mac. scripts/ios-e2e.sh sets both up.
final class UITests: XCTestCase {
    let app = XCUIApplication()
    func shot(_ n: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a) }

    func testCheckAndReply() throws {
        continueAfterFailure = false
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DENREACH_LINK"])
        app.launchArguments = ["-transport", ProcessInfo.processInfo.environment["DENREACH_TRANSPORT"] ?? "auto"]
        app.launch()
        shot("1 welcome")
        XCUIDevice.shared.system.open(URL(string: link)!)
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if board.buttons["Open"].waitForExistence(timeout: 5) { board.buttons["Open"].tap() }
        XCTAssert(app.buttons["Pair"].waitForExistence(timeout: 15)); shot("2 confirm")
        app.buttons["Pair"].tap()
        for b in ["Allow", "OK"] where board.buttons[b].waitForExistence(timeout: 3) { board.buttons[b].tap(); break }
        XCTAssert(app.staticTexts["Ready"].waitForExistence(timeout: 30)); sleep(3); shot("3 home")

        let window = app.buttons.containing(NSPredicate(format: "label CONTAINS 'note.txt'")).firstMatch
        XCTAssert(window.waitForExistence(timeout: 10))
        let began = Date(); window.tap()
        XCTAssert(app.buttons["Keyboard"].waitForExistence(timeout: 10))
        let opening = app.staticTexts["Opening note.txt…"]
        var gone = opening.waitForNonExistence(timeout: 40)
        // What a person would do. Printed, so it can't pass unnoticed.
        if app.buttons["Try again"].exists { print("MEASURE first open failed, trying again"); shot("3a problem"); app.buttons["Try again"].tap(); sleep(1); gone = opening.waitForNonExistence(timeout: 40) && !app.buttons["Try again"].exists }
        for t in ["webrtc", "direct"] { let e = app.descendants(matching: .any)["stream-" + t]; if e.exists { print("MEASURE stream uses \(t): \(e.value ?? "")") } }
        shot("3b opening"); XCTAssert(gone && !app.buttons["Try again"].exists); print("MEASURE simulator window tap to picture \(Date().timeIntervalSince(began)) s")
        sleep(2); shot("4 window")

        // Tap low in the window, then type with the keyboard open.
        let canvas = app.otherElements.containing(NSPredicate(format: "label CONTAINS 'on your Mac'")).firstMatch
        let area = canvas.exists ? canvas : app.windows.firstMatch
        area.coordinate(withNormalizedOffset: .init(dx: 0.4, dy: 0.25)).tap()
        sleep(1); app.buttons["Keyboard"].tap()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 5)); sleep(1); shot("5 keyboard")
        app.typeText("typed from the phone"); sleep(1); shot("6 typed")
        app.buttons["hide-keys"].tap()

        app.buttons["Read"].tap(); sleep(3); shot("7 read")
        let text = app.textViews.firstMatch
        XCTAssert(text.waitForExistence(timeout: 5))
        for t in app.textViews.allElementsBoundByIndex { print("MEASURE text view '\(t.identifier)' has \((t.value as? String ?? "").count) characters") }
        let read = app.textViews["reader"]
        XCTAssert((read.value as? String ?? "").localizedCaseInsensitiveContains("typed from the phone"), "the Mac has the text: \(read.value ?? "")")
        app.buttons["Window"].tap()

        app.buttons["More"].tap(); sleep(1); shot("8 menu")
        app.buttons["Overview"].tap(); sleep(1); shot("9 overview")
        // The iPad's Dock rail has macOS's own app called Apps as well.
        app.buttons["bar-Apps"].firstMatch.tap(); sleep(2); shot("10 apps"); app.buttons["Done"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft; sleep(2); shot("11 landscape"); XCUIDevice.shared.orientation = .portrait; sleep(1)

        app.buttons["Keyboard"].tap()
        let compose = app.buttons["Compose"].firstMatch
        let there = compose.waitForExistence(timeout: 10); if !there { shot("11b no keyboard"); print(app.debugDescription) }
        XCTAssert(there, "the key row is showing"); compose.tap()
        let box = app.textViews["composer"]; XCTAssert(box.waitForExistence(timeout: 5)); box.typeText("A considered reply"); shot("12 compose")
        app.buttons["Insert"].tap()
        XCTAssert(app.buttons["Press Return on the Mac"].waitForExistence(timeout: 10)); shot("13 inserted")
        app.buttons["Look first"].tap(); sleep(1)

        XCUIDevice.shared.press(.home); sleep(2); app.activate()
        XCTAssert(app.buttons["Keyboard"].waitForExistence(timeout: 20), "comes back to the same window"); sleep(3); shot("14 resumed")
        app.buttons["More"].tap(); app.buttons["Disconnect"].tap()
        XCTAssert(app.buttons["Files"].waitForExistence(timeout: 10)); app.buttons["Files"].tap()
        let file = app.buttons.containing(NSPredicate(format: "label CONTAINS 'export.txt'")).firstMatch
        XCTAssert(file.waitForExistence(timeout: 10)); shot("15 files"); file.tap(); sleep(3); shot("16 preview")
    }
}
