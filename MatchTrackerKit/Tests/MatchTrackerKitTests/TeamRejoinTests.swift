import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// A phone that became a new device lists each of its teams as needing to be joined again, until the
/// server says it is active there.
final class TeamRejoinTests: XCTestCase {
    private let blues = TeamMembership(code: "BLUES1", joinCode: "BLUE-JOIN", name: "Maple Rovers", joinedAt: Date(timeIntervalSince1970: 0),
                                       isKnownToServer: true)
    private let reds = TeamMembership(code: "REDS22", joinCode: "RED-JOIN", name: "Cedar United", joinedAt: Date(timeIntervalSince1970: 0))

    // MARK: What needs joining again

    func testAFreshInstallHasNothingToJoinAgain() {
        XCTAssertEqual(TeamRejoin.teamsToRejoin(memberships: [], confirmed: [], becameNewDevice: true), [])
    }

    func testAnOrdinaryUpdateHasNothingToJoinAgain() {
        XCTAssertEqual(TeamRejoin.teamsToRejoin(memberships: [blues, reds], confirmed: ["BLUES1", "REDS22"], becameNewDevice: false), [])
    }

    func testOnlyTeamsThatWereActiveAreListed() {
        var waiting = TeamMembership(code: "WAIT33", name: "Birch Town", status: .pending)
        waiting.isKnownToServer = true
        var neverKnown = TeamMembership(code: "NEW444", name: "Oak City")
        neverKnown.isKnownToServer = false
        let notConfirmed = TeamMembership(code: "LOST55", name: "Elm Park", isKnownToServer: true)
        let listed = TeamRejoin.teamsToRejoin(memberships: [blues, reds, waiting, neverKnown, notConfirmed],
                                              confirmed: ["BLUES1", "REDS22", "WAIT33", "NEW444"], becameNewDevice: true)
        XCTAssertEqual(listed, ["BLUES1", "REDS22"], "not the team that is only waiting for a first yes, the one the server never had, or the one it hadn't confirmed")
    }

    func testARestoreIsUsedUpByTheChangeOfIDThatBelongsToIt() {
        var flag = true
        XCTAssertEqual(TeamRejoin.teamsToRejoinUsing(restoredFlag: &flag, memberships: [blues], confirmed: ["BLUES1"]), ["BLUES1"])
        XCTAssertFalse(flag)
        // Delete My Server Data, then a new id: the team is active again here, and nothing marks it.
        XCTAssertEqual(TeamRejoin.teamsToRejoinUsing(restoredFlag: &flag, memberships: [blues], confirmed: ["BLUES1"]), [])
        XCTAssertFalse(flag)
    }

    func testAChangeOfIDThatIsNotARestoreLeavesTheFlagAlone() {
        var flag = false
        XCTAssertEqual(TeamRejoin.teamsToRejoinUsing(restoredFlag: &flag, memberships: [blues], confirmed: ["BLUES1"]), [])
        XCTAssertFalse(flag)
    }

    // MARK: Clearing, per team

    func testATeamClearsWhenTheServerSaysItIsActiveAndTheOthersStay() {
        var state = TeamRejoinState()
        state.begin(["BLUES1", "REDS22"])
        XCTAssertTrue(state.needsRejoining("BLUES1", confirmed: []))
        XCTAssertTrue(state.needsRejoining("REDS22", confirmed: []))

        state.settle(confirmed: ["BLUES1"])

        XCTAssertFalse(state.needsRejoining("BLUES1", confirmed: ["BLUES1"]))
        XCTAssertTrue(state.needsRejoining("REDS22", confirmed: ["BLUES1"]))
        XCTAssertEqual(state.needing, ["REDS22"])
    }

    func testATeamThatWasNeverMarkedNeverNeedsJoiningAgain() {
        var state = TeamRejoinState()
        state.begin(["BLUES1"])
        XCTAssertFalse(state.needsRejoining("WAIT33", confirmed: []), "a team waiting to be joined for the first time")
        state.settle(confirmed: ["WAIT33"])
        XCTAssertEqual(state.noteDue, [], "and no note for it when it is let in")
    }

