import Foundation

/// The server's part of the export file: asking for it, and why it may be missing.
extension MatchExport {
    public enum ServerPart: Equatable, Sendable {
        /// The server's JSON, as it sent it.
        case included(Data)
        case missing(ServerMissing)
    }

    /// Why the server's part isn't in the file. Each says only what is true of its case, and none says
    /// what the server holds.
    public enum ServerMissing: Equatable, Sendable {
        case noConnection
        /// The app may not contact our server from this iPhone now (such as before the age question is answered).
        case notAllowedNow
        /// This iPhone has no registration with our server now.
        case notRegistered
        /// A request to delete the server data is waiting for the server.
        case deletionWaiting
        /// A request to delete the server data was made and the server never confirmed it.
        case deletionNotConfirmed
        case identityChanged
        case couldNotBeReached
        case unreadableAnswer

        /// In the file, in English: it is data, not screen text.
        public var plainReason: String {
            switch self {
            case .noConnection: return "There was no connection to our server, or it took too long to answer."
            case .notAllowedNow: return "Match Tracks isn't allowed to contact our server from this iPhone now."
            case .notRegistered: return "We couldn't confirm this iPhone's registration with our server. If you shared matches before, contact us."
            case .deletionWaiting: return "A request to delete this iPhone's server data is waiting for our server to confirm it."
            case .deletionNotConfirmed: return "We couldn't confirm that this iPhone's server data is deleted."
            case .identityChanged: return "Our server's earlier data for this iPhone can't be reached from this install."
            case .couldNotBeReached: return "Our server couldn't be asked from this iPhone just now."
            case .unreadableAnswer: return "Our server answered with something that isn't readable as data."
            }
        }

        /// What an error from asking the server means for the player.
        public static func explaining(_ error: Error) -> ServerMissing {
            if error is URLError { return .noConnection }
            if let error = error as? DeviceRegistrationError, error == .identityChanged { return .identityChanged }
            return .couldNotBeReached
        }
    }

    /// One kind of thing taken out of the server's part, and whether the server held any.
    public struct LeftOut: Codable, Equatable, Sendable {
        public var kind: String
        public var held: Bool

        private enum CodingKeys: String, CodingKey { case kind, held }
    }

    /// The kinds taken out, in plain English. Worked out while filtering, so the list can't disagree with what was removed.
    enum LeftOutKind: String, CaseIterable {
        case teamCodes = "Team codes"
        case deviceAndMemberIDs = "Device and member ids"
        case otherPeople = "Other people's names and ids"
        case routes = "Routes and field outlines from earlier versions"
        case health = "Heart rate and effort from earlier versions"
        case purchases = "Purchase records"
        /// A removed value that fits no other kind, so nothing goes unsaid.
        case other = "Other internal details"
    }

