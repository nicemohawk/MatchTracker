// TeamStub.swift
// MatchTracker

#if DEBUG
import Foundation
import MatchTrackerKit

/// Made-up team data for screenshots and UI tests: `-TeamStub full|new|quiet|error|live`,
/// `solo` (only you have played), `pair` (you and one teammate), `offline` (no signal, but something
/// saved from before) or `removed` (the team has turned you away). `-Captain "Sam Rivera"` (you) or a teammate's name
/// also gives the team a roster with member ids, so Make Someone Else Captain can be tried: it moves the captaincy in the stub.
/// With `-Captain`, `-CaptainRecovery open|objected` shows the captain a new phone asking to take over. `-ConfirmCaptain
/// ask|notamember|captain|objected` (with `-TeamScreen`) opens a teammate's link: `captain` makes you the captain, `objected` has the captain object.
@MainActor
final class TeamStub {
    static let current: TeamStub? = UserDefaults.standard.string(forKey: "TeamStub").flatMap { TeamStub(rawValue: $0) }

    private enum Scenario: String { case full, new, quiet, error, live, solo, pair, offline, removed }
    private let scenario: Scenario
    /// `-LiveEndsAfter 20`: with `live`, everybody's match ends that many seconds after the start.
    private let liveEnds = (UserDefaults.standard.object(forKey: "LiveEndsAfter") as? String).flatMap(Double.init).map { Date().addingTimeInterval($0) } ?? .distantFuture
    /// Who captains the stub's roster: named by `-Captain`, until somebody is made captain. Nil: the stub has no roster, as before.
    private let captainName = UserDefaults.standard.string(forKey: "Captain") ?? (TeamStub.confirmMode == "captain" ? "Sam Rivera" : nil)
    private var captainID: String?
    private static let confirmMode = UserDefaults.standard.string(forKey: "ConfirmCaptain")
    /// `open` or `objected`: a new phone is asking to take over, and has been objected to or not.
    private var recoveryMode = UserDefaults.standard.string(forKey: "CaptainRecovery")

    private init?(rawValue: String) {
        guard let scenario = Scenario(rawValue: rawValue) else { return nil }
        self.scenario = scenario
    }

    private var names: [String] {
        switch scenario {
        case .solo: return ["Sam Rivera"]
        case .pair: return ["Maya Ortiz", "Sam Rivera"]
        default: return Self.squad
        }
    }

    private static let squad = ["Maya Ortiz", "Sam Rivera", "Sam Whitfield", "Ana Kowalczyk", "Jordan Okafor", "Priya Raman", "Lou Bergström",
                         "Theo Nakamura", "Chris Adeyemi", "Dana Fitzgerald-Moore", "Eli Sandoval", "Noor Haddad", "Gus Pereira"]

    /// The roster, when `-Captain` asks for one: the squad, and one more entry with your name that joined today and has no matches,
    /// as a new phone does.
    func teamInfo() -> TeamInfo? {
        guard let captainName else { return nil }
        let you = SettingsStore.shared.playerName
        var members = names.enumerated().map { index, name in
            TeamInfo.Member(memberID: "member-\(index)", role: captainID == nil && name == captainName ? "captain" : "player",
                            playerName: name, joinedAt: Date().addingTimeInterval(Double(index - 20) * 86_400 * 9), matchesShared: 9 - index % 5)
        }
        members.append(TeamInfo.Member(memberID: "member-new", role: "player", playerName: you, joinedAt: Date(), matchesShared: 0))
        if let captainID, let index = members.firstIndex(where: { $0.memberID == captainID }) { members[index].role = "captain" }
        let recovery = captainID == nil && recoveryMode != nil
            ? CaptainRecovery(memberID: "member-new", playerName: you, earliestActionAt: Date().addingTimeInterval(3 * 86_400),
                              objectedAt: recoveryMode == "objected" ? Date() : nil) : nil
        return TeamInfo(name: "Red Dragons", joinPolicy: .approval, myMemberID: members.first { $0.playerName == you }?.memberID,
                        members: members, teamFeatures: true, captainRecovery: recovery)
    }

    func confirmCaptain() async throws -> CaptainConfirmationReceipt? {
        try await respond()
        if Self.confirmMode == "objected" { throw APIError.rejected(status: 409, reason: "captain_objected") }
        return CaptainConfirmationReceipt(earliestActionAt: Date().addingTimeInterval(3 * 86_400))
    }

    func objectToCaptainRecovery() async throws {
        try await respond()
        recoveryMode = "objected"
    }

    func makeCaptain(memberID: String) async throws {
        try await respond()
        guard teamInfo()?.members.contains(where: { $0.memberID == memberID }) == true else {
            throw APIError.rejected(status: 404, reason: "unknown_member")
        }
        captainID = memberID
    }

