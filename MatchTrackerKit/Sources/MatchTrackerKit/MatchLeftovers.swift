import Foundation

/// The route and heart-rate files of matches that are gone from the watch. Each match removes its own when it is saved
/// or thrown away; these are from the ones that never got there, such as a match whose file could never be read.
public enum MatchLeftovers {
    /// A match may be under way, or being saved, without a file that says so. None lasts this long.
    static let minimumAge: TimeInterval = 2 * 86400

    /// Call only when no match is in progress and none is set aside: an unreadable one can't say which files are its own.
    /// - Parameter isOnWatch: whether a match with this id is still on the watch.
    /// - Returns: the files that were removed.
    @discardableResult
    public static func remove(from directory: URL, now: Date = Date(), isOnWatch: (UUID) -> Bool) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { file in
            guard let id = matchID(of: file), !isOnWatch(id),
                  let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(modified) >= minimumAge else { return false }
            return (try? FileManager.default.removeItem(at: file)) != nil
        }
    }

    /// Nil for every other file in the folder.
    private static func matchID(of file: URL) -> UUID? {
        guard file.pathExtension == "jsonl" else { return nil }
        let name = file.deletingPathExtension().lastPathComponent
        return ["route-", "checkpoints-"].first(where: name.hasPrefix).flatMap { UUID(uuidString: String(name.dropFirst($0.count))) }
    }
}
