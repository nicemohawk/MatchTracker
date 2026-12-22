import XCTest
@testable import MatchTrackerKit

final class PayerWarningTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let maple = TeamMembership(code: "MAPLE1", joinCode: "MAPLE-JOIN", name: "Maple Rovers")
    private let cedar = TeamMembership(code: "CEDAR2", joinCode: "CEDAR-JOIN", name: "Cedar United")

    private func subscription(_ id: String, team: String?, status: SubscriptionStatus = .active, expires: TimeInterval = 5_000_000) -> ServerEntitlements.TeamSubscription {
        .init(originalTransactionID: id, productID: "team", status: status, expiresAt: Date(timeIntervalSince1970: expires), teamCode: team)
    }

    private func teams(_ subscriptions: [ServerEntitlements.TeamSubscription], plus: ServerEntitlements.Plus? = nil) -> [PaidTeam] {
        PayerWarning.teams(paidFor: ServerEntitlements(plus: plus, teamSubscriptions: subscriptions), memberships: [maple, cedar], at: now)
    }

    func testSomeoneWhoPaysForATeamIsWarnedWithItsName() {
        XCTAssertEqual(teams([subscription("a", team: "MAPLE1")]), [PaidTeam(teamCode: "MAPLE1", name: "Maple Rovers")])
    }

    func testEveryTeamTheyPayForIsNamed() {
        XCTAssertEqual(teams([subscription("a", team: "MAPLE1"), subscription("b", team: "CEDAR2")]).map(\.name), ["Maple Rovers", "Cedar United"])
    }

    func testNobodyElseIsWarned() {
        XCTAssertEqual(teams([]), [])
        XCTAssertEqual(PayerWarning.teams(paidFor: nil, memberships: [maple], at: now), [])
        XCTAssertEqual(teams([subscription("a", team: nil)]), [], "a subscription that covers no team")
        XCTAssertEqual(teams([subscription("a", team: "MAPLE1", status: .expired)]), [], "one that has ended")
        XCTAssertEqual(teams([subscription("a", team: "MAPLE1", expires: 10)]), [], "one past its end")
        XCTAssertEqual(teams([], plus: .init(productID: "plus", status: .active, expiresAt: Date(timeIntervalSince1970: 5_000_000))), [], "Plus alone")
    }

    func testATeamThisPhoneHasNoNameForStillCounts() {
        XCTAssertEqual(teams([subscription("a", team: "OTHER9")]), [PaidTeam(teamCode: "OTHER9", name: nil)])
    }

    func testTheEmailNamesTeamsAndNothingElse() throws {
        let paid = teams([subscription("a", team: "MAPLE1")])
        let url = PayerHelpEmail.url(for: PayerHoldings(teams: paid, unattachedTeamPlans: 0, hasPlus: false), among: [maple, cedar])
        let body = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "body" }?.value)
        XCTAssertTrue(body.contains("Maple Rovers"))
        for left in ["MAPLE1", "MAPLE-JOIN", "CEDAR2", "Cedar United"] { XCTAssertFalse(body.contains(left), left) }
        var named = maple
        named.name = "Rovers MAPLE-JOIN"
        XCTAssertFalse(PayerHelpEmail.body(for: PayerHoldings(teams: [PaidTeam(teamCode: "MAPLE1", name: named.name)], unattachedTeamPlans: 0, hasPlus: false), among: [named]).contains("Rovers"))
    }

    func testNamesAreNamedAndTeamsWithoutOneAreCalledYourTeamOrYourTeams() {
        XCTAssertEqual(PayerWarning.subjects(of: []), [])
        XCTAssertEqual(PayerWarning.subjects(of: [PaidTeam(teamCode: "A", name: nil)]), [.yourTeam])
        XCTAssertEqual(PayerWarning.subjects(of: [PaidTeam(teamCode: "A", name: nil), PaidTeam(teamCode: "B", name: nil)]), [.yourTeams])
        XCTAssertEqual(PayerWarning.subjects(of: [PaidTeam(teamCode: "A", name: "Maple Rovers"), PaidTeam(teamCode: "B", name: nil)]),
                       [.named("Maple Rovers"), .yourTeam])
    }

    func testHoldingsCountTeamPlansOnATeamNotOnOneAndPlus() {
        let future = Date().addingTimeInterval(86_400)
        let entitlements = ServerEntitlements(
            plus: .init(productID: "plus", status: .active, expiresAt: future),
            teamSubscriptions: [
                .init(originalTransactionID: "a", productID: "team", status: .active, expiresAt: future, teamCode: "MAPLE1"),
                .init(originalTransactionID: "b", productID: "team", status: .active, expiresAt: future, teamCode: nil)])
        let holdings = PayerWarning.holdings(of: entitlements, memberships: [maple])
        XCTAssertEqual(holdings.teams.count, 1)
        XCTAssertEqual(holdings.unattachedTeamPlans, 1)
        XCTAssertTrue(holdings.hasPlus)
        XCTAssertTrue(PayerWarning.holdings(of: nil, memberships: []).isEmpty)
    }

    func testOnlyTheTeamTheyPayForIsCovered() {
        let paid = teams([subscription("a", team: "maple1")])
        XCTAssertTrue(PayerWarning.covers(maple, in: paid))
        XCTAssertTrue(PayerWarning.covers(TeamMembership(code: "OTHER", joinCode: "MAPLE1"), in: paid), "found by its invite code too")
        XCTAssertFalse(PayerWarning.covers(cedar, in: paid))
        XCTAssertFalse(PayerWarning.covers(maple, in: []))
    }

    func testTheCaptainEmailHasTheTeamNameAndNothingElse() throws {
        let url = CaptainSwitchHelpEmail.url(for: maple, among: [maple, cedar])
        let body = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "body" }?.value)
        XCTAssertTrue(body.contains("Maple Rovers"))
        for left in ["MAPLE1", "MAPLE-JOIN", "CEDAR2", "Cedar United"] { XCTAssertFalse(body.contains(left), left) }
    }

    func testAnEmailLeavesOutANameHoldingAnOldCodeOrTheCodeOfATeamTheyLeft() throws {
        let tricky = TeamMembership(code: "NEW111", name: "Rovers OLD222")
        let leftNamed = TeamMembership(code: "OTHER3", name: "Left LEFT33 Side")
        let known = DeletionHelpEmail.withKnownCodes([tricky, leftNamed], aliases: ["OLD222": "NEW111"], leftCodes: ["LEFT33"])
        XCTAssertNil(DeletionHelpEmail.name(of: tricky, among: known))
        XCTAssertNil(DeletionHelpEmail.name(of: leftNamed, among: known))
        XCTAssertEqual(DeletionHelpEmail.name(of: tricky, among: [tricky, leftNamed]), "Rovers OLD222", "without them it can't tell")
        XCTAssertEqual(DeletionHelpEmail.name(of: maple, among: DeletionHelpEmail.withKnownCodes([maple], aliases: [:], leftCodes: [])), "Maple Rovers")
    }

    func testTheRequestFollowsWhatThePlayerHolds() {
        let team = [PaidTeam(teamCode: "MAPLE1", name: "Maple Rovers")]
        XCTAssertTrue(PayerHelpEmail.request(for: .init(teams: team, unattachedTeamPlans: 0, hasPlus: false)).contains("my team's plan"))
        for holdings in [PayerHoldings(teams: [], unattachedTeamPlans: 1, hasPlus: false), .init(teams: [], unattachedTeamPlans: 0, hasPlus: true),
                         .init(teams: [], unattachedTeamPlans: 2, hasPlus: true), .init(teams: team, unattachedTeamPlans: 1, hasPlus: false)] {
            XCTAssertEqual(PayerHelpEmail.request(for: holdings).contains("my team's plan"), false)
        }
        XCTAssertTrue(PayerHelpEmail.request(for: .init(teams: [], unattachedTeamPlans: 0, hasPlus: true)).contains("Plus"))
        XCTAssertTrue(PayerHelpEmail.request(for: .init(teams: [], unattachedTeamPlans: 1, hasPlus: false)).contains("isn't on a team"))
    }

    func testAShortCodeIsNotUsedToDropATeamName() {
        let short = TeamMembership(code: "AB12", joinCode: "XY9", name: "Abbey Rovers AB12 FC")
        XCTAssertEqual(DeletionHelpEmail.name(of: short, among: [short]), "Abbey Rovers AB12 FC")
        let long = TeamMembership(code: "ABCDE1", name: "Rovers ABCDE1")
        XCTAssertNil(DeletionHelpEmail.name(of: long, among: [long]))
    }
}
