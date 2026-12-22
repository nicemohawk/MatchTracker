import XCTest
@testable import MatchTrackerKit

final class LeftTeamNamesTests: XCTestCase {
    func testANameIsKeptWhileMatchesAreHeldAndGoesWhenNoneAre() {
        var names = LeftTeamNames()
        names.remember("Maple Rovers", forTeam: "MAPLE1")
        names.remember("Cedar United", forTeam: "CEDAR2")
        names.keepOnly(heldCodes: ["maple1"])
        XCTAssertEqual(names.name(forTeam: "MAPLE1"), "Maple Rovers", "found whatever the case")
        XCTAssertNil(names.name(forTeam: "CEDAR2"))
        names.keepOnly(heldCodes: [String]())
        XCTAssertNil(names.name(forTeam: "MAPLE1"))
    }

    func testNoNameIsKeptForATeamWithoutOne() {
        var names = LeftTeamNames()
        names.remember(nil, forTeam: "A")
        names.remember("  ", forTeam: "B")
        XCTAssertNil(names.name(forTeam: "A"))
        XCTAssertNil(names.name(forTeam: "B"))
    }

    func testDeletingServerDataForgetsEveryName() throws {
        var names = LeftTeamNames()
        names.remember("Maple Rovers", forTeam: "MAPLE1")
        names.forgetAll()
        XCTAssertNil(names.name(forTeam: "MAPLE1"))
        let saved = try JSONDecoder().decode(LeftTeamNames.self, from: try JSONEncoder().encode(names))
        XCTAssertEqual(saved, names)
    }

    func testAnEndingTeamsNameIsFoundUnderEveryCodeItsMatchesMayCarry() {
        var names = LeftTeamNames()
        let team = TeamMembership(code: "MAPLE1", joinCode: "MAPLE-JOIN")
        names.remember("Maple Rovers", endingTeam: "MAPLE1", membership: team, aliases: ["OLD111": "MAPLE1"])
        for code in ["MAPLE1", "MAPLE-JOIN", "OLD111", "old111"] { XCTAssertEqual(names.name(forTeam: code), "Maple Rovers", code) }
        XCTAssertNil(names.name(forTeam: "OTHER9"))
    }
}