    /// Asks for the server's part, waiting no longer than `timeout`. Never throws: a server that
    /// can't answer is a reason in the file, and the phone's part never depends on it.
    /// - Parameter unavailable: set when the server shouldn't be asked at all today.
    public static func serverPart(unavailable: ServerMissing?, timeout: TimeInterval = 10,
                                  fetch: @escaping @Sendable () async throws -> Data) async -> ServerPart {
        if let unavailable { return .missing(unavailable) }
        let answer = FirstAnswer<ServerPart>()
        let request = Task {
            do {
                let data = try await fetch()
                // An answer that isn't JSON is missing, not something to write into the file.
                answer.give((try? JSONDecoder().decode(JSONValue.self, from: data)) == nil ? .missing(.unreadableAnswer) : .included(data))
            } catch {
                answer.give(.missing(.explaining(error)))
            }
        }
        let timer = Task {
            guard (try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))) != nil else { return }
            answer.give(.missing(.noConnection))
        }
        let part = await answer.value
        request.cancel()
        timer.cancel()
        return part
    }

    /// Hands back whichever answer comes first, without waiting for the slower one to finish.
    private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Value?
        private var waiting: CheckedContinuation<Value, Never>?

        func give(_ value: Value) {
            lock.lock()
            defer { lock.unlock() }
            guard result == nil else { return }
            result = value
            waiting?.resume(returning: value)
            waiting = nil
        }

        var value: Value {
            get async {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    defer { lock.unlock() }
                    if let result { continuation.resume(returning: result) } else { waiting = continuation }
                }
            }
        }
    }

    /// Any JSON, so the server's part can sit inside the file with keys this app doesn't know.
    public enum JSONValue: Codable, Equatable, Sendable {
        case null
        case bool(Bool)
        case number(Decimal)
        case string(String)
        case array([JSONValue])
        case object([String: JSONValue])

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .null }
            else if let value = try? container.decode(Bool.self) { self = .bool(value) }
            else if let value = try? container.decode(Decimal.self) { self = .number(value) }
            else if let value = try? container.decode(String.self) { self = .string(value) }
            else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
            else { self = .object(try container.decode([String: JSONValue].self)) }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .null: try container.encodeNil()
            case .bool(let value): try container.encode(value)
            case .number(let value): try container.encode(value)
            case .string(let value): try container.encode(value)
            case .array(let value): try container.encode(value)
            case .object(let value): try container.encode(value)
            }
        }

        /// What goes in the file, and what was taken out of it: no codes or ids, no routes or other places, no heart
        /// rate or effort, and no names of blocked people (only how many).
        func forExport() -> (value: JSONValue, leftOut: [LeftOut]) {
            var identifiers: [String: LeftOutKind] = [:]
            collectIdentifiers(into: &identifiers, inBlocks: false)
            var held: Set<LeftOutKind> = []
            let value = filtered(identifiers: identifiers, held: &held) ?? .null
            return (value, LeftOutKind.allCases.map { LeftOut(kind: $0.rawValue, held: held.contains($0)) })
        }

        /// Nothing to keep: null, an empty text, list or object, or lists of nothing.
        private var isEmpty: Bool {
            switch self {
            case .null: true
            case .string(let text): text.isEmpty
            case .array(let values): values.allSatisfy(\.isEmpty)
            case .object(let values): values.values.allSatisfy(\.isEmpty)
            default: false
            }
        }

        private var isCoordinatePair: Bool {
            guard case .array(let numbers) = self, (2...3).contains(numbers.count) else { return false }
            return numbers.allSatisfy { if case .number = $0 { return true } else { return false } }
        }

        /// What a key says about its value, and whether the value turns up elsewhere under another key.
        private static func kind(ofKey key: String, inBlocks: Bool) -> (kind: LeftOutKind, searchesValue: Bool)? {
            let key = key.lowercased()
            let words = key.split { !$0.isLetter }.map(String.init)
            if ["heart", "pulse", "bpm", "effort"].contains(where: key.contains) || words.contains("hr") { return (.health, false) }
            if ["track", "coordinate", "outline", "boundary", "polygon", "latitude", "longitude", "location"].contains(where: key.contains)
                || !Set(words).isDisjoint(with: ["lat", "lon", "lng", "point", "points"]) { return (.routes, false) }
            // A name isn't looked for elsewhere: the player may share it.
            if inBlocks, key == "player_name" || key == "blocked_name" { return (.otherPeople, false) }
            if inBlocks, key.contains("member_id") { return (.otherPeople, true) }
            if key == "entitlements" || key.contains("token") || key.contains("transaction_id") { return (.purchases, key.contains("token")) }
            if key.contains("code") { return (.teamCodes, true) }
            if key.contains("member_id") || key.contains("device_") || key.contains("_device") || key.contains("identifier") {
                return (.deviceAndMemberIDs, true)
            }
            if key.contains("secret") { return (.other, true) }
            // Who did something, or the target of a report: an id, but also an ordinary word, so its value isn't looked for elsewhere.
            if key == "target_id" { return (.otherPeople, false) }
            if key.hasSuffix("_by") { return (.other, false) }
            return nil
        }

        private func collectIdentifiers(into found: inout [String: LeftOutKind], inBlocks: Bool) {
            switch self {
            case .array(let values): values.forEach { $0.collectIdentifiers(into: &found, inBlocks: inBlocks) }
            case .object(let values):
                for (key, value) in values {
                    if let named = Self.kind(ofKey: key, inBlocks: inBlocks), named.searchesValue,
                       case .string(let text) = value, !text.isEmpty {
                        found[text.lowercased()] = named.kind
                    }
                    value.collectIdentifiers(into: &found, inBlocks: inBlocks || key.lowercased() == "blocks")
                }
            default: break
            }
        }

        private func filtered(identifiers: [String: LeftOutKind], held: inout Set<LeftOutKind>) -> JSONValue? {
            switch self {
            case .string(let text):
                guard let kind = identifiers[text.lowercased()] else { return self }
                held.insert(kind)
                return nil
            case .array(let values):
                // A list of points, whatever it is called.
                if !values.isEmpty, values.allSatisfy(\.isCoordinatePair) { held.insert(.routes); return nil }
                return .array(values.compactMap { $0.filtered(identifiers: identifiers, held: &held) })
            case .object(let values):
                var kept: [String: JSONValue] = [:]
                for (key, value) in values {
                    if key.lowercased() == "blocks", case .array(let blocks) = value {
                        // Who the player blocked is theirs to keep, not the file's to pass on. How many stays.
                        for block in blocks { block.markBlock(held: &held) }
                        kept["blockCount"] = .number(Decimal(blocks.count))
                    } else if let named = Self.kind(ofKey: key, inBlocks: false) {
                        if !value.isEmpty { held.insert(named.kind) }
                    } else if let value = value.filtered(identifiers: identifiers, held: &held) {
                        kept[key] = value
                    }
                }
                return .object(kept)
            default: return self
            }
        }

        /// What a blocked person's entry holds, for the list of what was left out.
        private func markBlock(held: inout Set<LeftOutKind>) {
            guard case .object(let values) = self else { return }
            for (key, value) in values where !value.isEmpty {
                if let named = Self.kind(ofKey: key, inBlocks: true) { held.insert(named.kind) }
            }
        }
    }
}
