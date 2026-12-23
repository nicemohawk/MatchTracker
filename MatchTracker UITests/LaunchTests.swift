// LaunchTests.swift
// MatchTracker UITests
//
// The app opens. The Kit tests and the builds never run it, so nothing else notices a crash here.

import XCTest

final class LaunchTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-asksAfterMatches", "NO", "-serverURLOverride", "http://127.0.0.1:9"]
    }

    func testANewPlayerSeesTheFirstScreen() {
        app.launchArguments += ["-hasOnboarded", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 60), "The welcome opens first")
        assertStaysOpen()
    }

    func testAPlayerWhoHasSetUpSeesTheSummary() {
        app.launchArguments += ["-hasOnboarded", "YES"]
        app.launch()
        handleHealthKitPrompt(app: app)
        XCTAssertTrue(app.navigationBars["Summary"].waitForExistence(timeout: 60), "Summary opens first")
        assertStaysOpen()
    }

    /// Nothing of the setup is left under it, where VoiceOver or a keyboard could reach it.
    func testUnderThirteenSeesOnlyThatTheAppIsntAvailable() {
        app.launchArguments += ["-hasOnboarded", "NO", "-isThirteenOrOver", "NO"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Match Tracks isn’t available for your age yet."].waitForExistence(timeout: 60))
        XCTAssertFalse(app.buttons["Continue"].exists, "Setup can't go on")
        assertStaysOpen()
    }

    /// Work that starts with the first screen can bring the app down a moment later.
    private func assertStaysOpen() {
        XCTAssertFalse(app.wait(for: .notRunning, timeout: 5), "The app closed after its first screen")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
