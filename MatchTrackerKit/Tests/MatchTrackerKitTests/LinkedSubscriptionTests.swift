import XCTest
@testable import MatchTrackerKit

final class LinkedSubscriptionTests: XCTestCase {
    func testOnANewPhoneTheOtherPhoneIsThePreviousOne() {
        for problem in [ReceiptProblem.accountTokenMismatch, .subscriptionClaimed, .accountTokenConflict] {
            XCTAssertEqual(LinkedSubscription.message(for: problem, phoneIsNew: true), .previousPhone)
            XCTAssertEqual(LinkedSubscription.message(for: problem, phoneIsNew: false), .anotherPhone, "not assumed to be the player's old phone")
        }
    }

    func testNothingIsSaidAboutProblemsThatAreNotAboutAnotherPhone() {
        XCTAssertNil(LinkedSubscription.message(for: .familySharedNotSupported, phoneIsNew: true))
        XCTAssertNil(LinkedSubscription.message(for: .environmentNotAllowed, phoneIsNew: true))
        XCTAssertNil(LinkedSubscription.message(for: nil, phoneIsNew: true))
    }

    func testARefusedSubscriptionTakenLaterIsSaidOnce() throws {
        var ids = LinkedSubscriptionIDs()
        ids.refusing("sub-1")
        ids.refusing("sub-1")
        XCTAssertEqual(ids.refused, ["sub-1"])
        let restored = try JSONDecoder().decode(LinkedSubscriptionIDs.self, from: try JSONEncoder().encode(ids))
        var later = restored
        XCTAssertTrue(later.taking("sub-1"))
        XCTAssertFalse(later.taking("sub-1"), "once")
    }

    func testASubscriptionThatWasNeverRefusedSaysNothing() {
        var ids = LinkedSubscriptionIDs()
        ids.refusing("sub-1")
        XCTAssertFalse(ids.taking("sub-2"))
        XCTAssertEqual(ids.refused, ["sub-1"])
    }

    func testTheStateDecodesWithoutTheNewPhoneFlagAndRemembersIt() throws {
        var state = try JSONDecoder().decode(TeamRejoinState.self, from: Data(#"{"needing":["A"]}"#.utf8))
        XCTAssertFalse(state.phoneIsNew)
        state.begin([], phoneIsNew: true)
        XCTAssertTrue(state.phoneIsNew)
        state.forgetAll()
        XCTAssertFalse(state.phoneIsNew)
    }
}
