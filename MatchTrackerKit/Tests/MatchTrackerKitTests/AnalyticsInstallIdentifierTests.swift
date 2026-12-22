import XCTest
@testable import MatchTrackerKit

final class AnalyticsInstallIdentifierTests: XCTestCase {
    private func makeIdentifier() -> (AnalyticsInstallIdentifier, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("analytics-id-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("id")
        return (AnalyticsInstallIdentifier(file: file), file)
    }

    func testNothingIsMadeBeforePermission() {
        let (identifier, file) = makeIdentifier()
        XCTAssertNil(identifier.current(isPermitted: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTheIdIsMadeOnceAndReused() throws {
        let (identifier, file) = makeIdentifier()
        let first = try XCTUnwrap(identifier.current(isPermitted: true))
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(identifier.current(isPermitted: true), first)
        XCTAssertEqual(AnalyticsInstallIdentifier(file: file).current(isPermitted: true), first, "kept across launches")
    }

    func testTheFileIsExcludedFromBackup() throws {
        let (identifier, file) = makeIdentifier()
        _ = identifier.current(isPermitted: true)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testAResetMakesANewIdAndPermissionIsStillNeeded() throws {
        let (identifier, _) = makeIdentifier()
        let first = try XCTUnwrap(identifier.current(isPermitted: true))
        identifier.reset()
        XCTAssertNil(identifier.current(isPermitted: false))
        let second = try XCTUnwrap(identifier.current(isPermitted: true))
        XCTAssertNotEqual(first, second)
    }

    func testAFileThatCannotBeReadIsNotReplaced() throws {
        let (identifier, file) = makeIdentifier()
        let first = try XCTUnwrap(identifier.current(isPermitted: true))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        XCTAssertNil(identifier.current(isPermitted: true), "no new id while the old one can't be read")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(identifier.current(isPermitted: true), first)
    }

    func testTwoInstallsDoNotShareAnId() throws {
        XCTAssertNotEqual(try XCTUnwrap(makeIdentifier().0.current(isPermitted: true)), try XCTUnwrap(makeIdentifier().0.current(isPermitted: true)))
    }
}
