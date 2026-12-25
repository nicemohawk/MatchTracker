import XCTest
@testable import MatchTrackerKit

final class MatchSaveResultTests: XCTestCase {
    func testAnotherTryIsPromisedOnlyWithSomethingToSave() {
        XCTAssertEqual(MatchSaveResult(isRecordSaved: false, isFileLeft: true), .savedLater)
        XCTAssertEqual(MatchSaveResult(isRecordSaved: false, isFileLeft: false), .lost)
    }

    func testASavedMatchIsSavedWhateverIsLeft() {
        XCTAssertEqual(MatchSaveResult(isRecordSaved: true, isFileLeft: true), .saved)
        XCTAssertEqual(MatchSaveResult(isRecordSaved: true, isFileLeft: false), .saved)
    }
}