    func testTheStateSurvivesARestart() throws {
        var state = TeamRejoinState()
        state.begin(["BLUES1", "REDS22"])
        state.settle(confirmed: ["REDS22"])
        let restored = try JSONDecoder().decode(TeamRejoinState.self, from: try JSONEncoder().encode(state))
        XCTAssertEqual(restored, state)
        XCTAssertTrue(restored.needsRejoining("BLUES1", confirmed: []))
        XCTAssertEqual(restored.noteDue, ["REDS22"])
    }

    func testLeavingATeamOrDeletingServerDataEndsIt() {
        var state = TeamRejoinState()
        state.begin(["BLUES1", "REDS22"])
        state.settle(confirmed: ["REDS22"])
        state.forget("BLUES1")
        XCTAssertEqual(state.needing, [])
        XCTAssertEqual(state.noteDue, ["REDS22"])
        state.begin(["BLUES1"])
        state.forgetAll()
        XCTAssertEqual(state, TeamRejoinState())
    }

    func testATeamHeldUnderANewCodeIsFollowed() {
        var state = TeamRejoinState()
        state.begin(["OLD111"])
        state.rename("OLD111", to: "NEW222")
        XCTAssertTrue(state.needsRejoining("NEW222", confirmed: []))
        XCTAssertFalse(state.needsRejoining("OLD111", confirmed: []))
    }

    // MARK: The note about being listed twice

    func testTheNoteIsDueWhenATeamIsActiveAgainAndOnlyOncePerTeam() {
        var state = TeamRejoinState()
        state.begin(["BLUES1"])
        XCTAssertEqual(state.noteDue, [], "not before the team is active")
        state.settle(confirmed: ["BLUES1"])
        XCTAssertEqual(state.noteDue, ["BLUES1"])
        state.settle(confirmed: ["BLUES1"])
        XCTAssertEqual(state.noteDue, ["BLUES1"], "not twice")

        state.noteSeen("BLUES1")
        XCTAssertEqual(state.noteDue, [])

        // Needing it again later doesn't bring the note back.
        state.begin(["BLUES1"])
        state.settle(confirmed: ["BLUES1"])
        XCTAssertEqual(state.noteDue, [])
    }

    func testTheNoteSurvivesARestartUntilItIsSeen() throws {
        var state = TeamRejoinState()
        state.begin(["BLUES1"])
        state.settle(confirmed: ["BLUES1"])
        var restored = try JSONDecoder().decode(TeamRejoinState.self, from: try JSONEncoder().encode(state))
        XCTAssertEqual(restored.noteDue, ["BLUES1"])
        restored.noteSeen("BLUES1")
        let again = try JSONDecoder().decode(TeamRejoinState.self, from: try JSONEncoder().encode(restored))
        XCTAssertEqual(again.noteDue, [])
        XCTAssertEqual(again.noteShown, ["BLUES1"])
    }

    // MARK: What the screen says

    func testBeforeTheServerHasAnsweredNothingIsSaidAboutTheCaptain() {
        XCTAssertEqual(TeamRejoinNote.note(for: blues, playerName: "Sam Rivera"), .notRejoinedYet)
        var startedHere = blues
        startedHere.startedHere = true
        XCTAssertEqual(TeamRejoinNote.note(for: startedHere, playerName: "Sam Rivera"), .notRejoinedYet)
    }

    func testAPlayerWaitingForApprovalIsToldToAskTheCaptain() {
        var waiting = blues
        waiting.status = .pending
        waiting.startedHere = false
        waiting.captainName = "Alex Kim"
        XCTAssertEqual(TeamRejoinNote.note(for: waiting, playerName: "Sam Rivera"), .askCaptain)
        XCTAssertFalse(TeamRejoinNote.askCaptain.offersContact)
    }

