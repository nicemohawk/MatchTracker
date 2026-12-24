import Foundation

/// The file behind Export My Data: every match on the phone, and what our server has.
///
/// The file is a player's only copy of what they typed (score, goals, cards, subs, notes), and a later
/// version will read it back in. So the types here are the file format, with their own explicit keys:
/// changing `MatchRecord` must never change the file. Enum values are written as plain strings, so a
/// value a later version adds is still read. Readers ignore keys they don't know (docs/EXPORT_FORMAT.md).
///
/// Left out on purpose: team codes, the GPS track, heading, heart rate,
/// energy, motion and reliability numbers. The route and heart rate are in Apple Health, except for a match
/// the watch had to recover without its workout.
public enum MatchExport {
    public static let formatName = "match-tracks-export"
    public static let version = 1

    // MARK: - The file

    public struct File: Codable, Equatable, Sendable {
        public var format: String
        public var version: Int
        public var exportedAt: Date
        public var appVersion: String
        public var matches: [Match]
        /// Match files on the phone, and files waiting from the watch, that couldn't be read or saved. Not in
        /// `matches` (apart from `recordUnreadable` marks), and not lost: they are still on the phone.
        public var unreadableMatches: Int
        /// What our server sent, less what `serverLeftOut` names. Present or `serverMissing`, never both.
        public var server: JSONValue?
        /// Each kind of thing taken out of `server`, and whether the server held any. Present with `server`.
        public var serverLeftOut: [LeftOut]?
        /// Why `server` isn't here, in plain words.
        public var serverMissing: String?

        private enum CodingKeys: String, CodingKey {
            case format, version, exportedAt, appVersion, matches, unreadableMatches, server, serverLeftOut, serverMissing
        }
    }

    public struct Match: Codable, Equatable, Sendable {
        public var id: UUID
        public var start: Date
        public var end: Date?
        /// "match", "smallSided" or "indoor".
        public var format: String
        public var fieldID: UUID?
        public var fieldName: String?
        public var distanceMeters: Double?
        public var durationSeconds: Double?
        /// Recorded with Match Tracks, not another app's workout.
        public var isOurs: Bool
        /// Nil when only a workout is known: nothing was typed or logged for it.
        public var record: Record?
        /// `true` when the match's record is on the iPhone but couldn't be read, so `record` is missing
        /// though something was saved. Absent otherwise.
        public var recordUnreadable: Bool?

        private enum CodingKeys: String, CodingKey {
            case id, start, end, format, fieldID, fieldName, distanceMeters, durationSeconds, isOurs, record, recordUnreadable
        }
    }

    public struct Record: Codable, Equatable, Sendable {
        public var sportID: String?
        public var opponent: String?
        public var notes: String?
        public var finalScore: Score?
        public var keepsScore: Bool?
        public var myGoals: Int?
        public var myAssists: Int?
        public var games: [Game]?
        public var trimmedStart: Date?
        public var trimmedEnd: Date?
        public var trimmedAutomatically: Bool?
        public var keepsWholeRecording: Bool?
        public var reportedPositions: [Position]?
        public var flipsAttack: Bool?
        public var rejectedSubOuts: Int?
        public var reviewedAt: Date?
        public var startedOnPhone: Bool?
        public var detectionVersion: Int?
        public var originalID: UUID?
        public var events: [Event]

        private enum CodingKeys: String, CodingKey {
            case sportID, opponent, notes, finalScore, keepsScore, myGoals, myAssists, games
            case trimmedStart, trimmedEnd, trimmedAutomatically, keepsWholeRecording
            case reportedPositions, flipsAttack, rejectedSubOuts, reviewedAt, startedOnPhone
            case detectionVersion, originalID, events
        }
    }

    public struct Score: Codable, Equatable, Sendable {
        public var us: Int
        public var them: Int
        /// How many of `us` the player scored.
        public var mine: Int

        private enum CodingKeys: String, CodingKey { case us, them, mine }
    }

    public struct Game: Codable, Equatable, Sendable {
        public var id: UUID
        public var start: Date
        public var end: Date
        public var score: Score?
        /// "won", "drawn" or "lost", when only that is remembered.
        public var outcome: String?

        private enum CodingKeys: String, CodingKey { case id, start, end, score, outcome }
    }

    public struct Position: Codable, Equatable, Sendable {
        /// "goalkeeper", "defender", "midfielder" or "forward".
        public var role: String
        /// "left", "center" or "right"; nil for a role with no side.
        public var side: String?

