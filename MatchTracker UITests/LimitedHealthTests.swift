// LimitedHealthTests.swift
// MatchTracker UITests
//
// A player who shares only recent Health data is told why older matches may be missing.

import XCTest

@MainActor
final class LimitedHealthTests: XCTestCase {
    // Later tests answer the Health request themselves, with all data.
    override func tearDown() {
        XCUIApplication().resetAuthorizationStatus(for: .health)
    }

    func testSharingThirtyDaysSaysSo() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Sharing only recent data came with iOS 27") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.resetAuthorizationStatus(for: .health)
        app.launchArguments += ["-hasOnboarded", "YES", "-seedFinishedMatch", "YES",
                                "-asksAfterMatches", "NO", "-serverURLOverride", "http://127.0.0.1:9"]
        app.launch()
        handleHealthKitPrompt(app: app, sharing: "Past 30 Days and Future Data")
        app.buttons["Matches"].firstMatch.tap()
        let note = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'older matches may be missing'")).firstMatch
        for _ in 0..<10 where !note.exists { app.swipeUp(velocity: .fast) }
        XCTAssertTrue(note.waitForExistence(timeout: 10), "The end of the list says where Health's data starts")
    }
}
