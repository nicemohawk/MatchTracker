import XCTest
@testable import MatchTrackerKit

final class MatchHandoffTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func recordData(id: UUID = UUID()) throws -> (UUID, Data) {
        let record = MatchRecord(id: id, startDate: Date(timeIntervalSince1970: 1_700_000_000), endDate: nil, fieldID: nil, events: [], teamCode: nil)
        return (id, try MatchTrackerJSON.encoder().encode(record))
    }

    private var inbox: MatchRecordInbox { MatchRecordInbox(directory: directory.appendingPathComponent("inbox")) }
    private func recordURL(_ id: UUID) -> URL { directory.appendingPathComponent("records/\(id.uuidString).json") }

    // MARK: Phone

    func testASavedRecordIsAcknowledgedWithTheDigestOfTheBytesItSaved() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let (id, data) = try recordData()
        let outcome = inbox.receive(data, recordURL: recordURL)
        XCTAssertEqual(outcome, .saved(record: id, acknowledgement: .init(recordID: id, digest: MatchHandoff.digest(of: data))))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordURL(id).path))
        XCTAssertEqual(inbox.waitingCount, 0, "nothing left to do once it is saved")
    }

    func testARecordThePhoneCannotReadIsKeptAndNotAcknowledged() throws {
        let data = Data(#"{"id":"not a record","from":"a newer watch"}"#.utf8)
        XCTAssertEqual(inbox.receive(data, recordURL: recordURL), .unreadable)
        XCTAssertEqual(inbox.waitingCount, 1, "the raw file is kept")
        XCTAssertEqual(inbox.retryWaiting(recordURL: recordURL), [.unreadable])
        XCTAssertEqual(inbox.waitingCount, 1)
    }

    func testARecordThatCannotBeWrittenIsKeptAndNotAcknowledged() throws {
        // The records directory doesn't exist, so the write fails.
        let (_, data) = try recordData()
        XCTAssertEqual(inbox.receive(data, recordURL: recordURL), .notSaved)
        XCTAssertEqual(inbox.waitingCount, 1)

        // Once there is room, the kept bytes become the record and are acknowledged.
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let retried = inbox.retryWaiting(recordURL: recordURL)
        guard case .saved = retried.first else { return XCTFail("\(retried)") }
        XCTAssertEqual(inbox.waitingCount, 0)
    }

    func testReceivingTheSameRecordTwiceMakesOneRecord() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let (id, data) = try recordData()
        _ = inbox.receive(data, recordURL: recordURL)
        let again = inbox.receive(data, recordURL: recordURL)
        guard case .saved = again else { return XCTFail("\(again)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("records").path), ["\(id.uuidString).json"])
    }

    func testAnAcknowledgementSurvivesTheTripThroughUserInfo() {
        let acknowledgement = MatchHandoff.Acknowledgement(recordID: UUID(), digest: "abc")
        XCTAssertEqual(MatchHandoff.Acknowledgement(userInfo: acknowledgement.userInfo), acknowledgement)
        XCTAssertNil(MatchHandoff.Acknowledgement(userInfo: ["watchVersion": "1.0 (7)"]))
    }

    // MARK: Watch

    private func ledger() -> HandoffLedger { HandoffLedger(file: directory.appendingPathComponent("ledger.json")) }

    func testTheWatchKeepsItsCopyUntilTheSavedBytesAreAcknowledged() {
        let ledger = ledger()
        let id = UUID()
        let now = Date()
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now), .send)
        ledger.recordSend(of: id, at: now)
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now.addingTimeInterval(60)), .wait)

        ledger.recordAcknowledgement(.init(recordID: id, digest: "a"))
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now), .delete)
    }

    func testARecordThatChangedSinceTheAcknowledgementIsSentAgainNotDeleted() {
        let ledger = ledger()
        let id = UUID()
        ledger.recordAcknowledgement(.init(recordID: id, digest: "before the final score"))
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "after the final score"), .send)
    }

    func testTheWatchNeverGivesUpButSlowsToOnceADay() {
        // A phone that can't read the record, or can't save it (a full disk), never acknowledges.
        let ledger = ledger()
        let id = UUID()
        var now = Date()
        ledger.recordAcknowledgement(.init(recordID: UUID(), digest: "another record"), at: now)
        for _ in 0..<MatchHandoff.hourlySends {
            XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now), .send)
            ledger.recordSend(of: id, at: now)
            XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now.addingTimeInterval(60)), .wait)
            now.addTimeInterval(MatchHandoff.minimumResendInterval)
        }
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now), .wait, "after the hourly ones, once a day")
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now.addingTimeInterval(MatchHandoff.dailyResendInterval)), .send)
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now.addingTimeInterval(86400 * 400)), .send,
                       "still trying a year on, and it never deletes")
    }

    func testAPhoneThatHasNeverAcknowledgedAnythingIsOnlyTriedDaily() {
        let ledger = ledger()
        let id = UUID()
        let now = Date()
        ledger.recordSend(of: id, at: now)
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now.addingTimeInterval(7200)), .wait)
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now.addingTimeInterval(MatchHandoff.dailyResendInterval)), .send)
    }

    func testTheWaitStartsOverWhenThePhoneAcknowledgesIsUpdatedOrBecomesReachable() {
        let id = UUID()
        let start = Date()
        let later = start.addingTimeInterval(7200)
        func spentLedger(_ name: String) -> HandoffLedger {
            let ledger = HandoffLedger(file: directory.appendingPathComponent(name))
            for _ in 0..<(MatchHandoff.hourlySends + 2) { ledger.recordSend(of: id, at: start) }
            XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: later), .wait)
            return ledger
        }
        let acknowledged = spentLedger("a.json")
        acknowledged.recordAcknowledgement(.init(recordID: UUID(), digest: "x"), at: later)
        XCTAssertEqual(acknowledged.decision(for: id, currentDigest: "a", now: later), .send, "any acknowledgement")

        let updated = spentLedger("b.json")
        updated.phoneReported(version: "1.0 (1)", at: later)
        XCTAssertEqual(updated.decision(for: id, currentDigest: "a", now: later), .send, "first version heard")
        updated.recordSend(of: id, at: later)
        updated.phoneReported(version: "1.0 (1)", at: later.addingTimeInterval(86400 * 2))
        XCTAssertEqual(updated.decision(for: id, currentDigest: "a", now: later.addingTimeInterval(7200)), .wait, "same version changes nothing")
        updated.phoneReported(version: "1.0 (2)", at: later.addingTimeInterval(86400 * 2))
        XCTAssertEqual(updated.decision(for: id, currentDigest: "a", now: later.addingTimeInterval(86400 * 2)), .send, "a new build")

        let justSent = HandoffLedger(file: directory.appendingPathComponent("d.json"))
        justSent.recordSend(of: id, at: later)
        justSent.recordSend(of: id, at: later)
        justSent.phoneBecameReachable(at: later.addingTimeInterval(60))
        XCTAssertEqual(justSent.decision(for: id, currentDigest: "a", now: later.addingTimeInterval(60)), .wait, "not sent again straight away")
    }

    func testReachabilityRestartsTheScheduleOnlyForAPhoneThatHasAcknowledgedAtMostHourlyAndNeverWhileRecording() {
        let id = UUID()
        let start = Date()
        let later = start.addingTimeInterval(7200)
        func spentLedger(_ name: String, acknowledged: Bool) -> HandoffLedger {
            let ledger = HandoffLedger(file: directory.appendingPathComponent(name))
            for _ in 0..<(MatchHandoff.hourlySends + 2) { ledger.recordSend(of: id, at: start) }
            if acknowledged { ledger.recordAcknowledgement(.init(recordID: UUID(), digest: "x"), at: start) }
            return ledger
        }
        let silentPhone = spentLedger("silent.json", acknowledged: false)
        silentPhone.phoneBecameReachable(at: later)
        XCTAssertEqual(silentPhone.decision(for: id, currentDigest: "a", now: later), .wait, "an older phone keeps its daily schedule")

        let busy = HandoffLedger(file: directory.appendingPathComponent("busy.json"))
        busy.recordAcknowledgement(.init(recordID: UUID(), digest: "x"), at: start)
        for _ in 0..<(MatchHandoff.hourlySends + 2) { busy.recordSend(of: id, at: start) }
        busy.phoneBecameReachable(at: later, whileRecording: true)
        XCTAssertEqual(busy.decision(for: id, currentDigest: "a", now: later), .wait, "not during a match")

        busy.phoneBecameReachable(at: later)
        XCTAssertEqual(busy.decision(for: id, currentDigest: "a", now: later), .send)
        for _ in 0..<(MatchHandoff.hourlySends + 2) { busy.recordSend(of: id, at: later) }
        busy.phoneBecameReachable(at: later.addingTimeInterval(1800))
        XCTAssertEqual(busy.decision(for: id, currentDigest: "a", now: later.addingTimeInterval(1800)), .wait, "not again within the hour")
    }

    func testTheDigestIsOnlyWorkedOutWhenThereIsAnAcknowledgementToCompareWith() {
        let ledger = ledger()
        let id = UUID()
        ledger.recordSend(of: id)
        var hashed = false
        XCTAssertEqual(ledger.decision(for: id, currentDigest: { hashed = true; return "a" }()), .wait)
        XCTAssertFalse(hashed)
    }

    func testRecordsNoLongerOnTheWatchAreForgotten() {
        let kept = UUID(), gone = UUID()
        let first = ledger()
        first.recordSend(of: kept)
        first.recordAcknowledgement(.init(recordID: gone, digest: "a"))
        first.forgetAll(except: [kept])
        XCTAssertEqual(ledger().decision(for: gone, currentDigest: "a"), .send, "no memory of it")
        XCTAssertEqual(ledger().decision(for: kept, currentDigest: "a"), .wait)
    }

    // MARK: Deleted on the phone

    func testADeletedMatchIsLeftOutThoughItsWorkoutIsStillInHealth() {
        let shown = UUID(), firstID = UUID()
        let file = directory.appendingPathComponent("deleted.json")
        DeletedMatchRecords(file: file).insert(shown, firstID)
        // The app was closed before anything else was done; this is the next launch.
        let deleted = DeletedMatches(writtenDown: DeletedMatchRecords(file: file).ids, hidden: [])
        XCTAssertTrue(deleted.containsMatch(shown, firstID: firstID))
        XCTAssertTrue(deleted.contains(firstID), "the record, if the watch sends it again")
        XCTAssertFalse(deleted.containsMatch(UUID(), firstID: UUID()))
        XCTAssertFalse(deleted.containsMatch(UUID(), firstID: nil))
        XCTAssertFalse(deleted.containsMatch(UUID(), firstID: firstID), "another workout of an interrupted recording has its own row")
    }

    func testAWorkoutThatComesAfterItsMatchWasDeletedIsLeftOut() {
        let firstID = UUID()
        let deleted = DeletedMatches(writtenDown: [firstID], hidden: [firstID])
        XCTAssertTrue(deleted.containsMatch(UUID(), firstID: firstID))
    }

    private func row(_ id: UUID = UUID(), record: UUID? = nil, workout: UUID? = nil, start: Date = .distantPast) -> DeletedMatches.Row {
        .init(id: id, recordFirstID: record, workoutFirstID: workout, start: start)
    }

    func testAMatchThatMovedToItsWorkoutIsTheOneDeleted() {
        let chosen = UUID(), moved = UUID()
        let nothing = DeletedMatches(writtenDown: [], hidden: [])
        XCTAssertEqual(nothing.currentID(of: chosen, in: [row(chosen), row(moved, record: chosen)]), chosen)
        XCTAssertEqual(nothing.currentID(of: chosen, in: [row(moved, record: chosen), row(workout: chosen)]), moved)
        XCTAssertNil(nothing.currentID(of: chosen, in: [row()]))
        XCTAssertNil(nothing.currentID(of: chosen, in: [row(record: chosen), row(record: chosen)]), "which one isn't known")
    }

    func testDeletingAMatchAgainLeavesTheRowBesideIt() {
        let chosen = UUID()
        let deleted = DeletedMatches(writtenDown: [chosen], hidden: [])
        XCTAssertNil(deleted.currentID(of: chosen, in: [row(record: chosen)]))
    }

    func testADeletionIsWrittenDownUnderTheIdTheWatchSendsUnlessAnotherRowHasIt() {
        let firstID = UUID(), workoutID = UUID()
        func written(_ firstIDs: UUID?..., others: DeletedMatches.Row...) -> Set<UUID> {
            DeletedMatches.ids(of: workoutID, firstIDs: firstIDs, others: others)
        }
        XCTAssertEqual(written(firstID, firstID, others: row()), [workoutID, firstID])
        XCTAssertEqual(written(nil, firstID), [workoutID, firstID], "its record hasn't come yet")
        XCTAssertEqual(written(nil, nil), [workoutID])
        // The watch sent the match under both ids, and the two haven't been joined.
        XCTAssertEqual(written(firstID, others: row(firstID)), [workoutID])
        // The other workout of an interrupted recording, whose record may still come.
        XCTAssertEqual(written(firstID, others: row(workout: firstID)), [workoutID])
        XCTAssertEqual(written(firstID, others: row(record: firstID)), [workoutID])
    }

    func testARowBesideADeletedMatchKeepsItsWorkout() {
        let id = UUID(), start = Date(timeIntervalSinceReferenceDate: 0), end = start.addingTimeInterval(3000)
        func covers(_ others: DeletedMatches.Row...) -> Bool {
            DeletedMatches.coversEveryWorkout(of: id, start: start, end: end, others: others)
        }
        XCTAssertTrue(covers())
        XCTAssertFalse(covers(row(workout: id, start: start)), "a workout of this match with a row of its own")
        XCTAssertFalse(covers(row(record: id, start: start.addingTimeInterval(86_400))), "its id says so, whatever the time")
        XCTAssertFalse(covers(row(record: id, workout: UUID(), start: start)), "a record paired with another match's workout")
        XCTAssertTrue(covers(row(workout: UUID(), start: end.addingTimeInterval(600))), "the next match")
        // Not known which match it is: only one far away is another for certain.
        XCTAssertFalse(covers(row(start: end.addingTimeInterval(600))))
        XCTAssertFalse(covers(row(start: start.addingTimeInterval(-600))))
        XCTAssertTrue(covers(row(start: end.addingTimeInterval(3601)), row(start: start.addingTimeInterval(-3601))))
        XCTAssertTrue(DeletedMatches.coversEveryWorkout(of: id, start: end, end: start, others: []), "an end before the start")
    }

    // MARK: Finishing a deletion at launch

    private let ours = "com.nicemohawk.MatchTracker.watchkitapp"

    func testAWorkoutOfADeletedMatchIsRemovedOncePerLaunch() {
        let deletedID = UUID(), other = UUID()
        let deleted = DeletedMatches(writtenDown: [deletedID], hidden: [])
        let workouts = [deletedID, other].map { DeletionCleanup.Workout(id: $0, firstID: nil, sourceIdentifier: ours) }
        var launch = DeletionCleanup(isOn: true)
        XCTAssertEqual(launch.workoutsToRemove(among: workouts, deleted: deleted, hasRecord: { _ in false }), [deletedID])
        XCTAssertEqual(launch.workoutsToRemove(among: workouts, deleted: deleted, hasRecord: { _ in false }), [], "Health refused: not again in this launch")
        var nextLaunch = DeletionCleanup(isOn: true)
        XCTAssertEqual(nextLaunch.workoutsToRemove(among: workouts, deleted: deleted, hasRecord: { _ in false }), [deletedID])
    }

    func testTheCleanupIsOnlyOnWhenTheLaunchAsksForIt() {
        XCTAssertFalse(DeletionCleanup.isOn(launchArguments: ["MatchTracker"]))
        XCTAssertFalse(DeletionCleanup.isOn(launchArguments: ["MatchTracker", "-finishDeletions"]))
        XCTAssertFalse(DeletionCleanup.isOn(launchArguments: ["MatchTracker", "-finishDeletions", "NO"]))
        XCTAssertTrue(DeletionCleanup.isOn(launchArguments: ["MatchTracker", "-hasOnboarded", "YES", "-finishDeletions", "YES"]))
    }

    func testNothingIsRemovedWhileTheCleanupIsOff() {
        let id = UUID()
        var launch = DeletionCleanup(isOn: false)
        XCTAssertEqual(launch.workoutsToRemove(among: [.init(id: id, firstID: nil, sourceIdentifier: ours)],
                                               deleted: .init(writtenDown: [id], hidden: []), hasRecord: { _ in false }), [])
    }

    func testNothingElseIsRemoved() {
        func removed(_ id: UUID, source: String, writtenDown: Set<UUID>, hidden: Set<UUID> = []) -> Set<UUID> {
            var launch = DeletionCleanup(isOn: true)
            return launch.workoutsToRemove(among: [.init(id: id, firstID: nil, sourceIdentifier: source)],
                                           deleted: .init(writtenDown: writtenDown, hidden: hidden), hasRecord: { _ in false })
        }
        let id = UUID(), firstID = UUID()
        XCTAssertEqual(removed(id, source: ours, writtenDown: []), [])
        XCTAssertEqual(removed(id, source: ours, writtenDown: [], hidden: [id]), [], "only hidden")
        XCTAssertEqual(removed(id, source: ours, writtenDown: [firstID], hidden: [firstID]), [], "its own id wasn't deleted")
        XCTAssertEqual(removed(id, source: "com.example.another-app", writtenDown: [id]), [], "another app's")
    }

    func testTheWorkoutOfAMatchThatIsStillInTheListStays() {
        // The match was there twice, and the player deleted the copy under its workout's id.
        let id = UUID(), firstID = UUID()
        func removed(writtenDown: Set<UUID>, records: Set<UUID>) -> Set<UUID> {
            var launch = DeletionCleanup(isOn: true)
            return launch.workoutsToRemove(among: [.init(id: id, firstID: firstID, sourceIdentifier: ours)],
                                           deleted: .init(writtenDown: writtenDown, hidden: []), hasRecord: records.contains)
        }
        XCTAssertEqual(removed(writtenDown: [id], records: [firstID]), [])
        XCTAssertEqual(removed(writtenDown: [id], records: []), [id])
        XCTAssertEqual(removed(writtenDown: [id, firstID], records: [firstID]), [id], "a file left over from the deleted match")
    }

    func testWhatWasWrittenDownIsReadBackWhole() throws {
        let file = directory.appendingPathComponent("deleted.json")
        XCTAssertEqual(DeletedMatchRecords(file: file).ids, [])
        let first = UUID(), second = UUID()
        DeletedMatchRecords(file: file).insert(first, second)
        XCTAssertEqual(DeletedMatchRecords(file: file).ids, [first, second])
        try Data("not a list".utf8).write(to: file)
        XCTAssertEqual(DeletedMatchRecords(file: file).ids, [])
    }

    func testAMatchDeletedOnThePhoneIsAcknowledgedWithoutBeingSavedAgain() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let deleted = DeletedMatchRecords(file: directory.appendingPathComponent("deleted.json"))
        let (id, data) = try recordData()
        deleted.insert(id)
        let inbox = MatchRecordInbox(directory: directory.appendingPathComponent("inbox"), deletedRecords: deleted)

        let outcome = inbox.receive(data, recordURL: recordURL)
        XCTAssertEqual(outcome, .discarded(acknowledgement: .init(recordID: id, digest: MatchHandoff.digest(of: data))))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL(id).path), "not brought back")
        XCTAssertEqual(inbox.waitingCount, 0)

        // The id is remembered across launches, and other matches are unaffected.
        XCTAssertTrue(DeletedMatchRecords(file: directory.appendingPathComponent("deleted.json")).contains(id))
        let (otherID, otherData) = try recordData()
        XCTAssertEqual(inbox.receive(otherData, recordURL: recordURL), .saved(record: otherID, acknowledgement: .init(recordID: otherID, digest: MatchHandoff.digest(of: otherData))))
    }

    func testAMatchDeletedUnderItsWorkoutIdStaysDeletedUnderTheIdTheWatchSends() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let deleted = DeletedMatchRecords(file: directory.appendingPathComponent("deleted.json"))
        let watchID = UUID(), workoutID = UUID()
        deleted.insert(workoutID, watchID)
        let inbox = MatchRecordInbox(directory: directory.appendingPathComponent("inbox"), deletedRecords: deleted)
        let (_, data) = try recordData(id: watchID)
        if case .discarded = inbox.receive(data, recordURL: recordURL) {} else { XCTFail("the watch's own id is remembered") }

        var moved = MatchRecord(id: UUID(), startDate: Date(), endDate: nil, fieldID: nil, events: [], teamCode: nil)
        moved.originalID = watchID
        if case .discarded = inbox.receive(try MatchTrackerJSON.encoder().encode(moved), recordURL: recordURL) {} else { XCTFail("the original id is checked too") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL(moved.id).path))
    }

    func testAnUnreadableListOfDeletedMatchesIsKeptNotOverwritten() throws {
        let file = directory.appendingPathComponent("deleted.json")
        try Data("not json".utf8).write(to: file)
        let deleted = DeletedMatchRecords(file: file)
        let id = UUID()
        XCTAssertTrue(deleted.insert(id))
        XCTAssertTrue(deleted.contains(id))
        XCTAssertEqual(try Data(contentsOf: file.appendingPathExtension("unreadable")), Data("not json".utf8))
    }

    func testOneDamagedEntryInTheListOfDeletedMatchesKeepsTheOthers() throws {
        let file = directory.appendingPathComponent("deleted.json")
        let kept = UUID()
        try Data(#"["\#(kept.uuidString)","not an id"]"#.utf8).write(to: file)
        let deleted = DeletedMatchRecords(file: file)
        let added = UUID()
        XCTAssertTrue(deleted.insert(added))
        XCTAssertTrue(deleted.contains(kept))
        XCTAssertTrue(deleted.contains(added))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.appendingPathExtension("unreadable").path))
    }

    func testAnUnreadableFileIsAgedOutOnlyOnceANewerCopyOfItsRecordIsSaved() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let id = UUID()
        let unreadable = Data(#"{"id":"\#(id.uuidString)","from":"a newer watch"}"#.utf8)
        XCTAssertEqual(inbox.receive(unreadable, recordURL: recordURL), .unreadable)
        XCTAssertEqual(inbox.retryWaiting(recordURL: recordURL), [.unreadable])
        XCTAssertEqual(inbox.waitingCount, 1, "nothing newer is saved, so it is kept")

        let (_, readable) = try recordData(id: id)
        try readable.write(to: recordURL(id))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: recordURL(id).path)
        _ = inbox.retryWaiting(recordURL: recordURL)
        XCTAssertEqual(inbox.waitingCount, 0)
    }

    func testBytesAlreadySavedAreNotRewrittenThroughThisBuildsModel() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let (id, original) = try recordData()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["fromANewerWatch"] = ["kept": true]
        let bytes = try JSONSerialization.data(withJSONObject: object)
        _ = inbox.receive(bytes, recordURL: recordURL)
        // The kill came after the write and before the inbox file was removed.
        try bytes.write(to: directory.appendingPathComponent("inbox/\(MatchHandoff.digest(of: bytes)).json"))
        _ = inbox.retryWaiting(recordURL: recordURL)
        XCTAssertEqual(try Data(contentsOf: recordURL(id)), bytes)
    }

    // MARK: Bytes as received

    func testARecordWithNothingSavedYetIsWrittenExactlyAsItArrived() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
        let (id, original) = try recordData()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["fromANewerWatch"] = ["kept": true]
        let data = try JSONSerialization.data(withJSONObject: object)
        _ = inbox.receive(data, recordURL: recordURL)
        XCTAssertEqual(try Data(contentsOf: recordURL(id)), data)
    }

    // MARK: Removing what was acknowledged

    func testAFileReplacedSinceTheAcknowledgementIsNotRemoved() throws {
        let file = directory.appendingPathComponent("record.json")
        let lock = NSLock()
        try Data("before the score".utf8).write(to: file)
        let acknowledged = MatchHandoff.digest(of: Data("before the score".utf8))
        try Data("with the score".utf8).write(to: file)
        XCTAssertFalse(MatchHandoff.removeIfUnchanged(file, digest: acknowledged, lock: lock))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(MatchHandoff.removeIfUnchanged(file, digest: MatchHandoff.digest(of: Data("with the score".utf8)), lock: lock))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAMatchSavedWithoutItsWorkoutStaysOnTheWatchForADay() throws {
        let saved = Date(timeIntervalSince1970: 1_700_000_000), end = saved.addingTimeInterval(-2 * 86_400)
        var record = MatchRecord(id: UUID(), startDate: end.addingTimeInterval(-3600), endDate: end, fieldID: nil, events: [], teamCode: nil)
        func stays(after seconds: TimeInterval) throws -> Bool {
            MatchHandoff.mayStillGetWorkout(try MatchTrackerJSON.encoder().encode(record), savedAt: saved, now: saved.addingTimeInterval(seconds))
        }
        XCTAssertTrue(try stays(after: 60), "though it ended two days before it could be saved")
        XCTAssertFalse(try stays(after: 86_400), "it doesn't stay for good")
        record.originalID = UUID()
        XCTAssertFalse(try stays(after: 60), "it has its workout")
        XCTAssertFalse(MatchHandoff.mayStillGetWorkout(Data("not a record".utf8), savedAt: saved, now: saved))
    }

    func testAFailedTransferKeepsItsCopyWhenItIsTheOnlyOne() throws {
        let finished = directory.appendingPathComponent("finished")
        let lock = NSLock()
        let id = UUID()
        let copy = directory.appendingPathComponent("match-copy.json")
        try Data("only copy".utf8).write(to: copy)
        XCTAssertTrue(MatchHandoff.keepUnlessRecordExists(transferCopy: copy, recordID: id, in: finished, lock: lock))
        XCTAssertEqual(try Data(contentsOf: finished.appendingPathComponent("\(id.uuidString).json")), Data("only copy".utf8))

        let second = directory.appendingPathComponent("second-copy.json")
        try Data("older copy".utf8).write(to: second)
        XCTAssertFalse(MatchHandoff.keepUnlessRecordExists(transferCopy: second, recordID: id, in: finished, lock: lock), "the record is there already")
        XCTAssertEqual(try Data(contentsOf: finished.appendingPathComponent("\(id.uuidString).json")), Data("only copy".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path), "nothing needs it")
    }

    func testTheLastCopyOutlivesAFailedTransferThatCantBeSaved() throws {
        let temporary = try temporaryFolder()
        // A file where the folder should be: nothing can be moved into it.
        let finished = directory.appendingPathComponent("finished")
        try Data().write(to: finished)
        let id = UUID()
        // Many older ones, or the newest could come first by chance.
        let copies = [("newest", 0.0)] + (1...20).map { ("older \($0)", Double($0) * 60) }
        for (name, age) in copies {
            let copy = temporary.appendingPathComponent(name)
            try Data(name.utf8).write(to: copy)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: copy.path)
            MatchHandoff.settle(transferCopy: copy, recordID: id, failed: true, in: finished, lock: NSLock())
        }
        XCTAssertEqual(try contents(of: temporary), copies.map(\.0).sorted())
        XCTAssertEqual(MatchHandoff.keepUnsavedCopies(from: temporary, in: finished, lock: NSLock()), 0)
        XCTAssertEqual(try contents(of: temporary), copies.map(\.0).sorted(), "still can't be saved")

        try FileManager.default.removeItem(at: finished)
        XCTAssertEqual(MatchHandoff.keepUnsavedCopies(from: temporary, in: finished, lock: NSLock()), 1)
        XCTAssertEqual(try Data(contentsOf: finished.appendingPathComponent("\(id.uuidString).json")), Data("newest".utf8))
        XCTAssertEqual(try contents(of: temporary), [])
    }

    func testOnlyCopiesThatCouldntBeSavedAreTriedAgain() throws {
        let temporary = try temporaryFolder()
        let finished = directory.appendingPathComponent("finished")
        // The id is where a copy that couldn't be saved has it.
        try Data("left over".utf8).write(to: temporary.appendingPathComponent("leftover\(UUID().uuidString).json"))
        XCTAssertEqual(MatchHandoff.keepUnsavedCopies(from: temporary, in: finished, lock: NSLock()), 0)
        XCTAssertEqual(try contents(of: temporary), ["left over"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: finished.path))
    }

    func testAFailedCopyWithTheScoreReplacesARecordWithoutOne() throws {
        let score = FinalScore(us: 2, them: 1)
        for (saved, copied, expected) in [(nil, score, score), (score, nil, score), (score, FinalScore(us: 0, them: 0), score), (nil, nil, nil)]
            as [(FinalScore?, FinalScore?, FinalScore?)] {
            let finished = directory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: finished, withIntermediateDirectories: true)
            var record = MatchRecord(id: UUID(), startDate: Date(), endDate: Date(), fieldID: nil, events: [], teamCode: nil)
            let file = finished.appendingPathComponent("\(record.id.uuidString).json"), copy = directory.appendingPathComponent("match-copy.json")
            for (score, url) in [(saved, file), (copied, copy)] {
                record.finalScore = score
                record.keepsScore = url == file
                try MatchTrackerJSON.encoder().encode(record).write(to: url)
            }
            MatchHandoff.settle(transferCopy: copy, recordID: record.id, failed: true, in: finished, lock: NSLock())
            let kept = try MatchTrackerJSON.decoder().decode(MatchRecord.self, from: Data(contentsOf: file))
            XCTAssertEqual(kept.finalScore, expected)
            XCTAssertEqual(kept.keepsScore, !(saved == nil && copied != nil), "replaced only for a score it hasn't got")
            XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        }
    }

    func testACopyWithTheScoreThatCantReplaceTheRecordIsTriedAgain() throws {
        let temporary = try temporaryFolder()
        let finished = directory.appendingPathComponent("finished")
        try FileManager.default.createDirectory(at: finished, withIntermediateDirectories: true)
        var record = MatchRecord(id: UUID(), startDate: Date(), endDate: Date(), fieldID: nil, events: [], teamCode: nil)
        let file = finished.appendingPathComponent("\(record.id.uuidString).json"), copy = temporary.appendingPathComponent("match-copy.json")
        try MatchTrackerJSON.encoder().encode(record).write(to: file)
        record.finalScore = FinalScore(us: 2, them: 1)
        try MatchTrackerJSON.encoder().encode(record).write(to: copy)
        func allowChanges(_ allowed: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o700 : 0o500], ofItemAtPath: finished.path)
        }
        try allowChanges(false)
        defer { try? allowChanges(true) }
        MatchHandoff.settle(transferCopy: copy, recordID: record.id, failed: true, in: finished, lock: NSLock())
        XCTAssertEqual(try contents(of: temporary).count, 1)

        try allowChanges(true)
        XCTAssertEqual(MatchHandoff.keepUnsavedCopies(from: temporary, in: finished, lock: NSLock()), 1)
        XCTAssertEqual(try MatchTrackerJSON.decoder().decode(MatchRecord.self, from: Data(contentsOf: file)).finalScore, record.finalScore)
        XCTAssertEqual(try contents(of: temporary), [])
    }

    func testTheCopyOfATransferThatWorkedGoes() throws {
        let temporary = try temporaryFolder()
        let finished = directory.appendingPathComponent("finished")
        for (name, recordID, failed) in [("match.json", UUID(), false), ("field.json", nil, true)] as [(String, UUID?, Bool)] {
            let copy = temporary.appendingPathComponent(name)
            try Data(name.utf8).write(to: copy)
            MatchHandoff.settle(transferCopy: copy, recordID: recordID, failed: failed, in: finished, lock: NSLock())
        }
        XCTAssertEqual(try contents(of: temporary), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: finished.path))
    }

    private func temporaryFolder() throws -> URL {
        let folder = directory.appendingPathComponent("temporary")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func contents(of folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }.sorted()
    }

    func testTheLedgerSurvivesARelaunch() {
        let id = UUID()
        let first = ledger()
        first.recordSend(of: id)
        first.recordAcknowledgement(.init(recordID: id, digest: "a"))
        XCTAssertEqual(ledger().decision(for: id, currentDigest: "a"), .delete)
        first.forget(id)
        XCTAssertEqual(ledger().decision(for: id, currentDigest: "a"), .send)
    }
}
