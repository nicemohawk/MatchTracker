// DiagnosticsCollector.swift
// MatchTracker
//
// Keeps the crash and hang reports iOS hands the app (MetricKit) on the device, in the app group
// container, so they can be read from a diagnostic export. Each new crash or hang also goes out as a
// coarse anonymous signal through the analytics seam (kind, versions, exception type, hang length
// bucket). Call stacks and everything else in the report stay on the device.

import Foundation
import MetricKit
import MatchTrackerKit

final class DiagnosticsCollector: NSObject, MXMetricManagerSubscriber {
    static let shared = DiagnosticsCollector()

    private static let newestFilesToKeep = 20
    private static let unsentKey = "diagnosticReportsWithUnsentSignals"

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
            .map { (endDate: $0.timeStampEnd, json: $0.jsonRepresentation(), signals: Self.signals(in: $0)) }
        guard !reports.isEmpty else { return }
        queue.async {
            let folder = Self.folderURL
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let formatter = ISO8601DateFormatter()
            // Reports whose signals haven't gone out: new ones, held while nothing was listening.
            var unsent = Set(UserDefaults.standard.stringArray(forKey: Self.unsentKey) ?? [])
            for report in reports {
                // Named by the period it covers, so the same report delivered twice overwrites itself.
                let name = formatter.string(from: report.endDate).replacingOccurrences(of: ":", with: "-")
                let file = folder.appendingPathComponent("\(name).json")
                // Past reports are handed over again at every launch; only a new one is sent on.
                let isNew = !FileManager.default.fileExists(atPath: file.path)
                try? report.json.write(to: file, options: .atomic)
                if isNew { unsent.insert(name) }
                if AnalyticsCenter.isActive, unsent.remove(name) != nil { report.signals.forEach(AnalyticsCenter.shared.record) }
            }
            Self.removeOldFiles(in: folder)
            UserDefaults.standard.set(Array(unsent.sorted(by: >).prefix(Self.newestFilesToKeep)), forKey: Self.unsentKey)
        }
    }

    /// One coarse signal per crash or hang in the payload.
    private static func signals(in payload: MXDiagnosticPayload) -> [AnalyticsEvent] {
        let crashes = (payload.crashDiagnostics ?? []).map {
            AnalyticsEvent.diagnosticReceived(kind: "crash", appVersion: appVersion(of: $0),
                                              osVersion: $0.metaData.osVersion,
                                              exceptionType: exceptionName(type: $0.exceptionType, signal: $0.signal),
                                              hangDurationBucket: "none")
        }
        let hangs = (payload.hangDiagnostics ?? []).map {
            AnalyticsEvent.diagnosticReceived(kind: "hang", appVersion: appVersion(of: $0),
                                              osVersion: $0.metaData.osVersion, exceptionType: "none",
                                              hangDurationBucket: AnalyticsEvent.hangDurationBucket(
                                                seconds: $0.hangDuration.converted(to: .seconds).value))
        }
        return crashes + hangs
    }

    private static func appVersion(of diagnostic: MXDiagnostic) -> String {
        "\(diagnostic.applicationVersion) (\(diagnostic.metaData.applicationBuildVersion))"
    }

    private static func exceptionName(type: NSNumber?, signal: NSNumber?) -> String {
        let types = [1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 5: "EXC_SOFTWARE",
                     6: "EXC_BREAKPOINT", 10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD"]
        let signals = [4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV"]
        let parts = [type.flatMap { types[$0.intValue] }, signal.flatMap { signals[$0.intValue] }].compactMap { $0 }
        return parts.isEmpty ? "unknown" : parts.joined(separator: "/")
    }

    private static func removeOldFiles(in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        // Names start with an ISO date, so sorting by name sorts by time.
        let oldest = files.sorted { $0.lastPathComponent > $1.lastPathComponent }.dropFirst(newestFilesToKeep)
        for file in oldest { try? FileManager.default.removeItem(at: file) }
    }
}
