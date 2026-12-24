import XCTest
@testable import MatchTrackerKit

final class MatchExportTests: XCTestCase {
    private let kickoff = Date(timeIntervalSince1970: 1_700_000_000.25)
    private let exportedAt = Date(timeIntervalSince1970: 1_700_100_000)
    private let secretTeamCode = "QZXW-4821"
    private let secretLatitude = 40.123456
    private let secretLongitude = -83.654321
    private let secretHeartRate = 187.0

    private func fullRecord() -> MatchRecord {
        let fieldID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!
        var record = MatchRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            startDate: kickoff, endDate: kickoff.addingTimeInterval(5400), fieldID: fieldID,
            events: [
                MatchEvent(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!, kind: .goalForUs,
                           date: kickoff.addingTimeInterval(600), note: "Header", source: .manual),
                MatchEvent(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E2")!, kind: .subOut,
                           date: kickoff.addingTimeInterval(2400), note: nil, source: .automatic)],
            teamCode: secretTeamCode, sportID: "soccer",
            headings: [HeadingSample(timestamp: kickoff, headingDegrees: 91)],
            format: .smallSided, reportedPositions: [ReportedPosition(role: .midfielder, side: .left), ReportedPosition(role: .goalkeeper)],
            track: [TrackPoint(coordinate: Coordinate2D(latitude: secretLatitude, longitude: secretLongitude), timestamp: kickoff,
                               speedMetersPerSecond: 2, courseDegrees: 90, horizontalAccuracy: 5)],
            opponent: "Rovers", notes: "Wet pitch, left ankle sore")
        record.trimmedStart = kickoff.addingTimeInterval(300)
        record.trimmedEnd = kickoff.addingTimeInterval(5100)
        record.trimmedAutomatically = true
        record.keepsWholeRecording = false
        record.flipsAttack = true
        record.detection = 2
        record.finalScore = FinalScore(us: 3, them: 2, mine: 1)
        record.motion = MotionTrace(start: kickoff)
        record.rejectedSubOuts = 1
        record.keepsScore = true
        record.myGoals = 1
        record.myAssists = 2
        record.games = [GameResult(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!, start: kickoff,
                                   end: kickoff.addingTimeInterval(1800), score: FinalScore(us: 1, them: 0, mine: 1), outcome: .won)]
        record.reviewedAt = kickoff.addingTimeInterval(9000)
        record.startedOnPhone = true
        record.reliability = MatchReliability(durationMinutes: 90, watchModel: "Watch6,1", watchOSVersion: "11", batteryAtStart: 80,
                                              batteryAtEnd: 40, gpsComplete: true, heartRateComplete: true, recoveryRan: false)
        record.recoveredHeartRates = [HeartRateSample(date: kickoff, bpm: secretHeartRate)]
        record.recoveredActiveEnergy = 612
        record.originalID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
        return record
    }

    private func source(_ record: MatchRecord?, id: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) -> MatchExport.Source {
        MatchExport.Source(id: id, workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(5400), workoutDuration: 5400,
                           distanceMeters: 7210.5, workoutFormat: .match, isOurs: true, record: record)
    }

    private func export(_ sources: [MatchExport.Source], unreadable: Int = 0, server: MatchExport.ServerPart = .missing(.notRegistered)) throws -> Data {
        try MatchExport.data(matches: sources, unreadableMatches: unreadable,
                             fieldNames: [UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!: "Park Pitch 2"],
                             server: server, exportedAt: exportedAt, appVersion: "1.0")
    }

    func testRoundTripWithEveryFieldSet() throws {
        let record = fullRecord()
        let file = try MatchExport.decode(try export([source(record)]))
        XCTAssertEqual(file.format, "match-tracks-export")
        XCTAssertEqual(file.version, 1)
        XCTAssertEqual(file.exportedAt, exportedAt)
        XCTAssertEqual(file.appVersion, "1.0")
        let match = try XCTUnwrap(file.matches.first)
        XCTAssertEqual(match.id, record.id)
        XCTAssertEqual(match.start, kickoff)
        XCTAssertEqual(match.end, kickoff.addingTimeInterval(5400))
        XCTAssertEqual(match.format, "smallSided")
        XCTAssertEqual(match.fieldID, record.fieldID)
        XCTAssertEqual(match.fieldName, "Park Pitch 2")
        XCTAssertEqual(match.distanceMeters, 7210.5)
        XCTAssertEqual(match.durationSeconds, 4800, "the trim, as the match list reads it")
        XCTAssertTrue(match.isOurs)
        let saved = try XCTUnwrap(match.record)
        XCTAssertEqual(saved.finalScore, .init(us: 3, them: 2, mine: 1))
        XCTAssertEqual(saved.keepsScore, true)
        XCTAssertEqual(saved.myGoals, 1)
        XCTAssertEqual(saved.myAssists, 2)
        XCTAssertEqual(saved.opponent, "Rovers")
        XCTAssertEqual(saved.notes, "Wet pitch, left ankle sore")
        XCTAssertEqual(saved.sportID, "soccer")
        XCTAssertEqual(saved.games, [.init(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!, start: kickoff,
                                           end: kickoff.addingTimeInterval(1800), score: .init(us: 1, them: 0, mine: 1), outcome: "won")])
        XCTAssertEqual(saved.trimmedStart, record.trimmedStart)
        XCTAssertEqual(saved.trimmedEnd, record.trimmedEnd)
        XCTAssertEqual(saved.trimmedAutomatically, true)
        XCTAssertEqual(saved.keepsWholeRecording, false)
        XCTAssertEqual(saved.reportedPositions, [.init(role: "midfielder", side: "left"), .init(role: "goalkeeper", side: nil)])
        XCTAssertEqual(saved.flipsAttack, true)
        XCTAssertEqual(saved.rejectedSubOuts, 1)
        XCTAssertEqual(saved.reviewedAt, record.reviewedAt)
        XCTAssertEqual(saved.startedOnPhone, true)
        XCTAssertEqual(saved.detectionVersion, 2)
        XCTAssertEqual(saved.originalID, record.originalID)
        XCTAssertEqual(saved.events, [
            .init(id: record.events[0].id, kind: "goalFor", date: kickoff.addingTimeInterval(600), source: "manual", note: "Header"),
            .init(id: record.events[1].id, kind: "subOut", date: kickoff.addingTimeInterval(2400), source: "automatic", note: nil)])
    }

    func testMatchWithNoRecordIsStillListed() throws {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000009")!
        let workoutOnly = MatchExport.Source(id: id, workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(3000), workoutDuration: 3000,
                                             workoutFormat: .indoor, isOurs: false)
        let match = try XCTUnwrap(try MatchExport.decode(try export([workoutOnly])).matches.first)
        XCTAssertEqual(match.id, id)
        XCTAssertNil(match.record)
        XCTAssertNil(match.distanceMeters)
        XCTAssertEqual(match.format, "indoor")
        XCTAssertFalse(match.isOurs)
        XCTAssertEqual(match.durationSeconds, 3000)
    }

    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func save(_ record: MatchRecord, in directory: URL, as name: String? = nil) throws {
        try MatchTrackerJSON.encoder().encode(record).write(to: directory.appendingPathComponent("\(name ?? record.id.uuidString).json"))
    }

    private func bareRecord(_ id: String, originalID: String? = nil, notes: String? = "typed") -> MatchRecord {
        var record = MatchRecord(id: UUID(uuidString: id)!, startDate: kickoff, endDate: kickoff.addingTimeInterval(3600), fieldID: nil,
                                 events: [], teamCode: nil, notes: notes)
        record.originalID = originalID.flatMap(UUID.init(uuidString:))
        return record
    }

    private let idA = "00000000-0000-0000-0000-00000000000A"
    private let idB = "00000000-0000-0000-0000-00000000000B"
    private let idC = "00000000-0000-0000-0000-00000000000C"

    func testUnreadableRecordIsCountedAndDoesNotFailTheExport() throws {
        let directory = try folder()
        let waiting = try folder()
        let record = fullRecord()
        try save(record, in: directory)
        try Data("{ not a record".utf8).write(to: directory.appendingPathComponent("broken.json"))
        try Data("ignored".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        try Data("nor this".utf8).write(to: waiting.appendingPathComponent("abc.json"))

        let phone = MatchExport.readPhoneRecords(in: directory, waitingIn: waiting)
        XCTAssertEqual(phone.unreadableCount, 1)
        XCTAssertEqual(phone.unreadableWaiting, 1)
        XCTAssertEqual(phone.records.map(\.id), [record.id])

        let joined = MatchExport.sources(listed: [source(nil)], phone: phone, deleted: nothingDeleted)
        XCTAssertEqual(joined.unreadableMatches, 2)
        let file = try MatchExport.decode(try export(joined.sources, unreadable: joined.unreadableMatches))
        XCTAssertEqual(file.unreadableMatches, 2)
        XCTAssertEqual(file.matches.count, 1)
        XCTAssertNotNil(file.matches.first?.record)
    }

    func testAListedMatchWhoseRecordFileCantBeReadIsMarked() throws {
        let directory = try folder()
        try Data("{ broken".utf8).write(to: directory.appendingPathComponent("\(idA).json"))
        let bare = MatchExport.Source(id: UUID(uuidString: idA)!, workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(60), isOurs: true)
        let joined = MatchExport.sources(listed: [bare], phone: MatchExport.readPhoneRecords(in: directory), deleted: nothingDeleted)
        let match = try XCTUnwrap(try MatchExport.decode(try export(joined.sources, unreadable: joined.unreadableMatches)).matches.first)
        XCTAssertEqual(match.recordUnreadable, true)
        XCTAssertNil(match.record)
        XCTAssertEqual(joined.unreadableMatches, 1)

        // The list still holds the record it read earlier: nothing is lost, so nothing is marked or counted.
        let held = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true, record: bareRecord(idA))
        let rescued = MatchExport.sources(listed: [held], phone: MatchExport.readPhoneRecords(in: directory), deleted: nothingDeleted)
        XCTAssertEqual(rescued.unreadableMatches, 0)
        XCTAssertNotNil(rescued.sources.first?.record)
        XCTAssertFalse(rescued.sources.first?.recordUnreadable ?? true)
    }

    func testRecordsNotInTheListAreStillExported() throws {
        let directory = try folder()
        // A duplicate workout the list dropped; a list that hasn't loaded; a record that just arrived.
        try save(bareRecord(idA, notes: "typed on the duplicate"), in: directory)
        try save(bareRecord(idB, notes: "arrived just now"), in: directory)
        let phone = MatchExport.readPhoneRecords(in: directory)
        let listed = MatchExport.sources(listed: [], phone: phone, deleted: nothingDeleted)
        XCTAssertEqual(Set(listed.sources.compactMap { $0.record?.written.notes }), ["typed on the duplicate", "arrived just now"])
        XCTAssertTrue(listed.sources.allSatisfy { $0.isOurs == false }, "no watch data: not claimed as ours")
        // One of them is listed: only the other is added.
        let one = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true)
        let joined = MatchExport.sources(listed: [one], phone: phone, deleted: nothingDeleted)
        XCTAssertEqual(joined.sources.count, 2)
        XCTAssertEqual(joined.sources.first { $0.id == UUID(uuidString: idA)! }?.record?.written.notes, "typed on the duplicate")
    }

    func testRecordsThePlayerDeletedAreLeftOut() throws {
        let directory = try folder()
        try save(bareRecord(idA), in: directory)
        try save(bareRecord(idB, originalID: idC), in: directory)
        let phone = MatchExport.readPhoneRecords(in: directory)
        let byID = MatchExport.sources(listed: [], phone: phone, deleted: .init(writtenDown: [UUID(uuidString: idA)!], hidden: []))
        XCTAssertEqual(byID.sources.map(\.id), [UUID(uuidString: idB)!])
        // Deleted under the id the watch sent it with.
        let byOriginalID = MatchExport.sources(listed: [], phone: phone, deleted: deletedWithoutWorkout(idC))
        XCTAssertEqual(byOriginalID.sources.map(\.id), [UUID(uuidString: idA)!])
    }

    func testARecordWhoseIDOrOriginalIDIsAlreadyAMatchIsNotAddedTwice() throws {
        let directory = try folder()
        try save(bareRecord(idB, originalID: idA), in: directory)
        let phone = MatchExport.readPhoneRecords(in: directory)
        // The list still has the match under the id the phone has since changed (adopt): it takes the saved record.
        let old = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true)
        let joined = MatchExport.sources(listed: [old], phone: phone, deleted: nothingDeleted)
        XCTAssertEqual(joined.sources.count, 1)
        XCTAssertEqual(joined.sources.first?.record?.written.notes, "typed")
        // The list has it under the new id, and another listed match was recorded under the old one.
        let current = MatchExport.Source(id: UUID(uuidString: idB)!, isOurs: true)
        XCTAssertEqual(MatchExport.sources(listed: [current], phone: phone, deleted: nothingDeleted).sources.count, 1)
        let listedByOriginal = MatchExport.Source(id: UUID(uuidString: idC)!, isOurs: true, record: bareRecord(idC, originalID: idA))
        XCTAssertEqual(MatchExport.sources(listed: [listedByOriginal], phone: phone, deleted: nothingDeleted).sources.count, 1)
    }

    func testReadableFilesWaitingFromTheWatchAreExportedNotOnlyCounted() throws {
        let directory = try folder()
        let waiting = try folder()
        try save(bareRecord(idA, notes: "saved"), in: directory)
        try save(bareRecord(idA, notes: "older copy waiting"), in: waiting, as: "digest1")
        try save(bareRecord(idB, notes: "never saved"), in: waiting, as: "digest2")
        let joined = MatchExport.sources(listed: [], phone: MatchExport.readPhoneRecords(in: directory, waitingIn: waiting), deleted: nothingDeleted)
        XCTAssertEqual(Set(joined.sources.compactMap { $0.record?.written.notes }), ["saved", "never saved"])
        XCTAssertEqual(joined.unreadableMatches, 0)
    }

    func testServerPartIsNestedUnchanged() throws {
        let server = #"{"device":{"id":"abc","matches":[{"uuid":"u1","goals":2,"ratio":0.5,"big":12345678901234567890}],"flag":true,"none":null}}"#
        let data = try export([source(fullRecord())], server: .included(Data(server.utf8)))
        let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(top["serverMissing"])
        let nested = try XCTUnwrap(top["server"] as? [String: Any])
        let original = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(server.utf8)) as? [String: Any])
        XCTAssertTrue(NSDictionary(dictionary: nested).isEqual(to: original))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("12345678901234567890"), "numbers keep their digits")
    }

    func testServerPartLosesCodesAndIdentifiers() throws {
        let server = """
        {"device_id":"DEV-1","device":{"id":"dev-1","vendor_identifier":"DEV-1","name":"Sam"},
         "player":{"id":"p1","name":"Sam","team_code":"QZXW-4821"},
         "memberships":[{"team_code":"QZXW-4821","member_id":"MEM-OWN","role":"captain","joined_at":"2026-01-01T00:00:00Z"}],
         "matches":[{"id":"m1","device_id":"DEV-1","team_code":"QZXW-4821","stats":{"distance_m":5000}}],
         "events":[{"id":"e1","device_id":"DEV-1","coach_label":"Good run","hidden_by":"OTHER-DEV"}],
         "comments":[{"id":"c1","author_device":"DEV-1","body":"Well played"}],
         "reports":[{"id":"r1","reporter_device_id":"DEV-1","target_type":"player","target_id":"MEM-OTHER","reason":"spam"}],
         "blocks":[{"member_id":"MEM-BLOCKED","player_name":"Alex","team_code":"QZXW-4821"}],
         "join_requests":[{"team_code":"NEWT-1234","requested_at":"2026-01-02T00:00:00Z"}],
         "entitlements":[{"product_id":"team.yearly","device_id":"DEV-1","app_account_token":"TOK-1","status":"active"}]}
        """
        let data = try export([], server: .included(Data(server.utf8)))
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["dev-1", "qzxw-4821", "newt-1234", "mem-own", "mem-other", "mem-blocked", "other-dev", "tok-1", "alex", "team.yearly"] {
            XCTAssertFalse(text.lowercased().contains(secret), "\(secret) must not be in the file")
        }
        for kept in ["Sam", "captain", "5000", "Good run", "Well played", "spam", "2026-01-02T00:00:00Z"] {
            XCTAssertTrue(text.contains(kept), "\(kept) belongs in the file")
        }
        XCTAssertNotNil(try MatchExport.decode(data).serverLeftOut)
        XCTAssertNil(try MatchExport.decode(try export([])).serverLeftOut)
        let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let nested = try XCTUnwrap(top["server"] as? [String: Any])
        XCTAssertEqual(nested["blockCount"] as? Int, 1)
        XCTAssertNil(nested["blocks"])
    }

    func testServerPartLosesRoutesPlacesHeartRateAndEffortWhereverTheyAreNested() throws {
        let server = """
        {"device":{"sessions":[{"uuid":"s1","track":{"coordinates":[[40.1234,-83.5678],[40.1235,-83.5679]]},"recorded_at":"2026-01-01T00:00:00Z"}],
                   "fields":[{"uuid":"f1","track":{"coordinates":[[41.5,-84.5]]}}]},
         "matches":[{"uuid":"m1","track":{"coordinates":[[42.25,-85.25]]},"duration_s":3600,
                     "stats":{"total_distance_m":5000,"mean_x":0.4,"mean_y":0.6,"avg_heart_rate":151,"effort_score":88,"hr":150},
                     "events":[{"kind":"goalFor","note":"Header"}]}],
         "fields":[{"uuid":"f2","outline":[[43.5,-86.5],[43.6,-86.6]],"rect_center_lat":43.55,"rect_center_lon":-86.55,"name":"Park Pitch 2",
                    "ring":[[44.5,-87.5],[44.6,-87.6]]}],
         "reports":[{"target_id":"MEM-OTHER","reason":"spam","note":"MEM-OTHER was rude"}],
         "blocks":[{"member_id":"MEM-B","player_name":"Alex","team_code":"QZXW-4821","created_at":"2026-01-01T00:00:00Z"}],
         "entitlements":[{"original_transaction_id":"1000123","transaction_id":"1000124","product_id":"team.yearly"}]}
        """
        let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: try export([], server: .included(Data(server.utf8)))) as? [String: Any])
        // Only the server's part: the list of kinds left out names them in words.
        let text = String(decoding: try JSONSerialization.data(withJSONObject: try XCTUnwrap(top["server"])), as: UTF8.self)
        for gone in ["40.1234", "-83.5678", "41.5", "42.25", "43.5", "43.55", "-86.55", "44.5", "\"track\"", "outline", "ring", "coordinates",
                     "avg_heart_rate", "151", "effort", "88", "\"hr\"", "Alex", "alex", "1000123", "1000124", "target_id", "MEM-B", "team.yearly", "entitlements"] {
            XCTAssertFalse(text.contains(gone), "\(gone) must not be in the file")
        }
        for kept in ["total_distance_m", "5000", "mean_x", "mean_y", "duration_s", "Header", "Park Pitch 2", "spam", "MEM-OTHER was rude"] {
            XCTAssertTrue(text.contains(kept), "\(kept) belongs in the file")
        }
    }

    private func leftOut(_ server: String) throws -> [String: Bool] {
        let file = try MatchExport.decode(try export([], server: .included(Data(server.utf8))))
        let list = try XCTUnwrap(file.serverLeftOut)
        XCTAssertEqual(list.map(\.kind), ["Team codes", "Device and member ids", "Other people's names and ids",
                                          "Routes and field outlines from earlier versions", "Heart rate and effort from earlier versions",
                                          "Purchase records", "Other internal details"], "always all kinds, in this order")
        return Dictionary(uniqueKeysWithValues: list.map { ($0.kind, $0.held) })
    }

    func testEachKindOfLeftOutIsHeldOnlyWhenSomethingOfItWasRemoved() throws {
        let nothing = try leftOut(#"{"matches":[{"uuid":"m1","stats":{"total_distance_m":5,"mean_x":0.4,"mean_y":0.6}}]}"#)
        XCTAssertTrue(nothing.values.allSatisfy { !$0 })

        func onlyHeld(_ server: String, _ kind: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let held = try leftOut(server)
            XCTAssertEqual(held.filter(\.value).map(\.key), [kind], server, file: file, line: line)
        }
        try onlyHeld(#"{"team_code":"ABCD-1234"}"#, "Team codes")
        try onlyHeld(#"{"player":{"memberships":[{"team_code":"ABCD-1234"}]}}"#, "Team codes")
        try onlyHeld(#"{"device_id":"dev-1"}"#, "Device and member ids")
        try onlyHeld(#"{"memberships":[{"member_id":"mem-1"}]}"#, "Device and member ids")
        try onlyHeld(#"{"reports":[{"target_id":"mem-2"}]}"#, "Other people's names and ids")
        try onlyHeld(#"{"blocks":[{"player_name":"Alex"}]}"#, "Other people's names and ids")
        try onlyHeld(#"{"matches":[{"track":{"coordinates":[[1.5,2.5]]}}]}"#, "Routes and field outlines from earlier versions")
        try onlyHeld(#"{"fields":[{"outline":[[1.5,2.5],[1.6,2.6]]}]}"#, "Routes and field outlines from earlier versions")
        try onlyHeld(#"{"entitlements":[{"product_id":"team.yearly"}]}"#, "Purchase records")
        try onlyHeld(#"{"matches":[{"stats":{"avg_heart_rate":150}}]}"#, "Heart rate and effort from earlier versions")
        try onlyHeld(#"{"matches":[{"stats":{"effort_score":9}}]}"#, "Heart rate and effort from earlier versions")
        try onlyHeld(#"{"entitlements":[{"transaction_id":"100"}]}"#, "Purchase records")
        try onlyHeld(#"{"entitlements":[{"app_account_token":"tok"}]}"#, "Purchase records")
        try onlyHeld(#"{"events":[{"hidden_by":"somebody"}]}"#, "Other internal details")
    }

    func testEmptyValuesAreNotHeld() throws {
        let held = try leftOut(#"{"team_code":null,"device_id":"","matches":[{"track":{},"outline":[],"stats":{"heart_rate":null}}],"blocks":[],"entitlements":[],"other":[{"token":[]}],"events":[{"hidden_by":{}}]}"#)
        XCTAssertTrue(held.values.allSatisfy { !$0 }, "\(held)")
    }

    func testBlocksKeepOnlyTheirCount() throws {
        let data = try export([], server: .included(Data(#"{"blocks":[{"member_id":"m1","player_name":"Alex"},{"member_id":"m2","player_name":"Sam"}]}"#.utf8)))
        let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let server = try XCTUnwrap(top["server"] as? [String: Any])
        XCTAssertEqual(server["blockCount"] as? Int, 2)
        XCTAssertNil(server["blocks"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Alex"))
        let none = try export([], server: .included(Data(#"{"blocks":[]}"#.utf8)))
        XCTAssertEqual(((try JSONSerialization.jsonObject(with: none) as? [String: Any])?["server"] as? [String: Any])?["blockCount"] as? Int, 0)
    }

    /// Walks the encoded server part: no key or value of a kind that was left out may be anywhere in it.
    func testNothingOfALeftOutKindIsStillThereWhenTheEncodedServerPartIsWalked() throws {
        let server = """
        {"device_id":"DEV-1","exported_at":"2026-01-01T00:00:00Z","device":{"id":"dev-1","vendor_identifier":"DEV-1","sessions":[{"uuid":"s1","track":{"coordinates":[[40.5,-83.5]]}}]},
         "player":{"name":"Sam"},
         "memberships":[{"team_code":"QZXW-4821","member_id":"MEM-OWN","role":"captain"}],
         "matches":[{"uuid":"m1","team_code":"QZXW-4821","stats":{"total_distance_m":5000,"mean_x":0.4,"heart_rate":150,"effort":7}}],
         "events":[{"id":"e1","device_id":"DEV-1","hidden_by":"MOD-9","reviewed_by":"MOD-8","note":"Header"}],
         "reports":[{"reporter_device_id":"DEV-1","target_id":"MEM-OTHER","reason":"spam"}],
         "blocks":[{"member_id":"MEM-B","player_name":"Alex","team_code":"QZXW-4821"}],
         "fields":[{"name":"Park Pitch 2","outline":[[41.5,-84.5],[41.6,-84.6]],"rect_center_lat":41.55,"rect_center_lon":-84.55}],
         "entitlements":[{"original_transaction_id":"1000123","transaction_id":"1000124","app_account_token":"TOK-1","product_id":"team.yearly"}]}
        """
        let data = try export([], server: .included(Data(server.utf8)))
        let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let part = try XCTUnwrap(top["server"])
        var keys: [String] = [], values: [String] = []
        func walk(_ node: Any) {
            if let object = node as? [String: Any] { for (key, value) in object { keys.append(key.lowercased()); walk(value) } }
            else if let list = node as? [Any] { list.forEach(walk) }
            else { values.append("\(node)".lowercased()) }
        }
        walk(part)
        let forbiddenKeys = ["team_code", "device_id", "member_id", "vendor_identifier", "reporter_device_id", "target_id", "hidden_by", "reviewed_by",
                             "track", "coordinates", "outline", "rect_center_lat", "rect_center_lon", "heart_rate", "effort", "entitlements", "product_id",
                             "original_transaction_id", "transaction_id", "app_account_token", "player_name", "blocks"]
        let forbiddenValues = ["qzxw-4821", "dev-1", "mem-own", "mem-other", "mem-b", "mod-9", "mod-8", "alex", "tok-1", "1000123", "1000124", "team.yearly",
                               "40.5", "-83.5", "41.5", "41.55", "-84.55", "150"]
        for key in forbiddenKeys { XCTAssertFalse(keys.contains(key), "key \(key) is still there") }
        for value in forbiddenValues { XCTAssertFalse(values.contains { $0.contains(value) }, "value \(value) is still there") }
        XCTAssertTrue(keys.contains("blockcount") || keys.contains("blockCount".lowercased()))
        let held = try XCTUnwrap(try MatchExport.decode(data).serverLeftOut)
        XCTAssertTrue(held.allSatisfy(\.held), "this server part held every kind")
    }

    func testMeanPositionIsKept() throws {
        let data = try export([], server: .included(Data(#"{"matches":[{"stats":{"mean_x":0.4,"mean_y":0.6}}]}"#.utf8)))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("mean_x") && text.contains("mean_y"))
    }

    func testAnswerThatIsNotJSONIsMissingNotIncluded() async {
        let part = await MatchExport.serverPart(unavailable: nil) { Data("<html>nope</html>".utf8) }
        XCTAssertEqual(part, .missing(.unreadableAnswer))
    }

    func testWaitingFilesAreMergedOverTheSavedRecordAndSavedComesFirst() throws {
        let saved = try folder()
        let waiting = try folder()
        var edited = bareRecord(idA, notes: "typed on the phone")
        edited.opponent = "Rovers"
        try save(edited, in: saved)
        var received = bareRecord(idA, notes: nil)
        received.events = [MatchEvent(kind: .goalMine, date: kickoff)]
        try save(received, in: waiting, as: "d1")
        try save(bareRecord(idB, notes: "only waiting"), in: waiting, as: "d2")
        try save(bareRecord(idC, notes: "only saved"), in: saved)

        let phone = MatchExport.readPhoneRecords(in: saved, waitingIn: waiting)
        XCTAssertEqual(phone.records.count, 3)
        let merged = try XCTUnwrap(phone.records.first { $0.id == UUID(uuidString: idA)! })
        XCTAssertEqual(merged.written.notes, "typed on the phone", "what was said on the phone is kept")
        XCTAssertEqual(merged.written.opponent, "Rovers")
        XCTAssertEqual(merged.written.events.count, 1, "the watch's events are taken")
        XCTAssertEqual(phone.records.last?.id, UUID(uuidString: idB), "what is only waiting comes after what was saved")
        XCTAssertEqual(phone.unreadableCount + phone.unreadableWaiting, 0)
    }

    func testAFileThatDisappearedSinceTheListingIsSkippedNotCounted() throws {
        let saved = try folder()
        let waiting = try folder()
        // A link to nothing is listed but can't be opened, as a file the inbox just moved.
        try FileManager.default.createSymbolicLink(at: saved.appendingPathComponent("\(idA).json"), withDestinationURL: saved.appendingPathComponent("gone"))
        try FileManager.default.createSymbolicLink(at: waiting.appendingPathComponent("d1.json"), withDestinationURL: waiting.appendingPathComponent("gone"))
        let phone = MatchExport.readPhoneRecords(in: saved, waitingIn: waiting)
        XCTAssertEqual(phone.unreadableCount, 0)
        XCTAssertEqual(phone.unreadableWaiting, 0)
        XCTAssertTrue(phone.unreadableIDs.isEmpty)
        XCTAssertTrue(phone.records.isEmpty)
    }

    func testARecordSavedUnderTheWatchsIDJoinsItsWorkoutNotAsASecondMatch() throws {
        let directory = try folder()
        try save(bareRecord(idB, notes: "under the watch's id"), in: directory)
        let workout = MatchExport.Source(id: UUID(uuidString: idA)!, workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(60),
                                         isOurs: true, externalID: UUID(uuidString: idB))
        let joined = MatchExport.sources(listed: [workout], phone: MatchExport.readPhoneRecords(in: directory), deleted: nothingDeleted)
        XCTAssertEqual(joined.sources.count, 1)
        XCTAssertEqual(joined.sources.first?.id, UUID(uuidString: idA))
        XCTAssertEqual(joined.sources.first?.record?.written.notes, "under the watch's id")
    }

    func testASeparateRecordUnderTheWatchsIDIsNotLost() throws {
        let directory = try folder()
        try save(bareRecord(idA, notes: "started on the phone"), in: directory)
        try save(bareRecord(idB, notes: "from the watch, not merged yet"), in: directory)
        let workout = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true, externalID: UUID(uuidString: idB))
        let joined = MatchExport.sources(listed: [workout], phone: MatchExport.readPhoneRecords(in: directory), deleted: nothingDeleted)
        XCTAssertEqual(joined.sources.compactMap(\.record?.written.notes), ["started on the phone", "from the watch, not merged yet"])
    }

    func testTwoWaitingFilesForOneMatchAreMerged() throws {
        let waiting = try folder()
        for (name, note) in [("d1", "typed"), ("d2", nil)] { try save(bareRecord(idA, notes: note), in: waiting, as: name) }
        let phone = MatchExport.readPhoneRecords(in: try folder(), waitingIn: waiting)
        XCTAssertEqual(phone.records.map(\.written.notes), ["typed"])
    }

    func testAnUnreadableFileIsStillCountedWhenAnotherCopyStandsInForIt() throws {
        let directory = try folder()
        try Data("not a record".utf8).write(to: directory.appendingPathComponent("\(idA).json"))
        try save(bareRecord(idB, notes: "another copy"), in: directory)
        let workout = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true, externalID: UUID(uuidString: idB))
        let joined = MatchExport.sources(listed: [workout], phone: MatchExport.readPhoneRecords(in: directory), deleted: nothingDeleted)
        XCTAssertEqual(joined.sources.compactMap(\.record?.written.notes), ["another copy"])
        XCTAssertEqual(joined.unreadableMatches, 1)
    }

    private let nothingDeleted = DeletedMatches(writtenDown: [], hidden: [])
    /// As a match is written down when no workout of it was there to be shown.
    private func deletedWithoutWorkout(_ id: String) -> DeletedMatches {
        .init(writtenDown: [UUID(uuidString: id)!], hidden: [UUID(uuidString: id)!])
    }

    func testTheOtherWorkoutOfADeletedMatchIsExportedAsTheListShowsIt() throws {
        // Two workouts of one interrupted recording, each a row. The one that isn't listed any more was deleted.
        let listed = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true, externalID: UUID(uuidString: idC))
        let directory = try folder()
        try save(bareRecord(idB, originalID: idC), in: directory)
        let deleted = DeletedMatches(writtenDown: [UUID(uuidString: idB)!, UUID(uuidString: idC)!], hidden: [])
        let joined = MatchExport.sources(listed: [listed], phone: MatchExport.readPhoneRecords(in: directory), deleted: deleted)
        XCTAssertEqual(joined.sources.map(\.id), [listed.id])
        XCTAssertNil(joined.sources.first?.record, "the deleted record isn't given to it")

        // The same when Health failed and only its record is there.
        let other = try folder()
        try save(bareRecord(idA, originalID: idC), in: other)
        let alone = MatchExport.sources(listed: [], phone: MatchExport.readPhoneRecords(in: other), deleted: deleted)
        XCTAssertEqual(alone.sources.compactMap(\.record?.written.notes), ["typed"])
    }

    func testOfTwoWorkoutsOfOneRecordingOnlyTheOneWithTheRecordGetsIt() throws {
        let directory = try folder()
        try save(bareRecord(idA, originalID: idC, notes: "typed"), in: directory)
        let listed = [idA, idB].map { MatchExport.Source(id: UUID(uuidString: $0)!, isOurs: true, externalID: UUID(uuidString: idC)) }
        let joined = MatchExport.sources(listed: listed, phone: MatchExport.readPhoneRecords(in: directory), deleted: nothingDeleted)
        XCTAssertEqual(joined.sources.map(\.id), listed.map(\.id))
        XCTAssertEqual(joined.sources.map(\.record?.written.notes), ["typed", nil])

        // Not moved to a workout yet: still under the watch's id, and still one match's.
        let earlier = try folder()
        try save(bareRecord(idC, notes: "typed"), in: earlier)
        let waiting = MatchExport.sources(listed: listed, phone: MatchExport.readPhoneRecords(in: earlier), deleted: nothingDeleted)
        XCTAssertEqual(waiting.sources.map(\.record?.written.notes), ["typed", nil])
    }

    func testListedMatchesTheUserDeletedAreLeftOutToo() throws {
        let directory = try folder()
        try save(bareRecord(idB, originalID: idC), in: directory)
        let phone = MatchExport.readPhoneRecords(in: directory)
        let byID = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true)
        let byExternalID = MatchExport.Source(id: UUID(uuidString: idA)!, isOurs: true, externalID: UUID(uuidString: idB))
        let byRecord = MatchExport.Source(id: UUID(uuidString: idB)!, isOurs: true)
        for (listed, deleted) in [(byExternalID, idB), (byRecord, idC)] {
            let joined = MatchExport.sources(listed: [listed], phone: phone, deleted: deletedWithoutWorkout(deleted))
            XCTAssertTrue(joined.sources.isEmpty, "deleted as \(deleted)")
        }
        XCTAssertTrue(MatchExport.sources(listed: [byID], phone: MatchExport.PhoneRecords(), deleted: .init(writtenDown: [UUID(uuidString: idA)!], hidden: [])).sources.isEmpty)
        XCTAssertEqual(MatchExport.sources(listed: [byID], phone: phone, deleted: nothingDeleted).sources.count, 2)
    }

    func testDistanceThatIsUnknownIsLeftOutNotWrittenAsZero() throws {
        let unknown = MatchExport.Source(id: UUID(), workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(60), distanceMeters: 0, isOurs: true)
        let none = MatchExport.Source(id: UUID(), workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(60), isOurs: true)
        let text = String(decoding: try export([unknown, none]), as: UTF8.self)
        XCTAssertFalse(text.contains("distanceMeters"))
    }

    func testServerMissingSaysWhy() throws {
        for reason: MatchExport.ServerMissing in [.noConnection, .notAllowedNow, .notRegistered, .deletionWaiting, .deletionNotConfirmed, .identityChanged, .couldNotBeReached] {
            let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: try export([], server: .missing(reason))) as? [String: Any])
            XCTAssertNil(top["server"])
            XCTAssertEqual(top["serverMissing"] as? String, reason.plainReason)
            XCTAssertFalse(reason.plainReason.isEmpty)
        }
        let notJSON = try export([], server: .included(Data("<html>".utf8)))
        XCTAssertEqual(try MatchExport.decode(notJSON).serverMissing, MatchExport.ServerMissing.unreadableAnswer.plainReason)
    }

    func testServerPartGivesUpAfterTheTimeoutAndNeverThrows() async {
        let started = Date()
        let slow = await MatchExport.serverPart(unavailable: nil, timeout: 0.2) {
            // Ignores cancellation on purpose: the export mustn't wait for it.
            await withCheckedContinuation { _ in }
        }
        XCTAssertEqual(slow, .missing(.noConnection))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)

        let offline = await MatchExport.serverPart(unavailable: nil) { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(offline, .missing(.noConnection))
        let changed = await MatchExport.serverPart(unavailable: nil) { throw DeviceRegistrationError.identityChanged }
        XCTAssertEqual(changed, .missing(.identityChanged))
        let other = await MatchExport.serverPart(unavailable: nil) { throw APIError.httpStatus(500) }
        XCTAssertEqual(other, .missing(.couldNotBeReached))
        let fine = await MatchExport.serverPart(unavailable: nil) { Data("{}".utf8) }
        XCTAssertEqual(fine, .included(Data("{}".utf8)))
    }

    func testServerIsNotAskedWhenItShouldNotBe() async {
        let asked = AskedFlag()
        let part = await MatchExport.serverPart(unavailable: .deletionWaiting) { asked.set(); return Data() }
        XCTAssertEqual(part, .missing(.deletionWaiting))
        XCTAssertFalse(asked.isSet)
    }

    func testRecordWithNoWorkoutCountsAsOursAndABareWorkoutDoesNot() throws {
        let record = fullRecord()
        let recordOnly = MatchExport.Source(id: record.id, record: record)
        let bare = MatchExport.Source(id: UUID(), workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(600))
        let file = try MatchExport.decode(try export([recordOnly, bare]))
        XCTAssertEqual(file.matches.first { $0.id == record.id }?.isOurs, true)
        XCTAssertEqual(file.matches.first { $0.id == bare.id }?.isOurs, false)
        XCTAssertEqual(file.matches.first { $0.id == bare.id }?.durationSeconds, 600)
    }

    func testUnknownKeysAreIgnoredWhenDecoding() throws {
        let json = """
        {"format":"match-tracks-export","version":7,"exportedAt":"2023-11-14T22:13:20.000Z","appVersion":"9.9","futureKey":{"a":1},
         "unreadableMatches":0,"matches":[{"id":"00000000-0000-0000-0000-000000000001","start":"2023-11-14T22:13:20.250Z","format":"hockey",
         "isOurs":false,"somethingNew":[1,2],"record":{"events":[{"id":"00000000-0000-0000-0000-0000000000E1","kind":"newKind",
         "date":"2023-11-14T22:13:21.000Z","source":"robot","extra":true}],"alsoNew":"x"}}]}
        """
        let file = try MatchExport.decode(Data(json.utf8))
        XCTAssertEqual(file.version, 7)
        XCTAssertEqual(file.matches.first?.format, "hockey")
        XCTAssertEqual(file.matches.first?.record?.events.first?.kind, "newKind")
    }

    func testNoTeamCodeCoordinatesHeartRateOrSensorNumbersAreWritten() throws {
        let text = String(decoding: try export([source(fullRecord())]), as: UTF8.self)
        for secret in [secretTeamCode, "teamCode", "\(secretLatitude)", "\(secretLongitude)", "40.1234", "-83.6543", "latitude", "longitude",
                       "\"track\"", "speedMetersPerSecond", "187", "heartRate", "bpm", "recovered", "Active", "motion", "reliability", "Watch6,1", "headings", "headingDegrees"] {
            XCTAssertFalse(text.contains(secret), "\(secret) must not be in the file")
        }
    }

    func testKeysAndFormatAreStable() throws {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        var record = MatchRecord(id: id, startDate: kickoff, endDate: kickoff.addingTimeInterval(3600), fieldID: nil,
                                 events: [MatchEvent(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!, kind: .goalAgainstUs,
                                                     date: kickoff.addingTimeInterval(60), note: "Late", source: .manual)],
                                 teamCode: secretTeamCode, opponent: "Rovers", notes: "Good")
        record.finalScore = FinalScore(us: 1, them: 2, mine: 0)
        record.keepsScore = true
        let data = try export([MatchExport.Source(id: id, workoutStart: kickoff, workoutEnd: kickoff.addingTimeInterval(3600),
                                                  workoutDuration: 3600, distanceMeters: 5000, isOurs: true, record: record)])
        let expected = """
        {
          "appVersion" : "1.0",
          "exportedAt" : "2023-11-16T02:00:00.000Z",
          "format" : "match-tracks-export",
          "matches" : [
            {
              "distanceMeters" : 5000,
              "durationSeconds" : 3600,
              "end" : "2023-11-14T23:13:20.250Z",
              "format" : "match",
              "id" : "00000000-0000-0000-0000-000000000001",
              "isOurs" : true,
              "record" : {
                "events" : [
                  {
                    "date" : "2023-11-14T22:14:20.250Z",
                    "id" : "00000000-0000-0000-0000-0000000000E1",
                    "kind" : "goalAgainst",
                    "note" : "Late",
                    "source" : "manual"
                  }
                ],
                "finalScore" : {
                  "mine" : 0,
                  "them" : 2,
                  "us" : 1
                },
                "keepsScore" : true,
                "notes" : "Good",
                "opponent" : "Rovers"
              },
              "start" : "2023-11-14T22:13:20.250Z"
            }
          ],
          "serverMissing" : "We couldn't confirm this iPhone's registration with our server. If you shared matches before, contact us.",
          "unreadableMatches" : 0,
          "version" : 1
        }
        """
        XCTAssertEqual(String(decoding: data, as: UTF8.self), expected)
    }
}

private final class AskedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
