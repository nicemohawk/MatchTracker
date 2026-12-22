// PayerWarningText.swift
// MatchTracker

import Foundation
import MatchTrackerKit

extension PayerWarning {
    /// For someone whose own subscription covers a team: deleting ends that team's plan access. Nil for everyone else.
    static func message(for teams: [PaidTeam]) -> String? {
        guard !teams.isEmpty else { return nil }
        let names = subjects(of: teams).map { subject -> String in
            switch subject {
            case .named(let name): name
            case .yourTeam: String(localized: "your team")
            case .yourTeams: String(localized: "your teams")
            }
        }
        if teams.count == 1 {
            return String(localized: "You pay for \(names.formatted())'s plan. Deleting your data ends the team's plan access. Move the subscription first: contact us.")
        }
        return String(localized: "You pay for the plans of \(names.formatted()). Deleting your data ends those teams' plan access. Move the subscriptions first: contact us.")
    }

    /// Everything deleting server data unlinks for a payer, one line each. Empty for someone who pays for nothing.
    static func lines(for holdings: PayerHoldings) -> [String] {
        var lines = [message(for: holdings.teams)].compactMap { $0 }
        if holdings.unattachedTeamPlans > 0 {
            lines.append(String(localized: "You pay for a Team plan that isn't on a team yet. Deleting your data unlinks it. The subscription itself isn't cancelled."))
        }
        if holdings.hasPlus {
            lines.append(String(localized: "Deleting your data unlinks your Plus subscription from our server. The subscription itself isn't cancelled."))
        }
        return lines
    }
}
