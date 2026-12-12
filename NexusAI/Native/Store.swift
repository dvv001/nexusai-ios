import Foundation
import Combine
import UIKit

// NexusAI native data layer (build 24, module A).
//
// Persistence: one JSON file, ApplicationSupport/NexusAI/store.json,
// written atomically (temp file + rename via Data.write .atomic) with
// complete-until-first-unlock file protection. It never contains API
// keys (Keychain only, see Keychain.swift).
//
// Save policy: `save()` is debounced (0.5 s, coalesced) and encodes on a
// serial background queue from a value-type snapshot, so streaming-step
// saves do not jank the UI. Critical paths call `save(force: true)`
// (synchronous, ordered after any queued debounced write); deleteSession
// and importBackup already force internally. Settings screens that mutate
// providers/soul/env/appearance directly should call save(force: true)
// after a confirmed edit. A willResignActive flush is also registered.
//
// Caps (enforced on every mutation and again before persisting):
// 50 sessions (newest updatedAt first), 200 messages per session
// (oldest dropped, leading orphan tool results dropped with them),
// 200 log lines (ring, newest last), 90 usage days, 100 memories,
// soul 4000 chars (legacy parity). Finished tool records with
// argumentsJSON over 8 KB are stubbed in the persisted copy.
//
// Backup: exportBackupData() emits the native format and contains NO
// keys (providers have no key field at all). importBackup(data:)
// accepts that format plus the legacy WebApp backup
// ({app,version,providers:{list:[{baseUrl,apiKey,stream,...}],activeId},
// sessions:[{messages:[{role,content,tool_calls,tool_call_id}]}],
// memory,soul,env,appearance,usage:{total,byModel,byDay}}).
// Legacy keys are written straight to the Keychain and never persisted
// in plaintext; a legacy entry with an explicitly empty apiKey deletes
// any stored key for that provider, while a native entry (no apiKey
// field) leaves the Keychain untouched, so restoring your own native
// backup does not wipe keys. Providers dropped by an import have their
// keys deleted. Fields absent from a backup keep their current values
// (legacy applyBackup semantics); present fields replace.

