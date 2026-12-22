import Foundation

/// The random id usage counts are grouped under: made on this install, once the player has said they
/// are 13 or over, and kept in one small file in the app's own folder. It isn't synced, shared with
/// other apps, kept in a backup or carried over by a reinstall, and it is derived from nothing.
public struct AnalyticsInstallIdentifier: Sendable {
    private let file: URL

    /// - Parameter file: where the id is kept, in a folder only this app can reach.
    public init(file: URL) {
        self.file = file
    }

    /// The file in the app's Application Support folder.
    public static var standard: AnalyticsInstallIdentifier {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AnalyticsInstallIdentifier(file: folder.appendingPathComponent("analytics-install-id", isDirectory: false))
    }

    /// The id, made on first use. Nil, and nothing made, until `isPermitted` is true.
    public func current(isPermitted: Bool) -> String? {
        guard isPermitted else { return nil }
        if let stored = try? String(contentsOf: file, encoding: .utf8), UUID(uuidString: stored) != nil { return stored }
        let made = UUID().uuidString
        var excludedFromBackup = URLResourceValues()
        excludedFromBackup.isExcludedFromBackup = true
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try made.write(to: file, atomically: true, encoding: .utf8)
            var location = file
            try location.setResourceValues(excludedFromBackup)
        } catch {
            MatchLog.error("analytics id not kept: \(error.localizedDescription)", category: "analytics")
        }
        return made
    }

    /// Deletes the id. The next time analytics starts, it is a new one.
    public func reset() {
        try? FileManager.default.removeItem(at: file)
    }
}
