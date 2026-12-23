//
//  CalibrationWalkView.swift
//  MatchTracker
//

import SwiftUI
import MatchTrackerKit

/// One walk of a trained field's touchline, measured against what the field says it is.
struct CalibrationResult: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    var fieldName: String
    var measuredMeters: Double
    var expectedMeters: Double

    var percentDifference: Double { (measuredMeters - expectedMeters) / expectedMeters * 100 }

    /// A rectangle's perimeter: 2 × (length + width).
    static func expectedPerimeter(of field: FieldModel) -> Double {
        2 * (field.rectangle.lengthMeters + field.rectangle.widthMeters)
    }
}

/// The last ten walks, kept on this watch only. Nothing is uploaded.
enum CalibrationResults {
    private static let key = "calibrationWalkResults"
    static let limit = 10

    static func load() -> [CalibrationResult] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([CalibrationResult].self, from: $0) } ?? []
    }

    static func add(_ result: CalibrationResult) {
        let kept = Array(([result] + load()).prefix(limit))
        UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: key)
    }
}

/// Testers only (Xcode and TestFlight builds). Walk a field you've already trained, and see how far
/// off the watch's GPS distance is from the field's own perimeter.
struct CalibrationWalkView: View {
    @State private var results = CalibrationResults.load()
    private let fields = AppGroupStorage.fieldStore.fields.filter { $0.source == .trained }

    var body: some View {
        List {
            Section {
                if fields.isEmpty {
                    Text("Train a field first, then walk its touchline here.")
                        .font(.footnote)
                }
                ForEach(fields) { field in
                    NavigationLink(field.name) {
                        CalibrationWalk(field: field) { results = CalibrationResults.load() }
                    }
                }
            } header: {
                Text("Pick a field")
            }
            if !results.isEmpty {
                Section {
                    ForEach(results) { result in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.fieldName).font(.headline)
                            Text("\(result.measuredMeters, format: .number.precision(.fractionLength(0))) m of \(result.expectedMeters, format: .number.precision(.fractionLength(0))) m, \(result.percentDifference, format: .number.precision(.fractionLength(1)).sign(strategy: .always()))%")
                                .font(.footnote)
                            Text(result.date, format: .dateTime.month().day().hour().minute())
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Last \(CalibrationResults.limit) walks")
                }
            }
        }
        .navigationTitle("Calibration")
    }
}

private struct CalibrationWalk: View {
    let field: FieldModel
    let onResult: () -> Void
    @Environment(ConnectivityManager.self) private var connectivity
    @Environment(\.dismiss) private var dismiss
    @State private var trainer = FieldTrainer()
    @State private var result: CalibrationResult?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                switch trainer.state {
                case .idle:
                    Text("Start at a corner of \(field.name) and walk the touchline all the way round.")
                    Button {
                        WatchHaptics.click()
                        trainer.start()
                    } label: {
                        Label("Start Walking", systemImage: "figure.walk").font(.headline)
                    }
                    .buttonStyle(WatchTileButtonStyle(tint: WatchTheme.turf, minHeight: 64, prominent: true))
                case .walking:
                    Text("\(trainer.distanceWalked, format: .number.precision(.fractionLength(0))) m")
                        .font(.kit(.title2))
                        .monospacedDigit()
                    if trainer.gpsWeak {
                        Label("GPS is weak. Slow down.", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(WatchTheme.sprint)
                    }
                    Button {
                        WatchHaptics.stop()
                        trainer.finish()
                    } label: {
                        Text("Stop").font(.headline)
                    }
                    .buttonStyle(WatchTileButtonStyle(tint: WatchTheme.sprint, minHeight: 52))
                case .finished:
                    if let result {
                        Text("\(result.measuredMeters, format: .number.precision(.fractionLength(0))) m walked")
                            .font(.kit(.title3))
                        Text("The field says \(result.expectedMeters, format: .number.precision(.fractionLength(0))) m")
                            .font(.footnote)
                        Text("\(result.percentDifference, format: .number.precision(.fractionLength(1)).sign(strategy: .always()))%")
                            .font(.kit(.title2))
                    }
                }
            }
            .scenePadding(.horizontal)
        }
        .navigationTitle(field.name)
        .onChange(of: trainer.state) { _, state in
            guard state == .finished, result == nil else { return }
            let expected = CalibrationResult.expectedPerimeter(of: field)
            guard expected > 0 else { return }
            let recorded = CalibrationResult(date: Date(), fieldName: field.name,
                                             measuredMeters: trainer.distanceWalked, expectedMeters: expected)
            result = recorded
            CalibrationResults.add(recorded)
            onResult()
        }
        .onChange(of: connectivity.recordingPermission) { _, permission in
            if permission.endsRecording { dismiss() }
        }
        .onDisappear {
            if trainer.state == .walking { trainer.cancel() }
        }
    }
}
