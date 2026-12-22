import XCTest
@testable import MatchTrackerKit

final class ReviewFixesTests: XCTestCase {
    // MARK: Live updates from the watch

    private func update(heartRate: Double?, elapsed: TimeInterval = 60) -> LiveMatchUpdate {
        LiveMatchUpdate(sequence: 1, timestamp: Date(timeIntervalSince1970: 1_700_000_000), elapsed: elapsed,
                        heartRate: heartRate, distanceMeters: 10, onPitch: true)
    }

    func testAHeartRateThatIsNotANumberIsNoReadingNotACrash() {
        XCTAssertEqual(LiveMatchState(update(heartRate: 141.6)).heartRate, 142)
        for unusable in [Double.nan, .infinity, -.infinity, 1e300] {
            XCTAssertNil(LiveMatchState(update(heartRate: unusable)).heartRate, "\(unusable)")
        }
    }

    func testAClockThatIsNotANumberFormatsAsZero() {
        XCTAssertEqual(UnitSystem.minutes(.nan).text, "0 min")
        XCTAssertEqual(UnitSystem.minutes(.infinity).text, "0 min")
        XCTAssertEqual(UnitSystem.minutes(600).text, "10 min")
        XCTAssertEqual(MatchTrackerFormat.hoursMinutesSeconds(.nan), "0:00")
        XCTAssertEqual(MatchTrackerFormat.hoursMinutesSeconds(3725), "1:02:05")
    }

    // MARK: CSV

    func testTypedCellsThatWouldRunAsFormulasAreDefused() {
        for formula in ["=1+1", "+1", "-1", "@SUM(A1)", "\t=1", "\r=1"] {
            XCTAssertTrue(MatchExporter.csvText(formula).hasPrefix("'") || MatchExporter.csvText(formula).hasPrefix("\"'"), formula)
        }
        XCTAssertEqual(MatchExporter.csvText("=HYPERLINK(\"x\",\"y\")"), "\"'=HYPERLINK(\"\"x\"\",\"\"y\"\")\"")
    }

    func testOrdinaryTextIsLeftAloneAndStillQuotedWhenNeeded() {
        XCTAssertEqual(MatchExporter.csvText("Riverside 2"), "Riverside 2")
        XCTAssertEqual(MatchExporter.csvText("a=b"), "a=b")
        XCTAssertEqual(MatchExporter.csvText("North, pitch 3"), "\"North, pitch 3\"")
        XCTAssertEqual(MatchExporter.csvText("line\r\nbreak"), "\"line\r\nbreak\"")
        XCTAssertEqual(MatchExporter.csvText(""), "")
    }

    func testEventNotesAreDefusedInTheEventsExport() {
        let event = MatchEvent(id: UUID(), kind: .flag, date: Date(timeIntervalSince1970: 1_700_000_000),
                               note: "=cmd|' /C calc'!A0", source: .manual)
        XCTAssertTrue(MatchExporter.eventsCSV(events: [event]).contains(",'=cmd|"))
    }

    // MARK: Backend session

    func testBackendCallsLeaveNothingOnDisk() {
        let configuration = APIClient.makeSession().configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(configuration.httpCookieStorage?.cookies?.count, 0, "ephemeral: cookies live in memory only")
    }
}
