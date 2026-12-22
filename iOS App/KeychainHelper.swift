// KeychainHelper.swift
// MatchTracker

import Foundation
import Security

/// Tiny Keychain wrapper (Security framework) replacing the legacy Locksmith dependency.
enum KeychainHelper {
    /// What the Keychain said about an item. A locked Keychain (before first unlock, say) is not an
    /// absent item, and callers that would act on absence need to tell them apart.
    enum Lookup {
        case found(String)
        case missing
        case unavailable
    }

    static func lookup(forKey key: String) -> Lookup {
        var query = baseQuery(forKey: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else { return .missing }
        return .found(value)
    }

    static func string(forKey key: String) -> String? {
        if case .found(let value) = lookup(forKey: key) { return value }
        return nil
    }

    /// - Parameter staysOnThisDevice: readable once the phone has been unlocked since it started
    ///   (so background refresh can use it) and never carried to another phone by a backup. Items
    ///   saved without it keep the system default.
    @discardableResult
    static func set(_ value: String, forKey key: String, staysOnThisDevice: Bool = false) -> Bool {
        let data = Data(value.utf8)
        let query = baseQuery(forKey: key)
        var attributes: [String: Any] = [kSecValueData as String: data]
        if staysOnThisDevice { attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var insert = query.merging(attributes) { _, new in new }
            insert[kSecValueData as String] = data
            return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    /// Whether the item is gone (it may not have been there).
    @discardableResult
    static func remove(forKey key: String) -> Bool {
        let status = SecItemDelete(baseQuery(forKey: key) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func baseQuery(forKey key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "match-tracker",
            kSecAttrAccount as String: key
        ]
    }
}
