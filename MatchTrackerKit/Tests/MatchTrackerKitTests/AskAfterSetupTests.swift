import XCTest
@testable import MatchTrackerKit

/// Nothing is asked, read or loaded until the player has said they're 13 or over.
final class AskAfterSetupTests: XCTestCase {
    func testOnlyAnOverAnswerLetsThePhoneSetUp() {
        XCTAssertTrue(AgeStatus.maySetUp(isThirteenOrOver: true))
        XCTAssertFalse(AgeStatus.maySetUp(isThirteenOrOver: false), "under 13 keeps it that way")
        XCTAssertFalse(AgeStatus.maySetUp(isThirteenOrOver: nil), "not answered yet")
    }

    func testTheAgePageNeverBringsUpTheHealthRequestEarly() {
        XCTAssertFalse(AgeStatus.mayAskForHealthUnprompted(hasOnboarded: false, isThirteenOrOver: true), "answered during onboarding, before the Health page")
        XCTAssertFalse(AgeStatus.mayAskForHealthUnprompted(hasOnboarded: true, isThirteenOrOver: nil), "an updating player, question still open")
        XCTAssertFalse(AgeStatus.mayAskForHealthUnprompted(hasOnboarded: true, isThirteenOrOver: false))
        XCTAssertTrue(AgeStatus.mayAskForHealthUnprompted(hasOnboarded: true, isThirteenOrOver: true))
    }

    func testAWatchThatNeverRecordedWaitsAndOneThatDidKeepsRecording() {
        XCTAssertEqual(AgeStatus.watchRecording(received: nil, hasRecordedBefore: false), .needsPhoneSetup)
        XCTAssertEqual(AgeStatus.watchRecording(received: .unanswered, hasRecordedBefore: false), .needsPhoneSetup)
        XCTAssertEqual(AgeStatus.watchRecording(received: .thirteenOrOver, hasRecordedBefore: false), .allowed, "the phone's answer starts it")
        XCTAssertEqual(AgeStatus.watchRecording(received: .underThirteen, hasRecordedBefore: false), .notAvailable)
        XCTAssertEqual(AgeStatus.watchRecording(received: .unanswered, hasRecordedBefore: true), .allowed, "recorded before the update: as today")
        XCTAssertEqual(AgeStatus.watchRecording(received: nil, hasRecordedBefore: true), .allowed)
        XCTAssertEqual(AgeStatus.watchRecording(received: .underThirteen, hasRecordedBefore: true), .notAvailable)
    }

    private final class FakeStore: @unchecked Sendable {
        private(set) var calls: [String] = []
        func loadProducts() async { calls.append("products") }
        func refreshPurchases() async { calls.append("purchases") }
    }

    func testNothingLoadsFromTheStoreBeforeTheAnswerOrAfterUnder() async {
        for answer in [nil, false] as [Bool?] {
            let store = FakeStore()
            let loaded = await StoreLoading.start(isThirteenOrOver: answer, loadProducts: store.loadProducts, refreshPurchases: store.refreshPurchases)
            XCTAssertFalse(loaded)
            XCTAssertEqual(store.calls, [], "answer \(String(describing: answer))")
        }
    }

    func testTheAnswerAloneLoadsProductsAndPurchases() async {
        let store = FakeStore()
        let loaded = await StoreLoading.start(isThirteenOrOver: true, loadProducts: store.loadProducts, refreshPurchases: store.refreshPurchases)
        XCTAssertTrue(loaded)
        XCTAssertEqual(store.calls, ["products", "purchases"])
    }

    /// The same call serves launch and the moment of the answer, so an answered player loads at launch as now.
    func testAnAnsweredPlayerLoadsAtLaunchAndAnUnansweredOneLoadsWhenAnswering() async {
        let store = FakeStore()
        await StoreLoading.start(isThirteenOrOver: nil, loadProducts: store.loadProducts, refreshPurchases: store.refreshPurchases)
        XCTAssertEqual(store.calls, [])
        await StoreLoading.start(isThirteenOrOver: true, loadProducts: store.loadProducts, refreshPurchases: store.refreshPurchases)
        XCTAssertEqual(store.calls, ["products", "purchases"])
    }
}
