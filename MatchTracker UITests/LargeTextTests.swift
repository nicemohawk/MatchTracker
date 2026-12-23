// LargeTextTests.swift
// MatchTracker UITests
//
// At the largest text size a message can be taller than the screen. Its buttons must still be in reach.

import XCTest

final class LargeTextTests: XCTestCase {
    func testAPlayerWithoutATeamCanJoinOne() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-hasOnboarded", "YES", "-asksAfterMatches", "NO", "-serverURLOverride", "http://127.0.0.1:9",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        handleHealthKitPrompt(app: app)
        XCTAssertTrue(selectTab("Team", expectingNavBar: "Team", in: app), "The Team tab opens")
        XCTAssertTrue(scrollUntilHittable(app.buttons["Join a Team"], in: app), "The last button scrolls into reach")
        app.buttons["Join a Team"].tap()
        XCTAssertTrue(app.navigationBars["Join a Team"].waitForExistence(timeout: 10), "The join screen opens")
    }
}
