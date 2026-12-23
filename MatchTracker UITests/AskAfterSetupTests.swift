// AskAfterSetupTests.swift
// MatchTracker UITests
//
// An updating player with the age question still open: nothing is asked of iOS and nothing is loaded from the
// App Store until it is answered, and what waited starts at once, with no relaunch.

import StoreKitTest
import XCTest

@MainActor
final class AskAfterSetupTests: XCTestCase {
    private var app: XCUIApplication!
    private var session: SKTestSession?

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        // Unanswered again, so that a request that shouldn't come would show.
        app.resetAuthorizationStatus(for: .health)
        // Set up, with the question still open: `-leaveAgeUnanswered` stops the test arguments from answering it.
        app.launchArguments += ["-hasOnboarded", "YES", "-leaveAgeUnanswered", "YES", "-asksAfterMatches", "YES",
                                "-serverURLOverride", "http://127.0.0.1:9"]
    }

    override func tearDown() {
        session?.clearTransactions()
    }

    private func openStoreSession(buying productID: String) async throws {
        let configuration = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MatchTracker.storekit")
        let session = try SKTestSession(contentsOf: configuration)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        try await session.buyProduct(identifier: productID)
        self.session = session
    }

    /// Month and year wheels, then Continue: anyone born in 1990 is 13 or over.
    private func answerOver() {
        let continueButton = app.buttons["Continue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 30), "The age question is open")
        app.pickerWheels.element(boundBy: 0).adjust(toPickerWheelValue: "June")
        app.pickerWheels.element(boundBy: 1).adjust(toPickerWheelValue: "1990")
        continueButton.tap()
    }

    private func assertNoHealthRequest() {
        let anyDescendant = app.descendants(matching: .any)
        XCTAssertFalse(anyDescendant.matching(NSPredicate(format: "elementType == 48 AND label == 'Health Access'")).firstMatch
            .waitForExistence(timeout: 5), "Health asks nothing before the answer")
    }

    /// No system alert (notifications, location, photos) is up.
    private func assertNoSystemAlert() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertEqual(springboard.alerts.count, 0, "iOS asks nothing before the answer")
    }

    func testNothingIsAskedBeforeTheAnswerAndTheAppIsThereAfterIt() {
        app.launch()
        assertNoHealthRequest()
        assertNoSystemAlert()
        answerOver()
        handleHealthKitPrompt(app: app)
        XCTAssertTrue(app.navigationBars["Summary"].waitForExistence(timeout: 60), "The app is there after the answer, no relaunch")
    }

    /// A match that arrives while the question is open is kept and asks nothing; after the answer it asks how it ended.
    func testAMatchThatArrivedBeforeTheAnswerIsAskedAboutAfterIt() {
        app.launchArguments += ["-seedFinishedMatch", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 30), "The question is open")
        sleep(8)
        assertNoHealthRequest()
        assertNoSystemAlert()
        XCTAssertFalse(app.navigationBars["How Did It End?"].exists, "Nothing is asked about the match yet")
        answerOver()
        handleHealthKitPrompt(app: app)
        XCTAssertTrue(app.navigationBars["How Did It End?"].waitForExistence(timeout: 60), "Asked after the answer, no relaunch")
    }

    func testAPlusSubscriberHasPlusStraightAfterAnswering() async throws {
        try await openStoreSession(buying: "com.nicemohawk.MatchTracker.plus.yearly")
        app.launch()
        answerOver()
        handleHealthKitPrompt(app: app)
        XCTAssertTrue(openSettings(app: app))
        XCTAssertTrue(app.buttons["Manage Subscription"].waitForExistence(timeout: 30), "Plus shows without a relaunch")
        XCTAssertFalse(app.staticTexts["Not subscribed"].exists)
    }

    func testATeamSubscriberHasTheirPlanStraightAfterAnswering() async throws {
        try await openStoreSession(buying: "com.nicemohawk.MatchTracker.team.yearly")
        app.launch()
        answerOver()
        handleHealthKitPrompt(app: app)
        XCTAssertTrue(openSettings(app: app))
        XCTAssertTrue(app.buttons["Manage Subscription"].waitForExistence(timeout: 30), "The plan shows without a relaunch")
    }

    func testAPurchaseThatArrivesBeforeTheAnswerShowsAfterIt() async throws {
        let configuration = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MatchTracker.storekit")
        let session = try SKTestSession(contentsOf: configuration)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        self.session = session
        app.launch()
        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 30), "The question is open and the listener is running")
        try await session.buyProduct(identifier: "com.nicemohawk.MatchTracker.plus.yearly")
        answerOver()
        handleHealthKitPrompt(app: app)
        XCTAssertTrue(openSettings(app: app))
        XCTAssertTrue(app.buttons["Manage Subscription"].waitForExistence(timeout: 30), "Bought before the answer, shown after it")
    }
}
