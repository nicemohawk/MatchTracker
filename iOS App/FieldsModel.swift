// FieldsModel.swift
// MatchTracker

import Foundation
import CoreLocation
import MatchTrackerKit

/// Observable wrapper around the Kit `FieldStore`, backed by the app-group directory.
/// Phone is the field database of record; the watch mirrors this list via WatchConnectivity.
@MainActor
final class FieldsModel: ObservableObject {
    let store: FieldStore
    @Published private(set) var fields: [FieldModel] = []
    /// Whether `fields` is the player's whole list (see `FieldStore.isComplete`). While it isn't, nothing may take
    /// a field that is missing to mean "deleted".
    @Published private(set) var isComplete = true
    /// The player has not yet been told that some saved fields couldn't be read.
    @Published private(set) var hasUnseenLoss = false
    private static let lossPendingKey = "fieldsLossNoticePending", lossSeenKey = "fieldsLossNoticeSeen"

    /// Called after any local change so the connectivity layer can push the updated list to the watch.
    var onFieldsChanged: (() -> Void)?

    init(directory: URL = AppGroup.fieldsDirectory) {
        store = FieldStore(directory: directory)
        reload()
    }

    /// Also when the app becomes active: a list that couldn't be read, such as while the device was locked, is read again.
    func reload() {
        try? store.load()
        fields = store.fields
        isComplete = store.isComplete
        let defaults = AppGroup.defaults
        if store.unreadableFieldCount > 0 {
            if !defaults.bool(forKey: Self.lossSeenKey) { defaults.set(true, forKey: Self.lossPendingKey) }
        } else if store.isComplete {
            defaults.set(false, forKey: Self.lossSeenKey)
        }
        hasUnseenLoss = defaults.bool(forKey: Self.lossPendingKey)
    }

    /// On becoming active, while the list isn't complete: it is read again, and the watch hears of it once it is, once it
    /// can be sent, or once the watch is to be asked for its own.
    func reloadWhileIncomplete() {
        guard !isComplete else { return }
        let couldBeSent = store.canReplaceWatchList, wasAsking = store.needsWatchList
        reload()
        if isComplete || store.canReplaceWatchList != couldBeSent || store.needsWatchList != wasAsking { onFieldsChanged?() }
    }

    /// The Fields list has been in front of the player.
    func lossNoticeWasSeen() {
        guard hasUnseenLoss else { return }
        AppGroup.defaults.set(false, forKey: Self.lossPendingKey)
        AppGroup.defaults.set(true, forKey: Self.lossSeenKey)
        hasUnseenLoss = false
    }

    func field(id: UUID) -> FieldModel? {
        fields.first { $0.id == id }
    }

    /// Placeholder names every save path can produce; a field carrying one gets a real name
    /// resolved from its location (sports facility → park/area → street) asynchronously.
    private static let placeholderNames: Set<String> = ["", "New Field", "Match Field"]

    /// - Parameter byPlayer: only what the player does themselves (adding a field, adjusting or renaming one) completes a list
    ///   that couldn't be read in full; a field from the watch, a correction, an automatic name or an import doesn't.
    func save(_ field: FieldModel, pushToWatch: Bool = true, byPlayer: Bool = false) {
        do {
            try store.save(field, completesTheList: byPlayer)
        } catch {
            // Refused (the file can't be read now, or can't be set aside first): nothing changed, so nothing is reported on.
            MatchLog.error("field not saved: the fields file can't be changed now", category: "fields")
            return
        }
        MatchLog.info(String(format: "field saved: %.0f×%.0f m, source %@, observations %d",
                             field.rectangle.lengthMeters, field.rectangle.widthMeters,
                             field.source.rawValue, field.observationCount),
                      category: "fields")
        fields = store.fields
        isComplete = store.isComplete
        if pushToWatch { onFieldsChanged?() }
        if Self.placeholderNames.contains(field.name) {
            autoName(fieldID: field.id, center: field.rectangle.center.clCoordinate)
        }
    }