    private func respond() async throws {
        try? await Task.sleep(for: .milliseconds(150))
        if scenario == .error || scenario == .offline { throw URLError(.notConnectedToInternet) }
        if scenario == .removed { throw APIError.httpStatus(403) }
    }

    /// Puts something from before on this device for `offline`, and nothing for the rest.
    func prepareCache(code: String) {
        TeamCache.remove(code)
        guard scenario == .offline else { return }
        TeamCache(season: makeStats(code: code, isWeek: false), lastMatch: TeamMinutes.matches(from: makeEvents()).first).save(code)
    }

    func stats(code: String, since: Date?) async throws -> TeamStats {
        try await respond()
        guard scenario != .new else { return TeamStats(teamCode: code, players: []) }
        let isWeek = since.map { $0 > Date().addingTimeInterval(-8 * 86_400) } ?? false
        if isWeek && scenario == .quiet { return TeamStats(teamCode: code, players: []) }
        return makeStats(code: code, isWeek: isWeek)
    }

    private func makeStats(code: String, isWeek: Bool) -> TeamStats {
        let matches = isWeek ? 2.0 : 9.0
        let players = names.enumerated().compactMap { index, name -> TeamStats.Player? in
            if isWeek && index > 8 { return nil }
            let share = 1 - Double(index) * 0.06
            return TeamStats.Player(
                name: name, matchesPlayed: max(1, Int(matches * share)),
                totalDistanceMeters: matches * 8_900 * share + Double(index * 137 % 400),
                goals: [3, 1, 2, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0][index] * (isWeek ? 1 : 3),
                assists: [0, 2, 1, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0][index], minutesPlayed: matches * 88 * share,
                sprints: index == 7 ? nil : Int(matches * 19 * share))
        }
        return TeamStats(teamCode: code, teamName: "Red Dragons", players: players)
    }

    func formation() async throws -> TeamFormation? {
        try await respond()
        guard scenario == .full || scenario == .live else { return nil }
        return TeamFormation(name: "4-3-3", confidence: 0.72, slots: zip(names, FormationShape.startingPoints).map { name, point in
            TeamFormation.Slot(playerName: name, x: point.x + 0.02, y: point.y, role: FormationShape.role(x: point.x, y: point.y))
        })
    }

    func benchmark(cohort: BenchmarkCohort) async throws -> CohortBenchmark? {
        try await respond()
        guard scenario == .full, cohort != .position else { return nil }
        return CohortBenchmark(cohort: cohort == .everyone ? "Everyone" : "30–39", sampleSize: 1240, percentiles: .init(
            workrate: 78, distancePerMatchMeters: 64, sprintDistanceMeters: 52, highSpeedRunningMeters: 71, topSpeedMetersPerSecond: 45))
    }

    func livePlayers() async throws -> [LivePlayerStatus] {
        try await respond()
        guard scenario == .live, Date() < liveEnds else { return [] }
        return names.enumerated().map { index, name in
            LivePlayerStatus(playerName: name, updatedAt: Date().addingTimeInterval(index == 9 ? -140 : -3),
                             distanceMeters: 3_100 + Double(index * 260), onPitch: index < 10, stale: index == 9)
        }
    }

    func events() async throws -> [TeamEvent] {
        try await respond()
        return scenario == .new ? [] : makeEvents()
    }

    private func makeEvents() -> [TeamEvent] {
        var events: [TeamEvent] = []
        for match in 0..<6 {
            let kickoff = Date().addingTimeInterval(Double(match) * -7 * 86_400 - (scenario == .live ? 1.2 : 26) * 3600)
            for (index, name) in names.enumerated() where (index + match) % 6 != 5 && index != 12 {
                let recording = Self.id(1000 + match * 100 + index)
                func add(_ kind: MatchEventKind, _ minute: Double, note: String? = nil) {
                    events.append(TeamEvent(id: Self.id(100_000 + match * 1000 + index * 30 + events.count), playerName: name, matchUUID: recording,
                                            kindRawValue: kind.rawValue, date: kickoff.addingTimeInterval(minute * 60), note: note,
                                            coachLabel: kind == .flag && index == 3 ? "Good line" : nil))
                }
                add(.matchStart, 0)
                if index > 8 { add(.subIn, 60 + Double(index)) }
                if index == 0 { add(.goalMine, 11); add(.goalMine, 84, note: "Top corner") }
                if index == 1 { add(.assist, 84) }
                if index == 3 { add(.flag, 38) }
                if index == 4 { add(.yellowCard, 71) }
                if index > 5 && index <= 8 { add(.subOut, 55 + Double(index)) }
                add(.matchEnd, 92)
            }
        }
        return events
    }

    private static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
    }
}
#endif
