import Foundation

/// Skeleton persistence surface, adapted for the full swap.
///
/// The skeleton's own JSON file (nexusai_native_state.json) is NOT
/// used as the primary store: build 31's EngineStore store.json is
/// the single source of truth (atomic write, file protection,
/// corrupt-file parking, read-only protection, caps with truncation
/// reporting, backup import/export). A second state file would
/// diverge and lose the user's existing sessions/providers.
/// This actor therefore only provides backup export encoding and
/// real on-disk size reporting for Settings.
actor PersistenceActor {
    /// Real engine store file (ApplicationSupport/NexusAI/store.json).
    private var engineStoreURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NexusAI", isDirectory: true)
            .appendingPathComponent("store.json")
    }

    func exportJSONData(from state: PersistedState) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(state)
    }

    func storageSizeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(
            atPath: engineStoreURL.path)
        return (attrs?[.size] as? Int64) ?? 0
    }
}
