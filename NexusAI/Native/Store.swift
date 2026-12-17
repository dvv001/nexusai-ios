import Foundation
import Combine
import UIKit

// NexusAI native data layer (build 26).
//
// Persistence: one JSON file, ApplicationSupport/NexusAI/store.json,
// written atomically (temp file + rename via Data.write .atomic) with
// complete-until-first-unlock file protection, excluded from iCloud
// backup. It never contains API keys (Keychain only).
//
// Load safety (build 26):
// - "No file" (first launch) is distinguished from "file exists but
//   cannot be read / is from a newer version / corrupt file cannot be
//   parked". The latter enters read-only protection: defaults are shown
//   in memory, `save` refuses to write, and the state is published
//   (`isReadOnlyProtected` / `storeLoadNotice`) for Settings to show,
//   so a transient read failure can never overwrite real data.
// - A corrupt file is parked as store.corrupt-<stamp>-<UUID>.json and
//   a fresh store is written ONLY if that move succeeded.
//
// Save policy: normalization + encoding + writing all run on a serial
// background queue from a value-type snapshot (no main-thread encode,
// no watchdog risk on force saves). `save(force:)` enqueues immediately
// and returns whether it was accepted; `saveAsync()` awaits the actual
// write result for transactional callers (import, provider edit).
// Caps are applied to the persisted COPY only — live in-memory data is
// never silently mutated by a save; anything dropped/truncated in the
// copy is counted into `truncationNotice` for the UI.
//
// Backup: export contains NO keys and NO attachment files (only
// references); env vars and conversations are plaintext — the UI says
// so before exporting. Import is two-phase: `previewImport` checks
// size, parses + validates off the main thread, and returns counts for
// a confirmation dialog; `applyPreparedImport` then persists first and
// only touches the Keychain after the file is safely on disk, checking
// every Keychain result and rolling memory (and keys) back on failure.

/// One-shot UIApplication background-task assertion, safe to end
/// from any queue exactly once.
private final class BackgroundTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var taskId: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        taskId = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        lock.lock()
        let id = taskId
        taskId = .invalid
        lock.unlock()
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}

@MainActor
final class EngineStore: ObservableObject {
    static let shared = EngineStore()

    @Published var sessions: [EngineSession] = []
    @Published var providers: [ProviderConfig] = []
    @Published var activeProviderId: String = ""
    @Published var soul: String = ""
    @Published var memories: [String] = []
    @Published var envVars: [String: String] = [:]
    @Published var appearance: String = "system" // system | light | dark
    @Published var usage: [UsageDay] = [] // ascending by day
    @Published var logs: [String] = [] // ring buffer, newest last
    /// Last persistence failure, for settings UI to surface. nil = healthy.
    @Published var lastSaveError: String?
    /// True when store.json exists but could not be safely loaded or
    /// parked: all saves are refused until a successful retry.
    @Published var isReadOnlyProtected: Bool = false
    /// Human-readable load status (protection reason, parked corrupt
    /// file, …) for Settings. nil = loaded cleanly.
    @Published var storeLoadNotice: String?
    /// Set when caps dropped/truncated data in the persisted copy.
    @Published var truncationNotice: String?

    // Caps (persisted copy; see header).
    nonisolated private static let maxSessions = 50
    nonisolated private static let maxMessagesPerSession = 200
    nonisolated private static let maxLogs = 200
    nonisolated private static let maxLiveLogs = 1000 // hard memory bound for the live ring
    nonisolated private static let maxLogLineChars = 500
    nonisolated private static let maxUsageDays = 90
    nonisolated private static let maxMemories = 100
    nonisolated private static let maxMemoryChars = 500
    nonisolated private static let maxSoulChars = 4000
    nonisolated private static let maxEnvVars = 100
    nonisolated private static let maxEnvKeyChars = 128
    nonisolated private static let maxEnvValueChars = 8192
    nonisolated private static let maxArgumentsChars = 8192
    nonisolated private static let maxRunningArgumentsChars = 262_144
    nonisolated private static let maxResultPreviewChars = 4000
    nonisolated private static let maxMessageChars = 200_000
    nonisolated private static let maxTitleChars = 500
    nonisolated private static let maxQuoteChars = 4000
    nonisolated private static let maxAttachmentsPerMessage = 50
    nonisolated private static let maxToolCallsPerMessage = 100
    nonisolated static let maxProviders = 100
    nonisolated static let maxImportBytes = 50 * 1024 * 1024
    private static let debounceSeconds: Double = 0.5
    nonisolated private static let supportedStoreVersion = 1
    nonisolated private static let supportedBackupVersion = 28

    private var pendingSave: DispatchWorkItem?
    private let writerQueue = DispatchQueue(label: "com.nexusai.store.writer", qos: .utility)
    private var resignObserver: NSObjectProtocol?

