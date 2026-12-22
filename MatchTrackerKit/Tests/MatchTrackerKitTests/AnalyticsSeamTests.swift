import XCTest
@testable import MatchTrackerKit

final class AnalyticsSeamTests: XCTestCase {
    private final class Recorder: Analytics, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [AnalyticsEvent] = []
        var events: [AnalyticsEvent] { lock.lock(); defer { lock.unlock() }; return stored }
        func record(_ event: AnalyticsEvent) { lock.lock(); stored.append(event); lock.unlock() }
    }

    private func freshDefaults() -> UserDefaults {
        let suiteName = "AnalyticsSeamTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    func testRecordOnceFiresOnlyTheFirstTime() {
        let recorder = Recorder()
        let defaults = freshDefaults()
        XCTAssertTrue(AnalyticsCenter.recordOnce(.firstMatchRecorded, defaults: defaults, analytics: recorder))
        XCTAssertFalse(AnalyticsCenter.recordOnce(.firstMatchRecorded, defaults: defaults, analytics: recorder))
        XCTAssertEqual(recorder.events, [.firstMatchRecorded])
    }

    func testRecordOnceRemembersAcrossInstancesOfDefaults() {
        let recorder = Recorder()
        let suiteName = "AnalyticsSeamTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        AnalyticsCenter.recordOnce(.firstMatchRecorded, defaults: UserDefaults(suiteName: suiteName)!, analytics: recorder)
        AnalyticsCenter.recordOnce(.firstMatchRecorded, defaults: UserDefaults(suiteName: suiteName)!, analytics: recorder)
        XCTAssertEqual(recorder.events.count, 1)
    }

    func testOnceFlagsAreSeparatePerEvent() {
        let recorder = Recorder()
        let defaults = freshDefaults()
        AnalyticsCenter.recordOnce(.firstMatchRecorded, defaults: defaults, analytics: recorder)
        AnalyticsCenter.recordOnce(.onboardingCompleted, defaults: defaults, analytics: recorder)
        XCTAssertEqual(recorder.events, [.firstMatchRecorded, .onboardingCompleted])
    }

    func testSharedDefaultsToDoingNothingAndCanBeReplaced() {
        let recorder = Recorder()
        AnalyticsCenter.shared.record(.paywallViewed)
        AnalyticsCenter.shared = recorder
        defer { AnalyticsCenter.shared = NoAnalytics() }
        AnalyticsCenter.shared.record(.purchased)
        XCTAssertEqual(recorder.events, [.purchased])
    }
}
