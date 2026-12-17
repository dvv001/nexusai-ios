import Foundation

/// Skeleton KeychainStore API, backed by the real engine keychain.
///
/// Full-swap note: the skeleton as supplied used service
/// "com.example.nexusai.apikeys", while build 31 stores the user's
/// keys under "com.nexusai.provider-keys" (EngineKeychain). Using
/// the skeleton service verbatim would have orphaned every key the
/// user already filled in, so this adapter delegates to
/// EngineKeychain (update-then-add, AfterFirstUnlockThisDeviceOnly,
/// empty key deletes). Keys never touch disk outside the Keychain.
enum KeychainStore {
    static func saveAPIKey(_ key: String, for providerID: String) {
        EngineKeychain.set(key: key, providerId: providerID)
    }

    static func loadAPIKey(for providerID: String) -> String {
        EngineKeychain.get(providerId: providerID) ?? ""
    }

    static func deleteAPIKey(for providerID: String) {
        EngineKeychain.delete(providerId: providerID)
    }
}
