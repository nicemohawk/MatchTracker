// UnderThirteenTests.swift
// MatchTracker Watch UITests
//
// An answer of under 13 ends a match that is being played, and nothing picks it up again. Needs Health and location
// granted on the simulator.

import XCTest

final class UnderThirteenTests: XCTestCase {
    private var app: XCUIApplication!
    /// Somebody who has played before may start while the question is open.
    private let hasPlayed = ["-formatHistory", "<" + Data(#"{"byWeekday":{},"last":"match"}"#.utf8).map { String(format: "%02x", $0) }.joined() + ">"]

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    func testTheAnswerEndsAMatchBeingPlayed() {
        app.launchArguments += hasPlayed + ["-simulatePhoneAgeAnswer", "under", "-phoneAnswersAfter", "120"]
        app.launch()
        startAMatch()
        XCTAssertTrue(heartRate.waitForNonExistence(timeout: 150), "The match ends when the answer arrives")
        let saved = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Saved to'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 60), "What was recorded is kept")
    }

    func testAMatchIsntPickedUpAgainAfterTheAnswer() {
        app.launchArguments += ["-ageStatus", "over"]
        app.launch()
        startAMatch()
        sleep(40)
        app.terminate()
        app.launchArguments = ["-ageStatus", "under"]
        app.launch()
        XCTAssertTrue(notAvailable.waitForExistence(timeout: 60))
        XCTAssertFalse(heartRate.waitForExistence(timeout: 20), "The match doesn't carry on")
        XCTAssertTrue(notAvailable.exists)
        // It was closed for good: a player who may record starts from the beginning.
        app.terminate()
        app.launchArguments = ["-ageStatus", "over"]
        app.launch()
        XCTAssertTrue(startButton.waitForExistence(timeout: 60), "Nothing is left to carry on")
    }

    private func startAMatch() {
        handleWatchHealthKitPrompt(timeout: 15)
        handleWatchLocationPrompt(timeout: 8)
        XCTAssertTrue(startButton.waitForExistence(timeout: 60))
        startButton.tap()
        XCTAssertTrue(heartRate.waitForExistence(timeout: 40), "The match is on screen")
    }

    private var startButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Start Match'")).firstMatch
    }

    private var heartRate: XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] 'Heart rate'")).firstMatch
    }

    private var notAvailable: XCUIElement {
        app.staticTexts["Match Tracks isn’t available yet. Open it on your iPhone."]
    }
}
