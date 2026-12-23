import XCTest
@testable import MatchTrackerKit

final class RemovedPlayerChoiceTests: XCTestCase {
    private let reds = OpenTeamChoice(teamName: "Red Dragons")

    private func removal(_ code: String = "REDS11", chosen: String, left: Int, waiting: String = "", open: OpenTeamChoice? = nil,
                         aliases: [String: String] = [:]) -> RemovedPlayerChoice.Outcome {
        RemovedPlayerChoice.afterRemoval(of: code, named: "Red Dragons", chosen: chosen, chosenBeforeWaiting: waiting, aliases: aliases, otherTeams: left, open: open)
    }

    func testRemovedFromTheChosenTeamMatchesGoToNobodyWhetherOneOrTwoTeamsAreLeft() {
        for left in [1, 2] {
            let outcome = removal(chosen: "REDS11", left: left)
            XCTAssertEqual(outcome.chosen, "", "\(left) left")
            XCTAssertEqual(outcome.open, reds)
        }
    }

    func testRemovedFromTheOnlyTeamThereIsNothingToChooseFrom() {
        let outcome = removal(chosen: "REDS11", left: 0)
        XCTAssertEqual(outcome.chosen, "")
        XCTAssertNil(outcome.open)
    }

    func testRemovedFromAnotherTeamNothingChanges() {
        XCTAssertEqual(removal(chosen: "BLUES2", left: 2), .init(chosen: "BLUES2", open: nil, chosenBeforeWaiting: ""))
        XCTAssertEqual(removal(chosen: "", left: 2), .init(chosen: "", open: nil, chosenBeforeWaiting: ""), "Nobody was chosen: nothing new to ask")
        XCTAssertEqual(removal(chosen: "", left: 1, open: OpenTeamChoice(teamName: "Earlier Team")).open, OpenTeamChoice(teamName: "Earlier Team"), "a question already open stays")
    }

    func testAChosenTeamThatWentBackToWaitingAndThenIsDeclinedAsksTheQuestion() {
        let waiting = RemovedPlayerChoice.afterWaiting(for: "REDS11", chosen: "REDS11", chosenBeforeWaiting: "", aliases: [:])
        XCTAssertEqual(waiting.chosen, "")
        XCTAssertEqual(waiting.chosenBeforeWaiting, "REDS11")
        let outcome = removal(chosen: waiting.chosen, left: 1, waiting: waiting.chosenBeforeWaiting)
        XCTAssertEqual(outcome.open, reds)
        XCTAssertEqual(outcome.chosenBeforeWaiting, "", "forgotten with the team")
        // A team that was not the chosen one going back to waiting is not remembered.
        XCTAssertEqual(RemovedPlayerChoice.afterWaiting(for: "REDS11", chosen: "BLUES2", chosenBeforeWaiting: "", aliases: [:]).chosenBeforeWaiting, "")
        // Another team declined while this one is remembered: the memory stays and nothing is asked.
        let other = removal("BLUES2", chosen: "", left: 1, waiting: "REDS11")
        XCTAssertNil(other.open)
        XCTAssertEqual(other.chosenBeforeWaiting, "REDS11")
    }

    func testAClosedTeamThatWasChosenAsksTheSameQuestion() {
        XCTAssertEqual(removal("CLOSED1", chosen: "CLOSED1", left: 1).chosen, "")
        XCTAssertEqual(removal("PENDING1", chosen: "BLUES2", left: 1).chosen, "BLUES2", "a request declined that was never the chosen team")
    }

    func testTheChosenTeamIsRecognisedUnderAnotherCode() {
        XCTAssertEqual(removal("NEW222", chosen: "OLD111", left: 1, aliases: ["OLD111": "NEW222"]).chosen, "")
    }

    func testAnUnnamedTeamHasNoName() {
        let outcome = RemovedPlayerChoice.afterRemoval(of: "REDS11", named: nil, chosen: "REDS11", aliases: [:], otherTeams: 1, open: nil)
        XCTAssertEqual(outcome.open, OpenTeamChoice(teamName: nil))
        XCTAssertNil(OpenTeamChoice(teamName: "  ").teamName)
    }

    func testBeingLetInWhileTheQuestionIsOpenChoosesNothingByItself() {
        let letIn = RemovedPlayerChoice.afterLetIn("BLUES2", chosen: "", chosenBeforeWaiting: "", open: reds, aliases: [:])
        XCTAssertEqual(letIn.chosen, "")
        XCTAssertEqual(letIn.open, reds)
        XCTAssertEqual(RemovedPlayerChoice.afterLetIn("BLUES2", chosen: "", chosenBeforeWaiting: "", open: nil, aliases: [:]).chosen, "BLUES2", "as today")
        XCTAssertEqual(RemovedPlayerChoice.afterLetIn("BLUES2", chosen: "REDS11", chosenBeforeWaiting: "", open: nil, aliases: [:]).chosen, "REDS11")
    }

