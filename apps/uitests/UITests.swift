import Vision
import XCTest

/// Runs the real app against the real host on this Mac. scripts/ios-e2e.sh sets both up.
final class UITests: XCTestCase {
    let app = XCUIApplication()
    func shot(_ n: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a) }
    /// A CI Mac can take many seconds to draw the next screen.
    func tap(_ e: XCUIElement, line: UInt = #line) {
        let there = e.waitForExistence(timeout: 30)
        if !there { shot("missing"); print("MEASURE app state \(app.state.rawValue) when something was missing (4 is running)") }
        XCTAssert(there, "\(e) should be there", line: line); e.tap()
    }

    /// Waits for words to be visible on the screen itself. Quick Look draws from another process, so only the picture can prove it.
    func see(_ words: String, within s: Double) -> Bool {
        let began = Date()
        while Date().timeIntervalSince(began) < s {
            let q = VNRecognizeTextRequest(); q.recognitionLevel = .accurate
            #if targetEnvironment(simulator)
            q.usesCPUOnly = true
            #endif
            if let i = XCUIScreen.main.screenshot().image.cgImage { do { try VNImageRequestHandler(cgImage: i).perform([q]) } catch { print("MEASURE reading the screen failed: \(error)") } }
            if (q.results ?? []).contains(where: { $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains(words) == true }) {
                print("MEASURE saw '\(words)' after \(Date().timeIntervalSince(began)) s"); return true
            }
            sleep(1)
        }
        return false
    }

    func testCheckAndReply() throws {
        continueAfterFailure = false
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DENREACH_LINK"])
        app.launchArguments = ["-transport", ProcessInfo.processInfo.environment["DENREACH_TRANSPORT"] ?? "auto"]
        app.launch()
        shot("1 welcome")
        XCUIDevice.shared.system.open(URL(string: link)!)
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if board.buttons["Open"].waitForExistence(timeout: 5) { board.buttons["Open"].tap() }
        XCTAssert(app.buttons["Pair"].waitForExistence(timeout: 30)); shot("2 confirm")
        tap(app.buttons["Pair"])
        for b in ["Allow", "OK"] where board.buttons[b].waitForExistence(timeout: 3) { board.buttons[b].tap(); break }
        XCTAssert(app.staticTexts["Ready"].waitForExistence(timeout: 30)); sleep(3); shot("3 home")

        let window = app.buttons.containing(NSPredicate(format: "label CONTAINS 'note.txt'")).firstMatch
        XCTAssert(window.waitForExistence(timeout: 30))
        let began = Date(); window.tap()
        XCTAssert(app.buttons["Keyboard"].waitForExistence(timeout: 30))
        let opening = app.staticTexts["Opening note.txt…"]
        var gone = opening.waitForNonExistence(timeout: 40)
        // What a person would do. Printed, so it can't pass unnoticed.
        if app.buttons["Try again"].exists { print("MEASURE first open failed, trying again"); shot("3a problem"); tap(app.buttons["Try again"]); sleep(1); gone = opening.waitForNonExistence(timeout: 40) && !app.buttons["Try again"].exists }
        for t in ["webrtc", "direct"] { let e = app.descendants(matching: .any)["stream-" + t]; if e.exists { print("MEASURE stream uses \(t): \(e.value ?? "")") } }
        shot("3b opening"); XCTAssert(gone && !app.buttons["Try again"].exists); print("MEASURE simulator window tap to picture \(Date().timeIntervalSince(began)) s")
        sleep(2); shot("4 window")

        // Tap low in the window, then type with the keyboard open.
        let canvas = app.otherElements.containing(NSPredicate(format: "label CONTAINS 'on your Mac'")).firstMatch
        let area = canvas.exists ? canvas : app.windows.firstMatch
        area.coordinate(withNormalizedOffset: .init(dx: 0.4, dy: 0.25)).tap()
        sleep(1); tap(app.buttons["Keyboard"])
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 30)); sleep(1); shot("5 keyboard")
        app.typeText("typed from the phone"); sleep(1); shot("6 typed")
        tap(app.buttons["hide-keys"])

        tap(app.buttons["Read"]); sleep(3); shot("7 read")
        XCTAssert(app.textViews["reader"].waitForExistence(timeout: 30), "Read shows text"); shot("7b read")
        let read = app.textViews["reader"]
        XCTAssert((read.value as? String ?? "").localizedCaseInsensitiveContains("typed from the phone"), "the Mac has the text: \(read.value ?? "")")
        tap(app.buttons["Window"])

        tap(app.buttons["More"]); sleep(1); shot("8 menu")
        // Losing the connection closes the menu. The app comes back by itself; a person would open the menu again.
        if !app.buttons["Overview"].waitForExistence(timeout: 20) { print("MEASURE the menu closed, opening it again"); shot("8b menu gone"); tap(app.buttons["More"]) }
        tap(app.buttons["Overview"]); sleep(1); shot("9 overview")
        // The iPad's Dock rail has macOS's own app called Apps as well.
        tap(app.buttons["bar-Apps"].firstMatch); sleep(2); shot("10 apps"); tap(app.buttons["Done"])
        XCUIDevice.shared.orientation = .landscapeLeft; sleep(2); shot("11 landscape"); XCUIDevice.shared.orientation = .portrait; sleep(1)

        tap(app.buttons["Keyboard"])
        let compose = app.buttons.matching(NSPredicate(format: "label == 'Compose'")).firstMatch
        let there = compose.waitForExistence(timeout: 30); if !there { shot("11b no keyboard"); print(app.debugDescription) }
        XCTAssert(there, "the key row is showing"); compose.tap()
        let box = app.textViews["composer"]; XCTAssert(box.waitForExistence(timeout: 30)); box.typeText("A considered reply"); shot("12 compose")
        tap(app.buttons["Insert"])
        XCTAssert(app.buttons["Press Return on the Mac"].waitForExistence(timeout: 30)); shot("13 inserted")
        tap(app.buttons["Look first"]); sleep(1)

        // Cut only the video connection. The app must open it again by itself.
        let direct = app.descendants(matching: .any)["stream-direct"]
        if direct.exists, let drop = ProcessInfo.processInfo.environment["DENREACH_DROP"] {
            let before = direct.value as? String ?? ""
            XCTAssert(FileManager.default.createFile(atPath: drop, contents: nil))
            let reopened = NSPredicate { _, _ in let v = direct.exists ? direct.value as? String ?? "" : ""; return v != before && v.contains("first frame") }
            let ok = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: reopened, object: nil)], timeout: 60) == .completed
            print("MEASURE after losing the video connection: '\(before)' became '\(direct.exists ? direct.value ?? "" : "nothing")'"); shot("13b reopened"); XCTAssert(ok, "video opens again")
        }

        // The Mac stops answering for 20 seconds. The app has to notice, keep trying, and come back to the window.
        if let drop = ProcessInfo.processInfo.environment["DENREACH_DROP"] {
            // On an iPhone, Compose is on the key row.
            let again = app.buttons.matching(NSPredicate(format: "label == 'Compose'")).firstMatch
            if !again.waitForExistence(timeout: 5) { tap(app.buttons["Keyboard"]) }
            tap(again)
            let draft = app.textViews["composer"]; XCTAssert(draft.waitForExistence(timeout: 30)); draft.typeText("Half a thought")
            let began = Date()
            XCTAssert(FileManager.default.createFile(atPath: drop.replacingOccurrences(of: ".drop", with: ".freeze"), contents: nil))
            let noticed = draft.waitForNonExistence(timeout: 40); shot("13c frozen")
            print("MEASURE frozen Mac noticed: \(noticed) after \(Date().timeIntervalSince(began)) s"); XCTAssert(noticed, "the app notices")
            let back = draft.waitForExistence(timeout: 90) && (draft.value as? String) == "Half a thought"; shot("13d back")
            print("MEASURE back in the window: \(back) after \(Date().timeIntervalSince(began)) s"); XCTAssert(back, "comes back by itself, with the draft")
            tap(app.buttons["Cancel"]); XCTAssert(see("considered", within: 60), "and the picture is there")
        }

        XCUIDevice.shared.press(.home); sleep(2); app.activate()
        XCTAssert(app.buttons["Keyboard"].waitForExistence(timeout: 20), "comes back to the same window")
        let back = see("considered", within: 60); shot("14 resumed"); XCTAssert(back, "the picture comes back")
        tap(app.buttons["More"]); tap(app.buttons["Disconnect"])
        XCTAssert(app.buttons["Files"].waitForExistence(timeout: 30)); tap(app.buttons["Files"])
        let file = app.buttons.containing(NSPredicate(format: "label CONTAINS 'export.txt'")).firstMatch
        XCTAssert(file.waitForExistence(timeout: 30)); shot("15 files"); file.tap()
        let shown = see("export from the Mac", within: 60); shot("16 preview"); XCTAssert(shown, "the file's own words are on the screen")
    }
}
