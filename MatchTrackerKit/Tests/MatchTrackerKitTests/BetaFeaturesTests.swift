import XCTest
@testable import MatchTrackerKit

final class BetaFeaturesTests: XCTestCase {
    func testOnlyAnExplicitYesTurnsBetaFeaturesOn() {
        XCTAssertTrue(BetaFeatures.isEnabled(infoValue: "YES"))
        XCTAssertFalse(BetaFeatures.isEnabled(infoValue: ""))
        XCTAssertFalse(BetaFeatures.isEnabled(infoValue: "$(MT_BETA_FEATURES)"))
        XCTAssertFalse(BetaFeatures.isEnabled(infoValue: "NO"))
        XCTAssertFalse(BetaFeatures.isEnabled(infoValue: nil))
    }
}
