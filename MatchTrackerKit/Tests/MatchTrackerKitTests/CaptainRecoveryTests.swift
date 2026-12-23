import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// The captain being told about a new phone that asks to take over, and objecting, against a stubbed server.
final class CaptainRecoveryTests: XCTestCase {
    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "secret",
                         session: URLSession(configuration: config))
    }

    private let english = Locale(identifier: "en_US")
    private let london = TimeZone(identifier: "Europe/London")!
    private let christmas = Date(timeIntervalSince1970: 1_798_156_800) // 2026-12-25 00:00 UTC

    func testObjectingPostsTheMemberIDToTheRecoveryRoute() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 204, body: "") }
        try await makeClient().objectToCaptainRecovery(memberID: "member-7", teamCode: "K7QM2P")
        let sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertEqual(sent.request.url?.path, "/teams/K7QM2P/captain-recovery/objection")
        XCTAssertEqual(String(decoding: sent.body ?? Data(), as: UTF8.self), #"{"member_id":"member-7"}"#)
    }
    // MARK: What the captain is told

    private func team(_ recovery: String?) throws -> TeamInfo {
        let field = recovery.map { #","captain_recovery":\#($0)"# } ?? ""
        return try APIClient.jsonDecoder().decode(TeamInfo.self, from: Data(#"{"name":"Rovers","members":[]\#(field)}"#.utf8))
    }

    func testTheTeamsAnswerCarriesTheRequestOnlyWhenItHasOne() throws {
        XCTAssertNil(try team(nil).captainRecovery)
        XCTAssertNil(try team("null").captainRecovery)
        let full = try XCTUnwrap(team(#"{"member_id":"m-9","player_name":"Sam","requested_at":"2026-12-22T09:00:00Z","first_confirmed_at":"2026-12-22T10:00:00Z","earliest_action_at":"2026-12-25T10:00:00.250Z","objected_at":null}"#).captainRecovery)
        XCTAssertEqual(full.memberID, "m-9")
        XCTAssertEqual(full.playerName, "Sam")
        XCTAssertEqual(full.earliestActionAt, Date(timeIntervalSince1970: 1_798_192_800.25))
        XCTAssertNil(full.objectedAt)
        XCTAssertEqual(try XCTUnwrap(team(#"{"member_id":"m-9"}"#).captainRecovery), CaptainRecovery(memberID: "m-9"))
    }

    func testABadValueNeverLosesTheTeam() throws {
        let bad = try team(#"{"member_id":"m-9","player_name":5,"earliest_action_at":"soon","objected_at":[1]}"#)
        XCTAssertEqual(bad.captainRecovery, CaptainRecovery(memberID: "m-9"))
        for value in [#"{"player_name":"Sam"}"#, #"{"member_id":4}"#, "[]", "\"open\"", "7"] {
            let lost = try team(value)
            XCTAssertNil(lost.captainRecovery, value)
            XCTAssertEqual(lost.name, "Rovers", value)
        }
    }

    private func notice(_ recovery: CaptainRecovery, members: [TeamInfo.Member] = [], teamName: String?) -> CaptainRecoveryNotice? {
        CaptainRecoveryNotice(team: TeamInfo(members: members, captainRecovery: recovery), teamName: teamName)
    }

    func testTheNoticeSaysWhatToDoUntilTheCaptainObjects() {
        let open = notice(CaptainRecovery(memberID: "m-9", playerName: "Sam Rivera", earliestActionAt: christmas), teamName: "Maple Rovers")
        XCTAssertEqual(open?.lines(locale: english, timeZone: london), [
            "Someone asked to take over as captain of Maple Rovers from a new phone.",
            "It uses the name Sam Rivera.",
            "If that isn't you, tap Object. If it's your new phone, approve it if it's waiting, then use Make Someone Else Captain in Manage Team.",
            "Unless you object, we can make the change from Friday, December 25, 2026 at 12:00\u{202F}AM."])
        XCTAssertEqual(open?.isObjected, false)
        let simple = notice(CaptainRecovery(memberID: "m-9"), teamName: nil)
        XCTAssertEqual(simple?.lines(), ["Someone asked to take over as captain of your team from a new phone.",
                                         "If that isn't you, tap Object. If it's your new phone, approve it if it's waiting, then use Make Someone Else Captain in Manage Team."])
    }

    func testAPhoneAlreadyOnTheRosterHasNothingLeftToApprove() {
        let onRoster = notice(CaptainRecovery(memberID: "m-9"), members: [.init(memberID: "m-1", role: "captain"), .init(memberID: "m-9", role: "player")], teamName: "Rovers")
        XCTAssertEqual(onRoster?.lines().last, "If that isn't you, tap Object. If it's your new phone, use Make Someone Else Captain in Manage Team.")
        let someoneElse = notice(CaptainRecovery(memberID: "m-9"), members: [.init(memberID: "m-1", role: "captain")], teamName: "Rovers")
        XCTAssertTrue(someoneElse?.lines().last?.contains("approve it if it's waiting, then") ?? false)
    }

    func testAnObjectedRequestHasNoButtonTextAndNoDate() {
        let objected = notice(CaptainRecovery(memberID: "m-9", earliestActionAt: christmas, objectedAt: christmas), teamName: "Rovers")
        XCTAssertEqual(objected?.isObjected, true)
        XCTAssertEqual(objected?.lines(locale: english, timeZone: london), ["Someone asked to take over as captain of Rovers from a new phone.",
                                                                           "The team's captain has objected. We won't make that phone captain."])
    }

    func testTheNameIsOnlyAClaimAndNoNameIsNoClaim() {
        for name in [nil, "", "  ", "No name"] {
            let shown = notice(CaptainRecovery(memberID: "m-9", playerName: name), teamName: "Rovers")
            XCTAssertFalse(shown?.lines().contains { $0.contains("It uses the name") } ?? true, name ?? "nil")
        }
        XCTAssertNil(CaptainRecoveryNotice(team: TeamInfo(), teamName: "Rovers"))
        XCTAssertNil(CaptainRecoveryNotice(team: nil, teamName: "Rovers"))
    }

    func testHandingTheTeamOverTakesTheNoticeAwayAtOnce() {
        let team = TeamInfo(myMemberID: "m-1", members: [.init(memberID: "m-1", role: "captain"), .init(memberID: "m-2", role: "player"), .init(memberID: "m-9", role: "player")],
                            captainRecovery: CaptainRecovery(memberID: "m-9"))
        let after = MakeCaptain.afterHandingOver(team, to: "m-2")
        XCTAssertNil(after.captainRecovery)
        XCTAssertNil(CaptainRecoveryNotice(team: after, teamName: "Rovers"))
        XCTAssertNotNil(MakeCaptain.afterHandingOver(team, to: "m-404").captainRecovery, "a member the team doesn't have changes nothing")
    }

    // MARK: Objecting

    func testObjectingShowsAtOnceAndOnlyForThatRequest() throws {
        let before = TeamInfo(members: [], captainRecovery: CaptainRecovery(memberID: "m-9"))
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let after = CaptainRecoveryObjection.applied(to: before, memberID: "m-9", at: now)
        XCTAssertEqual(after.captainRecovery?.objectedAt, now)
        XCTAssertEqual(CaptainRecoveryObjection.applied(to: before, memberID: "m-1", at: now), before)
        XCTAssertEqual(CaptainRecoveryObjection.applied(to: TeamInfo(), memberID: "m-9", at: now), TeamInfo())
        XCTAssertEqual(CaptainRecoveryObjection.applied(to: after, memberID: "m-9", at: now.addingTimeInterval(60)).captainRecovery?.objectedAt, now)
    }

    func testAnErrorIsOnlyAFailureIfTheTeamDoesntShowTheObjection() {
        let objected = TeamInfo(members: [], captainRecovery: CaptainRecovery(memberID: "m-9", objectedAt: christmas))
        let open = TeamInfo(members: [], captainRecovery: CaptainRecovery(memberID: "m-9"))
        let lost = URLError(.timedOut)
        XCTAssertEqual(CaptainRecoveryObjection.outcome(of: lost, team: objected, memberID: "m-9"), .done)
        XCTAssertEqual(CaptainRecoveryObjection.outcome(of: lost, team: open, memberID: "m-9"), .failed(message: nil))
        XCTAssertEqual(CaptainRecoveryObjection.outcome(of: lost, team: nil, memberID: "m-9"),
                       .failed(message: "We couldn't confirm it. When you have a connection, try again."))
        XCTAssertEqual(CaptainRecoveryObjection.outcome(of: lost, team: objected, memberID: "m-1"), .failed(message: nil), "another request's objection isn't this one's")
    }

    func testTheRefusalsHavePlainLinesAndReadTheTeamAgain() {
        let notCaptain = CaptainRecoveryObjection.Refusal(APIError.rejected(status: 403, reason: "not_captain"))
        XCTAssertEqual(notCaptain.message, "You're not this team's captain any more.")
        let unknown = CaptainRecoveryObjection.Refusal(APIError.rejected(status: 404, reason: "unknown_recovery"))
        XCTAssertEqual(unknown.message, "This request isn't waiting any more.")
        XCTAssertTrue(notCaptain.refreshesTeam && unknown.refreshesTeam)
        for error in [APIError.rejected(status: 404, reason: "not_captain"), APIError.rejected(status: 500, reason: nil), APIError.httpStatus(403)] {
            let other = CaptainRecoveryObjection.Refusal(error)
            XCTAssertNil(other.message)
            XCTAssertFalse(other.refreshesTeam)
        }
        XCTAssertEqual(CaptainRecoveryObjection.outcome(of: APIError.rejected(status: 403, reason: "not_captain"), team: TeamInfo(), memberID: "m-9"),
                       .failed(message: "You're not this team's captain any more."))
    }

    // MARK: Teams the captain isn't looking at

    private func asking(_ memberID: String, objectedAt: Date? = nil, earliest: Date? = nil) -> TeamInfo {
        TeamInfo(members: [], captainRecovery: CaptainRecovery(memberID: memberID, earliestActionAt: earliest, objectedAt: objectedAt))
    }

    func testEachTeamWithARequestNotObjectedToCountsOnce() {
        var alerts = CaptainRecoveryAlerts()
        alerts.learn(from: asking("m-1"), code: "AAA111")
        alerts.learn(from: asking("m-2"), code: "BBB222")
        alerts.learn(from: asking("m-3", objectedAt: christmas), code: "CCC333")
        alerts.learn(from: TeamInfo(), code: "DDD444")
        XCTAssertEqual(alerts.count, 2)
        alerts.learn(from: asking("m-4"), code: "AAA111")
        XCTAssertEqual(alerts.count, 2, "a newer request of the same team doesn't count twice")
        XCTAssertEqual(alerts.codes(besides: "AAA111"), ["BBB222"])
        XCTAssertEqual(alerts.codes(besides: "ZZZ999"), ["AAA111", "BBB222"])
    }

    func testARequestGoesWhenObjectedToHandedOverOrLeftOrGoneFromTheAnswer() {
        var alerts = CaptainRecoveryAlerts()
        for code in ["AAA111", "BBB222", "CCC333", "DDD444"] { alerts.learn(from: asking("m-\(code)"), code: code) }
        alerts.clear("AAA111")
        XCTAssertEqual(alerts.count, 3)
        alerts.learn(from: asking("m-BBB222", objectedAt: christmas), code: "BBB222")
        alerts.learn(from: TeamInfo(), code: "CCC333")
        XCTAssertEqual(alerts.codes(besides: ""), ["DDD444"])
        alerts.keep(only: ["EEE555"])
        XCTAssertEqual(alerts.count, 0)
    }

    func testTheLineForAnotherTeam() {
        XCTAssertEqual(CaptainRecoveryAlerts.line(teamName: "Tuesday Rovers"), "Someone asked to take over as captain of Tuesday Rovers.")
        XCTAssertEqual(CaptainRecoveryAlerts.line(teamName: " "), "Someone asked to take over as captain of another of your teams.")
        XCTAssertEqual(CaptainRecoveryAlerts.line(teamName: nil), "Someone asked to take over as captain of another of your teams.")
    }

    // MARK: A read that began before the objection

    func testAnObjectionAlreadyMadeIsKeptOnTheSameRequestOnly() {
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let older = asking("m-9", earliest: christmas)
        let request = CaptainRecoveryObjection.Request(memberID: "m-9", earliestActionAt: christmas)
        XCTAssertEqual(CaptainRecoveryObjection.keeping(older, objectedTo: [request], at: now).captainRecovery?.objectedAt, now)
        XCTAssertNil(CaptainRecoveryObjection.keeping(asking("m-1", earliest: christmas), objectedTo: [request], at: now).captainRecovery?.objectedAt, "another phone is a new request")
        XCTAssertNil(CaptainRecoveryObjection.keeping(older, objectedTo: [], at: now).captainRecovery?.objectedAt)
        let already = asking("m-9", objectedAt: christmas, earliest: christmas)
        XCTAssertEqual(CaptainRecoveryObjection.keeping(already, objectedTo: [request], at: now), already, "the server's date stands")
        XCTAssertEqual(CaptainRecoveryObjection.keeping(TeamInfo(), objectedTo: [request], at: now), TeamInfo())
    }

    func testTheSamePhoneAskingAgainLaterIsANewRequestWithItsButton() throws {
        let id = "again-\(UUID().uuidString)"
        let first = asking(id, earliest: christmas)
        let notice = CaptainRecoveryNotice(team: first, teamName: "Rovers")
        CaptainRecoveryObjection.remember(try XCTUnwrap(notice).request)
        XCTAssertTrue(CaptainRecoveryNotice(team: CaptainRecoveryObjection.keeping(first), teamName: "Rovers")?.isObjected ?? false)
        let later = asking(id, earliest: christmas.addingTimeInterval(86_400))
        XCTAssertEqual(CaptainRecoveryNotice(team: CaptainRecoveryObjection.keeping(later), teamName: "Rovers")?.isObjected, false)
        XCTAssertEqual(CaptainRecoveryNotice(team: CaptainRecoveryObjection.keeping(asking(id)), teamName: "Rovers")?.isObjected, false, "no date at all is another one too")
    }
}
