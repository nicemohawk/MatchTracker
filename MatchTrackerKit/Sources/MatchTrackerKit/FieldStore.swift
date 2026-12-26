import Foundation

/// JSON persistence + matching. Storage dir injected (app group container in apps, temp in tests).
public final class FieldStore {
    private let directory: URL
    private let fileURL: URL
    private let incompleteMarkerURL: URL
    private let watchListMarkerURL: URL
    private let deletedIDsURL: URL
    /// How long a copy of a damaged file is kept. It shows where the player's fields are.
    static let copiesKeptFor: TimeInterval = 30 * 86400
    public private(set) var fields: [FieldModel]
    /// How many fields the last `load()` could not read, when the file was damaged.
    public private(set) var unreadableFieldCount = 0
    private var couldNotRead = false
    private var isDamaged = false
    /// A file cut off in the middle doesn't say how many fields it held.
    private var isUnreadableCountKnown = true
    /// The watch is to be asked, and that couldn't be written down.
    private var couldNotAsk = false

    /// Whether `fields` is the player's whole list. It is not while the file can't be read right now, while it is damaged,
    /// and, after a damaged file was set aside, until the player changes a field on the phone (a save or a delete that worked)
    /// or the phone's list replaces it (`replaceAll`). The marker file keeps that across a relaunch. Anything that takes a
    /// field missing from the list to mean "deleted" must not run while this is false.
    public var isComplete: Bool {
        !couldNotRead && !isDamaged && !FileManager.default.fileExists(atPath: incompleteMarkerURL.path)
    }

    /// On the phone, whether fields were lost to a damaged file and the watch hasn't said yet which ones it still has. A
    /// change by the player doesn't end it, only `addBack` does. The marker file keeps it across a relaunch.
    public var needsWatchList: Bool {
        isDamaged || FileManager.default.fileExists(atPath: watchListMarkerURL.path)
    }

    /// Whether the watch may be sent this list, which replaces its own. Not while the watch may be the only one to have a field.
    public var canReplaceWatchList: Bool { !couldNotRead && !couldNotAsk && !needsWatchList }

