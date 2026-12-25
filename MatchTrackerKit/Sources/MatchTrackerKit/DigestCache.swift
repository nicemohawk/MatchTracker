import Foundation

// MARK: - Digest cache

/// Every match's digest as it sits on disk, with enough about what each was computed from to tell
/// when it no longer holds.
public struct DigestCache: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public var digest: MatchDigest
        /// The record it was computed from (`MatchRecord.digestStamp`); "" without one.
        public var recordStamp: String
        /// Where the match was played, and the fields saved around there at the time.
        public var center: Coordinate2D?
        public var fieldStamp: String
        /// Computed while Health didn't share all of the match, so it's computed again once it does.
        public var isIncomplete: Bool?

        public init(digest: MatchDigest, record: MatchRecord?, center: Coordinate2D?, fields: [FieldModel],
                    isIncomplete: Bool = false) {
            self.digest = digest
            self.isIncomplete = isIncomplete
            self.recordStamp = record?.digestStamp ?? ""
            self.center = center
            self.fieldStamp = DigestCache.fieldStamp(near: center, fields: fields)
        }

        /// The digest to show until it's computed again: one from before an edit takes what the player wrote from the record.
        public func digest(with record: MatchRecord) -> MatchDigest {
            guard recordStamp != record.digestStamp else { return digest }
            var updated = digest
            updated.takeResult(from: record)
            return updated
        }

        /// What to store over `earlier`: an incomplete digest never costs what was measured before.
        public func completed(by earlier: Entry?) -> Entry {
            guard isIncomplete == true, let earlier else { return self }
            var entry = self
            entry.digest = digest.filledIn(from: earlier.digest)
            return entry
        }
    }

    public var entries: [UUID: Entry]

    public init(entries: [UUID: Entry] = [:]) {
        self.entries = entries
    }

    /// Reading keeps whatever still decodes, so one bad entry doesn't cost the rest.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        entries = container.allKeys.reduce(into: [:]) { result, key in
            guard let id = UUID(uuidString: key.stringValue) else { return }
            result[id] = try? container.decode(Entry.self, forKey: key)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for (id, entry) in entries {
            try container.encode(entry, forKey: Key(stringValue: id.uuidString))
        }
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// Whether a match's digest can still be shown as it is. `isReadable`: Health shares all of the match now.
    public func isCurrent(_ id: UUID, record: MatchRecord?, fields: [FieldModel], isReadable: Bool = true) -> Bool {
        guard let entry = entries[id], !(isReadable && entry.isIncomplete == true) else { return false }
        return entry.digest.version == MatchDigest.currentVersion
            && entry.recordStamp == record?.digestStamp ?? ""
            && entry.fieldStamp == Self.fieldStamp(near: entry.center, fields: fields)
    }

    /// The fields that could claim a match played here.
    static func fieldStamp(near center: Coordinate2D?, fields: [FieldModel]) -> String {
        guard let center else { return "" }
        let nearby = fields
            .filter { haversineMeters($0.rectangle.center, center) < 300 }
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { field in
                let rectangle = field.rectangle
                // Rounded: geometry survives a JSON round trip only to the last bit or so.
                return String(format: "%@ %@ %.6f %.6f %.1f %.1f %.1f", field.id.uuidString, field.name,
                              rectangle.center.latitude, rectangle.center.longitude, rectangle.lengthMeters,
                              rectangle.widthMeters, rectangle.headingDegrees)
            }
        return stableHash(Data(nearby.joined(separator: "\n").utf8))
    }
}

public extension MatchRecord {
    /// Changes whenever a digest of this record would.
    var digestStamp: String {
        var stripped = self
        stripped.headings = nil
        stripped.track = nil
        stripped.notes = nil
        stripped.motion = nil
        stripped.recoveredHeartRates = nil
        stripped.reviewedAt = nil
        let encoder = MatchTrackerJSON.encoder()
        encoder.outputFormatting = .sortedKeys
        // Marked, so a digest from before the copy was read is computed again.
        let heartRates = recoveredHeartRates.map { "h\($0.count)" } ?? ""
        return "\(track?.count ?? 0)\(motion == nil ? "" : "m")\(heartRates)-" + stableHash((try? encoder.encode(stripped)) ?? Data())
    }
}

/// FNV-1a. `Hasher` is seeded per launch, so it can't be compared with what's on disk.
private func stableHash(_ data: Data) -> String {
    let hash = data.reduce(into: UInt64(0xcbf2_9ce4_8422_2325)) { hash, byte in
        hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
    }
    return String(hash, radix: 16)
}
