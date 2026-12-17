import Foundation

/// Skeleton AgentRuntime, wired to the real engine.
///
/// Chat turns run through AgentEngine (all 8 tools, early tool
/// execution 边说边干 for shell_execute/file_read/memory_get,
/// repeat guards, token budgets, attachment vision) — the
/// skeleton's plain-text streamReply cannot do tool calling, so it
/// is kept only as a provider connectivity probe. Quick shell goes
/// through the real sandbox bridge.
actor AgentRuntime {
    private let bridge: any NativeSandboxBridge
    private let transport = LLMTransport()

    init(bridge: any NativeSandboxBridge) {
        self.bridge = bridge
    }

    func runQuickShell(command: String,
                       timeoutSeconds: TimeInterval = 60) async throws -> BridgeShellResult {
        return try await bridge.execShell(command: command,
                                          timeoutSeconds: timeoutSeconds)
    }

    /// Run one full agent turn in an engine session. Returns false
    /// when the engine rejected it (busy); caller should enqueue.
    @MainActor
    func runTurn(engineSessionId: String, text: String,
                 attachments: [AttachmentRef],
                 images: [Data]) async -> Bool {
        await AgentEngine.shared.run(
            sessionId: engineSessionId, userText: text,
            attachments: attachments, images: images)
    }

    @MainActor
    func enqueueTurn(engineSessionId: String, text: String,
                     attachments: [AttachmentRef],
                     images: [Data]) -> Bool {
        AgentEngine.shared.enqueue(
            sessionId: engineSessionId, userText: text,
            attachments: attachments, images: images)
    }

    @MainActor
    func stopTurn(engineSessionId: String) {
        AgentEngine.shared.stop(sessionId: engineSessionId)
    }

    /// Plain-text SSE probe (Settings "测试连接"): first delta or
    /// an honest error. Never used for chat, never mock.
    func streamReply(
        provider: ProviderPreset,
        apiKey: String,
        systemPrompt: String,
        messages: [ChatMessage],
        useMockWhenNoKey: Bool
    ) -> AsyncThrowingStream<String, Error> {
        transport.streamResponse(
            provider: provider,
            apiKey: apiKey,
            systemPrompt: systemPrompt,
            messages: messages,
            useMockWhenNoKey: false)
    }
}
