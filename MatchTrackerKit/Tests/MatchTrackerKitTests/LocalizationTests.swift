import XCTest
@testable import MatchTrackerKit

final class LocalizationTests: XCTestCase {
    func testPluralVariationsReadInEnglish() {
        let one = 1, three = 3
        XCTAssertEqual(String(localized: "\(one) matches", bundle: .module), "1 match")
        XCTAssertEqual(String(localized: "\(three) matches", bundle: .module), "3 matches")
        XCTAssertEqual(String(localized: "You've scored \(one) goals.", bundle: .module), "You've scored once.")
        XCTAssertEqual(String(localized: "You've scored \(three) goals.", bundle: .module), "You've scored 3 goals.")
    }
}
