import Foundation
import Security

// Provider API keys, Keychain only (module A).
//
// - One generic-password item per provider: service is fixed, account is
//   the provider id. The key value never touches store.json, a backup
//   export, UserDefaults, or the sandbox filesystem.
// - Accessibility is AfterFirstUnlock + ThisDeviceOnly: the key is usable
//   by background/scheduled runs after the first unlock since boot, is
//   not synced to iCloud Keychain, and is not restored onto a new device
//   from a backup. Restoring a NexusAI backup therefore never restores
//   keys (by design); a legacy WebApp backup that still embeds keys has
//   them moved in here on import and then forgotten.
// - Setting an empty/whitespace key deletes the item, so "clear the key
//   field and save" cannot leave a stale secret behind.
// - All functions are safe to call from any thread (Security framework
//   item operations are thread-safe) and report success as Bool instead
//   of throwing, matching the contract signatures.

enum KeychainStore {
    private static let service = "com.nexusai.provider-keys"

    @discardableResult
    static func set(key: String, providerId: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerId.isEmpty else { return false }
        guard !trimmed.isEmpty else { return delete(providerId: providerId) }
        guard let data = trimmed.data(using: .utf8) else { return false }

        // Replace any existing item: update first, add if absent. This
        // avoids a window where the key is missing between delete+add.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: providerId
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var addQuery = query
        for (k, v) in attributes { addQuery[k] = v }
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func get(providerId: String) -> String? {
        guard !providerId.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: providerId,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else {
            return nil
        }
        return key
    }

    @discardableResult
    static func delete(providerId: String) -> Bool {
        guard !providerId.isEmpty else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: providerId
        ]
        let status = SecItemDelete(query as CFDictionary)
        // Already-absent counts as success: the desired end state holds.
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
