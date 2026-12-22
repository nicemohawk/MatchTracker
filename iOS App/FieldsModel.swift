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

    /// Called after any local change so the connectivity layer can push the updated list to the watch.
    var onFieldsChanged: (() -> Void)?

    init(directory: URL = AppGroup.fieldsDirectory) {
        store = FieldStore(directory: directory)
        reload()
    }

    func reload() {
        try? store.load()
        fields = store.fields
    }

    func field(id: UUID) -> FieldModel? {
        fields.first { $0.id == id }
    }

    /// Placeholder names every save path can produce; a field carrying one gets a real name
    /// resolved from its location (sports facility → park/area → street) asynchronously.
    private static let placeholderNames: Set<String> = ["", "New Field", "Match Field"]

    func save(_ field: FieldModel, pushToWatch: Bool = true) {
        MatchLog.info(String(format: "field saved: %.0f×%.0f m, source %@, observations %d",
                             field.rectangle.lengthMeters, field.rectangle.widthMeters,
                             field.source.rawValue, field.observationCount),
                      category: "fields")
        try? store.save(field)
        fields = store.fields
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
        onFieldsChanged?()
        return renewed
    }

    /// A launch after a crash between saving a renamed field and deleting the old one.
    func dropReissuedOriginals(_ reissues: [UUID: UUID]) {
        store.dropReissuedOriginals(reissues)
        fields = store.fields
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
        try? store.delete(id: id)
        fields = store.fields
        onFieldsChanged?()
    }

    /// Encoded field list for the WatchConnectivity application context.
    func encodedFields() -> Data? {
        try? MatchTrackerJSON.encoder().encode(fields)
    }
}
