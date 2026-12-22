import XCTest
@testable import MatchTrackerKit

private final class Box: @unchecked Sendable { var codes: [String] = [] }

final class ConfirmedTeamsTests: XCTestCase {
    func testChangesMadeAtTheSameMomentDoNotOverwriteEachOther() {
        let box = Box()
        let teams = ConfirmedTeams(read: { box.codes }, write: { box.codes = $0 })
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            teams.change { $0.append("T\(index)") }
        }
        XCTAssertEqual(Set(teams.codes).count, 200, "every change is kept")
        teams.change { $0.removeAll { $0 == "T1" } }
        XCTAssertFalse(teams.codes.contains("T1"))
        teams.replace(with: [])
        XCTAssertEqual(teams.codes, [])
    }
}