    func testSomeoneWhoStartedTheTeamOrWasItsCaptainIsToldToContactUs() {
        var started = blues
        started.status = .pending
        started.startedHere = true
        XCTAssertEqual(TeamRejoinNote.note(for: started, playerName: "Sam Rivera"), .captainOrContactUs)

        var named = blues
        named.status = .pending
        named.startedHere = false
        named.captainName = " Sam Rivera "
        XCTAssertEqual(TeamRejoinNote.note(for: named, playerName: "Sam Rivera"), .captainOrContactUs)

        var oldRecord = blues
        oldRecord.status = .pending
        oldRecord.captainName = "Sam Rivera"
        XCTAssertEqual(TeamRejoinNote.note(for: oldRecord, playerName: "Sam Rivera"), .captainOrContactUs)
        XCTAssertTrue(TeamRejoinNote.captainOrContactUs.offersContact)
    }

    func testNoNameIsNotACaptain() {
        var waiting = blues
        waiting.status = .pending
        waiting.captainName = ""
        XCTAssertEqual(TeamRejoinNote.note(for: waiting, playerName: ""), .askCaptain)
    }

    // MARK: The email

    private func lines(_ url: URL) throws -> (subject: String, body: String) {
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return (items.first { $0.name == "subject" }?.value ?? "", items.first { $0.name == "body" }?.value ?? "")
    }