    func testLettingInTheRememberedTeamChoosesItAndAnotherTeamDoesNot() {
        let back = RemovedPlayerChoice.afterLetIn("REDS11", chosen: "", chosenBeforeWaiting: "REDS11", open: nil, aliases: [:])
        XCTAssertEqual(back.chosen, "REDS11")
        XCTAssertEqual(back.chosenBeforeWaiting, "")
        let other = RemovedPlayerChoice.afterLetIn("BLUES2", chosen: "", chosenBeforeWaiting: "REDS11", open: nil, aliases: [:])
        XCTAssertEqual(other.chosen, "", "must not choose another team by itself")
        XCTAssertEqual(other.chosenBeforeWaiting, "REDS11")
        XCTAssertFalse(RemovedPlayerChoice.mayChooseForThePlayer(chosen: "", open: nil, chosenBeforeWaiting: "REDS11"))
    }

    func testJoiningAnActiveTeamWhileTheQuestionIsOpenChoosesItAndAPendingOneLeavesItOpen() {
        let active = RemovedPlayerChoice.afterJoining("BLUES2", isActive: true, isFirstTeam: false, chosen: "", chosenBeforeWaiting: "REDS11", open: reds)
        XCTAssertEqual(active.chosen, "BLUES2")
        XCTAssertNil(active.open)
        XCTAssertEqual(active.chosenBeforeWaiting, "")
        let pending = RemovedPlayerChoice.afterJoining("BLUES2", isActive: false, isFirstTeam: false, chosen: "", chosenBeforeWaiting: "", open: reds)
        XCTAssertEqual(pending.chosen, "")
        XCTAssertEqual(pending.open, reds)
        // Nothing open: only the first team is chosen, as before.
        XCTAssertEqual(RemovedPlayerChoice.afterJoining("BLUES2", isActive: true, isFirstTeam: false, chosen: "REDS11", chosenBeforeWaiting: "", open: nil).chosen, "REDS11")
        XCTAssertEqual(RemovedPlayerChoice.afterJoining("BLUES2", isActive: true, isFirstTeam: true, chosen: "", chosenBeforeWaiting: "", open: nil).chosen, "BLUES2")
    }

    func testTheQuestionEndsOnlyWhenNoTeamIsLeftAtAll() {
        XCTAssertEqual(RemovedPlayerChoice.afterTeamsChanged(teams: 1, open: reds), reds, "also when that one is waiting for its captain")
        XCTAssertNil(RemovedPlayerChoice.afterTeamsChanged(teams: 0, open: reds))
    }

    func testARememberedTeamFollowsANewCode() {
        XCTAssertEqual(RemovedPlayerChoice.rekeyed("OLD111", from: "OLD111", to: "NEW222"), "NEW222")
        XCTAssertEqual(RemovedPlayerChoice.rekeyed("OTHER1", from: "OLD111", to: "NEW222"), "OTHER1")
        XCTAssertEqual(RemovedPlayerChoice.rekeyed("", from: "OLD111", to: "NEW222"), "")
    }

    func testNothingChoosesForThePlayerWhileTheQuestionIsOpen() {
        XCTAssertFalse(RemovedPlayerChoice.mayChooseForThePlayer(chosen: "", open: reds))
        XCTAssertTrue(RemovedPlayerChoice.mayChooseForThePlayer(chosen: "", open: nil))
        XCTAssertFalse(RemovedPlayerChoice.mayChooseForThePlayer(chosen: "BLUES2", open: nil))
    }

    func testALeftWaitingTeamIsForgottenSoAnotherLetInLaterIsChosen() {
        let waiting = RemovedPlayerChoice.afterWaiting(for: "REDS11", chosen: "REDS11", chosenBeforeWaiting: "", aliases: [:])
        let afterLeaving = RemovedPlayerChoice.afterEnding("REDS11", chosenBeforeWaiting: waiting.chosenBeforeWaiting, aliases: [:])
        XCTAssertEqual(afterLeaving, "")
        XCTAssertEqual(RemovedPlayerChoice.afterEnding("REDS11", chosenBeforeWaiting: "REDS11", aliases: ["REDS11": "NEW222"]), "", "its own code")
        XCTAssertEqual(RemovedPlayerChoice.afterEnding("NEW222", chosenBeforeWaiting: "OLD111", aliases: ["OLD111": "NEW222"]), "", "under another code of the team")
        XCTAssertEqual(RemovedPlayerChoice.afterEnding("BLUES2", chosenBeforeWaiting: "REDS11", aliases: [:]), "REDS11", "another team ending changes nothing")
        let letIn = RemovedPlayerChoice.afterLetIn("BLUES2", chosen: "", chosenBeforeWaiting: afterLeaving, open: nil, aliases: [:])
        XCTAssertEqual(letIn.chosen, "BLUES2")
    }

    func testTheRememberedTeamIsPutBackOnlyWhenNobodyIsChosen() {
        let chosenMeanwhile = RemovedPlayerChoice.afterLetIn("REDS11", chosen: "BLUES2", chosenBeforeWaiting: "REDS11", open: nil, aliases: [:])
        XCTAssertEqual(chosenMeanwhile.chosen, "BLUES2")
        XCTAssertEqual(chosenMeanwhile.chosenBeforeWaiting, "")
    }
}
