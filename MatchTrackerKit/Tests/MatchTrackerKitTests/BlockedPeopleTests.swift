import XCTest
@testable import MatchTrackerKit

/// Blocks follow a person across a new id, are never dropped by a 404, and go when the server says they were erased.
final class BlockedPeopleTests: XCTestCase {
    private let deviceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func client() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "s", session: URLSession(configuration: config))
    }

    // MARK: Hiding

    func testBlockThenTheyLeaveAndJoinAgainWithANewIdEveryViewStillHidesThem() throws {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-old", teamCode: "K7QM2P")
        // The server's list now says who they are on the team.
        let remote = try JSONDecoder().decode([RemoteBlock].self, from: Data(
            #"[{"member_id":"m-old","current_member_id":"m-new","player_name":"Sam W","team_code":"K7QM2P","created_at":"2026-12-20T10:00:00Z"}]"#.utf8))
        list.reconcile(with: remote)
        // Every screen asks the one function, with whatever id it has.
        XCTAssertTrue(list.isBlocked(name: "Sam", memberID: "m-old", teamCode: "K7QM2P"))
        XCTAssertTrue(list.isBlocked(name: "Sam", memberID: "m-new", teamCode: "K7QM2P"), "under the new id")
        XCTAssertTrue(list.isBlocked(name: "Someone else's label", memberID: "m-new", teamCode: "ANOTHER"), "the id decides, on any team")
        XCTAssertFalse(list.isBlocked(name: "Sam", memberID: "m-other", teamCode: "K7QM2P"))
    }

    func testAnOldServerListWithOnlyAMemberIdStillDecodes() throws {
        let remote = try JSONDecoder().decode([RemoteBlock].self, from: Data(#"[{"member_id":"m-1"}]"#.utf8))
        XCTAssertEqual(remote, [RemoteBlock(memberID: "m-1")])
    }

    // MARK: A 404 keeps the block

    func testMemberNotFoundKeepsTheBlockStopsSendingItAndNeverMakesItNameOnly() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        list.didNotFindMemberOnServer("m-1")
        XCTAssertTrue(list.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"))
        XCTAssertEqual(list.entries.first?.memberID, "m-1", "not turned into a name-only block")
        XCTAssertEqual(list.reconcile(with: []), [], "not sent again")
        XCTAssertFalse(list.isBlocked(name: "Sam", memberID: "m-2", teamCode: "K7QM2P"))
        // Removable by hand.
        list.unblock(list.entries[0])
        XCTAssertTrue(list.entries.isEmpty)
    }

    func testABlockTheServerDoesNotKnowIsTriedOnceMoreWhenItsIdAppearsAmongAMembers() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        list.didNotFindMemberOnServer("m-1")
        XCTAssertEqual(list.membersToTryAgain(seen: ["m-9"]), [])
        XCTAssertEqual(list.membersToTryAgain(seen: ["m-1", "m-9"]), ["m-1"])
        list.didNotFindMemberOnServer("m-1")
        XCTAssertEqual(list.membersToTryAgain(seen: ["m-1"]), [], "once")
        XCTAssertTrue(list.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"))
    }

    func testAnAbsentBlockIsSentAgainAndOtherFailuresKeepIt() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        XCTAssertEqual(list.reconcile(with: []), ["m-1"])
        list.didBlockOnServer(memberID: "m-1")
        XCTAssertEqual(list.reconcile(with: []), ["m-1"], "absent from the list: sent again, never dropped")
        XCTAssertEqual(list.entries.count, 1)
    }

    // MARK: Requests

    /// Each answer the server can give to a block, through the real client, and what the list does with it.
    private func listAfterSending(status: Int, body: String) async -> (BlockList, BlockSendOutcome) {
        RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        let outcome = await BlockSendOutcome.of { try await self.client().block(memberID: "m-1") }
        list.apply(outcome, toBlockOf: "m-1")
        return (list, outcome)
    }

    func testWhatTheListDoesWithEachAnswerToABlock() async {
        let sent = await listAfterSending(status: 201, body: #"{"member_id":"m-1"}"#)
        XCTAssertTrue(sent.0.entries[0].isOnServer)
        let unreadable = await listAfterSending(status: 200, body: "not json")
        XCTAssertEqual(unreadable.1, .sent(nil))
        XCTAssertTrue(unreadable.0.entries[0].isOnServer, "an unreadable 200 is a block that went through")

        let notFound = await listAfterSending(status: 404, body: #"{"reason":"member_not_found"}"#)
        XCTAssertEqual(notFound.1, .refused)
        XCTAssertTrue(notFound.0.entries[0].serverDoesNotKnow)
        XCTAssertTrue(notFound.0.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"), "still hides them")
        let ownself = await listAfterSending(status: 400, body: #"{"reason":"cannot_block_self"}"#)
        XCTAssertEqual(ownself.1, .refused)

        // Said nothing about the member: nothing changes, and it is sent again at the next sync.
        for (status, body) in [(429, #"{"reason":"rate_limited"}"#), (409, #"{"reason":"conflict"}"#), (500, ""), (503, "<html>busy</html>"), (404, "<html>no route</html>")] {
            var (list, outcome) = await listAfterSending(status: status, body: body)
            XCTAssertEqual(outcome, .tryAgainLater, "\(status)")
            XCTAssertEqual(list.reconcile(with: []), ["m-1"], "\(status): sent again")
            XCTAssertFalse(list.entries[0].serverDoesNotKnow, "\(status)")
        }
        // A server that says the member was erased is tolerated: nothing is left to hide.
        let erased = await listAfterSending(status: 410, body: #"{"reason":"member_erased"}"#)
        XCTAssertEqual(erased.0.entries, [])
    }

    func testWhatTheListDoesWithEachAnswerToAnUnblock() async {
        func outcome(_ status: Int, _ body: String) async -> UnblockOutcome {
            RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
            return await UnblockOutcome.of { try await self.client().unblock(memberID: "m-1") }
        }
        let lifted = await outcome(204, "")
        let nothing = await outcome(404, #"{"reason":"block_not_found"}"#)
        XCTAssertEqual(lifted, .lifted)
        XCTAssertEqual(nothing, .nothingToLift)
        for (status, body) in [(429, #"{"reason":"rate_limited"}"#), (409, ""), (500, ""), (502, "<html></html>")] {
            let result = await outcome(status, body)
            XCTAssertEqual(result, .tryAgainLater, "\(status)")
            var list = BlockList()
            list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
            list.unblock(list.entries[0])
            XCTAssertFalse(list.apply(result, toUnblockOf: "m-1"))
            XCTAssertEqual(list.memberIDsToUnblock, ["m-1"], "\(status): kept, sent at the next sync")
        }
        var done = BlockList()
        done.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        done.unblock(done.entries[0])
        XCTAssertTrue(done.apply(.lifted, toUnblockOf: "m-1"))
        XCTAssertEqual(done.memberIDsToUnblock, [])
    }

    func testAListThatCantBeReadChangesNothing() async {
        for (status, body) in [(429, #"{"reason":"rate_limited"}"#), (500, ""), (200, "not json"), (200, #"{"blocks":"nope"}"#), (200, "{}")] {
            RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
            let blocks = try? await client().blocks()
            XCTAssertNil(blocks, "\(status) \(body)")
        }
    }


    func testAnUnblockOfAnErasedMemberIsDone() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 410, body: #"{"reason":"member_erased"}"#) }
        try await client().unblock(memberID: "m-1")
    }

    // MARK: 410 member_erased

    func testAnErasedMemberDeletesTheBlockAndItsStoredName() throws {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        list.block(name: "Priya", memberID: "m-2", teamCode: "K7QM2P")
        list.didFindMemberErased("m-1")
        XCTAssertEqual(list.entries.map(\.memberID), ["m-2"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(list), as: UTF8.self).contains("Sam"), "the name is gone with it")
        XCTAssertFalse(list.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"))
    }

    func testAPersonBlockedOnOneTeamIsHiddenUnderTheirIdOnEveryTeamTheServerNames() throws {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")
        let remote = try JSONDecoder().decode([RemoteBlock].self, from: Data(
            #"[{"member_id":"m-a","current_member_id":"m-a","current_member_ids":["m-a","m-b"],"team_code":"K7QM2P"}]"#.utf8))
        list.reconcile(with: remote)
        XCTAssertTrue(list.isBlocked(name: "Sam", memberID: "m-b", teamCode: "R0VERS"), "the id they have on the other team")
        XCTAssertFalse(list.isBlocked(name: "Sam", memberID: "m-c", teamCode: "R0VERS"))
        // A new answer replaces the set, and the original id stays. One without the field changes nothing.
        list.reconcile(with: [RemoteBlock(memberID: "m-a", currentMemberIDs: ["m-c"])])
        XCTAssertTrue(list.isBlocked(name: "x", memberID: "m-c", teamCode: "R0VERS"))
        XCTAssertFalse(list.isBlocked(name: "x", memberID: "m-b", teamCode: "R0VERS"), "replaced")
        XCTAssertTrue(list.isBlocked(name: "x", memberID: "m-a", teamCode: "K7QM2P"), "the original is kept")
        list.reconcile(with: [RemoteBlock(memberID: "m-a")])
        XCTAssertTrue(list.isBlocked(name: "x", memberID: "m-c", teamCode: "R0VERS"), "no field, no change")
    }

    func testTwoBlocksOfOnePersonOnTwoTeamsAreOneRowOnceTheServerNamesTheirIds() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")
        list.block(name: "Sam", memberID: "m-b", teamCode: "R0VERS")
        XCTAssertEqual(list.people().count, 2, "nothing says they are the same person yet")
        list.reconcile(with: [RemoteBlock(memberID: "m-a", currentMemberIDs: ["m-a", "m-b"]), RemoteBlock(memberID: "m-b", currentMemberIDs: ["m-a", "m-b"])])
        XCTAssertEqual(list.people().count, 1)
    }

    func testTheAnswerToABlockIsTakenInWhenItCanBeRead() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 201, body: #"{"member_id":"m-a","current_member_ids":["m-a","m-b"]}"#) }
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")
        let answer = try await client().block(memberID: "m-a")
        list.didBlockOnServer(memberID: "m-a", answer: answer)
        XCTAssertTrue(list.isBlocked(name: "x", memberID: "m-b", teamCode: "R0VERS"))
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: "not json") }
        let unreadable = try await client().block(memberID: "m-a")
        XCTAssertNil(unreadable, "an unreadable 200 is still a block that went through")
    }

    func testWhatAnUnblockLiftedWithThePersonIsNotSentAgain() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")
        list.block(name: "Sam", memberID: "m-b", teamCode: "R0VERS")
        list.block(name: "Priya", memberID: "m-p", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-a")
        list.didBlockOnServer(memberID: "m-b")
        list.didBlockOnServer(memberID: "m-p")
        // Unblocked on K7QM2P only: the server lifts both of Sam's blocks.
        list.unblock(list.entries[0])
        list.didUnblockOnServer("m-a")
        var again = list
        XCTAssertEqual(again.reconcile(with: [RemoteBlock(memberID: "m-p")], afterLifting: false), ["m-b"], "without the rule it would be sent again")
        let unsent = list.reconcile(with: [RemoteBlock(memberID: "m-p")], afterLifting: true)
        XCTAssertEqual(unsent, [])
        XCTAssertEqual(list.entries.map(\.memberID), ["m-p"], "Sam stays unblocked after the next sync; Priya's block stays")
    }

    func testALateListDoesNotBringBackSomeoneUnblockedWhileItWasOnItsWay() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-a")
        list.unblock(list.entries[0])
        list.didUnblockOnServer("m-a")     // the unblock finished; the pending id is gone
        // The list that was asked for before the unblock arrives and still has the block.
        let unsent = list.reconcile(with: [RemoteBlock(memberID: "m-a", playerName: "Sam W"), RemoteBlock(memberID: "m-x")], remoteIsCurrent: false)
        XCTAssertEqual(list.entries, [])
        XCTAssertEqual(unsent, [])
        // A current list adds what the server holds (a block made on another install).
        list.reconcile(with: [RemoteBlock(memberID: "m-x")], remoteIsCurrent: true)
        XCTAssertEqual(list.entries.map(\.memberID), ["m-x"])
    }

    func testWhenTheReadAfterAnUnblockFailsNothingAboutThePersonIsSentUntilAReadHasWorked() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")
        list.block(name: "Sam", memberID: "m-b", teamCode: "R0VERS")
        list.block(name: "Priya", memberID: "m-p", teamCode: "K7QM2P")
        for id in ["m-a", "m-b", "m-p"] { list.didBlockOnServer(memberID: id) }
        list.unblock(list.entries[0])
        list.didUnblockOnServer("m-a")
        list.didLift()
        // The read after the unblock failed. A stale list arrives meanwhile and a current one later.
        XCTAssertEqual(list.reconcile(with: [RemoteBlock(memberID: "m-p")], remoteIsCurrent: false), [])
        XCTAssertEqual(list.reconcile(with: [RemoteBlock(memberID: "m-p")]), [], "a plain sync later: Sam's other block was lifted, not lost")
        XCTAssertEqual(list.entries.map(\.memberID), ["m-p"])
        XCTAssertFalse(list.liftAwaitsRead)
    }

    func testAnUnreadableSavedListPromisesOnlyWhatIsTrueAfterTheServersBlocksWereRead() {
        var list = BlockList()
        XCTAssertNil(UnreadableBlocksNotice.of(savedListWasUnreadable: false, in: list))
        XCTAssertEqual(UnreadableBlocksNotice.of(savedListWasUnreadable: true, in: list), .justUnreadable, "no id yet")
        list.bindToServer(deviceID: UUID())
        XCTAssertEqual(UnreadableBlocksNotice.of(savedListWasUnreadable: true, in: list), .justUnreadable, "not read yet")
        list.didRead()
        XCTAssertEqual(UnreadableBlocksNotice.of(savedListWasUnreadable: true, in: list), .serverBlocksStillHidden)
        list.bindToServer(deviceID: UUID())
        XCTAssertEqual(UnreadableBlocksNotice.of(savedListWasUnreadable: true, in: list), .justUnreadable, "a new id has read nothing")
    }

    func testTheUnreadableNoticeGoesOnceItWasSeenAndTheServersBlocksWereRead() {
        var list = BlockList()
        XCTAssertEqual(UnreadableBlocksNotice.of(savedListWasUnreadable: true, hasBeenSeen: true, in: list), .justUnreadable, "seen, but nothing is read yet: the player still needs it")
        list.bindToServer(deviceID: UUID())
        list.didRead()
        XCTAssertEqual(UnreadableBlocksNotice.of(savedListWasUnreadable: true, hasBeenSeen: false, in: list), .serverBlocksStillHidden, "not seen yet")
        XCTAssertNil(UnreadableBlocksNotice.of(savedListWasUnreadable: true, hasBeenSeen: true, in: list))
        list.bindToServer(deviceID: UUID())
        XCTAssertEqual(UnreadableBlocksNotice.of(savedListWasUnreadable: true, hasBeenSeen: true, in: list), .justUnreadable, "a new id has read nothing: back it comes")
    }

    func testALaterUnreadableListBringsTheNoticeBackAndTheLinkIsThereForIt() {
        let first = Data("a".utf8), second = Data("b".utf8)
        XCTAssertFalse(UnreadableBlocksNotice.isSeen(afterReading: second, lastUnreadableDigest: UnreadableBlocksNotice.digest(of: first), wasSeen: true), "different bytes")
        XCTAssertFalse(UnreadableBlocksNotice.isSeen(afterReading: first, lastUnreadableDigest: nil, wasSeen: true), "none noticed before")
        XCTAssertTrue(UnreadableBlocksNotice.isSeen(afterReading: first, lastUnreadableDigest: UnreadableBlocksNotice.digest(of: first), wasSeen: true), "the same bytes at the next launch")
        XCTAssertTrue(UnreadableBlocksNotice.isSeen(afterReading: nil, lastUnreadableDigest: UnreadableBlocksNotice.digest(of: first), wasSeen: true))
        XCTAssertFalse(UnreadableBlocksNotice.isSeen(afterReading: nil, lastUnreadableDigest: nil, wasSeen: false))
        XCTAssertEqual(UnreadableBlocksNotice.digest(of: first).count, 32, "a SHA-256 digest, not the bytes")
        XCTAssertNotEqual(UnreadableBlocksNotice.digest(of: first), UnreadableBlocksNotice.digest(of: second))
        XCTAssertTrue(UnreadableBlocksNotice.showsBlockedPeople(hasBlocks: false, notice: .justUnreadable))
        XCTAssertTrue(UnreadableBlocksNotice.showsBlockedPeople(hasBlocks: true, notice: nil))
        XCTAssertFalse(UnreadableBlocksNotice.showsBlockedPeople(hasBlocks: false, notice: nil))
    }

    func testABlockTheServerNeverHadIsStillSentAfterAnUnblock() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")   // never reached the server
        list.block(name: "Priya", memberID: "m-p", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-p")
        XCTAssertEqual(list.reconcile(with: [], afterLifting: true), ["m-a"])
        XCTAssertEqual(list.entries.map(\.memberID), ["m-a"], "the one it had and lost is gone, the one it never had stays")
    }

    func testAnUnblockSaysWhetherTheServerLiftedABlock() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 204, body: "") }
        let lifted = try await client().unblock(memberID: "m-1")
        XCTAssertTrue(lifted)
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"block_not_found"}"#) }
        let nothing = try await client().unblock(memberID: "m-1")
        XCTAssertFalse(nothing)
    }

    func testASavedLineupLeavesABlockedPersonOutOfWhatIsShownAndKeepsThemForUnblocking() {
        struct Place: Equatable { var name: String }
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-a", teamCode: "K7QM2P")
        list.block(name: "Alex", memberID: nil, teamCode: "K7QM2P")
        list.reconcile(with: [RemoteBlock(memberID: "m-z", teamCode: "K7QM2P")])   // a block made elsewhere: an id and no name
        let saved = [Place(name: "Priya"), Place(name: "Sam"), Place(name: "Alex"), Place(name: "Zoe")]
        let byName = list.splitHidden(saved, teamCode: "K7QM2P", name: \.name)
        XCTAssertEqual(byName.shown, [Place(name: "Priya"), Place(name: "Zoe")], "Sam and Alex by name; Zoe's block has only an id")
        // The ids arrive with the team's stats.
        let byID = list.splitHidden(saved, teamCode: "K7QM2P", name: \.name, memberID: { $0.name == "Zoe" ? "m-z" : nil })
        XCTAssertEqual(byID.shown, [Place(name: "Priya")])
        XCTAssertEqual(byID.hidden, [Place(name: "Sam"), Place(name: "Alex"), Place(name: "Zoe")])
        // Unblocked, the same saved lineup shows them again.
        for entry in list.entries { list.unblock(entry) }
        XCTAssertEqual(list.splitHidden(saved, teamCode: "K7QM2P", name: \.name).shown, saved)
    }

    func testOneUnreadableRowDoesNotLoseTheRestOfTheList() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"blocks":[{"player_name":"No id"},{"member_id":"m-1","current_member_id":"m-2"},{"member_id":7}]}"#) }
        let blocks = try await client().blocks()
        XCTAssertEqual(blocks.map(\.memberID), ["m-1"])
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"blocks":"nope"}"#) }
        do { _ = try await client().blocks(); XCTFail("a list that isn't a list is still a failure") } catch {}
    }

    func testABlockFromTheServerHidesByTheNameItGaveAndTakesTheTeamCodeWhenItIsKnown() {
        var list = BlockList()
        list.reconcile(with: [RemoteBlock(memberID: "m-1", teamCode: nil, playerName: "Sam W")])
        XCTAssertEqual(list.entries[0].displayName, "Sam W")
        XCTAssertEqual(list.entries(inTeam: "K7QM2P"), [], "no team yet")
        list.reconcile(with: [RemoteBlock(memberID: "m-1", teamCode: "K7QM2P", playerName: "Sam W")])
        XCTAssertEqual(list.entries(inTeam: "K7QM2P").map(\.memberID), ["m-1"])
        // A row with no id (last-match minutes are keyed by name) is hidden by the server's name too.
        XCTAssertTrue(list.isBlocked(name: "Sam W", memberID: nil, teamCode: "K7QM2P"))
        XCTAssertFalse(list.isBlocked(name: "Sam W", memberID: nil, teamCode: "R0VERS"))
        // The team code already known is kept.
        list.reconcile(with: [RemoteBlock(memberID: "m-1", teamCode: "OTHER")])
        XCTAssertEqual(list.entries[0].teamCode, "K7QM2P")
    }

    // MARK: Blocked People

    func testOnePersonIsOneRowWhateverTeamsAndIdsTheirBlocksAreUnder() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-old", teamCode: "K7QM2P", at: Date(timeIntervalSince1970: 2_000))
        list.block(name: "Sam", memberID: "m-new", teamCode: "K7QM2P", at: Date(timeIntervalSince1970: 1_000))
        list.reconcile(with: [RemoteBlock(memberID: "m-old", playerName: "Sam W", currentMemberID: "m-new")])
        list.block(name: "Priya", memberID: "m-7", teamCode: "R0VERS")
        let people = list.people()
        XCTAssertEqual(people.count, 2)
        let sam = people.first { $0.entries.count == 2 }
        XCTAssertEqual(sam?.name, "Sam W", "the server's name first")
        XCTAssertEqual(sam?.date, Date(timeIntervalSince1970: 1_000))
    }

    func testTheNameIsTheServersThenThisPhonesThenNone() {
        var list = BlockList()
        list.block(name: "Phone Name", memberID: "m-1", teamCode: "A")
        XCTAssertEqual(list.people().first?.name, "Phone Name")
        list.reconcile(with: [RemoteBlock(memberID: "m-1", playerName: "Server Name")])
        XCTAssertEqual(list.people().first?.name, "Server Name")
        var none = BlockList()
        none.reconcile(with: [RemoteBlock(memberID: "m-2", createdAt: Date(timeIntervalSince1970: 5))])
        XCTAssertNil(none.people().first?.name, "shown as Blocked player with the date")
        XCTAssertEqual(none.people().first?.date, Date(timeIntervalSince1970: 5))
    }

    func testUnblockingAPersonLiftsEveryBlockOfThemAndAVanishedRowIsHarmless() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-old", teamCode: "A")
        list.block(name: "Sam", memberID: "m-new", teamCode: "B")
        list.reconcile(with: [RemoteBlock(memberID: "m-old", currentMemberID: "m-new")])
        let sam = list.people()[0]
        list.unblock(sam)
        XCTAssertTrue(list.entries.isEmpty)
        XCTAssertEqual(Set(list.memberIDsToUnblock), ["m-old", "m-new"])
        list.unblock(sam)   // the row was already gone
        XCTAssertEqual(list.memberIDsToUnblock.count, 2)
    }

    // MARK: Seen members and captains

    func testMembersAreNotedAsSeenOnlyWhenTheCallerSaysSo() {
        var seen = SeenMembers()
        XCTAssertEqual(seen.unseen(["a", "b"], inTeam: "T"), ["a", "b"], "the first sighting of a team is all new")
        XCTAssertEqual(seen.unseen(["a", "b"], inTeam: "T"), ["a", "b"], "asking notes nothing: a read that failed leaves them new")
        seen.note(["a", "b"], inTeam: "T")
        XCTAssertEqual(seen.unseen(["a", "b", "c"], inTeam: "T"), ["c"])
        XCTAssertEqual(seen.unseen(["a"], inTeam: "U"), ["a"], "per team")
    }


    func testACaptainsWaitingRowIsMarkedWhenTheirListOrTheServerSaysBlocked() throws {
        func row(_ json: String) throws -> JoinRequest { try JSONDecoder().decode(JoinRequest.self, from: Data(json.utf8)) }
        var list = BlockList()
        let plain = try row(#"{"member_id":"m-1","player_name":"Sam"}"#)
        XCTAssertEqual(BlockedPresentation.of(plain, in: list, teamCode: "K7QM2P"), .shown)
        let marked = try row(#"{"member_id":"m-1","player_name":"Sam","blocked":true}"#)
        XCTAssertEqual(BlockedPresentation.of(marked, in: list, teamCode: "K7QM2P"), .markedBlocked, "the server's mark alone")
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        XCTAssertEqual(BlockedPresentation.of(plain, in: list, teamCode: "K7QM2P"), .markedBlocked, "this phone's list alone")
        // Everywhere else a blocked person is hidden, a captain's too.
        XCTAssertEqual(BlockedPresentation.of(isHiddenByList: true, serverMarksBlocked: true, viewerManagesTeam: true, onManagementScreen: false), .hidden)
        XCTAssertEqual(BlockedPresentation.of(isHiddenByList: true, serverMarksBlocked: false, viewerManagesTeam: false, onManagementScreen: true), .hidden)
    }


    func testARosterWithMarkedMembersStillDecodes() throws {
        let info = try JSONDecoder().decode(TeamInfo.self, from: Data(#"{"members":[{"member_id":"m-1","role":"player","blocked":true},{"member_id":"m-2","role":"player"}]}"#.utf8))
        XCTAssertEqual(info.members.map(\.memberID), ["m-1", "m-2"])
    }

    func testAListThatCantBeDecodedIsHandedBackToBeKept() throws {
        XCTAssertEqual(BlockListStorage.read(nil).unreadable, nil)
        let garbage = Data("{\"entries\": 7}".utf8)
        let read = BlockListStorage.read(garbage)
        XCTAssertEqual(read.list, BlockList())
        XCTAssertEqual(read.unreadable, garbage)
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        let good = BlockListStorage.read(try JSONEncoder().encode(list))
        XCTAssertEqual(good.list, list)
        XCTAssertNil(good.unreadable)
    }

    func testTheServersBlocksAreReadWhenThereAreAnyOrANewDeviceHasNotReadThemYet() {
        var list = BlockList()
        XCTAssertFalse(list.needsRead(hasTeam: false))
        list.bindToServer(deviceID: UUID())
        XCTAssertTrue(list.needsRead(hasTeam: true), "a restored phone has a team and blocks only on the server")
        XCTAssertFalse(list.needsRead(hasTeam: false), "no team, nothing to hide")
        list.didRead()
        XCTAssertFalse(list.needsRead(hasTeam: true), "nothing blocked and nothing waiting: no read")
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        XCTAssertTrue(list.needsRead(hasTeam: true))
        list.unblock(list.entries[0])
        XCTAssertTrue(list.needsRead(hasTeam: true), "an unblock waiting")
        list.didUnblockOnServer("m-1")
        XCTAssertFalse(list.needsRead(hasTeam: true))
        list.bindToServer(deviceID: UUID())
        XCTAssertTrue(list.needsRead(hasTeam: true), "a new device id has read nothing")
    }

}