    public init(directory: URL) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent("fields.json")
        self.incompleteMarkerURL = directory.appendingPathComponent("fields.incomplete")
        self.watchListMarkerURL = directory.appendingPathComponent("fields.needs-watch-list")
        self.deletedIDsURL = directory.appendingPathComponent("fields-deleted.json")
        self.fields = []
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// A file that is missing is no fields. One that can't be read right now throws and changes nothing. One that is
    /// damaged keeps every field that still decodes on its own.
    public func load() throws {
        removeCopies(copies.filter { Date().timeIntervalSince(Self.modified($0) ?? Date()) >= Self.copiesKeptFor })
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            fields = []
            couldNotRead = false
            isDamaged = false
            unreadableFieldCount = 0
            return
        }
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch {
            couldNotRead = true
            throw error
        }
        couldNotRead = false
        askForWhatAnEarlierVersionLost()
        if let decoded = try? Self.decoder().decode([FieldModel].self, from: data) {
            fields = decoded
            isDamaged = false
            unreadableFieldCount = 0
            return
        }
        let elementCount: Int?
        (fields, elementCount) = Self.readableFields(in: data)
        unreadableFieldCount = max(1, (elementCount ?? 0) - fields.count)
        isUnreadableCountKnown = elementCount != nil
        isDamaged = true
        MatchLog.error("fields file damaged: \(unreadableFieldCount) unreadable, \(fields.count) kept, \(data.count) bytes", category: "fields")
    }

    /// Each field on its own; what doesn't decode is dropped.
    /// - Returns: also how many elements there are, nil when the data isn't a list at all.
    public static func readableFields(in data: Data) -> (fields: [FieldModel], elementCount: Int?) {
        let elements = (try? JSONSerialization.jsonObject(with: data)) as? [Any]
        // Only an object is passed on: anything else is unreadable, and handing it to JSONSerialization would raise.
        let fields = (elements ?? []).compactMap { element in
            (element as? [String: Any])
                .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { try? decoder().decode(FieldModel.self, from: $0) }
        }
        return (fields, elements?.count)
    }

    /// An earlier version set a damaged file aside without asking the watch, and left the marker for that empty.
    private func askForWhatAnEarlierVersionLost() {
        guard (try? Data(contentsOf: incompleteMarkerURL))?.isEmpty == true else { return }
        do {
            try Self.unknownCount.write(to: watchListMarkerURL, options: .atomic)
            try Self.incompleteMark.write(to: incompleteMarkerURL, options: .atomic)
            couldNotAsk = false
        } catch {
            couldNotAsk = true
            MatchLog.error("fields: the watch can't be asked now", category: "fields")
        }
    }

    /// Before any change: a file that couldn't be read is read again (and the change doesn't go ahead if it still can't be),
    /// and a damaged one is copied aside, once for each distinct damage and never over an earlier copy. If the copy or its
    /// marker can't be written, nothing is overwritten.
    private func prepareToChange() throws {
        if couldNotRead { try load() }
        askForWhatAnEarlierVersionLost()
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let data = try Data(contentsOf: fileURL)
        guard (try? Self.decoder().decode([FieldModel].self, from: data)) == nil else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copyURL = directory.appendingPathComponent("fields.damaged-\(Self.fingerprint(of: data)).json")
        let isNewDamage = !FileManager.default.fileExists(atPath: copyURL.path)
        let isAsking = FileManager.default.fileExists(atPath: watchListMarkerURL.path)
        // Counted once for each damage, and before the copy is made: a crash in between counts it twice, never not at all.
        if isNewDamage || !isAsking {
            // Damage since the list was loaded cost nothing: all of it is still in memory.
            let lost = !isDamaged ? 0 : isUnreadableCountKnown ? unreadableFieldCount : nil
            let earlier = isAsking ? lostCount : 0
            let mark = lost.flatMap { lost in earlier.map { Data(String($0 + lost).utf8) } } ?? Self.unknownCount
            try mark.write(to: watchListMarkerURL, options: .atomic)
        }
        if isNewDamage { try data.write(to: copyURL, options: .atomic) }
        try Self.incompleteMark.write(to: incompleteMarkerURL, options: .atomic)
    }

    private static let unknownCount = Data("unknown".utf8), incompleteMark = Data("incomplete".utf8)

    /// How many fields the damage cost, until the watch has answered. Nil when that isn't known.
    private var lostCount: Int? {
        (try? String(contentsOf: watchListMarkerURL, encoding: .utf8)).flatMap(Int.init)
    }

    /// Adds the fields the watch still has and this list lost, and none the player deleted. A field that is here stays as it
    /// is. Does nothing unless `needsWatchList`: at any other time a field only the watch has is one that was deleted.
    /// - Returns: whether as many came back as were lost, false when that isn't known. Nil when nothing was asked.
    @discardableResult
    public func addBack(fromWatch watchFields: [FieldModel]) throws -> Bool? {
        guard needsWatchList else { return nil }
        var addedCount = 0
        // Without knowing what was deleted, nothing is added.
        let deleted = try deletedIDs()
        try change {
            let known = Set(fields.map(\.id))
            let missing = watchFields.filter { !known.contains($0.id) && deleted?.contains($0.id) == false }
            missing.forEach(insert)
            addedCount = missing.count
        }
        let cameBack = lostCount.map { addedCount >= $0 } ?? false
        try? FileManager.default.removeItem(at: watchListMarkerURL)
        return cameBack
    }

    /// The ids of deleted fields, and those fields had before they were given another. Nil when the file is damaged; one
    /// that can't be read right now throws.
    private func deletedIDs() throws -> Set<UUID>? {
        guard FileManager.default.fileExists(atPath: deletedIDsURL.path) else { return [] }
        let data = try Data(contentsOf: deletedIDsURL)
        return try? JSONDecoder().decode(Set<UUID>.self, from: data)
    }

    /// Whether the player deleted the field, or it was given another id. False when that can't be read.
    public func isDeleted(id: UUID) -> Bool {
        (try? deletedIDs())?.contains(id) == true
    }

    /// The field as it is here now, with the outline satellite imagery gave for `original`. Nil when there is nothing left
    /// to correct: the field was deleted, given another id or moved while the imagery loaded.
    public func corrected(_ original: FieldModel, to rectangle: OrientedRectangle) -> FieldModel? {
        guard var field = fields.first(where: { $0.id == original.id }), field.rectangle == original.rectangle else { return nil }
        field.rectangle = rectangle
        field.source = .satellite
        return field
    }

    /// A damaged file is left alone: while it is there, nothing is added back.
    private func writeDown(deleted ids: some Sequence<UUID>) throws {
        guard let known = try deletedIDs() else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(JSONEncoder().encode(known.union(ids)), deletedIDsURL)
    }

    /// The copies of damaged files, from this version or an earlier one.
    private var copies: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("fields.damaged-") }
    }

    private func removeCopies(_ copies: [URL]) {
        for copy in copies { try? FileManager.default.removeItem(at: copy) }
    }

    private static func modified(_ file: URL) -> Date? {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// FNV-1a: names a copy by what is in it.
    private static func fingerprint(of data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }

    /// - Parameter completesTheList: for what the player does on the phone, and for the phone's list replacing this one.
    private func change(completesTheList: Bool = false, _ edit: () -> Void) throws {
        try prepareToChange()
        let before = fields
        edit()
        do { try persist() } catch {
            // What wasn't written isn't kept either, or the next change would write it.
            fields = before
            throw error
        }
        isDamaged = false
        unreadableFieldCount = 0
        if completesTheList { try? FileManager.default.removeItem(at: incompleteMarkerURL) }
    }

    /// Insert or replace by id.
    /// - Parameter completesTheList: true only for what the player does on the phone. A field saved by itself, such as one the
    ///   watch recorded or an automatic name, doesn't make an incomplete list complete.
    public func save(_ field: FieldModel, completesTheList: Bool = false) throws {
        try change(completesTheList: completesTheList) { insert(field) }
    }

    private func insert(_ field: FieldModel) {
        if let index = fields.firstIndex(where: { $0.id == field.id }) {
            fields[index] = field
        } else {
            fields.append(field)
        }
    }

    /// Gives a field the uuid `newID`, in step: the new one is saved first, and the old one is deleted only after
    /// that has worked and its uuid is written down. A save that fails changes nothing, and the old field stays.
    /// - Returns: the renamed field, or nil when there is no field with `id`.
    public func reissue(id: UUID, as newID: UUID) throws -> FieldModel? {
        try prepareToChange()
        guard let index = fields.firstIndex(where: { $0.id == id }) else { return nil }
        var renewed = fields[index]
        renewed.id = newID
        try change { fields.insert(renewed, at: index + 1) }
        guard (try? writeDown(deleted: [id])) != nil else { return renewed }
        try? change { fields.removeAll { $0.id == id } }
        return renewed
    }

    /// After a crash between saving a renamed field and deleting the old one both are here: the new one
    /// is kept and the old one dropped.
    /// - Parameter reissues: old uuid to the new one, as the upload queue recorded them.
    public func dropReissuedOriginals(_ reissues: [UUID: UUID]) {
        let ids = Set(fields.map(\.id))
        let originals = reissues.filter { ids.contains($0.key) && ids.contains($0.value) }.keys
        guard !originals.isEmpty, isComplete else { return }
        guard (try? writeDown(deleted: originals)) != nil else { return }
        try? change { fields.removeAll { originals.contains($0.id) } }
    }

    /// Copies of damaged files go too: they may still hold the deleted field. The id is written down first, or the field
    /// isn't deleted: a watch that hasn't heard could otherwise bring it back. (A damaged file of ids doesn't stop it, since
    /// nothing is brought back then.)
    public func delete(id: UUID) throws {
        let deletedBefore = try deletedIDs()
        try writeDown(deleted: [id])
        do { try change(completesTheList: true) { fields.removeAll { $0.id == id } } } catch {
            // The field is still here, so it isn't a deleted one.
            if let deletedBefore { try? write(JSONEncoder().encode(deletedBefore), deletedIDsURL) }
            throw error
        }
        removeCopies(copies)
    }

    /// Replace the whole field list with a single persist — for mirroring an authoritative
    /// list (e.g. from the paired phone) without one encode + disk write per field.
    /// Earlier copies of damaged files go: they may hold a field that was since deleted on the phone.
    public func replaceAll(_ fields: [FieldModel]) throws {
        let earlierCopies = copies
        try change(completesTheList: true) { self.fields = fields }
        removeCopies(earlierCopies)
    }

    /// How the list and the deleted ids are written, so a test can let a write fail.
    var write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }

    private func persist() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(fields)
        try write(data, fileURL)
    }

    /// Tolerance (meters) used when scoring how much of a track falls inside a candidate field.
    private static let matchToleranceMeters = 10.0

    /// The saved field a match was played on: the one its record names, else the best match.
    /// Either must hold most of the track. The watch pins a field from one fix at kickoff, which
    /// can be a neighbor, and a field the play doesn't sit inside is worse than none.
    public func resolve(recordFieldID: UUID?, track: [TrackPoint]) -> FieldModel? {
        // A few hundred samples settle a coverage fraction.
        let samples = stride(from: 0, to: track.count, by: max(1, track.count / 300)).map { track[$0].coordinate }
        func holds(_ field: FieldModel) -> Bool {
            let projector = FieldProjector(rectangle: field.rectangle)
            return samples.filter { projector.isOnField($0, marginMeters: 10) }.count * 2 >= samples.count
        }
        let named = fields.first { $0.id == recordFieldID }
        guard !samples.isEmpty else { return named }
        if let named, holds(named) { return named }
        return bestMatch(for: samples).flatMap { holds($0) ? $0 : nil }
    }

    /// Which field is this track being played on? Scores candidate fields by the fraction
    /// of samples inside (with 10 m tolerance), tie-breaking by mean distance to center — this
    /// disambiguates side-by-side and rotated/overlapping fields. Returns nil if best < 0.5.
    public func bestMatch(for samples: [Coordinate2D]) -> FieldModel? {
        let usable = samples.filter(isPlausibleCoordinate)
        guard !usable.isEmpty else { return nil }

        var best: (field: FieldModel, score: Double, meanDistance: Double)?
        for field in fields {
            let projector = FieldProjector(rectangle: field.rectangle)
            let insideCount = usable.filter { projector.contains($0, toleranceMeters: Self.matchToleranceMeters) }.count
            let score = Double(insideCount) / Double(usable.count)

            let frame = ENUFrame(reference: field.rectangle.center)
            let meanDistance = mean(usable.map { hypot(Double(frame.project($0).x), Double(frame.project($0).y)) })

            if let current = best {
                let scoreDelta = score - current.score
                let better = scoreDelta > 1e-9 || (abs(scoreDelta) <= 1e-9 && meanDistance < current.meanDistance)
                if better { best = (field, score, meanDistance) }
            } else {
                best = (field, score, meanDistance)
            }
        }

        guard let result = best, result.score >= 0.5 else { return nil }
        return result.field
    }

    /// Post-match learning hook: match the track against known fields. On a match, refine the
    /// stored rectangle (observation-count-weighted average of center/size/heading) and bump
    /// observationCount. With no match, try inference and return a `.proposed` FieldModel
    /// (source: .inferred) for user confirmation — NOT auto-saved.
    public func recordObservation(track: [TrackPoint]) -> FieldObservationResult {
        recordObservation(track: track, inferred: FieldGeometry.inferFieldRectangle(from: track))
    }

    /// - Parameter inferred: `FieldGeometry.inferFieldRectangle` of the track, which takes long enough on a watch to be
    ///   worked out away from the main thread.
    public func recordObservation(track: [TrackPoint], inferred: OrientedRectangle?) -> FieldObservationResult {
        let samples = track.map(\.coordinate)
        // A list that can't be changed now is not refined: what matched is still reported.
        let canChange = (try? prepareToChange()) != nil

        if let matched = bestMatch(for: samples),
           let index = fields.firstIndex(where: { $0.id == matched.id }) {
            guard canChange else { return .matched(fields[index]) }
            if let observed = inferred {
                fields[index].rectangle = Self.weightedAverage(
                    existing: fields[index].rectangle,
                    existingWeight: Double(max(fields[index].observationCount, 1)),
                    observed: observed
                )
            }
            fields[index].observationCount += 1
            try? change { }
            return .matched(fields[index])
        }

        guard let rectangle = inferred else {
            return .none
        }

        let proposed = FieldModel(
            id: UUID(),
            name: "New Field",
            createdAt: Date(),
            outline: [],
            rectangle: rectangle,
            source: .inferred,
            observationCount: 1
        )
        return .proposed(proposed)
    }

    /// Observation-count-weighted blend of the stored rectangle with a freshly observed one.
    /// Center/length/width are linear averages; heading is averaged in the folded 0..<180
    /// domain via a doubled-angle unit-vector mean (so 179° and 1° average near 0°, not 90°).
    private static func weightedAverage(existing: OrientedRectangle, existingWeight: Double, observed: OrientedRectangle) -> OrientedRectangle {
        let totalWeight = existingWeight + 1
        let center = Coordinate2D(
            latitude: (existing.center.latitude * existingWeight + observed.center.latitude) / totalWeight,
            longitude: (existing.center.longitude * existingWeight + observed.center.longitude) / totalWeight
        )
        let length = (existing.lengthMeters * existingWeight + observed.lengthMeters) / totalWeight
        let width = (existing.widthMeters * existingWeight + observed.widthMeters) / totalWeight

        let existingRadians = existing.headingDegrees * 2 * .pi / 180
        let observedRadians = observed.headingDegrees * 2 * .pi / 180
        let sumX = cos(existingRadians) * existingWeight + cos(observedRadians)
        let sumY = sin(existingRadians) * existingWeight + sin(observedRadians)
        let heading = foldHeading(atan2(sumY, sumX) * 180 / .pi / 2)

        return makeOrientedRectangle(center: center, lengthMeters: length, widthMeters: width, headingDegrees: heading)
    }
}

public enum FieldObservationResult: Sendable {
    case matched(FieldModel)   // existing field found; geometry refined in place
    case proposed(FieldModel)  // plausible new field inferred; caller asks user to confirm/save
    case none                  // track unusable for field inference
}
