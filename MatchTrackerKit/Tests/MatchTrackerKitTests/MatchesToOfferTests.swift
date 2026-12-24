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

    func testAnUploadLeavesOutTheMatchesThatMovedWhileItLoaded() {
        let watchID = UUID(), workoutID = UUID(), other = UUID()
        // The upload began with the watch's id; the refresh moved the match and its entry to the workout's id.
        var waiting: Set<UUID> = [watchID]
        waiting = MatchesToOffer.moving(waiting, from: watchID, to: workoutID)
        XCTAssertEqual(MatchesToOffer.stillTheSameMatch([watchID, other], movedAway: [watchID]), [other], "not sent, and not marked, under the old id")
        XCTAssertEqual(waiting, [workoutID], "it is offered under the new id at the next refresh")
        XCTAssertEqual(MatchesToOffer.stillTheSameMatch([watchID, other], movedAway: []), [watchID, other], "nothing moved: nothing left out")
    }

    func testAMatchNotOnTheListThatARunningUploadHeldAndHasNotSentIsOfferedUnderItsNewId() {
        let watchID = UUID(), workoutID = UUID(), other = UUID()
        // An older match, from Upload All or the age answer: nothing announced it.
        XCTAssertEqual(MatchesToOffer.moving([other], from: watchID, to: workoutID, held: [watchID], sent: []), [other, workoutID], "held and unsent")
        XCTAssertEqual(MatchesToOffer.moving([other], from: watchID, to: workoutID, held: [watchID], sent: [watchID]), [other], "held but already sent")
        XCTAssertEqual(MatchesToOffer.moving([other, workoutID], from: watchID, to: workoutID, sent: [watchID]), [other], "sent under the old id: not again")
        XCTAssertEqual(MatchesToOffer.moving([other], from: watchID, to: workoutID, held: [other], sent: []), [other], "not held")
        XCTAssertEqual(MatchesToOffer.moving([watchID], from: watchID, to: workoutID), [workoutID], "on the list: as before")
    }

    func testAMatchWaitsADayForItsRecord() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var fromTheWatch = MatchRecord(id: UUID(), startDate: now, endDate: now, fieldID: nil, events: [], teamCode: nil)
        var fromTheIPhone = fromTheWatch
        fromTheWatch.startedOnPhone = nil
        fromTheIPhone.startedOnPhone = true
        func waits(isOurs: Bool = true, record: MatchRecord? = nil, hoursSinceTheEnd hours: Double) -> Bool {
            MatchesToOffer.waitsForItsRecord(isOurs: isOurs, record: record, end: now.addingTimeInterval(-hours * 3600), now: now)
        }
        XCTAssertTrue(waits(hoursSinceTheEnd: 0))
        XCTAssertTrue(waits(hoursSinceTheEnd: 23.9))
        XCTAssertFalse(waits(hoursSinceTheEnd: 24), "it may never come")
        XCTAssertFalse(waits(record: fromTheWatch, hoursSinceTheEnd: 0))
        XCTAssertTrue(waits(record: fromTheIPhone, hoursSinceTheEnd: 0), "the watch's events aren't in it")
        XCTAssertFalse(waits(isOurs: false, hoursSinceTheEnd: 0), "another app's workout never has one")
        XCTAssertTrue(waits(hoursSinceTheEnd: -0.05), "a watch a little ahead of the iPhone")
        XCTAssertFalse(waits(hoursSinceTheEnd: -10), "a wrong clock doesn't hold it for longer")
    }
}
