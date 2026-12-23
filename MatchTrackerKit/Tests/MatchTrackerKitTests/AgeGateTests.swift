import XCTest
@testable import MatchTrackerKit

final class AgeGateTests: XCTestCase {
    private func isThirteenOrOver(_ month: Int, _ year: Int, now: (month: Int, year: Int) = (6, 2026)) -> Bool {
        AgeGate.isThirteenOrOver(birthMonth: month, birthYear: year, currentMonth: now.month, currentYear: now.year)
    }

    func testMoreThanThirteenYearsAgoCounts() {
        XCTAssertTrue(isThirteenOrOver(12, 2012))
        XCTAssertTrue(isThirteenOrOver(1, 1990))
    }

    func testThirteenYearsAgoDependsOnTheMonth() {
        XCTAssertTrue(isThirteenOrOver(1, 2013))
        XCTAssertTrue(isThirteenOrOver(6, 2013))
        XCTAssertFalse(isThirteenOrOver(7, 2013))
        XCTAssertFalse(isThirteenOrOver(12, 2013))
    }

    func testYoungerThanThirteenIsBlocked() {
        XCTAssertFalse(isThirteenOrOver(1, 2014))
        XCTAssertFalse(isThirteenOrOver(12, 2026))
    }

    func testBirthYearsRunFromThisYearBackAHundred() {
        let years = AgeGate.birthYears(currentYear: 2026)
        XCTAssertEqual(years.first, 2026)
        XCTAssertEqual(years.last, 1926)
        XCTAssertEqual(years.count, 101)
    }

    func testTheAnswerDecidesWhetherTheWatchRecords() {
        for hasRecordedBefore in [true, false] {
            XCTAssertEqual(AgeStatus.watchRecording(received: .thirteenOrOver, hasRecordedBefore: hasRecordedBefore), .allowed)
            XCTAssertEqual(AgeStatus.watchRecording(received: .underThirteen, hasRecordedBefore: hasRecordedBefore), .notAvailable)
        }
    }

    func testBeforeTheAnswerTheWatchKeepsWorkingOnlyIfItHasRecordedBefore() {
        for received in [AgeStatus.unanswered, nil] {
            XCTAssertEqual(AgeStatus.watchRecording(received: received, hasRecordedBefore: true), .allowed)
            XCTAssertEqual(AgeStatus.watchRecording(received: received, hasRecordedBefore: false), .needsPhoneSetup)
        }
    }

    func testOnlyUnderThirteenEndsAMatchBeingPlayed() {
        XCTAssertTrue(AgeStatus.watchRecording(received: .underThirteen, hasRecordedBefore: true).endsRecording)
        XCTAssertFalse(AgeStatus.watchRecording(received: .thirteenOrOver, hasRecordedBefore: true).endsRecording)
        XCTAssertFalse(AgeStatus.watchRecording(received: .unanswered, hasRecordedBefore: true).endsRecording)
        XCTAssertFalse(AgeStatus.watchRecording(received: nil, hasRecordedBefore: false).endsRecording, "a phone that hasn't said yet")
    }

    func testAPhoneThatAsksAgainDoesntUndoUnderThirteen() {
        XCTAssertEqual(AgeStatus.kept(.underThirteen, received: .unanswered), .underThirteen)
        XCTAssertEqual(AgeStatus.kept(.underThirteen, received: .thirteenOrOver), .thirteenOrOver, "a real answer counts")
        XCTAssertEqual(AgeStatus.kept(.thirteenOrOver, received: .underThirteen), .underThirteen)
        XCTAssertEqual(AgeStatus.kept(.thirteenOrOver, received: .unanswered), .unanswered)
        XCTAssertEqual(AgeStatus.kept(nil, received: .unanswered), .unanswered)
    }

    func testAnswersMapToTheStatusSentToTheWatch() {
        XCTAssertEqual(AgeStatus(isThirteenOrOver: nil), .unanswered)
        XCTAssertEqual(AgeStatus(isThirteenOrOver: true).rawValue, "over")
        XCTAssertEqual(AgeStatus(isThirteenOrOver: false).rawValue, "under")
    }
}

final class MapAgeGateTests: XCTestCase {
    func testMapsNeedAnAnswerOfThirteenOrOverLikeEverythingElse() {
        XCTAssertTrue(AgeStatus.mayLoadMaps(isThirteenOrOver: true))
        XCTAssertFalse(AgeStatus.mayLoadMaps(isThirteenOrOver: false))
        XCTAssertFalse(AgeStatus.mayLoadMaps(isThirteenOrOver: nil))
    }

    func testMatchesMayBeShownOutsideTheAppUnlessTheAnswerIsUnder() {
        XCTAssertTrue(AgeStatus.mayShowMatchesOutsideTheApp(isThirteenOrOver: true))
        XCTAssertTrue(AgeStatus.mayShowMatchesOutsideTheApp(isThirteenOrOver: nil), "an updating player keeps their widgets until they answer")
        XCTAssertFalse(AgeStatus.mayShowMatchesOutsideTheApp(isThirteenOrOver: false))
    }

    func testTheWatchFollowsWhatThePhoneSaid() {
        XCTAssertTrue(AgeStatus.mayShowMatchesOutsideTheApp(received: .thirteenOrOver))
        XCTAssertTrue(AgeStatus.mayShowMatchesOutsideTheApp(received: .unanswered))
        XCTAssertTrue(AgeStatus.mayShowMatchesOutsideTheApp(received: nil), "the phone has never said anything")
        XCTAssertFalse(AgeStatus.mayShowMatchesOutsideTheApp(received: .underThirteen))
        // Both ends agree for every answer.
        for answer in [true, false, nil] as [Bool?] {
            XCTAssertEqual(AgeStatus.mayShowMatchesOutsideTheApp(isThirteenOrOver: answer),
                           AgeStatus.mayShowMatchesOutsideTheApp(received: AgeStatus(isThirteenOrOver: answer)))
        }
    }
}