@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published var sessions: [ChatSession] = []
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

    // Caps.
    private static let maxSessions = 50
    private static let maxMessagesPerSession = 200
    private static let maxLogs = 200
    private static let maxLogLineChars = 500
    private static let maxUsageDays = 90
    private static let maxMemories = 100
    private static let maxMemoryChars = 500
    private static let maxSoulChars = 4000
    private static let maxEnvVars = 100
    private static let maxArgumentsChars = 8192
    private static let maxResultPreviewChars = 4000
    private static let maxImportBytes = 50 * 1024 * 1024
    private static let debounceSeconds: Double = 0.5

    private var pendingSave: DispatchWorkItem?
    private let writerQueue = DispatchQueue(label: "com.nexusai.store.writer", qos: .utility)
    private var resignObserver: NSObjectProtocol?

    private init() {
        loadFromDisk()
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

    // MARK: - Persisted shape

    /// On-disk shape. Deliberately separate from the backup shape so the
    /// two can evolve independently; both are key-free.
    nonisolated private struct PersistedState: Codable, Equatable {
        var version: Int = 1
        var sessions: [ChatSession] = []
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

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            sessions = try c.decodeIfPresent([ChatSession].self, forKey: .sessions) ?? []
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

    private func loadFromDisk() {
        let url = AppStore.storeFileURL
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            apply(AppStore.normalized(PersistedState()))
            return
        }
        do {
            let decoded = try JSONDecoder().decode(PersistedState.self, from: data)
            apply(AppStore.normalized(decoded))
        } catch {
            // Never silently destroy a corrupt store: park it next to the
            // live file for manual recovery, then start from defaults.
            let stamp = Int(Date().timeIntervalSince1970)
            let parked = AppStore.storeDirectoryURL
                .appendingPathComponent("store.corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: url, to: parked)
            apply(AppStore.normalized(PersistedState()))
            appendLog("store.json 解析失败，已备份为 \(parked.lastPathComponent) 并重置", persist: false)
            save(force: true)
        }
    }

    // MARK: - Save

    /// Debounced save by default; `force: true` writes synchronously
    /// before returning. Returns false only for a failed forced write
    /// (debounced writes report through `lastSaveError`).
    @discardableResult
    func save(force: Bool = false) -> Bool {
        if force {
            pendingSave?.cancel()
            pendingSave = nil
            let before = snapshot()
            let state = AppStore.normalized(before)
            if state != before { apply(state) }
            // Sync on the serial writer queue: any already-queued
            // debounced write of an older snapshot lands first, so it
            // can never overwrite this newer forced write.
            let result = writerQueue.sync { Result { try AppStore.write(state) } }
            let ok: Bool
            let failure: String?
            switch result {
            case .success: ok = true; failure = nil
            case .failure(let error): ok = false; failure = error.localizedDescription
            }
            if ok {
                lastSaveError = nil
            } else {
                lastSaveError = failure
                appendLog("保存失败：\(failure ?? "未知错误")", persist: false)
            }
            return ok
        }

        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.pendingSave = nil
                let before = self.snapshot()
                let state = AppStore.normalized(before)
                if state != before { self.apply(state) }
                self.writerQueue.async { [weak self] in
                    do {
                        try AppStore.write(state)
                        Task { @MainActor [weak self] in self?.lastSaveError = nil }
                    } catch {
                        let message = error.localizedDescription
                        Task { @MainActor [weak self] in
                            self?.lastSaveError = message
                            self?.appendLog("保存失败：\(message)", persist: false)
                        }
                    }
                }
            }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AppStore.debounceSeconds, execute: work)
        return true
    }

    /// Encode + atomic write. Runs on the writer queue; `state` is a
    /// value-type snapshot, so no main-actor state is touched here.
    nonisolated private static func write(_ state: PersistedState) throws {
        try FileManager.default.createDirectory(at: storeDirectoryURL,
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: storeFileURL,
                       options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // MARK: - Normalization / caps

    private static func normalized(_ input: PersistedState) -> PersistedState {
        var s = input

        // Providers: dedupe ids, guarantee at least the legacy default,
        // guarantee a valid active id.
        var seenProviderIds = Set<String>()
        s.providers = s.providers.filter { p in
            guard !p.id.isEmpty, !seenProviderIds.contains(p.id) else { return false }
            seenProviderIds.insert(p.id)
            return true
        }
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
            if s.providers[i].name.trimmingCharacters(in: .whitespaces).isEmpty {
                s.providers[i].name = "未命名服务商"
            }
        }
        if !s.providers.contains(where: { $0.id == s.activeProviderId }) {
            s.activeProviderId = s.providers[0].id
        }

        // Sessions: dedupe, newest first, cap count and per-session size.
        var seenSessionIds = Set<String>()
        s.sessions = s.sessions.filter { sess in
            guard !sess.id.isEmpty, !seenSessionIds.contains(sess.id) else { return false }
            seenSessionIds.insert(sess.id)
            return true
        }
        s.sessions.sort { $0.updatedAt > $1.updatedAt }
        if s.sessions.count > maxSessions {
            s.sessions = Array(s.sessions.prefix(maxSessions))
        }
        for i in s.sessions.indices {
            s.sessions[i].messages = cappedMessages(s.sessions[i].messages)
        }

        s.soul = String(s.soul.prefix(maxSoulChars))
        s.memories = Array(s.memories
            .map { String($0.prefix(maxMemoryChars)) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(maxMemories))
        s.envVars = validEnv(s.envVars)
        if !["system", "light", "dark"].contains(s.appearance) { s.appearance = "system" }
        s.usage = cappedUsage(s.usage)
        s.logs = Array(s.logs.suffix(maxLogs))
        return s
    }

    private static func cappedMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        var out = messages
        if out.count > maxMessagesPerSession {
            out = Array(out.suffix(maxMessagesPerSession))
            // A slice can start mid tool-exchange; leading tool results
            // would be orphans for the next API request, drop them.
            while let first = out.first, first.role == "tool" {
                out.removeFirst()
            }
        }
        for i in out.indices {
            for j in out[i].toolCalls.indices {
                var record = out[i].toolCalls[j]
                if record.status != "running",
                   record.argumentsJSON.count > maxArgumentsChars {
                    record.argumentsJSON =
                        "{\"_stubbed\":true,\"originalChars\":\(record.argumentsJSON.count)}"
                }
                if let preview = record.resultPreview,
                   preview.count > maxResultPreviewChars {
                    record.resultPreview = String(preview.prefix(maxResultPreviewChars))
                }
                out[i].toolCalls[j] = record
            }
        }
        return out
    }

    private static func cappedUsage(_ days: [UsageDay]) -> [UsageDay] {
        var byDay: [String: UsageDay] = [:]
        for var d in days where isValidDayKey(d.day) {
            d.promptTokens = max(0, d.promptTokens)
            d.completionTokens = max(0, d.completionTokens)
            d.byModel = d.byModel.filter { $0.value > 0 }
            if var existing = byDay[d.day] {
                existing.promptTokens += d.promptTokens
                existing.completionTokens += d.completionTokens
                for (model, n) in d.byModel {
                    existing.byModel[model, default: 0] += n
                }
                byDay[d.day] = existing
            } else {
                byDay[d.day] = d
            }
        }
        let sorted = byDay.values.sorted { $0.day < $1.day }
        return Array(sorted.suffix(maxUsageDays))
    }

    private static func isValidDayKey(_ day: String) -> Bool {
        // "yyyy-MM-dd" with plausible month/day ranges.
        let parts = day.split(separator: "-")
        guard parts.count == 3, parts[0].count == 4,
              let month = Int(parts[1]), (1...12).contains(month),
              let dom = Int(parts[2]), (1...31).contains(dom),
              Int(parts[0]) != nil else { return false }
        return true
    }

    static func validEnv(_ env: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for key in env.keys.sorted() {
            guard out.count < maxEnvVars, isValidEnvName(key),
                  let value = env[key] else { continue }
            out[key] = value
        }
        return out
    }

    private static func isValidEnvName(_ name: String) -> Bool {
        // ^[A-Za-z_][A-Za-z0-9_]*$ without regex (legacy ENV_NAME_RE).
        guard let first = name.first,
              first == "_" || (first.isLetter && first.isASCII) else { return false }
        return name.allSatisfy { ch in
            ch == "_" || (ch.isASCII && (ch.isLetter || ch.isNumber))
        }
    }

    // MARK: - Sessions

    func session(id: String) -> ChatSession? {
        return sessions.first { $0.id == id }
    }

    func upsertSession(_ s: ChatSession) {
        var copy = s
        copy.messages = AppStore.cappedMessages(copy.messages)
        if let idx = sessions.firstIndex(where: { $0.id == copy.id }) {
            sessions[idx] = copy
        } else {
            sessions.insert(copy, at: 0)
        }
        sessions.sort { $0.updatedAt > $1.updatedAt }
        if sessions.count > AppStore.maxSessions {
            sessions = Array(sessions.prefix(AppStore.maxSessions))
        }
        save()
    }

    func deleteSession(id: String) {
        sessions.removeAll { $0.id == id }
        save(force: true)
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
    func deleteMessage(sessionId: String, messageId: String) {
        guard let si = sessions.firstIndex(where: { $0.id == sessionId }),
              let target = sessions[si].messages
                .first(where: { $0.id == messageId }) else { return }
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
        sessions[si].messages = messages
        sessions[si].updatedAt = ChatSession.nowMs()
        save(force: true)
    }

    // MARK: - Providers

    func activeProvider() -> ProviderConfig? {
        return providers.first { $0.id == activeProviderId } ?? providers.first
    }

    /// Convenience beyond the contract: removes a provider and its
    /// Keychain key together, keeping at least one provider.
    func deleteProvider(id: String) {
        guard providers.count > 1 else { return }
        providers.removeAll { $0.id == id }
        KeychainStore.delete(providerId: id)
        if activeProviderId == id {
            activeProviderId = providers.first?.id ?? ""
        }
        save(force: true)
    }

    // MARK: - Usage

    func addUsage(model: String, prompt: Int, completion: Int) {
        let p = max(0, prompt)
        let c = max(0, completion)
        guard p + c > 0 else { return }
        let name = model.trimmingCharacters(in: .whitespaces).isEmpty ? "未知模型" : model
        let day = AppStore.todayKey()
        if let idx = usage.firstIndex(where: { $0.day == day }) {
            usage[idx].promptTokens += p
            usage[idx].completionTokens += c
            usage[idx].byModel[name, default: 0] += p + c
        } else {
            usage.append(UsageDay(day: day, promptTokens: p, completionTokens: c,
                                  byModel: [name: p + c]))
        }
        usage = AppStore.cappedUsage(usage)
        save()
    }

    func clearUsage() {
        usage = []
        save(force: true)
    }

    private static func todayKey() -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d",
                      comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    // MARK: - Logs

    func log(_ s: String) {
        appendLog(s, persist: true)
    }

    func clearLogs() {
        logs = []
        save(force: true)
    }

    private func appendLog(_ s: String, persist: Bool) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        let line = formatter.string(from: Date()) + " " + s
        logs.append(String(line.prefix(AppStore.maxLogLineChars)))
        if logs.count > AppStore.maxLogs {
            logs = Array(logs.suffix(AppStore.maxLogs))
        }
        if persist { save() }
    }

    // MARK: - Env

    /// "export K='v' K2='v2'; " prefix for shell execution, or "".
    /// Values are single-quote escaped; names were validated on save.
    func envPrefix() -> String {
        let env = AppStore.validEnv(envVars)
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

extension AppStore {
    nonisolated enum BackupError: Error, LocalizedError {
        case tooLarge
        case notJSON
        case notNexusAIBackup
        case unrecognized
        case saveFailed(String)

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "备份文件过大（上限 50 MB）"
            case .notJSON: return "不是有效的 JSON 文件"
            case .notNexusAIBackup: return "不是 NexusAI 备份文件"
            case .unrecognized: return "备份里没有可识别的数据"
            case .saveFailed(let detail):
                return "已导入到内存，但落盘失败：\(detail)"
            }
        }
    }

    /// Native backup shape. Providers carry no key field, so an export
    /// structurally cannot contain an API key. `memory` (not `memories`)
    /// and the providers {list, activeId} wrapper mirror the legacy
    /// backup keys; `usage` is the native per-day array.
    nonisolated private struct BackupFile: Codable {
        struct ProviderList: Codable {
            var list: [ProviderConfig]
            var activeId: String
        }
        var app: String = "NexusAI"
        var version: Int = 24
        var format: String = "native"
        var exportedAt: String
        var providers: ProviderList
        var sessions: [ChatSession]
        var memory: [String]
        var soul: String
        var env: [String: String]
        var appearance: String
        var usage: [UsageDay]
        var logs: [String]
    }

    func exportBackupData() -> Data {
        let state = AppStore.normalized(snapshot())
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
        // Encoding these value types cannot realistically fail; return
        // empty data rather than trapping if it somehow does.
        return (try? encoder.encode(backup)) ?? Data()
    }

    /// Accepts a native export and a legacy WebApp backup. Parsing is
    /// done with JSONSerialization (not Codable) because the two formats
    /// differ in field names and shapes, and a single malformed entry
    /// should not reject the whole file.
    func importBackup(data: Data) throws {
        guard data.count <= AppStore.maxImportBytes else { throw BackupError.tooLarge }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw BackupError.notJSON
        }
        guard let root = parsed as? [String: Any] else { throw BackupError.notJSON }
        if let app = root["app"] as? String, app != "NexusAI" {
            throw BackupError.notNexusAIBackup
        }
        let knownKeys = ["providers", "sessions", "memory", "memories",
                         "soul", "env", "appearance", "usage", "logs"]
        guard knownKeys.contains(where: { root[$0] != nil }) else {
            throw BackupError.unrecognized
        }

        var next = snapshot()
        // (providerId, key) pairs from legacy entries; nil key means the
        // entry explicitly carried an empty apiKey -> delete stored key.
        var keyActions: [(String, String?)] = []
        var replacedProviderIds: Set<String>?

        if let rawProviders = root["providers"] {
            let converted = AppStore.convertProviders(rawProviders)
            if !converted.list.isEmpty {
                replacedProviderIds = Set(converted.list.map { $0.id })
                keyActions = converted.keyActions
                next.providers = converted.list
                next.activeProviderId = converted.activeId ?? converted.list[0].id
            }
        }
        if let rawSessions = root["sessions"] as? [Any] {
            next.sessions = rawSessions.compactMap { AppStore.convertSession($0) }
        }
        if let rawMemory = (root["memory"] ?? root["memories"]) as? [Any] {
            next.memories = rawMemory.compactMap { $0 as? String }
        }
        if let rawSoul = root["soul"] as? String {
            next.soul = rawSoul
        }
        if let rawEnv = root["env"] as? [String: Any] {
            var env: [String: String] = [:]
            for (k, v) in rawEnv {
                if let s = v as? String { env[k] = s }
                else if let n = v as? NSNumber { env[k] = n.stringValue }
            }
            next.envVars = env
        }
        if let rawAppearance = root["appearance"] as? String {
            next.appearance = rawAppearance
        }
        if let rawUsage = root["usage"] {
            if let converted = AppStore.convertUsage(rawUsage) {
                next.usage = converted
            }
        }
        if let rawLogs = root["logs"] as? [Any] {
            next.logs = rawLogs.compactMap { entry -> String? in
                if let s = entry as? String { return s }
                // Legacy log entries: {t: ms, type: String, text: String}.
                if let dict = entry as? [String: Any],
                   let text = dict["text"] as? String {
                    let type = dict["type"] as? String ?? "info"
                    return "[\(type)] \(text)"
                }
                return nil
            }
        }

        let oldProviderIds = Set(providers.map { $0.id })
        apply(AppStore.normalized(next))

        // Keychain changes happen only after the whole file parsed and
        // normalized, so a bad backup cannot half-apply secrets.
        if let kept = replacedProviderIds {
            for removedId in oldProviderIds.subtracting(kept) {
                KeychainStore.delete(providerId: removedId)
            }
        }
        for (providerId, key) in keyActions {
            if let key = key {
                KeychainStore.set(key: key, providerId: providerId)
            } else {
                KeychainStore.delete(providerId: providerId)
            }
        }

        appendLog("导入备份（服务商 \(providers.count) 个，会话 \(sessions.count) 个）",
                  persist: false)
        if !save(force: true) {
            throw BackupError.saveFailed(lastSaveError ?? "未知错误")
        }
    }

    // MARK: Legacy / flexible conversion helpers

    private static func stringValue(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func doubleValue(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func intValue(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private static func boolValue(_ v: Any?) -> Bool? {
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String {
            if s == "true" { return true }
            if s == "false" { return false }
        }
        return nil
    }

    /// Normalize a timestamp to milliseconds. Legacy is already ms;
    /// a seconds-since-1970 value (< 1e11) is scaled up.
    private static func msValue(_ v: Any?) -> Double? {
        guard let d = doubleValue(v), d > 0 else { return nil }
        return d < 100_000_000_000 ? d * 1000 : d
    }

    private static func convertProviders(_ raw: Any)
        -> (list: [ProviderConfig], activeId: String?, keyActions: [(String, String?)]) {
        var rawList: [Any] = []
        var activeId: String?
        if let dict = raw as? [String: Any] {
            rawList = dict["list"] as? [Any] ?? []
            activeId = dict["activeId"] as? String
        } else if let array = raw as? [Any] {
            rawList = array
        }

        var list: [ProviderConfig] = []
        var keyActions: [(String, String?)] = []
        for entry in rawList {
            guard let p = entry as? [String: Any] else { continue }
            let id = stringValue(p["id"]) ?? UUID().uuidString
            let baseURL = stringValue(p["baseURL"]) ?? stringValue(p["baseUrl"]) ?? ""
            var kind = stringValue(p["kind"]) ?? ""
            if kind != "openai" && kind != "anthropic" {
                // Legacy entries have no kind; infer from the endpoint.
                let lower = baseURL.lowercased()
                kind = (lower.contains("anthropic") || lower.hasSuffix("/messages"))
                    ? "anthropic" : "openai"
            }
            list.append(ProviderConfig(
                id: id,
                name: stringValue(p["name"]) ?? "未命名服务商",
                baseURL: baseURL,
                model: stringValue(p["model"]) ?? "",
                kind: kind,
                streaming: boolValue(p["streaming"]) ?? boolValue(p["stream"]) ?? true))
            // Only legacy entries carry a key field at all. Its mere
            // presence (even empty) is an explicit statement about the
            // secret; absence (native backup) leaves Keychain alone.
            if let rawKey = p["apiKey"] ?? p["api_key"] {
                let key = (stringValue(rawKey) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                keyActions.append((id, key.isEmpty ? nil : key))
            }
        }
        return (list, activeId, keyActions)
    }

    private static func convertSession(_ raw: Any) -> ChatSession? {
        guard let s = raw as? [String: Any] else { return nil }
        let created = msValue(s["createdAt"]) ?? ChatSession.nowMs()
        let updated = msValue(s["updatedAt"]) ?? created
        var messages: [ChatMessage] = []
        if let rawMessages = s["messages"] as? [Any] {
            messages = convertMessages(rawMessages, sessionCreatedAt: created)
        } else if let turns = s["turns"] as? [Any] {
            // Pre-single-agent sessions: {task, finalText|output|summary}.
            for turn in turns {
                guard let t = turn as? [String: Any] else { continue }
                if let task = stringValue(t["task"]), !task.isEmpty {
                    messages.append(ChatMessage(role: "user", text: task,
                                                createdAt: created))
                }
                let text = stringValue(t["finalText"]) ?? stringValue(t["output"])
                    ?? stringValue(t["summary"])
                if let text = text, !text.isEmpty {
                    messages.append(ChatMessage(role: "assistant",
                                                text: String(text.prefix(4000)),
                                                createdAt: created))
                }
            }
        }
        return ChatSession(
            id: stringValue(s["id"]) ?? UUID().uuidString,
            title: stringValue(s["title"]) ?? "新对话",
            createdAt: created,
            updatedAt: updated,
            messages: messages)
    }

    /// Handles both native messages ({text, toolCalls, toolCallId}) and
    /// legacy OpenAI-shaped ones ({content, tool_calls, tool_call_id}).
    private static func convertMessages(_ raw: [Any],
                                        sessionCreatedAt: Double) -> [ChatMessage] {
        var out: [ChatMessage] = []
        // toolCallId -> (message index, record index, tool name), so a
        // following tool result can fill resultPreview/status/toolName.
        var recordLocations: [String: (Int, Int, String)] = [:]

        for entry in raw {
            guard let m = entry as? [String: Any],
                  let role = stringValue(m["role"]) else { continue }
            if role == "system" { continue } // system prompt is rebuilt per turn
            let normalizedRole = ["user", "assistant", "tool", "system-note"].contains(role)
                ? role : "assistant"
            let text = stringValue(m["text"]) ?? stringValue(m["content"]) ?? ""
            let created = msValue(m["createdAt"]) ?? sessionCreatedAt

            var records: [ToolCallRecord] = []
            if let nativeCalls = m["toolCalls"] as? [Any] {
                for call in nativeCalls {
                    guard let tc = call as? [String: Any] else { continue }
                    records.append(ToolCallRecord(
                        id: stringValue(tc["id"]) ?? UUID().uuidString,
                        name: stringValue(tc["name"]) ?? "",
                        title: stringValue(tc["title"]) ?? stringValue(tc["name"]) ?? "",
                        argumentsJSON: stringValue(tc["argumentsJSON"]) ?? "{}",
                        resultPreview: stringValue(tc["resultPreview"]),
                        durationMs: intValue(tc["durationMs"]),
                        status: stringValue(tc["status"]) ?? "done"))
                }
            } else if let legacyCalls = m["tool_calls"] as? [Any] {
                for call in legacyCalls {
                    guard let tc = call as? [String: Any],
                          let fn = tc["function"] as? [String: Any],
                          let name = stringValue(fn["name"]) else { continue }
                    let arguments = stringValue(fn["arguments"]) ?? "{}"
                    records.append(ToolCallRecord(
                        id: stringValue(tc["id"]) ?? UUID().uuidString,
                        name: name,
                        title: toolTitle(fromArgumentsJSON: arguments) ?? name,
                        argumentsJSON: arguments,
                        status: "done"))
                }
            }

            var attachments: [AttachmentRef] = []
            if let rawAttachments = m["attachments"] as? [Any] {
                for item in rawAttachments {
                    guard let a = item as? [String: Any] else { continue }
                    attachments.append(AttachmentRef(
                        id: stringValue(a["id"]) ?? UUID().uuidString,
                        name: stringValue(a["name"]) ?? "附件",
                        guestPath: stringValue(a["guestPath"]) ?? "",
                        sizeBytes: intValue(a["sizeBytes"]) ?? 0,
                        kind: stringValue(a["kind"]) ?? "file"))
                }
            }

            let toolCallId = stringValue(m["toolCallId"])
                ?? stringValue(m["tool_call_id"])
            var toolName = stringValue(m["toolName"]) ?? stringValue(m["name"])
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

            let message = ChatMessage(
                id: stringValue(m["id"]) ?? UUID().uuidString,
                role: normalizedRole,
                text: text,
                toolCalls: records,
                toolCallId: toolCallId,
                toolName: normalizedRole == "tool" ? toolName : nil,
                createdAt: created,
                attachments: attachments,
                reaction: stringValue(m["reaction"]),
                quoteText: stringValue(m["quoteText"]),
                quoteRole: stringValue(m["quoteRole"]))
            let messageIndex = out.count
            out.append(message)
            for (recordIndex, record) in records.enumerated() {
                recordLocations[record.id] = (messageIndex, recordIndex, record.name)
            }
        }
        return out
    }

    private static func toolTitle(fromArgumentsJSON json: String) -> String? {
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
    private static func convertUsage(_ raw: Any) -> [UsageDay]? {
        if let array = raw as? [Any] {
            var days: [UsageDay] = []
            for entry in array {
                guard let d = entry as? [String: Any],
                      let day = stringValue(d["day"]) else { continue }
                var byModel: [String: Int] = [:]
                if let rawByModel = d["byModel"] as? [String: Any] {
                    for (model, n) in rawByModel {
                        if let v = intValue(n), v > 0 { byModel[model] = v }
                    }
                }
                days.append(UsageDay(
                    day: day,
                    promptTokens: intValue(d["promptTokens"]) ?? 0,
                    completionTokens: intValue(d["completionTokens"]) ?? 0,
                    byModel: byModel))
            }
            return days
        }
        if let dict = raw as? [String: Any] {
            var days: [UsageDay] = []
            if let byDay = dict["byDay"] as? [String: Any] {
                for (day, n) in byDay {
                    guard let v = intValue(n), v > 0 else { continue }
                    days.append(UsageDay(day: day, promptTokens: 0,
                                         completionTokens: v, byModel: [:]))
                }
            }
            if days.isEmpty, let byModelRaw = dict["byModel"] as? [String: Any] {
                var byModel: [String: Int] = [:]
                var total = 0
                for (model, n) in byModelRaw {
                    if let v = intValue(n), v > 0 {
                        byModel[model] = v
                        total += v
                    }
                }
                if total > 0 {
                    days.append(UsageDay(day: todayKey(), promptTokens: 0,
                                         completionTokens: total, byModel: byModel))
                }
            }
            return days
        }
        return nil
    }
}
