import XCTest
@testable import MatchTrackerKit

/// What a team's screen says about matches that are waiting, on a phone that has to join the team again.
final class RestoredPhoneHeldMatchesTests: XCTestCase {
    private func message(for team: TeamMembership, confirmed: [String] = [], rejoin: TeamRejoinState, count: Int = 3) -> HeldMatchesMessage? {
        let state = UploadTeamState.standing(ofTeam: team.code, memberships: [team], aliases: [:], confirmed: confirmed, ended: [], rejoin: rejoin)
        return HeldMatchesMessage.message(for: state, count: count)
    }

    private func needing(_ codes: String...) -> TeamRejoinState {
        var state = TeamRejoinState()
        state.begin(codes)
        return state
    }

    func testMatchesWaitForTheTeamToLetThisPhoneBackIn() {
        let team = TeamMembership(code: "BLUES1", name: "Maple Rovers", isKnownToServer: true)
        XCTAssertEqual(message(for: team, rejoin: needing("BLUES1")), .backIn(3))
    }

    func testTheSameWhenTheTeamWasNeverMarkedAsKnown() {
        let team = TeamMembership(code: "BLUES1", name: "Maple Rovers")
        XCTAssertEqual(message(for: team, rejoin: needing("BLUES1")), .backIn(3))
        XCTAssertEqual(message(for: team, rejoin: TeamRejoinState()), .afterCheck(3), "a team that isn't being rejoined is as it was")
    }

    func testOnceTheCaptainHasBeenAskedTheyWaitForApproval() {
        let team = TeamMembership(code: "BLUES1", name: "Maple Rovers", status: .pending, isKnownToServer: true)
        XCTAssertEqual(message(for: team, rejoin: needing("BLUES1")), .afterApproval(3))
    }

    func testNothingIsSaidOnceTheServerSaysThisPhoneIsActive() {
        let team = TeamMembership(code: "BLUES1", name: "Maple Rovers", isKnownToServer: true)
        XCTAssertNil(message(for: team, confirmed: ["BLUES1"], rejoin: needing("BLUES1")))
    }

    func testNothingIsSaidWhenNothingWaits() {
        let team = TeamMembership(code: "BLUES1", name: "Maple Rovers", isKnownToServer: true)
        XCTAssertNil(message(for: team, rejoin: needing("BLUES1"), count: 0))
    }

    func testAMatchHeldUnderAnOldCodeFollowsTheTeam() {
        let team = TeamMembership(code: "BLUES1", name: "Maple Rovers")
        let state = UploadTeamState.standing(ofTeam: "OLD999", memberships: [team], aliases: ["OLD999": "BLUES1"], confirmed: [], ended: [],
                                             rejoin: needing("BLUES1"))
        XCTAssertEqual(state, .needsRejoin)
    }
}
