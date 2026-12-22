//
//  WatchDeviceHealth.swift
//  MatchTracker
//

import Foundation
import WatchKit

/// The battery, as far as a match cares about it.
enum WatchBattery {
    /// Below this, a match is warned about before it starts.
    static let warningLevel = 0.5
    /// At or below this, a match in progress saves power by no longer streaming live to the phone.
    static let lowLevel = 0.2

    static func startMonitoring() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
    }

    /// 0...1, or nil when the watch can't say.
    static var level: Double? {
        startMonitoring()
        let level = WKInterfaceDevice.current().batteryLevel
        return level >= 0 ? Double(level) : nil
    }

    static var percent: Int? { level.map { Int(($0 * 100).rounded()) } }
}

/// What the watch is, for the reliability report: never a name or an identifier.
enum WatchDeviceInfo {
    /// Such as "Watch6,1".
    static var model: String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var machine = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        return String(cString: machine)
    }

    static var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)"
    }
}

/// The calibration walk is for testers: builds from Xcode and TestFlight, never the App Store.
enum WatchTesterBuild {
    static var isEnabled: Bool {
        #if DEBUG
        return true
        #else
        // TestFlight builds carry a sandbox receipt; App Store builds carry a real one.
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #endif
    }
}
