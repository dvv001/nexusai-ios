import Foundation
import Security

/// v2 KeychainStore API (save/load/delete API key per provider).
///
/// Wiring note (pure-v2): the v2 source package used service
/// "com.example.nexusai.apikeys", but the user's already-filled
/// keys live under "com.nexusai.provider-keys". The service name
/// is therefore kept at the existing value so no key is orphaned;
/// writes are update-then-add (no missing-key window) and an
/// empty key deletes the item. Keys never touch disk outside the
/// Keychain.
enum KeychainStore {
    private static let service = "com.nexusai.provider-keys"
    private static let maxProviderIDChars = 200
    private static let maxKeyChars = 16_384

    private static func baseQuery(providerID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: providerID
        ]
    }

    static func saveAPIKey(_ key: String, for providerID: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerID.isEmpty,
              providerID.count <= maxProviderIDChars,
              trimmed.count <= maxKeyChars else { return }
        guard !trimmed.isEmpty else {
            deleteAPIKey(for: providerID)
            return
        }
        guard let data = trimmed.data(using: .utf8) else { return }
        let query = baseQuery(providerID: providerID)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(
            query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { return }
        var addQuery = query
        for (k, v) in attributes { addQuery[k] = v }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            _ = SecItemUpdate(query as CFDictionary,
                              attributes as CFDictionary)
        }
    }

    static func loadAPIKey(for providerID: String) -> String {
        guard !providerID.isEmpty else { return "" }
        var query = baseQuery(providerID: providerID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let raw = String(data: data, encoding: .utf8) else {
            return ""
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func deleteAPIKey(for providerID: String) {
        guard !providerID.isEmpty else { return }
        _ = SecItemDelete(baseQuery(providerID: providerID) as CFDictionary)
    }
}
