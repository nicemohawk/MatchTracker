import XCTest
@testable import MatchTrackerKit

final class RemovedPlayerChoiceTests: XCTestCase {
    private func removal(_ code: String = "REDS11", chosen: String, left: Int, open: OpenTeamChoice? = nil, aliases: [String: String] = [:]) -> RemovedPlayerChoice.Outcome {
        RemovedPlayerChoice.afterRemoval(of: code, named: "Red Dragons", chosen: chosen, aliases: aliases, teamsLeft: left, open: open)
    }

    func testRemovedFromTheChosenTeamMatchesGoToNobodyWhetherOneOrTwoTeamsAreLeft() {
        for left in [1, 2] {
            let outcome = removal(chosen: "REDS11", left: left)
            XCTAssertEqual(outcome.chosen, "", "\(left) left")
            XCTAssertEqual(outcome.open, OpenTeamChoice(teamName: "Red Dragons"))
        }
    }

    func testRemovedFromTheOnlyTeamThereIsNothingToChooseFrom() {
        let outcome = removal(chosen: "REDS11", left: 0)
        XCTAssertEqual(outcome.chosen, "")
        XCTAssertNil(outcome.open)
    }

    func testRemovedFromAnotherTeamNothingChanges() {
        XCTAssertEqual(removal(chosen: "BLUES2", left: 2), .init(chosen: "BLUES2", open: nil))
        XCTAssertEqual(removal(chosen: "", left: 2), .init(chosen: "", open: nil), "Nobody was chosen: nothing new to ask")
        let already = OpenTeamChoice(teamName: "Earlier Team")
        XCTAssertEqual(removal(chosen: "", left: 1, open: already).open, already, "a question already open stays")
    }

    func testDeclinedAndClosedTeamsGoThroughTheSameRule() {
        // A team that declined was never the chosen one; one that closed may have been. Both reach `afterRemoval`.
        XCTAssertEqual(removal("PENDING1", chosen: "BLUES2", left: 1).chosen, "BLUES2")
        XCTAssertEqual(removal("CLOSED1", chosen: "CLOSED1", left: 1).chosen, "")
    }

    func testTheChosenTeamIsRecognisedUnderAnotherCode() {
        XCTAssertEqual(removal("NEW222", chosen: "OLD111", left: 1, aliases: ["OLD111": "NEW222"]).chosen, "")
    }

    func testAnUnnamedTeamHasNoName() {
        let outcome = RemovedPlayerChoice.afterRemoval(of: "REDS11", named: nil, chosen: "REDS11", aliases: [:], teamsLeft: 1, open: nil)
        XCTAssertEqual(outcome.open, OpenTeamChoice(teamName: nil))
        XCTAssertNil(OpenTeamChoice(teamName: "  ").teamName)
    }

    func testNothingChoosesForThePlayerWhileTheQuestionIsOpen() {
        let open = OpenTeamChoice(teamName: "Red Dragons")
        XCTAssertFalse(RemovedPlayerChoice.mayChooseForThePlayer(chosen: "", open: open), "let in while it is open")
        XCTAssertTrue(RemovedPlayerChoice.mayChooseForThePlayer(chosen: "", open: nil), "as today")
        XCTAssertFalse(RemovedPlayerChoice.mayChooseForThePlayer(chosen: "BLUES2", open: nil))
    }

    func testTheQuestionEndsWhenNoTeamIsLeft() {
        let open = OpenTeamChoice(teamName: "Red Dragons")
        XCTAssertEqual(RemovedPlayerChoice.afterTeamsChanged(teamsLeft: 1, open: open), open)
        XCTAssertNil(RemovedPlayerChoice.afterTeamsChanged(teamsLeft: 0, open: open))
    }
}
