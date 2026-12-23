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
        app.resetAuthorizationStatus(for: .location)
    }

    /// A watch that has never recorded, before the phone has asked the player's age.
    func testANewPlayerIsSentToTheirPhone() {
        // Not data, so it reads as no matches yet, whatever this simulator played before.
        app.launchArguments += ["-ageStatus", "unanswered", "-formatHistory", "none"]
        app.launch()
        let message = app.staticTexts["Open Match Tracks on your iPhone to finish setting up."]
        XCTAssertTrue(message.waitForExistence(timeout: 60), "Setting up comes first")
        XCTAssertFalse(startButton.exists, "Nothing records before setup")
        assertNoSystemRequest()
        assertStaysOpen()
    }

    /// Somebody who updates mid-season can play before their phone has asked them.
    func testAPlayerWhoHasRecordedBeforeCanStartBeforeTheQuestion() {
        let oneMatchPlayed = Data(#"{"byWeekday":{},"last":"match"}"#.utf8).map { String(format: "%02x", $0) }.joined()
        app.launchArguments += ["-ageStatus", "unanswered", "-formatHistory", "<\(oneMatchPlayed)>"]
        app.launch()
        XCTAssertTrue(startButton.waitForExistence(timeout: 60), "Start is there without the phone's answer")
    }

    /// The phone's answer arrives with the app open: Start appears and Apple's requests come up, without a relaunch.
    /// A watch keeps its Health answers even without the app, and a test can't reset them, so that they come up is
    /// only checked on a simulator that has never been asked: run it with TEST_RUNNER_NEW_WATCH=1.
    func testAnAnswerOfOverStartsEverythingWithoutARelaunch() {
        app.launchArguments += ["-simulatePhoneAgeAnswer", "over", "-formatHistory", "none"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Open Match Tracks on your iPhone to finish setting up."].waitForExistence(timeout: 60), "Starts unanswered")
        assertNoSystemRequest()
        XCTAssertTrue(startButton.waitForExistence(timeout: 60), "Start appears when the phone says over")
        let healthAsked = handleWatchHealthKitPrompt()
        let locationAsked = handleWatchLocationPrompt(timeout: 20)
        if ProcessInfo.processInfo.environment["NEW_WATCH"] != nil {
            XCTAssertTrue(healthAsked, "Health is asked once the answer is over")
            XCTAssertTrue(locationAsked, "Location is asked once the answer is over")
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Under 13 keeps it that way.
    func testAnAnswerOfUnderAsksNothing() {
        app.launchArguments += ["-simulatePhoneAgeAnswer", "under", "-formatHistory", "none"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Open Match Tracks on your iPhone to finish setting up."].waitForExistence(timeout: 60))
        XCTAssertTrue(app.staticTexts["Match Tracks isn’t available yet. Open it on your iPhone."].waitForExistence(timeout: 60), "The answer arrived")
        XCTAssertFalse(startButton.exists, "Under 13 never records")
        assertNoSystemRequest()
        assertStaysOpen()
    }

    /// Neither Apple's Health request nor the location alert is on screen.
    private func assertNoSystemRequest() {
        sleep(5)
        let carousel = watchCarousel
        XCTAssertFalse(carousel.buttons["UIA.Health.WatchAuthSheet.ReviewButton"].exists, "No Health request")
        XCTAssertFalse(carousel.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'use your location'")).firstMatch.exists, "No location request")
        XCTAssertFalse(carousel.buttons.matching(NSPredicate(format: "label ==[c] 'Allow While Using App'")).firstMatch.exists, "No location request")
    }

    func testAPlayerWhoHasSetUpCanStart() {
        app.launchArguments += ["-ageStatus", "over"]
        app.launch()
        XCTAssertTrue(startButton.waitForExistence(timeout: 60), "Start opens first")
        handleWatchHealthKitPrompt()
        handleWatchLocationPrompt()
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
