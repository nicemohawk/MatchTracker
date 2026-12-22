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

    func testOnlyNotesOnMomentsGuardTeamEvents() {
        // The team timeline itself is free: nothing about reading events is in the table, and notes are Team.
        XCTAssertEqual(GatedFeature.momentNotes.requiredTier, .team)
        XCTAssertEqual(PaywallPolicy.state(of: .momentNotes, tier: .free, hasRecordedMatch: true), .locked)
        XCTAssertEqual(PaywallPolicy.state(of: .momentNotes, tier: .team, hasRecordedMatch: true), .open)
        XCTAssertEqual(GatedFeature.allCases.filter { "\($0)".lowercased().contains("event") }.count, 0)
    }

    func testNoLockBeforeTheFirstMatch() {
        for feature in GatedFeature.allCases {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: false), .open)
        }
    }

    func testASubscriptionTheServerLastCalledActiveStopsCountingLongAfterItsEnd() {
        let end = Date(timeIntervalSince1970: 1_000_000)
        let held = ServerEntitlements(plus: .init(productID: "plus", status: .active, expiresAt: end))
        XCTAssertEqual(held.tier(at: end.addingTimeInterval(-60)), .plus)
        XCTAssertEqual(held.tier(at: end.addingTimeInterval(ServerEntitlements.expiryGrace - 60)), .plus, "a lost signal is forgiven for a while")
        XCTAssertEqual(held.tier(at: end.addingTimeInterval(ServerEntitlements.expiryGrace + 60)), .free)
        XCTAssertEqual(ServerEntitlements(plus: .init(productID: "plus", status: .active)).tier(at: end), .plus, "no end date: the status decides")
    }

    func testAnExpiredTeamSubscriptionCoversNothing() {
        let end = Date(timeIntervalSince1970: 1_000_000)
        let held = ServerEntitlements(teamSubscriptions: [
            .init(originalTransactionID: "1", productID: "team", status: .active, expiresAt: end, teamCode: nil)
        ])
        XCTAssertEqual(held.activeTeamSubscriptions(at: end).count, 1)
        XCTAssertTrue(held.activeTeamSubscriptions(at: end.addingTimeInterval(ServerEntitlements.expiryGrace + 1)).isEmpty)
    }
}
