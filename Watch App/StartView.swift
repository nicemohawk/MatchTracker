//
//  StartView.swift
//  MatchTracker
//

import SwiftUI
import CoreLocation
import MatchTrackerKit

/// The start screen. One tap starts the match: each format is its own button, the one usually
/// played on this weekday first and largest.
struct StartView: View {
    @Environment(WorkoutManager.self) private var workoutManager
    @Environment(ConnectivityManager.self) private var connectivity
    @State private var fieldDetector = StartFieldDetector()
    /// A format waiting on the answer to the low battery warning.
    @State private var formatAwaitingBatteryAnswer: MatchFormat?

    private var likelyFormat: MatchFormat { WatchSettings.predictedFormat }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 8) {
                    switch connectivity.recordingPermission {
                    case .notAvailable:
                        Text("Match Tracks isn’t available yet. Open it on your iPhone.")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 12)
                    case .needsPhoneSetup:
                        Text("Open Match Tracks on your iPhone to finish setting up.")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 12)
                    case .allowed:
                        if let failure = workoutManager.startFailure {
                            startFailureCard(failure)
                        }
                        startButton(likelyFormat, prominent: true)
                        ForEach(MatchFormat.allCases.filter { $0 != likelyFormat }, id: \.self) { format in
                            startButton(format, prominent: false)
                        }
                        if workoutManager.routeRecorder.signal == .denied, likelyFormat != .indoor {
                            // Only Settings on the phone showed a switch for it.
                            Text("Location is off. To turn it on, open Settings on your iPhone, then Privacy & Security, Location Services, Match Tracks.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                        }
                    }

                    // Training a field walks the touchline with GPS and a workout: only when recording is allowed.
                    if connectivity.recordingPermission == .allowed {
                        NavigationLink {
                            FieldTrainingView()
                        } label: {
                            Label("Train Field", systemImage: "map").font(.headline)
                        }
                        .buttonStyle(WatchTileButtonStyle(tint: WatchTheme.pace, minHeight: 52))
                        .padding(.top, 12)
                    }

                    NavigationLink {
                        WatchSettingsView()
                    } label: {
                        Label("Settings", systemImage: "gearshape").font(.headline)
                    }
                    .buttonStyle(WatchTileButtonStyle(tint: WatchTheme.bench, minHeight: 52))

                    // Build stamp: the one-glance answer to "is the new build actually on the
                    // watch?" — the phone→watch install hop fails silently often enough that
                    // this has to be visible on-device.
                    Text("v\(AppVersion.current)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .scenePadding(.horizontal)
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(WatchSettings.refereeMode ? "Referee mode" : "Match Tracks")
        }
        .onAppear {
            WatchBattery.startMonitoring()
            // Each time the screen comes back; the answer arriving while it is open starts it below.
            if connectivity.recordingPermission == .allowed { workoutManager.routeRecorder.warmUp() }
        }
        .sheet(isPresented: Binding(get: { formatAwaitingBatteryAnswer != nil },
                                    set: { if !$0 { formatAwaitingBatteryAnswer = nil } })) {
            if let format = formatAwaitingBatteryAnswer {
                LowBatteryWarning(percent: WatchBattery.percent ?? 0) {
                    formatAwaitingBatteryAnswer = nil
                    begin(format)
                } onCancel: {
                    formatAwaitingBatteryAnswer = nil
                }
            }
        }
        // Location is touched only once recording is allowed: at once if it already is, otherwise when the phone says so.
        .task(id: StartScreenMoment(isAllowed: connectivity.recordingPermission == .allowed, fieldsRevision: connectivity.fieldsRevision)) {
            guard connectivity.recordingPermission == .allowed else { return }
            workoutManager.routeRecorder.warmUp()
            fieldDetector.detect()
        }
    }

    private func startButton(_ format: MatchFormat, prominent: Bool) -> some View {
        Button {
            WatchHaptics.click()
            if let level = WatchBattery.level, level < WatchBattery.warningLevel {
                formatAwaitingBatteryAnswer = format
            } else {
                begin(format)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: format.symbolName)
                    .font(.title3)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(format.startTitle)
                        .font(prominent ? .title3.weight(.bold) : .headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if prominent {
                        ForEach(readiness(for: format), id: \.self) { detail in
                            Text(detail)
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
        }
        .buttonStyle(WatchTileButtonStyle(tint: prominent ? WatchTheme.turf : WatchTheme.bench,
                                          minHeight: prominent ? 88 : 52, prominent: prominent))
        .accessibilityLabel("Start \(format.startTitle)")
        .accessibilityValue(prominent ? readiness(for: format).joined(separator: ", ") : "")
    }

    private func begin(_ format: MatchFormat) {
        workoutManager.beginCountdown(field: fieldDetector.matchedField, format: format)
    }

    /// Where, and whether GPS is ready — what's worth knowing before tapping.
    private func readiness(for format: MatchFormat) -> [String] {
        guard format != .indoor else { return [] }
        let gps: String?
        switch workoutManager.routeRecorder.signal {
        case .good: gps = String(localized: "GPS ready")
        case .acquiring, .lost: gps = String(localized: "Finding GPS…")
        case .denied: gps = String(localized: "Location is off")
        case .imprecise: gps = String(localized: "Precise Location is off")
        case .off: gps = nil
        }
        return [fieldDetector.matchedField?.name, gps].compactMap { $0 }
    }

    /// A failed start bounces back here — without a reason it reads as "the countdown just never
    /// switched". A card, not a wall of red text shoving the Start button off screen: what went
    /// wrong in the player's terms, HealthKit's own wording kept underneath for the log, and a
    /// dismiss so the screen returns to normal.
    private func startFailureCard(_ failure: WorkoutManager.StartFailure) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text("Couldn't start")
                    .font(.footnote.weight(.semibold))
                Spacer(minLength: 0)
                Button {
                    WatchHaptics.click()
                    workoutManager.startFailure = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(WatchTheme.cardYellow)

            Text(failure.message)
                .font(.caption2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if let detail = failure.detail {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(3)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(WatchTheme.chipFill(WatchTheme.cardYellow))
        }
        .transition(.scale(scale: 0.95).combined(with: .opacity))
    }
}

/// Said before a match starts on a battery that may not last it. Never blocks: Start Anyway is the big one.
private struct LowBatteryWarning: View {
    let percent: Int
    let onStart: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Label("\(percent)% battery", systemImage: "battery.25percent")
                .font(.headline)
                .foregroundStyle(WatchTheme.sprint)
            Text("This may not last a whole match.")
                .font(.footnote)
                .multilineTextAlignment(.center)
            Button {
                WatchHaptics.click()
                onStart()
            } label: {
                Text("Start Anyway").font(.headline)
            }
            .buttonStyle(WatchTileButtonStyle(tint: WatchTheme.turf, minHeight: 52, prominent: true))
            Button {
                onCancel()
            } label: {
                Text("Cancel").font(.headline)
            }
            .buttonStyle(WatchTileButtonStyle(tint: WatchTheme.bench, minHeight: 52))
        }
        .scenePadding(.horizontal)
    }
}

/// One-shot location lookup that names the best-matching known field for the start screen.
@Observable
final class StartFieldDetector: NSObject, CLLocationManagerDelegate {
    var matchedField: FieldModel?

    private let locationManager = CLLocationManager()

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .fitness
    }

    func detect() {
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            break
        default:
            locationManager.requestLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let samples = [Coordinate2D(latitude: location.coordinate.latitude,
                                    longitude: location.coordinate.longitude)]
        matchedField = AppGroupStorage.fieldStore.bestMatch(for: samples)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            manager.requestLocation()
        }
    }
}

/// Presentation for the match-format quick pick.
extension MatchFormat {
    var startTitle: String {
        switch self {
        case .match: return String(localized: "Match")
        case .smallSided: return String(localized: "Pickup", comment: "A casual match without formal sides, like a pickup game")
        case .indoor: return String(localized: "Indoor", comment: "A match played on an indoor court or dome")
        }
    }

    var symbolName: String {
        switch self {
        case .match: return "sportscourt"
        case .smallSided: return "figure.soccer"
        case .indoor: return "house"
        }
    }
}

/// What the start screen's location work depends on.
private struct StartScreenMoment: Equatable {
    let isAllowed: Bool
    let fieldsRevision: Int
}