    /// Gives a field a new uuid, in step everywhere it is kept: the field list the watch reads, and the
    /// matches played on it. For a field the server refused as another field or as taken. Nil for one that isn't kept here.
    func reissueUUID(of id: UUID, as newID: UUID) -> FieldModel? {
        guard let renewed = try? store.reissue(id: id, as: newID) else { return nil }
        fields = store.fields
        isComplete = store.isComplete
        onFieldsChanged?()
        return renewed
    }

    /// A launch after a crash between saving a renamed field and deleting the old one.
    func dropReissuedOriginals(_ reissues: [UUID: UUID]) {
        store.dropReissuedOriginals(reissues)
        fields = store.fields
        isComplete = store.isComplete
    }

    /// Names whatever was saved before the player had said they're 13 or over.
    func nameUnnamedFields() {
        for field in fields where Self.placeholderNames.contains(field.name) {
            autoName(fieldID: field.id, center: field.rectangle.center.clCoordinate)
        }
    }

    /// Best-effort rename of a placeholder-named field once a real name resolves. Re-checks the
    /// name before writing so a user rename that landed in the meantime always wins.
    private func autoName(fieldID: UUID, center: CLLocationCoordinate2D) {
        // Looking the name up tells Apple Maps where the field is, so it waits for the age answer.
        guard DeviceRegistration.isSendingPermitted else { return }
        Task { [weak self] in
            guard let resolved = await FieldNamer.suggestedName(for: center),
                  let self,
                  var current = self.field(id: fieldID),
                  Self.placeholderNames.contains(current.name) else { return }
            current.name = resolved
            self.save(current)
        }
    }

    func delete(id: UUID) {
        MatchLog.info("user: deleted field \(id)", category: "fields")
        do { try store.delete(id: id) } catch {
            MatchLog.error("field not deleted: the fields file can't be changed now", category: "fields")
            return
        }
        fields = store.fields
        isComplete = store.isComplete
        onFieldsChanged?()
    }

    /// Whether the watch is to be asked for its list, because some of this one was lost.
    var needsWatchList: Bool { store.needsWatchList }

    /// A field the watch sent. One deleted here stays deleted, and one that is here already stays as it is: the watch sends
    /// a field once, when it is made, so a second copy is never newer.
    /// - Returns: whether it may be used.
    func saveFromWatch(_ field: FieldModel) -> Bool {
        guard self.field(id: field.id) == nil, !store.isDeleted(id: field.id) else { return false }
        save(field, pushToWatch: false)
        return true
    }

    /// Satellite imagery's outline for a field the watch sent, if that field is still here as it was.
    func correct(_ field: FieldModel, to rectangle: OrientedRectangle) -> Bool {
        guard let corrected = store.corrected(field, to: rectangle) else { return false }
        save(corrected, pushToWatch: false)
        return true
    }

    /// The watch's answer: what was lost here and not deleted comes back.
    func addBack(fromWatch watchFields: [FieldModel]) {
        do {
            guard let cameBack = try store.addBack(fromWatch: watchFields) else { return }
            MatchLog.info("fields after the watch's answer: \(store.fields.count)", category: "fields")
            fields = store.fields
            isComplete = store.isComplete
            // Nothing left to tell the player, or, now that the watch has answered, that they can add the rest again.
            AppGroup.defaults.set(!cameBack, forKey: Self.lossPendingKey)
            AppGroup.defaults.set(false, forKey: Self.lossSeenKey)
            hasUnseenLoss = !cameBack
        } catch {
            MatchLog.error("fields not added back: the fields file can't be changed now", category: "fields")
        }
    }

    /// Encoded field list for the WatchConnectivity application context.
    /// Nil while the watch may have fields that were lost here: it is then sent no list at all, and keeps its own.
    func encodedFields() -> Data? {
        guard store.canReplaceWatchList else { return nil }
        return try? MatchTrackerJSON.encoder().encode(fields)
    }
}
