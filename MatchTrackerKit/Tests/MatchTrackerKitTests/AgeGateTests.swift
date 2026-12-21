import XCTest
@testable import MatchTrackerKit

final class AgeGateTests: XCTestCase {
    func testBirthYearThirteenYearsAgoCountsAsThirteen() {
        XCTAssertTrue(AgeGate.isThirteenOrOver(birthYear: 2013, currentYear: 2026))
        XCTAssertTrue(AgeGate.isThirteenOrOver(birthYear: 1990, currentYear: 2026))
    }

    func testYoungerThanThirteenIsBlocked() {
        XCTAssertFalse(AgeGate.isThirteenOrOver(birthYear: 2014, currentYear: 2026))
        XCTAssertFalse(AgeGate.isThirteenOrOver(birthYear: 2026, currentYear: 2026))
    }

    func testBirthYearsRunFromThisYearBackAHundred() {
        let years = AgeGate.birthYears(currentYear: 2026)
        XCTAssertEqual(years.first, 2026)
        XCTAssertEqual(years.last, 1926)
        XCTAssertEqual(years.count, 101)
    }
}
