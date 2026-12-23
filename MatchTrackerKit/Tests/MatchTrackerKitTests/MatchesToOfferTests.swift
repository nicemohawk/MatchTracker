import XCTest
@testable import MatchTrackerKit

final class MatchesToOfferTests: XCTestCase {
    private let first = UUID(), second = UUID(), third = UUID(), fourth = UUID(), fifth = UUID()

    func testAMatchStaysUntilItIsQueuedDeletedOrNotForATeam() {
        let waiting: Set = [first, second, third, fourth, fifth]
        let remaining = MatchesToOffer.stillToOffer(waiting: waiting, sent: [first], deleted: [second], notForATeam: [third])
        XCTAssertEqual(remaining, [fourth, fifth])
    }

    func testNothingIsAddedThatWasNotAnnounced() {
        let remaining = MatchesToOffer.stillToOffer(waiting: [first], sent: [second], deleted: [third], notForATeam: [fourth])
        XCTAssertEqual(remaining, [first], "ids that were never on the list don't appear")
        XCTAssertTrue(MatchesToOffer.stillToOffer(waiting: [], sent: [], deleted: [], notForATeam: [first]).isEmpty)
    }

    func testAnAttemptThatDidNotFinishLeavesEverythingOnTheList() {
        let waiting: Set = [first, second]
        XCTAssertEqual(MatchesToOffer.stillToOffer(waiting: waiting, sent: [], deleted: [], notForATeam: []), waiting)
    }

    func testAMatchThatMovesToItsWorkoutsIdIsStillOfferedUnderTheNewOne() {
        XCTAssertEqual(MatchesToOffer.moving([first, second], from: first, to: third), [second, third])
        XCTAssertEqual(MatchesToOffer.moving([second], from: first, to: third), [second], "not on the list: nothing is added")
    }
}