    private init() {
        loadFromDisk(preserveMemoryOnFailure: false)
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.save(force: true)
            }
        }
    }

    // MARK: - File location

    nonisolated private static var storeDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NexusAI", isDirectory: true)
    }

    nonisolated private static var storeFileURL: URL {
        return storeDirectoryURL.appendingPathComponent("store.json")
    }

    /// Keep store.json (and its directory) out of iCloud/device backup:
    /// it holds plaintext conversations and env vars.
    nonisolated static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    // MARK: - Persisted shape

    nonisolated struct PersistedState: Codable, Equatable, Sendable {
        var version: Int = 1
        var sessions: [EngineSession] = []
        var providers: [ProviderConfig] = []
        var activeProviderId: String = ""
        var soul: String = ""
        var memories: [String] = []
        var envVars: [String: String] = [:]
        var appearance: String = "system"
        var usage: [UsageDay] = []
        var logs: [String] = []

        private enum CodingKeys: String, CodingKey {
            case version, sessions, providers, activeProviderId, soul
            case memories, envVars, appearance, usage, logs
        }

        init() {}

        init(sessionsOnly sessions: [EngineSession]) {
            self.sessions = sessions
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            sessions = try c.decodeIfPresent([EngineSession].self, forKey: .sessions) ?? []
            providers = try c.decodeIfPresent([ProviderConfig].self, forKey: .providers) ?? []
            activeProviderId = try c.decodeIfPresent(String.self, forKey: .activeProviderId) ?? ""
            soul = try c.decodeIfPresent(String.self, forKey: .soul) ?? ""
            memories = try c.decodeIfPresent([String].self, forKey: .memories) ?? []
            envVars = try c.decodeIfPresent([String: String].self, forKey: .envVars) ?? [:]
            appearance = try c.decodeIfPresent(String.self, forKey: .appearance) ?? "system"
            usage = try c.decodeIfPresent([UsageDay].self, forKey: .usage) ?? []
            logs = try c.decodeIfPresent([String].self, forKey: .logs) ?? []
        }
    }

    /// What caps removed from a persisted copy, for UI surfacing.
    nonisolated struct TruncationReport: Equatable, Sendable {
        var sessionsDropped = 0
        var messagesDropped = 0
        var memoriesDropped = 0
        var envDropped = 0
        var usageDaysDropped = 0
        var logsDropped = 0
        var providersDropped = 0
        var fieldsTruncated = 0
        var toolArgsStubbed = 0

        var isEmpty: Bool { self == TruncationReport() }

        var summary: String? {
            guard !isEmpty else { return nil }
            var parts: [String] = []
            if sessionsDropped > 0 { parts.append("会话 \(sessionsDropped) 个") }
            if messagesDropped > 0 { parts.append("消息 \(messagesDropped) 条") }
            if memoriesDropped > 0 { parts.append("记忆 \(memoriesDropped) 条") }
            if envDropped > 0 { parts.append("环境变量 \(envDropped) 个") }
            if usageDaysDropped > 0 { parts.append("用量 \(usageDaysDropped) 天") }
            if logsDropped > 0 { parts.append("日志 \(logsDropped) 条") }
            if providersDropped > 0 { parts.append("重复服务商 \(providersDropped) 个") }
            if fieldsTruncated > 0 { parts.append("超长字段截断 \(fieldsTruncated) 处") }
            if toolArgsStubbed > 0 { parts.append("工具参数存根 \(toolArgsStubbed) 处") }
            return "已达保存上限，落盘副本未包含：" + parts.joined(separator: "、")
                + "（内存中的数据未被改动，重启后以落盘副本为准）"
        }
    }

    private func snapshot() -> PersistedState {
        var s = PersistedState()
        s.sessions = sessions
        s.providers = providers
        s.activeProviderId = activeProviderId
        s.soul = soul
        s.memories = memories
        s.envVars = envVars
        s.appearance = appearance
        s.usage = usage
        s.logs = logs
        return s
    }

    private func apply(_ s: PersistedState) {
        sessions = s.sessions
        providers = s.providers
        activeProviderId = s.activeProviderId
        soul = s.soul
        memories = s.memories
        envVars = s.envVars
        appearance = s.appearance
        usage = s.usage
        logs = s.logs
    }

    // MARK: - Load

    /// Retry after read-only protection (e.g. first-unlock race).
    /// Returns true when the store is writable afterwards. A failed
    /// retry keeps current in-memory data untouched.
    @discardableResult
    func retryLoadFromDisk() -> Bool {
        guard isReadOnlyProtected else { return true }
        loadFromDisk(preserveMemoryOnFailure: true)
        return !isReadOnlyProtected
    }

    private func loadFromDisk(preserveMemoryOnFailure: Bool) {
        let url = EngineStore.storeFileURL
        let fm = FileManager.default

        // First launch: genuinely no file. Writable defaults.
        guard fm.fileExists(atPath: url.path) else {
            isReadOnlyProtected = false
            storeLoadNotice = nil
            apply(EngineStore.normalized(PersistedState()))
            recoverSessionsFromSQLiteIfAvailable()
            return
        }

        // File exists but cannot be read (locked, permission, is a
        // directory…): NEVER treat as first launch — that would let
        // the next save overwrite real data with defaults.
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            enterReadOnlyProtection(
                reason: "store.json 存在但读不了（\(error.localizedDescription)）。"
                    + "已进入只读保护：不会保存、不会覆盖原文件。请重启 App 或在设置里重试读取。",
                preserveMemory: preserveMemoryOnFailure)
            return
        }

        do {
            let decoded = try JSONDecoder().decode(PersistedState.self, from: data)
            guard decoded.version >= 0,
                  decoded.version <= EngineStore.supportedStoreVersion else {
                enterReadOnlyProtection(
                    reason: "store.json 是更新版本（v\(decoded.version)）的数据，"
                        + "当前版本不敢覆盖它。已进入只读保护，请升级 App。",
                    preserveMemory: preserveMemoryOnFailure)
                return
            }
            let (state, report) = EngineStore.normalizedWithReport(decoded)
            // Sessions/messages the caps dropped at load are gone
            // from live data too; their inbox files would otherwise
            // orphan forever (only manual storage cleanup found them).
            EngineStore.gcDroppedInboxFiles(from: decoded.sessions,
                                         keeping: state.sessions)
            isReadOnlyProtected = false
            storeLoadNotice = nil
            truncationNotice = report.summary
            apply(state)
            // v2 engine merge: migrate sessions/messages into
            // SQLite (incremental UPSERT). store.json stays the
            // fallback/backup; a SQLite failure loses nothing.
            let migratedSessions = state.sessions
            Task.detached(priority: .utility) {
                try? await SQLiteStore.shared.syncEngineSessions(
                    migratedSessions)
            }
            EngineStore.excludeFromBackup(EngineStore.storeDirectoryURL)
            EngineStore.excludeFromBackup(url)
        } catch {
            // Corrupt: park it under a UUID-unique name and only start
            // fresh (and write) if the move actually succeeded.
            let stamp = Int(Date().timeIntervalSince1970)
            let parked = EngineStore.storeDirectoryURL.appendingPathComponent(
                "store.corrupt-\(stamp)-\(UUID().uuidString).json")
            do {
                try fm.moveItem(at: url, to: parked)
            } catch {
                enterReadOnlyProtection(
                    reason: "store.json 已损坏，且停放备份失败（\(error.localizedDescription)）。"
                        + "已进入只读保护：不会覆盖损坏文件，请先导出/处理该文件。",
                    preserveMemory: preserveMemoryOnFailure)
                return
            }
            isReadOnlyProtected = false
            storeLoadNotice = "store.json 解析失败，原文件已停放为 \(parked.lastPathComponent)，"
                + "当前是全新数据。如需恢复，请处理停放文件。"
            apply(EngineStore.normalized(PersistedState()))
            appendLog("store.json 解析失败，已停放为 \(parked.lastPathComponent) 并重置",
                      persist: false)
            save(force: true)
        }
    }

    /// v2 engine merge fallback: store.json missing (first launch
    /// or parked corrupt file) but SQLite holds migrated sessions —
    /// restore them instead of starting empty.
    private func recoverSessionsFromSQLiteIfAvailable() {
        Task { @MainActor [weak self] in
            guard let self, self.sessions.isEmpty,
                  let recovered = try? await SQLiteStore.shared
                    .fetchEngineSessions(),
                  !recovered.isEmpty else { return }
            self.sessions = EngineStore.normalized(
                PersistedState(sessionsOnly: recovered)).sessions
            self.storeLoadNotice =
                "store.json 不存在，已从 SQLite 恢复 \(recovered.count) 个会话。"
            self.save(force: true)
        }
    }

    private func enterReadOnlyProtection(reason: String, preserveMemory: Bool) {
        isReadOnlyProtected = true
        storeLoadNotice = reason
        lastSaveError = reason
        if !preserveMemory {
            apply(EngineStore.normalized(PersistedState()))
        }
        appendLog("只读保护：\(reason)", persist: false)
    }

    /// Delete inbox files referenced by `old` sessions but by no
    /// session in `keeping`. Used when live data is replaced by a
    /// normalized/imported state. Runs off the main thread; file
    /// removal is best-effort and containment-checked in
    /// AttachProcessor. Pending staged chips use fresh unique
    /// names, so they never share a guestPath with a session ref.
    nonisolated private static func gcDroppedInboxFiles(
        from old: [EngineSession], keeping: [EngineSession]
    ) {
        let keptPaths = Set(keeping.flatMap { $0.messages }
            .flatMap { $0.attachments }.map { $0.guestPath })
        let dropped = old.flatMap { $0.messages }
            .flatMap { $0.attachments }
            .filter { !keptPaths.contains($0.guestPath) }
        guard !dropped.isEmpty else { return }
        Task.detached(priority: .utility) {
            AttachProcessor.removeUnreferencedInboxFiles(
                dropped, keepingGuestPaths: keptPaths)
        }
    }

    // MARK: - Save

    /// Debounced save by default. `force: true` enqueues the write
    /// immediately on the serial writer queue (normalization, encoding
    /// and I/O all off the main thread, protected by a background-task
    /// assertion) instead of blocking the caller. Returns false only
    /// when the write was refused (read-only protection); the actual
    /// write result lands in `lastSaveError` / `truncationNotice`.
    /// Callers that must know the write landed use `saveAsync()`.
    @discardableResult
    func save(force: Bool = false) -> Bool {
        guard !isReadOnlyProtected else {
            lastSaveError = storeLoadNotice ?? "只读保护中，未保存"
            return false
        }
        if force {
            pendingSave?.cancel()
            pendingSave = nil
            enqueueWrite(snapshot(), completion: nil)
            return true
        }
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isReadOnlyProtected else { return }
                self.pendingSave = nil
                self.enqueueWrite(self.snapshot(), completion: nil)
            }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + EngineStore.debounceSeconds, execute: work)
        return true
    }

    /// Enqueue a write of the current state and await its real result.
    func saveAsync() async -> Bool {
        guard !isReadOnlyProtected else {
            lastSaveError = storeLoadNotice ?? "只读保护中，未保存"
            return false
        }
        pendingSave?.cancel()
        pendingSave = nil
        switch await writeStateAsync(snapshot()) {
        case .success: return true
        case .failure: return false
        }
    }

    /// Write an explicit state (import transaction / rollback) and
    /// await the result. Cancels any pending debounced save so an
    /// older snapshot cannot land afterwards.
    private func writeStateAsync(_ state: PersistedState)
        async -> Result<TruncationReport, Error> {
        pendingSave?.cancel()
        pendingSave = nil
        return await withCheckedContinuation { continuation in
            enqueueWrite(state) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private func enqueueWrite(
        _ state: PersistedState,
        completion: (@Sendable (Result<TruncationReport, Error>) -> Void)?
    ) {
        // Keep the write alive across resign/backgrounding.
        let bgTask = BackgroundTaskBox(name: "NexusAIStoreSave")
        writerQueue.async { [weak self] in
            let (persisted, report) = EngineStore.normalizedWithReport(state)
            let result: Result<TruncationReport, Error>
            do {
                try EngineStore.write(persisted)
                // v2 engine merge: mirror sessions/messages into
                // SQLite incrementally. Failure is logged only —
                // store.json already landed and remains fallback.
                let sessionsCopy = persisted.sessions
                Task.detached(priority: .utility) {
                    do {
                        try await SQLiteStore.shared.syncEngineSessions(
                            sessionsCopy)
                    } catch {
                        // SQLite mirror failed; JSON is authoritative.
                    }
                }
                result = .success(report)
            } catch {
                result = .failure(error)
            }
            Task { @MainActor [weak self] in
                if let self = self {
                    switch result {
                    case .success(let report):
                        self.lastSaveError = self.isReadOnlyProtected
                            ? self.storeLoadNotice : nil
                        let notice = report.summary
                        if self.truncationNotice != notice {
                            self.truncationNotice = notice
                        }
                    case .failure(let error):
                        self.lastSaveError = error.localizedDescription
                        self.appendLog("保存失败：\(error.localizedDescription)",
                                       persist: false)
                    }
                }
                completion?(result)
                bgTask.end()
            }
        }
    }

    /// Encode + atomic write. Runs on the writer queue; `state` is a
    /// value-type snapshot, so no main-actor state is touched here.
    nonisolated private static func write(_ state: PersistedState) throws {
        try FileManager.default.createDirectory(
            at: storeDirectoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try data.write(
            to: storeFileURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        excludeFromBackup(storeDirectoryURL)
        excludeFromBackup(storeFileURL)
    }

    // MARK: - Normalization / caps (persisted copy only)

    nonisolated private static func normalized(_ input: PersistedState) -> PersistedState {
        return normalizedWithReport(input).0
    }

    /// Returns a capped copy plus a count of everything removed.
    /// The input (live data) is never mutated.
    nonisolated private static func normalizedWithReport(
        _ input: PersistedState
    ) -> (PersistedState, TruncationReport) {
        var s = input
        var report = TruncationReport()

        func clip(_ value: String, _ limit: Int) -> String {
            guard value.count > limit else { return value }
            report.fieldsTruncated += 1
            return String(value.prefix(limit))
        }

        // Providers: dedupe ids, guarantee at least the legacy default,
        // guarantee a valid active id, cap field lengths.
        var seenProviderIds = Set<String>()
        let providerCountBefore = s.providers.count
        s.providers = s.providers.filter { p in
            guard !p.id.isEmpty, p.id.count <= 200,
                  !seenProviderIds.contains(p.id) else { return false }
            seenProviderIds.insert(p.id)
            return true
        }
        if s.providers.count > maxProviders {
            var kept = Array(s.providers.prefix(maxProviders))
            if let active = s.providers.first(where: { $0.id == s.activeProviderId }),
               !kept.contains(where: { $0.id == active.id }) {
                kept[kept.count - 1] = active
            }
            s.providers = kept
        }
        report.providersDropped = providerCountBefore - s.providers.count
        if s.providers.isEmpty {
            s.providers = [ProviderConfig(
                name: "DeepSeek 官方",
                baseURL: "https://api.deepseek.com/v1/chat/completions",
                model: "deepseek-chat",
                kind: "openai",
                streaming: true)]
        }
        for i in s.providers.indices {
            if s.providers[i].kind != "anthropic" { s.providers[i].kind = "openai" }
            s.providers[i].name = clip(s.providers[i].name, 200)
            s.providers[i].baseURL = clip(s.providers[i].baseURL, 2000)
            s.providers[i].model = clip(s.providers[i].model, 500)
            if s.providers[i].name.trimmingCharacters(in: .whitespaces).isEmpty {
                s.providers[i].name = "未命名服务商"
            }
        }
        if !s.providers.contains(where: { $0.id == s.activeProviderId }) {
            s.activeProviderId = s.providers[0].id
        }

        // Sessions: clip ids BEFORE dedupe (two ids differing only
        // past char 200 must not clip into duplicates afterwards),
        // clamp timestamps (direct mutation bypasses Models init),
        // dedupe, newest first, cap count and per-session size.
        for i in s.sessions.indices {
            if s.sessions[i].id.count > 200 {
                s.sessions[i].id = String(s.sessions[i].id.prefix(200))
                report.fieldsTruncated += 1
            }
            s.sessions[i].createdAt = EngineSession.clampMs(s.sessions[i].createdAt)
            s.sessions[i].updatedAt = EngineSession.clampMs(s.sessions[i].updatedAt)
        }
        var seenSessionIds = Set<String>()
        let sessionCountBefore = s.sessions.count
        s.sessions = s.sessions.filter { sess in
            guard !sess.id.isEmpty, !seenSessionIds.contains(sess.id) else { return false }
            seenSessionIds.insert(sess.id)
            return true
        }
        report.sessionsDropped += sessionCountBefore - s.sessions.count
        s.sessions.sort { $0.updatedAt > $1.updatedAt }
        if s.sessions.count > maxSessions {
            report.sessionsDropped += s.sessions.count - maxSessions
            s.sessions = Array(s.sessions.prefix(maxSessions))
        }
        for i in s.sessions.indices {
            s.sessions[i].title = clip(s.sessions[i].title, maxTitleChars)
            let capped = cappedMessages(s.sessions[i].messages)
            s.sessions[i].messages = capped.messages
            report.messagesDropped += capped.dropped
            report.fieldsTruncated += capped.fieldsTruncated
            report.toolArgsStubbed += capped.stubbed
        }

        s.soul = clip(s.soul, maxSoulChars)
        let memoriesBefore = s.memories.count
        s.memories = Array(s.memories
            .map { clip($0, maxMemoryChars) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(maxMemories))
        report.memoriesDropped = memoriesBefore - s.memories.count

        let envResult = validEnvCounted(s.envVars)
        s.envVars = envResult.env
        report.envDropped = envResult.dropped
        report.fieldsTruncated += envResult.truncatedValues

        if !["system", "light", "dark"].contains(s.appearance) { s.appearance = "system" }
        let usageResult = cappedUsage(s.usage)
        s.usage = usageResult.days
        report.usageDaysDropped = usageResult.dropped
        if s.logs.count > maxLogs {
            report.logsDropped = s.logs.count - maxLogs
            s.logs = Array(s.logs.suffix(maxLogs))
        }
        s.logs = s.logs.map { clip($0, maxLogLineChars) }
        return (s, report)
    }

    nonisolated private static func cappedMessages(_ messages: [EngineMessage])
        -> (messages: [EngineMessage], dropped: Int, fieldsTruncated: Int, stubbed: Int) {
        var out = messages
        var dropped = 0
        var fieldsTruncated = 0
        var stubbed = 0
        // Clip ids first, then dedupe: clipping after dedupe could
        // manufacture duplicate ids out of distinct long ones.
        for i in out.indices where out[i].id.count > 200 {
            out[i].id = String(out[i].id.prefix(200))
            fieldsTruncated += 1
        }
        // Duplicate message ids break identity-based UI and the
        // agent's merge-by-id; keep the first occurrence.
        var seenMessageIds = Set<String>()
        let beforeDedupe = out.count
        out = out.filter { seenMessageIds.insert($0.id).inserted }
        dropped += beforeDedupe - out.count
        if out.count > maxMessagesPerSession {
            dropped += out.count - maxMessagesPerSession
            out = Array(out.suffix(maxMessagesPerSession))
            // A slice can start mid tool-exchange; leading tool results
            // would be orphans for the next API request, drop them.
            while let first = out.first, first.role == "tool" {
                out.removeFirst()
                dropped += 1
            }
        }
        var droppedRecordIds = Set<String>()
        for i in out.indices {
            // Role whitelist (direct mutation bypasses Models):
            // a persisted "system" role must never survive to disk.
            let role = EngineMessage.normalizedRole(out[i].role)
            if role != out[i].role {
                out[i].role = role
                fieldsTruncated += 1
            }
            out[i].createdAt = EngineSession.clampMs(out[i].createdAt)
            if let callId = out[i].toolCallId, callId.count > 200 {
                out[i].toolCallId = String(callId.prefix(200))
                fieldsTruncated += 1
            }
            if let toolName = out[i].toolName, toolName.count > 500 {
                out[i].toolName = String(toolName.prefix(500))
                fieldsTruncated += 1
            }
            if out[i].text.count > maxMessageChars {
                out[i].text = String(out[i].text.prefix(maxMessageChars))
                fieldsTruncated += 1
            }
            if let quote = out[i].quoteText, quote.count > maxQuoteChars {
                out[i].quoteText = String(quote.prefix(maxQuoteChars))
                fieldsTruncated += 1
            }
            if let reaction = out[i].reaction, reaction.count > 16 {
                out[i].reaction = String(reaction.prefix(16))
                fieldsTruncated += 1
            }
            // Attachment ids are Identifiable in the UI; duplicates
            // (or ids that clip into duplicates) break row identity.
            var seenAttachmentIds = Set<String>()
            let attachmentsBefore = out[i].attachments.count
            out[i].attachments = out[i].attachments.filter { ref in
                seenAttachmentIds.insert(String(ref.id.prefix(200))).inserted
            }
            fieldsTruncated += attachmentsBefore - out[i].attachments.count
            if out[i].attachments.count > maxAttachmentsPerMessage {
                fieldsTruncated += out[i].attachments.count - maxAttachmentsPerMessage
                out[i].attachments = Array(out[i].attachments.prefix(maxAttachmentsPerMessage))
            }
            for j in out[i].attachments.indices {
                if out[i].attachments[j].id.count > 200 {
                    out[i].attachments[j].id =
                        String(out[i].attachments[j].id.prefix(200))
                    fieldsTruncated += 1
                }
                if out[i].attachments[j].name.count > 500 {
                    out[i].attachments[j].name =
                        String(out[i].attachments[j].name.prefix(500))
                    fieldsTruncated += 1
                }
                if out[i].attachments[j].guestPath.count > 2000 {
                    out[i].attachments[j].guestPath =
                        String(out[i].attachments[j].guestPath.prefix(2000))
                    fieldsTruncated += 1
                }
                out[i].attachments[j].sizeBytes =
                    min(max(0, out[i].attachments[j].sizeBytes), 2_000_000_000)
                if !["image", "video", "file"].contains(out[i].attachments[j].kind) {
                    out[i].attachments[j].kind = "file"
                }
            }
            var seenRecordIds = Set<String>()
            let recordsBefore = out[i].toolCalls.count
            out[i].toolCalls = out[i].toolCalls.filter { record in
                seenRecordIds.insert(String(record.id.prefix(200))).inserted
            }
            fieldsTruncated += recordsBefore - out[i].toolCalls.count
            if out[i].toolCalls.count > maxToolCallsPerMessage {
                fieldsTruncated += out[i].toolCalls.count - maxToolCallsPerMessage
                // Records dropped by the cap orphan their tool
                // results; collect the ids so those messages are
                // dropped below instead of persisting orphans.
                for record in out[i].toolCalls.dropFirst(maxToolCallsPerMessage) {
                    droppedRecordIds.insert(String(record.id.prefix(200)))
                }
                out[i].toolCalls = Array(out[i].toolCalls.prefix(maxToolCallsPerMessage))
            }
            for j in out[i].toolCalls.indices {
                var record = out[i].toolCalls[j]
                let status = ToolCallRecord.normalizedStatus(record.status)
                if status != record.status {
                    record.status = status
                    fieldsTruncated += 1
                }
                if record.id.count > 200 {
                    record.id = String(record.id.prefix(200))
                    fieldsTruncated += 1
                }
                let argsLimit = record.status == "running"
                    ? maxRunningArgumentsChars : maxArgumentsChars
                if record.argumentsJSON.count > argsLimit {
                    record.argumentsJSON =
                        "{\"_stubbed\":true,\"originalChars\":\(record.argumentsJSON.count)}"
                    stubbed += 1
                }
                if let preview = record.resultPreview,
                   preview.count > maxResultPreviewChars {
                    record.resultPreview = String(preview.prefix(maxResultPreviewChars))
                    fieldsTruncated += 1
                }
                if record.name.count > 500 {
                    record.name = String(record.name.prefix(500))
                    fieldsTruncated += 1
                }
                if record.title.count > 500 {
                    record.title = String(record.title.prefix(500))
                    fieldsTruncated += 1
                }
                // Thought signatures are a few KB; an absurd one
                // is dropped whole (truncating would corrupt it).
                if let signature = record.thoughtSignature,
                   signature.count > 65_536 {
                    record.thoughtSignature = nil
                    fieldsTruncated += 1
                }
                out[i].toolCalls[j] = record
            }
        }
        if !droppedRecordIds.isEmpty {
            let beforeOrphans = out.count
            out = out.filter { message in
                message.role != "tool"
                    || !droppedRecordIds.contains(
                        String((message.toolCallId ?? "").prefix(200)))
            }
            dropped += beforeOrphans - out.count
        }
        return (out, dropped, fieldsTruncated, stubbed)
    }

    nonisolated private static func cappedUsage(_ days: [UsageDay])
        -> (days: [UsageDay], dropped: Int) {
        var byDay: [String: UsageDay] = [:]
        var invalid = 0
        for var d in days {
            guard isValidDayKey(d.day) else { invalid += 1; continue }
            d.promptTokens = UsageDay.clampTokens(d.promptTokens)
            d.completionTokens = UsageDay.clampTokens(d.completionTokens)
            var clippedModel: [String: Int] = [:]
            for (model, n) in d.byModel where n > 0 {
                let key = String(model.prefix(500))
                clippedModel[key] = UsageDay.saturatingAdd(
                    clippedModel[key] ?? 0, n)
            }
            if clippedModel.count > 100 {
                clippedModel = Dictionary(uniqueKeysWithValues:
                    clippedModel.sorted { $0.value > $1.value }.prefix(100)
                        .map { ($0.key, $0.value) })
            }
            d.byModel = clippedModel
            if var existing = byDay[d.day] {
                existing.promptTokens = UsageDay.saturatingAdd(
                    existing.promptTokens, d.promptTokens)
                existing.completionTokens = UsageDay.saturatingAdd(
                    existing.completionTokens, d.completionTokens)
                for (model, n) in d.byModel {
                    existing.byModel[model] = UsageDay.saturatingAdd(
                        existing.byModel[model] ?? 0, n)
                }
                byDay[d.day] = existing
            } else {
                byDay[d.day] = d
            }
        }
        // Merging duplicate days can push byModel back over cap.
        for day in byDay.keys {
            if var entry = byDay[day], entry.byModel.count > 100 {
                entry.byModel = Dictionary(uniqueKeysWithValues:
                    entry.byModel.sorted { $0.value > $1.value }.prefix(100)
                        .map { ($0.key, $0.value) })
                byDay[day] = entry
            }
        }
        let sorted = byDay.values.sorted { $0.day < $1.day }
        let kept = Array(sorted.suffix(maxUsageDays))
        return (kept, invalid + (sorted.count - kept.count))
    }

    nonisolated private static func isValidDayKey(_ day: String) -> Bool {
        // "yyyy-MM-dd" with plausible month/day ranges.
        let parts = day.split(separator: "-")
        guard parts.count == 3, parts[0].count == 4,
              let month = Int(parts[1]), (1...12).contains(month),
              let dom = Int(parts[2]), (1...31).contains(dom),
              Int(parts[0]) != nil else { return false }
        return true
    }

    nonisolated static func validEnv(_ env: [String: String]) -> [String: String] {
        // Truncate like the persisted copy: an over-long live value
        // (editor only warns) must not be injected whole into every
        // shell/PTY command prefix.
        return validEnvCounted(env, truncateValues: true).env
    }

    nonisolated private static func validEnvCounted(
        _ env: [String: String], truncateValues: Bool = true
    ) -> (env: [String: String], dropped: Int, truncatedValues: Int) {
        var out: [String: String] = [:]
        var truncatedValues = 0
        for key in env.keys.sorted() {
            guard out.count < maxEnvVars, key.count <= maxEnvKeyChars,
                  isValidEnvName(key), let value = env[key] else { continue }
            if truncateValues, value.count > maxEnvValueChars {
                out[key] = String(value.prefix(maxEnvValueChars))
                truncatedValues += 1
            } else {
                out[key] = value
            }
        }
        return (out, env.count - out.count, truncatedValues)
    }

    nonisolated private static func isValidEnvName(_ name: String) -> Bool {
        // ^[A-Za-z_][A-Za-z0-9_]*$ without regex (legacy ENV_NAME_RE).
        guard let first = name.first,
              first == "_" || (first.isLetter && first.isASCII) else { return false }
        return name.allSatisfy { ch in
            ch == "_" || (ch.isASCII && (ch.isLetter || ch.isNumber))
        }
    }

    // MARK: - Sessions

    func session(id: String) -> EngineSession? {
        return sessions.first { $0.id == id }
    }

    func upsertSession(_ s: EngineSession) {
        // Live data is not capped here; caps apply to the persisted
        // copy and are reported via truncationNotice (build 26).
        if let idx = sessions.firstIndex(where: { $0.id == s.id }) {
            sessions[idx] = s
        } else {
            sessions.insert(s, at: 0)
        }
        sessions.sort { $0.updatedAt > $1.updatedAt }
        save()
    }

    /// Returns the deleted session's attachment refs so the caller
    /// can GC inbox files no remaining session references.
    @discardableResult
    func deleteSession(id: String) -> [AttachmentRef] {
        guard !isReadOnlyProtected else {
            lastSaveError = storeLoadNotice ?? "只读保护中，未删除会话"
            return []
        }
        let refs = sessions.first { $0.id == id }?
            .messages.flatMap { $0.attachments } ?? []
        sessions.removeAll { $0.id == id }
        save(force: true)
        return refs
    }

    /// Pin / unpin an emoji reaction on one message (build 25).
    /// Tapping the same emoji again clears it.
    func toggleReaction(sessionId: String, messageId: String,
                        emoji: String) {
        guard let si = sessions.firstIndex(where: { $0.id == sessionId }),
              let mi = sessions[si].messages
                .firstIndex(where: { $0.id == messageId }) else { return }
        sessions[si].messages[mi].reaction =
            sessions[si].messages[mi].reaction == emoji ? nil : emoji
        save()
    }

    /// Delete one message, keeping tool call/result pairs consistent:
    /// deleting an assistant message also drops its tool results;
    /// deleting a tool result strips the call record from its
    /// assistant message, so history never carries an orphan either
    /// way (which the model APIs reject).
    /// Returns attachment refs of every message removed (including
    /// cascaded tool results) for caller-side inbox GC.
    @discardableResult
    func deleteMessage(sessionId: String, messageId: String) -> [AttachmentRef] {
        guard !isReadOnlyProtected else {
            lastSaveError = storeLoadNotice ?? "只读保护中，未删除消息"
            return []
        }
        guard let si = sessions.firstIndex(where: { $0.id == sessionId }),
              let target = sessions[si].messages
                .first(where: { $0.id == messageId }) else { return [] }
        var messages = sessions[si].messages
        if target.role == "assistant", !target.toolCalls.isEmpty {
            let callIds = Set(target.toolCalls.map { $0.id })
            messages.removeAll {
                $0.role == "tool"
                    && callIds.contains($0.toolCallId ?? "")
            }
        }
        if target.role == "tool", let callId = target.toolCallId {
            for i in messages.indices where messages[i].role == "assistant" {
                messages[i].toolCalls.removeAll { $0.id == callId }
            }
        }
        messages.removeAll { $0.id == messageId }
        let remainingIds = Set(messages.map { $0.id })
        let removedRefs = sessions[si].messages
            .filter { !remainingIds.contains($0.id) }
            .flatMap { $0.attachments }
        sessions[si].messages = messages
        sessions[si].updatedAt = EngineSession.nowMs()
        save(force: true)
        return removedRefs
    }

    // MARK: - Providers

    func activeProvider() -> ProviderConfig? {
        return providers.first { $0.id == activeProviderId } ?? providers.first
    }

    /// Remove a provider transactionally: persist the removal first,
    /// then delete its Keychain key. Returns false (and records the
    /// reason) if either step fails; a failed key delete leaves an
    /// orphan that Settings' cleanup entry can remove later.
    @discardableResult
    func deleteProvider(id: String) async -> Bool {
        guard providers.contains(where: { $0.id == id }) else {
            lastSaveError = "服务商不存在，未删除"
            return false
        }
        guard providers.count > 1 else {
            lastSaveError = "至少保留一个服务商，未删除"
            return false
        }
        let previousProviders = providers
        let previousActive = activeProviderId
        providers.removeAll { $0.id == id }
        if activeProviderId == id {
            activeProviderId = providers.first?.id ?? ""
        }
        let expectedProviders = providers
        let expectedActive = activeProviderId
        guard await saveAsync() else {
            // Roll back only if nothing else changed providers
            // while the write was in flight.
            if providers == expectedProviders,
               activeProviderId == expectedActive {
                providers = previousProviders
                activeProviderId = previousActive
            }
            return false
        }
        switch EngineKeychain.deleteResult(providerId: id) {
        case .success:
            return true
        case .failure(let error):
            lastSaveError = "服务商已删除，但钥匙串 Key 删除失败："
                + "\(error.localizedDescription)。可在备份页清理钥匙串残留。"
            appendLog("删除服务商后 Key 删除失败：\(error.localizedDescription)",
                      persist: false)
            return false
        }
    }

    // MARK: - Usage

    func addUsage(model: String, prompt: Int, completion: Int) {
        // Clamp per-call inputs and saturate sums: a buggy/hostile
        // usage payload must never trap on overflow.
        let p = min(max(0, prompt), 100_000_000)
        let c = min(max(0, completion), 100_000_000)
        guard p + c > 0 else { return }
        let trimmed = model.trimmingCharacters(in: .whitespaces)
        let name = trimmed.isEmpty ? "未知模型" : String(trimmed.prefix(500))
        let day = EngineStore.todayKey()
        if let idx = usage.firstIndex(where: { $0.day == day }) {
            usage[idx].promptTokens = UsageDay.saturatingAdd(usage[idx].promptTokens, p)
            usage[idx].completionTokens =
                UsageDay.saturatingAdd(usage[idx].completionTokens, c)
            usage[idx].byModel[name] = UsageDay.saturatingAdd(
                usage[idx].byModel[name] ?? 0, p + c)
        } else {
            usage.append(UsageDay(day: day, promptTokens: p, completionTokens: c,
                                  byModel: [name: p + c]))
        }
        // Day-count cap applies to the persisted copy only.
        save()
    }

    func clearUsage() {
        guard !isReadOnlyProtected else {
            lastSaveError = storeLoadNotice ?? "只读保护中，未清空用量"
            return
        }
        usage = []
        save(force: true)
    }

    nonisolated private static func todayKey() -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d",
                      comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    // MARK: - Logs

    func log(_ s: String) {
        appendLog(s, persist: true)
    }

    func clearLogs() {
        guard !isReadOnlyProtected else {
            lastSaveError = storeLoadNotice ?? "只读保护中，未清空日志"
            return
        }
        logs = []
        save(force: true)
    }

    private static let logFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private func appendLog(_ s: String, persist: Bool) {
        let line = EngineStore.logFormatter.string(from: Date()) + " " + s
        logs.append(String(line.prefix(EngineStore.maxLogLineChars)))
        // Live ring has a hard memory bound; the tighter persisted
        // cap (200) is applied to the copy and reported.
        if logs.count > EngineStore.maxLiveLogs {
            logs = Array(logs.suffix(EngineStore.maxLiveLogs))
        }
        if persist { save() }
    }

    // MARK: - Env

    /// "export K='v' K2='v2'; " prefix for shell execution, or "".
    /// Values are single-quote escaped; names were validated on save.
    func envPrefix() -> String {
        let env = EngineStore.validEnv(envVars)
        guard !env.isEmpty else { return "" }
        let parts = env.keys.sorted().map { key -> String in
            let value = env[key] ?? ""
            let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
            return "\(key)='\(escaped)'"
        }
        return "export " + parts.joined(separator: " ") + "; "
    }
}

// MARK: - Backup export / import (native + legacy WebApp)

extension EngineStore {
    nonisolated enum BackupError: Error, LocalizedError {
        case tooLarge
        case notJSON
        case notNexusAIBackup
        case unrecognized
        case invalidField(String)
        case unsupportedVersion(String)
        case exportFailed(String)
        case saveFailed(String)
        case keychainFailed(String)

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "备份文件过大（上限 50 MB），未读取"
            case .notJSON: return "不是有效的 JSON 文件"
            case .notNexusAIBackup: return "不是 NexusAI 备份文件"
            case .unrecognized: return "备份里没有可识别的数据"
            case .invalidField(let detail): return "备份字段校验失败：\(detail)"
            case .unsupportedVersion(let detail): return "备份版本不支持：\(detail)"
            case .exportFailed(let detail): return "导出失败：\(detail)"
            case .saveFailed(let detail):
                return "导入未完成，已回滚：落盘失败（\(detail)）"
            case .keychainFailed(let detail):
                return "导入未完成，已回滚：钥匙串操作失败（\(detail)）"
            }
        }
    }

    /// Counts/warnings shown in the import confirmation dialog.
    nonisolated struct ImportPreview: Equatable, Sendable {
        var formatLabel: String
        var providerCount: Int
        var sessionCount: Int
        var messageCount: Int
        var memoryCount: Int
        var envCount: Int
        var usageDayCount: Int
        var logCount: Int
        var keyWriteCount: Int
        var keyDeleteCount: Int
        var replacedFields: [String]
        var clearedFields: [String]
        var warnings: [String]

        var summaryLines: [String] {
            var lines = [
                "格式：\(formatLabel)",
                "服务商 \(providerCount) 个 · 会话 \(sessionCount) 个（消息 \(messageCount) 条）",
                "记忆 \(memoryCount) 条 · 环境变量 \(envCount) 个 · 用量 \(usageDayCount) 天 · 日志 \(logCount) 条",
                "将覆盖：\(replacedFields.isEmpty ? "无" : replacedFields.joined(separator: "、"))"
            ]
            if !clearedFields.isEmpty {
                lines.append("注意：以下将被清空：\(clearedFields.joined(separator: "、"))")
            }
            if keyWriteCount > 0 || keyDeleteCount > 0 {
                lines.append("钥匙串：写入 Key \(keyWriteCount) 个，删除 Key \(keyDeleteCount) 个")
            }
            lines.append(contentsOf: warnings)
            return lines
        }
    }

    nonisolated struct KeyAction: Sendable {
        var providerId: String
        var key: String? // nil = explicitly empty in backup -> delete
    }

    /// A parsed+validated import awaiting user confirmation. The
    /// payload is fileprivate: Settings can hold and hand it back,
    /// but cannot inspect or mutate it (it may contain legacy keys).
    nonisolated struct PreparedImport: Identifiable, Sendable {
        let id = UUID()
        let preview: ImportPreview
        /// State the preview was computed against; applying after
        /// the live data moved on would silently clobber the newer
        /// data with a merge based on this stale snapshot.
        fileprivate var baseState: PersistedState
        fileprivate var nextState: PersistedState
        fileprivate var keyActions: [KeyAction]
        fileprivate var replacedProviderIds: Set<String>?
    }

    /// Native backup shape. Providers carry no key field, so an export
    /// structurally cannot contain an API key. Attachment *files* are
    /// not included either — only their references inside messages.
    nonisolated private struct BackupFile: Codable {
        struct ProviderList: Codable {
            var list: [ProviderConfig]
            var activeId: String
        }
        var app: String = "NexusAI"
        var version: Int = 28
        var format: String = "native"
        var exportedAt: String
        var attachmentsIncluded: Bool = false
        var note: String = "不含 API Key，不含附件文件本身；"
            + "环境变量与对话为明文，请妥善保管此文件。"
        var providers: ProviderList
        var sessions: [EngineSession]
        var memory: [String]
        var soul: String
        var env: [String: String]
        var appearance: String
        var usage: [UsageDay]
        var logs: [String]
    }

    /// Synchronous export. Throws on encode failure instead of
    /// returning empty data that looks like success (build 26).
    func exportBackupData() throws -> Data {
        let (state, report) = EngineStore.normalizedWithReport(snapshot())
        truncationNotice = report.summary
        return try EngineStore.encodeBackup(state)
    }

    /// Export with normalization+encoding off the main thread.
    func exportBackupDataAsync() async throws -> Data {
        let current = snapshot()
        let (data, report) = try await Task.detached(priority: .userInitiated) {
            let (state, report) = EngineStore.normalizedWithReport(current)
            return (try EngineStore.encodeBackup(state), report)
        }.value
        truncationNotice = report.summary
        return data
    }

    nonisolated private static func encodeBackup(_ state: PersistedState) throws -> Data {
        let formatter = ISO8601DateFormatter()
        let backup = BackupFile(
            exportedAt: formatter.string(from: Date()),
            providers: BackupFile.ProviderList(list: state.providers,
                                               activeId: state.activeProviderId),
            sessions: state.sessions,
            memory: state.memories,
            soul: state.soul,
            env: state.envVars,
            appearance: state.appearance,
            usage: state.usage,
            logs: state.logs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(backup)
            guard !data.isEmpty else { throw BackupError.exportFailed("编码结果为空") }
            return data
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.exportFailed(error.localizedDescription)
        }
    }

    // MARK: Import phase 1 — size check, background parse + validate

    /// Parse and validate a backup WITHOUT applying it. Size is
    /// checked before parsing; parsing runs off the main thread.
    /// The caller shows `preview` and only then calls
    /// `applyPreparedImport`.
    func previewImport(data: Data) async throws -> PreparedImport {
        guard data.count <= EngineStore.maxImportBytes else { throw BackupError.tooLarge }
        let current = snapshot()
        return try await Task.detached(priority: .userInitiated) {
            try EngineStore.parseBackup(data: data, current: current)
        }.value
    }

    // MARK: Import phase 2 — persist first, then Keychain, roll back on failure

    func applyPreparedImport(_ prepared: PreparedImport) async throws {
        guard !isReadOnlyProtected else {
            throw BackupError.saveFailed(storeLoadNotice ?? "只读保护中")
        }
        // Logs are excluded: routine log lines landing while the
        // confirmation sheet is up must not block the import, but
        // any real data change invalidates the previewed merge.
        var comparableNow = snapshot()
        var comparableBase = prepared.baseState
        comparableNow.logs = []
        comparableBase.logs = []
        guard comparableNow == comparableBase else {
            throw BackupError.saveFailed(
                "预览后数据又有改动（可能有对话在运行），为避免覆盖新数据未导入，请重新选择备份文件")
        }
        let previous = snapshot()
        let next = prepared.nextState
        let oldProviderIds = Set(providers.map { $0.id })
        let removedProviderIds = prepared.replacedProviderIds.map {
            oldProviderIds.subtracting($0)
        } ?? []

        // 1) Apply in memory and persist. Keychain untouched so far,
        //    so a disk failure rolls back cleanly with no secret churn.
        apply(next)
        switch await writeStateAsync(next) {
        case .success:
            break
        case .failure(let error):
            if snapshot() == next { apply(previous) }
            throw BackupError.saveFailed(error.localizedDescription)
        }

        // 2) Keychain phase, every result checked. Capture prior keys
        //    first so a partial failure can restore them.
        let affectedIds = removedProviderIds.union(prepared.keyActions.map { $0.providerId })
        var priorKeys: [String: String?] = [:]
        var priorReadFailures: [String] = []
        for id in affectedIds {
            switch EngineKeychain.getResult(providerId: id) {
            case .success(let key): priorKeys[id] = .some(key)
            case .failure(let error):
                priorReadFailures.append("\(id)：\(error.localizedDescription)")
            }
        }

        if !priorReadFailures.isEmpty {
            // Without the prior values a partial failure could not
            // be rolled back, so do not touch the Keychain at all.
            var notes = ["导入前读取原 Key 失败："
                + priorReadFailures.joined(separator: "；")]
            if snapshot() == next {
                apply(previous)
                if case .failure(let error) = await writeStateAsync(previous) {
                    notes.append("回滚落盘也失败：\(error.localizedDescription)")
                }
            } else {
                notes.append("导入期间数据又有改动，未覆盖新改动，请手动核对")
            }
            throw BackupError.keychainFailed(notes.joined(separator: "；"))
        }

        var failures: [String] = []
        var changedIds: [String] = []
        for removedId in removedProviderIds.sorted() {
            switch EngineKeychain.deleteResult(providerId: removedId) {
            case .success: changedIds.append(removedId)
            case .failure(let error):
                failures.append("删除被移除服务商的 Key 失败：\(error.localizedDescription)")
            }
        }
        for action in prepared.keyActions {
            let result: Result<Void, EngineKeychain.KeychainError>
            if let key = action.key {
                result = EngineKeychain.setResult(key: key, providerId: action.providerId)
            } else {
                result = EngineKeychain.deleteResult(providerId: action.providerId)
            }
            switch result {
            case .success: changedIds.append(action.providerId)
            case .failure(let error):
                failures.append("写入/删除 Key 失败：\(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            // Roll back memory + disk, then best-effort restore keys
            // that were already changed. Report everything.
            var notes = failures
            if snapshot() == next {
                apply(previous)
                if case .failure(let error) = await writeStateAsync(previous) {
                    notes.append("回滚落盘也失败：\(error.localizedDescription)")
                }
            } else {
                notes.append("导入期间数据又有改动，未覆盖新改动，请手动核对")
            }
            for id in Array(Set(changedIds)).sorted() {
                guard let prior = priorKeys[id] else {
                    notes.append("无法恢复 \(id) 的原 Key（导入前读取失败）")
                    continue
                }
                let restore: Result<Void, EngineKeychain.KeychainError>
                if let priorKey = prior {
                    restore = EngineKeychain.setResult(key: priorKey, providerId: id)
                } else {
                    restore = EngineKeychain.deleteResult(providerId: id)
                }
                if case .failure(let error) = restore {
                    notes.append("恢复原 Key 失败：\(error.localizedDescription)")
                }
            }
            throw BackupError.keychainFailed(notes.joined(separator: "；"))
        }

        // Sessions the import replaced may have owned inbox files;
        // GC those no imported session references.
        EngineStore.gcDroppedInboxFiles(from: previous.sessions,
                                     keeping: next.sessions)
        appendLog("导入备份（服务商 \(providers.count) 个，会话 \(sessions.count) 个）",
                  persist: false)
        save(force: true) // persist the import log line
    }

    // MARK: Parsing + validation (off main thread)

    /// Accepts a native export and a legacy WebApp backup. Parsing is
    /// done with JSONSerialization (not Codable) because the two
    /// formats differ in field names and shapes — but field *types*
    /// are validated strictly (build 26): a present field with the
    /// wrong type is an error naming the field, not a silent skip.
    /// Fields absent from the backup keep current values; present
    /// fields replace (and the preview says which, incl. clears).
    nonisolated private static func parseBackup(
        data: Data, current: PersistedState
    ) throws -> PreparedImport {
        guard data.count <= maxImportBytes else { throw BackupError.tooLarge }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw BackupError.notJSON
        }
        guard let root = parsed as? [String: Any] else { throw BackupError.notJSON }

        // JSON null means "absent" (legacy backups write e.g.
        // activeId: null), not a wrong-typed field.
        func present(_ key: String) -> Any? {
            guard let value = root[key], !(value is NSNull) else { return nil }
            return value
        }

        if let rawApp = present("app") {
            guard let app = rawApp as? String else {
                throw BackupError.invalidField("app 应为字符串")
            }
            guard app == "NexusAI" else { throw BackupError.notNexusAIBackup }
        }

        // version / format validation.
        var formatLabel = "旧版（Web 版）备份"
        var isNative = false
        if let rawFormat = present("format") {
            guard let format = rawFormat as? String else {
                throw BackupError.invalidField("format 应为字符串")
            }
            switch format {
            case "native":
                isNative = true
                formatLabel = "原生备份"
            case "legacy":
                formatLabel = "旧版（Web 版）备份"
            default:
                throw BackupError.unsupportedVersion("未知 format「\(format)」")
            }
        }
        if let rawVersion = present("version") {
            // Native backups write a numeric version; legacy ones may
            // carry it as a string, accept both there.
            let version = strictInt(rawVersion)
                ?? (isNative ? nil : (rawVersion as? String).flatMap { Int($0) })
            guard let version = version else {
                throw BackupError.invalidField("version 应为整数")
            }
            if isNative {
                guard version >= 1, version <= supportedBackupVersion else {
                    throw BackupError.unsupportedVersion(
                        "原生备份 v\(version)，当前最高支持 v\(supportedBackupVersion)，请升级 App")
                }
                formatLabel = "原生备份 v\(version)"
            } else {
                guard version >= 0 else {
                    throw BackupError.invalidField("version 不能为负数")
                }
            }
        } else if isNative {
            throw BackupError.invalidField("原生备份缺少 version")
        }
        if let rawExported = present("exportedAt"), !(rawExported is String) {
            throw BackupError.invalidField("exportedAt 应为字符串")
        }
        if let rawAttachments = present("attachmentsIncluded"),
           strictBool(rawAttachments) == nil {
            throw BackupError.invalidField("attachmentsIncluded 应为布尔值")
        }

        let knownKeys = ["providers", "sessions", "memory", "memories",
                         "soul", "env", "appearance", "usage", "logs"]
        guard knownKeys.contains(where: { present($0) != nil }) else {
            throw BackupError.unrecognized
        }

        var next = current
        var keyActions: [KeyAction] = []
        var replacedProviderIds: Set<String>?
        var replacedFields: [String] = []
        var clearedFields: [String] = []
        var warnings: [String] = []

        if let rawProviders = present("providers") {
            let converted = try convertProviders(rawProviders)
            guard !converted.list.isEmpty else {
                throw BackupError.invalidField("providers 列表为空，拒绝导入（会清空服务商）")
            }
            replacedProviderIds = Set(converted.list.map { $0.id })
            keyActions = converted.keyActions
            if converted.droppedDuplicates > 0 {
                warnings.append("备份里有 \(converted.droppedDuplicates) 个重复 ID 的服务商，已忽略后面的。")
            }
            next.providers = converted.list
            next.activeProviderId = converted.activeId ?? converted.list[0].id
            replacedFields.append("服务商")
            if converted.keyActions.isEmpty {
                warnings.append("备份不含 API Key：保留服务商的现有 Key 不变，"
                    + "被移除服务商的 Key 会删除。")
            } else {
                warnings.append("备份内含明文 API Key（旧版备份），导入后转存钥匙串；"
                    + "请妥善保管/删除该备份文件。")
            }
        }
        if let rawSessions = present("sessions") {
            guard let array = rawSessions as? [Any] else {
                throw BackupError.invalidField("sessions 应为数组")
            }
            guard array.count <= 1000 else {
                throw BackupError.invalidField("sessions 超过 1000 个，拒绝导入")
            }
            next.sessions = try array.enumerated().map { index, entry in
                try convertSession(entry, path: "sessions[\(index)]")
            }
            replacedFields.append("会话")
            if next.sessions.isEmpty { clearedFields.append("全部会话") }
        }
        if let rawMemory = present("memory") ?? present("memories") {
            guard let array = rawMemory as? [Any] else {
                throw BackupError.invalidField("memory 应为字符串数组")
            }
            guard array.count <= 10_000 else {
                throw BackupError.invalidField("memory 超过 10000 条，拒绝导入")
            }
            next.memories = try array.enumerated().map { index, entry in
                guard let text = entry as? String else {
                    throw BackupError.invalidField("memory[\(index)] 应为字符串")
                }
                return text
            }
            replacedFields.append("记忆")
            if next.memories.isEmpty { clearedFields.append("全部记忆") }
        }
        if let rawSoul = present("soul") {
            guard let soul = rawSoul as? String else {
                throw BackupError.invalidField("soul 应为字符串")
            }
            next.soul = soul
            replacedFields.append("灵魂")
            if soul.isEmpty { clearedFields.append("灵魂") }
        }
        if let rawEnv = present("env") {
            guard let dict = rawEnv as? [String: Any] else {
                throw BackupError.invalidField("env 应为对象")
            }
            guard dict.count <= 1000 else {
                throw BackupError.invalidField("env 超过 1000 个，拒绝导入")
            }
            var env: [String: String] = [:]
            for (key, value) in dict {
                if let text = value as? String {
                    env[key] = text
                } else if let number = value as? NSNumber, !isBoolNumber(number) {
                    env[key] = number.stringValue
                } else {
                    throw BackupError.invalidField("env.\(key) 应为字符串")
                }
            }
            next.envVars = env
            replacedFields.append("环境变量")
            if env.isEmpty {
                clearedFields.append("全部环境变量")
            } else {
                warnings.append("环境变量在备份中是明文，导入后也以明文保存。")
            }
        }
        if let rawAppearance = present("appearance") {
            guard let appearance = rawAppearance as? String else {
                throw BackupError.invalidField("appearance 应为字符串")
            }
            guard ["system", "light", "dark"].contains(appearance) else {
                throw BackupError.invalidField("appearance 值「\(appearance)」不认识")
            }
            next.appearance = appearance
            replacedFields.append("外观")
        }
        if let rawUsage = present("usage") {
            next.usage = try convertUsage(rawUsage)
            replacedFields.append("用量")
            if next.usage.isEmpty { clearedFields.append("全部用量") }
        }
        if let rawLogs = present("logs") {
            guard let array = rawLogs as? [Any] else {
                throw BackupError.invalidField("logs 应为数组")
            }
            guard array.count <= 10_000 else {
                throw BackupError.invalidField("logs 超过 10000 条，拒绝导入")
            }
            next.logs = try array.enumerated().map { index, entry in
                if let text = entry as? String { return text }
                // Legacy log entries: {t: ms, type: String, text: String}.
                if let dict = entry as? [String: Any] {
                    guard let text = dict["text"] as? String else {
                        throw BackupError.invalidField("logs[\(index)].text 应为字符串")
                    }
                    let type = dict["type"] as? String ?? "info"
                    return "[\(type)] \(text)"
                }
                throw BackupError.invalidField("logs[\(index)] 应为字符串或对象")
            }
            replacedFields.append("日志")
            if next.logs.isEmpty { clearedFields.append("全部日志") }
        }

        let (normalizedNext, report) = normalizedWithReport(next)
        if let summary = report.summary {
            warnings.append("超出保存上限的部分不会落盘：\(summary)")
        }
        let attachmentRefs = normalizedNext.sessions
            .flatMap { $0.messages }
            .reduce(0) { $0 + $1.attachments.count }
        if attachmentRefs > 0 {
            warnings.append("备份不含附件文件本身（只有 \(attachmentRefs) 个引用），"
                + "恢复后旧附件文件可能不存在。")
        }

        if replacedProviderIds != nil {
            // Normalization may have dropped providers (cap, bad
            // id): their key actions must not write orphan keys,
            // and removed-provider detection uses the final list.
            let finalIds = Set(normalizedNext.providers.map { $0.id })
            replacedProviderIds = finalIds
            keyActions = keyActions.filter { finalIds.contains($0.providerId) }
        }
        let preview = ImportPreview(
            formatLabel: formatLabel,
            providerCount: normalizedNext.providers.count,
            sessionCount: normalizedNext.sessions.count,
            messageCount: normalizedNext.sessions.reduce(0) { $0 + $1.messages.count },
            memoryCount: normalizedNext.memories.count,
            envCount: normalizedNext.envVars.count,
            usageDayCount: normalizedNext.usage.count,
            logCount: normalizedNext.logs.count,
            keyWriteCount: keyActions.filter { $0.key != nil }.count,
            keyDeleteCount: keyActions.filter { $0.key == nil }.count
                + (replacedProviderIds.map {
                    Set(current.providers.map { $0.id }).subtracting($0).count
                } ?? 0),
            replacedFields: replacedFields,
            clearedFields: clearedFields,
            warnings: warnings)
        return PreparedImport(preview: preview,
                              baseState: current,
                              nextState: normalizedNext,
                              keyActions: keyActions,
                              replacedProviderIds: replacedProviderIds)
    }

    // MARK: Legacy / flexible conversion helpers

    nonisolated private static func isBoolNumber(_ number: NSNumber) -> Bool {
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// Strict integer: JSON number without fraction, not a bool.
    nonisolated private static func strictInt(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, !isBoolNumber(number) else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(),
              double >= -2_000_000_000, double <= 2_000_000_000 else { return nil }
        return Int(double)
    }

    nonisolated private static func strictBool(_ value: Any) -> Bool? {
        if let number = value as? NSNumber, isBoolNumber(number) {
            return number.boolValue
        }
        return nil
    }

    /// Optional string field: nil when absent, error when wrong type.
    nonisolated private static func optionalString(
        _ dict: [String: Any], _ key: String, path: String
    ) throws -> String? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let text = raw as? String else {
            throw BackupError.invalidField("\(path).\(key) 应为字符串")
        }
        return text
    }

    nonisolated private static func stringValue(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber, !isBoolNumber(n) { return n.stringValue }
        return nil
    }

    nonisolated private static func doubleValue(_ v: Any?) -> Double? {
        if let n = v as? NSNumber, !isBoolNumber(n) {
            return n.doubleValue.isFinite ? n.doubleValue : nil
        }
        if let s = v as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }

    /// Clamped integer: absurd magnitudes saturate instead of trapping.
    nonisolated private static func intValue(_ v: Any?) -> Int? {
        if let n = v as? NSNumber, !isBoolNumber(n) {
            let d = n.doubleValue
            guard d.isFinite else { return nil }
            return Int(min(max(d, -2_000_000_000), 2_000_000_000))
        }
        if let s = v as? String, let parsed = Int(s) {
            return min(max(parsed, -2_000_000_000), 2_000_000_000)
        }
        return nil
    }

    nonisolated private static func boolValue(_ v: Any?) -> Bool? {
        guard let v = v else { return nil }
        if let b = strictBool(v) { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String {
            if s == "true" { return true }
            if s == "false" { return false }
        }
        return nil
    }

    /// Normalize a timestamp to milliseconds. Legacy is already ms;
    /// a seconds-since-1970 value (< 1e11) is scaled up. Clamped to
    /// a sane range so ordering math stays meaningful.
    nonisolated private static func msValue(_ v: Any?) -> Double? {
        guard let d = doubleValue(v), d > 0 else { return nil }
        let ms = d < 100_000_000_000 ? d * 1000 : d
        return min(ms, 4_102_444_800_000) // 2100-01-01
    }

    nonisolated private static func convertProviders(_ raw: Any) throws
        -> (list: [ProviderConfig], activeId: String?,
            keyActions: [KeyAction], droppedDuplicates: Int) {
        var rawList: [Any] = []
        var activeId: String?
        if let dict = raw as? [String: Any] {
            guard let list = dict["list"] as? [Any] else {
                throw BackupError.invalidField("providers.list 应为数组")
            }
            rawList = list
            activeId = try optionalString(dict, "activeId", path: "providers")
        } else if let array = raw as? [Any] {
            rawList = array
        } else {
            throw BackupError.invalidField("providers 应为对象或数组")
        }

        guard rawList.count <= 1000 else {
            throw BackupError.invalidField("providers 超过 1000 个，拒绝导入")
        }
        var list: [ProviderConfig] = []
        var keyActions: [KeyAction] = []
        var seenIds = Set<String>()
        var droppedDuplicates = 0
        for (index, entry) in rawList.enumerated() {
            let path = "providers.list[\(index)]"
            guard let p = entry as? [String: Any] else {
                throw BackupError.invalidField("\(path) 应为对象")
            }
            let id = try optionalString(p, "id", path: path) ?? UUID().uuidString
            // First entry wins (same rule as normalization); a later
            // duplicate must not overwrite the first one's key.
            guard seenIds.insert(id).inserted else {
                droppedDuplicates += 1
                continue
            }
            let baseURL = try optionalString(p, "baseURL", path: path)
                ?? optionalString(p, "baseUrl", path: path) ?? ""
            var kind = try optionalString(p, "kind", path: path) ?? ""
            if kind != "openai" && kind != "anthropic" {
                // Legacy entries have no kind; infer from the endpoint.
                let lower = baseURL.lowercased()
                kind = (lower.contains("anthropic") || lower.hasSuffix("/messages"))
                    ? "anthropic" : "openai"
            }
            if let rawStreaming = p["streaming"] ?? p["stream"],
               !(rawStreaming is NSNull), boolValue(rawStreaming) == nil {
                throw BackupError.invalidField("\(path).streaming 应为布尔值")
            }
            list.append(ProviderConfig(
                id: id,
                name: try optionalString(p, "name", path: path) ?? "未命名服务商",
                baseURL: baseURL,
                model: try optionalString(p, "model", path: path) ?? "",
                kind: kind,
                streaming: boolValue(p["streaming"]) ?? boolValue(p["stream"]) ?? true))
            // Only legacy entries carry a key field at all. Its mere
            // presence (even empty) is an explicit statement about the
            // secret; absence (native backup) leaves Keychain alone.
            if let rawKey = p["apiKey"] ?? p["api_key"],
               !(rawKey is NSNull) {
                guard let rawKeyText = rawKey as? String else {
                    throw BackupError.invalidField("\(path).apiKey 应为字符串")
                }
                let key = rawKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
                keyActions.append(KeyAction(providerId: id,
                                            key: key.isEmpty ? nil : key))
            }
        }
        return (list, activeId, keyActions, droppedDuplicates)
    }

    nonisolated private static func convertSession(_ raw: Any, path: String) throws
        -> EngineSession {
        guard let s = raw as? [String: Any] else {
            throw BackupError.invalidField("\(path) 应为对象")
        }
        let created = msValue(s["createdAt"]) ?? EngineSession.nowMs()
        let updated = msValue(s["updatedAt"]) ?? created
        var messages: [EngineMessage] = []
        if let rawMessages = s["messages"], !(rawMessages is NSNull) {
            guard let array = rawMessages as? [Any] else {
                throw BackupError.invalidField("\(path).messages 应为数组")
            }
            guard array.count <= 5000 else {
                throw BackupError.invalidField("\(path).messages 超过 5000 条，拒绝导入")
            }
            messages = try convertMessages(array, sessionCreatedAt: created,
                                           path: "\(path).messages")
        } else if let rawTurns = s["turns"], !(rawTurns is NSNull) {
            guard let turns = rawTurns as? [Any] else {
                throw BackupError.invalidField("\(path).turns 应为数组")
            }
            // Pre-single-agent sessions: {task, finalText|output|summary}.
            for (index, turn) in turns.enumerated() {
                guard let t = turn as? [String: Any] else {
                    throw BackupError.invalidField("\(path).turns[\(index)] 应为对象")
                }
                if let task = stringValue(t["task"]), !task.isEmpty {
                    messages.append(EngineMessage(role: "user", text: task,
                                                createdAt: created))
                }
                let text = stringValue(t["finalText"]) ?? stringValue(t["output"])
                    ?? stringValue(t["summary"])
                if let text = text, !text.isEmpty {
                    messages.append(EngineMessage(role: "assistant", text: text,
                                                createdAt: created))
                }
            }
        }
        return EngineSession(
            id: try optionalString(s, "id", path: path) ?? UUID().uuidString,
            title: try optionalString(s, "title", path: path) ?? "新对话",
            createdAt: created,
            updatedAt: updated,
            messages: messages)
    }

    /// Handles both native messages ({text, toolCalls, toolCallId}) and
    /// legacy OpenAI-shaped ones ({content, tool_calls, tool_call_id}).
    nonisolated private static func convertMessages(
        _ raw: [Any], sessionCreatedAt: Double, path: String
    ) throws -> [EngineMessage] {
        var out: [EngineMessage] = []
        // toolCallId -> (message index, record index, tool name), so a
        // following tool result can fill resultPreview/status/toolName.
        var recordLocations: [String: (Int, Int, String)] = [:]

        for (index, entry) in raw.enumerated() {
            let messagePath = "\(path)[\(index)]"
            guard let m = entry as? [String: Any] else {
                throw BackupError.invalidField("\(messagePath) 应为对象")
            }
            guard let role = try optionalString(m, "role", path: messagePath) else {
                throw BackupError.invalidField("\(messagePath).role 缺失")
            }
            if role == "system" { continue } // system prompt is rebuilt per turn
            let normalizedRole = ["user", "assistant", "tool", "system-note"].contains(role)
                ? role : "assistant"
            let text = try optionalString(m, "text", path: messagePath)
                ?? optionalString(m, "content", path: messagePath) ?? ""
            let created = msValue(m["createdAt"]) ?? sessionCreatedAt

            var records: [ToolCallRecord] = []
            if let rawCalls = m["toolCalls"], !(rawCalls is NSNull) {
                guard let nativeCalls = rawCalls as? [Any] else {
                    throw BackupError.invalidField("\(messagePath).toolCalls 应为数组")
                }
                guard nativeCalls.count <= 1000 else {
                    throw BackupError.invalidField("\(messagePath).toolCalls 超过 1000 个，拒绝导入")
                }
                for (callIndex, call) in nativeCalls.enumerated() {
                    let callPath = "\(messagePath).toolCalls[\(callIndex)]"
                    guard let tc = call as? [String: Any] else {
                        throw BackupError.invalidField("\(callPath) 应为对象")
                    }
                    records.append(ToolCallRecord(
                        id: try optionalString(tc, "id", path: callPath)
                            ?? UUID().uuidString,
                        name: try optionalString(tc, "name", path: callPath) ?? "",
                        title: try optionalString(tc, "title", path: callPath)
                            ?? optionalString(tc, "name", path: callPath) ?? "",
                        argumentsJSON: try optionalString(
                            tc, "argumentsJSON", path: callPath) ?? "{}",
                        resultPreview: try optionalString(
                            tc, "resultPreview", path: callPath),
                        durationMs: intValue(tc["durationMs"]).map {
                            min(max(0, $0), 86_400_000)
                        },
                        status: try optionalString(tc, "status", path: callPath)
                            ?? "done",
                        thoughtSignature: try optionalString(
                            tc, "thoughtSignature", path: callPath)))
                }
            } else if let rawCalls = m["tool_calls"], !(rawCalls is NSNull) {
                guard let legacyCalls = rawCalls as? [Any] else {
                    throw BackupError.invalidField("\(messagePath).tool_calls 应为数组")
                }
                for (callIndex, call) in legacyCalls.enumerated() {
                    let callPath = "\(messagePath).tool_calls[\(callIndex)]"
                    guard let tc = call as? [String: Any],
                          let fn = tc["function"] as? [String: Any] else {
                        throw BackupError.invalidField("\(callPath).function 应为对象")
                    }
                    guard let name = stringValue(fn["name"]) else {
                        throw BackupError.invalidField("\(callPath).function.name 缺失")
                    }
                    let arguments = stringValue(fn["arguments"]) ?? "{}"
                    records.append(ToolCallRecord(
                        id: stringValue(tc["id"]) ?? UUID().uuidString,
                        name: name,
                        title: toolTitle(fromArgumentsJSON: arguments) ?? name,
                        argumentsJSON: arguments,
                        status: "done",
                        thoughtSignature: ((tc["extra_content"]
                            as? [String: Any])?["google"]
                            as? [String: Any])?["thought_signature"]
                            as? String))
                }
            }

            var attachments: [AttachmentRef] = []
            if let rawAttachments = m["attachments"],
               !(rawAttachments is NSNull) {
                guard let array = rawAttachments as? [Any] else {
                    throw BackupError.invalidField("\(messagePath).attachments 应为数组")
                }
                guard array.count <= 1000 else {
                    throw BackupError.invalidField("\(messagePath).attachments 超过 1000 个，拒绝导入")
                }
                for (attachIndex, item) in array.enumerated() {
                    let attachPath = "\(messagePath).attachments[\(attachIndex)]"
                    guard let a = item as? [String: Any] else {
                        throw BackupError.invalidField("\(attachPath) 应为对象")
                    }
                    attachments.append(AttachmentRef(
                        id: try optionalString(a, "id", path: attachPath)
                            ?? UUID().uuidString,
                        name: try optionalString(a, "name", path: attachPath) ?? "附件",
                        guestPath: try optionalString(a, "guestPath", path: attachPath)
                            ?? "",
                        sizeBytes: min(max(0, intValue(a["sizeBytes"]) ?? 0),
                                       2_000_000_000),
                        kind: try optionalString(a, "kind", path: attachPath) ?? "file"))
                }
            }

            let toolCallId = try optionalString(m, "toolCallId", path: messagePath)
                ?? optionalString(m, "tool_call_id", path: messagePath)
            var toolName = try optionalString(m, "toolName", path: messagePath)
                ?? optionalString(m, "name", path: messagePath)
            if normalizedRole == "tool", let callId = toolCallId,
               let location = recordLocations[callId] {
                toolName = toolName ?? location.2
                // Backfill the originating record for the pill UI.
                out[location.0].toolCalls[location.1].resultPreview =
                    String(text.prefix(500))
                if out[location.0].toolCalls[location.1].status == "running" {
                    out[location.0].toolCalls[location.1].status = "done"
                }
            }

            let message = EngineMessage(
                id: try optionalString(m, "id", path: messagePath) ?? UUID().uuidString,
                role: normalizedRole,
                text: text,
                toolCalls: records,
                toolCallId: toolCallId,
                toolName: normalizedRole == "tool" ? toolName : nil,
                createdAt: created,
                attachments: attachments,
                reaction: try optionalString(m, "reaction", path: messagePath),
                quoteText: try optionalString(m, "quoteText", path: messagePath),
                quoteRole: try optionalString(m, "quoteRole", path: messagePath))
            let messageIndex = out.count
            out.append(message)
            for (recordIndex, record) in records.enumerated() {
                recordLocations[record.id] = (messageIndex, recordIndex, record.name)
            }
        }
        return out
    }

    nonisolated private static func toolTitle(fromArgumentsJSON json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any],
              let title = dict["tool_title"] as? String,
              !title.isEmpty else { return nil }
        return title
    }

    /// Native: [UsageDay]. Legacy: {total, byModel:{m:n}, byDay:{day:n}}
    /// with no prompt/completion split and no per-day model split; the
    /// day total is kept as completionTokens so totals stay correct,
    /// and byModel is attached to the most recent day only when there
    /// is no byDay history at all (otherwise it would double-count).
    nonisolated private static func convertUsage(_ raw: Any) throws -> [UsageDay] {
        if let array = raw as? [Any] {
            var days: [UsageDay] = []
            for (index, entry) in array.enumerated() {
                guard let d = entry as? [String: Any] else {
                    throw BackupError.invalidField("usage[\(index)] 应为对象")
                }
                guard let day = try optionalString(d, "day", path: "usage[\(index)]")
                else {
                    throw BackupError.invalidField("usage[\(index)].day 缺失")
                }
                var byModel: [String: Int] = [:]
                if let rawByModel = d["byModel"], !(rawByModel is NSNull) {
                    guard let dict = rawByModel as? [String: Any] else {
                        throw BackupError.invalidField("usage[\(index)].byModel 应为对象")
                    }
                    for (model, n) in dict {
                        guard let v = intValue(n) else {
                            throw BackupError.invalidField(
                                "usage[\(index)].byModel.\(model) 应为数字")
                        }
                        if v > 0 { byModel[model] = UsageDay.clampTokens(v) }
                    }
                }
                days.append(UsageDay(
                    day: day,
                    promptTokens: UsageDay.clampTokens(intValue(d["promptTokens"]) ?? 0),
                    completionTokens: UsageDay.clampTokens(
                        intValue(d["completionTokens"]) ?? 0),
                    byModel: byModel))
            }
            return days
        }
        if let dict = raw as? [String: Any] {
            var days: [UsageDay] = []
            if let rawByDay = dict["byDay"], !(rawByDay is NSNull) {
                guard let byDay = rawByDay as? [String: Any] else {
                    throw BackupError.invalidField("usage.byDay 应为对象")
                }
                for (day, n) in byDay {
                    guard let v = intValue(n) else {
                        throw BackupError.invalidField("usage.byDay.\(day) 应为数字")
                    }
                    if v > 0 {
                        days.append(UsageDay(day: day, promptTokens: 0,
                                             completionTokens: UsageDay.clampTokens(v),
                                             byModel: [:]))
                    }
                }
            }
            if days.isEmpty, let rawByModel = dict["byModel"],
               !(rawByModel is NSNull) {
                guard let byModelRaw = rawByModel as? [String: Any] else {
                    throw BackupError.invalidField("usage.byModel 应为对象")
                }
                var byModel: [String: Int] = [:]
                var total = 0
                for (model, n) in byModelRaw {
                    guard let v = intValue(n) else {
                        throw BackupError.invalidField("usage.byModel.\(model) 应为数字")
                    }
                    if v > 0 {
                        byModel[model] = UsageDay.clampTokens(v)
                        total = UsageDay.saturatingAdd(total, v)
                    }
                }
                if total > 0 {
                    days.append(UsageDay(day: todayKey(), promptTokens: 0,
                                         completionTokens: total, byModel: byModel))
                }
            }
            return days
        }
        throw BackupError.invalidField("usage 应为数组或对象")
    }
}
