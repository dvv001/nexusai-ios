import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

/// v2 @Observable AppStore (iOS 17): the state layer owns
/// sessions/providers/soul/memories/env/usage/logs, persisted in
/// the v2 SQLiteStore (kv_settings + payload_json rows).
///
/// Pure-v2 wiring: on first launch the pre-v2 data (legacy
/// store.json and/or legacy SQLite payloads) is migrated into
/// SQLite once — sessions, providers, active provider, soul,
/// memories, env vars, appearance, usage and logs — and the old
/// store.json file is left untouched as a backup. API keys stay
/// in the Keychain under their existing service name. The agent
/// loop (multi-round tool echo, 边说边干 early tools, image
/// first-round ride + strip, thought_signature, repeat/budget
/// guards, context halving) is driven here over LLMTransport +
/// ToolEngine, against the retained sandbox bridge.
@MainActor
@Observable
final class AppStore {
    var sessions: [ChatSession] = []
    var providers: [ProviderPreset] = ProviderPreset.defaults
    var activeProviderID: String = ProviderPreset.defaults[0].id
    var appearance: AppearanceMode = .system
    var soulPrompt: String = ""
    var memories: [MemoryEntry] = []
    var envVars: [String: String] = [:]
    var usageDays: [UsageDay] = []
    var logs: [LogEntry] = []
    /// No demo/mock mode; kept for view-shape compatibility.
    var useMockWhenNoKey: Bool = false

    var navigationPath: [UUID] = []
    var isShowingSettings = false
    var isShowingTerminal = false
    var isShowingSandboxFiles = false
    var isStreaming = false
    var runningSessionID: UUID?
    var currentToolTitle: String?
    var searchQuery = ""

    // Floating terminal state
    var floatingShellCommand: String?
    var floatingShellOutput: String = ""
    var floatingShellStartedAt: Date?
    /// Set when the /shell command finishes; the card timer
    /// freezes at the total elapsed time (build 36).
    var floatingShellFinishedAt: Date?

    // Full-screen terminal history (command mode)
    var terminalLog: String =
        "Alpine Linux (NexusAI 真沙盒)\n输入命令开始交互，/var/nexus 为持久工作区。\n"

    let bridge: any NativeSandboxBridge
    private let runtime: AgentRuntime
    private let sqlite = SQLiteStore.shared
    private let attachmentPipeline = AttachmentPipeline.shared
    private var bootstrapped = false
    private var persistChain: Task<Void, Never>?
    private var settingsChain: Task<Void, Never>?

    // Agent-loop state
    private var runTask: Task<Void, Never>?
    private var stopRequested = false
    private var activeEarlyBox: EarlyToolBox?
    private struct QueuedPrompt {
        var sessionID: UUID
        var text: String
        var attachments: [PendingAttachment]
    }
    private var promptQueue: [QueuedPrompt] = []
    private var streamingBuffer = ""
    private var streamingMessageID: UUID?
    private var streamingSessionID: UUID?
    private var lastStreamPublish = Date.distantPast

    init(bridge: any NativeSandboxBridge) {
        self.bridge = bridge
        self.runtime = AgentRuntime(bridge: bridge)
    }

    var activeProvider: ProviderPreset {
        providers.first { $0.id == activeProviderID }
            ?? providers.first ?? ProviderPreset.defaults[0]
    }

    var usage: UsageStats {
        var stats = UsageStats()
        for day in usageDays {
            stats.totalTokens += day.totalTokens
            for (model, count) in day.byModel {
                stats.byModel[model, default: 0] += count
            }
        }
        return stats
    }

    var memoryLines: [String] { memories.map { $0.line } }

