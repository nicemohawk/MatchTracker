// Components.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

extension MatchEventKind {
    var systemImage: String {
        switch self {
        case .matchStart, .periodStart: return "play.circle"
        case .matchEnd, .periodEnd: return "stop.circle"
        case .subIn: return "arrow.down.circle"
        case .subOut: return "arrow.up.circle"
        case .goalForUs: return "soccerball"
        case .goalAgainstUs: return "soccerball.inverse"
        case .goalMine: return "star.circle.fill"
        case .assist: return "hands.and.sparkles"
        case .flag: return "flag.fill"
        case .yellowCard, .redCard: return "rectangle.portrait.fill"
        case .foul: return "exclamationmark.triangle"
        case .turnover: return "arrow.triangle.2.circlepath"
        case .timeout: return "pause.circle"
        }
    }

    var title: String {
        switch self {
        case .matchStart: return String(localized: "Match Start")
        case .matchEnd: return String(localized: "Match End")
        case .periodStart: return String(localized: "Period Start")
        case .periodEnd: return String(localized: "Period End")
        case .subIn: return String(localized: "Sub In")
        case .subOut: return String(localized: "Sub Out", comment: "Button: the player leaves the pitch as a substitute")
        case .goalForUs: return String(localized: "Goal For Us")
        case .goalAgainstUs: return String(localized: "Goal Against")
        case .goalMine: return String(localized: "My Goal")
        case .assist: return String(localized: "Assist")
        case .flag: return String(localized: "Flag")
        case .yellowCard: return String(localized: "Yellow Card")
        case .redCard: return String(localized: "Red Card")
        case .foul: return String(localized: "Foul")
        case .turnover: return String(localized: "Turnover")
        case .timeout: return String(localized: "Timeout")
        }
    }

    var tint: Color {
        switch self {
        case .goalForUs, .goalMine: return Theme.goal
        case .goalAgainstUs, .redCard: return Theme.loss
        case .assist: return Theme.goal
        case .yellowCard: return Theme.cardYellow
        default: return .secondary
        }
    }
}
