import XCTest
@testable import MatchTrackerKit

final class LiveUpdateGateTests: XCTestCase {
    private let kickoff = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func step(_ gate: LiveUpdateGate, _ known: TeamFeatures?, after seconds: TimeInterval = 0) -> LiveUpdateGate.Step {
        gate.step(for: "K7QM2P", known: known, now: kickoff.addingTimeInterval(seconds))
    }

    func testATeamWithTeamOrNotYetKnownGetsUpdates() {
        XCTAssertEqual(step(LiveUpdateGate(), TeamFeatures(isActive: true)), .send)
        XCTAssertEqual(step(LiveUpdateGate(), TeamFeatures(isActive: true, until: kickoff.addingTimeInterval(60))), .send)
        XCTAssertEqual(step(LiveUpdateGate(), nil), .send)
    }

    func testATeamKnownToHaveNoTeamIsAskedAboutNowAndThen() {
        var gate = LiveUpdateGate()
        let without = TeamFeatures(isActive: false)
        XCTAssertEqual(step(gate, without), .ask)
        gate.asked(about: "K7QM2P", at: kickoff)
        XCTAssertEqual(step(gate, without, after: 299), .wait)
        XCTAssertEqual(step(gate, without, after: 300), .ask)
        XCTAssertEqual(step(gate, without, after: -3600), .ask, "a clock set back doesn't stretch the wait")
        XCTAssertEqual(gate.step(for: "OTHER2", known: without, now: kickoff), .ask, "each team by itself")
    }

    func testAQuestionThatDidntGetThroughIsRepeatedSoon() {
        var gate = LiveUpdateGate()
        gate.asked(about: "K7QM2P", at: kickoff, answered: false)
        XCTAssertEqual(step(gate, TeamFeatures(isActive: false), after: 29), .wait)
        XCTAssertEqual(step(gate, TeamFeatures(isActive: false), after: 30), .ask)
    }

    func testTeamThatRanOutIsAskedAbout() {
        XCTAssertEqual(step(LiveUpdateGate(), TeamFeatures(isActive: true, until: kickoff), after: 1), .ask)
    }

    func testAClockThatIsAheadDoesntStopUpdatesToATeamWithTeam() {
        var gate = LiveUpdateGate()
        var overByThisClock = TeamFeatures(isActive: true, until: kickoff.addingTimeInterval(-3600),
                                           answeredAt: kickoff.addingTimeInterval(-7200))
        gate.asked(about: "K7QM2P", at: kickoff, answered: false)
        XCTAssertEqual(step(gate, overByThisClock, after: 1), .wait, "an older answer doesn't count")
        gate.asked(about: "K7QM2P", at: kickoff)
        XCTAssertEqual(step(gate, overByThisClock, after: 1), .wait, "it goes by when the answer came")
        overByThisClock.answeredAt = kickoff
        XCTAssertEqual(step(gate, overByThisClock, after: 1), .send)
        XCTAssertEqual(step(gate, TeamFeatures(isActive: false), after: 1), .wait, "refused since")
    }

    func testUpdatesGoOutAsSoonAsTheTeamHasTeam() {
        var gate = LiveUpdateGate()
        gate.asked(about: "K7QM2P", at: kickoff)
        XCTAssertEqual(step(gate, TeamFeatures(isActive: true), after: 5), .send)
    }
}