    func testTheEmailHasTheTeamNameAndTheMemberIDAndNothingElse() throws {
        var team = blues
        team.requestMemberID = "member-42"
        let url = TeamRejoinHelpEmail.url(for: team, among: [team, reds])
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, "info@nicemohawk.com")
        let mail = try lines(url)
        XCTAssertTrue(mail.body.contains("Maple Rovers"))
        XCTAssertTrue(mail.body.contains("member-42"))
        for left in ["BLUES1", "BLUE-JOIN", "REDS22", "RED-JOIN", "Cedar United"] {
            XCTAssertFalse((mail.subject + mail.body).contains(left), left)
        }
    }

    func testTheEmailLeavesOutTheMemberIDWhenThereIsNone() throws {
        let mail = try lines(TeamRejoinHelpEmail.url(for: blues, among: [blues]))
        XCTAssertTrue(mail.body.contains("Maple Rovers"))
        XCTAssertFalse(mail.body.contains("Member id"))
        XCTAssertFalse(mail.body.localizedCaseInsensitiveContains("waiting on the team"))
        var blank = blues
        blank.requestMemberID = "  "
        XCTAssertFalse(TeamRejoinHelpEmail.body(for: blank, among: [blank]).contains("Member id"))
    }

    func testTheEmailLeavesOutAnythingThatIsACode() {
        var team = blues
        team.name = "Rovers BLUE-JOIN"
        team.requestMemberID = "reds22"
        let body = TeamRejoinHelpEmail.body(for: team, among: [team, reds])
        XCTAssertFalse(body.contains("Rovers"))
        XCTAssertFalse(body.localizedCaseInsensitiveContains("reds22"))
        XCTAssertFalse(body.contains("My team"))
    }

    // MARK: What the server sends

    func testAWaitingRowsMemberIDIsOptional() throws {
        let decoder = MatchTrackerJSON.decoder()
        let with = try decoder.decode(DeviceTeam.self, from: Data(#"{"team_code":"A","status":"pending","member_id":"m-1"}"#.utf8))
        let without = try decoder.decode(DeviceTeam.self, from: Data(#"{"team_code":"A","status":"pending"}"#.utf8))
        XCTAssertEqual(with.memberID, "m-1")
        XCTAssertNil(without.memberID)
    }

    func testAMembershipKeepsTheMemberIDAndOlderOnesDecodeWithout() throws {
        var team = blues
        team.requestMemberID = "m-9"
        let restored = try MatchTrackerJSON.decoder().decode(TeamMembership.self, from: try MatchTrackerJSON.encoder().encode(team))
        XCTAssertEqual(restored.requestMemberID, "m-9")
        let older = try MatchTrackerJSON.decoder().decode(TeamMembership.self, from: Data(#"{"code":"A"}"#.utf8))
        XCTAssertNil(older.requestMemberID)
    }

    private func joinAnswer(status: Int, body: String) async throws -> JoinResult {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s",
                               session: URLSession(configuration: config))
        return try await client.joinTeam(code: "ABC123")
    }

    func testAJoinThatWaitsForTheCaptainMayCarryAMemberID() async throws {
        let with = try await joinAnswer(status: 202, body: #"{"pending":true,"team_code":"T1","join_code":"J1","member_id":"m-7"}"#)
        XCTAssertEqual(with.outcome, .pending)
        XCTAssertEqual(with.memberID, "m-7")
        let without = try await joinAnswer(status: 202, body: #"{"pending":true,"team_code":"T1","join_code":"J1"}"#)
        XCTAssertEqual(without.outcome, .pending)
        XCTAssertNil(without.memberID)
    }
}

final class TeamRejoinHolderTests: XCTestCase {
    func testTakingBackAChangeKeepsTheMarksFromAnEarlierRestore() {
        var state = TeamRejoinState()
        state.begin(["EARLY1"], phoneIsNew: true)
        let before = state
        state.begin(["LATE22"])
        state.undoMarks(addedSince: before)
        XCTAssertEqual(state.needing, ["EARLY1"])
        XCTAssertTrue(state.phoneIsNew)
        var fresh = TeamRejoinState()
        let empty = fresh
        fresh.begin(["LATE22"], phoneIsNew: true)
        fresh.undoMarks(addedSince: empty)
        XCTAssertTrue(fresh.needing.isEmpty)
        XCTAssertFalse(fresh.phoneIsNew)
    }

    func testSettlingReadsTheConfirmedTeamsWhereItChanges() {
        let storage = Storage()
        let holder = TeamRejoinHolder(read: { storage.state }, write: { storage.state = $0 })
        holder.change { $0.begin(["MAPLE1"]) }
        XCTAssertTrue(holder.settle(readingConfirmed: { ["MAPLE1"] }))
        XCTAssertTrue(holder.state.needing.isEmpty)
    }

    func testStoppingWaitingClearsTheMarksOnlyWhenTheIdReallyChanged() {
        let first = UUID(), second = UUID()
        XCTAssertTrue(TeamRejoin.clearsMarksAfterStoppingWaiting(idBefore: first, idAfter: second))
        XCTAssertFalse(TeamRejoin.clearsMarksAfterStoppingWaiting(idBefore: first, idAfter: first))
        XCTAssertFalse(TeamRejoin.clearsMarksAfterStoppingWaiting(idBefore: first, idAfter: nil))
        XCTAssertFalse(TeamRejoin.clearsMarksAfterStoppingWaiting(idBefore: nil, idAfter: second))
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var value = TeamRejoinState()
        var state: TeamRejoinState { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    func testChangesMadeAtTheSameMomentAreAllKept() {
        let storage = Storage()
        let holder = TeamRejoinHolder(read: { storage.state }, write: { storage.state = $0 })
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            holder.change { $0.begin(["TEAM\(index)"]) }
        }
        XCTAssertEqual(Set(holder.state.needing).count, 200)
    }

    func testNothingIsWrittenWhenNothingChanged() {
        let writes = Storage()
        let holder = TeamRejoinHolder(read: { writes.state }, write: { _ in writes.state.begin(["WRITTEN"]) })
        XCTAssertFalse(holder.change { _ in })
        XCTAssertTrue(holder.state.needing.isEmpty)
        XCTAssertTrue(holder.change { $0.begin(["A1"]) })
    }

    func testARestoreMarksTheActiveTeamsRemembersThePhoneIsNewAndIsUsedUp() {
        let storage = Storage()
        let holder = TeamRejoinHolder(read: { storage.state }, write: { storage.state = $0 })
        let team = TeamMembership(code: "MAPLE1", name: "Maple Rovers")
        var restored = true
        holder.beginAfterIdChange(restoredFlag: &restored, memberships: [team], confirmed: ["MAPLE1"])
        XCTAssertEqual(holder.state.needing, ["MAPLE1"])
        XCTAssertTrue(holder.state.phoneIsNew)
        XCTAssertFalse(restored, "used up")
        // Delete My Server Data and a new id: the flag is gone, so nothing more is marked as a restore.
        holder.change { $0.forgetAll() }
        holder.beginAfterIdChange(restoredFlag: &restored, memberships: [team], confirmed: [])
        XCTAssertTrue(holder.state.needing.isEmpty)
        XCTAssertFalse(holder.state.phoneIsNew)
    }

    func testAnIdThatChangedWithoutARestoreMarksTeamsButNotThePhoneAsNew() {
        let storage = Storage()
        let holder = TeamRejoinHolder(read: { storage.state }, write: { storage.state = $0 })
        var restored = false
        holder.beginAfterIdChange(restoredFlag: &restored, memberships: [TeamMembership(code: "MAPLE1")], confirmed: ["MAPLE1"])
        XCTAssertFalse(holder.state.phoneIsNew)
    }
}

/// A waiting player who was the team's captain asks to be made captain again from the new phone.
final class CaptainRequestTests: XCTestCase {
    private var waiting = TeamMembership(code: "KEY111", joinCode: "JOIN22", name: "Maple Rovers", status: .pending, requestMemberID: "member-7")
    private let london = TimeZone(identifier: "Europe/London")!
    private let english = Locale(identifier: "en_US")
    private let christmas = Date(timeIntervalSince1970: 1_798_156_800) // 2026-12-25 00:00 UTC

    // MARK: The link

    func testTheLinkRoundTripsWithOddCharacters() throws {
        let odd = "a b&c=d+é/?#%\"'ü.😀"
        let link = try XCTUnwrap(CaptainRequestLink(memberID: odd))
        XCTAssertEqual(link.url.host(), "captain.recovery")
        XCTAssertEqual(CaptainRequestLink(link: link.url), link)
    }

    func testTheInviteParserNeverReadsTheLink() throws {
        let link = try XCTUnwrap(CaptainRequestLink(memberID: "member-7")).url
        XCTAssertNil(TeamInvite(link: link))
        XCTAssertNil(TeamInvite(pasted: link.absoluteString))
        let fromAnEarlierBuild = "matchtracker-join://captain.recovery?team_code=KEY111&member_id=member-7"
        XCTAssertNil(TeamInvite(link: URL(string: fromAnEarlierBuild)!))
        XCTAssertNil(TeamInvite(pasted: fromAnEarlierBuild))
        XCTAssertEqual(MatchTrackerLink(link), .confirmCaptain(try XCTUnwrap(CaptainRequestLink(link: link))))
        let message = try XCTUnwrap(CaptainRequest.shareText(for: waiting, among: [waiting]))
        XCTAssertNil(TeamInvite(pasted: message))
        XCTAssertTrue(message.hasSuffix("paste this whole message."))
        XCTAssertEqual(CaptainRequestLink(pasted: message), CaptainRequestLink(link: link))
    }

    func testAnInviteIsNotReadAsTheLink() throws {
        let invite = try XCTUnwrap(TeamInvite(code: "KEY111", name: "Reds", captain: "Sam").link)
        XCTAssertNil(CaptainRequestLink(link: invite))
        XCTAssertNil(CaptainRequestLink(link: URL(string: "matchtracker://captain.recovery?member_id=B")!))
    }

    func testMissingOrEmptyValuesGiveNothing() {
        XCTAssertNil(CaptainRequestLink(memberID: ""))
        for text in ["matchtracker-join://captain.recovery", "matchtracker-join://captain.recovery?team_code=A",
                     "matchtracker-join://captain.recovery?team_code=A&member_id="] {
            XCTAssertNil(CaptainRequestLink(link: URL(string: text)!), text)
        }
    }

    // MARK: When it shows, and what is shared

    func testItShowsOnlyForAWaitingTeamWithAMemberID() {
        XCTAssertTrue(CaptainRequest.isAvailable(for: waiting))
        var noID = waiting
        noID.requestMemberID = nil
        XCTAssertFalse(CaptainRequest.isAvailable(for: noID))
        noID.requestMemberID = "  "
        XCTAssertFalse(CaptainRequest.isAvailable(for: noID))
        var active = waiting
        active.status = .active
        XCTAssertFalse(CaptainRequest.isAvailable(for: active))
    }

    func testTheSharedTextNamesTheTeamWhenSafeAndNeverAPlayer() throws {
        let text = try XCTUnwrap(CaptainRequest.shareText(for: waiting, among: [waiting]))
        XCTAssertTrue(text.hasPrefix("I'm on a new phone. Please confirm in Match Tracks that I'm the captain of Maple Rovers. Open this link: matchtracker-join://captain.recovery?"))
        var nameless = waiting
        nameless.name = nil
        XCTAssertTrue(try XCTUnwrap(CaptainRequest.shareText(for: nameless, among: [nameless])).contains("the captain of our team. Open this link:"))
        var holdsCode = waiting
        holdsCode.name = "Rovers JOIN22"
        XCTAssertTrue(try XCTUnwrap(CaptainRequest.shareText(for: holdsCode, among: [holdsCode])).contains("the captain of our team. Open this link:"))
        var areaCode = waiting
        areaCode.name = "Area Code"
        let areaCodeText = try XCTUnwrap(CaptainRequest.shareText(for: areaCode, among: [areaCode]))
        XCTAssertTrue(areaCodeText.contains("the captain of Area Code. Open this link: matchtracker-join://"))
        XCTAssertNil(TeamInvite(pasted: areaCodeText))
        for name in ["Rovers code: ABC123", "Rovers matchtracker-join://ABC123"] {
            var looksLikeInvite = waiting
            looksLikeInvite.name = name
            let safe = try XCTUnwrap(CaptainRequest.shareText(for: looksLikeInvite, among: [looksLikeInvite]))
            XCTAssertFalse(safe.contains("Rovers"), name)
            XCTAssertNil(TeamInvite(pasted: safe), name)
        }
    }

    // MARK: The email

    func testTheCaptainEmailKeepsTheSameRulesWithItsOwnOpening() throws {
        let body = TeamRejoinHelpEmail.body(for: waiting, among: [waiting], asCaptain: true)
        XCTAssertEqual(body, "I was this team's captain and my old phone is gone. Please make this phone captain.\n\nMy team: Maple Rovers.\n\nMember id: member-7.\n")
        XCTAssertFalse(body.contains("KEY111") || body.contains("JOIN22"))
        var unsafe = waiting
        unsafe.name = "Rovers KEY111"
        unsafe.requestMemberID = "join22"
        let kept = TeamRejoinHelpEmail.body(for: unsafe, among: [unsafe], asCaptain: true)
        XCTAssertEqual(kept, "I was this team's captain and my old phone is gone. Please make this phone captain.\n")
        XCTAssertTrue(TeamRejoinHelpEmail.body(for: waiting, among: [waiting]).hasPrefix("I have a new phone"))
    }

    // MARK: The status

    func testTheStatusFollowsTheServersRow() {
        XCTAssertEqual(CaptainRequestStatus(membership: waiting), .noTeammateYet)
        var confirmed = waiting
        confirmed.requestEarliestActionAt = christmas
        XCTAssertEqual(CaptainRequestStatus(membership: confirmed), .confirmed(canActFrom: christmas))
        confirmed.requestObjected = true
        XCTAssertEqual(CaptainRequestStatus(membership: confirmed), .objected, "an objection wins")
    }

    func testTheStatusTexts() {
        let before = christmas.addingTimeInterval(-86_400)
        func text(_ status: CaptainRequestStatus, now: Date) -> String { status.text(now: now, locale: english, timeZone: london).replacingOccurrences(of: "\u{202F}", with: " ") }
        XCTAssertEqual(text(.noTeammateYet, now: before), "No teammate has confirmed yet.")
        XCTAssertEqual(text(.objected, now: before), "The team's captain said this isn't them. If that's wrong, contact us.")
        XCTAssertEqual(text(.confirmed(canActFrom: christmas), now: before), "A teammate has confirmed. If the captain doesn't object, we can make you captain from Friday, December 25, 2026 at 12:00 AM.")
        XCTAssertEqual(text(.confirmed(canActFrom: christmas), now: christmas), "A teammate has confirmed, and the wait is over. Write to us if you haven't yet.")
        XCTAssertEqual(text(.confirmed(canActFrom: christmas), now: christmas.addingTimeInterval(86_400)), "A teammate has confirmed, and the wait is over. Write to us if you haven't yet.")
    }

    // MARK: What the server sends

    func testTheRowsNewValuesAreOptionalAndABadOneNeverLosesTheRow() throws {
        let decoder = MatchTrackerJSON.decoder()
        let full = try decoder.decode(DeviceTeam.self, from: Data(#"{"team_code":"A","status":"pending","member_id":"m","earliest_action_at":"2026-12-25T00:00:00Z","objected":false}"#.utf8))
        XCTAssertEqual(full.earliestActionAt, christmas)
        XCTAssertEqual(full.objected, false)
        let plain = try decoder.decode(DeviceTeam.self, from: Data(#"{"team_code":"A","status":"pending"}"#.utf8))
        XCTAssertNil(plain.earliestActionAt)
        XCTAssertNil(plain.objected)
        let nulls = try decoder.decode(DeviceTeam.self, from: Data(#"{"team_code":"A","status":"pending","earliest_action_at":null,"objected":true}"#.utf8))
        XCTAssertNil(nulls.earliestActionAt)
        XCTAssertEqual(nulls.objected, true)
        let bad = try decoder.decode(DeviceTeam.self, from: Data(#"{"team_code":"A","status":"pending","member_id":5,"earliest_action_at":12,"objected":"yes"}"#.utf8))
        XCTAssertEqual(bad.teamCode, "A")
        XCTAssertEqual(bad.status, .pending)
        XCTAssertNil(bad.memberID)
        XCTAssertNil(bad.earliestActionAt)
        XCTAssertNil(bad.objected)
    }

    func testADateWithFractionsIsRead() throws {
        let row = try APIClient.jsonDecoder().decode(DeviceTeam.self, from: Data(#"{"team_code":"A","earliest_action_at":"2026-12-25T00:00:00.250Z"}"#.utf8))
        XCTAssertEqual(try XCTUnwrap(row.earliestActionAt).timeIntervalSince(christmas), 0.25, accuracy: 0.001)
    }

    func testANewRequestStartsWithoutWhatWasKnownAboutTheLastOne() {
        var team = waiting
        team.requestEarliestActionAt = christmas
        team.requestObjected = true
        let asked = team
        team.startRequest(memberID: asked.requestMemberID)
        XCTAssertEqual(team, asked, "the same request")
        team.startRequest(memberID: "another")
        XCTAssertEqual(team.requestMemberID, "another")
        XCTAssertNil(team.requestEarliestActionAt)
        XCTAssertNil(team.requestObjected)
    }

    func testAMembershipKeepsTheNewValuesAndOlderOnesDecodeWithout() throws {
        var team = waiting
        team.requestEarliestActionAt = christmas
        team.requestObjected = true
        let restored = try MatchTrackerJSON.decoder().decode(TeamMembership.self, from: try MatchTrackerJSON.encoder().encode(team))
        XCTAssertEqual(restored.requestEarliestActionAt, christmas)
        XCTAssertEqual(restored.requestObjected, true)
        let older = try MatchTrackerJSON.decoder().decode(TeamMembership.self, from: Data(#"{"code":"A"}"#.utf8))
        XCTAssertNil(older.requestEarliestActionAt)
        XCTAssertNil(older.requestObjected)
    }
}