    // MARK: - Bootstrap + migration

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        await wireContextProviders()
        do {
            try await sqlite.openIfNeeded()
            // v3 flag: build 32 set "pureV2Migrated" even when the
            // legacy file failed to decode, and build 34's v2
            // re-run could still mark done after decoding zero
            // sessions without logging. The versioned flag forces
            // one more re-run; migrateLegacyData now logs what it
            // found and only marks done when sessions decoded
            // (or the legacy file is genuinely absent).
            let migrated = (try? await sqlite.getSetting(
                "pureV2MigratedV3", as: Bool.self)) ?? nil
            if migrated == true {
                await loadFromSQLite()
            } else {
                await migrateLegacyData()
            }
        } catch {
            // SQLite unavailable: fall back to legacy store.json
            // in memory so the user still sees their data.
            log("error", "SQLite 打开失败：\(error.localizedDescription)")
            if let legacy = loadLegacyStoreFile()?.state {
                applyLegacySettings(legacy)
                sessions = legacy.sessions
                    .map(PureV2Migration.convert)
                    .sorted { $0.updatedAt > $1.updatedAt }
            }
        }
        sessions.sort { $0.updatedAt > $1.updatedAt }
        if providers.isEmpty { providers = ProviderPreset.defaults }
        if !providers.contains(where: { $0.id == activeProviderID }) {
            activeProviderID = providers[0].id
        }
    }

    private func wireContextProviders() async {
        if let real = bridge as? RealSandboxBridge {
            real.envProvider = { [weak self] in self?.envVars ?? [:] }
        }
        TerminalSession.shared.environmentProvider = { [weak self] in
            self?.envVars ?? [:]
        }
        await ToolEngine.shared.configure(
                envProvider: { [weak self] in self?.envVars ?? [:] },
                memoryProvider: { [weak self] in
                    self?.memoryLines ?? []
                },
                memoryWriter: { [weak self] line in
                    guard let self else { return false }
                    if self.memoryLines.contains(line) { return false }
                    self.memories.append(
                        MemoryEntry(key: "记忆", value: line, raw: line))
                    if self.memories.count > 100 {
                        self.memories.removeFirst(
                            self.memories.count - 100)
                    }
                    self.saveAsync()
                    return true
                })
    }

    private func loadFromSQLite() async {
        sessions = (try? await sqlite.fetchSessions()) ?? []
        if let value = try? await sqlite.getSetting(
            "providers", as: [ProviderPreset].self),
           !value.isEmpty {
            providers = value
        }
        if let value = try? await sqlite.getSetting(
            "activeProviderID", as: String.self) {
            activeProviderID = value
        }
        if let value = try? await sqlite.getSetting(
            "appearance", as: AppearanceMode.self) {
            appearance = value
        }
        if let value = try? await sqlite.getSetting(
            "soulPrompt", as: String.self) {
            soulPrompt = value
        }
        if let value = try? await sqlite.getSetting(
            "memories", as: [MemoryEntry].self) {
            memories = value
        }
        if let value = try? await sqlite.getSetting(
            "envVars", as: [String: String].self) {
            envVars = value
        }
        if let value = try? await sqlite.getSetting(
            "usageDays", as: [UsageDay].self) {
            usageDays = value
        }
        if let value = try? await sqlite.getSetting(
            "logs", as: [LogEntry].self) {
            logs = value
        }
    }

    /// One-time migration: legacy store.json (primary) merged
    /// with legacy SQLite payloads (newer updatedAt wins per
    /// session), written into v2 SQLite. store.json is kept.
    private func migrateLegacyData() async {
        var byID: [UUID: ChatSession] = [:]
        var changedIDs: Set<UUID> = []

        // Sessions already in SQLite (created on build 32/33, or
        // migrated earlier) are the base; legacy data only adds
        // or updates, never replaces a newer row. Settings are
        // loaded first so a re-run does not clobber changes the
        // user made after the first migration.
        let alreadyMigrated = ((try? await sqlite.getSetting(
            "pureV2Migrated", as: Bool.self)) ?? nil) == true
        await loadFromSQLite()
        for session in sessions { byID[session.id] = session }

        // Legacy SQLite payloads (pre-v2 rows).
        if let raws = try? await sqlite.fetchRawSessionPayloads() {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            for raw in raws {
                if var session = try? decoder.decode(
                    ChatSession.self, from: Data(raw.sessionJSON.utf8)) {
                    session.messages = raw.messageJSONs.compactMap {
                        try? decoder.decode(ChatMessage.self,
                                            from: Data($0.utf8))
                    }
                    if byID[session.id] == nil {
                        byID[session.id] = session
                    }
                } else if var legacy = try? JSONDecoder().decode(
                    LegacySession.self, from: Data(raw.sessionJSON.utf8)) {
                    legacy.messages = raw.messageJSONs.compactMap {
                        try? JSONDecoder().decode(
                            LegacyMessage.self, from: Data($0.utf8))
                    }
                    let converted = PureV2Migration.convert(legacy)
                    if let existing = byID[converted.id],
                       existing.updatedAt >= converted.updatedAt {
                        continue
                    }
                    byID[converted.id] = converted
                    changedIDs.insert(converted.id)
                }
            }
        }

        // Legacy store.json settings + sessions. Settings only
        // on the very first migration; sessions merge on every
        // re-run (deterministic UUIDs dedupe, newer row wins).
        let legacyExists = legacyStoreFileExists()
        let legacySize = (try? FileManager.default.attributesOfItem(
            atPath: legacyStoreFileURL().path)[.size] as? NSNumber)?
            .intValue ?? 0
        log("info", "旧会话迁移检查：store.json 存在=\(legacyExists)，大小=\(legacySize) 字节")
        var legacyFileHandled = !legacyExists
        var legacyDecodedSessions = -1
        var legacyRawSessions = -1
        if let loaded = loadLegacyStoreFile() {
            let legacy = loaded.state
            legacyDecodedSessions = legacy.sessions.count
            legacyRawSessions = loaded.rawSessionCount
            log("info", "旧 store.json 解出 \(legacy.sessions.count) 个会话（原始条目 \(loaded.rawSessionCount)，根字段 \(loaded.rootKeys.joined(separator: ","))）")
            // Done when sessions decoded, or when the file
            // genuinely holds no session entries (raw count 0:
            // nothing to migrate, stop retrying every launch).
            // Raw entries present but zero decoded stays
            // unhandled so a fixed decoder can retry.
            legacyFileHandled = !legacy.sessions.isEmpty
                || loaded.rawSessionCount == 0
            if !alreadyMigrated {
                applyLegacySettings(legacy)
            }
            for legacySession in legacy.sessions {
                let converted = PureV2Migration.convert(legacySession)
                if let existing = byID[converted.id],
                   existing.updatedAt >= converted.updatedAt {
                    continue
                }
                byID[converted.id] = converted
                changedIDs.insert(converted.id)
            }
        }

        sessions = byID.values.sorted { $0.updatedAt > $1.updatedAt }
        for session in sessions where changedIDs.contains(session.id) {
            try? await sqlite.upsertSession(session)
        }
        await persistSettings()
        // Only mark done when the legacy file was actually read
        // (or genuinely absent); a decode failure retries next
        // launch instead of silently losing the old sessions.
        if legacyFileHandled {
            try? await sqlite.setSetting("pureV2Migrated", value: true)
            try? await sqlite.setSetting("pureV2MigratedV2", value: true)
            try? await sqlite.setSetting("pureV2MigratedV3", value: true)
        } else if legacyDecodedSessions == 0 {
            log("error", "旧 store.json 有 \(legacyRawSessions) 条原始会话但解出 0 个，未置迁移完成标志，下次启动重试")
        } else {
            log("error", "旧 store.json 存在但解析失败，旧会话未迁移，下次启动重试")
        }
        if !changedIDs.isEmpty {
            log("info", "已迁移 \(changedIDs.count) 个旧会话到 SQLite（旧 store.json 保留作备份）")
        }
    }

    private func applyLegacySettings(_ legacy: LegacyPersistedState) {
        if !legacy.providers.isEmpty {
            providers = legacy.providers.map { $0.preset }
        }
        if !legacy.activeProviderId.isEmpty {
            activeProviderID = legacy.activeProviderId
        }
        appearance = AppearanceMode(rawValue: legacy.appearance) ?? .system
        soulPrompt = legacy.soul
        memories = legacy.memories.map {
            PureV2Migration.memoryEntry(fromLine: $0)
        }
        envVars = legacy.envVars
        usageDays = legacy.usage
        logs = legacy.logs.suffix(200).map {
            LogEntry(level: "info", message: $0)
        }
    }

    private func legacyStoreFileURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NexusAI",
                                           isDirectory: true)
            .appendingPathComponent("store.json")
    }

    private func legacyStoreFileExists() -> Bool {
        FileManager.default.fileExists(
            atPath: legacyStoreFileURL().path)
    }

    private struct LegacyLoad {
        var state: LegacyPersistedState
        var rawSessionCount: Int
        var rootKeys: [String]
    }

    private func loadLegacyStoreFile() -> LegacyLoad? {
        guard let data = try? Data(contentsOf: legacyStoreFileURL())
        else { return nil }
        guard var root = (try? JSONSerialization.jsonObject(
            with: data)) as? [String: Any] else {
            // Not a JSON object at all: primary decode gets a
            // chance, diagnostics stay empty.
            if let state = try? JSONDecoder().decode(
                LegacyPersistedState.self, from: data) {
                return LegacyLoad(state: state,
                                  rawSessionCount: state.sessions.count,
                                  rootKeys: [])
            }
            return nil
        }
        // Unwrap one nesting level ({"state": {...}} etc.) when
        // sessions do not live at the root.
        if root["sessions"] == nil {
            for key in ["state", "data", "persisted", "store"] {
                if let inner = root[key] as? [String: Any],
                   inner["sessions"] != nil {
                    root = inner
                    break
                }
            }
        }
        let rootKeys = root.keys.sorted()
        // Sessions may be an array or an id-keyed dictionary.
        var rawSessions: [Any] = []
        if let arr = root["sessions"] as? [Any] {
            rawSessions = arr
        } else if let dict = root["sessions"] as? [String: Any] {
            rawSessions = Array(dict.values)
        }
        if let state = try? JSONDecoder().decode(
            LegacyPersistedState.self, from: data),
           !state.sessions.isEmpty || rawSessions.isEmpty {
            return LegacyLoad(state: state,
                              rawSessionCount: rawSessions.count,
                              rootKeys: rootKeys)
        }
        // Tolerant fallback: decode sessions one by one from
        // the (possibly unwrapped) root, keep what parses.
        var state = LegacyPersistedState()
        state.sessions = rawSessions.compactMap { item in
            guard let itemData = try? JSONSerialization.data(
                withJSONObject: item) else { return nil }
            return try? JSONDecoder().decode(
                LegacySession.self, from: itemData)
        }
        if let rawProviders = root["providers"] as? [Any] {
            state.providers = rawProviders.compactMap { item in
                guard let itemData = try? JSONSerialization.data(
                    withJSONObject: item) else { return nil }
                return try? JSONDecoder().decode(
                    LegacyProvider.self, from: itemData)
            }
        }
        state.activeProviderId = root["activeProviderId"] as? String ?? ""
        state.soul = root["soul"] as? String ?? ""
        state.memories = root["memories"] as? [String] ?? []
        state.envVars = root["envVars"] as? [String: String] ?? [:]
        state.appearance = root["appearance"] as? String ?? "system"
        state.logs = root["logs"] as? [String] ?? []
        return LegacyLoad(state: state,
                          rawSessionCount: rawSessions.count,
                          rootKeys: rootKeys)
    }

    // MARK: - Persistence

    /// Persist settings (kv) — UI save entry point.
    func saveAsync() {
        let previous = settingsChain
        settingsChain = Task { [weak self] in
            await previous?.value
            await self?.persistSettings()
        }
    }

    private func persistSettings() async {
        try? await sqlite.setSetting("providers", value: providers)
        try? await sqlite.setSetting("activeProviderID",
                                     value: activeProviderID)
        try? await sqlite.setSetting("appearance", value: appearance)
        try? await sqlite.setSetting("soulPrompt", value: soulPrompt)
        try? await sqlite.setSetting("memories", value: memories)
        try? await sqlite.setSetting("envVars", value: envVars)
        try? await sqlite.setSetting("usageDays", value: usageDays)
        try? await sqlite.setSetting("logs",
                                     value: Array(logs.suffix(200)))
    }

    private func persistSession(_ session: ChatSession) {
        let previous = persistChain
        let sqlite = self.sqlite
        persistChain = Task {
            await previous?.value
            try? await sqlite.upsertSession(session)
        }
    }

    private func persistSession(id: UUID) {
        guard let session = session(for: id) else { return }
        persistSession(session)
    }

    // MARK: - Sessions

    func createSession(title: String = "新对话",
                       openImmediately: Bool = true) -> UUID {
        let session = ChatSession(title: title)
        sessions.insert(session, at: 0)
        persistSession(session)
        if openImmediately { navigationPath = [session.id] }
        return session.id
    }

    func deleteSession(id: UUID) {
        if runningSessionID == id { stopStreaming(in: id) }
        promptQueue.removeAll { $0.sessionID == id }
        let removed = session(for: id)
        sessions.removeAll { $0.id == id }
        navigationPath.removeAll { $0 == id }
        let sqlite = self.sqlite
        let previous = persistChain
        persistChain = Task {
            await previous?.value
            try? await sqlite.deleteSession(id: id)
        }
        if let removed {
            let refs = removed.messages.flatMap { $0.attachments }
            if !refs.isEmpty {
                let keeping = Set(sessions
                    .flatMap { $0.messages }
                    .flatMap { $0.attachments }
                    .map { $0.guestPath })
                removeUnreferencedInboxFiles(
                    refs, keepingGuestPaths: keeping)
            }
        }
    }

    /// Clear every session for real (build 36): stop any
    /// running turn, drop the in-memory list (home list
    /// refreshes immediately) and delete all session rows from
    /// SQLite on the persist chain, so queued upserts land
    /// first and cannot resurrect cleared sessions. Providers/
    /// Key, settings, memories and sandbox files are untouched;
    /// the migration flag stays set, so legacy store.json is
    /// not re-imported on next launch.
    func clearAllSessions() {
        if let runningSessionID { stopStreaming(in: runningSessionID) }
        promptQueue.removeAll()
        sessions = []
        navigationPath = []
        let sqlite = self.sqlite
        let previous = persistChain
        persistChain = Task {
            await previous?.value
            do {
                try await sqlite.deleteAllSessions()
                log("info", "已清空全部会话（SQLite sessions 表）")
            } catch {
                log("error", "清空会话失败：\(error.localizedDescription)")
            }
        }
    }

    /// Write one finished voice turn into the chat record as
    /// user/assistant bubbles and persist it.
    func appendVoiceTurn(sessionID: UUID, userText: String,
                         modelText: String) {
        guard let index = sessionIndex(sessionID) else { return }
        if !userText.isEmpty {
            sessions[index].messages.append(ChatMessage(
                sessionID: sessionID, role: .user, content: userText))
            if sessions[index].title == "新对话" {
                sessions[index].title = String(userText.prefix(24))
            }
        }
        if !modelText.isEmpty {
            sessions[index].messages.append(ChatMessage(
                sessionID: sessionID, role: .assistant,
                content: modelText))
        }
        sessions[index].updatedAt = .now
        persistSession(sessions[index])
    }

    /// Voice tool produced sandbox images (e.g. apple-photos
    /// export): post them into the chat as an image message so
    /// the user actually sees the photo, and persist it.
    func appendToolImages(sessionID: UUID, imagePaths: [String]) {
        guard !imagePaths.isEmpty,
              let index = sessionIndex(sessionID) else { return }
        sessions[index].messages.append(ChatMessage(
            sessionID: sessionID, role: .tool, content: "",
            attachments: Self.imageAttachmentRecords(
                sessionID: sessionID, paths: imagePaths)))
        sessions[index].updatedAt = .now
        persistSession(sessions[index])
    }

    private static func imageAttachmentRecords(
        sessionID: UUID, paths: [String]
    ) -> [AttachmentRecord] {
        paths.map { path in
            AttachmentRecord(
                sessionID: sessionID, sha256: "",
                filename: (path as NSString).lastPathComponent,
                mimeType: UTType(filenameExtension:
                    (path as NSString).pathExtension)?
                    .preferredMIMEType ?? "image/png",
                byteSize: 0, relativePath: "", guestPath: path,
                kind: "image")
        }
    }

    func session(for id: UUID) -> ChatSession? {
        sessions.first { $0.id == id }
    }

    private func sessionIndex(_ id: UUID) -> Int? {
        sessions.firstIndex { $0.id == id }
    }

    func isRunning(sessionID: UUID) -> Bool {
        isStreaming && runningSessionID == sessionID
    }

    // MARK: - Usage / logs

    func addUsage(model: String, prompt: Int, completion: Int) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let day = formatter.string(from: Date())
        let prompt = min(max(0, prompt), 100_000_000)
        let completion = min(max(0, completion), 100_000_000)
        if let index = usageDays.firstIndex(where: { $0.day == day }) {
            usageDays[index].promptTokens = UsageDay.saturatingAdd(
                usageDays[index].promptTokens, prompt)
            usageDays[index].completionTokens = UsageDay.saturatingAdd(
                usageDays[index].completionTokens, completion)
            let key = String(model.prefix(500))
            usageDays[index].byModel[key] = UsageDay.saturatingAdd(
                usageDays[index].byModel[key] ?? 0, prompt + completion)
        } else {
            usageDays.append(UsageDay(
                day: day, promptTokens: prompt,
                completionTokens: completion,
                byModel: [String(model.prefix(500)): prompt + completion]))
        }
        if usageDays.count > 90 {
            usageDays.removeFirst(usageDays.count - 90)
        }
        saveAsync()
    }

    func clearUsage() {
        usageDays = []
        saveAsync()
    }

    func clearLogs() {
        logs = []
        saveAsync()
    }

    func log(_ level: String, _ message: String) {
        logs.append(LogEntry(level: level, message: message))
        if logs.count > 1000 { logs.removeFirst(logs.count - 1000) }
        saveAsync()
    }

    // MARK: - Attachment intake (wiring)

    func stageAttachment(
        data: Data, name: String, kind: String,
        currentInlineBytes: Int, currentCount: Int,
        currentTotalBytes: Int
    ) async -> Result<PendingAttachment, AttachmentIntakeError> {
        if let error = validateIntake(
            byteCount: data.count, currentCount: currentCount,
            currentTotalBytes: currentTotalBytes) {
            return .failure(error)
        }
        do {
            var record: AttachmentRecord
            if kind == "image" {
                record = try await attachmentPipeline.importImageData(
                    data, originalFilename: name, sessionID: nil)
            } else {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent(
                        "intake-\(UUID().uuidString)-\(name)")
                try data.write(to: tmp, options: [.atomic])
                defer { try? FileManager.default.removeItem(at: tmp) }
                record = try await attachmentPipeline.importFile(
                    from: tmp, sessionID: nil)
                record.filename = name
                record.kind = kind
            }
            record = await attachmentPipeline.stageInInbox(record)
            return .success(pending(
                from: record, currentInlineBytes: currentInlineBytes))
        } catch let error as AttachmentError {
            switch error {
            case .imageDecodeFailed:
                return .failure(.undecodableImage)
            case .fileTooLarge:
                return .failure(.tooLarge(
                    bytes: data.count,
                    limit: AttachmentIntakeLimits.maxAttachmentBytes))
            case .writeFailed(let message):
                return .failure(.copyFailed(message))
            }
        } catch {
            return .failure(.copyFailed(error.localizedDescription))
        }
    }

    func stageAttachment(
        fileAt url: URL,
        currentInlineBytes: Int, currentCount: Int,
        currentTotalBytes: Int
    ) async -> Result<PendingAttachment, AttachmentIntakeError> {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?
            .fileSize ?? 0
        if size > 0, let error = validateIntake(
            byteCount: size, currentCount: currentCount,
            currentTotalBytes: currentTotalBytes) {
            return .failure(error)
        }
        do {
            var record = try await attachmentPipeline.importFile(
                from: url, sessionID: nil)
            if let error = validateIntake(
                byteCount: Int(clamping: record.byteSize),
                currentCount: currentCount,
                currentTotalBytes: currentTotalBytes) {
                return .failure(error)
            }
            record = await attachmentPipeline.stageInInbox(record)
            return .success(pending(
                from: record, currentInlineBytes: currentInlineBytes))
        } catch let error as AttachmentError {
            switch error {
            case .imageDecodeFailed:
                return .failure(.undecodableImage)
            case .fileTooLarge:
                return .failure(.tooLarge(
                    bytes: size,
                    limit: AttachmentIntakeLimits.maxAttachmentBytes))
            case .writeFailed(let message):
                return .failure(.copyFailed(message))
            }
        } catch {
            return .failure(.copyFailed(error.localizedDescription))
        }
    }

    private func validateIntake(byteCount: Int, currentCount: Int,
                                currentTotalBytes: Int)
        -> AttachmentIntakeError? {
        if currentCount >= AttachmentIntakeLimits
            .maxAttachmentsPerMessage {
            return .tooMany(
                limit: AttachmentIntakeLimits.maxAttachmentsPerMessage)
        }
        if byteCount > AttachmentIntakeLimits.maxAttachmentBytes {
            return .tooLarge(
                bytes: byteCount,
                limit: AttachmentIntakeLimits.maxAttachmentBytes)
        }
        if currentTotalBytes + byteCount
            > AttachmentIntakeLimits.maxTotalBytesPerMessage {
            return .totalTooLarge(
                limit: AttachmentIntakeLimits.maxTotalBytesPerMessage)
        }
        return nil
    }

    private func pending(from record: AttachmentRecord,
                         currentInlineBytes: Int) -> PendingAttachment {
        var imageData: Data?
        var note: String?
        if record.kind == "image",
           record.mimeType != "image/gif",
           record.mimeType != "image/webp" {
            if let data = attachmentPipeline.readData(for: record) {
                if currentInlineBytes + data.count
                    <= AttachmentIntakeLimits.inlineCapBytes {
                    imageData = data
                } else {
                    note = "图片过大，仅作为文件发送（模型看不到图，可用 OCR）。"
                }
            }
        }
        return PendingAttachment(record: record, imageData: imageData,
                                 note: note)
    }

    func thumbnail(for record: AttachmentRecord) async -> UIImage? {
        await attachmentPipeline.thumbnail(for: record)
    }
}

