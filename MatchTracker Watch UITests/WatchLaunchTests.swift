// WatchLaunchTests.swift
// MatchTracker Watch UITests
//
// The watch app opens. The Kit tests and the builds never run it, so nothing else notices a crash here.

import XCTest

final class WatchLaunchTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    /// A watch that has never recorded, before the phone has asked the player's age.
    func testANewPlayerIsSentToTheirPhone() {
        // Not data, so it reads as no matches yet, whatever this simulator played before.
        app.launchArguments += ["-ageStatus", "unanswered", "-formatHistory", "none"]
        app.launch()
        let message = app.staticTexts["Open Match Tracks on your iPhone to finish setting up."]
        XCTAssertTrue(message.waitForExistence(timeout: 60), "Setting up comes first")
        XCTAssertFalse(startButton.exists, "Nothing records before setup")
        assertStaysOpen()
    }

    func testAPlayerWhoHasSetUpCanStart() {
        app.launchArguments += ["-ageStatus", "over"]
        app.launch()
        XCTAssertTrue(startButton.waitForExistence(timeout: 60), "Start opens first")
        assertStaysOpen()
    }

    private var startButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Start Match'")).firstMatch
    }

    /// Work that starts with the first screen can bring the app down a moment later.
    private func assertStaysOpen() {
        XCTAssertFalse(app.wait(for: .notRunning, timeout: 5), "The app closed after its first screen")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
