import XCTest
@testable import MatchTrackerKit

final class NewestWinsRelayTests: XCTestCase {
    func testTheFirstStateGoesStraightOut() {
        var relay = NewestWinsRelay<Int>()
        XCTAssertEqual(relay.offer(1), 1)
    }

    func testWhileOneIsInFlightOnlyTheNewestIsKept() {
        var relay = NewestWinsRelay<Int>()
        _ = relay.offer(1)
        XCTAssertNil(relay.offer(2))
        XCTAssertNil(relay.offer(3))
        XCTAssertNil(relay.offer(4))
        XCTAssertEqual(relay.finished(), 4, "2 and 3 were never sent, and nothing older follows 4")
        XCTAssertNil(relay.finished(), "idle again")
        XCTAssertEqual(relay.offer(5), 5)
    }

    func testCancellingDropsWhatWasWaiting() {
        var relay = NewestWinsRelay<Int>()
        _ = relay.offer(1)
        _ = relay.offer(2)
        relay.cancel()
        XCTAssertEqual(relay.offer(3), 3, "idle, so it goes out")
        XCTAssertNil(relay.finished())
    }
}
