import Foundation
import Observation
import UIKit
import Combine

/// Skeleton @Observable AppStore (iOS 17), full-swap edition.
///
/// This is the UI-facing state layer from the user's skeleton. It
/// mirrors the retained engine (EngineStore + AgentEngine) instead
/// of owning a second database: sessions, providers, soul,
/// memories, env vars, appearance, usage and logs all live in
/// EngineStore's store.json, keys in the Keychain, and every
/// mutation here writes through. That keeps the user's existing
/// data, the 8 tools, early tool execution and Gemini Live voice
/// intact while the interface/state shape is the skeleton's.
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
    var usage: UsageStats = UsageStats()
    var logs: [LogEntry] = []
    /// No demo/mock mode in the full swap; kept only so skeleton
    /// views compile against the same shape. Always false.
    var useMockWhenNoKey: Bool = false

    var navigationPath: [UUID] = []
    var isShowingSettings = false
    var isShowingTerminal = false
    var isShowingSandboxFiles = false
    var isStreaming = false
    var searchQuery = ""

    // Floating terminal state
    var floatingShellCommand: String?
    var floatingShellOutput: String = ""
    var floatingShellStartedAt: Date?

    // Full-screen terminal history (command mode)
    var terminalLog: String = "Alpine Linux (NexusAI 真沙盒)\n输入命令开始交互，/var/nexus 为持久工作区。\n"

    let bridge: any NativeSandboxBridge
    private let persistence = PersistenceActor()
    private let runtime: AgentRuntime
    private var activeStreamTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    /// Skeleton UUID -> engine session id (engine ids are UUID
    /// strings normally; imported legacy ids may not be).
    private var engineIdByUUID: [UUID: String] = [:]
    private var uuidByEngineId: [String: UUID] = [:]
    private var bootstrapped = false

    init(bridge: any NativeSandboxBridge) {
        self.bridge = bridge
        self.runtime = AgentRuntime(bridge: bridge)
    }

    var activeProvider: ProviderPreset {
        providers.first { $0.id == activeProviderID }
            ?? providers.first ?? ProviderPreset.defaults[0]
    }

    // MARK: - Bootstrap / mirroring

    func bootstrap() async {
        guard !bootstrapped else { refreshFromEngine(); return }
        bootstrapped = true
        refreshFromEngine()
        // Mirror engine changes (agent turns, tool writes, imports,
        // scheduler prompts) into the skeleton state. objectWillChange
        // fires before the mutation, so refresh on the next runloop.
        EngineStore.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.refreshFromEngine() }
            }
            .store(in: &cancellables)
        AgentEngine.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.refreshFromEngine() }
            }
            .store(in: &cancellables)
    }

    func refreshFromEngine() {
        let engine = EngineStore.shared
        sessions = engine.sessions.map { mirror($0) }
        if !engine.providers.isEmpty {
            providers = engine.providers.map { preset(from: $0) }
        }
        if !engine.activeProviderId.isEmpty {
            activeProviderID = engine.activeProviderId
        }
        appearance = AppearanceMode(rawValue: engine.appearance) ?? .system
        soulPrompt = engine.soul
        memories = engine.memories.map { line in
            if let sep = line.range(of: ": ") ?? line.range(of: "：") {
                return MemoryEntry(
                    key: String(line[..<sep.lowerBound]),
                    value: String(line[sep.upperBound...]),
                    raw: line)
            }
            return MemoryEntry(key: "记忆", value: line, raw: line)
        }
        envVars = engine.envVars
        var stats = UsageStats()
        for day in engine.usage {
            stats.totalTokens += day.totalTokens
            for (model, count) in day.byModel {
                stats.byModel[model, default: 0] += count
            }
        }
        usage = stats
        logs = engine.logs.map { LogEntry(level: "info", message: $0) }
        isStreaming = AgentEngine.shared.isRunning
    }

    private func uuid(forEngineId id: String) -> UUID {
        if let uuid = UUID(uuidString: id) {
            engineIdByUUID[uuid] = id
            uuidByEngineId[id] = uuid
            return uuid
        }
        if let existing = uuidByEngineId[id] { return existing }
        let uuid = UUID()
        engineIdByUUID[uuid] = id
        uuidByEngineId[id] = uuid
        return uuid
    }

    func engineId(for uuid: UUID) -> String {
        engineIdByUUID[uuid] ?? uuid.uuidString
    }

    private func mirror(_ session: EngineSession) -> ChatSession {
        var messages: [ChatMessage] = []
        for msg in session.messages {
            // Tool results render inside their assistant pill, not
            // as standalone bubbles (build-31 behaviour).
            if msg.role == "tool" { continue }
            let role: MessageRole
            switch msg.role {
            case "user": role = .user
            case "assistant": role = .assistant
            default: role = .system
            }
            messages.append(ChatMessage(
                id: UUID(uuidString: msg.id) ?? UUID(),
                role: role,
                content: msg.text,
                toolRecords: msg.toolCalls.map {
                    ToolExecutionRecord(
                        name: $0.name, title: $0.title,
                        detail: $0.resultPreview ?? $0.status,
                        elapsedMs: $0.durationMs ?? 0,
                        succeeded: $0.status != "error"
                            && $0.status != "blocked")
                },
                toolCalls: msg.toolCalls,
                attachments: msg.attachments,
                createdAt: Date(timeIntervalSince1970: msg.createdAt / 1000)))
        }
        // Live streaming tail for the running session.
        let engine = AgentEngine.shared
        if engine.isRunning(sessionId: session.id),
           !engine.streamingText.isEmpty {
            messages.append(ChatMessage(
                role: .assistant, content: engine.streamingText,
                isStreaming: true))
        }
        return ChatSession(
            id: uuid(forEngineId: session.id),
            title: session.title,
            messages: messages,
            createdAt: Date(timeIntervalSince1970: session.createdAt / 1000),
            updatedAt: Date(timeIntervalSince1970: session.updatedAt / 1000))
    }

    private func preset(from config: ProviderConfig) -> ProviderPreset {
        ProviderPreset(
            id: config.id, name: config.name, baseURL: config.baseURL,
            model: config.model,
            apiProtocol: config.kind == "anthropic"
                ? .anthropic : .openAICompatible)
    }

    // MARK: - Write-through save

    /// Skeleton saveAsync(): push skeleton-edited fields into the
    /// engine store and persist. Sessions are NOT pushed (the
    /// engine owns them; the mirror is read-only).
    func saveAsync() {
        let engine = EngineStore.shared
        if !providers.isEmpty {
            engine.providers = providers.map { preset in
                let existing = engine.providers.first { $0.id == preset.id }
                return ProviderConfig(
                    id: preset.id, name: preset.name,
                    baseURL: preset.baseURL, model: preset.model,
                    kind: preset.apiProtocol == .anthropic
                        ? "anthropic" : "openai",
                    streaming: existing?.streaming ?? true)
            }
        }
        engine.activeProviderId = activeProviderID
        engine.appearance = appearance.rawValue
        engine.soul = soulPrompt
        engine.memories = memories.map { $0.raw ?? "\($0.key): \($0.value)" }
        engine.envVars = envVars
        engine.save()
        refreshFromEngine()
    }

    // MARK: - Sessions

    func createSession(title: String = "新对话",
                       openImmediately: Bool = true) -> UUID {
        let session = EngineSession(title: title)
        EngineStore.shared.upsertSession(session)
        refreshFromEngine()
        let uuid = uuid(forEngineId: session.id)
        if openImmediately {
            navigationPath = [uuid]
        }
        return uuid
    }

    func deleteSession(id: UUID) {
        let engineId = engineId(for: id)
        if AgentEngine.shared.isRunning(sessionId: engineId) {
            AgentEngine.shared.stop(sessionId: engineId)
        }
        let refs = EngineStore.shared.deleteSession(id: engineId)
        if !refs.isEmpty {
            let keeping = Set(EngineStore.shared.sessions
                .flatMap { $0.messages }
                .flatMap { $0.attachments }
                .map { $0.guestPath })
            AttachProcessor.removeUnreferencedInboxFiles(
                refs, keepingGuestPaths: keeping)
        }
        navigationPath.removeAll { $0 == id }
        refreshFromEngine()
    }

    func session(for id: UUID) -> ChatSession? {
        sessions.first { $0.id == id }
    }

    // MARK: - Sending (real agent turn)

    func sendMessage(in sessionID: UUID, text: String,
                     attachments: [PendingAttachment] = []) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty || !attachments.isEmpty else { return }
        let engineId = engineId(for: sessionID)

        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        if clean.hasPrefix("/shell ") || clean.hasPrefix("$ ") {
            let cmd = clean.hasPrefix("/shell ")
                ? String(clean.dropFirst(7)) : String(clean.dropFirst(2))
            executeSlashShell(in: sessionID, command: cmd)
            return
        }

        let refs = attachments.map { $0.ref }
        let images = attachments.compactMap { $0.imageData }
        isStreaming = true
        activeStreamTask = Task {
            let accepted = await runtime.runTurn(
                engineSessionId: engineId, text: clean,
                attachments: refs, images: images)
            if !accepted {
                // Busy: queue behind the running turn instead of
                // dropping the prompt (build-31 contract).
                _ = await runtime.enqueueTurn(
                    engineSessionId: engineId, text: clean,
                    attachments: refs, images: images)
            }
            refreshFromEngine()
        }
    }

    func stopStreaming(in sessionID: UUID? = nil) {
        if let sessionID {
            AgentEngine.shared.stop(sessionId: engineId(for: sessionID))
        } else {
            AgentEngine.shared.stop()
        }
        activeStreamTask?.cancel()
        activeStreamTask = nil
        refreshFromEngine()
    }

    private func executeSlashShell(in sessionID: UUID, command: String) {
        floatingShellCommand = command
        floatingShellOutput = ""
        floatingShellStartedAt = .now
        activeStreamTask = Task {
            do {
                let result = try await runtime.runQuickShell(command: command)
                floatingShellOutput = result.stderr.isEmpty
                    ? result.stdout
                    : "\(result.stdout)\n\(result.stderr)"
                log("info", "/shell \(command) 退出码 \(result.exitCode)")
            } catch {
                floatingShellOutput = "[error] \(error.localizedDescription)"
                log("error", error.localizedDescription)
            }
        }
    }

    // MARK: - Terminal (command mode; PTY mode is PTYTerminalView)

    func runTerminalCommand(_ command: String) {
        let clean = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if clean == "clear" {
            terminalLog = ""
            return
        }
        terminalLog += "\nroot@nexus:~# \(clean)\n"
        Task {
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

    // MARK: - Incoming URL / external prompts

    func handleIncomingURL(_ url: URL) {
        // nexusai:// prompt/shell/share deep links keep going
        // through ISHInbox (confirmation queue, share payloads).
        _ = ISHInbox.shared.handle(url: url)
    }

    /// External prompt (share extension / scheduler / App Intents):
    /// new session, navigate, run — queued if the engine is busy.
    func handleExternalPrompt(_ text: String) {
        let sid = createSession(title: String(text.prefix(18)))
        sendMessage(in: sid, text: text)
    }

    func log(_ level: String, _ message: String) {
        EngineStore.shared.log("[\(level)] \(message)")
        refreshFromEngine()
    }

    func exportBackupJSON() async -> String {
        // Real engine backup (no keys, attachment refs only).
        if let data = try? await EngineStore.shared.exportBackupDataAsync(),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        let state = PersistedState(
            sessions: sessions, providers: providers,
            activeProviderID: activeProviderID, appearance: appearance,
            soulPrompt: soulPrompt, memories: memories,
            envVars: envVars, usage: usage, logs: logs,
            useMockWhenNoKey: false)
        guard let data = await persistence.exportJSONData(from: state)
        else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    func storageSizeLabel() async -> String {
        let bytes = await persistence.storageSizeBytes()
        return ByteCountFormatter.string(fromByteCount: bytes,
                                         countStyle: .file)
    }

    /// Provider connectivity probe via skeleton LLMTransport SSE.
    func testActiveProvider() async -> String {
        let provider = activeProvider
        let key = KeychainStore.loadAPIKey(for: provider.id)
        guard !key.isEmpty else {
            return "未配置 API Key，先在模型供应商里填入。"
        }
        do {
            let stream = await runtime.streamReply(
                provider: provider, apiKey: key,
                systemPrompt: "只回复一个字：好",
                messages: [ChatMessage(role: .user, content: "ping")],
                useMockWhenNoKey: false)
            for try await delta in stream {
                if !delta.isEmpty { return "连接正常（\(provider.model)）" }
            }
            return "连接完成但无内容返回（\(provider.model)）"
        } catch {
            return "连接失败：\(error.localizedDescription)"
        }
    }
}
