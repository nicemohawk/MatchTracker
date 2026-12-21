//
//  ControlsView.swift
//  MatchTracker
//

import SwiftUI
import WatchKit
import MatchTrackerKit

/// The live session's controls: four tiles that fill the screen, so each can be hit without
/// looking for it.
struct ControlsView: View {
    @Environment(WorkoutManager.self) private var workoutManager
    @State private var confirmingEnd = false
    /// When they left, if they've already gone.
    @State private var leftAt: Date?

    private var isPaused: Bool { workoutManager.sessionState == .paused }

    var body: some View {
        GeometryReader { proxy in
            let tileHeight = (proxy.size.height - 8 - (workoutManager.lowBatteryMode ? 40 : 0)) / 2
            ScrollView {
                if workoutManager.lowBatteryMode { lowBatteryNotice }
                Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        tile(String(localized: "End"), systemImage: "xmark", tint: WatchTheme.loss, height: tileHeight) {
                            logTap("End")
                            WatchHaptics.click()
                            leftAt = workoutManager.leftThePitchAt
                            confirmingEnd = true
                        }
                        tile(isPaused ? String(localized: "Resume") : String(localized: "Pause"), systemImage: isPaused ? "play.fill" : "pause.fill",
                             tint: WatchTheme.sprint, height: tileHeight) {
                            logTap(isPaused ? "Resume" : "Pause")
                            WatchHaptics.notify()
                            if isPaused { workoutManager.resume() } else { workoutManager.pause() }
                        }
                    }
                    GridRow {
                        tile(String(localized: "Lock", comment: "Button that locks the watch screen against taps"), systemImage: "drop.fill", tint: WatchTheme.pace, height: tileHeight) {
                            WatchHaptics.click()
                            WKInterfaceDevice.current().enableWaterLock()
                        }
                        if WatchSettings.refereeMode {
                            tile(String(localized: "Half", comment: "Button that ends the current half of a match; keep it short"), systemImage: "flag.fill", tint: WatchTheme.turf, height: tileHeight) {
                                WatchHaptics.click()
                                workoutManager.log(workoutManager.periodInProgress ? .periodEnd : .periodStart)
                            }
                        } else {
                            subTile(height: tileHeight)
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .scenePadding(.horizontal)
        // An accidental End costs the rest of the match, and End is one sleeve-brush away.
        .confirmationDialog("End this match?", isPresented: $confirmingEnd, titleVisibility: .visible) {
            if let leftAt {
                Button("End at \(leftAt.formatted(date: .omitted, time: .shortened))") { end(at: leftAt) }
            }
            Button(leftAt == nil ? "End Match" : "End Now", role: .destructive) { end(at: nil) }
            Button("Keep Playing", role: .cancel) {}
        } message: {
            if leftAt != nil { Text("You've left the pitch. Ending when you left keeps the way home out of it.") }
        }
    }

    /// One line, and the way back to live streaming.
    private var lowBatteryNotice: some View {
        HStack(spacing: 6) {
            Text("Low battery: not sharing live")
                .font(.caption2)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Button("Turn Off") {
                WatchHaptics.click()
                workoutManager.turnOffLowBatteryMode()
            }
            .font(.caption2.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(WatchTheme.turf)
        }
        .padding(.bottom, 4)
    }

    private func end(at date: Date?) {
        WatchHaptics.stop()
        Task { await workoutManager.endMatch(at: date, hadLeft: date != nil) }
    }

    @ViewBuilder
    private func subTile(height: CGFloat) -> some View {
        let onPitch = workoutManager.onPitch
        let button = tile(onPitch ? String(localized: "Sub Out", comment: "Button: the player leaves the pitch as a substitute") : String(localized: "Back On", comment: "Button: the player returns to the pitch"),
                          systemImage: onPitch ? "figure.walk.departure" : "figure.run",
                          tint: onPitch ? WatchTheme.bench : WatchTheme.turf, height: height) {
            workoutManager.toggleSub()
        }
        if #available(watchOS 11.0, *), WatchSettings.doubleTapAction == .subToggle {
            button.handGestureShortcut(.primaryAction)
        } else {
            button
        }
    }

    private func tile(_ title: String, systemImage: String, tint: Color, height: CGFloat,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.title2.weight(.semibold))
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .buttonStyle(WatchTileButtonStyle(tint: tint, minHeight: height))
    }

    /// Journal the tap before the manager sees it, with the state the button was rendered from.
    private func logTap(_ name: String) {
        MatchLog.info("user: tapped \(name) (phase \(workoutManager.phase), sessionState \(workoutManager.sessionState.rawValue))",
                      category: "ui")
    }
}
