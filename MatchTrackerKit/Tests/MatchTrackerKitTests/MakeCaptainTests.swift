import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// A captain handing the team to a teammate, against a stubbed server.
final class MakeCaptainTests: XCTestCase {
    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "secret",
                         session: URLSession(configuration: config))
    }

    private func team(me: String?, roles: [String: String]) -> TeamInfo {
        TeamInfo(myMemberID: me, members: roles.sorted { $0.key < $1.key }.map { .init(memberID: $0.key, role: $0.value) })
    }

    // MARK: Who can be chosen

    private let day: TimeInterval = 86_400
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    private func roster(me: String? = "m-1", _ members: [TeamInfo.Member]) -> TeamInfo {
        TeamInfo(myMemberID: me, members: members)
    }

    private func member(_ id: String, _ role: String = "player", name: String?, joined: TimeInterval?, matches: Int?) -> TeamInfo.Member {
        TeamInfo.Member(memberID: id, role: role, playerName: name, joinedAt: joined.map { now.addingTimeInterval($0 * day) }, matchesShared: matches)
    }

    func testCandidatesAreNewestFirstWithoutTheCaptainOrTheirOwnEntry() {
        let team = roster([member("m-1", "captain", name: "Sam", joined: -90, matches: 9),
                           member("m-2", name: "Maya", joined: -30, matches: 5),
                           member("m-3", name: "Priya", joined: -2, matches: 1),
                           member("m-4", "coach", name: "Lou", joined: -10, matches: 0)])
        let candidates = MakeCaptain.candidates(on: team)
        XCTAssertEqual(candidates.map(\.memberID), ["m-3", "m-4", "m-2"])
        XCTAssertEqual(candidates.map(\.matchesText), ["1 match", "No matches yet", "5 matches"])
    }

    func testTwoEntriesWithOneNameCanBeToldApartAndTheOneLikeYoursIsSaid() {
        let team = roster([member("m-1", "captain", name: "Sam Rivera", joined: -90, matches: 9),
                           member("m-2", name: "sam rivera ", joined: 0, matches: 0),
                           member("m-3", name: "Maya", joined: -5, matches: 2),
                           member("m-4", name: "Maya", joined: -3, matches: 3)])
        let candidates = MakeCaptain.candidates(on: team)
        XCTAssertEqual(candidates.map(\.memberID), ["m-2", "m-4", "m-3"])
        XCTAssertEqual(candidates.map(\.hasYourName), [true, false, false])
        XCTAssertEqual(candidates.map(\.hasSameNameAsAnother), [true, true, true], "the new phone shares the captain's name too")
        XCTAssertEqual(candidates[1].name, "Maya")
    }

    func testAMemberWithNoNameOrNoDatesIsStillListedLast() {
        let team = roster([member("m-1", "captain", name: "Sam", joined: nil, matches: nil),
                           member("m-3", name: nil, joined: nil, matches: nil),
                           member("m-2", name: "  ", joined: nil, matches: nil),
                           member("m-4", name: "Maya", joined: -400, matches: nil)])
        let candidates = MakeCaptain.candidates(on: team)
        XCTAssertEqual(candidates.map(\.memberID), ["m-4", "m-2", "m-3"])
        XCTAssertNil(candidates[1].name)
        XCTAssertNil(candidates[1].matchesText)
        XCTAssertEqual(candidates[1].question, "Make this player captain?")
        XCTAssertEqual(candidates[0].question, "Make Maya captain?")
        XCTAssertFalse(candidates[1].hasSameNameAsAnother, "two with no name are not the same name")
        XCTAssertFalse(candidates[1].hasYourName)
    }

    func testPlayersOwnNameCanComeFromTheCallerWhenTheRosterLacksIt() {
        let team = roster([member("m-1", "captain", name: nil, joined: nil, matches: nil), member("m-2", name: "Sam", joined: -1, matches: 0)])
        XCTAssertEqual(MakeCaptain.candidates(on: team).map(\.hasYourName), [false])
        XCTAssertEqual(MakeCaptain.candidates(on: team, playerName: "SAM").map(\.hasYourName), [true])
    }

    func testNobodyIsOfferedUnlessThisPlayerIsTheCaptainAndSomeoneElseHasJoined() {
        XCTAssertTrue(MakeCaptain.candidates(on: nil).isEmpty)
        XCTAssertTrue(MakeCaptain.candidates(on: roster([member("m-1", name: "Sam", joined: nil, matches: nil), member("m-2", "captain", name: "Maya", joined: nil, matches: nil)])).isEmpty)
        XCTAssertTrue(MakeCaptain.candidates(on: roster(me: nil, [member("m-1", "captain", name: "Sam", joined: nil, matches: nil), member("m-2", name: "Maya", joined: nil, matches: nil)])).isEmpty)
        XCTAssertTrue(MakeCaptain.candidates(on: roster([member("m-1", "captain", name: "Sam", joined: nil, matches: nil)])).isEmpty, "nobody joined yet")
    }

    func testTheRosterDecodesWhateverItSaysAboutEachMember() throws {
        let info = try APIClient.jsonDecoder().decode(TeamInfo.self, from: Data("""
        {"my_member_id": "m-1", "members": [
          {"member_id": "m-1", "role": "captain", "player_name": "Sam", "joined_at": "2026-12-01T10:00:00Z", "matches_shared": 4},
          {"member_id": "m-2", "role": "player"},
          {"member_id": "m-3", "role": "player", "player_name": 7, "joined_at": "soon", "matches_shared": "many"},
          {"member_id": "m-4", "role": "player", "player_name": null, "joined_at": null, "matches_shared": null}]}
        """.utf8))
        XCTAssertEqual(info.members.count, 4)
        XCTAssertEqual(info.members[0].playerName, "Sam")
        XCTAssertNotNil(info.members[0].joinedAt)
        XCTAssertEqual(info.members[0].matchesShared, 4)
        for member in info.members.dropFirst() {
            XCTAssertNil(member.playerName)
            XCTAssertNil(member.joinedAt)
            XCTAssertNil(member.matchesShared)
        }
    }

    func testItCanBeUsedOnATeamWhoseAnswerNamesMembersByID() {
        XCTAssertTrue(MakeCaptain.isAvailable(on: roster([member("m-1", "captain", name: nil, joined: nil, matches: nil)])))
        XCTAssertFalse(MakeCaptain.isAvailable(on: roster(me: nil, [member("m-1", "captain", name: nil, joined: nil, matches: nil)])))
        XCTAssertFalse(MakeCaptain.isAvailable(on: TeamInfo(name: "Red Dragons", myMemberID: "m-1")))
        XCTAssertFalse(MakeCaptain.isAvailable(on: nil))
    }

    // MARK: Wording

    func testTheMessageGivesTheDateOnlyWhenTwoEntriesShareTheName() {
        let locale = Locale(identifier: "en_GB"), utc = TimeZone(identifier: "UTC")!
        let joined = Date(timeIntervalSince1970: 1_798_000_000)   // 23 December 2026, UTC
        let alone = MakeCaptain.Candidate(memberID: "m-2", name: "Maya", joinedAt: joined, matchesShared: 1, hasYourName: false, hasSameNameAsAnother: false)
        var twin = alone
        twin.hasSameNameAsAnother = true
        let base = "You'll stop being captain. Only the new captain can change that."
        XCTAssertEqual(alone.consequence(locale: locale, timeZone: utc), base)
        XCTAssertEqual(twin.consequence(locale: locale, timeZone: utc), base + " This entry joined 23 December 2026.")
        twin.joinedAt = nil
        XCTAssertEqual(twin.consequence(locale: locale, timeZone: utc), base)
    }

    // MARK: Once it is done, or may be

    func testTheCaptainIsAPlayerAtOnceAndTheOtherEntryIsCaptain() {
        let team = roster([member("m-1", "captain", name: "Sam", joined: nil, matches: nil), member("m-2", name: "Sam", joined: nil, matches: nil),
                           member("m-3", "coach", name: "Lou", joined: nil, matches: nil)])
        let after = MakeCaptain.afterHandingOver(team, to: "m-2")
        XCTAssertFalse(after.isCaptain)
        XCTAssertTrue(after.isCaptain(memberID: "m-2"))
        XCTAssertFalse(after.isCaptain(memberID: "m-1"))
        XCTAssertEqual(after.members.map(\.role), ["player", "captain", "coach"])
        XCTAssertTrue(MakeCaptain.candidates(on: after).isEmpty)
    }

    func testItIsDoneWhenTheTeamReadAgainNamesThatMemberCaptain() {
        let after = roster([member("m-1", name: "Sam", joined: nil, matches: nil), member("m-2", "captain", name: "Sam", joined: nil, matches: nil)])
        XCTAssertTrue(MakeCaptain.isDone(on: after, memberID: "m-2"))
        XCTAssertFalse(MakeCaptain.isDone(on: after, memberID: "m-1"), "same name, other entry")
        XCTAssertFalse(MakeCaptain.isDone(on: nil, memberID: "m-2"))
    }

    // MARK: The request

    func testAFailedCallIsJudgedByTheTeamAsReadSince() {
        let before = team(me: "m-1", roles: ["m-1": "captain", "m-2": "player"])
        let after = team(me: "m-1", roles: ["m-1": "player", "m-2": "captain"])
        let someoneElse = team(me: "m-1", roles: ["m-1": "player", "m-2": "player", "m-3": "captain"])
        let refused = APIError.rejected(status: 403, reason: "not_captain")
        let lost = URLError(.timedOut)
        func outcome(_ error: Error, _ team: TeamInfo?) -> MakeCaptain.Outcome { MakeCaptain.outcome(of: error, team: team, memberID: "m-2") }

        XCTAssertEqual(outcome(lost, after), .done, "the answer was lost, not the handover")
        XCTAssertEqual(outcome(refused, after), .done, "a second try is refused because the first one worked")
        XCTAssertEqual(outcome(refused, someoneElse), .failed(message: "You're not this team's captain any more."))
        XCTAssertEqual(outcome(refused, nil), .failed(message: "You're not this team's captain any more."))
        XCTAssertEqual(outcome(lost, before), .failed(message: nil))
        XCTAssertEqual(outcome(lost, nil), .failed(message: "We couldn't confirm it. When you have a connection, try again."))
    }

    func testTheServersNoNameIsNotAName() {
        let team = TeamInfo(myMemberID: "m-1", members: [.init(memberID: "m-1", role: "captain", playerName: "No name"),
                                                         .init(memberID: "m-2", role: "player", playerName: "No name")])
        let candidate = MakeCaptain.candidates(on: team).first
        XCTAssertEqual(candidate?.question, "Make this player captain?")
        XCTAssertNil(candidate?.name)
        XCTAssertEqual(candidate?.hasYourName, false)
    }

    func testATeamThatMemberIsNotInKeepsItsCaptain() {
        let other = team(me: "m-1", roles: ["m-1": "captain", "m-3": "player"])
        XCTAssertEqual(MakeCaptain.afterHandingOver(other, to: "m-2"), other)
    }

    func testItPostsTheMemberIDToTheTeamsCaptainRoute() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 204, body: "") }
        try await makeClient().makeCaptain(memberID: "m-2", teamCode: "K7QM2P")
        let sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertEqual(sent.request.url?.path, "/teams/K7QM2P/captain")
        XCTAssertEqual(String(decoding: sent.body ?? Data(), as: UTF8.self), #"{"member_id":"m-2"}"#)
    }

    // MARK: The refusals

    private func refusal(_ status: Int, _ body: String) async -> MakeCaptain.Refusal? {
        RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
        do {
            try await makeClient().makeCaptain(memberID: "m-2", teamCode: "K7QM2P")
            return nil
        } catch {
            return MakeCaptain.Refusal(error)
        }
    }

    func testEachRefusalHasItsOwnMessage() async throws {
        let notCaptainAnswer = await refusal(403, #"{"reason": "not_captain"}"#)
        let notCaptain = try XCTUnwrap(notCaptainAnswer)
        XCTAssertEqual(notCaptain, .notCaptain)
        XCTAssertEqual(notCaptain.message, "You're not this team's captain any more.")
        XCTAssertTrue(notCaptain.refreshesTeam)

        let unknownMemberAnswer = await refusal(404, #"{"reason": "unknown_member"}"#)
        let unknownMember = try XCTUnwrap(unknownMemberAnswer)
        XCTAssertEqual(unknownMember, .unknownMember)
        XCTAssertEqual(unknownMember.message, "This player isn't on the team any more.")
        XCTAssertTrue(unknownMember.refreshesTeam)
    }

    func testAnyOtherAnswerLeavesTheUsualLineAndKeepsTheTeamAsItIs() async throws {
        let answers: [(Int, String)] = [(400, #"{"reason": "invalid_member_id"}"#), (404, #"{"reason": "not_found"}"#), (404, "{}"),
                                        (404, "<html>"), (403, #"{"reason": "unknown_member"}"#), (404, #"{"reason": "not_captain"}"#),
                                        (500, "{}"), (429, "{}")]
        for (status, body) in answers {
            let answer = await refusal(status, body)
            let other = try XCTUnwrap(answer, "\(status) \(body)")
            XCTAssertEqual(other, .other, "\(status) \(body)")
            XCTAssertNil(other.message)
            XCTAssertFalse(other.refreshesTeam)
        }
        XCTAssertEqual(MakeCaptain.Refusal(URLError(.notConnectedToInternet)), .other)
    }
}
