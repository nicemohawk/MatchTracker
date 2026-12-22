import XCTest
@testable import MatchTrackerKit

final class TeamJoinPlanTests: XCTestCase {
    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000_000) }

    private func makePlan(_ suite: String = UUID().uuidString, clock: Clock = Clock()) -> (TeamJoinPlan, UserDefaults, Clock) {
        let defaults = UserDefaults(suiteName: "joinplan-\(suite)")!
        return (TeamJoinPlan(defaults: defaults, now: { clock.now }), defaults, clock)
    }

    func testARemovedOrArchivedTeamIsNeverAskedAgainUntilThePlayerJoinsAgain() {
        for (error, verdict): (Error, TeamJoinPlan.Verdict) in [(APIError.rejected(status: 403, reason: "removed"), .removed),
                                                                 (APIError.rejected(status: 409, reason: "team_archived"), .archived)] {
            let (plan, defaults, clock) = makePlan()
            XCTAssertEqual(plan.record(error, for: "ABC"), verdict)
            clock.now.addTimeInterval(30 * 86_400)
            XCTAssertFalse(plan.mayTry("ABC"))
            // Across a launch too.
            XCTAssertFalse(TeamJoinPlan(defaults: defaults, now: { clock.now }).mayTry("ABC"))
            XCTAssertTrue(plan.mayTry("OTHER"))
            plan.joinedAgain("ABC")
            XCTAssertTrue(plan.mayTry("ABC"))
        }
    }

    func testARateLimitWaitsForAsLongAsTheServerSaidAndSurvivesALaunch() {
        let (plan, defaults, clock) = makePlan()
        plan.record(APIError.rateLimited(retryAfter: 3_600), for: "ABC")
        clock.now.addTimeInterval(3_599)
        XCTAssertFalse(TeamJoinPlan(defaults: defaults, now: { clock.now }).mayTry("ABC"))
        XCTAssertTrue(plan.mayTry("OTHER"), "only that team waits")
        clock.now.addTimeInterval(2)
        XCTAssertTrue(TeamJoinPlan(defaults: defaults, now: { clock.now }).mayTry("ABC"))
    }

    func testNoAnswerOrAServerErrorWaitsALongerTimeEachTime() {
        let (plan, _, clock) = makePlan()
        var waits: [TimeInterval] = []
        for error in [URLError(.timedOut) as Error, APIError.httpStatus(503), APIError.httpStatus(500)] {
            XCTAssertEqual(plan.record(error, for: "ABC"), .waiting)
            let start = clock.now
            var waited: TimeInterval = 0
            while !plan.mayTry("ABC") { clock.now.addTimeInterval(1); waited = clock.now.timeIntervalSince(start) }
            waits.append(waited)
        }
        XCTAssertEqual(waits, [60, 120, 240])
    }

    func testAnotherDefiniteRefusalWaitsForTheTapAndGetsOneAttemptPerTap() {
        let (plan, _, clock) = makePlan()
        XCTAssertEqual(plan.record(APIError.httpStatus(403), for: "ABC"), .refused)
        clock.now.addTimeInterval(7 * 86_400)
        XCTAssertFalse(plan.mayTry("ABC"))
        XCTAssertTrue(plan.awaitsTryAgain("ABC"))
        plan.allowOneAttempt("ABC")
        XCTAssertTrue(plan.mayTry("ABC"))
        // Refused again: it waits for the next tap.
        XCTAssertEqual(plan.record(APIError.httpStatus(403), for: "ABC"), .refused)
        XCTAssertFalse(plan.mayTry("ABC"))
        plan.succeeded("ABC")
        XCTAssertTrue(plan.mayTry("ABC"))
        XCTAssertFalse(plan.awaitsTryAgain("ABC"))
    }

    func testStatusesThatAreNotAnAnswerAboutTheJoinAreRetriedByThemselves() {
        for status in [401, 404, 408, 502] {
            let (plan, _, _) = makePlan()
            XCTAssertEqual(plan.record(APIError.httpStatus(status), for: "ABC"), .waiting, "\(status)")
            XCTAssertFalse(plan.awaitsTryAgain("ABC"), "\(status)")
        }
    }

    func testTheJoinRoutesRefusalsReachThePlanWithTheirReasons() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s",
                               session: URLSession(configuration: config))
        for (status, reason, verdict): (Int, String, TeamJoinPlan.Verdict) in [(403, "removed", .removed), (409, "team_archived", .archived),
                                                                               (403, "something_new", .refused)] {
            RoutedURLProtocol.reset { _, _ in .init(status: status, body: #"{"reason":"\#(reason)"}"#) }
            do { try await client.joinTeam(code: "ABC"); XCTFail() } catch {
                XCTAssertEqual(makePlan().0.record(error, for: "ABC"), verdict, reason)
            }
        }
    }

    func testAJoinThatNeverLeftThePhoneIsNoFailureAndDoesNotLengthenTheWait() {
        let (plan, _, clock) = makePlan()
        plan.record(URLError(.timedOut), for: "ABC")
        let held: [Error] = [URLError(.notConnectedToInternet), DeviceRegistrationError.keychainLocked,
                             DeviceRegistrationError.backingOff(until: Date()), DeviceRegistrationError.notPermitted]
        for error in held { XCTAssertEqual(plan.record(error, for: "ABC"), .waiting) }
        // Still one failure on record: the wait is the first one, not the fifth.
        clock.now.addTimeInterval(61)
        XCTAssertTrue(plan.mayTry("ABC"))
        plan.record(URLError(.timedOut), for: "ABC")
        clock.now.addTimeInterval(119)
        XCTAssertFalse(plan.mayTry("ABC"), "the second real failure waits 120 s")
        clock.now.addTimeInterval(2)
        XCTAssertTrue(plan.mayTry("ABC"))
    }

    func testAJoinThatGotNoAnswerStaysPendingAndAnyOtherFailureIsAnAnswer() {
        let noAnswer: [Error] = [URLError(.notConnectedToInternet), URLError(.timedOut), APIError.httpStatus(503),
                                 APIError.unreadableAnswer, DeviceRegistrationError.keychainLocked, DeviceRegistrationError.backingOff(until: Date())]
        for error in noAnswer { XCTAssertTrue(TeamJoinPlan.joinGotNoAnswer(error), "\(error)") }
        let answered: [Error] = [APIError.teamNotFound, APIError.rejected(status: 403, reason: "removed"), APIError.rateLimited(retryAfter: nil),
                                 APIError.httpStatus(400), DeviceRegistrationError.notPermitted, DeviceRegistrationError.revoked,
                                 DeviceRegistrationError.unsupported, DeviceRegistrationError.identityChanged]
        for error in answered { XCTAssertFalse(TeamJoinPlan.joinGotNoAnswer(error), "\(error)") }
    }
}
