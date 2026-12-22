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

    func testRecordOnceIsNotSpentWhileNothingIsListening() {
        let recorder = Recorder()
        let defaults = freshDefaults()
        XCTAssertFalse(AnalyticsCenter.recordOnce(.paywallViewed, defaults: defaults, analytics: NoAnalytics()))
        XCTAssertTrue(AnalyticsCenter.recordOnce(.paywallViewed, defaults: defaults, analytics: recorder), "still unspent once analytics starts")
    }

    func testMarkingRecordedSpendsTheFlagWithoutSending() {
        let recorder = Recorder()
        let defaults = freshDefaults()
        AnalyticsCenter.markRecordedOnce(.firstMatchRecorded, defaults: defaults)
        XCTAssertFalse(AnalyticsCenter.recordOnce(.firstMatchRecorded, defaults: defaults, analytics: recorder))
        XCTAssertTrue(recorder.events.isEmpty)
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

    func testParametersAreOnlyTheSmallFixedSet() {
        XCTAssertEqual(AnalyticsEvent.matchShared(format: "story").parameters, ["format": "story"])
        XCTAssertTrue(AnalyticsEvent.purchased.parameters.isEmpty)
        XCTAssertTrue(AnalyticsEvent.teamCreated.parameters.isEmpty)
    }

    func testDiagnosticCarriesOnlyCoarseFields() {
        let event = AnalyticsEvent.diagnosticReceived(kind: "hang", appVersion: "1.0 (18)", osVersion: "iOS 26.1",
                                                      exceptionType: "none", hangDurationBucket: "2to5s")
        XCTAssertEqual(event.name, "diagnosticReceived")
        XCTAssertEqual(Set(event.parameters.keys),
                       ["kind", "appVersion", "osVersion", "exceptionType", "hangDurationBucket"])
    }

    func testHangDurationBuckets() {
        XCTAssertEqual(AnalyticsEvent.hangDurationBucket(seconds: 0.5), "under2s")
        XCTAssertEqual(AnalyticsEvent.hangDurationBucket(seconds: 2), "2to5s")
        XCTAssertEqual(AnalyticsEvent.hangDurationBucket(seconds: 7.5), "5to10s")
        XCTAssertEqual(AnalyticsEvent.hangDurationBucket(seconds: 60), "over10s")
    }

    func testAfterStoppingNothingSetUpLaterInTheRunIsListening() {
        defer { AnalyticsCenter.resumeForTests() }
        AnalyticsCenter.shared = Recorder()
        XCTAssertTrue(AnalyticsCenter.isActive)
        AnalyticsCenter.stopUntilNextLaunch()
        XCTAssertFalse(AnalyticsCenter.isActive)
        XCTAssertTrue(AnalyticsCenter.isStoppedUntilNextLaunch)
        AnalyticsCenter.shared = Recorder()
        XCTAssertFalse(AnalyticsCenter.isActive, "no new analytics in the same run")
    }
}
