import XCTest
@testable import MatchTrackerKit

/// A match goes to the team that was chosen at kickoff, when the phone knows it, and to nobody when the player has left that team.
final class TeamChosenAtKickoffTests: XCTestCase {
    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
    private var clock = Date(timeIntervalSince1970: 0)

    private func store(defaults: UserDefaults? = nil) -> (TeamCodeStore, UserDefaults) {
        let suite = "choices-\(UUID().uuidString)"
        let defaults = defaults ?? UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (TeamCodeStore(defaults: defaults, codeKey: "teamCode", chosenAtKey: "teamChosenAt", now: { [unowned self] in clock }, didChange: { _ in }), defaults)
    }

    private func choose(_ code: String, at seconds: Double, in store: TeamCodeStore, aliases: [String: String] = [:], byPlayer: Bool = false) {
        clock = date(seconds)
        store.store(code, aliases: aliases, isPlayersPick: byPlayer)
    }

    private func team(_ code: String) -> TeamMembership { TeamMembership(code: code, joinedAt: date(1)) }

    private func team(of store: TeamCodeStore, recorded: String?, start: Double, end: Double? = nil, among teams: [String], aliases: [String: String] = [:]) -> String? {
        TeamSharing.code(recorded: recorded, chosen: store.code, chosenAt: store.chosenAt, start: date(start), end: end.map(date), choices: store.choices,
                         memberships: teams.map(team), aliases: aliases)
    }

