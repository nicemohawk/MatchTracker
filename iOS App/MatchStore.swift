// MatchStore.swift
// MatchTracker

import UIKit
import HealthKit
import MatchTrackerKit
#if canImport(os)
import os
#endif

/// The minimum a Matches-list row needs to render its top-line numbers (date, duration, distance)
/// with NO HealthKit round-trip. Persisted once per refresh so a cold launch paints the last-known
/// list synchronously from disk, before the anchored HK workout query has returned. Everything else
/// a row shows — field name, heat, position — comes from the digests; score / format /
/// reported positions come from the on-disk `MatchRecord`s. Both of those decode asynchronously
/// off the pre-paint path and attach moments later. So this snapshot only needs to carry the
/// workout-derived values HK is the sole source of.
struct PersistedMatchSummary: Codable, Equatable {
    let id: UUID
    let startDate: Date
    let duration: TimeInterval
    let distanceMeters: Double
    /// Whether a real HKWorkout backed this row when persisted (vs a record-only orphan) — lets the
    /// cold list distinguish "route still syncing" rows from genuinely record-only ones.
    let hasWorkout: Bool
    /// Recorded with Match Tracks. Nil in a list saved before this was kept.
    let isOurs: Bool?
}

/// One row in the Matches list: an HK soccer workout joined with its received `MatchRecord`.
/// `workout` is nil for "orphan" record-only matches whose HKWorkout couldn't be fetched
/// (e.g. the route/workout never synced from the watch) — those still appear from the record.
/// It is also nil for a *cold-cache* row rebuilt from `PersistedMatchSummary` before the HK query
/// reconciles; such a row carries `cached` so its numbers render from disk until the workout arrives.
struct MatchSummary: Identifiable {
    let id: UUID
    let workout: HKWorkout?
    let record: MatchRecord?
    /// Persisted display values used to render this row on cold launch, before its HKWorkout has
    /// reconciled from HealthKit. Nil once a real `workout` (or a live refresh) backs the row.
    var cached: PersistedMatchSummary?

    var startDate: Date { workout?.startDate ?? record?.startDate ?? cached?.startDate ?? .distantPast }

    var duration: TimeInterval {
        if let record, record.trimmedStart != nil || record.trimmedEnd != nil {
            return record.played(within: recordedInterval).duration
        }
        if let workout { return workout.duration }
        if let record, let end = record.endDate { return end.timeIntervalSince(record.startDate) }
        return cached?.duration ?? 0
    }

    var distanceMeters: Double {
        if let meters = workout?.statistics(for: HKQuantityType(.distanceWalkingRunning))?
            .sumQuantity()?.doubleValue(for: .meter()) { return meters }
        return cached?.distanceMeters ?? 0
    }

    /// Whether there is anything to read the match from. Not yet for a cold-cache row still waiting
    /// for the workout it is known to have.
    var hasSource: Bool { workout != nil || (record != nil && cached?.hasWorkout != true) }

    /// Recorded with Match Tracks, not by another app.
    var isOurs: Bool {
        WorkoutSpan.isOurs(source: workout?.sourceIdentifier, remembered: cached?.isOurs, record: record)
    }

    var format: MatchTrackerKit.MatchFormat { Self.format(workout: workout, record: record) }

    /// The whole recording, before any trim.
    var recordedInterval: DateInterval { Self.recordedInterval(workout: workout, record: record) }

    static func format(workout: HKWorkout?, record: MatchRecord?) -> MatchTrackerKit.MatchFormat {
        if let format = record?.format { return format }
        return workout?.metadata?[HKMetadataKeyIndoorWorkout] as? Bool == true ? .indoor : .match
    }

    static func recordedInterval(workout: HKWorkout?, record: MatchRecord?) -> DateInterval {
        let start = record?.startDate ?? workout?.startDate ?? .distantPast
        let end = record?.endDate ?? workout?.endDate ?? start
        return DateInterval(start: start, end: max(start, end))
    }

    /// A `PersistedMatchSummary` snapshot of this row's top-line numbers, for the cold-launch cache.
    var persistable: PersistedMatchSummary {
        PersistedMatchSummary(id: id, startDate: startDate, duration: duration,
                              distanceMeters: distanceMeters, hasWorkout: workout != nil, isOurs: isOurs)
    }

    /// What Export My Data takes from the workout, or the cached row while it hasn't arrived. The
    /// saved record is read from disk when the export is built, not taken from here.
    /// - Parameter distanceMeters: the match's one distance, nil when nothing measured it.
    func exportSource(distanceMeters: Double?) -> MatchExport.Source {
        MatchExport.Source(
            id: id, workoutStart: workout?.startDate ?? cached?.startDate, workoutEnd: workout?.endDate,
            workoutDuration: workout?.duration ?? cached?.duration, distanceMeters: distanceMeters,
            workoutFormat: Self.format(workout: workout, record: nil),
            isOurs: isOurs,
            // The watch may have saved the record under the id it gave at kickoff, not this workout's.
            externalID: (workout?.metadata?[HKMetadataKeyExternalUUID] as? String).flatMap(UUID.init(uuidString:)),
            record: record)
    }
}

/// Loads soccer workouts from HealthKit, joins them with received match records, and vends
/// cached `MatchDetailModel`s carrying lazily computed analytics.
@MainActor
final class MatchStore: ObservableObject {
    @Published private(set) var matches: [MatchSummary] = []
    /// Whether the player has recorded a match with Match Tracks. Matches from other apps don't count.
    var hasRecordedMatch: Bool { matches.contains(where: \.isOurs) }

    /// Whether the player deleted this match, under the id it has now or the one the watch sent it with.
    func isDeleted(_ summary: MatchSummary) -> Bool {
        deletedMatches.containsMatch(summary.id, firstID: summary.record?.originalID)
    }

    func isDeleted(id: UUID) -> Bool {
        deletedMatches.contains(id)
    }
    /// What the list and everything made from it leaves out.
    var deletedMatches: DeletedMatches { DeletedMatches(writtenDown: writtenDownAsDeleted, hidden: hiddenMatchIDs) }
    /// `AppGroup.deletedMatchRecords`, read at launch and at each refresh.
    private var writtenDownAsDeleted: Set<UUID>
    private var deletionCleanup = DeletionCleanup(
        isOn: DeletionCleanup.isOn(launchArguments: ProcessInfo.processInfo.arguments))
    @Published private(set) var isLoading = false
    @Published var loadError: String?
    /// True once a full HealthKit refresh has completed at least once this launch. The Matches list
    /// keys its empty state on this: an empty `matches` is only "no matches" AFTER a refresh finished
    /// returning zero — before that (first-ever launch, still loading) it renders skeleton rows.
    @Published private(set) var didCompleteInitialLoad = false
    /// Set when the player shares only recent Health data: matches older than this may be missing.
    @Published private(set) var matchesReadableFrom: Date?
    /// Until Health has said whether there is such a date, no match counts as fully read.
    private var knowsReadableFrom = false
    /// Monotonic version of the list's inputs: bumped on any `matches` mutation. The
    /// Matches list keys its precompute rebuild on this instead of
    /// hashing every match id per body evaluation.
    @Published private(set) var contentVersion = 0