        private enum CodingKeys: String, CodingKey { case role, side }
    }

    public struct Event: Codable, Equatable, Sendable {
        public var id: UUID
        /// The stable name of what happened, such as "goalFor" for a goal for us.
        public var kind: String
        public var date: Date
        /// "manual" or "automatic".
        public var source: String
        public var note: String?

        private enum CodingKeys: String, CodingKey { case id, kind, date, source, note }
    }

    // MARK: - Building it

    /// What the phone saved for one match, as the file writes it. Made as each file is read, so a whole
    /// route never stays in memory.
    public struct SavedRecord: Sendable, Equatable {
        public var id: UUID
        public var originalID: UUID?
        public var startDate: Date
        public var endDate: Date?
        public var fieldID: UUID?
        public var format: MatchFormat?
        public var hasWatchData: Bool
        var written: Record

        public init(_ record: MatchRecord) {
            id = record.id
            originalID = record.originalID
            startDate = record.startDate
            endDate = record.endDate
            fieldID = record.fieldID
            format = record.format
            hasWatchData = record.hasWatchData
            written = MatchExport.record(from: record)
        }
    }

    /// What the phone knows about one match: the workout's part, which may be missing, and the saved
    /// record, which may be too.
    public struct Source: Sendable {
        public var id: UUID
        public var workoutStart: Date?
        public var workoutEnd: Date?
        public var workoutDuration: TimeInterval?
        public var distanceMeters: Double?
        /// What the workout says, used when the record doesn't: `.indoor` or `.match`.
        public var workoutFormat: MatchFormat
        /// Whether the match list counts it as recorded with Match Tracks.
        public var isOurs: Bool
        /// The id the watch gave the match at kickoff, kept in its workout. Its record may still be saved under it.
        public var externalID: UUID?
        public var record: SavedRecord?
        /// Its record file is on the iPhone but couldn't be read.
        public var recordUnreadable = false

        public init(id: UUID, workoutStart: Date? = nil, workoutEnd: Date? = nil, workoutDuration: TimeInterval? = nil,
                    distanceMeters: Double? = nil, workoutFormat: MatchFormat = .match, isOurs: Bool = false,
                    externalID: UUID? = nil, record: MatchRecord? = nil) {
            self.id = id
            self.workoutStart = workoutStart
            self.workoutEnd = workoutEnd
            self.workoutDuration = workoutDuration
            self.distanceMeters = distanceMeters
            self.workoutFormat = workoutFormat
            self.isOurs = isOurs
            self.externalID = externalID
            self.record = record.map(SavedRecord.init)
        }

        init(id: UUID, isOurs: Bool, savedRecord: SavedRecord) {
            self.init(id: id, isOurs: isOurs)
            record = savedRecord
        }
    }

    /// The whole file as data: sorted keys, pretty printed, dates as ISO 8601 with fractional seconds.
    /// - Parameters:
    ///   - fieldNames: the saved fields, to name the one each match was played on.
    ///   - unreadableMatches: from `sources(listed:phone:isDeleted:)`.
    public static func data(matches sources: [Source], unreadableMatches: Int = 0, fieldNames: [UUID: String] = [:],
                            server: ServerPart, exportedAt: Date = Date(), appVersion: String) throws -> Data {
        var file = File(format: formatName, version: version, exportedAt: exportedAt, appVersion: appVersion,
                        matches: sources.map { match(from: $0, fieldNames: fieldNames) }
                            .sorted { ($0.start, $0.id.uuidString) > ($1.start, $1.id.uuidString) },
                        unreadableMatches: unreadableMatches)
        switch server {
        case .included(let json):
            if let value = try? JSONDecoder().decode(JSONValue.self, from: json) {
                let exported = value.forExport()
                file.server = exported.value
                file.serverLeftOut = exported.leftOut
            } else {
                file.serverMissing = ServerMissing.unreadableAnswer.plainReason
            }
        case .missing(let reason):
            file.serverMissing = reason.plainReason
        }
        return try encoder().encode(file)
    }

