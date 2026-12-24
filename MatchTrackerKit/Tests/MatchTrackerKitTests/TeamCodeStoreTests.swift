import XCTest
@testable import MatchTrackerKit

/// Whatever stores the team code tells whoever tells the watch, once, with the code now stored.
final class TeamCodeStoreTests: XCTestCase {
    private var told: [String] = []
    private var clock = Date(timeIntervalSince1970: 1_000)

    private func store() -> TeamCodeStore {
        let suite = "teamcode-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        told = []
        return TeamCodeStore(defaults: defaults, codeKey: "teamCode", chosenAtKey: "teamChosenAt", now: { [unowned self] in clock }, didChange: { [unowned self] in told.append($0) })
    }

    func testStoringACodeForTheFirstTimeTellsTheWatchThatCode() {
        let store = store()
        store.store("BLUES1", aliases: [:])
        XCTAssertEqual(told, ["BLUES1"])
        XCTAssertEqual(store.code, "BLUES1")
    }

    func testStoringAnEmptyCodeAfterATeamTellsTheWatchNobody() {
        let store = store()
        store.store("BLUES1", aliases: [:])
        store.store("", aliases: [:])
        XCTAssertEqual(told, ["BLUES1", ""])
        XCTAssertEqual(store.code, "")
    }

    func testANewCodeForTheTeamTellsTheWatchTheNewOne() {
        let store = store()
        store.store("OLD111", aliases: [:])
        clock = Date(timeIntervalSince1970: 2_000)
        store.store("NEW222", aliases: ["OLD111": "NEW222"])
        XCTAssertEqual(told, ["OLD111", "NEW222"])
        XCTAssertEqual(store.chosenAt, Date(timeIntervalSince1970: 1_000), "the same team under another code isn't a new choice")
    }

    func testStoringTheSameCodeAgainTellsNobody() {
        let store = store()
        store.store("BLUES1", aliases: [:])
        store.store("BLUES1", aliases: [:])
        XCTAssertEqual(told, ["BLUES1"])
    }

    func testAnotherTeamIsANewChoiceWithItsDate() {
        let store = store()
        store.store("BLUES1", aliases: [:])
        clock = Date(timeIntervalSince1970: 2_000)
        store.store("REDS22", aliases: [:])
        XCTAssertEqual(store.chosenAt, Date(timeIntervalSince1970: 2_000))
    }

    func testAListWithoutTheChosenTeamMovesToTheFirstOnItAndAnEmptyOneToNobody() {
        let store = store()
        store.store("BLUES1", aliases: [:])
        store.followMemberships(["REDS22", "BLUES1"], aliases: [:])
        XCTAssertEqual(store.code, "BLUES1", "still on the list")
        store.followMemberships(["REDS22"], aliases: [:])
        XCTAssertEqual(store.code, "REDS22")
        clock = Date(timeIntervalSince1970: 2_000)
        store.followMemberships([], aliases: [:])
        XCTAssertEqual(store.code, "")
        XCTAssertEqual(store.chosenAt, clock)
        XCTAssertEqual(told, ["BLUES1", "REDS22", ""])
    }
}
