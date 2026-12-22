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

    func testWhenThePhoneDecodesNothingTheWatchRetriesAFewTimesAndStillNeverDeletes() {
        // A phone that can't read the record, or can't save it, never acknowledges.
        let ledger = ledger()
        let id = UUID()
        var now = Date()
        for _ in 0..<MatchHandoff.maximumSends {
            XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now), .send)
            ledger.recordSend(of: id, at: now)
            now.addTimeInterval(MatchHandoff.minimumResendInterval)
        }
        XCTAssertEqual(ledger.decision(for: id, currentDigest: "a", now: now), .wait, "stops resending")
        XCTAssertNotEqual(ledger.decision(for: id, currentDigest: "a", now: now.addingTimeInterval(86400 * 400)), .delete,
                          "and keeps the copy however long it waits")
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