    private static func match(from source: Source, fieldNames: [UUID: String]) -> Match {
        let saved = source.record
        let start = saved?.startDate ?? source.workoutStart ?? .distantPast
        let end = saved?.endDate ?? source.workoutEnd
        // The same reading as the match list: the trim, else the workout, else the record's own span.
        var duration = source.workoutDuration
        if let saved, saved.written.trimmedStart != nil || saved.written.trimmedEnd != nil, let end {
            let trimmedStart = max(saved.written.trimmedStart ?? start, start)
            let trimmedEnd = min(saved.written.trimmedEnd ?? end, end)
            duration = trimmedStart < trimmedEnd ? trimmedEnd.timeIntervalSince(trimmedStart) : max(0, end.timeIntervalSince(start))
        } else if duration == nil, let end {
            duration = end.timeIntervalSince(start)
        }
        return Match(id: source.id, start: start, end: end, format: (saved?.format ?? source.workoutFormat).rawValue,
                     fieldID: saved?.fieldID, fieldName: saved?.fieldID.flatMap { fieldNames[$0] },
                     distanceMeters: source.distanceMeters.flatMap { $0 > 0 ? $0 : nil }, durationSeconds: duration,
                     // The record may have been read from disk after the list counted it.
                     isOurs: source.isOurs || saved?.hasWatchData == true, record: saved?.written,
                     recordUnreadable: source.recordUnreadable && saved == nil ? true : nil)
    }

    fileprivate static func record(from record: MatchRecord) -> Record {
        func score(_ score: FinalScore) -> Score { Score(us: score.us, them: score.them, mine: score.mine) }
        return Record(
            sportID: record.sportID, opponent: record.opponent, notes: record.notes,
            finalScore: record.finalScore.map(score), keepsScore: record.keepsScore,
            myGoals: record.myGoals, myAssists: record.myAssists,
            games: record.games?.map { Game(id: $0.id, start: $0.start, end: $0.end, score: $0.score.map(score), outcome: $0.outcome?.rawValue) },
            trimmedStart: record.trimmedStart, trimmedEnd: record.trimmedEnd,
            trimmedAutomatically: record.trimmedAutomatically, keepsWholeRecording: record.keepsWholeRecording,
            reportedPositions: record.reportedPositions?.map { Position(role: $0.role.rawValue, side: $0.side?.rawValue) },
            flipsAttack: record.flipsAttack, rejectedSubOuts: record.rejectedSubOuts, reviewedAt: record.reviewedAt,
            startedOnPhone: record.startedOnPhone, detectionVersion: record.detection, originalID: record.originalID,
            events: record.events.map { Event(id: $0.id, kind: $0.kind.rawValue, date: $0.date, source: $0.source.rawValue, note: $0.note) })
    }

    // MARK: - The phone's records

    /// Everything read from the phone's folders. A file that can't be read is counted, never dropped quietly
    /// and never fatal.
    public struct PhoneRecords: Sendable {
        public var records: [SavedRecord] = []
        /// The ids in the names of match files that couldn't be read.
        public var unreadableIDs: Set<UUID> = []
        public var unreadableCount = 0
        /// Files waiting to become records (sent by the watch) that couldn't be read.
        public var unreadableWaiting = 0

        public init() {}
    }

