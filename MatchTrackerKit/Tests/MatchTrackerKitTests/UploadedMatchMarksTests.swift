import XCTest
@testable import MatchTrackerKit

final class UploadedMatchMarksTests: XCTestCase {
    func testMarksMadeAndTakenOffFromManyThreadsAreNeverLost() {
        let box = LockedList<String>()
        let storage = Storage()
        let marks = UploadedMatchMarks(read: { storage.get() }, write: { storage.set($0) })
        let kept = (0..<200).map { _ in UUID() }
        let dropped = (0..<200).map { _ in UUID() }
        marks.mark(dropped)
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            marks.mark([kept[index]])
            marks.unmark([dropped[index]])
        }
        XCTAssertEqual(marks.ids, Set(kept), "every mark stays and every unmark took effect")
        marks.removeAll()
        XCTAssertTrue(marks.ids.isEmpty)
        _ = box
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [String] = []
        func get() -> [String] { lock.withLock { value } }
        func set(_ new: [String]) { lock.withLock { value = new } }
    }
}
