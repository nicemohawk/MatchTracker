import XCTest
@testable import MatchTrackerKit

final class EntitlementsTests: XCTestCase {
    func testProductsMapToTiers() {
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: SubscriptionProduct.plusYearly), .plus)
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: SubscriptionProduct.plusMonthly), .plus)
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: SubscriptionProduct.teamYearly), .team)
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: "something.else"), .free)
    }

    func testRetiredTeamMonthlyStillCountsAsTeam() {
        XCTAssertEqual(SubscriptionProduct.tier(forProductID: "com.nicemohawk.MatchTracker.team.monthly"), .team)
        XCTAssertFalse(SubscriptionProduct.teamForSale.contains(SubscriptionProduct.teamMonthlyRetired))
    }

    func testBestHeldTierWins() {
        XCTAssertEqual(SubscriptionProduct.tier(holding: [SubscriptionProduct.plusYearly, SubscriptionProduct.teamYearly]), .team)
        XCTAssertEqual(SubscriptionProduct.tier(holding: [String]()), .free)
    }

    func testTeamIncludesPlus() {
        for feature in GatedFeature.allCases where feature.requiredTier == .plus {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .team, hasRecordedMatch: true), .open)
        }
    }

    func testEachTierUnlocksItsOwnFeatures() {
        XCTAssertEqual(PaywallPolicy.state(of: .runBreakdown, tier: .free, hasRecordedMatch: true), .locked)
        XCTAssertEqual(PaywallPolicy.state(of: .runBreakdown, tier: .plus, hasRecordedMatch: true), .open)
        XCTAssertEqual(PaywallPolicy.state(of: .formation, tier: .plus, hasRecordedMatch: true), .locked)
        XCTAssertEqual(PaywallPolicy.state(of: .formation, tier: .team, hasRecordedMatch: true), .open)
    }

    func testOnlyNotesOnMomentsGuardTeamEvents() {
        // The team timeline itself is free: nothing about reading events is in the table, and notes are Team.
        XCTAssertEqual(GatedFeature.momentNotes.requiredTier, .team)
        XCTAssertEqual(PaywallPolicy.state(of: .momentNotes, tier: .free, hasRecordedMatch: true), .locked)
        XCTAssertEqual(PaywallPolicy.state(of: .momentNotes, tier: .team, hasRecordedMatch: true), .open)
        XCTAssertEqual(GatedFeature.allCases.filter { "\($0)".lowercased().contains("event") }.count, 0)
    }

    // MARK: A team's features

    private let teamFeatures = GatedFeature.allCases.filter { $0.requiredTier == .team }

    private func stats(matchesPlayed: [Int]) -> TeamStats {
        TeamStats(teamCode: "TEST", players: matchesPlayed.map {
            .init(name: "Player", matchesPlayed: $0, totalDistanceMeters: 0, goals: 0, assists: 0)
        })
    }

    func testACoachWhoNeverRecordsMeetsTheLocksOnceTheTeamHasAMatch() {
        for feature in teamFeatures {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: false, teamHasMatches: stats(matchesPlayed: [0, 1]).hasMatches), .locked)
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .team, hasRecordedMatch: false, teamHasMatches: true), .open)
        }
    }

    func testATeamWithoutAMatchIsOpenWhateverTheViewerHasRecorded() {
        for feature in teamFeatures {
            for hasRecordedMatch in [false, true] {
                XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: hasRecordedMatch, teamHasMatches: stats(matchesPlayed: []).hasMatches), .open)
                XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: hasRecordedMatch, teamHasMatches: stats(matchesPlayed: [0]).hasMatches), .open)
            }
        }
    }

    func testATeamsMatchesNeverLockPlus() {
        for feature in GatedFeature.allCases where feature.requiredTier == .plus {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: false, teamHasMatches: true), .open)
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: true, teamHasMatches: false), .locked)
        }
    }

    func testATeamStaysNotedWhenANewSeasonStartsEmptyAndOtherTeamsAreUntouched() {
        var teams = TeamsWithMatches()
        teams.note(stats(matchesPlayed: [2]), for: "A")
        teams.note(stats(matchesPlayed: []), for: "A")
        teams.note(stats(matchesPlayed: [0]), for: "B")
        XCTAssertEqual(teams.codes, ["A"])
    }

    func testLastSeasonsEventsNoteATeamThisSeasonsNumbersMiss() {
        let match = UUID()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let events = [(MatchEventKind.matchStart, 0.0), (.matchEnd, 3_600)].map { kind, offset in
            TeamEvent(playerName: "Player", matchUUID: match, kindRawValue: kind.rawValue, date: start.addingTimeInterval(offset))
        }
        var teams = TeamsWithMatches()
        teams.note(stats(matchesPlayed: []), for: "A")
        teams.note([TeamEvent](), for: "A")
        XCTAssertFalse(teams.contains("A"))
        teams.note(events, for: "A")
        XCTAssertTrue(teams.contains("A"))

        var fromCache = TeamsWithMatches()
        fromCache.note(TeamMinutes.matches(from: events).first, for: "A")
        XCTAssertTrue(fromCache.contains("A"))
    }

    func testATeamUnderANewCodeKeepsItsAnswer() {
        var teams = TeamsWithMatches(codes: ["OLD"])
        teams.move(from: "OLD", to: "NEW")
        teams.move(from: "UNKNOWN", to: "OTHER")
        XCTAssertEqual(teams.codes, ["NEW"])
    }

    func testARefusedLiveRequestIsNotNobodyPlaying() {
        XCTAssertEqual(TeamLivePhase.loading.answered(nil), .needsTeam)
        XCTAssertEqual(TeamLivePhase.loading.answered([]), .loaded)
        XCTAssertEqual(TeamLivePhase.needsTeam.answered([]), .loaded, "the team got Team")
        XCTAssertEqual(TeamLivePhase.needsTeam.failing("No signal"), .needsTeam)
        XCTAssertEqual(TeamLivePhase.loaded.failing("No signal"), .loaded)
        XCTAssertEqual(TeamLivePhase.loading.failing("No signal"), .failed("No signal"))
    }

    // MARK: Which matches start the locks

    private let ownSource = "com.nicemohawk.MatchTracker.watchkitapp"
    private let otherSource = "com.apple.health.1234"

    private func record(fromWatch: Bool) -> MatchRecord {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let point = TrackPoint(coordinate: Coordinate2D(latitude: 0, longitude: 0), timestamp: start, speedMetersPerSecond: 1,
                               courseDegrees: 0, horizontalAccuracy: 5)
        return MatchRecord(id: UUID(), startDate: start, endDate: start.addingTimeInterval(3600), fieldID: nil, events: [],
                           teamCode: nil, track: fromWatch ? [point] : nil)
    }

    func testAnOwnMatchFoundOnlyInHealthCounts() {
        // A new phone, or the app installed again: the workout is back, nothing else is.
        XCTAssertTrue(WorkoutSpan.isOurs(source: ownSource, remembered: nil, record: nil))
    }

    func testAnotherAppsWorkoutDoesNotCountEvenWhenImported() {
        XCTAssertFalse(WorkoutSpan.isOurs(source: otherSource, remembered: nil, record: nil))
        XCTAssertFalse(WorkoutSpan.isOurs(source: otherSource, remembered: true, record: record(fromWatch: false)))
    }

    func testAWatchRecordPairedWithAnotherAppsWorkoutCounts() {
        XCTAssertTrue(WorkoutSpan.isOurs(source: otherSource, remembered: false, record: record(fromWatch: true)))
    }

    func testAMatchWhoseWorkoutIsMissingIsKnownByTheLastListOrTheWatch() {
        XCTAssertTrue(WorkoutSpan.isOurs(source: nil, remembered: true, record: nil))
        XCTAssertFalse(WorkoutSpan.isOurs(source: nil, remembered: false, record: record(fromWatch: false)))
        XCTAssertTrue(WorkoutSpan.isOurs(source: nil, remembered: nil, record: record(fromWatch: true)))
        XCTAssertFalse(WorkoutSpan.isOurs(source: nil, remembered: nil, record: record(fromWatch: false)), "An import whose workout can't be read")
        XCTAssertFalse(WorkoutSpan.isOurs(source: nil, remembered: nil, record: nil))
    }

    func testOnlyOldWorkoutsFromOtherAppsLockNothing() {
        let hasRecordedMatch = [otherSource, "com.strava.stravaride"].contains { WorkoutSpan.isOurs(source: $0, remembered: nil, record: nil) }
        for feature in GatedFeature.allCases {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: hasRecordedMatch), .open)
        }
    }

    func testNoLockBeforeTheFirstMatch() {
        for feature in GatedFeature.allCases {
            XCTAssertEqual(PaywallPolicy.state(of: feature, tier: .free, hasRecordedMatch: false), .open)
        }
    }

    func testASubscriptionTheServerLastCalledActiveStopsCountingLongAfterItsEnd() {
        let end = Date(timeIntervalSince1970: 1_000_000)
        let held = ServerEntitlements(plus: .init(productID: "plus", status: .active, expiresAt: end))
        XCTAssertEqual(held.tier(at: end.addingTimeInterval(-60)), .plus)
        XCTAssertEqual(held.tier(at: end.addingTimeInterval(ServerEntitlements.expiryGrace - 60)), .plus, "a lost signal is forgiven for a while")
        XCTAssertEqual(held.tier(at: end.addingTimeInterval(ServerEntitlements.expiryGrace + 60)), .free)
        XCTAssertEqual(ServerEntitlements(plus: .init(productID: "plus", status: .active)).tier(at: end), .plus, "no end date: the status decides")
    }

    func testAnExpiredTeamSubscriptionCoversNothing() {
        let end = Date(timeIntervalSince1970: 1_000_000)
        let held = ServerEntitlements(teamSubscriptions: [
            .init(originalTransactionID: "1", productID: "team", status: .active, expiresAt: end, teamCode: nil)
        ])
        XCTAssertEqual(held.activeTeamSubscriptions(at: end).count, 1)
        XCTAssertTrue(held.activeTeamSubscriptions(at: end.addingTimeInterval(ServerEntitlements.expiryGrace + 1)).isEmpty)
    }

    func testATeamWithTeamStaysOpenWhenThisClockIsAhead() {
        let end = Date(timeIntervalSince1970: 1_000_000)
        let answered = end.addingTimeInterval(3600)
        let features = TeamFeatures(isActive: true, until: end, answeredAt: answered)
        XCTAssertTrue(features.isOn(at: answered))
        XCTAssertTrue(features.isOn(at: answered.addingTimeInterval(86_399)))
        XCTAssertFalse(features.isOn(at: answered.addingTimeInterval(86_400)), "then it is asked about again")
        XCTAssertTrue(features.needsAsking(at: answered.addingTimeInterval(86_400)))
        let fromTheFuture = TeamFeatures(isActive: true, until: end, answeredAt: end.addingTimeInterval(7 * 86_400))
        XCTAssertFalse(fromTheFuture.isOn(at: end.addingTimeInterval(60)), "the clock was set back since")
    }

    func testATeamWhoseTeamRanOutIsLocked() {
        let end = Date(timeIntervalSince1970: 1_000_000)
        let beforeTheEnd = TeamFeatures(isActive: true, until: end, answeredAt: end.addingTimeInterval(-60))
        XCTAssertTrue(beforeTheEnd.isOn(at: end.addingTimeInterval(-1)))
        XCTAssertFalse(beforeTheEnd.isOn(at: end.addingTimeInterval(1)), "an answer from before the end says nothing about after it")
        XCTAssertTrue(beforeTheEnd.needsAsking(at: end.addingTimeInterval(1)))
        let refused = TeamFeatures(isActive: false, until: end, answeredAt: end.addingTimeInterval(60))
        XCTAssertFalse(refused.isOn(at: end.addingTimeInterval(61)))
        XCTAssertFalse(refused.needsAsking(at: end.addingTimeInterval(61)))
    }

    func testAnAnswerKeptByAnEarlierVersionIsStillRead() throws {
        let kept = Data(#"{"isActive":true,"until":1000}"#.utf8)
        let features = try JSONDecoder().decode(TeamFeatures.self, from: kept)
        XCTAssertNil(features.answeredAt)
        XCTAssertTrue(features.isOn(at: Date(timeIntervalSinceReferenceDate: 999)))
        XCTAssertFalse(features.isOn(at: Date(timeIntervalSinceReferenceDate: 1001)))
    }
}