    func testSwitchingBeforeKickoffWithTheWatchOutOfReachThenLeavingGivesNobody() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store)
        choose("BBBBB2", at: 90, in: store)       // before kickoff at 100: the watch never heard, and stamped A
        choose("AAAAA1", at: 200, in: store)      // B was left after kickoff: the phone fell back to A
        XCTAssertNil(team(of: store, recorded: "AAAAA1", start: 100, among: ["AAAAA1"]), "kickoff team B was left: nobody, not A")
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 100, among: ["AAAAA1", "BBBBB2"]), "BBBBB2", "still on B: B")
        // What it answered before the list: A, which the player had not chosen for that match.
        XCTAssertEqual(TeamSharing.code(recorded: "AAAAA1", chosen: store.code, chosenAt: store.chosenAt, start: date(100),
                                        memberships: [team("AAAAA1")], aliases: [:]), "AAAAA1")
    }

    func testASecondSwitchAfterKickoffChangesNothingForThatMatch() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store)
        choose("BBBBB2", at: 90, in: store)
        choose("CCCCC3", at: 150, in: store)
        choose("AAAAA1", at: 250, in: store)
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 100, among: ["AAAAA1", "BBBBB2", "CCCCC3"]), "BBBBB2")
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 200, among: ["AAAAA1", "BBBBB2", "CCCCC3"]), "CCCCC3")
    }

    func testWithoutAnyChoiceTheWatchsTeamStands() {
        let (store, _) = store()
        XCTAssertTrue(store.choices.isEmpty)
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 100, among: ["AAAAA1"]), "AAAAA1")
        XCTAssertNil(team(of: store, recorded: "", start: 100, among: ["AAAAA1"]))
    }

    func testAMatchFromBeforeTheListBeganGoesByTheWatchsTeam() {
        let (store, _) = store()
        choose("BBBBB2", at: 500, in: store)
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 100, among: ["AAAAA1", "BBBBB2"]), "AAAAA1")
    }

    func testSavedValuesFromAnEarlierBuildGiveTodaysAnswer() {
        let suite = "earlier-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set("BBBBB2", forKey: "teamCode")
        defaults.set(date(50), forKey: "teamChosenAt")
        let (store, _) = store(defaults: defaults)
        XCTAssertEqual(store.choices, [TeamChoice(code: "BBBBB2", at: date(50))], "the one code and date is the whole list")
        for start in [10.0, 50, 100] {
            for recorded in [nil, "", "AAAAA1", "BBBBB2"] as [String?] {
                let today = TeamSharing.code(recorded: recorded, chosen: "BBBBB2", chosenAt: date(50), start: date(start))
                XCTAssertEqual(TeamSharing.code(recorded: recorded, chosen: "BBBBB2", chosenAt: date(50), start: date(start), choices: store.choices), today)
            }
        }
        // The first choice after the upgrade keeps that one.
        choose("AAAAA1", at: 300, in: store)
        XCTAssertEqual(store.choices.map(\.code), ["BBBBB2", "AAAAA1"])
    }

    func testOnlyTheLastFewChoicesAreKept() {
        let (store, _) = store()
        for index in 0..<(TeamCodeStore.choicesKept + 5) { choose(index.isMultiple(of: 2) ? "AAAAA1" : "BBBBB2", at: Double(index + 1) * 10, in: store) }
        XCTAssertEqual(store.choices.count, TeamCodeStore.choicesKept)
        XCTAssertEqual(store.choices.last?.at, date(Double(TeamCodeStore.choicesKept + 5) * 10))
        XCTAssertEqual(store.choices, store.choices.sorted { $0.at < $1.at })
    }

    func testARekeyedTeamChangesItsCodeInTheListWithoutANewDate() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store)
        choose("BBBBB2", at: 90, in: store)
        choose("BBBBB3", at: 170, in: store, aliases: ["BBBBB2": "BBBBB3"])
        XCTAssertEqual(store.choices, [TeamChoice(code: "AAAAA1", at: date(10)), TeamChoice(code: "BBBBB3", at: date(90))])
        XCTAssertEqual(store.chosenAt, date(90), "no new choice, so the date stays")
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 100, among: ["AAAAA1", "BBBBB3"], aliases: ["BBBBB2": "BBBBB3"]), "BBBBB3")
    }

    func testAChoiceDatedAfterNowIsDroppedWhenANewOneIsStored() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store)
        choose("BBBBB2", at: 5_000, in: store)   // the clock was ahead
        choose("AAAAA1", at: 100, in: store)     // corrected: now is 100
        XCTAssertEqual(store.choices, [TeamChoice(code: "AAAAA1", at: date(10)), TeamChoice(code: "AAAAA1", at: date(100))])
        choose("BBBBB2", at: 200, in: store)
        XCTAssertEqual(team(of: store, recorded: nil, start: 300, among: ["AAAAA1", "BBBBB2"]), "BBBBB2", "the newest choice is the one made last")
    }

    /// A match from 100 to 200, for a player who chose team A long before.
    private func matchTeam(_ store: TeamCodeStore) -> String? {
        team(of: store, recorded: "AAAAA1", start: 100, end: 200, among: ["AAAAA1", "BBBBB2"])
    }

    func testPickingNobodyDuringAMatchKeepsItFromTheTeam() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store, byPlayer: true)
        choose("", at: 150, in: store, byPlayer: true)
        XCTAssertNil(matchTeam(store))
        choose("AAAAA1", at: 300, in: store, byPlayer: true)
        XCTAssertNil(matchTeam(store), "a later pick is for later matches")
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 20, end: 90, among: ["AAAAA1"]), "AAAAA1", "an earlier match keeps its team")
    }

    func testTheLastPickBeforeTheEndCounts() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store, byPlayer: true)
        choose("", at: 150, in: store, byPlayer: true)
        choose("BBBBB2", at: 160, in: store, byPlayer: true)
        XCTAssertEqual(matchTeam(store), "AAAAA1", "a team again: the one from kickoff")
        choose("", at: 201, in: store, byPlayer: true)
        XCTAssertEqual(matchTeam(store), "AAAAA1", "after the end")
    }

    func testTheAppChoosingNobodyKeepsNothingBack() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store, byPlayer: true)
        choose("", at: 150, in: store)       // the team waits for its captain
        XCTAssertEqual(matchTeam(store), "AAAAA1")
        choose("", at: 160, in: store, byPlayer: true)
        XCTAssertNil(matchTeam(store), "the player picks what already stood")
        choose("AAAAA1", at: 170, in: store)
        XCTAssertNil(matchTeam(store), "the app choosing a team doesn't undo it")
        choose("AAAAA1", at: 180, in: store, byPlayer: true)
        XCTAssertEqual(matchTeam(store), "AAAAA1")
    }

    func testWhoPickedSurvivesATeamsNewCodeAndIsUnknownForAnEarlierBuild() throws {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store, byPlayer: true)
        choose("AAAAA9", at: 20, in: store, aliases: ["AAAAA1": "AAAAA9"])
        XCTAssertEqual(store.choices, [TeamChoice(code: "AAAAA9", at: date(10), isPlayersPick: true)])
        let saved = try JSONDecoder().decode(TeamChoice.self, from: Data(#"{"code":"","at":150}"#.utf8))
        XCTAssertNil(saved.isPlayersPick)
    }

    func testAMatchKeptBackStaysSoAfterManyLaterChoices() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store, byPlayer: true)
        choose("", at: 150, in: store, byPlayer: true)
        for number in 0..<30 { choose(number.isMultiple(of: 2) ? "BBBBB2" : "AAAAA1", at: 300 + Double(number), in: store) }
        XCTAssertNil(matchTeam(store))
    }

    func testPickingWhatAlreadyStoodChangesNothingForAnEarlierMatch() {
        let (store, _) = store()
        choose("AAAAA1", at: 10, in: store)
        choose("", at: 60, in: store)
        choose("", at: 150, in: store, byPlayer: true)
        XCTAssertEqual(store.chosenAt, date(60))
        XCTAssertEqual(team(of: store, recorded: "AAAAA1", start: 20, end: 90, among: ["AAAAA1"]), "AAAAA1")
    }
}
