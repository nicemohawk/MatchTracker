// KeychainHelper.swift
// MatchTracker

import Foundation
import Security

/// Tiny Keychain wrapper (Security framework) replacing the legacy Locksmith dependency.
enum KeychainHelper {
    static func string(forKey key: String) -> String? {
        var query = baseQuery(forKey: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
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

    static func remove(forKey key: String) {
        SecItemDelete(baseQuery(forKey: key) as CFDictionary)
    }

    private static func baseQuery(forKey key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "match-tracker",
            kSecAttrAccount as String: key
        ]
    }
}
