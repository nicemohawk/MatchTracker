import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// A teammate confirming a captain's new phone, and the link that brings them there, against a stubbed server.
final class CaptainConfirmationTests: XCTestCase {
    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "secret",
                         session: URLSession(configuration: config))
    }

    private let english = Locale(identifier: "en_US")
    private let london = TimeZone(identifier: "Europe/London")!
    private let christmas = Date(timeIntervalSince1970: 1_798_156_800) // 2026-12-25 00:00 UTC
    private let link = CaptainRequestLink(memberID: "member-7")!
    private let active = TeamMembership(code: "KEY111", joinCode: "JOIN22", name: "Maple Rovers", status: .active)

    private func json(_ body: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
    }

    // MARK: The calls

    func testConfirmingPostsOnlyWhatTheServerNeedsToTheReportsRoute() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 201, body: #"{"member_id":"member-7","first_confirmed_at":"2026-12-22T09:00:00Z","earliest_action_at":"2026-12-25T09:00:00Z"}"#) }
        let receipt = try await makeClient().confirmCaptain(memberID: "member-7", teamCode: "KEY111")
        let sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertTrue(try XCTUnwrap(sent.request.url?.path).hasSuffix("/reports"))
        let body = try json(String(decoding: sent.body ?? Data(), as: UTF8.self))
        XCTAssertEqual(body as? [String: String], ["target_type": "captain_recovery", "target_id": "member-7", "team_code": "KEY111"])
        XCTAssertEqual(receipt?.earliestActionAt, Date(timeIntervalSince1970: 1_798_189_200))
    }

    func testAnAnswerThatCantBeReadStillCountsAsConfirmedAndNeedsNoBody() async throws {
        for (status, body) in [(200, "{}"), (201, "<html>"), (200, #"{"earliest_action_at": 5}"#), (201, "")] {
            RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
            let receipt = try await makeClient().confirmCaptain(memberID: "m", teamCode: "K")
            XCTAssertNil(receipt?.earliestActionAt, body)
        }
    }
    // MARK: What a teammate is told

    private func problem(_ status: Int, _ body: String) async -> String? {
        RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
        do {
            _ = try await makeClient().confirmCaptain(memberID: "m", teamCode: "K")
            return "no error"
        } catch {
            return CaptainConfirmation.problem(for: error)
        }
    }

    func testEachRefusalHasItsOwnLine() async {
        let cases: [(Int, String, String)] = [
            (400, "cannot_confirm_self", "You can't confirm your own request."),
            (403, "not_a_member", "Only someone on this team can confirm this."),
            (403, "joined_after_request", "Only someone who was on the team before this request can confirm it."),
            (404, "unknown_request", "This request isn't waiting for this team. Check which team it's for, or ask them for a new link."),
            (409, "captain_objected", "The team's captain said this isn't them."),
            (409, "recovery_already_open", "Another request is already open for this team."),
            (429, "recovery_limit", "That phone's request can't be confirmed again yet. Ask them to contact us."),
        ]
        for (status, reason, line) in cases {
            let answer = await problem(status, "{\"reason\": \"\(reason)\", \"retry_after\": 3600}")
            XCTAssertEqual(answer, line, reason)
        }
    }

    func testAnythingElseGetsTheUsualLine() async {
        for (status, body) in [(400, #"{"reason": "invalid_field"}"#), (404, "{}"), (403, #"{"reason": "unknown_member"}"#),
                               (500, "{}"), (429, "{}"), (429, #"{"reason": "busy"}"#), (409, #"{"reason": "captain_objected_not"}"#)] {
            let answer = await problem(status, body)
            XCTAssertNil(answer, "\(status) \(body)")
        }
    }

    func testAnAnswerThatNeverCameSaysItCouldntBeConfirmed() {
        XCTAssertEqual(CaptainConfirmation.problem(for: URLError(.timedOut)), "We couldn't confirm it. Try again; confirming twice does no harm.")
        XCTAssertEqual(CaptainConfirmation.problem(for: URLError(.networkConnectionLost)), "We couldn't confirm it. Try again; confirming twice does no harm.")
    }

    func testOnlyAnActiveMemberWhoIsNotTheCaptainMayConfirm() {
        let player = TeamInfo(myMemberID: "me", members: [.init(memberID: "me", role: "player"), .init(memberID: "boss", role: "captain")])
        let captain = TeamInfo(myMemberID: "me", members: [.init(memberID: "me", role: "captain")])
        XCTAssertEqual(CaptainConfirmation.standing(in: active, team: player), .mayConfirm(teamName: "Maple Rovers"))
        XCTAssertEqual(CaptainConfirmation.standing(in: active, team: captain), .captain)
        XCTAssertEqual(CaptainConfirmation.standing(in: active, team: nil), .unknown)
        XCTAssertEqual(CaptainConfirmation.standing(in: nil, team: player), .notOnTeam)
        var waiting = active
        waiting.status = .pending
        XCTAssertEqual(CaptainConfirmation.standing(in: waiting, team: player), .notOnTeam)
        var second = active
        second.code = "OTHER1"
        XCTAssertEqual(CaptainConfirmation.teams(among: [waiting, active, second]).map(\.code), ["KEY111", "OTHER1"])
        XCTAssertEqual(CaptainConfirmation.team(among: [waiting, active], pickedCode: nil), active, "the only one")
        XCTAssertNil(CaptainConfirmation.team(among: [active, second], pickedCode: nil), "they have to pick")
        XCTAssertEqual(CaptainConfirmation.team(among: [active, second], pickedCode: "OTHER1"), second)
        XCTAssertNil(CaptainConfirmation.team(among: [waiting], pickedCode: "KEY111"))
    }

    func testTheTeamIsNamedByThisPhoneOrTheServer() {
        let team = TeamInfo(myMemberID: "me", members: [.init(memberID: "me", role: "player")])
        var unnamed = active
        unnamed.name = "  "
        XCTAssertEqual(CaptainConfirmation.standing(in: active, team: team), .mayConfirm(teamName: "Maple Rovers"))
        XCTAssertEqual(CaptainConfirmation.standing(in: unnamed, team: team), .mayConfirm(teamName: nil))
        // This phone has no name for the team: the server's roster has one.
        let named = TeamInfo(name: " Red Dragons ", myMemberID: "me", members: [.init(memberID: "me", role: "player")])
        XCTAssertEqual(CaptainConfirmation.standing(in: unnamed, team: named), .mayConfirm(teamName: "Red Dragons"))
        XCTAssertEqual(CaptainConfirmation.standing(in: active, team: named), .mayConfirm(teamName: "Maple Rovers"), "this phone's own name comes first")
        XCTAssertEqual(CaptainConfirmation.standing(in: unnamed, team: TeamInfo(name: "  ", myMemberID: "me", members: [.init(memberID: "me", role: "player")])), .mayConfirm(teamName: nil))
    }

    func testTheWarningAndTheThanks() {
        XCTAssertEqual(CaptainConfirmation.warningLines(teamName: "Maple Rovers"), [
            "Someone on a new phone says they're the captain of Maple Rovers. Only confirm if you've spoken to them yourself and they sent you this link.",
            "If the current captain doesn't object within three days, we can make that phone captain."])
        XCTAssertTrue(CaptainConfirmation.warningLines(teamName: nil)[0].hasPrefix("Someone on a new phone says they're the captain of this team."))
        XCTAssertEqual(CaptainConfirmation.thanksLines(receipt: nil), ["Thanks. You've confirmed it."])
        XCTAssertEqual(CaptainConfirmation.thanksLines(receipt: .init(earliestActionAt: christmas), locale: english, timeZone: london),
                       ["Thanks. You've confirmed it.", "If the captain doesn't object, we can make that phone captain from Friday, December 25, 2026 at 12:00\u{202F}AM."])
    }
    // MARK: The link, opened and pasted

    func testOpeningTheLinkIsRoutedBeforeInvitesAndInvitesAreUnchanged() throws {
        XCTAssertEqual(MatchTrackerLink(link.url), .confirmCaptain(link))
        XCTAssertEqual(MatchTrackerLink.confirmCaptain(link).url, link.url)
        let invite = TeamInvite(code: "K7QM2P", name: "Reds")
        XCTAssertEqual(MatchTrackerLink(try XCTUnwrap(invite.link)), .join(invite))
    }

    func testANameThatLooksLikeAnInviteIsLeftOutAndTheMessageStaysAnInviteToNobody() throws {
        var waiting = TeamMembership(code: "KEY111", joinCode: "JOIN22", name: "Rovers matchtracker-join://ABC123", status: .pending, requestMemberID: "member-7")
        waiting.name = "Rovers matchtracker-join://ABC123"
        let message = try XCTUnwrap(CaptainRequest.shareText(for: waiting, among: [waiting]))
        XCTAssertFalse(message.contains("ABC123"))
        XCTAssertTrue(message.contains("the captain of our team. Open this link:"))
        XCTAssertNil(TeamInvite(pasted: message))
        XCTAssertEqual(CaptainRequestLink(pasted: message), link)
    }

    func testATeamCalledAreaCodeStillGivesAMessageThatIsNoInviteAndHoldsTheLink() throws {
        let waiting = TeamMembership(code: "KEY111", joinCode: "JOIN22", name: "Area Code", status: .pending, requestMemberID: "member-7")
        let message = try XCTUnwrap(CaptainRequest.shareText(for: waiting, among: [waiting]))
        XCTAssertTrue(message.contains("the captain of Area Code. Open this link:"))
        XCTAssertNil(TeamInvite(pasted: message))
        XCTAssertEqual(CaptainRequestLink(pasted: message), link)
    }

    func testTheLinkCarriesOnlyTheMemberID() throws {
        XCTAssertEqual(link.url.absoluteString, "matchtracker-join://captain.recovery?member_id=member-7")
        let waiting = TeamMembership(code: "KEY111", joinCode: "JOIN22", name: "Maple Rovers", status: .pending, requestMemberID: "member-7")
        let message = try XCTUnwrap(CaptainRequest.shareText(for: waiting, among: [waiting]))
        XCTAssertFalse(message.contains("KEY111") || message.contains("JOIN22"), message)
    }

    func testALinkFromAnEarlierBuildConfirmsForTheTeamThisPhoneIsOn() async throws {
        let earlier = try XCTUnwrap(CaptainRequestLink(link: URL(string: "matchtracker-join://captain.recovery?team_code=OTHER1&member_id=member-7")!))
        XCTAssertEqual(earlier, link)
        XCTAssertEqual(earlier.url, link.url)
        let team = try XCTUnwrap(CaptainConfirmation.team(among: [active], pickedCode: nil))
        RoutedURLProtocol.reset { _, _ in .init(status: 201, body: "{}") }
        _ = try await makeClient().confirmCaptain(memberID: earlier.memberID, teamCode: team.code)
        let body = try json(String(decoding: XCTUnwrap(RoutedURLProtocol.requests.last?.body), as: UTF8.self))
        XCTAssertEqual(body as? [String: String], ["target_type": "captain_recovery", "target_id": "member-7", "team_code": "KEY111"])
    }

    func testAPastedMessageOrLinkOpensTheSameRequest() throws {
        XCTAssertEqual(CaptainRequestLink(pasted: link.url.absoluteString), link)
        XCTAssertEqual(CaptainRequestLink(pasted: "  Hi!\n\(link.url.absoluteString)\nthanks"), link)
        let odd = try XCTUnwrap(CaptainRequestLink(memberID: "a b&c=d+é 😀"))
        XCTAssertEqual(CaptainRequestLink(pasted: "Please: \(odd.url.absoluteString)"), odd)
        for text in ["", "KEY111", "matchtracker-join://KEY111", "Join Reds on Match Tracks.\nmatchtracker-join://KEY111?team=Reds\nTeam code: KEY111"] {
            XCTAssertNil(CaptainRequestLink(pasted: text), text)
        }
        // And an invite is still an invite, and the captain's message is still nothing to the invite field.
        XCTAssertEqual(TeamInvite(pasted: "KEY111")?.code, "KEY111")
        XCTAssertNil(TeamInvite(pasted: "I'm on a new phone.\n\(link.url.absoluteString)\nIf the link doesn't open, paste this whole message."))
    }
}
