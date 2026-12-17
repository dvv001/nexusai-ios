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
//   item operations are thread-safe).
//
// Build 26: failures are no longer swallowed. The `*Result` variants
// distinguish "no such item" (a normal state) from a real Keychain
// failure (locked device, entitlement, corruption), so callers that
// edit/delete keys can surface the error instead of silently losing or
// keeping a secret. The Bool/String? wrappers keep the old contract
// signatures for read-only callers (Agent).

enum EngineKeychain {
    private static let service = "com.nexusai.provider-keys"

    /// Bounds matching EngineStore normalization (provider id) and a
    /// generous ceiling for real API keys / JWT-style tokens, so a
    /// pasted document cannot become a multi-MB Keychain item.
    static let maxProviderIdChars = 200
    static let maxKeyChars = 16_384

    enum KeychainError: Error, LocalizedError {
        case emptyProviderId
        case invalidData
        case tooLong
        case status(OSStatus)

        var errorDescription: String? {
            switch self {
            case .emptyProviderId:
                return "服务商 ID 为空，无法操作钥匙串"
            case .invalidData:
                return "钥匙串里存的 Key 数据损坏（不是有效文本）"
            case .tooLong:
                return "Key 或服务商 ID 过长，未写入钥匙串"
            case .status(let status):
                let detail = SecCopyErrorMessageString(status, nil) as String?
                return "钥匙串操作失败（\(status)）\(detail.map { "：\($0)" } ?? "")"
            }
        }
    }

    /// Write-side id check. Reads/deletes deliberately accept
    /// over-long legacy ids so orphan cleanup can still remove them.
    private static func idError(_ providerId: String) -> KeychainError? {
        if providerId.isEmpty { return .emptyProviderId }
        if providerId.count > maxProviderIdChars { return .tooLong }
        return nil
    }

    private static func baseQuery(providerId: String) -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: providerId
        ]
    }

    /// Set (or, for an empty key, delete) a provider's key.
    static func setResult(key: String, providerId: String) -> Result<Void, KeychainError> {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = idError(providerId) { return .failure(error) }
        guard trimmed.count <= maxKeyChars else { return .failure(.tooLong) }
        guard !trimmed.isEmpty else { return deleteResult(providerId: providerId) }
        guard let data = trimmed.data(using: .utf8) else { return .failure(.invalidData) }

        // Replace any existing item: update first, add if absent. This
        // avoids a window where the key is missing between delete+add.
        let query = baseQuery(providerId: providerId)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return .success(()) }
        guard updateStatus == errSecItemNotFound else {
            return .failure(.status(updateStatus))
        }
        var addQuery = query
        for (k, v) in attributes { addQuery[k] = v }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return .success(()) }
        if addStatus == errSecDuplicateItem {
            // Another writer added it between our update and add.
            let retry = SecItemUpdate(query as CFDictionary,
                                      attributes as CFDictionary)
            return retry == errSecSuccess ? .success(()) : .failure(.status(retry))
        }
        return .failure(.status(addStatus))
    }

    /// `.success(nil)` means "no key stored" — distinct from a failure
    /// to read, which callers must not mistake for "no key" (that
    /// mistake is how an edit screen used to delete a real key).
    static func getResult(providerId: String) -> Result<String?, KeychainError> {
        guard !providerId.isEmpty else { return .failure(.emptyProviderId) }
        var query = baseQuery(providerId: providerId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return .success(nil) }
        guard status == errSecSuccess else { return .failure(.status(status)) }
        guard let data = item as? Data,
              let raw = String(data: data, encoding: .utf8) else {
            return .failure(.invalidData)
        }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failure(.invalidData) }
        return .success(key)
    }

    /// Deleting an already-absent item is success: the desired end
    /// state holds. Any other status is a real failure.
    static func deleteResult(providerId: String) -> Result<Void, KeychainError> {
        guard !providerId.isEmpty else { return .failure(.emptyProviderId) }
        let status = SecItemDelete(baseQuery(providerId: providerId) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return .success(())
        }
        return .failure(.status(status))
    }

    /// All provider ids that currently have a stored key. Used to find
    /// orphaned keys (provider deleted/imported away while its key
    /// delete failed) so Settings can offer to clean them up.
    static func allAccountIdsResult() -> Result<[String], KeychainError> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return .success([]) }
        guard status == errSecSuccess else { return .failure(.status(status)) }
        let entries = item as? [[String: Any]] ?? []
        var seen = Set<String>()
        let ids = entries.compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { seen.insert($0).inserted }
        return .success(ids)
    }

    /// Delete every stored key whose provider id is not in `keeping`.
    /// Returns the ids actually deleted plus per-id failures; nothing
    /// is swallowed.
    static func deleteOrphans(keeping: Set<String>)
        -> (deleted: [String], failures: [String]) {
        switch allAccountIdsResult() {
        case .failure(let error):
            return ([], [error.localizedDescription])
        case .success(let ids):
            var deleted: [String] = []
            var failures: [String] = []
            for id in ids where !keeping.contains(id) {
                switch deleteResult(providerId: id) {
                case .success: deleted.append(id)
                case .failure(let error): failures.append("\(id)：\(error.localizedDescription)")
                }
            }
            return (deleted, failures)
        }
    }

    // MARK: - Legacy Bool / Optional wrappers (read-mostly callers)

    @discardableResult
    static func set(key: String, providerId: String) -> Bool {
        if case .success = setResult(key: key, providerId: providerId) { return true }
        return false
    }

    static func get(providerId: String) -> String? {
        if case .success(let key) = getResult(providerId: providerId) { return key }
        return nil
    }

    @discardableResult
    static func delete(providerId: String) -> Bool {
        if case .success = deleteResult(providerId: providerId) { return true }
        return false
    }
}
