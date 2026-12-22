// DiagnosticsCollector.swift
// MatchTracker
//
// Keeps the crash and hang reports iOS hands the app (MetricKit) on the device, in the app group
// container, so they can be read from a diagnostic export. Nothing here is sent anywhere.

import Foundation
import MetricKit
import MatchTrackerKit

final class DiagnosticsCollector: NSObject, MXMetricManagerSubscriber {
    static let shared = DiagnosticsCollector()

    private static let newestFilesToKeep = 20

    static var folderURL: URL {
        AppGroup.containerURL.appendingPathComponent("diagnostics/metrickit", isDirectory: true)
    }

    private let queue = DispatchQueue(label: "DiagnosticsCollector", qos: .utility)

    /// Call once at launch. Also picks up reports delivered while the app wasn't running.
    func start() {
        MXMetricManager.shared.add(self)
        save(MXMetricManager.shared.pastDiagnosticPayloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        save(payloads)
    }

    private func save(_ payloads: [MXDiagnosticPayload]) {
        let reports = payloads
            .filter { !($0.crashDiagnostics ?? []).isEmpty || !($0.hangDiagnostics ?? []).isEmpty }
            .map { (endDate: $0.timeStampEnd, json: $0.jsonRepresentation()) }
        guard !reports.isEmpty else { return }
        queue.async {
            let folder = Self.folderURL
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let formatter = ISO8601DateFormatter()
            for report in reports {
                // Named by the period it covers, so the same report delivered twice overwrites itself.
                let name = formatter.string(from: report.endDate).replacingOccurrences(of: ":", with: "-")
                try? report.json.write(to: folder.appendingPathComponent("\(name).json"), options: .atomic)
            }
            Self.removeOldFiles(in: folder)
        }
    }

    private static func removeOldFiles(in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        // Names start with an ISO date, so sorting by name sorts by time.
        let oldest = files.sorted { $0.lastPathComponent > $1.lastPathComponent }.dropFirst(newestFilesToKeep)
        for file in oldest { try? FileManager.default.removeItem(at: file) }
    }
}
