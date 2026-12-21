import XCTest
@testable import MatchTrackerKit

final class EntitlementsTests: XCTestCase {
    func testProductsMapToTiers() {
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: SubscriptionProduct.plusYearly), .plus)
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: SubscriptionProduct.plusMonthly), .plus)
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: SubscriptionProduct.teamYearly), .team)
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: "something.else"), .free)
    }

    func testRetiredTeamMonthlyStillCountsAsTeam() {
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: "com.nicemohawk.MatchTracker.team.monthly"), .team)
        XCTAssertFalse(SubscriptionProduct.teamForSale.contains(SubscriptionProduct.teamMonthlyRetired))
    }

    func testBestHeldTierWins() {
        XCTAssertEqual(SubscriptionProduct.tier(holding: [SubscriptionProduct.plusYearly, SubscriptionProduct.teamYearly]), .team)
        XCTAssertEqual(SubscriptionProduct.tier(holding: [String]()), .free)
    }

    func testTeamIncludesPlus() {
        for feature in GatedFeature.allCases where feature.requiredTier == .plus {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .team, hasRecordedMatch: true), .open)
        }
    }

    func testEachTierUnlocksItsOwnFeatures() {
        XCTAssertEqual(PaywallPolicy.state(of: .runBreakdown, tier: .free, hasRecordedMatch: true), .locked)
        XCTAssertEqual(PaywallPolicy.state(of: .runBreakdown, tier: .plus, hasRecordedMatch: true), .open)
        XCTAssertEqual(PaywallPolicy.state(of: .formation, tier: .plus, hasRecordedMatch: true), .locked)
        XCTAssertEqual(PaywallPolicy.state(of: .formation, tier: .team, hasRecordedMatch: true), .open)
    }

    func testNoLockBeforeTheFirstMatch() {
        for feature in GatedFeature.allCases {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: false), .open)
        }
    }

    func testLocalCoverageSaysNo() async {
        let covered = await LocalPayerOnlyTeamCoverage().teamHasTeamPlan(teamCode: "K7QM2P")
        XCTAssertFalse(covered)
    }
}
