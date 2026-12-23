import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// A team the server can't find is kept, and nothing makes a new one by itself.
final class TeamNotFoundTests: XCTestCase {
    private let deviceID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    private func client() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "s3cret",
                         session: URLSession(configuration: config))
    }

    private func plan(_ suite: String) -> TeamJoinPlan { TeamJoinPlan(defaults: UserDefaults(suiteName: suite)!) }

    private func posts() -> [String] {
        RoutedURLProtocol.requests.filter { $0.request.httpMethod == "POST" }.map { $0.request.url?.path ?? "" }
    }

    // MARK: What the player is told

    func testTheNoticeDependsOnWhoStartedTheTeamAndWhetherTheServerKnewIt() {
        func notice(started: Bool, known: Bool?) -> TeamNotFoundNotice {
            TeamNotFoundNotice.notice(for: TeamMembership(code: "KEY111", startedHere: started, isKnownToServer: known), playerName: "Sam")
        }
        XCTAssertEqual(notice(started: true, known: false), .mayStartAgain)
        XCTAssertEqual(notice(started: true, known: nil), .askCaptainOrContactSupport, "not recorded counts as known")
        XCTAssertEqual(notice(started: true, known: true), .askCaptainOrContactSupport)
        XCTAssertEqual(notice(started: false, known: false), .askForNewInvite)
        XCTAssertEqual(notice(started: false, known: nil), .askCaptainForCurrentCode)
        XCTAssertEqual(notice(started: false, known: true), .askCaptainForCurrentCode)
        XCTAssertTrue(TeamNotFoundNotice.mayStartAgain.offersStartingAgain)
        XCTAssertFalse(TeamNotFoundNotice.askCaptainOrContactSupport.offersStartingAgain)
    }

    func testTheFirstPassMarksConfirmedTeamsKnownAndTeamsStartedHereAndNeverConfirmedNotKnown() {
        let held = [TeamMembership(code: "AAA111", startedHere: true),                      // confirmed
                    TeamMembership(code: "BBB222", startedHere: true),                      // started here, never confirmed
                    TeamMembership(code: "CCC333", startedHere: false),                     // somebody else's, never confirmed
                    TeamMembership(code: "DDD444", status: .pending, startedHere: true),    // waiting
                    TeamMembership(code: "EEE555", startedHere: true, isKnownToServer: true)]
        let marked = TeamKnownToServer.firstMarking(held, confirmed: ["AAA111"], playerName: "Sam")
        XCTAssertEqual(marked.map(\.isKnownToServer), [true, false, nil, nil, true])
        // The team marked not known is the one offered Start Again; the confirmed one is not.
        XCTAssertEqual(TeamNotFoundNotice.notice(for: marked[1], playerName: "Sam"), .mayStartAgain)
        XCTAssertEqual(TeamNotFoundNotice.notice(for: marked[0], playerName: "Sam"), .askCaptainOrContactSupport)
    }

    func testASecondLaunchWithNothingConfirmedMarksNothing() {
        let held = [TeamMembership(code: "BBB222", startedHere: true)]
        XCTAssertEqual(TeamKnownToServer.firstMarkingOnce(held, confirmed: [], playerName: "Sam", hasRun: false)?.map(\.isKnownToServer), [false])
        XCTAssertNil(TeamKnownToServer.firstMarkingOnce(held, confirmed: [], playerName: "Sam", hasRun: true))
        // Marked true by the first pass, a later launch with confirmed emptied doesn't take it back.
        let known = [TeamMembership(code: "BBB222", startedHere: true, isKnownToServer: true)]
        XCTAssertNil(TeamKnownToServer.firstMarkingOnce(known, confirmed: [], playerName: "Sam", hasRun: true))
        XCTAssertEqual(TeamKnownToServer.firstMarking(known, confirmed: [], playerName: "Sam").map(\.isKnownToServer), [true])
    }

    func testATeamMarkedNotKnownBecomesKnownWhenTheServersListHasIt() {
        let held = [TeamMembership(code: "BBB222", startedHere: true, isKnownToServer: false), TeamMembership(code: "CCC333", isKnownToServer: false)]
        let rows = [DeviceTeam(teamCode: "bbb222", status: .active), DeviceTeam(teamCode: "CCC333", status: .pending)]
        XCTAssertEqual(TeamKnownToServer.marking(held, listedActive: rows).map(\.isKnownToServer), [true, false])
    }

    // MARK: Requests

    func testA404OnJoiningSendsNoRequestToMakeATeamAndNothingMoreAfterARelaunch() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"team_not_found"}"#) }
        let suite = "TeamNotFoundTests-\(UUID())"
        let team = TeamMembership(code: "KEY111", joinCode: "JOIN22", startedHere: true, isKnownToServer: false)

        let first = await TeamJoiner.join(team, playerName: "Sam", client: client(), plan: plan(suite))
        guard case .notFound(.mayStartAgain)? = first else { return XCTFail("\(String(describing: first))") }
        XCTAssertEqual(posts(), ["/devices/\(deviceID.uuidString)/teams"], "the join, and no POST /teams")

        // A launch later: a new plan over the same storage.
        let again = await TeamJoiner.join(team, playerName: "Sam", client: client(), plan: plan(suite))
        XCTAssertNil(again)
        XCTAssertEqual(RoutedURLProtocol.requests.count, 1, "nothing at all was sent")

        // A new invite code is asked about, and still makes nothing.
        var changed = team
        changed.joinCode = "NEW333"
        _ = await TeamJoiner.join(changed, playerName: "Sam", client: client(), plan: plan(suite))
        XCTAssertEqual(posts().filter { $0 == "/teams" }.count, 0)
        XCTAssertEqual(RoutedURLProtocol.requests.count, 2)
    }

    func testAJoinThatSucceedsIsForgottenByThePlan() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"team_code":"KEY111","join_code":"JOIN22"}"#) }
        let teamPlan = plan("TeamNotFoundTests-\(UUID())")
        teamPlan.record(APIError.teamNotFound, for: "KEY111", joinCode: "JOIN22")
        XCTAssertFalse(teamPlan.mayTry("KEY111", joinCode: "JOIN22"), "refused for that invite code")
        // A new invite code is asked about; the join that follows is the answer to the refusal.
        let result = await TeamJoiner.join(TeamMembership(code: "KEY111", joinCode: "NEW333"), playerName: "Sam", client: client(), plan: teamPlan)
        guard case .joined(let joined)? = result else { return XCTFail() }
        XCTAssertEqual(joined.teamCode, "KEY111")
        XCTAssertFalse(teamPlan.isNotFound("KEY111"))
        XCTAssertTrue(teamPlan.mayTry("KEY111", joinCode: "JOIN22"), "the refusal is forgotten")
    }

    func testOneConfirmedTapSendsExactlyOneRequestToMakeATeamAndTheSameKeyAfterALostAnswer() async throws {
        let attempts = Counter()
        RoutedURLProtocol.reset { request, _ in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("POST", "/teams"):
                return attempts.next() == 1 ? .failing(.timedOut)
                    : .init(status: 201, body: #"{"team":{"code":"NEW333","team_code":"KEY444","join_code":"NEW333","name":"Reds"}}"#)
            default: return .init(status: 200, body: #"{"team_code":"KEY444","join_code":"NEW333"}"#)
            }
        }
        let key = UUID()

        do { _ = try await TeamStartAgain.start(name: "Reds", idempotencyKey: key, client: client()); XCTFail("the answer was lost") } catch {}
        XCTAssertEqual(posts().filter { $0 == "/teams" }.count, 1, "one tap, one request")

        let started = try await TeamStartAgain.start(name: "Reds", idempotencyKey: key, client: client())
        XCTAssertEqual(started.created.teamCode, "KEY444")
        XCTAssertEqual(started.joined?.teamCode, "KEY444")
        let keys = RoutedURLProtocol.requests.filter { $0.request.url?.path == "/teams" }.map { $0.request.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(keys, [key.uuidString, key.uuidString], "a lost answer is asked again with the same key")
    }

    func testAskingAgainGivesTheNewRequestsReference() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 202, body: #"{"pending":true,"team_code":"KEY111","join_code":"JOIN22","member_id":"member-8"}"#) }
        let answer = await PendingRequest.askAgain(joinCode: "JOIN22", client: client())
        guard case .stillWaiting(memberID: "member-8") = answer else { return XCTFail("\(answer)") }
    }

    func testAskingAgainAboutAWaitingRequestAnswersNotFoundWithoutTurningItAway() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"team_not_found"}"#) }
        let answer = await PendingRequest.askAgain(joinCode: "JOIN22", client: client())
        guard case .notFound = answer else { return XCTFail("\(answer)") }
    }
}