    let healthKit: HealthKitService
    let fields: FieldsModel

    private var detailCache: [UUID: MatchDetailModel] = [:]

    /// Every match's digest, for lists, seasons and comparisons: nothing that reads these has to
    /// open a route. Loaded from disk at launch, filled and refreshed in the background.
    @Published private(set) var digests: [UUID: MatchDigest] = [:] {
        didSet {
            digestRevision &+= 1
            publishSurfaces()
        }
    }
    /// Changes whenever any digest does, for lists that rebuild only then.
    private(set) var digestRevision = 0
    private var publishTask: Task<Void, Never>?
    /// Saved (or, as nil, deleted) while a refresh was reading the disk, which it must not undo.
    private var changedDuringRefresh: [UUID: MatchRecord?]?
    private var needsAnotherRefresh = false
    /// Matches whose record has been seen before, so each is announced once, whenever it arrives.
    private var knownRecordIDs = (AppGroup.defaults.stringArray(forKey: "knownRecordIDs") ?? []).compactMap(UUID.init(uuidString:))
        .reduce(into: Set<UUID>()) { $0.insert($1) }
    private var digestCache = DigestCache()
    private nonisolated static let digestCacheFileName = "matchDigests.json"
    private var digestLoadTask: Task<Void, Never>?
    private var digestFillTask: Task<Void, Never>?
    private var needsAnotherDigestFill = false
    /// Matches not worth reading again this launch: they failed, or still have no route.
    private var digestsTriedThisLaunch: Set<UUID> = []
    private var protectedDataObserver: NSObjectProtocol?

    /// Persisted lightweight row snapshots (see `PersistedMatchSummary`) so the list paints the
    /// last-known rows synchronously on cold launch, before the HK workout query returns.
    private nonisolated static let summaryCacheFileName = "matchSummaries.json"

    /// Ids of deleted matches whose HKWorkout couldn't be deleted (HealthKit only lets an app
    /// delete objects it saved itself), persisted so those workouts never resurface on refresh.
    /// Tiny — loaded synchronously at init.
    private var hiddenMatchIDs: Set<UUID>
    private nonisolated static let hiddenMatchesFileName = "hiddenMatches.json"

    /// Invoked with newly seen workout UUIDs so the app can auto-upload them.
    var onNewMatches: (([MatchSummary]) -> Void)?
    /// Called with the matches about to be announced as new, before the announcement is recorded, so they are not
    /// forgotten if nothing comes of it.
    var willAnnounceNewMatches: (([MatchSummary]) -> Void)?
    /// Called when a record moved to its workout's id, with the old id and the new one.
    var onMatchMoved: ((UUID, UUID) -> Void)?
    /// Called once a match is deleted, with the ids it was written down under.
    var onMatchDeleted: ((Set<UUID>) -> Void)?
    /// Invoked whenever the list has been read again.
    var onRefreshed: (() -> Void)?