    /// Every match record in a folder, and the readable ones among the files still waiting from the watch
    /// (their records couldn't be saved). A waiting file for a match that has a saved record is merged over it
    /// the way the inbox would. Each file becomes its small export record as it is read.
    /// Run it off the main actor: records carry their whole route.
    public static func readPhoneRecords(in directory: URL, waitingIn waiting: URL? = nil) -> PhoneRecords {
        func files(in folder: URL) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }
        }
        enum Read { case record(MatchRecord), gone, unreadable }
        func read(_ url: URL) -> Read {
            autoreleasepool {
                guard let data = try? Data(contentsOf: url) else {
                    // Moved or removed since it was listed (the inbox saved it): not unreadable.
                    return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .gone
                }
                return (try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: data)).map(Read.record) ?? .unreadable
            }
        }
        var phone = PhoneRecords()
        var waitingRecords: [UUID: MatchRecord] = [:]
        // Read before the saved folder is listed: a file that is gone by now has been saved, so that listing has it.
        for url in waiting.map(files(in:)) ?? [] {
            switch read(url) {
            case .record(let record): waitingRecords[record.id] = waitingRecords[record.id].map { record.keepingEdits(from: $0) } ?? record
            case .unreadable: phone.unreadableWaiting += 1
            case .gone: break
            }
        }
        // A saved file that is gone was given its workout's id, so the folder is listed again for its new name.
        var seen: Set<String> = []
        var mayHaveMoved = true
        while mayHaveMoved {
            mayHaveMoved = false
            for url in files(in: directory) where seen.insert(url.lastPathComponent).inserted {
                switch read(url) {
                case .record(let saved):
                    phone.records.append(SavedRecord(waitingRecords.removeValue(forKey: saved.id).map { $0.keepingEdits(from: saved) } ?? saved))
                case .unreadable:
                    phone.unreadableCount += 1
                    if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) { phone.unreadableIDs.insert(id) }
                case .gone: mayHaveMoved = true
                }
            }
        }
        // What is only waiting comes after what was saved.
        phone.records += waitingRecords.values.sorted { $0.id.uuidString < $1.id.uuidString }.map(SavedRecord.init)
        return phone
    }

    /// The matches for the file: the list, each with the record saved for it, and every other readable record
    /// as a match of its own, so nothing the player typed is left out because the list was still loading,
    /// Health failed, or it dropped a duplicate workout.
    ///
    /// A record is left out when the player deleted it, or when its id or `originalID` is already a match.
    /// - Parameter deleted: what the list leaves out, so that the file has the matches it shows.
    /// - Returns: the matches, and how many files couldn't be read and so aren't in them.
    public static func sources(listed: [Source], phone: PhoneRecords, deleted: DeletedMatches) -> (sources: [Source], unreadableMatches: Int) {
        var byID: [UUID: SavedRecord] = [:]
        var byOriginalID: [UUID: SavedRecord] = [:]
        var deletedRecordIDs: Set<UUID> = []
        for record in phone.records {
            guard !deleted.containsMatch(record.id, firstID: record.originalID) else { deletedRecordIDs.insert(record.id); continue }
            if byID[record.id] == nil { byID[record.id] = record }
            if let original = record.originalID, byOriginalID[original] == nil { byOriginalID[original] = record }
        }
        var covered: Set<UUID> = []
        // Two workouts of one recording share the id the watch gave it, but a record saved under it is one match's.
        var takenIDs = Set(listed.map(\.id))
        var rescuedFiles = 0
        var sources = listed.compactMap { listed -> Source? in
            var source = listed
            // A record the list knew under an id the phone has since changed (the id of its workout), or that the watch
            // saved under the id it gave at kickoff, is the same match.
            let memoryRecord = source.record
            let ids = [source.id] + (source.externalID.map { [$0] } ?? [])
            let recordUnderWatchID = source.externalID.flatMap { takenIDs.contains($0) ? nil : byID[$0] }
            let diskRecord = byID[source.id] ?? recordUnderWatchID ?? byOriginalID[source.id]
            if let diskRecord { takenIDs.insert(diskRecord.id) }
            source.record = diskRecord ?? memoryRecord
            let recordIDs = [source.record, memoryRecord].compactMap { $0 }.flatMap { [$0.id] + ($0.originalID.map { [$0] } ?? []) }
            // A match the player deleted stays out, and its record isn't added again as another match.
            let firstIDs = [source.externalID, memoryRecord?.originalID]
            guard !deletedRecordIDs.contains(source.id),
                  !firstIDs.contains(where: { deleted.containsMatch(source.id, firstID: $0) }) else { covered.formUnion(ids + recordIDs); return nil }
            if source.record == nil, ids.contains(where: phone.unreadableIDs.contains) { source.recordUnreadable = true }
            // Another copy from the disk may lack what the unreadable file holds; the list's own is that file.
            if diskRecord == nil, memoryRecord != nil, ids.contains(where: phone.unreadableIDs.contains) { rescuedFiles += 1 }
            // Not the external id: a separate record under it, not merged yet, is added below rather than lost.
            covered.formUnion([source.id] + recordIDs)
            return source
        }
        for record in byID.values.sorted(by: { ($0.startDate, $0.id.uuidString) > ($1.startDate, $1.id.uuidString) }) {
            let ids = [record.id] + (record.originalID.map { [$0] } ?? [])
            guard !ids.contains(where: covered.contains) else { continue }
            covered.formUnion(ids)
            sources.append(Source(id: record.id, isOurs: record.hasWatchData, savedRecord: record))
        }
        return (sources, phone.unreadableCount - rescuedFiles + phone.unreadableWaiting)
    }

    // MARK: - Reading it back

    /// The file as the types above, ignoring any key they don't know.
    public static func decode(_ data: Data) throws -> File {
        try decoder().decode(File.self, from: data)
    }

    // MARK: - Coders

    private static func formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let formatter = formatter()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let formatter = formatter()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = formatter.date(from: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an ISO 8601 date: \(text)"))
            }
            return date
        }
        return decoder
    }
}
