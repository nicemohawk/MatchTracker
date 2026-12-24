//
//  LiveStreamer.swift
//  MatchTracker
//

import Foundation
import WatchConnectivity
import MatchTrackerKit

/// Streams `LiveMatchUpdate` deltas to the phone (~5 s cadence) during an active session so the
/// sideline can watch live. Uses `sendMessage` when the phone is reachable; falls back to a
/// sparse (~30 s) `transferUserInfo` so updates still arrive after a reconnect.
final class LiveStreamer {
    static let messageKey = "liveUpdate"

    private var streamTask: Task<Void, Never>?
    private let sequence = LiveSequence(defaults: AppGroupStorage.defaults)
    private var sentTrackCount = 0
    /// Kind last streamed for each event: an event can be changed or undone after it was sent.
    private var sentEventKinds: [UUID: MatchEventKind] = [:]
    private var lastUserInfoSend = Date.distantPast
    private var reportedSendFailure = false

    private let sendInterval: TimeInterval = 5
    private let userInfoInterval: TimeInterval = 30

    /// Starts the send loop. The closure snapshots current match state on the main actor.
    func start(snapshot: @escaping @MainActor @Sendable () -> LiveMatchUpdate?) {
        stop()
        sequence.skipAhead()
        sentTrackCount = 0
        sentEventKinds = [:]
        reportedSendFailure = false
        streamTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sendOnce(snapshot: snapshot)
                try? await Task.sleep(for: .seconds(self?.sendInterval ?? 5))
            }
        }
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
    }

    /// Builds the delta ranges for the caller: points/events not yet streamed.
    @MainActor
    func deltas(track: [TrackPoint], events: [MatchEvent]) -> (points: [TrackPoint], events: [MatchEvent], removed: [UUID]) {
        let newPoints = Array(track.suffix(from: min(sentTrackCount, track.count)).suffix(10))
        let newEvents = events.filter { sentEventKinds[$0.id] != $0.kind }
        sentTrackCount = track.count
        for event in newEvents { sentEventKinds[event.id] = event.kind }
        let removed = Set(sentEventKinds.keys).subtracting(events.map(\.id))
        for id in removed { sentEventKinds[id] = nil }
        return (newPoints, newEvents, Array(removed))
    }

    @MainActor
    var nextSequence: Int { sequence.next() }

    /// One guaranteed final update (e.g. carrying matchEnd) before the streamer stops; skips the
    /// cadence gate so it survives an unreachable phone. Takes an already-built update rather than
    /// a snapshot closure: by the time the match ends the caller has left the live phase, and it
    /// is synchronous so ending a match never waits on WatchConnectivity.
    func sendFinalUpdate(_ update: LiveMatchUpdate?) {
        guard let update else { return }
        // Off the caller's thread: this is called while ending a match, from the main actor, and
        // WatchConnectivity is a daemon round-trip that has no business on the main thread.
        Task.detached(priority: .utility) { [self] in transmit(update) }
    }

    private func sendOnce(snapshot: @escaping @MainActor @Sendable () -> LiveMatchUpdate?) async {
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        // Decide whether this tick can transmit at all BEFORE snapshotting: building the update
        // consumes track/event deltas, and a consumed-but-dropped delta never reaches the phone.
        let userInfoDue = Date().timeIntervalSince(lastUserInfoSend) >= userInfoInterval
        guard session.isReachable || userInfoDue else { return }

        guard let update = await MainActor.run(body: snapshot) else { return }
        transmit(update)
    }

    /// Send one update by whichever channel is available: `sendMessage` while the phone is
    /// reachable, the queued `transferUserInfo` fallback otherwise. Neither call blocks.
    private func transmit(_ update: LiveMatchUpdate) {
        let session = WCSession.default
        guard session.activationState == .activated,
              let data = try? MatchTrackerJSON.encoder().encode(update) else { return }
        if session.isReachable {
            session.sendMessage([Self.messageKey: data], replyHandler: nil) { [weak self] error in
                // Once per match: an out-of-range phone fails every send, and hundreds of these were
                // crowding everything else out of the journal.
                guard let self, !self.reportedSendFailure else { return }
                self.reportedSendFailure = true
                MatchLog.error("Live update send failed: \(error.localizedDescription)", category: "live")
            }
        } else {
            lastUserInfoSend = Date()
            session.transferUserInfo([Self.messageKey: data])
        }
    }
}
