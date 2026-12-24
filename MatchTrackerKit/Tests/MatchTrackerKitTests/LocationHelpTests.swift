import XCTest
@testable import MatchTrackerKit

final class LocationHelpTests: XCTestCase {
    private func says(_ answer: LocationAnswer, installed: Bool?) -> Bool {
        LocationHelp.saysWatchCannotRecordRoutes(phoneAnswer: answer, isWatchAppInstalled: installed)
    }

    func testTurnedDownWithTheWatchAppInstalledSaysSo() {
        XCTAssertTrue(says(.turnedDown, installed: true))
    }

    func testTurnedDownWithoutTheWatchAppSaysNothing() {
        XCTAssertFalse(says(.turnedDown, installed: false))
    }

    func testTurnedDownWhenItIsNotKnownWhetherTheWatchAppIsInstalledSaysNothing() {
        XCTAssertFalse(says(.turnedDown, installed: nil))
    }

    func testNeverAskedSaysNothing() {
        for installed in [true, false, nil] { XCTAssertFalse(says(.notAsked, installed: installed)) }
    }

    func testAllowedSaysNothing() {
        for installed in [true, false, nil] { XCTAssertFalse(says(.allowed, installed: installed)) }
    }
}