// MARK: - Agent loop (wiring over v2 transport + ToolEngine)

extension AppStore {

    func sendMessage(in sessionID: UUID, text: String,
                     attachments: [PendingAttachment] = []) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty || !attachments.isEmpty else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        if clean.hasPrefix("/shell ") || clean.hasPrefix("$ ") {
            let cmd = clean.hasPrefix("/shell ")
                ? String(clean.dropFirst(7)) : String(clean.dropFirst(2))
            executeSlashShell(command: cmd)
            return
        }

        if isStreaming {
            guard promptQueue.count < 20 else {
                log("error", "排队已满（20），消息未接受")
                return
            }
            promptQueue.append(QueuedPrompt(
                sessionID: sessionID, text: clean,
                attachments: attachments))
            return
        }
        startTurn(sessionID: sessionID, text: clean,
                  attachments: attachments)
    }

    func stopStreaming(in sessionID: UUID? = nil) {
        if let sessionID {
            promptQueue.removeAll { $0.sessionID == sessionID }
            guard runningSessionID == sessionID else { return }
        } else {
            promptQueue.removeAll()
        }
        stopRequested = true
        activeEarlyBox?.cancelAll()
        runTask?.cancel()
    }

    private func startTurn(sessionID: UUID, text: String,
                           attachments: [PendingAttachment]) {
        isStreaming = true
        runningSessionID = sessionID
        stopRequested = false
        streamingBuffer = ""
        streamingMessageID = nil
        streamingSessionID = sessionID
        currentToolTitle = nil
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.executeTurn(sessionID: sessionID, text: text,
                                   attachments: attachments)
            self.finishTurnAndDrain()
        }
    }

    private func finishTurnAndDrain() {
        runTask = nil
        streamingBuffer = ""
        streamingMessageID = nil
        streamingSessionID = nil
        currentToolTitle = nil
        activeEarlyBox = nil
        if promptQueue.isEmpty {
            isStreaming = false
            runningSessionID = nil
            return
        }
        let next = promptQueue.removeFirst()
        startTurn(sessionID: next.sessionID, text: next.text,
                  attachments: next.attachments)
    }

    private func executeSlashShell(command: String) {
        floatingShellCommand = command
        floatingShellOutput = ""
        floatingShellStartedAt = .now
        floatingShellFinishedAt = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await runtime.runQuickShell(
                    command: command)
                floatingShellOutput = result.stderr.isEmpty
                    ? result.stdout
                    : "\(result.stdout)\n\(result.stderr)"
                log("info", "/shell \(command) 退出码 \(result.exitCode)")
            } catch {
                floatingShellOutput = "[error] \(error.localizedDescription)"
                log("error", error.localizedDescription)
            }
            floatingShellFinishedAt = .now
        }
    }

    // MARK: Turn execution

    private func executeTurn(sessionID: UUID, text: String,
                             attachments: [PendingAttachment]) async {
        guard sessionIndex(sessionID) != nil else { return }

        // Inline images: total cap, per-image flags (an over-cap
        // image is skipped, a later smaller one can still ride).
        var inlineImages: [Data] = []
        var inlineFlags: [Bool] = []
        var inlineBytes = 0
        for pending in attachments where pending.record.kind == "image" {
            if let data = pending.imageData,
               inlineBytes + data.count
                   <= AgentLoopLimits.inlineImageTotalCapBytes {
                inlineImages.append(data)
                inlineFlags.append(true)
                inlineBytes += data.count
            } else {
                inlineFlags.append(false)
            }
        }
        let records = attachments.map { $0.record }

        let userMessage = ChatMessage(
            sessionID: sessionID, role: .user, content: text,
            attachments: records)
        appendMessage(userMessage, to: sessionID)
        for record in records {
            await attachmentPipeline.register(
                record, sessionID: sessionID, messageID: userMessage.id)
        }
        if let index = sessionIndex(sessionID),
           sessions[index].title.isEmpty
               || sessions[index].title == "新对话" {
            let seed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !seed.isEmpty {
                sessions[index].title = String(seed.prefix(24))
            }
        }
        touchSession(sessionID)
        persistSession(id: sessionID)

        let provider = activeProvider
        let apiKey = KeychainStore.loadAPIKey(for: provider.id)
        guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else {
            finishWithAssistant(
                sessionID: sessionID,
                text: "「\(provider.name)」还没有填写 API Key，请先在设置里配置。")
            return
        }

        let system = AgentPrompt.build(soul: soulPrompt,
                                       memoryLines: memoryLines)
        let schemaTokens = AgentWire.estimateTokens(
            tools: ToolEngine.registry)
        let overheadTokens = AgentWire.estimateTokens(system)
            + schemaTokens + AgentWire.estimateTokens(text)
            + inlineImages.count * 1500
        var historyBudget = max(
            2_000, AgentLoopLimits.historyTokenBudget - overheadTokens)
        let historyMessages = (session(for: sessionID)?.messages ?? [])
            .filter { $0.id != userMessage.id }
        var historyWire = AgentWire.buildHistoryWire(
            from: historyMessages, budgetTokens: historyBudget)

        func userNote(stripped: Bool) -> String {
            AgentPrompt.attachmentNote(
                records, inlinedImageFlags: inlineFlags,
                stripped: stripped)
        }
        var turnWire: [WireMessage] = [WireMessage(
            role: "user", text: text + userNote(stripped: false),
            images: inlineImages)]
        var imagesStripped = inlineImages.isEmpty
        func stripImagesFromWire() {
            guard !imagesStripped else { return }
            imagesStripped = true
            for index in turnWire.indices { turnWire[index].images = [] }
            if !turnWire.isEmpty {
                turnWire[0].text = text + userNote(stripped: true)
            }
        }

        let guardState = RepeatGuard()
        var usageTotal = 0
        var blockTotal = 0
        var forceFinishReason: String?
        var wrapWarned = false
        var emptyRetries = 0
        var firstResponseDone = false
        var turnUsedCallIds = Set<String>()

        for step in 0..<AgentLoopLimits.maxSteps {
            if stopRequested || Task.isCancelled {
                finishStopped(sessionID: sessionID)
                return
            }
            if !wrapWarned, step >= AgentLoopLimits.wrapWarnStep,
               forceFinishReason == nil {
                wrapWarned = true
                turnWire.append(WireMessage(
                    role: "user",
                    text: "[系统提醒] 本轮步数即将用完（剩约 \(AgentLoopLimits.maxSteps - step) 步）。请尽快收尾：能回答就直接给出结论，不要再开新的工具链。"))
            }
            let noTools = forceFinishReason != nil
                || step >= AgentLoopLimits.maxSteps - 2

            let earlyBox = EarlyToolBox()
            activeEarlyBox = earlyBox
            var result: TransportResult?
            var halvings = 0
            let failedUsage = FailedUsageBox()
            resetStreaming(sessionID: sessionID)
            while result == nil {
                let requestMessages = historyWire + turnWire
                let estimatedPrompt = AgentWire.estimateTokens(system)
                    + (noTools ? 0 : schemaTokens)
                    + requestMessages.reduce(0) {
                        $0 + AgentWire.estimateTokens($1)
                    }
                do {
                    result = try await LLMTransport.request(
                        provider: provider, apiKey: apiKey,
                        system: system, messages: requestMessages,
                        tools: noTools ? [] : ToolEngine.registry,
                        estimatedPromptTokens: estimatedPrompt,
                        onFailedAttempt: { prompt, completion, countInStore in
                            failedUsage.add(
                                prompt: prompt, completion: completion,
                                countInStore: countInStore)
                        },
                        onText: { [weak self] delta in
                            self?.appendStreamingDelta(delta)
                        },
                        onToolCallReady: { [weak self] call in
                            guard !noTools, let self else { return }
                            self.startEarlyTool(
                                call, box: earlyBox,
                                guardState: guardState)
                        })
                } catch is CancellationError {
                    usageTotal += failedUsage.fold { [weak self] p, c in
                        self?.addUsage(model: provider.model,
                                       prompt: p, completion: c)
                    }
                    finishStopped(sessionID: sessionID)
                    return
                } catch let error as TransportError {
                    if case .contextTooLong = error, halvings < 3 {
                        failedUsage.add(prompt: estimatedPrompt,
                                        completion: 0,
                                        countInStore: false)
                        halvings += 1
                        historyBudget = max(1_000, historyBudget / 2)
                        let hadImages = turnWire.contains {
                            !$0.images.isEmpty
                        }
                        let shrunk = AgentWire.shrinkForContext(
                            historyWire: &historyWire,
                            turnWire: &turnWire,
                            budgetTokens: historyBudget)
                        if hadImages { stripImagesFromWire() }
                        log("info", "上下文超限，历史预算减半至约 \(historyBudget) token 重试（第 \(halvings) 次）")
                        if shrunk { continue }
                    }
                    usageTotal += failedUsage.fold { [weak self] p, c in
                        self?.addUsage(model: provider.model,
                                       prompt: p, completion: c)
                    }
                    finishWithAssistant(
                        sessionID: sessionID,
                        text: "出错：\(error.localizedDescription)")
                    return
                } catch {
                    usageTotal += failedUsage.fold { [weak self] p, c in
                        self?.addUsage(model: provider.model,
                                       prompt: p, completion: c)
                    }
                    finishWithAssistant(
                        sessionID: sessionID,
                        text: "出错：\(error.localizedDescription)")
                    return
                }
            }
            guard var response = result else { return }
            usageTotal += failedUsage.fold { [weak self] p, c in
                self?.addUsage(model: provider.model, prompt: p,
                               completion: c)
            }
            response.toolCalls = LLMTransport.sanitizedToolCalls(
                response.toolCalls, usedIds: &turnUsedCallIds)
            if !firstResponseDone {
                firstResponseDone = true
                stripImagesFromWire()
            }

            // Usage accounting (estimate only the missing side).
            var promptTokens = max(0, response.promptTokens)
            var completionTokens = max(0, response.completionTokens)
            if promptTokens == 0 {
                promptTokens = AgentWire.estimateTokens(system)
                    + (noTools ? 0 : schemaTokens)
                    + (historyWire + turnWire).reduce(0) {
                        $0 + AgentWire.estimateTokens($1)
                    }
            }
            if completionTokens == 0,
               !response.text.isEmpty || !response.toolCalls.isEmpty
                   || !response.reasoningContent.isEmpty {
                completionTokens = AgentWire.estimateTokens(response.text)
                    + AgentWire.estimateTokens(response.reasoningContent)
                    + response.toolCalls.reduce(0) {
                        $0 + AgentWire.estimateTokens($1.name)
                            + AgentWire.estimateTokens($1.argumentsJSON)
                    }
            }
            usageTotal += promptTokens + completionTokens
            addUsage(model: provider.model, prompt: promptTokens,
                     completion: completionTokens)
            var budgetJustCrossed = false
            if usageTotal >= AgentLoopLimits.turnTokenHardBudget,
               forceFinishReason == nil {
                forceFinishReason = "budget"
                budgetJustCrossed = true
            }

            if !response.streamComplete {
                var text = response.text
                if text.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty {
                    text = "（流式输出中断，未收到完整回复。需要继续就发「继续」。）"
                } else if !text.contains("流式输出中断") {
                    text += "\n\n[流式输出中断，回复未完成，工具未执行。需要继续就发「继续」。]"
                }
                if earlyBox.startedCount > 0 {
                    earlyBox.cancelAll()
                    text += "\n\n[注：边说边干已提前启动 \(earlyBox.startedCount) 个工具，未完成的已请求取消；已完成的副作用无法撤销，结果未喂回模型。]"
                }
                finishWithAssistant(sessionID: sessionID, text: text)
                return
            }
            if !response.text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
                || !response.toolCalls.isEmpty {
                emptyRetries = 0
            }

            let reason = response.finishReason.lowercased()
            let truncated = reason == "length" || reason == "max_tokens"
            if reason == "content_filter" || reason == "refusal" {
                var text = response.text.isEmpty
                    ? "模型拒绝了这次请求（finishReason: \(response.finishReason)），没有生成内容。"
                    : response.text + "\n\n[输出被内容策略中断]"
                if earlyBox.startedCount > 0 {
                    earlyBox.cancelAll()
                    text += "\n\n[注：边说边干已提前启动 \(earlyBox.startedCount) 个工具，未完成的已请求取消；已完成的副作用无法撤销，结果未喂回模型。]"
                }
                finishWithAssistant(sessionID: sessionID, text: text)
                return
            }
            if truncated, !response.toolCalls.isEmpty {
                var text = (response.text.isEmpty
                    ? "" : response.text + "\n\n")
                    + "[输出达到长度上限，工具调用参数被截断，未执行。需要继续就发「继续」。]"
                if earlyBox.startedCount > 0 {
                    earlyBox.cancelAll()
                    text += "\n\n[注：边说边干已提前启动 \(earlyBox.startedCount) 个参数完整的工具，未完成的已请求取消；已完成的副作用无法撤销，结果未喂回模型。]"
                }
                finishWithAssistant(sessionID: sessionID, text: text)
                return
            }
            if response.toolCalls.isEmpty {
                if response.text.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty {
                    if emptyRetries < 1,
                       step < AgentLoopLimits.maxSteps - 1 {
                        emptyRetries += 1
                        turnWire.append(WireMessage(
                            role: "user",
                            text: "[系统提醒] 上一条回复是空的。请直接回答，或调用工具获取所需数据。"))
                        continue
                    }
                    finishWithAssistant(
                        sessionID: sessionID,
                        text: "（模型返回了空回复，没有生成内容。换个说法再试一次。）")
                    return
                }
                let text = truncated
                    ? response.text
                        + "\n\n[输出达到长度上限被截断。需要继续就发「继续」。]"
                    : response.text
                finishWithAssistant(sessionID: sessionID, text: text)
                return
            }
            if noTools {
                let text = response.text.isEmpty
                    ? "（已达本轮上限，先停在这里。需要继续就发「继续」。）"
                    : response.text
                finishWithAssistant(sessionID: sessionID, text: text)
                return
            }

            // Persist the assistant tool-call step before executing.
            let callTitles = response.toolCalls.map {
                ToolTitles.title(name: $0.name,
                                 argumentsJSON: $0.argumentsJSON)
            }
            let records = response.toolCalls.enumerated().map {
                index, call in
                ToolCallRecord(
                    id: call.id, name: call.name,
                    title: callTitles[index],
                    argumentsJSON: AgentWire.stubLargeArguments(
                        call.argumentsJSON),
                    status: "running",
                    thoughtSignature: call.thoughtSignature.isEmpty
                        ? nil : call.thoughtSignature)
            }
            var assistantMessage = ChatMessage(
                sessionID: sessionID, role: .assistant,
                content: response.text,
                toolRecords: records.map {
                    ToolExecutionRecord(
                        callID: $0.id, name: $0.name, title: $0.title,
                        detail: $0.status, elapsedMs: 0, succeeded: true)
                },
                toolCalls: records,
                reasoningContent: response.reasoningContent,
                reasoningSignature: response.reasoningSignature)
            if let streamingMessageID {
                assistantMessage.id = streamingMessageID
            }
            replaceStreamingMessage(with: assistantMessage,
                                    sessionID: sessionID)
            var assistantWire = WireMessage(
                role: "assistant", text: response.text,
                toolCalls: response.toolCalls)
            assistantWire.reasoningContent = response.reasoningContent
            assistantWire.reasoningSignature = response.reasoningSignature
            turnWire.append(assistantWire)
            touchSession(sessionID)
            persistSession(id: sessionID)

            if budgetJustCrossed {
                for call in response.toolCalls {
                    if let early = earlyBox.pop(
                        name: call.name,
                        argumentsJSON: call.argumentsJSON),
                       !early.verdict.blocked {
                        let outcome = await early.task.value
                        appendToolResult(
                            sessionID: sessionID, turnWire: &turnWire,
                            assistantMessageID: assistantMessage.id,
                            call: call,
                            text: ToolEngine.capResult(outcome.text)
                                + "\n[边说边干提前执行，本轮 token 已达硬预算上限]",
                            status: outcome.isError ? "error" : "done",
                            durationMs: Int(
                                Date().timeIntervalSince(early.started)
                                    * 1000),
                            imagePaths: outcome.imagePaths)
                    } else {
                        appendToolResult(
                            sessionID: sessionID, turnWire: &turnWire,
                            assistantMessageID: assistantMessage.id,
                            call: call,
                            text: "（本轮 token 已达硬预算上限 \(AgentLoopLimits.turnTokenHardBudget)，未执行）",
                            status: "blocked", durationMs: 0)
                    }
                }
                turnWire.append(WireMessage(
                    role: "user",
                    text: AgentWire.forceFinishReminder("budget")))
                persistSession(id: sessionID)
                continue
            }

            let executable = Array(response.toolCalls.prefix(
                AgentLoopLimits.maxToolCallsPerStep))
            let overflow = Array(response.toolCalls.dropFirst(
                AgentLoopLimits.maxToolCallsPerStep))
            var askQuestion: String?
            var stoppedMidStep = false

            for (index, call) in executable.enumerated() {
                if stopRequested || Task.isCancelled {
                    stoppedMidStep = true
                    for remaining in executable[index...] {
                        appendToolResult(
                            sessionID: sessionID, turnWire: &turnWire,
                            assistantMessageID: assistantMessage.id,
                            call: remaining, text: "（已停止，未执行）",
                            status: "blocked", durationMs: 0)
                    }
                    break
                }
                let title = callTitles[index]
                let early = earlyBox.pop(
                    name: call.name, argumentsJSON: call.argumentsJSON)
                let verdict = early?.verdict ?? guardState.check(
                    name: call.name, argumentsJSON: call.argumentsJSON)
                if verdict.blocked {
                    blockTotal += 1
                    appendToolResult(
                        sessionID: sessionID, turnWire: &turnWire,
                        assistantMessageID: assistantMessage.id,
                        call: call, text: verdict.blockMessage,
                        status: "blocked", durationMs: 0)
                    if blockTotal
                        >= AgentLoopLimits.blockForceFinishLimit {
                        for remaining in executable[(index + 1)...] {
                            appendToolResult(
                                sessionID: sessionID,
                                turnWire: &turnWire,
                                assistantMessageID: assistantMessage.id,
                                call: remaining,
                                text: "（拦截已达上限，本轮强制收尾，未执行）",
                                status: "blocked", durationMs: 0)
                        }
                        if forceFinishReason == nil {
                            forceFinishReason = "blocks"
                        }
                        break
                    }
                    continue
                }

                currentToolTitle = title
                let started = early?.started ?? Date()
                let outcome: ToolOutcome
                if let early {
                    outcome = await early.task.value
                } else {
                    outcome = await AgentWire.executeWithWatchdog(
                        name: call.name,
                        argumentsJSON: call.argumentsJSON)
                }
                let durationMs = Int(
                    Date().timeIntervalSince(started) * 1000)
                currentToolTitle = nil

                var resultText = ToolEngine.capResult(outcome.text)
                if let warning = verdict.warning {
                    resultText += "\n" + warning
                }
                appendToolResult(
                    sessionID: sessionID, turnWire: &turnWire,
                    assistantMessageID: assistantMessage.id,
                    call: call, text: resultText,
                    status: outcome.isError ? "error" : "done",
                    durationMs: durationMs,
                    imagePaths: outcome.imagePaths)
                log("info", "tool \(call.name)「\(title)」\(durationMs)ms"
                    + (outcome.isError ? " 失败" : ""))
                if let question = outcome.askQuestion {
                    askQuestion = question
                    for remaining in executable[(index + 1)...] {
                        appendToolResult(
                            sessionID: sessionID, turnWire: &turnWire,
                            assistantMessageID: assistantMessage.id,
                            call: remaining,
                            text: "（已向用户提问，本轮结束，未执行）",
                            status: "blocked", durationMs: 0)
                    }
                    break
                }
            }
            for call in overflow {
                if let early = earlyBox.pop(
                    name: call.name, argumentsJSON: call.argumentsJSON),
                   !early.verdict.blocked {
                    let outcome = await early.task.value
                    appendToolResult(
                        sessionID: sessionID, turnWire: &turnWire,
                        assistantMessageID: assistantMessage.id,
                        call: call,
                        text: ToolEngine.capResult(outcome.text)
                            + "\n[边说边干提前执行，超出单步上限]",
                        status: outcome.isError ? "error" : "done",
                        durationMs: Int(
                            Date().timeIntervalSince(early.started)
                                * 1000),
                        imagePaths: outcome.imagePaths)
                } else {
                    appendToolResult(
                        sessionID: sessionID, turnWire: &turnWire,
                        assistantMessageID: assistantMessage.id,
                        call: call,
                        text: "已拦截：单步工具调用超过 \(AgentLoopLimits.maxToolCallsPerStep) 个，本次未执行。请分步调用。",
                        status: "blocked", durationMs: 0)
                }
            }
            touchSession(sessionID)
            persistSession(id: sessionID)

            if stoppedMidStep {
                finishStopped(sessionID: sessionID)
                return
            }
            if let askQuestion {
                finishWithAssistant(sessionID: sessionID,
                                    text: askQuestion)
                return
            }
            if blockTotal >= AgentLoopLimits.blockForceFinishLimit,
               forceFinishReason == nil {
                forceFinishReason = "blocks"
            }
            if let forceFinishReason {
                turnWire.append(WireMessage(
                    role: "user",
                    text: AgentWire.forceFinishReminder(
                        forceFinishReason)))
            }
        }

        finishWithAssistant(
            sessionID: sessionID,
            text: "（已达单轮步数上限 \(AgentLoopLimits.maxSteps)，先停在这里。需要继续就发「继续」。）")
    }

    private func startEarlyTool(_ call: WireToolCall,
                                box: EarlyToolBox,
                                guardState: RepeatGuard) {
        guard !stopRequested,
              box.startedCount < AgentLoopLimits.maxToolCallsPerStep
        else { return }
        let name = call.name.trimmingCharacters(in: .whitespaces)
        guard AgentLoopLimits.earlyToolNames.contains(name) else {
            return
        }
        let verdict = guardState.check(
            name: name, argumentsJSON: call.argumentsJSON)
        let title = ToolTitles.title(name: name,
                                     argumentsJSON: call.argumentsJSON)
        if verdict.blocked {
            box.enqueue(EarlyToolBox.Entry(
                task: Task {
                    ToolOutcome(text: verdict.blockMessage, isError: true)
                },
                started: Date(), verdict: verdict),
                name: name, argumentsJSON: call.argumentsJSON)
            return
        }
        currentToolTitle = title
        let argumentsJSON = call.argumentsJSON
        let task = Task { @MainActor [weak self] in
            let outcome = await AgentWire.executeWithWatchdog(
                name: name, argumentsJSON: argumentsJSON)
            if self?.currentToolTitle == title {
                self?.currentToolTitle = nil
            }
            return outcome
        }
        box.enqueue(EarlyToolBox.Entry(task: task, started: Date(),
                                       verdict: verdict),
                    name: name, argumentsJSON: argumentsJSON)
    }

    // MARK: Message mutation helpers

    private func appendMessage(_ message: ChatMessage, to id: UUID) {
        guard let index = sessionIndex(id) else { return }
        sessions[index].messages.append(message)
    }

    private func touchSession(_ id: UUID) {
        guard let index = sessionIndex(id) else { return }
        sessions[index].updatedAt = .now
        let session = sessions[index]
        sessions.remove(at: index)
        sessions.insert(session, at: 0)
    }

    private func resetStreaming(sessionID: UUID) {
        streamingBuffer = ""
        streamingSessionID = sessionID
        lastStreamPublish = .distantPast
        if let streamingMessageID,
           let index = sessionIndex(sessionID),
           let messageIndex = sessions[index].messages.firstIndex(
               where: { $0.id == streamingMessageID }) {
            sessions[index].messages[messageIndex].content = ""
            sessions[index].messages[messageIndex].isStreaming = true
        }
    }

    private func appendStreamingDelta(_ delta: String) {
        guard let sessionID = streamingSessionID else { return }
        streamingBuffer += delta
        let now = Date()
        let interval = streamingBuffer.count > 30_000 ? 0.3 : 0.08
        guard now.timeIntervalSince(lastStreamPublish) >= interval
        else { return }
        lastStreamPublish = now
        publishStreaming(sessionID: sessionID)
    }

    private func publishStreaming(sessionID: UUID) {
        guard let index = sessionIndex(sessionID) else { return }
        if let streamingMessageID,
           let messageIndex = sessions[index].messages.firstIndex(
               where: { $0.id == streamingMessageID }) {
            sessions[index].messages[messageIndex].content =
                streamingBuffer
            sessions[index].messages[messageIndex].isStreaming = true
        } else {
            let message = ChatMessage(
                sessionID: sessionID, role: .assistant,
                content: streamingBuffer, isStreaming: true)
            streamingMessageID = message.id
            sessions[index].messages.append(message)
        }
    }

    private func replaceStreamingMessage(with message: ChatMessage,
                                         sessionID: UUID) {
        guard let index = sessionIndex(sessionID) else { return }
        if let streamingMessageID,
           let messageIndex = sessions[index].messages.firstIndex(
               where: { $0.id == streamingMessageID }) {
            var message = message
            message.id = streamingMessageID
            sessions[index].messages[messageIndex] = message
        } else {
            sessions[index].messages.append(message)
        }
        streamingMessageID = nil
        streamingBuffer = ""
    }

    private func finishWithAssistant(sessionID: UUID, text: String) {
        let message = ChatMessage(sessionID: sessionID, role: .assistant,
                                  content: text)
        replaceStreamingMessage(with: message, sessionID: sessionID)
        touchSession(sessionID)
        persistSession(id: sessionID)
    }

    private func finishStopped(sessionID: UUID) {
        let partial = streamingBuffer.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !partial.isEmpty {
            finishWithAssistant(
                sessionID: sessionID,
                text: streamingBuffer + "\n\n[已停止，回复未完成。]")
        } else {
            // Drop the empty streaming placeholder, leave a note.
            if let streamingMessageID,
               let index = sessionIndex(sessionID) {
                sessions[index].messages.removeAll {
                    $0.id == streamingMessageID
                }
            }
            streamingMessageID = nil
            streamingBuffer = ""
            appendMessage(ChatMessage(
                sessionID: sessionID, role: .system,
                content: "已停止。"), to: sessionID)
            touchSession(sessionID)
            persistSession(id: sessionID)
        }
    }

    private func appendToolResult(
        sessionID: UUID, turnWire: inout [WireMessage],
        assistantMessageID: UUID, call: WireToolCall, text: String,
        status: String, durationMs: Int, imagePaths: [String] = []
    ) {
        turnWire.append(WireMessage(
            role: "tool", text: text, toolCallId: call.id,
            toolName: call.name))
        guard let index = sessionIndex(sessionID) else { return }
        // Update the assistant step's record.
        if let messageIndex = sessions[index].messages.firstIndex(
            where: { $0.id == assistantMessageID }) {
            if let recordIndex = sessions[index]
                .messages[messageIndex].toolCalls.firstIndex(
                    where: { $0.id == call.id }) {
                sessions[index].messages[messageIndex]
                    .toolCalls[recordIndex].status = status
                sessions[index].messages[messageIndex]
                    .toolCalls[recordIndex].durationMs = durationMs
                sessions[index].messages[messageIndex]
                    .toolCalls[recordIndex].resultPreview =
                    String(text.prefix(2000))
            }
            if let recordIndex = sessions[index]
                .messages[messageIndex].toolRecords.firstIndex(
                    where: { $0.callID == call.id }) {
                sessions[index].messages[messageIndex]
                    .toolRecords[recordIndex].detail =
                    String(text.prefix(160))
                sessions[index].messages[messageIndex]
                    .toolRecords[recordIndex].elapsedMs = durationMs
                sessions[index].messages[messageIndex]
                    .toolRecords[recordIndex].succeeded =
                    status != "error" && status != "blocked"
            }
        }
        let attachments = Self.imageAttachmentRecords(
            sessionID: sessionID, paths: imagePaths)
        sessions[index].messages.append(ChatMessage(
            sessionID: sessionID, role: .tool, content: text,
            attachments: attachments,
            toolCallID: call.id, toolName: call.name))
    }

    // MARK: Terminal / external / export

    func runTerminalCommand(_ command: String) {
        let clean = command.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if clean == "clear" {
            terminalLog = ""
            return
        }
        terminalLog += "\nroot@nexus:~# \(clean)\n"
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await runtime.runQuickShell(
                    command: clean, timeoutSeconds: 180)
                if !res.stdout.isEmpty { terminalLog += res.stdout + "\n" }
                if !res.stderr.isEmpty {
                    terminalLog += "[stderr] " + res.stderr + "\n"
                }
                if res.exitCode != 0 {
                    terminalLog += "[退出码 \(res.exitCode)]\n"
                }
            } catch {
                terminalLog += "[error] \(error.localizedDescription)\n"
            }
        }
    }

    func handleIncomingURL(_ url: URL) {
        _ = ISHInbox.shared.handle(url: url)
    }

    func handleExternalPrompt(_ text: String) {
        let sid = createSession(title: String(text.prefix(18)))
        sendMessage(in: sid, text: text)
    }

    func exportBackupJSON() async -> String {
        struct Export: Encodable {
            var app = "NexusAI"
            var format = "pure-v2"
            var exportedAt: String
            var attachmentsIncluded = false
            var note = "不含 API Key（Keychain），附件只含引用。"
            var providers: [ProviderPreset]
            var activeProviderID: String
            var sessions: [ChatSession]
            var memories: [String]
            var soul: String
            var env: [String: String]
            var appearance: String
            var usage: [UsageDay]
            var logs: [String]
        }
        let export = Export(
            exportedAt: ISO8601DateFormatter().string(from: Date()),
            providers: providers, activeProviderID: activeProviderID,
            sessions: sessions, memories: memoryLines, soul: soulPrompt,
            env: envVars, appearance: appearance.rawValue,
            usage: usageDays, logs: logs.map { $0.message })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(export) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    func storageSizeLabel() async -> String {
        let bytes = await sqlite.databaseFileSizeBytes()
        return ByteCountFormatter.string(fromByteCount: bytes,
                                         countStyle: .file)
    }

    func testActiveProvider() async -> String {
        let provider = activeProvider
        let key = KeychainStore.loadAPIKey(for: provider.id)
        guard !key.isEmpty else {
            return "未配置 API Key，先在模型供应商里填入。"
        }
        do {
            // Probe through the exact chat main path
            // (LLMTransport.request: endpoint resolution, body,
            // headers). The old probe used the v2 stream() path
            // with the raw baseURL, which 404s on providers
            // whose baseURL is not a full endpoint (Gemini)
            // while chat itself works.
            let result = try await LLMTransport.request(
                provider: provider, apiKey: key,
                system: "只回复一个字：好",
                messages: [WireMessage(role: "user", text: "ping")],
                tools: [],
                onText: { _ in })
            if !result.text.isEmpty {
                return "连接正常（\(provider.model)）"
            }
            return "连接完成但无内容返回（\(provider.model)）"
        } catch {
            return "连接失败：\(error.localizedDescription)"
        }
    }
}