    init(healthKit: HealthKitService = .shared, fields: FieldsModel) {
        self.healthKit = healthKit
        self.fields = fields
        let hiddenIDs = Self.loadHiddenMatchIDs()
        hiddenMatchIDs = hiddenIDs
        let writtenDown = AppGroup.deletedMatchRecords.ids
        writtenDownAsDeleted = writtenDown
        let deleted = DeletedMatches(writtenDown: writtenDown, hidden: hiddenIDs)
        // Synchronously rehydrate the last-known list from the summary snapshots alone — one small
        // file, no per-record decode — so the first body evaluation renders the full history
        // immediately. Records and digests decode off the main actor and attach post-paint;
        // `refresh()` then reconciles everything against HealthKit in place. Hidden (deleted)
        // matches are filtered here so a stale snapshot never flashes them back post-delete.
        matches = Self.hydrateFromCache().filter { !deleted.contains($0.id) }

        digestLoadTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { Self.loadDigestCache() }.value
            guard let self else { return }
            digestCache.entries.merge(loaded.entries.filter { !self.isDeleted(id: $0.key) }) { fresh, stored in fresh.completed(by: stored) }
            digests = digestCache.entries.mapValues(\.digest)
        }
        // HealthKit is closed while the phone is locked; carry on when it opens.
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.fillDigests() }
        }
        initialRecordsAttach = Task(priority: .userInitiated) { [weak self] in
            guard let records = await self?.recordCache.load() else { return }
            self?.attach(records: records)
        }
    }

    /// The init-time record load + attach. `refresh()` awaits it before diffing "newly arrived"
    /// matches, so records already on disk at launch are never mistaken for new arrivals.
    private var initialRecordsAttach: Task<Void, Never>?
    private let recordCache = RecordCache()

    /// Join freshly loaded records onto the cold-cache rows (which start record-less) and surface
    /// records that have no snapshot yet. No-op once `refresh()` has already reconciled.
    private func attach(records: [UUID: MatchRecord]) {
        guard !records.isEmpty else { return }
        var updated = false
        var merged = matches.map { summary -> MatchSummary in
            guard summary.record == nil, let record = records[summary.id] else { return summary }
            updated = true
            return MatchSummary(id: summary.id, workout: summary.workout, record: record,
                                cached: summary.cached)
        }
        let knownIDs = Set(matches.map(\.id))
        let extras = records.values
            .filter { !knownIDs.contains($0.id) && !deletedMatches.containsMatch($0.id, firstID: $0.originalID) }
            .map { MatchSummary(id: $0.id, workout: nil, record: $0) }
        if !extras.isEmpty {
            merged = (merged + extras).sorted { $0.startDate > $1.startDate }
            updated = true
        }
        guard updated else { return }
        matches = merged
        contentVersion &+= 1
        updateDetailModels()
    }

    /// Hand open matches what the list just learned, so one opened before its workout or record
    /// arrived doesn't stay empty.
    private func updateDetailModels() {
        for summary in matches {
            detailCache[summary.id]?.update(from: summary)
        }
    }

    /// Workouts as the list shows them: no deleted ones, and one per match when two apps recorded it.
    func fetchListedWorkouts(records: [UUID: MatchRecord]) async throws -> [HKWorkout] {
        listed(try await healthKit.fetchMatchWorkouts(), records: records)
    }

    private func listed(_ workouts: [HKWorkout], records: [UUID: MatchRecord]) -> [HKWorkout] {
        let duplicates = WorkoutSpan.duplicates(among: workouts.map { workout in
            let record = records[workout.uuid]
            let recorded = MatchSummary.recordedInterval(workout: workout, record: record)
            return WorkoutSpan(id: workout.uuid, interval: record?.played(within: recorded) ?? recorded,
                               sourceIdentifier: workout.sourceIdentifier, hasRecord: record != nil)
        })
        return workouts.filter { workout in
            // A match deleted before its workout came was hidden under the id the watch gave it.
            !isDeleted(workout) && !duplicates.contains(workout.uuid)
        }
    }

    private func isDeleted(_ workout: HKWorkout) -> Bool {
        deletedMatches.containsMatch(workout.uuid, firstID: Self.watchID(of: workout))
    }

    /// The match's id, which the watch writes into the workout.
    private static func watchID(of workout: HKWorkout) -> UUID? {
        (workout.metadata?[HKMetadataKeyExternalUUID] as? String).flatMap(UUID.init(uuidString:))
    }

    /// Finishes what the app was closed in the middle of. See `DeletionCleanup` for what counts.
    private func finishDeletions(among workouts: [HKWorkout]) {
        let toRemove = deletionCleanup.workoutsToRemove(
            among: workouts.map { .init(id: $0.uuid, firstID: Self.watchID(of: $0), sourceIdentifier: $0.sourceIdentifier) },
            deleted: deletedMatches, hasRecord: { FileManager.default.fileExists(atPath: AppGroup.matchRecordURL(for: $0).path) })
        guard !toRemove.isEmpty else { return }
        Task {
            for workout in workouts where toRemove.contains(workout.uuid) {
                do { try await healthKit.deleteWorkout(workout) } catch {
                    MatchLog.error("a deleted match's workout is still in Health, trying again next launch", category: "matchstore")
                }
            }
        }
    }

    func refresh() async {
        guard !isLoading else {
            needsAnotherRefresh = true
            return
        }
        isLoading = true
        loadError = nil
        changedDuringRefresh = [:]
        // It may not have been readable at launch, before the phone's first unlock.
        writtenDownAsDeleted.formUnion(AppGroup.deletedMatchRecords.ids)
        defer {
            isLoading = false
            changedDuringRefresh = nil
            if needsAnotherRefresh {
                needsAnotherRefresh = false
                Task { await refresh() }
            }
        }

        #if DEBUG
        let signposter = OSSignposter(subsystem: "com.nicemohawk.MatchTracker", category: "matchstore")
        let signpostID = signposter.makeSignpostID()
        let interval = signposter.beginInterval("refresh", id: signpostID)
        let refreshStart = Date()
        func mark(_ phase: String, _ since: Date) {
            MatchLog.info("refresh \(phase) took \(String(format: "%.0f", Date().timeIntervalSince(since) * 1000)) ms", category: "matchstore")
        }
        defer { signposter.endInterval("refresh", interval) }
        #endif

        do {
            // Before the player has said 13 or over nothing is asked of Health or read from it: the list is the records
            // on this phone, and the full list appears when the answer comes (`ageAnsweredThirteenOrOver`).
            let mayUseHealth = AgeStatus.maySetUp(isThirteenOrOver: SettingsStore.shared.isThirteenOrOver)
            if mayUseHealth { try await healthKit.requestAuthorization() }
            #if DEBUG
            let workoutsStart = Date()
            #endif
            // First paint never waits on this: the cold-cache rows are already on screen. This is the
            // only unavoidably-async phase — one anchored workout-list query. Per-workout route / HR
            // probes stay deferred to row appearance (MatchRow.loadBadge), never batched up-front here.
            var workouts = mayUseHealth ? try await healthKit.fetchMatchWorkouts() : []
            do {
                matchesReadableFrom = mayUseHealth ? try await healthKit.matchesReadableFrom() : nil
                knowsReadableFrom = true
            } catch {
                knowsReadableFrom = false
                MatchLog.error("earliest readable date failed: \(error.localizedDescription)", category: "matchstore")
            }
            #if DEBUG
            mark("fetchMatchWorkouts (\(workouts.count))", workoutsStart)
            let recordsStart = Date()
            #endif
            var loadedRecords = await recordCache.load().filter { !deletedMatches.containsMatch($0.key, firstID: $0.value.originalID) }
            #if DEBUG
            mark("loadRecords (\(loadedRecords.count))", recordsStart)
            #endif
            // Let the init-time attach land first so launch-present records never read as new.
            await initialRecordsAttach?.value
            for (id, record) in changedDuringRefresh ?? [:] {
                loadedRecords[id] = record
                if record == nil { workouts.removeAll { $0.uuid == id } }
            }

            if mayUseHealth { finishDeletions(among: workouts) }

            let workoutIDs = Set(workouts.map(\.uuid))
            // Heal records whose id never matched their workout's uuid (failed finishWorkout(),
            // older watch builds) so they join instead of ghosting as a duplicate row.
            let records = adoptOrphanRecords(loadedRecords, workouts: workouts, workoutIDs: workoutIDs)

            // Footage filmed during a match is filed under the id the watch gave it at kickoff.
            for workout in workouts where !isDeleted(workout) {
                if let matchID = Self.watchID(of: workout) {
                    SidelineVideoStore.shared.move(from: matchID, to: workout.uuid)
                }
            }

            let workoutSummaries = listed(workouts, records: records).map { workout in
                MatchSummary(id: workout.uuid, workout: workout, record: records[workout.uuid])
            }
            // Records with no matching HK workout still surface as record-only matches.
            let orphanSummaries = records.values
                .filter { !workoutIDs.contains($0.id) && !deletedMatches.containsMatch($0.id, firstID: $0.originalID) }
                .map { MatchSummary(id: $0.id, workout: nil, record: $0) }

            // Reconcile in place: same ids in the same order as the cold-cache array, so the swap is
            // a quiet diff (stable identities preserve scroll position) rather than a full reload.
            matches = (workoutSummaries + orphanSummaries).sorted { $0.startDate > $1.startDate }
            didCompleteInitialLoad = true
            contentVersion &+= 1
            schedulePersistSummaries()
            updateDetailModels()
            // No workouts at all is more likely a permission than a season deleted.
            if !workouts.isEmpty, knowsReadableFrom { forgetDigests(except: Set(matches.map(\.id))) }
            fillDigests()

            announceNewRecords()
            onRefreshed?()
            #if DEBUG
            mark("total", refreshStart)
            #endif
        } catch {
            loadError = error.localizedDescription
            didCompleteInitialLoad = true
            for model in detailCache.values { model.sourceUnavailable() }
        }
    }

    /// A record is new whenever it first comes, even long after its workout, or while the phone
    /// was locked and nothing could be listed. Everything known when this began counts as old.
    private func announceNewRecords() {
        let fromWatch = matches.filter { $0.record != nil && $0.record?.startedOnPhone != true }
        let arrived = fromWatch.filter { !knownRecordIDs.contains($0.id) }
        guard !arrived.isEmpty else { return }
        let isFirstLook = AppGroup.defaults.stringArray(forKey: "knownRecordIDs") == nil
        // Somebody updating with a history isn't recording their first match.
        let yesterday = Date().addingTimeInterval(-86_400)
        // Nor is somebody importing another app's.
        let recorded = arrived.filter(\.isOurs)
        if !recorded.isEmpty {
            if !isFirstLook || recorded.allSatisfy({ $0.startDate > yesterday }) {
                AnalyticsCenter.recordOnce(.firstMatchRecorded, defaults: AppGroup.defaults)
            } else {
                AnalyticsCenter.markRecordedOnce(.firstMatchRecorded, defaults: AppGroup.defaults)
            }
        }
        // On the update that added this, everything but the last day's was already announced.
        let announced = isFirstLook ? arrived.filter { $0.startDate > yesterday } : arrived
        willAnnounceNewMatches?(announced)
        knownRecordIDs.formUnion(arrived.map(\.id))
        AppGroup.defaults.set(knownRecordIDs.map(\.uuidString), forKey: "knownRecordIDs")
        onNewMatches?(announced)
    }

    // MARK: - Cold-launch summary cache

    nonisolated private static var summaryCacheURL: URL {
        AppGroup.containerURL.appendingPathComponent(summaryCacheFileName)
    }

    /// Rebuild the last-known Matches list synchronously from the persisted row snapshots (which
    /// cover every match, orphans included — `schedulePersistSummaries` maps the full array). Rows
    /// start record-less; `attach(records:)` joins the score / format / positions once the record
    /// decode lands. Returns [] on a first-ever launch with no cache (skeleton rows show instead).
    private static func hydrateFromCache() -> [MatchSummary] {
        guard let data = try? Data(contentsOf: summaryCacheURL),
              let snapshots = try? JSONDecoder().decode([PersistedMatchSummary].self, from: data)
        else { return [] }
        // Snapshots are persisted pre-sorted — no re-sort needed.
        return snapshots.map { MatchSummary(id: $0.id, workout: nil, record: nil, cached: $0) }
    }

    private var pendingSummaryPersist: Task<Void, Never>?
    private var summaryPersistDirty = false

    /// Debounced, off-main snapshot persist: bursts of refreshes (e.g. several watch-received
    /// records in a row) coalesce into one encode + atomic write, and the encode — which walks
    /// `persistable`, doing a HealthKit statistics lookup per row — never runs on the main actor
    /// (HKWorkout is immutable, safe to read from any thread).
    private func schedulePersistSummaries() {
        summaryPersistDirty = true
        pendingSummaryPersist?.cancel()
        pendingSummaryPersist = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.summaryPersistDirty = false
            Self.writeSummaries(self.matches)
        }
    }

    private nonisolated static func writeSummaries(_ summaries: [MatchSummary]) {
        Task.detached(priority: .utility) {
            let snapshots = summaries.map(\.persistable)
            guard let data = try? JSONEncoder().encode(snapshots) else { return }
            try? data.write(to: summaryCacheURL, options: .atomic)
        }
    }

    /// Flush any debounced cache writes immediately (skipping the remaining delay) — called when
    /// the app backgrounds so a pending persist isn't lost if the process is killed.
    func flushPendingPersists() {
        if summaryPersistDirty {
            pendingSummaryPersist?.cancel()
            summaryPersistDirty = false
            Self.writeSummaries(matches)
        }
        if digestPersistDirty {
            pendingDigestPersist?.cancel()
            digestPersistDirty = false
            Self.writeDigestCache(digestCache)
        }
    }

    // MARK: - Digests

    /// Every match.
    var season: SeasonSummary { SeasonSummary(playedDigests) }

    func season(_ term: SeasonSummary.Term) -> SeasonSummary {
        SeasonSummary(playedDigests.filter { SeasonSummary.Term(containing: $0.startDate) == term })
    }

    /// The seasons there are matches in, newest first.
    var terms: [SeasonSummary.Term] {
        Set(digests.values.map { SeasonSummary.Term(containing: $0.startDate) }).sorted(by: >)
    }

    /// Widgets, Siri and Spotlight follow the digests, once per burst: filling a history changes
    /// them hundreds of times.
    private func publishSurfaces() {
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            SystemSurfaces.publish(digests: playedDigests)
        }
    }

    /// The most recent match, if any has been read yet.
    var latestDigest: MatchDigest? {
        (playedDigests.isEmpty ? Array(digests.values) : playedDigests).max { $0.startDate < $1.startDate }
    }

    /// Matches worth counting: a recording of a minute or two is someone trying the app.
    var playedDigests: [MatchDigest] { digests.values.filter { $0.secondsOnPitch >= 300 } }

    /// Whether it set a best that still stands.
    func isBest(_ digest: MatchDigest) -> Bool {
        let history = playedDigests.filter { $0.startDate < digest.startDate }
        return history.count >= 3 && !SeasonSummary(history + [digest]).bestsSet(by: digest.id).isEmpty
    }

    /// The most interesting true thing about a match. Nil before its digest, or when there's nothing to say.
    func headline(for id: UUID) -> String? {
        digests[id].flatMap { MatchHeadline.make(for: $0, among: Array(digests.values)) }
    }

    /// A match's one distance; nil when nothing measured it.
    func distanceMeters(for summary: MatchSummary) -> Double? {
        digests[summary.id]?.distanceMeters ?? (summary.distanceMeters > 0 ? summary.distanceMeters : nil)
    }

    nonisolated private static var digestCacheURL: URL {
        AppGroup.containerURL.appendingPathComponent(digestCacheFileName)
    }

    nonisolated private static func loadDigestCache() -> DigestCache {
        guard let data = try? Data(contentsOf: digestCacheURL) else { return DigestCache() }
        return (try? MatchTrackerJSON.decoder().decode(DigestCache.self, from: data)) ?? DigestCache()
    }

    private var pendingDigestPersist: Task<Void, Never>?
    private var digestPersistDirty = false

    private func schedulePersistDigests() {
        digestPersistDirty = true
        pendingDigestPersist?.cancel()
        pendingDigestPersist = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.digestPersistDirty = false
            Self.writeDigestCache(self.digestCache)
        }
    }

    private nonisolated static func writeDigestCache(_ cache: DigestCache) {
        Task.detached(priority: .utility) {
            guard let data = try? MatchTrackerJSON.encoder().encode(cache) else { return }
            try? data.write(to: digestCacheURL, options: .atomic)
        }
    }

    /// Whether Health shares all of this match. Of an older one it may still share the workout and not the heart rate.
    func isReadable(_ summary: MatchSummary) -> Bool { isReadable(summary.workout) }

    private func isReadable(_ workout: HKWorkout?) -> Bool {
        guard let workout, knowsReadableFrom else { return false }
        return workout.startDate >= matchesReadableFrom ?? .distantPast
    }

    private func store(_ entries: [UUID: DigestCache.Entry]) {
        guard !entries.isEmpty else { return }
        let entries = entries.reduce(into: [:]) { $0[$1.key] = $1.value.completed(by: digestCache.entries[$1.key]) }
        digestCache.entries.merge(entries) { _, fresh in fresh }
        digests.merge(entries.mapValues(\.digest)) { _, fresh in fresh }
        schedulePersistDigests()
    }

    private func forgetDigests(except ids: Set<UUID>) {
        // Older than Health may show us is unknown, not deleted: those still count towards bests and seasons.
        let gone = digestCache.entries.filter { id, entry in
            !ids.contains(id) && (entry.digest.startDate >= matchesReadableFrom ?? .distantPast
                || isDeleted(id: id))
        }.keys
        guard !gone.isEmpty else { return }
        for id in gone {
            digestCache.entries[id] = nil
            digests[id] = nil
        }
        schedulePersistDigests()
    }

    /// Compute whatever digests are missing or out of date, in the background: newest first, one at
    /// a time. A phone that locks partway stops it; unlocking or the next refresh resumes it.
    private func fillDigests() {
        guard AgeStatus.maySetUp(isThirteenOrOver: SettingsStore.shared.isThirteenOrOver) else { return }
        guard digestFillTask == nil else {
            needsAnotherDigestFill = true
            return
        }
        digestFillTask = Task(priority: .utility) { [weak self] in
            await self?.runDigestFill()
            guard let self else { return }
            digestFillTask = nil
            if needsAnotherDigestFill {
                needsAnotherDigestFill = false
                fillDigests()
            }
        }
    }

    private func runDigestFill() async {
        await digestLoadTask?.value
        // A digest made while Health is still to be allowed has no heart rate and would be kept. The refresh
        // that asks fills them.
        guard !(await healthKit.hasUnansweredPermissions()) else { return }
        let stale = await staleDigests()
        guard !stale.isEmpty else { return }
        MatchLog.info("digests: \(stale.count) to compute", category: "matchstore")
        takeResults(of: stale)

        // Published a dozen at a time: each publish re-evaluates every view watching the store.
        var pending: [UUID: DigestCache.Entry] = [:]
        defer { store(stillTrue(pending)) }
        for summary in stale {
            // An open match keeps its own digest up to date, unless it's still missing its route.
            if detailCache[summary.id]?.digest?.hasRoute == true { continue }
            do {
                let entry = try await digestEntry(for: summary)
                pending[summary.id] = entry
                // A route can reach the phone after its workout; look again next launch.
                if !entry.digest.hasRoute { digestsTriedThisLaunch.insert(summary.id) }
            } catch where HealthKitService.isLocked(error) {
                MatchLog.info("digests: paused, health data is locked", category: "matchstore")
                return
            } catch {
                MatchLog.error("digests: \(summary.id) failed: \(error.localizedDescription)", category: "matchstore")
                digestsTriedThisLaunch.insert(summary.id)
            }
            // The newest is the one being waited for.
            if pending.count >= 12 || summary.id == stale.first?.id {
                store(stillTrue(pending))
                pending = [:]
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The app can close between saving an edit and saving its digest, and computing it again can be a long history away.
    private func takeResults(of stale: [MatchSummary]) {
        let ids = Set(stale.map(\.id))
        var updated = digests
        // Not from `stale`: a match can have been edited since it was collected.
        for summary in matches where ids.contains(summary.id) {
            if let record = summary.record { updated[summary.id]?.takeResult(from: record) }
        }
        if updated != digests { digests = updated }
    }

    /// Drops what was edited, deleted or opened since it was computed.
    private func stillTrue(_ entries: [UUID: DigestCache.Entry]) -> [UUID: DigestCache.Entry] {
        let current = Dictionary(matches.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.filter { id, entry in
            guard let summary = current[id] else { return false }
            return entry.recordStamp == summary.record?.digestStamp ?? "" && detailCache[id]?.digest?.hasRoute != true
        }
    }

    private func staleDigests() async -> [MatchSummary] {
        let cache = digestCache, fields = fields.fields, tried = digestsTriedThisLaunch
        let candidates = matches.filter(\.hasSource)
        let recently = Date().addingTimeInterval(-7 * 86_400)
        let awaitingRoute = Set(candidates.filter { summary in
            summary.startDate > recently && summary.format != .indoor
                && summary.workout?.sourceIdentifier.hasPrefix(WorkoutSpan.ownSourcePrefix) == true
                && cache.entries[summary.id]?.digest.hasRoute == false
        }.map(\.id))
        // Off the main actor: stamping a record encodes it.
        let records = candidates.map { (id: $0.id, record: $0.record, isReadable: isReadable($0)) }
        let staleIDs = await Task.detached(priority: .utility) {
            Set(records.filter { id, record, isReadable in
                guard cache.isCurrent(id, record: record, fields: fields, isReadable: isReadable) else { return true }
                return awaitingRoute.contains(id)
            }.map(\.id))
        }.value
        return candidates
            .filter { summary in
                staleIDs.contains(summary.id)
                    // Once a launch, unless an edit has made what's stored wrong rather than incomplete.
                    && !(tried.contains(summary.id) && (cache.entries[summary.id] == nil || awaitingRoute.contains(summary.id)))
            }
            .sorted { $0.startDate > $1.startDate }
    }

    private func digestEntry(for summary: MatchSummary) async throws -> DigestCache.Entry {
        let record = summary.record, recorded = summary.recordedInterval, format = summary.format
        // Decided before reading: access can come back meanwhile.
        let isIncomplete = !isReadable(summary)
        let played = record?.played(within: recorded) ?? recorded
        let samples = try await healthKit.fetchSamples(for: summary.workout, record: record,
                                                       recorded: recorded, played: played)
        let input = MatchAnalysisInput(
            record: record, interval: played, format: format, track: samples.track, heartRate: samples.heartRate,
            healthDistanceMeters: samples.distanceMeters,
            savedField: fields.store.resolve(recordFieldID: record?.fieldID, track: samples.track))
        let fields = fields.fields
        // Changes the record, so what's computed below is thrown away and computed again.
        if !samples.track.isEmpty { await cropJourneys(summary.id, track: samples.track) }
        return await Task.detached(priority: .utility) {
            let analytics = MatchAnalyzer.analyze(input)
            return DigestCache.Entry(
                digest: MatchDigest(id: summary.id, interval: played, format: format, record: record, analytics: analytics),
                record: record, center: analytics?.hasRoute == true ? analytics?.rectangle.center : nil, fields: fields,
                isIncomplete: isIncomplete)
        }.value
    }

    /// Keep what an open match just worked out.
    private func storeDigest(of model: MatchDetailModel) {
        guard let digest = model.digest else { return }
        let center = model.analytics?.hasRoute == true ? model.analytics?.rectangle.center : nil
        store([digest.id: DigestCache.Entry(digest: digest, record: model.record, center: center, fields: fields.fields,
                                              isIncomplete: !model.hasAllSamples)])
    }

    /// Whether this match was read without a route it once had, so it isn't the whole match.
    func isMissingRoute(_ model: MatchDetailModel) async -> Bool {
        await digestLoadTask?.value
        guard let digest = model.digest, let stored = digests[digest.id] else { return false }
        return digest.isMissingRoute(of: stored)
    }

    /// Cached detail model for a match; call `load()` on it to fetch the track and analytics.
    func detailModel(for summary: MatchSummary) -> MatchDetailModel {
        if let existing = detailCache[summary.id] { return existing }
        // A view may still be holding the row as it was before its workout arrived.
        let summary = matches.first { $0.id == summary.id } ?? summary
        let model = MatchDetailModel(summary: summary, healthKit: healthKit, fields: fields)
        // Let the model persist reconciled records (e.g. auto-detected subs) through the store.
        model.persist = { [weak self] record in self?.save(record: record) }
        model.onAnalyzed = { [weak self] model in self?.storeDigest(of: model) }
        model.cropJourneys = { [weak self] id, track in await self?.cropJourneys(id, track: track) }
        model.isReadable = { [weak self] model in self?.isReadable(model.workout) == true }
        model.refreshMatches = { [weak self] in await self?.refresh() }
        model.makeHeadline = { [weak self] digest in
            self.flatMap { MatchHeadline.make(for: digest, among: Array($0.digests.values)) }
        }
        detailCache[summary.id] = model
        return model
    }

    // MARK: - Editing a match

    /// `date` is kept inside the match. Nil when the match is unknown.
    @discardableResult
    func addEvent(_ kind: MatchEventKind, at date: Date, note: String? = nil, to matchID: UUID) -> MatchEvent? {
        var added: MatchEvent?
        edit(matchID) { record, recorded in
            let event = MatchEvent(kind: kind, date: min(max(date, recorded.start), recorded.end), note: note)
            record.add(event)
            added = event
        }
        return added
    }

    /// Change an event; nil leaves a detail alone, and an empty note clears it.
    func setEvent(_ eventID: UUID, in matchID: UUID, kind: MatchEventKind? = nil, date: Date? = nil, note: String? = nil) {
        edit(matchID) { record, recorded in
            record.setEvent(eventID, kind: kind, date: date.map { min(max($0, recorded.start), recorded.end) }, note: note)
        }
    }

    /// Returns the event, for `restoreEvent` to undo with.
    @discardableResult
    func deleteEvent(_ eventID: UUID, from matchID: UUID) -> MatchEvent? {
        var removed: MatchEvent?
        edit(matchID) { record, _ in removed = record.removeEvent(eventID) }
        return removed
    }

    func restoreEvent(_ event: MatchEvent, to matchID: UUID) {
        edit(matchID) { record, _ in record.add(event) }
    }

    /// Say when the match really started and ended; nil for where the recording did. Nothing
    /// recorded is lost, and `trim(id, start: nil, end: nil)` undoes it.
    func trim(_ matchID: UUID, start: Date?, end: Date?) {
        edit(matchID) { record, _ in
            record.trimmedStart = start
            record.trimmedEnd = end
            record.trimmedAutomatically = nil
            record.keepsWholeRecording = start == nil && end == nil ? true : nil
        }
    }

    /// Leave out the way there and the way home. They're only told apart once the route is here.
    func cropJourneys(_ matchID: UUID, track: [TrackPoint]) async {
        guard let summary = matches.first(where: { $0.id == matchID }), summary.record?.trimmedStart == nil,
              summary.record?.trimmedEnd == nil, summary.record?.keepsWholeRecording != true else { return }
        let recorded = summary.recordedInterval
        let field = fields.store.resolve(recordFieldID: summary.record?.fieldID, track: track)?.rectangle
        let hasJourney = await Task.detached(priority: .utility) {
            TrimAdvisor.atThePitch(recorded: recorded, track: track, field: field) != nil
        }.value
        guard hasJourney else { return }
        MatchLog.info("journey left out of match \(matchID)", category: "matchstore")
        edit(matchID) { record, recorded in record.trimJourneys(recorded: recorded, track: track, field: field) }
    }

    /// Everything said after a match, in one edit.
    struct Review {
        var keepsScore: Bool
        var score: FinalScore
        var games: [GameResult]?
        var assists: Int
        /// What the marked moments turned out to be.
        var kinds: [UUID: MatchEventKind]
    }

    func review(_ matchID: UUID, _ review: Review) {
        edit(matchID) { record, _ in
            for (id, kind) in review.kinds { record.setEvent(id, kind: kind) }
            record.keepsScore = review.keepsScore
            record.games = review.games
            record.finalScore = review.keepsScore && review.games == nil ? review.score : nil
            record.myGoals = review.score.mine
            record.myAssists = review.assists
            record.reviewedAt = Date()
        }
    }

    /// The match just played, if nobody has said how it went. One recorded in error isn't asked about.
    var awaitingReview: MatchSummary? {
        matches.first.flatMap { summary in
            guard let record = summary.record, record.reviewedAt == nil, record.startedOnPhone != true,
                  summary.duration >= 10 * 60, let end = record.endDate, end > Date().addingTimeInterval(-18 * 3600)
            else { return nil }
            return summary
        }
    }

    func setOpponent(_ opponent: String?, for matchID: UUID) {
        edit(matchID) { record, _ in record.opponent = Self.trimmed(opponent) }
    }

    func setNotes(_ notes: String?, for matchID: UUID) {
        edit(matchID) { record, _ in record.notes = Self.trimmed(notes) }
    }

    /// To turn a pitch around, pass the opposite of `analytics.attackDirection.flipsAttack`.
    func setFlipsAttack(_ flipsAttack: Bool?, for matchID: UUID) {
        edit(matchID) { record, _ in record.flipsAttack = flipsAttack }
    }

    private static func trimmed(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Change a match's record, starting one for a match that has none.
    private func edit(_ matchID: UUID, _ change: (inout MatchRecord, DateInterval) -> Void) {
        guard let summary = matches.first(where: { $0.id == matchID }) else { return }
        // The disk has the last word: a record may be there before it reaches the row.
        let existing = Self.decodeRecord(from: AppGroup.matchRecordURL(for: matchID)) ?? summary.record
        guard existing != nil || summary.workout != nil else { return }
        let recorded = MatchSummary.recordedInterval(workout: summary.workout, record: existing)
        var record = existing ?? MatchRecord(
            id: matchID, startDate: recorded.start, endDate: recorded.end, fieldID: nil, events: [], teamCode: nil,
            format: summary.format == .indoor ? .indoor : nil)
        if existing == nil { record.startedOnPhone = true }
        change(&record, recorded)
        save(record: record)
    }

    // MARK: - Match record persistence

    /// Heal on-disk records whose `id` never matched their synced HKWorkout's uuid (a failed
    /// `finishWorkout()`, an older watch build, or a transfer edge): each such orphan would join
    /// with nothing and surface as a duplicate ghost row next to its workout forever. Pair each
    /// orphan with an *unclaimed* workout (no record under its own uuid) starting within ±3 minutes
    /// whose duration agrees within max(60 s, 10% of the workout's); closest start wins ties.
    /// Adoption rewrites the record file under the workout's uuid and deletes the old one, so the
    /// pass is idempotent — the next refresh finds no orphan to adopt.
    private func adoptOrphanRecords(_ records: [UUID: MatchRecord],
                                    workouts: [HKWorkout],
                                    workoutIDs: Set<UUID>) -> [UUID: MatchRecord] {
        var records = records
        let orphans = records.values.filter { !workoutIDs.contains($0.id) }
        guard !orphans.isEmpty else { return records }

        // The watch writes the match's own id into the workout, so identity beats any guess.
        let workoutsByMatchID = Dictionary(
            // Not a workout the player deleted: a record that is still here is a row they kept.
            workouts.filter { !isDeleted($0) }.compactMap { workout in Self.watchID(of: workout).map { ($0, workout) } },
            uniquingKeysWith: { first, _ in first })

        for var record in orphans {
            if let workout = workoutsByMatchID[record.id], let existing = records[workout.uuid] {
                // Another copy of a match that has a record: perhaps only one the phone started.
                let orphanID = record.id
                record = record.keepingEdits(from: existing)
                record.id = workout.uuid
                adopt(record, replacing: orphanID, in: &records)
                MatchLog.info("merged duplicate record \(orphanID) into workout \(workout.uuid)", category: "matchstore")
                continue
            }
            guard let recordEnd = record.endDate else { continue }
            let recordDuration = recordEnd.timeIntervalSince(record.startDate)
            let candidate = workoutsByMatchID[record.id] ?? workouts
                // Nor with a workout the player deleted: the record is a match they didn't.
                .filter { records[$0.uuid] == nil && !isDeleted($0) }
                .filter { WorkoutSpan.mayPairByTime(record, watchID: Self.watchID(of: $0), source: $0.sourceIdentifier) }
                .filter { abs($0.startDate.timeIntervalSince(record.startDate)) <= 180 }
                // Start to end, not `duration`: that excludes pauses, and the record doesn't.
                .filter { workout in
                    let span = workout.endDate.timeIntervalSince(workout.startDate)
                    return abs(span - recordDuration) <= max(60, span * 0.1)
                }
                .filter { workout in
                    // Never pair across an explicit indoor/outdoor mismatch.
                    guard let workoutIsIndoor = workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool
                    else { return true }
                    return workoutIsIndoor == (record.format == .indoor)
                }
                .min { abs($0.startDate.timeIntervalSince(record.startDate)) <
                       abs($1.startDate.timeIntervalSince(record.startDate)) }
            guard let workout = candidate else { continue }

            let oldID = record.id
            record.id = workout.uuid
            adopt(record, replacing: oldID, in: &records)
            MatchLog.info("adopted orphan record \(oldID) into workout \(workout.uuid)",
                          category: "matchstore")
        }
        return records
    }

    /// Persist a record under its adopted identity, then let go of the one it had.
    private func adopt(_ adopted: MatchRecord, replacing oldID: UUID, in records: inout [UUID: MatchRecord]) {
        var record = adopted
        record.originalID = adopted.originalID ?? oldID
        let encoder = MatchTrackerJSON.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record),
              (try? data.write(to: AppGroup.matchRecordURL(for: record.id), options: .atomic)) != nil else { return }
        try? FileManager.default.removeItem(at: AppGroup.matchRecordURL(for: oldID))
        records.removeValue(forKey: oldID)
        records[record.id] = record
        if knownRecordIDs.contains(oldID) { knownRecordIDs.insert(record.id) }
        onMatchMoved?(oldID, record.id)
        SidelineVideoStore.shared.move(from: oldID, to: record.id)
        // Anything cached under the old id is now stale.
        detailCache.removeValue(forKey: oldID)
    }

    func loadRecords() -> [UUID: MatchRecord] {
        RecordCache.readAll()
    }

    /// Persist an edited record JSON and refresh the affected summary + detail model.
    func save(record: MatchRecord) {
        // Phone-side edits funnel through here (position edits, event tweaks, field binding) —
        // journal what changed shape-wise, never the contents.
        MatchLog.info("user: saved match record \(record.id) (\(record.events.count) events, positions \(record.reportedPositions?.count ?? 0), field \(record.fieldID != nil ? "bound" : "none"))",
                      category: "matchstore")
        let encoder = MatchTrackerJSON.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else { return }
        try? data.write(to: AppGroup.matchRecordURL(for: record.id), options: .atomic)
        changedDuringRefresh?[record.id] = .some(record)

        if let index = matches.firstIndex(where: { $0.id == record.id }) {
            let summary = MatchSummary(id: record.id, workout: matches[index].workout, record: record,
                                       cached: matches[index].cached)
            matches[index] = summary
            contentVersion &+= 1
            // The rest waits for a fill that may be working through a long history.
            digests[record.id]?.takeResult(from: record)
            detailCache[record.id]?.updateRecord(record)
        }
        fillDigests()
    }

    /// Matches played on a field whose uuid changed point at its new one.
    func replaceFieldID(_ old: UUID, with new: UUID) {
        for summary in matches {
            guard var record = summary.record, record.fieldID == old else { continue }
            record.fieldID = new
            save(record: record)
        }
    }

    // MARK: - Match deletion

    /// How a delete resolved. Either way the match is gone from the app for good.
    enum DeleteOutcome {
        /// Fully removed, including its HKWorkout (or it never had one).
        case deleted
        /// Removed from MatchTracker, but the HKWorkout couldn't be deleted (HealthKit only lets
        /// an app delete objects it saved itself) — the id is persisted as hidden instead.
        case hiddenOnly
    }

    /// Delete a match everywhere we can: its on-disk record, its HKWorkout (when HealthKit lets
    /// us), and every in-memory / persisted cache entry. Idempotent — deleting an already-gone
    /// match is a harmless no-op pass over the same steps.
    func delete(_ tapped: MatchSummary) async -> DeleteOutcome {
        // The list may have found its workout since the player tapped it.
        let rows = matches.map { match in
            DeletedMatches.Row(id: match.id, recordFirstID: match.record?.originalID,
                               workoutFirstID: match.workout.flatMap(Self.watchID(of:)), start: match.startDate)
        }
        let currentID = deletedMatches.currentID(of: tapped.id, in: rows)
        let summary = matches.first { $0.id == currentID } ?? tapped
        let workout = summary.workout ?? (summary.id == tapped.id ? tapped.workout : nil)
        MatchLog.info("deleting match \(summary.id)", category: "matchstore")
        let others = rows.filter { $0.id != summary.id }
        // Hiding a workout's own id hides that workout alone. The id the watch gave the match can hide several.
        let isWorkoutID = workout != nil || summary.cached?.hasWorkout == true
            || summary.record?.originalID.map { $0 != summary.id } == true
        let mayHide = isWorkoutID || DeletedMatches.coversEveryWorkout(
            of: summary.id, start: summary.startDate,
            end: max(summary.recordedInterval.end, summary.startDate.addingTimeInterval(summary.duration)),
            others: others)
        // First, and for good: the watch may still send this match, and it mustn't come back.
        // Under the id the watch sent it with as well, if the phone moved it to its workout's id.
        let deletedIDs = DeletedMatches.ids(
            of: summary.id, firstIDs: [summary.record?.originalID, workout.flatMap(Self.watchID(of:))], others: others)
        writtenDownAsDeleted.formUnion(deletedIDs)
        let isRemembered = AppGroup.deletedMatchRecords.insert(deletedIDs)
        if !isRemembered, mayHide {
            // The list couldn't be written: the match is hidden on this phone instead.
            MatchLog.error("deleted match \(summary.id) not remembered, hiding it", category: "matchstore")
            hiddenMatchIDs.insert(summary.id)
            Self.writeHiddenMatchIDs(hiddenMatchIDs)
        }
        onMatchDeleted?(deletedIDs)
        try? FileManager.default.removeItem(at: AppGroup.matchRecordURL(for: summary.id))
        changedDuringRefresh?[summary.id] = .some(nil)
        SidelineVideoStore.shared.removeAll(for: summary.id)

        var outcome = DeleteOutcome.deleted
        if let workout {
            do {
                try await healthKit.deleteWorkout(workout)
            } catch {
                MatchLog.error("HealthKit delete failed for \(summary.id) — hiding instead",
                               category: "matchstore")
                outcome = .hiddenOnly
            }
        } else {
            // A cold-cache row whose HKWorkout hasn't reconciled yet, or one Health doesn't share — no handle to
            // delete it with, so hide the id to keep the workout from resurfacing later, unless that could hide another row.
            outcome = .hiddenOnly
        }
        if outcome == .hiddenOnly, mayHide {
            hiddenMatchIDs.insert(summary.id)
            Self.writeHiddenMatchIDs(hiddenMatchIDs)
        }

        matches.removeAll { $0.id == summary.id }
        detailCache.removeValue(forKey: summary.id)
        digestCache.entries[summary.id] = nil
        digests[summary.id] = nil
        schedulePersistDigests()
        contentVersion &+= 1
        schedulePersistSummaries()
        return outcome
    }

    nonisolated private static var hiddenMatchesURL: URL {
        AppGroup.containerURL.appendingPathComponent(hiddenMatchesFileName)
    }

    nonisolated private static func loadHiddenMatchIDs() -> Set<UUID> {
        guard let data = try? Data(contentsOf: hiddenMatchesURL),
              let ids = try? JSONDecoder().decode(Set<UUID>.self, from: data) else { return [] }
        return ids
    }

    /// Written synchronously in `delete` — it's one tiny array, and losing it would resurrect a
    /// deleted match.
    nonisolated private static func writeHiddenMatchIDs(_ ids: Set<UUID>) {
        guard let data = try? JSONEncoder().encode(ids) else { return }
        try? data.write(to: hiddenMatchesURL, options: .atomic)
    }

    // MARK: - Field-edit invalidation

    /// A saved field's geometry changed (a corner edit from a match or from Fields). Nothing says
    /// which matches resolve to it, so every open match is projected again. Digests know which
    /// fields they were drawn from and refresh themselves.
    func invalidateForFieldChange() {
        // Reanalyze incrementally, yielding between models so a big cache never stalls the main
        // actor in one burst. Restarting on re-entry coalesces the repeated invalidations a single
        // field save can fire.
        reanalyzeTask?.cancel()
        let models = Array(detailCache.values)
        reanalyzeTask = Task {
            for model in models {
                guard !Task.isCancelled else { return }
                model.reanalyze()
                await Task.yield()
            }
            fillDigests()
        }
    }

    /// The in-flight incremental reanalysis pass from `invalidateForFieldChange`.
    private var reanalyzeTask: Task<Void, Never>?

    nonisolated static func decodeRecord(from url: URL) -> MatchRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: data)
    }
}

/// Every match record on disk, decoding only the files that changed since last time: a record
/// carries its whole route, and a few hundred take seconds.
private actor RecordCache {
    private var entries: [URL: (modified: Date, record: MatchRecord)] = [:]

    func load() -> [UUID: MatchRecord] {
        let urls = Self.urls()
        let current = Set(urls)
        entries = entries.filter { current.contains($0.key) }
        for url in urls {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, entries[url]?.modified == modified { continue }
            entries[url] = Self.read(url).map { (modified ?? .distantPast, $0) }
        }
        return Dictionary(entries.values.map { ($0.record.id, $0.record) }, uniquingKeysWith: { first, _ in first })
    }

    nonisolated static func readAll() -> [UUID: MatchRecord] {
        Dictionary(urls().compactMap(read).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private nonisolated static func urls() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: AppGroup.matchesDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
    }

    private nonisolated static func read(_ url: URL) -> MatchRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: data)
    }
}
