// LLMTransport — user v2 engine. Chat/agent main path runs
// LLMTransport.request (appended below): v2 SSE/retry/coalescing
// core plus the three completions the plain-text v2 stream
// lacked, added as wiring in this file —
//   1. image attachments in the request (vision: OpenAI image_url
//      data URLs / Anthropic base64 image blocks, guestPath note
//      contract in AgentPrompt),
//   2. tool-result echo for multi-round tool loops (OpenAI tool
//      messages / Anthropic tool_result blocks, strict merging),
//   3. reasoning + Gemini thought_signature echo (extra_content
//      .google.thought_signature, reasoning_content allowlist,
//      Anthropic signed thinking blocks).
// Early tool execution (边说边干), partial-stream guard, 120s idle
// watchdog, context-too-long classification and failed-attempt
// usage accounting are preserved. Mock/demo stream removed
// (honest missing-key error; Keychain key). The v2 stream() below
// serves the Settings connectivity probe and plain-text streaming.
// Official basis: URLSession.bytes(for:) AsyncBytes + .lines (WWDC21).

import Foundation

// MARK: - Agent wire shapes (moved here in the full swap)

struct WireToolCall: Sendable {
    var id: String
    var name: String
    var argumentsJSON: String
    /// Gemini 3 thought signature from
    /// tool_calls[].extra_content.google.thought_signature;
    /// echoed verbatim on replay (Gemini endpoints only).
    var thoughtSignature: String = ""
}

struct WireMessage: Sendable {
    var role: String                 // user | assistant | tool
    var text: String = ""
    var toolCalls: [WireToolCall] = []   // assistant only
    var toolCallId: String? = nil        // tool only
    var toolName: String? = nil          // tool only (for stubs/logs)
    var images: [Data] = []              // current user turn only, JPEG/PNG
    /// Reasoning/thinking text of an assistant step. Thinking models
    /// (DeepSeek reasoner, Anthropic extended thinking) require it
    /// echoed back on the next request of a tool-call turn or the
    /// API rejects the turn; carried here, never shown as answer.
    var reasoningContent: String = ""
    /// Anthropic thinking-block signature (required to echo a
    /// thinking block back; unsigned thinking is dropped on send).
    var reasoningSignature: String = ""
}

struct TransportResult: Sendable {
    var text: String
    var toolCalls: [WireToolCall]
    var promptTokens: Int
    var completionTokens: Int
    var finishReason: String
    /// False when the stream ended abnormally (drop / idle timeout /
    /// stream error / EOF without a finish marker): `text` is a
    /// labelled partial and `toolCalls` may be truncated mid-JSON —
    /// the engine must not execute them.
    var streamComplete: Bool = true
    var reasoningContent: String = ""
    var reasoningSignature: String = ""
    var totalTokens: Int { promptTokens + completionTokens }
}

enum TransportError: LocalizedError {
    case missingKey
    case invalidEndpoint(String)
    case http(status: Int, message: String, retryAfter: Double?)
    case contextTooLong(String)
    case idleTimeout
    case stream(String)
    /// Stream failure after the provider reported usage; carries it
    /// so a retry does not leak the failed attempt's cost.
    case streamWithUsage(String, promptTokens: Int, completionTokens: Int)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .missingKey:
            return "未填写 API Key，请先在设置里配置"
        case .invalidEndpoint(let s):
            return "接口地址无效：\(s)"
        case .http(let status, let message, _):
            return "HTTP \(status)：\(message)"
        case .contextTooLong(let message):
            return "上下文超限：\(message)"
        case .idleTimeout:
            return "请求 120 秒无数据（idle 超时），已中断"
        case .stream(let message), .streamWithUsage(let message, _, _):
            return "流式输出错误：\(message)"
        case .network(let message):
            return "网络请求失败：\(message)（检查网络，或接口地址是否可达）"
        }
    }

    /// 429 / 5xx only. Context errors are handled by the engine
    /// (halve history), never by blind retry here.
    var isRetryableStatus: Bool {
        if case .http(let status, _, _) = self {
            return status == 429 || (500...599).contains(status)
        }
        return false
    }

    var retryAfterSeconds: Double? {
        if case .http(_, _, let after) = self { return after }
        return nil
    }

    /// Network/stream/idle failures are retryable only when no
    /// partial output was emitted (enforced by the caller); a
    /// partial stream returns as a labelled result instead.
    var isRetryableTransport: Bool {
        switch self {
        case .network, .stream, .streamWithUsage, .idleTimeout: return true
        default: return false
        }
    }

    /// Usage the provider reported before this failure, if any.
    var knownUsage: (prompt: Int, completion: Int) {
        if case .streamWithUsage(_, let prompt, let completion) = self {
            return (prompt, completion)
        }
        return (0, 0)
    }

    /// Message-only context classification. Callers with an HTTP
    /// status must go through `classify(status:message:)` first:
    /// 429 (rate limit, even if the body mentions tokens/context)
    /// is never a context error, and 413 always is.
    static func looksLikeContextError(_ message: String) -> Bool {
        let m = message.lowercased()
        // max_tokens parameter errors ("max_tokens must be <= 8192",
        // "max_tokens is too large for this model") are an output-cap
        // misconfiguration, NOT a prompt-too-long: shrinking history
        // cannot fix them, so never classify them as context unless
        // the message also talks about the prompt/input/context.
        let mentionsPromptSide = m.contains("context") || m.contains("prompt")
            || m.contains("input") || m.contains("上下文") || m.contains("输入")
        if m.contains("max_tokens") && !mentionsPromptSide {
            return false
        }
        let needles = [
            "context_length_exceeded", "context length", "maximum context",
            "context window", "prompt is too long", "input is too long",
            "prompt too long", "input too long", "too many tokens in",
            "上下文超", "上下文过长", "超出上下文", "超过上下文",
            "输入过长", "输入超出", "提示词过长"
        ]
        for needle in needles where m.contains(needle) { return true }
        // Generic exceed phrasing only counts with a prompt-side
        // neighbour in the same message.
        if mentionsPromptSide
            && (m.contains("exceed") || m.contains("too long")
                || m.contains("too large") || m.contains("超过")
                || m.contains("超出")) {
            return true
        }
        return false
    }

    /// Status-code-first classification: returns true when this HTTP
    /// failure is a context-too-long the engine should halve for.
    /// 429/5xx/auth/etc. are never context; 413 always is; only
    /// 400/422 fall through to message inspection.
    static func isContextError(status: Int, message: String) -> Bool {
        switch status {
        case 413:
            return true
        case 400, 422:
            return looksLikeContextError(message)
        default:
            return false
        }
    }
}

enum LLMError: LocalizedError, Sendable {
    case invalidURL(String)
    case missingAPIKey(provider: String)
    case httpStatus(code: Int, body: String)
    case cancelled
    case decodingFailure(String)
    case network(String)
    case timedOut(seconds: TimeInterval)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "无效的模型接口地址：\(url)"
        case .missingAPIKey(let provider):
            return "\(provider) 尚未配置 API Key，请前往「设置 → 模型供应商」填写。"
        case .httpStatus(let code, let body):
            let snippet = body.isEmpty ? "无响应内容" : String(body.prefix(240))
            return "模型接口返回 HTTP \(code)：\(snippet)"
        case .cancelled:
            return "已取消请求"
        case .decodingFailure(let detail):
            return "流式响应解析失败：\(detail)"
        case .network(let detail):
            return "网络连接异常：\(detail)"
        case .timedOut(let seconds):
            return "请求超时（超过 \(Int(seconds)) 秒）"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .httpStatus(let code, _):
            return code == 429 || (500...599).contains(code)
        case .network:
            return true
        default:
            return false
        }
    }
}

enum LLMStreamEvent: Sendable {
    case textDelta(String)
    case toolCallReady(ToolCallPayload)
    case usage(inputTokens: Int, outputTokens: Int)
    case finished(stopReason: String?)
}

struct LLMRequestOptions: Sendable {
    var temperature: Double = 0.7
    var maxTokens: Int = 4096
    var timeoutSeconds: TimeInterval = 180
    var maxRetries: Int = 3
    var baseRetryDelayMs: UInt64 = 450
    var coalesceIntervalMs: UInt64 = 30
    var enableTools: Bool = true
}

/// Pure Apple native streaming transport supporting both OpenAI-compatible SSE
/// and Anthropic Messages SSE with tool_call delta accumulation, exponential
/// backoff + jitter retry, cancellation propagation, and ~30ms UI coalescing.
struct LLMTransport: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func stream(
        provider: ProviderPreset,
        apiKey: String,
        systemPrompt: String,
        messages: [ChatMessage],
        tools: [AgentToolDefinition],
        useMockWhenNoKey: Bool,
        options: LLMRequestOptions = LLMRequestOptions()
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        // v2 engine merge: no mock/demo stream. A missing key is an
        // honest error; the user fills his own key (Keychain).
        _ = useMockWhenNoKey
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !trimmedKey.isEmpty else {
                        throw LLMError.missingAPIKey(provider: provider.name)
                    }
                    guard let url = URL(string: provider.baseURL) else {
                        throw LLMError.invalidURL(provider.baseURL)
                    }

                    let request = try buildRequest(
                        url: url,
                        provider: provider,
                        apiKey: trimmedKey,
                        systemPrompt: systemPrompt,
                        messages: messages,
                        tools: options.enableTools ? tools : [],
                        options: options
                    )

                    let (bytes, _) = try await performWithRetry(
                        request: request,
                        maxRetries: options.maxRetries,
                        baseDelayMs: options.baseRetryDelayMs,
                        timeoutSeconds: options.timeoutSeconds
                    )

                    let coalescer = DeltaCoalescer(intervalNanoseconds: options.coalesceIntervalMs * 1_000_000) { batch in
                        continuation.yield(.textDelta(batch))
                    }

                    switch provider.apiProtocol {
                    case .openAICompatible:
                        try await parseOpenAISSE(bytes: bytes, coalescer: coalescer, continuation: continuation)
                    case .anthropic:
                        try await parseAnthropicSSE(bytes: bytes, coalescer: coalescer, continuation: continuation)
                    case .localNexFunc:
                        throw LLMError.network("本地 NexFunc provider 不走云端 transport")
                    }

                    await coalescer.flush()
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: LLMError.cancelled)
                } catch let llmErr as LLMError {
                    continuation.finish(throwing: llmErr)
                } catch let urlErr as URLError {
                    if urlErr.code == .cancelled {
                        continuation.finish(throwing: LLMError.cancelled)
                    } else if urlErr.code == .timedOut {
                        continuation.finish(throwing: LLMError.timedOut(seconds: options.timeoutSeconds))
                    } else {
                        continuation.finish(throwing: LLMError.network(urlErr.localizedDescription))
                    }
                } catch {
                    continuation.finish(throwing: LLMError.network(error.localizedDescription))
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Request Builder

    private func buildRequest(
        url: URL,
        provider: ProviderPreset,
        apiKey: String,
        systemPrompt: String,
        messages: [ChatMessage],
        tools: [AgentToolDefinition],
        options: LLMRequestOptions
    ) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = options.timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        switch provider.apiProtocol {
        case .openAICompatible:
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            var payloadMessages: [[String: Any]] = []
            if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                payloadMessages.append(["role": "system", "content": systemPrompt])
            }
            for msg in messages.suffix(40) where msg.role == .user || msg.role == .assistant {
                var contentText = msg.content
                if !msg.attachments.isEmpty {
                    let meta = msg.attachments.map { "[附件: \($0.name) (\(ByteCountFormatter.string(fromByteCount: Int64($0.sizeBytes), countStyle: .file)))]" }.joined(separator: " ")
                    contentText = contentText.isEmpty ? meta : "\(contentText)\n\(meta)"
                }
                payloadMessages.append(["role": msg.role.rawValue, "content": contentText])
            }

            var body: [String: Any] = [
                "model": provider.model,
                "messages": payloadMessages,
                "stream": true,
                "temperature": options.temperature
            ]
            if !tools.isEmpty {
                body["tools"] = tools.map { $0.openAISchema() }
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)

        case .anthropic:
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            let payloadMessages: [[String: Any]] = messages.suffix(40)
                .filter { $0.role == .user || $0.role == .assistant }
                .map { msg in
                    var contentText = msg.content
                    if !msg.attachments.isEmpty {
                        let meta = msg.attachments.map { "[附件: \($0.name) (\(ByteCountFormatter.string(fromByteCount: Int64($0.sizeBytes), countStyle: .file)))]" }.joined(separator: " ")
                        contentText = contentText.isEmpty ? meta : "\(contentText)\n\(meta)"
                    }
                    return ["role": msg.role.rawValue, "content": contentText]
                }

            var body: [String: Any] = [
                "model": provider.model,
                "max_tokens": options.maxTokens,
                "messages": payloadMessages,
                "stream": true
            ]
            if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                body["system"] = systemPrompt
            }
            if !tools.isEmpty {
                body["tools"] = tools.map { $0.anthropicSchema() }
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        case .localNexFunc:
            throw LLMError.network("本地 NexFunc provider 不走云端 transport")
        }

        return req
    }

    // MARK: - Exponential Backoff + Jitter Retry

    private func performWithRetry(
        request: URLRequest,
        maxRetries: Int,
        baseDelayMs: UInt64,
        timeoutSeconds: TimeInterval
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var attempt = 0
        var lastError: Error = LLMError.network("未知网络错误")

        while attempt <= maxRetries {
            try Task.checkCancellation()
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw LLMError.network("非 HTTP 响应")
                }
                if (200...299).contains(http.statusCode) {
                    return (bytes, http)
                }

                var errorBody = ""
                for try await line in bytes.lines {
                    errorBody += line
                    if errorBody.count >= 600 { break }
                }
                let httpErr = LLMError.httpStatus(code: http.statusCode, body: errorBody)
                if !httpErr.isRetryable || attempt == maxRetries {
                    throw httpErr
                }
                lastError = httpErr
            } catch let err as LLMError {
                if !err.isRetryable || attempt == maxRetries { throw err }
                lastError = err
            } catch let urlErr as URLError {
                if urlErr.code == .cancelled { throw LLMError.cancelled }
                if urlErr.code == .timedOut { throw LLMError.timedOut(seconds: timeoutSeconds) }
                if attempt == maxRetries { throw LLMError.network(urlErr.localizedDescription) }
                lastError = LLMError.network(urlErr.localizedDescription)
            }

            let exp = UInt64(1 << min(attempt, 6))
            let jitter = UInt64.random(in: 0...180)
            let delayNs = (baseDelayMs * exp + jitter) * 1_000_000
            try await Task.sleep(nanoseconds: delayNs)
            attempt += 1
        }
        throw lastError
    }

    // MARK: - OpenAI SSE Parser

    private func parseOpenAISSE(
        bytes: URLSession.AsyncBytes,
        coalescer: DeltaCoalescer,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var toolBuffers: [Int: (id: String, name: String, args: String, sig: String)] = [:]
        var stopReason: String?

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            if let usageDict = json["usage"] as? [String: Any] {
                let inTok = usageDict["prompt_tokens"] as? Int ?? 0
                let outTok = usageDict["completion_tokens"] as? Int ?? 0
                if inTok > 0 || outTok > 0 {
                    continuation.yield(.usage(inputTokens: inTok, outputTokens: outTok))
                }
            }

            guard let choices = json["choices"] as? [[String: Any]],
                  let first = choices.first else { continue }

            if let finish = first["finish_reason"] as? String {
                stopReason = finish
            }

            guard let delta = first["delta"] as? [String: Any] else { continue }

            if let content = delta["content"] as? String, !content.isEmpty {
                await coalescer.append(content)
            }

            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for tc in toolCalls {
                    let idx = tc["index"] as? Int ?? 0
                    var buf = toolBuffers[idx] ?? (id: "", name: "", args: "", sig: "")
                    if let id = tc["id"] as? String, !id.isEmpty { buf.id = id }
                    if let fn = tc["function"] as? [String: Any] {
                        if let name = fn["name"] as? String, !name.isEmpty { buf.name += name }
                        if let args = fn["arguments"] as? String, !args.isEmpty { buf.args += args }
                    }
                    if let extra = tc["extra_content"] as? [String: Any],
                       let google = extra["google"] as? [String: Any],
                       let sig = google["thought_signature"] as? String, !sig.isEmpty {
                        buf.sig = sig
                    }
                    toolBuffers[idx] = buf
                }
            }
        }

        await coalescer.flush()
        for (_, buf) in toolBuffers.sorted(by: { $0.key < $1.key }) where !buf.name.isEmpty {
            let callID = buf.id.isEmpty ? UUID().uuidString : buf.id
            continuation.yield(.toolCallReady(ToolCallPayload(id: callID, name: buf.name, argumentsJSON: buf.args, thoughtSignature: buf.sig)))
        }
        continuation.yield(.finished(stopReason: stopReason))
    }

    // MARK: - Anthropic SSE Parser

    private func parseAnthropicSSE(
        bytes: URLSession.AsyncBytes,
        coalescer: DeltaCoalescer,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var currentEvent = ""
        var activeToolBlocks: [Int: (id: String, name: String, json: String)] = [:]
        var stopReason: String?

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                currentEvent = ""
                continue
            }
            if line.hasPrefix("event:") {
                currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            let eventType = currentEvent.isEmpty ? (json["type"] as? String ?? "") : currentEvent

            switch eventType {
            case "content_block_start":
                if let index = json["index"] as? Int,
                   let block = json["content_block"] as? [String: Any],
                   (block["type"] as? String) == "tool_use" {
                    let id = block["id"] as? String ?? UUID().uuidString
                    let name = block["name"] as? String ?? ""
                    activeToolBlocks[index] = (id: id, name: name, json: "")
                }

            case "content_block_delta":
                guard let delta = json["delta"] as? [String: Any] else { continue }
                let deltaType = delta["type"] as? String ?? ""
                if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                    await coalescer.append(text)
                } else if deltaType == "input_json_delta",
                          let index = json["index"] as? Int,
                          let partial = delta["partial_json"] as? String {
                    var buf = activeToolBlocks[index] ?? (id: UUID().uuidString, name: "", json: "")
                    buf.json += partial
                    activeToolBlocks[index] = buf
                }

            case "content_block_stop":
                if let index = json["index"] as? Int,
                   let buf = activeToolBlocks.removeValue(forKey: index),
                   !buf.name.isEmpty {
                    continuation.yield(.toolCallReady(ToolCallPayload(
                        id: buf.id,
                        name: buf.name,
                        argumentsJSON: buf.json.isEmpty ? "{}" : buf.json
                    )))
                }

            case "message_delta":
                if let delta = json["delta"] as? [String: Any],
                   let reason = delta["stop_reason"] as? String {
                    stopReason = reason
                }
                if let usageDict = json["usage"] as? [String: Any] {
                    let outTok = usageDict["output_tokens"] as? Int ?? 0
                    if outTok > 0 {
                        continuation.yield(.usage(inputTokens: 0, outputTokens: outTok))
                    }
                }

            case "error":
                let msg = (json["error"] as? [String: Any])?["message"] as? String ?? payload
                throw LLMError.httpStatus(code: 500, body: msg)

            default:
                break
            }
        }

        await coalescer.flush()
        continuation.yield(.finished(stopReason: stopReason))
    }

}

/// Coalesces rapid token deltas into ~30ms UI bursts so SwiftUI never re-renders on every byte.
actor DeltaCoalescer {
    private let intervalNanoseconds: UInt64
    private let onEmit: @Sendable (String) -> Void
    private var buffer = ""
    private var lastEmitTime: DispatchTime = .now()
    private var scheduledFlush: Task<Void, Never>?

    init(intervalNanoseconds: UInt64, onEmit: @escaping @Sendable (String) -> Void) {
        self.intervalNanoseconds = max(16_000_000, intervalNanoseconds)
        self.onEmit = onEmit
    }

    func append(_ chunk: String) {
        buffer += chunk
        let elapsed = DispatchTime.now().uptimeNanoseconds - lastEmitTime.uptimeNanoseconds
        if elapsed >= intervalNanoseconds {
            emitNow()
        } else if scheduledFlush == nil {
            let remaining = intervalNanoseconds - elapsed
            scheduledFlush = Task { [weak self] in
                try? await Task.sleep(nanoseconds: remaining)
                await self?.flushFromTimer()
            }
        }
    }

    func flush() {
        scheduledFlush?.cancel()
        scheduledFlush = nil
        emitNow()
    }

    private func flushFromTimer() {
        scheduledFlush = nil
        emitNow()
    }

    private func emitNow() {
        guard !buffer.isEmpty else { return }
        let batch = buffer
        buffer = ""
        lastEmitTime = .now()
        onEmit(batch)
    }
}


extension LLMTransport {
    /// Plain-text stream for the Settings connectivity probe.
    func streamResponse(
        provider: ProviderPreset,
        apiKey: String,
        systemPrompt: String,
        messages: [ChatMessage],
        useMockWhenNoKey: Bool
    ) -> AsyncThrowingStream<String, Error> {
        let events = stream(provider: provider, apiKey: apiKey,
                            systemPrompt: systemPrompt, messages: messages,
                            tools: [], useMockWhenNoKey: false)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        if case .textDelta(let delta) = event {
                            continuation.yield(delta)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Agent main-path request (full swap completions)

extension LLMTransport {

    static let idleTimeoutSeconds: Double = 120
    static let maxStatusRetries = 2          // 429/5xx: retry x2
    private static let backoffSeconds: [Double] = [2, 5]

    private static let agentSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // Inactivity timeout at the socket layer; the watchdog below
        // is the authoritative 120s idle guard for SSE.
        config.timeoutIntervalForRequest = idleTimeoutSeconds
        config.timeoutIntervalForResource = 1800
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// One model request. `onText` receives each text *delta* (not
    /// the accumulated text — republishing the full string per delta
    /// is O(n^2) on long replies). `onFailedAttempt` reports the
    /// token cost of an attempt that failed and is being retried (or
    /// finally thrown) so the engine's budget does not leak it:
    /// (prompt, completion, countInStoreUsage). Throws
    /// TransportError / CancellationError.
    static func request(provider: ProviderPreset,
                        apiKey: String,
                        system: String,
                        messages: [WireMessage],
                        tools: [AgentToolDefinition],
                        estimatedPromptTokens: Int = 0,
                        onFailedAttempt: (@MainActor (Int, Int, Bool) -> Void)? = nil,
                        onText: @escaping @MainActor (String) -> Void,
                        onToolCallReady: (@MainActor (WireToolCall) -> Void)? = nil) async throws -> TransportResult {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TransportError.missingKey }
        // A full endpoint URL wins over the kind field both ways:
        // kind=anthropic with a .../chat/completions URL would
        // otherwise resolve to .../chat/completions/v1/messages.
        let lowerBase = provider.baseURL.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let anthropic = (lowerBase.hasSuffix("/chat/completions")
            || lowerBase.hasSuffix("/chat/completions/"))
            ? false
            : (provider.apiProtocol == .anthropic
                || lowerBase.contains("/v1/messages"))
        let endpoint = try resolveEndpoint(baseURL: provider.baseURL, anthropic: anthropic)

        // Track whether any text reached the UI: a retry after that
        // would duplicate visible output, so it is forbidden. A
        // partial stream is instead returned by perform() itself,
        // labelled streamComplete=false.
        let emitted = EmittedBox()
        let trackingOnText: @MainActor (String) -> Void = { delta in
            if !delta.isEmpty { emitted.mark() }
            onText(delta)
        }
        // 边说边干: a tool call handed out early may already be
        // executing (side effects included), so a transport retry
        // after that could execute it twice. Marking `emitted`
        // forbids the retry exactly like visible text does.
        let trackingOnToolCallReady: (@MainActor (WireToolCall) -> Void)?
        if let onToolCallReady {
            trackingOnToolCallReady = { call in
                emitted.mark()
                onToolCallReady(call)
            }
        } else {
            trackingOnToolCallReady = nil
        }
        var attempt = 0
        while true {
            do {
                return try await perform(provider: provider, key: key,
                                         endpoint: endpoint, anthropic: anthropic,
                                         system: system, messages: messages,
                                         tools: tools, onText: trackingOnText,
                                         onToolCallReady: trackingOnToolCallReady)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TransportError {
                // Bill the failed attempt before deciding: known
                // usage if the stream reported any, else — for
                // network/stream/idle failures where the prompt did
                // reach the provider — the caller's prompt estimate.
                // 429/5xx/context rejections are not billed by
                // providers, so they only count when usage is known.
                let known = error.knownUsage
                let reachedProvider: Bool
                switch error {
                case .network, .stream, .idleTimeout: reachedProvider = true
                default: reachedProvider = false
                }
                if let onFailedAttempt {
                    if known.prompt + known.completion > 0 {
                        await onFailedAttempt(known.prompt, known.completion, true)
                    } else if reachedProvider && estimatedPromptTokens > 0 {
                        await onFailedAttempt(estimatedPromptTokens, 0, true)
                    }
                }
                let retryable = (error.isRetryableStatus
                                 || error.isRetryableTransport)
                    && !emitted.hasEmitted
                guard retryable && attempt < maxStatusRetries else {
                    throw error
                }
                // Retry-After is clamped to 0...30 and must be finite
                // (a negative/NaN header must never become a negative
                // or trapping UInt64 sleep).
                let rawWait = error.retryAfterSeconds ?? backoffSeconds[attempt]
                let wait = rawWait.isFinite ? min(30, max(0, rawWait)) : backoffSeconds[attempt]
                attempt += 1
                if wait > 0 {
                    try await Task.sleep(
                        nanoseconds: UInt64(wait * 1_000_000_000))
                }
                try Task.checkCancellation()
            }
        }
    }

    /// Thread-safe "text already shown to the user" flag.
    private final class EmittedBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func mark() { lock.lock(); value = true; lock.unlock() }
        var hasEmitted: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: Endpoint resolution

    /// Provider baseURL may be a full endpoint (legacy presets) or a
    /// bare base. Normalise both ways.
    static func resolveEndpoint(baseURL: String, anthropic: Bool) throws -> URL {
        var s = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw TransportError.invalidEndpoint(baseURL) }
        while s.hasSuffix("/") { s.removeLast() }
        let lower = s.lowercased()
        if anthropic {
            if lower.hasSuffix("/v1/messages") {
                // already full
            } else if lower.hasSuffix("/v1") {
                s += "/messages"
            } else {
                s += "/v1/messages"
            }
        } else {
            if lower.hasSuffix("/chat/completions") {
                // already full
            } else if lower.hasSuffix("/v1") {
                s += "/chat/completions"
            } else {
                s += "/v1/chat/completions"
            }
        }
        guard let url = URL(string: s),
              let scheme = url.scheme, scheme == "https" || scheme == "http" else {
            throw TransportError.invalidEndpoint(baseURL)
        }
        return url
    }

    static func isReasoningModel(_ model: String) -> Bool {
        let m = model.lowercased()
        let needles = ["deepseek-reasoner", "deepseek-r1", "reasoner",
                       "thinking", "qwq", "gpt-5", "kimi-k2-thinking"]
        if needles.contains(where: { m.contains($0) }) { return true }
        // o1/o3/o4 family, optionally vendor-prefixed.
        for prefix in ["o1", "o3", "o4"] {
            if m == prefix || m.hasPrefix(prefix + "-") || m.contains("/" + prefix + "-") {
                return true
            }
        }
        return false
    }

    /// Whether this endpoint/model is known to accept (and require)
    /// `reasoning_content` echoed on assistant tool-call messages.
    /// Sending it to strict OpenAI endpoints 400s on unknown fields,
    /// so the allowlist is deliberately narrow.
    private static func echoesReasoningContent(provider: ProviderPreset,
                                               endpoint: URL) -> Bool {
        let host = (endpoint.host ?? "").lowercased()
        let model = provider.model.lowercased()
        if host.contains("deepseek.com") || host.contains("moonshot")
            || host.contains("bigmodel") || host.contains("siliconflow") {
            return true
        }
        return model.contains("deepseek-reasoner") || model.contains("deepseek-r1")
            || model.contains("kimi-k2-thinking") || model.contains("qwq")
    }

    /// Whether this endpoint/model accepts Gemini's
    /// extra_content.google.thought_signature on replayed
    /// tool_calls. Strict OpenAI endpoints may 400 on the
    /// unknown field, so signatures captured from Gemini are
    /// only sent back to Gemini-shaped endpoints/models.
    private static func echoesThoughtSignature(provider: ProviderPreset,
                                               endpoint: URL) -> Bool {
        let host = (endpoint.host ?? "").lowercased()
        if host.contains("generativelanguage.googleapis.com") {
            return true
        }
        return provider.model.lowercased().contains("gemini")
    }

    /// Extract extra_content.google.thought_signature from a
    /// tool_call (or delta/message) dictionary, if present.
    static func thoughtSignature(in dict: [String: Any]) -> String? {
        guard let extra = dict["extra_content"] as? [String: Any],
              let google = extra["google"] as? [String: Any],
              let signature = google["thought_signature"] as? String,
              !signature.isEmpty else { return nil }
        return signature
    }

    // MARK: - Tool-call normalisation (entry point, anti-poisoning)

    /// Canonical arguments JSON: a parseable JSON *object* is
    /// re-serialised; anything else (truncated stream fragment,
    /// array, scalar, empty) becomes "{}" so one malformed call can
    /// never poison every later request/history rebuild.
    static func normalizedArgumentsJSON(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any],
              let out = try? JSONSerialization.data(
                withJSONObject: dict, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func isValidArgumentsJSON(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else {
            return false
        }
        return obj is [String: Any]
    }

    /// Drop nameless calls, fill empty ids with a UUID, suffix
    /// duplicate ids (_2, _3, ...) against `usedIds` (updated in
    /// place), and normalise every arguments payload.
    static func sanitizedToolCalls(_ calls: [WireToolCall],
                                   usedIds: inout Set<String>) -> [WireToolCall] {
        var out: [WireToolCall] = []
        for var call in calls {
            call.name = call.name.trimmingCharacters(in: .whitespaces)
            guard !call.name.isEmpty else { continue }
            call.id = call.id.trimmingCharacters(in: .whitespaces)
            if call.id.isEmpty { call.id = "call_" + UUID().uuidString }
            if usedIds.contains(call.id) {
                var suffix = 2
                while usedIds.contains("\(call.id)_\(suffix)") { suffix += 1 }
                call.id = "\(call.id)_\(suffix)"
            }
            usedIds.insert(call.id)
            call.argumentsJSON = normalizedArgumentsJSON(call.argumentsJSON)
            out.append(call)
        }
        return out
    }

    static func sanitizedToolCalls(_ calls: [WireToolCall]) -> [WireToolCall] {
        var used = Set<String>()
        return sanitizedToolCalls(calls, usedIds: &used)
    }

    // MARK: One attempt

    private static func perform(provider: ProviderPreset,
                                key: String,
                                endpoint: URL,
                                anthropic: Bool,
                                system: String,
                                messages: [WireMessage],
                                tools: [AgentToolDefinition],
                                onText: @escaping @MainActor (String) -> Void,
                                onToolCallReady: (@MainActor (WireToolCall) -> Void)? = nil) async throws -> TransportResult {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let useStream = provider.streaming

        let body: [String: Any]
        if anthropic {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            // Prompt caching is GA; the beta header is only sent to
            // Anthropic itself, never to compatible gateways that
            // might reject unknown beta flags.
            if (endpoint.host ?? "").contains("anthropic.com") {
                request.setValue("prompt-caching-2024-07-31",
                                 forHTTPHeaderField: "anthropic-beta")
            }
            body = anthropicBody(provider: provider, endpoint: endpoint,
                                 system: system, messages: messages,
                                 tools: tools, stream: useStream)
        } else {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            body = openAIBody(provider: provider, endpoint: endpoint, system: system,
                              messages: messages, tools: tools, stream: useStream)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        if useStream {
            return try await performStreaming(request: request, anthropic: anthropic, onText: onText,
                                              onToolCallReady: onToolCallReady)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await agentSession.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw TransportError.network(error.localizedDescription)
        }
        try checkStatus(response: response, data: data)
        return try parseWhole(data: data, anthropic: anthropic)
    }

    private static func checkStatus(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard !(200...299).contains(http.statusCode) else { return }
        let message = errorMessage(from: data) ?? "HTTP \(http.statusCode)"
        // Status code first: 429 is rate-limit even when its body
        // mentions tokens; 413 is context even with a terse body;
        // only 400/422 inspect the message.
        if TransportError.isContextError(status: http.statusCode,
                                         message: message) {
            throw TransportError.contextTooLong(message)
        }
        throw TransportError.http(status: http.statusCode, message: message,
                                  retryAfter: parseRetryAfter(http))
    }

    /// Retry-After as delta-seconds or HTTP-date, clamped to
    /// 0...30; negative / NaN / infinite / unparseable -> nil.
    static func parseRetryAfter(_ http: HTTPURLResponse) -> Double? {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return nil
        }
        if let seconds = Double(raw) {
            guard seconds.isFinite else { return nil }
            return min(30, max(0, seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            let seconds = date.timeIntervalSinceNow
            guard seconds.isFinite else { return nil }
            return min(30, max(0, seconds))
        }
        return nil
    }

    private static func errorMessage(from data: Data) -> String? {
        let text = String(decoding: data.prefix(64 * 1024), as: UTF8.self)
        if let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
           let dict = obj as? [String: Any] {
            if let err = dict["error"] as? [String: Any],
               let msg = err["message"] as? String, !msg.isEmpty { return msg }
            if let msg = dict["message"] as? String, !msg.isEmpty { return msg }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(500))
    }

    // MARK: - OpenAI-compatible body + merging

    private static func openAIBody(provider: ProviderPreset,
                                   endpoint: URL,
                                   system: String,
                                   messages: [WireMessage],
                                   tools: [AgentToolDefinition],
                                   stream: Bool) -> [String: Any] {
        var wire: [[String: Any]] = [["role": "system", "content": system]]
        for msg in messages {
            switch msg.role {
            case "tool":
                // Orphan result with no id can only 400; drop it.
                guard let toolCallId = msg.toolCallId,
                      !toolCallId.isEmpty else { continue }
                wire.append([
                    "role": "tool",
                    "tool_call_id": toolCallId,
                    "content": msg.text.isEmpty ? "（无结果）" : msg.text
                ])
            case "assistant" where !msg.toolCalls.isEmpty:
                var assistant: [String: Any] = [
                    "role": "assistant",
                    "content": msg.text,
                    "tool_calls": msg.toolCalls.map { call -> [String: Any] in
                        var entry: [String: Any] = [
                            // Never mint a fresh id here: it would
                            // not match the tool result's id.
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": normalizedArgumentsJSON(
                                    call.argumentsJSON)
                            ]
                        ]
                        // Gemini 3 strict-validates thought
                        // signatures on replayed function calls
                        // in the current turn; echo verbatim.
                        if !call.thoughtSignature.isEmpty,
                           echoesThoughtSignature(provider: provider,
                                                  endpoint: endpoint) {
                            entry["extra_content"] = [
                                "google": [
                                    "thought_signature":
                                        call.thoughtSignature
                                ]
                            ]
                        }
                        return entry
                    }
                ]
                // Thinking models require reasoning_content echoed
                // on tool-call turns (DeepSeek 400s without it);
                // strict endpoints reject the unknown field, hence
                // the narrow allowlist.
                if !msg.reasoningContent.isEmpty,
                   echoesReasoningContent(provider: provider,
                                          endpoint: endpoint) {
                    assistant["reasoning_content"] = msg.reasoningContent
                }
                wire.append(assistant)
            case "user" where !msg.images.isEmpty:
                var parts: [[String: Any]] = [
                    ["type": "text", "text": msg.text.isEmpty ? "（空）" : msg.text]
                ]
                for image in msg.images {
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": dataURL(for: image)]
                    ])
                }
                // Merge into a preceding plain user message if any.
                if let last = wire.last, last["role"] as? String == "user",
                   let lastText = last["content"] as? String {
                    parts[0] = ["type": "text",
                                "text": lastText + "\n\n" + (msg.text.isEmpty ? "（空）" : msg.text)]
                    wire[wire.count - 1] = ["role": "user", "content": parts]
                } else {
                    wire.append(["role": "user", "content": parts])
                }
            default:
                let text = msg.text.isEmpty ? "（空）" : msg.text
                // Merge consecutive plain same-role messages.
                if let last = wire.last, last["role"] as? String == msg.role,
                   let lastText = last["content"] as? String,
                   last["tool_calls"] == nil, msg.role != "system" {
                    wire[wire.count - 1] = ["role": msg.role,
                                            "content": lastText + "\n\n" + text]
                } else {
                    wire.append(["role": msg.role, "content": text])
                }
            }
        }

        var body: [String: Any] = [
            "model": provider.model,
            "stream": stream,
            "messages": wire
        ]
        if !tools.isEmpty {
            body["tools"] = tools.map { tool in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.parametersSchema
                    ]
                ] as [String: Any]
            }
        }
        if !isReasoningModel(provider.model) {
            body["temperature"] = 0.3
        }
        // Some compatible gateways 400 on unknown fields; only ask
        // for streamed usage where it is known to be accepted.
        let host = endpoint.host ?? ""
        if stream && (host.contains("api.openai.com") || host.contains("api.deepseek.com")) {
            body["stream_options"] = ["include_usage": true]
        }
        return body
    }

    // MARK: - Anthropic body + merging

    private static func anthropicBody(provider: ProviderPreset,
                                      endpoint: URL,
                                      system: String,
                                      messages: [WireMessage],
                                      tools: [AgentToolDefinition],
                                      stream: Bool) -> [String: Any] {
        // Conservative gateway compatibility: cache_control and the
        // block-form system prompt go only to Anthropic itself.
        // Compatible gateways variously 400 on cache_control, and a
        // plain-string system is accepted everywhere.
        let officialAnthropic = (endpoint.host ?? "")
            .lowercased().contains("anthropic.com")
        var out: [[String: Any]] = []

        // Append blocks to the trailing user message, creating one if
        // needed. Tool results must come first inside that message,
        // so callers add tool_result blocks before text/image blocks
        // of the same turn (wire order already guarantees this).
        func appendUserBlocks(_ blocks: [[String: Any]]) {
            guard !blocks.isEmpty else { return }
            if let last = out.last, last["role"] as? String == "user",
               var content = last["content"] as? [[String: Any]] {
                content.append(contentsOf: blocks)
                out[out.count - 1] = ["role": "user", "content": content]
            } else {
                out.append(["role": "user", "content": blocks])
            }
        }

        for msg in messages {
            switch msg.role {
            case "tool":
                guard let toolCallId = msg.toolCallId,
                      !toolCallId.isEmpty else { continue }
                appendUserBlocks([[
                    "type": "tool_result",
                    "tool_use_id": toolCallId,
                    "content": msg.text.isEmpty ? "（无结果）" : msg.text
                ]])
            case "assistant" where !msg.toolCalls.isEmpty:
                var blocks: [[String: Any]] = []
                // Extended-thinking blocks must be echoed verbatim
                // (with signature) ahead of tool_use; unsigned
                // thinking is rejected, so it is dropped instead.
                if !msg.reasoningContent.isEmpty,
                   !msg.reasoningSignature.isEmpty {
                    blocks.append([
                        "type": "thinking",
                        "thinking": msg.reasoningContent,
                        "signature": msg.reasoningSignature
                    ])
                }
                if !msg.text.isEmpty {
                    blocks.append(["type": "text", "text": msg.text])
                }
                for call in msg.toolCalls {
                    blocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": jsonObject(from: call.argumentsJSON)
                    ])
                }
                // Merge with a preceding assistant message (strict
                // alternation): fold blocks together.
                if let last = out.last, last["role"] as? String == "assistant",
                   var content = last["content"] as? [[String: Any]] {
                    content.append(contentsOf: blocks)
                    out[out.count - 1] = ["role": "assistant", "content": content]
                } else {
                    out.append(["role": "assistant", "content": blocks])
                }
            case "user":
                var blocks: [[String: Any]] = [
                    ["type": "text", "text": msg.text.isEmpty ? "（空）" : msg.text]
                ]
                for image in msg.images {
                    blocks.append([
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": mediaType(for: image),
                            "data": image.base64EncodedString()
                        ]
                    ])
                }
                appendUserBlocks(blocks)
            default: // plain assistant text
                let text = msg.text.isEmpty ? "（空）" : msg.text
                if let last = out.last, last["role"] as? String == "assistant",
                   var content = last["content"] as? [[String: Any]] {
                    content.append(["type": "text", "text": text])
                    out[out.count - 1] = ["role": "assistant", "content": content]
                } else {
                    out.append(["role": "assistant",
                                "content": [["type": "text", "text": text]]])
                }
            }
        }
        // First message must be from the user.
        if let first = out.first, first["role"] as? String != "user" {
            out.insert(["role": "user",
                        "content": [["type": "text", "text": "（继续）"]]], at: 0)
        }
        if out.isEmpty {
            out = [["role": "user", "content": [["type": "text", "text": "（空）"]]]]
        }

        var toolDefs: [[String: Any]] = tools.map { tool in
            [
                "name": tool.name,
                "description": tool.description,
                "input_schema": tool.parametersSchema
            ]
        }
        // Prompt caching: breakpoint after the tool list and on the
        // system prompt (the two large, stable prefixes) — official
        // Anthropic only (see above).
        if officialAnthropic && !toolDefs.isEmpty {
            toolDefs[toolDefs.count - 1]["cache_control"] = ["type": "ephemeral"]
        }

        var body: [String: Any] = [
            "model": provider.model,
            "max_tokens": anthropicMaxTokens(model: provider.model),
            "stream": stream,
            "messages": out
        ]
        if officialAnthropic {
            body["system"] = [[
                "type": "text",
                "text": system,
                "cache_control": ["type": "ephemeral"]
            ]]
        } else {
            body["system"] = system
        }
        if !toolDefs.isEmpty { body["tools"] = toolDefs }
        if !isReasoningModel(provider.model) {
            body["temperature"] = 0.3
        }
        return body
    }

    /// Output cap by model family. Older Claude 3 / 2 models cap
    /// at 4096 and 400 on 8192; 3.5+/4 accept 8192. Unknown
    /// gateway model names stay at the safe 4096.
    static func anthropicMaxTokens(model: String) -> Int {
        let m = model.lowercased()
        let modern = ["claude-sonnet-4", "claude-opus-4", "claude-haiku-4",
                      "claude-3-7", "claude-3-5", "claude-3.7", "claude-3.5",
                      "sonnet-4", "opus-4", "haiku-4"]
        if modern.contains(where: { m.contains($0) }) { return 8192 }
        return 4096
    }

    /// Tolerant non-negative Int from JSON numbers/strings (usage
    /// fields arrive as Int, Double or NSNumber depending on the
    /// gateway; negative/NaN values clamp to 0).
    static func tokenCount(_ value: Any?) -> Int {
        if let n = value as? NSNumber {
            let d = n.doubleValue
            guard d.isFinite, d > 0 else { return 0 }
            return Int(min(d, 100_000_000))
        }
        if let s = value as? String, let d = Double(s),
           d.isFinite, d > 0 {
            return Int(min(d, 100_000_000))
        }
        return 0
    }

    // MARK: - Small helpers

    static func jsonObject(from string: String) -> [String: Any] {
        guard let data = string.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            // Never swallow silently: an invalid tool schema once
            // degraded to empty parameters and the voice model
            // stopped calling tools altogether (build 34).
            NSLog("[NexusAI] jsonObject 解析失败，返回空字典：%@",
                  String(string.prefix(200)))
            return [:]
        }
        return dict
    }

    static func mediaType(for image: Data) -> String {
        // Sniff PNG magic; everything else from the attach pipeline
        // is JPEG (HEIC is converted before it reaches the engine).
        if image.count >= 4 {
            let head = [UInt8](image.prefix(4))
            if head == [0x89, 0x50, 0x4E, 0x47] { return "image/png" }
            if head[0] == 0x47 && head[1] == 0x49 && head[2] == 0x46 { return "image/gif" }
        }
        return "image/jpeg"
    }

    static func dataURL(for image: Data) -> String {
        "data:\(mediaType(for: image));base64,\(image.base64EncodedString())"
    }

    // MARK: - Streaming (SSE, both protocols)

    /// Shared last-activity stamp for the idle watchdog. Fed by raw
    /// data chunks from the delegate, so a single very long SSE
    /// line (huge tool arguments) still counts as activity.
    private final class ActivityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date()
        func touch() { lock.lock(); last = Date(); lock.unlock() }
        func idleSeconds() -> Double {
            lock.lock(); defer { lock.unlock() }
            return Date().timeIntervalSince(last)
        }
    }

    /// Holds the live parser so the watchdog can snapshot the
    /// partial output on idle timeout instead of discarding it.
    /// (Snapshotting per delta would copy the full text each time.)
    private final class PartialBox: @unchecked Sendable {
        private let lock = NSLock()
        private var parser: SSEParser?
        func setParser(_ parser: SSEParser) {
            lock.lock(); self.parser = parser; lock.unlock()
        }
        func current() -> (result: TransportResult?, hasPartial: Bool) {
            lock.lock(); let parser = self.parser; lock.unlock()
            guard let parser else { return (nil, false) }
            return (parser.result(), parser.hasPartialOutput)
        }
    }

    /// URLSession delegate delivering raw chunks. Using the delegate
    /// (instead of AsyncBytes.lines) is what lets the watchdog see
    /// bytes arriving inside one long line.
    private final class StreamDelegate: NSObject, URLSessionDataDelegate,
                                        @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<Data>.Continuation?
        private var _statusCode: Int = 200
        private var _httpResponse: HTTPURLResponse?
        private var _completionError: Error?
        // Written on the delegate queue, read from streamBody:
        // every access goes through the lock.
        var statusCode: Int {
            lock.lock(); defer { lock.unlock() }; return _statusCode
        }
        var httpResponse: HTTPURLResponse? {
            lock.lock(); defer { lock.unlock() }; return _httpResponse
        }
        var completionError: Error? {
            lock.lock(); defer { lock.unlock() }; return _completionError
        }
        private var task: URLSessionDataTask?

        func makeStream() -> AsyncStream<Data> {
            AsyncStream { continuation in
                lock.lock(); self.continuation = continuation; lock.unlock()
            }
        }
        func attach(task: URLSessionDataTask) {
            lock.lock(); self.task = task; lock.unlock()
        }
        func cancel() {
            lock.lock(); let task = self.task; lock.unlock()
            task?.cancel()
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse {
                lock.lock()
                _statusCode = http.statusCode
                _httpResponse = http
                lock.unlock()
            }
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            lock.lock(); let continuation = self.continuation; lock.unlock()
            continuation?.yield(data)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            lock.lock()
            _completionError = error
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.finish()
        }
    }

    private static func performStreaming(request: URLRequest,
                                         anthropic: Bool,
                                         onText: @escaping @MainActor (String) -> Void,
                                         onToolCallReady: (@MainActor (WireToolCall) -> Void)? = nil) async throws -> TransportResult {
        let activity = ActivityBox()
        let partial = PartialBox()
        // Race the stream against the idle watchdog. Whichever
        // finishes first wins; cancelling the group cancels the
        // data task (via the cancellation handler in streamBody).
        return try await withThrowingTaskGroup(of: TransportResult.self) { group in
            group.addTask {
                try await streamBody(request: request, anthropic: anthropic,
                                     activity: activity, partial: partial,
                                     onText: onText,
                                     onToolCallReady: onToolCallReady)
            }
            group.addTask {
                while true {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    if activity.idleSeconds() > idleTimeoutSeconds {
                        throw TransportError.idleTimeout
                    }
                }
            }
            do {
                guard let first = try await group.next() else {
                    throw TransportError.stream("空响应")
                }
                group.cancelAll()
                return first
            } catch let error as TransportError {
                group.cancelAll()
                // Idle timeout with partial output: keep the partial,
                // labelled incomplete (tool calls must not execute).
                // With no partial it stays a retryable throw.
                if case .idleTimeout = error {
                    let snap = partial.current()
                    // Watchdog won the race but the stream had in
                    // fact finished: a complete result (tool calls
                    // included) must not be downgraded to partial.
                    if let result = snap.result, result.streamComplete {
                        return result
                    }
                    if snap.hasPartial, var result = snap.result {
                        result.streamComplete = false
                        if !result.text.contains("流式输出中断") {
                            result.text += "\n\n[流式输出中断：120 秒无数据，回复未完成，工具未执行]"
                        }
                        return result
                    }
                }
                throw error
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private static func streamBody(request: URLRequest,
                                   anthropic: Bool,
                                   activity: ActivityBox,
                                   partial: PartialBox,
                                   onText: @escaping @MainActor (String) -> Void,
                                   onToolCallReady: (@MainActor (WireToolCall) -> Void)? = nil) async throws -> TransportResult {
        let delegate = StreamDelegate()
        let streamSession = URLSession(
            configuration: agentSession.configuration,
            delegate: delegate, delegateQueue: nil)
        let chunks = delegate.makeStream()
        let task = streamSession.dataTask(with: request)
        delegate.attach(task: task)
        activity.touch()
        task.resume()
        defer { streamSession.invalidateAndCancel() }

        let parser = SSEParser(anthropic: anthropic)
        partial.setParser(parser)
        var lineBuffer = Data()
        var errorData = Data()
        var sawStatus = false

        func handleLine(_ lineData: Data) async {
            guard let line = String(data: lineData, encoding: .utf8) else { return }
            if let delta = parser.consume(line: line), !delta.isEmpty {
                await onText(delta)
            }
            // 边说边干: hand each just-completed tool call to the
            // engine NOW, while the rest of the reply is still
            // streaming, instead of after parser.finish().
            if let onToolCallReady {
                for call in parser.drainReadyCalls() {
                    await onToolCallReady(call)
                }
            }
        }

        await withTaskCancellationHandler {
            for await chunk in chunks {
                activity.touch()
                if !sawStatus {
                    sawStatus = true
                    // Status is known once the first chunk arrives
                    // (didReceive response precedes didReceive data).
                    if !(200...299).contains(delegate.statusCode) {
                        errorData.append(chunk.prefix(64 * 1024))
                        continue
                    }
                }
                if !(200...299).contains(delegate.statusCode) {
                    if errorData.count < 64 * 1024 {
                        errorData.append(chunk.prefix(64 * 1024 - errorData.count))
                    }
                    continue
                }
                lineBuffer.append(chunk)
                // Split complete lines; a partial final line (one
                // huge tool-call line still arriving) stays buffered
                // while chunk activity keeps the watchdog fed.
                // Offset scan + one removal: removing each line from
                // the front shifts the rest of the chunk per line.
                var lineStart = lineBuffer.startIndex
                while let newline = lineBuffer[lineStart...]
                    .firstIndex(of: 0x0A) {
                    await handleLine(
                        Data(lineBuffer[lineStart..<newline]))
                    lineStart = lineBuffer.index(after: newline)
                }
                if lineStart > lineBuffer.startIndex {
                    lineBuffer.removeSubrange(
                        lineBuffer.startIndex..<lineStart)
                }
            }
        } onCancel: {
            delegate.cancel()
        }

        if Task.isCancelled {
            throw CancellationError()
        }
        // HTTP status first: a 429/413 whose body arrived and then
        // the connection dropped must keep its classification
        // (Retry-After / context-halving), not degrade to a generic
        // network retry. No text was emitted on a non-2xx, so
        // retry stays safe.
        let status = delegate.statusCode
        if !(200...299).contains(status) {
            if let http = delegate.httpResponse {
                try checkStatus(response: http, data: errorData)
            }
            throw TransportError.http(status: status, message: "HTTP \(status)",
                                      retryAfter: nil)
        }
        if let error = delegate.completionError {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                throw CancellationError()
            }
            // Drop AFTER the finish marker ([DONE]/message_stop):
            // the result is complete, tool calls included — do not
            // downgrade it to a labelled partial.
            let finished = parser.result()
            if finished.streamComplete {
                return finished
            }
            // Mid-stream drop: keep partial output if we have any,
            // labelled incomplete, instead of discarding it. With
            // no partial this is a retryable network error.
            if parser.hasPartialOutput {
                var result = finished
                result.streamComplete = false
                result.text += "\n\n[流式输出中断：\(error.localizedDescription)，回复未完成，工具未执行]"
                return result
            }
            throw TransportError.network(error.localizedDescription)
        }
        if !lineBuffer.isEmpty {
            await handleLine(lineBuffer)
            lineBuffer = Data()
        }
        return try parser.finish()
    }

    /// Incremental SSE consumer for both protocols. `consume`
    /// returns the text *delta* (nil when nothing visible changed).
    private final class SSEParser: @unchecked Sendable {
        private let lock = NSLock()
        let anthropic: Bool
        private(set) var text = ""
        private var reasoning = ""
        private var reasoningSignature = ""
        /// >1 thinking block (interleaved thinking): the blocks'
        /// text is concatenated but only the last signature kept,
        /// so echoing it as one signed block would fail signature
        /// verification — drop the signature instead (unsigned
        /// thinking is not echoed, see anthropicBody).
        private var thinkingBlockCount = 0
        private var finishReason = ""
        private var promptTokens = 0
        private var completionTokens = 0
        private var streamError: String? = nil
        /// True only on an explicit finish marker ([DONE] /
        /// message_stop / finish_reason / stop_reason). EOF without
        /// one means the stream was cut — tool calls are unsafe.
        private var sawFinish = false
        // OpenAI: tool_calls keyed by delta index.
        private var openAICalls: [Int: WireToolCall] = [:]
        /// Delta-level Gemini thought signature awaiting its
        /// tool call (see consumeLockedOpenAI).
        private var pendingThoughtSignature: String? = nil
        // Anthropic: content blocks keyed by block index.
        private var anthropicCalls: [Int: WireToolCall] = [:]
        // 边说边干: indexes already handed out early (once each),
        // plus the queue streamBody drains after every line.
        private var readyEmittedIndexes: Set<Int> = []
        private var pendingReadyCalls: [WireToolCall] = []

        init(anthropic: Bool) {
            self.anthropic = anthropic
        }

        var hasPartialOutput: Bool {
            lock.lock(); defer { lock.unlock() }
            return !text.isEmpty || !reasoning.isEmpty
                || !openAICalls.isEmpty || !anthropicCalls.isEmpty
        }

        func consume(line rawLine: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            return consumeLocked(line: rawLine)
        }

        /// Tool calls that became complete since the last drain.
        func drainReadyCalls() -> [WireToolCall] {
            lock.lock(); defer { lock.unlock() }
            let ready = pendingReadyCalls
            pendingReadyCalls = []
            return ready
        }

        /// Queue one call for early execution (once per index).
        /// Arguments are normalised here so the engine's early
        /// execution key matches the final sanitised call.
        private func queueReadyCall(index: Int, call: WireToolCall) {
            guard !readyEmittedIndexes.contains(index) else { return }
            let name = call.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            readyEmittedIndexes.insert(index)
            var ready = call
            ready.name = name
            ready.argumentsJSON =
                LLMTransport.normalizedArgumentsJSON(call.argumentsJSON)
            pendingReadyCalls.append(ready)
        }

        /// OpenAI has no per-call done event (only the choice-level
        /// finish_reason), so completeness is structural: the
        /// accumulated arguments form a closed, non-empty JSON
        /// object. A closed object cannot gain more keys from
        /// later fragments without becoming invalid JSON, and the
        /// non-empty requirement keeps a placeholder "{}" some
        /// gateways send first from firing early. Empty-argument
        /// calls simply take the old end-of-stream path.
        private func isEarlyReadyOpenAI(_ call: WireToolCall) -> Bool {
            let args = call.argumentsJSON
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard args.hasSuffix("}"),
                  let data = args.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let dict = obj as? [String: Any],
                  !dict.isEmpty else { return false }
            return !call.name.trimmingCharacters(in: .whitespaces).isEmpty
        }

        func consumeLocked(line rawLine: String) -> String? {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { return nil }
            let payload = String(line.dropFirst(5))
                .trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" {
                sawFinish = true
                return nil
            }
            guard !payload.isEmpty,
                  let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let dict = obj as? [String: Any] else { return nil }

            if let err = dict["error"] as? [String: Any],
               let message = err["message"] as? String {
                streamError = message
                return nil
            }
            return anthropic ? consumeLockedAnthropic(dict) : consumeLockedOpenAI(dict)
        }

        /// Append-or-replace for streamed fragments: some gateways
        /// resend the full name/arguments on every delta instead of
        /// a fragment, which naive += turns into a doubled name or
        /// invalid JSON. Prefix relation -> keep the longer form.
        static func mergeFragment(_ current: String, _ incoming: String) -> String {
            if incoming.isEmpty { return current }
            if current.isEmpty { return incoming }
            if incoming == current { return current }
            if incoming.hasPrefix(current) { return incoming }
            if current.hasPrefix(incoming) { return current }
            return current + incoming
        }

        /// Text from an OpenAI content value: plain string, or an
        /// array of parts ({type:text|output_text|refusal, ...}).
        /// Returns (visibleText, refusalText).
        static func contentText(_ value: Any?) -> (String, String) {
            if let string = value as? String { return (string, "") }
            guard let parts = value as? [[String: Any]] else { return ("", "") }
            var visible = ""
            var refusal = ""
            for part in parts {
                switch part["type"] as? String {
                case "text", "output_text":
                    visible += (part["text"] as? String) ?? ""
                case "refusal":
                    refusal += (part["refusal"] as? String) ?? ""
                default:
                    break
                }
            }
            return (visible, refusal)
        }

        private func consumeLockedOpenAI(_ dict: [String: Any]) -> String? {
            if let usage = dict["usage"] as? [String: Any] {
                let prompt = LLMTransport.tokenCount(usage["prompt_tokens"])
                let completion = LLMTransport.tokenCount(usage["completion_tokens"])
                let total = LLMTransport.tokenCount(usage["total_tokens"])
                if prompt > 0 { promptTokens = prompt }
                if completion > 0 { completionTokens = completion }
                // total alone must not double-count: derive the
                // missing side instead of adding total on top.
                if promptTokens == 0 && total > 0 {
                    promptTokens = max(0, total - completionTokens)
                }
                if completionTokens == 0 && total > promptTokens && prompt > 0 {
                    completionTokens = total - promptTokens
                }
            }
            guard let choices = dict["choices"] as? [[String: Any]],
                  let choice = choices.first else { return nil }
            if let reason = choice["finish_reason"] as? String, !reason.isEmpty {
                finishReason = reason
                sawFinish = true
            }
            guard let delta = (choice["delta"] as? [String: Any])
                    ?? (choice["message"] as? [String: Any]) else { return nil }
            var changed: String? = nil
            let (visible, refusal) = Self.contentText(delta["content"])
            if !visible.isEmpty {
                text += visible
                changed = visible
            }
            let refusalText = refusal.isEmpty
                ? ((delta["refusal"] as? String) ?? "") : refusal
            if !refusalText.isEmpty {
                text += refusalText
                changed = (changed ?? "") + refusalText
                if finishReason.isEmpty { finishReason = "refusal" }
            }
            // Reasoning deltas ride under several names; collect for
            // echo-back, never emit as answer text.
            for key in ["reasoning_content", "reasoning", "reasoning_text"] {
                if let chunk = delta[key] as? String, !chunk.isEmpty {
                    reasoning = Self.mergeFragment(reasoning, chunk)
                }
            }
            // Gemini may put the signature on the delta itself
            // (text part) before the tool call arrives; stash it
            // for the first call that lacks one.
            if let signature = LLMTransport.thoughtSignature(in: delta) {
                pendingThoughtSignature = signature
            }
            if let calls = delta["tool_calls"] as? [[String: Any]] {
                for call in calls {
                    let index = resolveOpenAIIndex(call)
                    var current = openAICalls[index]
                        ?? WireToolCall(id: "", name: "", argumentsJSON: "")
                    if let id = call["id"] as? String, !id.isEmpty {
                        current.id = id
                    }
                    if let signature = LLMTransport.thoughtSignature(in: call) {
                        current.thoughtSignature = signature
                    } else if current.thoughtSignature.isEmpty,
                              let pending = pendingThoughtSignature {
                        current.thoughtSignature = pending
                        pendingThoughtSignature = nil
                    }
                    if let fn = call["function"] as? [String: Any] {
                        if let name = fn["name"] as? String {
                            current.name = Self.mergeFragment(current.name, name)
                        }
                        if let args = fn["arguments"] as? String {
                            current.argumentsJSON = Self.mergeFragment(
                                current.argumentsJSON, args)
                        } else if let argsObject = fn["arguments"] as? [String: Any],
                                  let data = try? JSONSerialization.data(
                                      withJSONObject: argsObject,
                                      options: [.sortedKeys]) {
                            // Some gateways send arguments as an
                            // object instead of a JSON string.
                            current.argumentsJSON = String(
                                decoding: data, as: UTF8.self)
                        }
                    }
                    openAICalls[index] = current
                }
                for (index, call) in openAICalls.sorted(by: { $0.key < $1.key })
                where isEarlyReadyOpenAI(call) {
                    queueReadyCall(index: index, call: call)
                }
            }
            return changed
        }

        /// Pick the slot a tool_call delta belongs to. Gateways
        /// variously omit `index`, reuse index 0 for sequential
        /// calls, or send the id only on the first fragment.
        private func resolveOpenAIIndex(_ call: [String: Any]) -> Int {
            let incomingId = (call["id"] as? String) ?? ""
            if !incomingId.isEmpty,
               let match = openAICalls.first(where: { $0.value.id == incomingId }) {
                return match.key
            }
            if let index = call["index"] as? Int {
                if let existing = openAICalls[index],
                   !incomingId.isEmpty, !existing.id.isEmpty,
                   existing.id != incomingId,
                   isCompleteCall(existing) {
                    // Same index, new id, previous call finished:
                    // this is a new call, not a fragment.
                    return (openAICalls.keys.max() ?? -1) + 1
                }
                return index
            }
            // No index: reuse the single unfinished call if there is
            // one; otherwise continue the most recent call when the
            // fragment carries no id of its own.
            let unfinished = openAICalls.filter { !isCompleteCall($0.value) }
            if unfinished.count == 1, let only = unfinished.first {
                return only.key
            }
            if incomingId.isEmpty, let last = openAICalls.keys.max() {
                return last
            }
            return (openAICalls.keys.max() ?? -1) + 1
        }

        private func isCompleteCall(_ call: WireToolCall) -> Bool {
            !call.name.isEmpty
                && LLMTransport.isValidArgumentsJSON(call.argumentsJSON)
                && !call.argumentsJSON
                    .trimmingCharacters(in: .whitespaces).isEmpty
        }

        private func consumeLockedAnthropic(_ dict: [String: Any]) -> String? {
            switch dict["type"] as? String {
            case "message_start":
                if let message = dict["message"] as? [String: Any],
                   let usage = message["usage"] as? [String: Any] {
                    // Set, not += : a repeated message_start (gateway
                    // retry inside one stream) must not double-count.
                    // input_tokens excludes cache tokens, so the sum
                    // is the true prompt size.
                    promptTokens = LLMTransport.tokenCount(usage["input_tokens"])
                        + LLMTransport.tokenCount(usage["cache_creation_input_tokens"])
                        + LLMTransport.tokenCount(usage["cache_read_input_tokens"])
                }
            case "content_block_start":
                let index = (dict["index"] as? Int) ?? anthropicCalls.count
                if let block = dict["content_block"] as? [String: Any] {
                    switch block["type"] as? String {
                    case "tool_use":
                        var initialArgs = ""
                        if let input = block["input"] as? [String: Any],
                           !input.isEmpty,
                           let data = try? JSONSerialization.data(
                               withJSONObject: input, options: [.sortedKeys]) {
                            initialArgs = String(decoding: data, as: UTF8.self)
                        }
                        anthropicCalls[index] = WireToolCall(
                            id: (block["id"] as? String) ?? "",
                            name: (block["name"] as? String) ?? "",
                            argumentsJSON: initialArgs)
                    case "thinking":
                        thinkingBlockCount += 1
                        if let thinking = block["thinking"] as? String {
                            reasoning = Self.mergeFragment(reasoning, thinking)
                        }
                        if let signature = block["signature"] as? String,
                           !signature.isEmpty {
                            reasoningSignature = signature
                        }
                    case "text":
                        if let initial = block["text"] as? String, !initial.isEmpty {
                            text += initial
                            return initial
                        }
                    default:
                        break
                    }
                }
            case "content_block_delta":
                let index = (dict["index"] as? Int) ?? 0
                guard let delta = dict["delta"] as? [String: Any] else { return nil }
                switch delta["type"] as? String {
                case "text_delta":
                    if let chunk = delta["text"] as? String, !chunk.isEmpty {
                        text += chunk
                        return chunk
                    }
                case "thinking_delta":
                    if let chunk = delta["thinking"] as? String, !chunk.isEmpty {
                        reasoning = Self.mergeFragment(reasoning, chunk)
                    }
                case "signature_delta":
                    if let signature = delta["signature"] as? String,
                       !signature.isEmpty {
                        reasoningSignature = signature
                    }
                case "input_json_delta":
                    if var call = anthropicCalls[index] {
                        call.argumentsJSON = Self.mergeFragment(
                            call.argumentsJSON,
                            (delta["partial_json"] as? String) ?? "")
                        anthropicCalls[index] = call
                    }
                default:
                    break
                }
            case "content_block_stop":
                // Anthropic's per-block done event: a tool_use
                // block's input_json_delta fragments are complete
                // here (official streaming docs: accumulate, parse
                // after content_block_stop) — the exact 边说边干
                // trigger, no structural guessing needed.
                let index = (dict["index"] as? Int) ?? -1
                if let call = anthropicCalls[index] {
                    queueReadyCall(index: index, call: call)
                }
            case "message_delta":
                if let delta = dict["delta"] as? [String: Any],
                   let reason = delta["stop_reason"] as? String, !reason.isEmpty {
                    finishReason = reason
                    sawFinish = true
                }
                if let usage = dict["usage"] as? [String: Any] {
                    // output_tokens is cumulative; set, never add.
                    let out = LLMTransport.tokenCount(usage["output_tokens"])
                    if out > 0 { completionTokens = out }
                    let input = LLMTransport.tokenCount(usage["input_tokens"])
                    if input > 0 && promptTokens == 0 { promptTokens = input }
                }
            case "message_stop":
                sawFinish = true
            case "error":
                if let err = dict["error"] as? [String: Any],
                   let message = err["message"] as? String {
                    streamError = message
                }
            default:
                break // ping, ...
            }
            return nil
        }

        func result() -> TransportResult {
            lock.lock(); defer { lock.unlock() }
            return resultLocked()
        }

        private func resultLocked() -> TransportResult {
            let source = anthropic ? anthropicCalls : openAICalls
            let ordered = source.keys.sorted().compactMap { source[$0] }
            return TransportResult(
                text: text,
                toolCalls: LLMTransport.sanitizedToolCalls(ordered),
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                finishReason: finishReason,
                streamComplete: sawFinish && streamError == nil,
                reasoningContent: reasoning,
                reasoningSignature: thinkingBlockCount > 1
                    ? "" : reasoningSignature)
        }

        func finish() throws -> TransportResult {
            lock.lock()
            let streamError = self.streamError
            let promptTokens = self.promptTokens
            let completionTokens = self.completionTokens
            let reasoning = self.reasoning
            lock.unlock()
            if let streamError {
                // Context classification only when nothing was
                // emitted: with partial output already shown, a
                // halve-and-retry would stream a second answer
                // into the same buffer. Keep the labelled partial.
                if TransportError.looksLikeContextError(streamError)
                    && !hasPartialOutput {
                    throw TransportError.contextTooLong(streamError)
                }
                if !hasPartialOutput {
                    if promptTokens + completionTokens > 0 {
                        throw TransportError.streamWithUsage(
                            streamError, promptTokens: promptTokens,
                            completionTokens: completionTokens)
                    }
                    throw TransportError.stream(streamError)
                }
                var partial = result()
                partial.streamComplete = false
                partial.text += "\n\n[流式输出中断：\(streamError)，回复未完成，工具未执行]"
                return partial
            }
            var result = result()
            if !result.streamComplete {
                // EOF without a finish marker: the stream was cut.
                // Keep the partial text, labelled; tool calls in it
                // may be truncated and must not execute.
                if result.text.isEmpty && result.toolCalls.isEmpty
                    && reasoning.isEmpty {
                    throw TransportError.stream("流式输出无完成标记即结束（空响应）")
                }
                result.text += "\n\n[流式输出中断：连接提前结束，回复未完成，工具未执行]"
            }
            return result
        }
    }

    // MARK: - Non-streaming parse

    private static func parseWhole(data: Data, anthropic: Bool) throws -> TransportResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            throw TransportError.stream("响应不是合法 JSON")
        }
        if let err = dict["error"] as? [String: Any],
           let message = err["message"] as? String {
            if TransportError.looksLikeContextError(message) {
                throw TransportError.contextTooLong(message)
            }
            throw TransportError.stream(message)
        }
        if anthropic {
            var text = ""
            var reasoning = ""
            var reasoningSignature = ""
            var thinkingBlockCount = 0
            var calls: [WireToolCall] = []
            for block in (dict["content"] as? [[String: Any]]) ?? [] {
                switch block["type"] as? String {
                case "text":
                    text += (block["text"] as? String) ?? ""
                case "thinking":
                    thinkingBlockCount += 1
                    reasoning += (block["thinking"] as? String) ?? ""
                    if let signature = block["signature"] as? String,
                       !signature.isEmpty {
                        reasoningSignature = signature
                    }
                case "tool_use":
                    let input = (block["input"] as? [String: Any]) ?? [:]
                    let argsData = (try? JSONSerialization.data(withJSONObject: input)) ?? Data("{}".utf8)
                    calls.append(WireToolCall(
                        id: (block["id"] as? String) ?? "call_" + UUID().uuidString,
                        name: (block["name"] as? String) ?? "",
                        argumentsJSON: String(decoding: argsData, as: UTF8.self)))
                default:
                    break
                }
            }
            let usage = (dict["usage"] as? [String: Any]) ?? [:]
            let prompt = LLMTransport.tokenCount(usage["input_tokens"])
                + LLMTransport.tokenCount(usage["cache_creation_input_tokens"])
                + LLMTransport.tokenCount(usage["cache_read_input_tokens"])
            return TransportResult(
                text: text,
                toolCalls: LLMTransport.sanitizedToolCalls(calls),
                promptTokens: prompt,
                completionTokens: LLMTransport.tokenCount(usage["output_tokens"]),
                finishReason: (dict["stop_reason"] as? String) ?? "",
                streamComplete: true,
                reasoningContent: reasoning,
                // Same multi-thinking-block guard as the SSE path.
                reasoningSignature: thinkingBlockCount > 1
                    ? "" : reasoningSignature)
        }
        let choice = ((dict["choices"] as? [[String: Any]]) ?? []).first ?? [:]
        let message = (choice["message"] as? [String: Any]) ?? [:]
        var calls: [WireToolCall] = []
        for raw in (message["tool_calls"] as? [[String: Any]]) ?? [] {
            guard let fn = raw["function"] as? [String: Any],
                  let name = fn["name"] as? String, !name.isEmpty else { continue }
            var argumentsJSON = (fn["arguments"] as? String) ?? "{}"
            if let argsObject = fn["arguments"] as? [String: Any],
               let data = try? JSONSerialization.data(
                   withJSONObject: argsObject, options: [.sortedKeys]) {
                argumentsJSON = String(decoding: data, as: UTF8.self)
            }
            calls.append(WireToolCall(
                id: (raw["id"] as? String) ?? "call_" + UUID().uuidString,
                name: name,
                argumentsJSON: argumentsJSON,
                thoughtSignature: LLMTransport.thoughtSignature(in: raw) ?? ""))
        }
        // Signature may ride on the message itself instead of
        // the first tool call; attach it there.
        if !calls.isEmpty, calls[0].thoughtSignature.isEmpty,
           let signature = LLMTransport.thoughtSignature(in: message) {
            calls[0].thoughtSignature = signature
        }
        // Content may be a string or an array of parts; refusal
        // rides in its own field/part and must surface as refusal,
        // not as an empty reply.
        let (visible, refusalPart) = SSEParser.contentText(message["content"])
        let refusal = refusalPart.isEmpty
            ? ((message["refusal"] as? String) ?? "") : refusalPart
        var finishReason = (choice["finish_reason"] as? String) ?? ""
        if !refusal.isEmpty && finishReason.isEmpty {
            finishReason = "refusal"
        }
        var reasoning = ""
        for key in ["reasoning_content", "reasoning", "reasoning_text"] {
            if let value = message[key] as? String, !value.isEmpty {
                reasoning = value
                break
            }
        }
        let usage = (dict["usage"] as? [String: Any]) ?? [:]
        var prompt = LLMTransport.tokenCount(usage["prompt_tokens"])
        var completion = LLMTransport.tokenCount(usage["completion_tokens"])
        let total = LLMTransport.tokenCount(usage["total_tokens"])
        if prompt == 0 && total > 0 { prompt = max(0, total - completion) }
        if completion == 0 && total > prompt && prompt > 0 {
            completion = total - prompt
        }
        return TransportResult(
            text: visible + refusal,
            toolCalls: LLMTransport.sanitizedToolCalls(calls),
            promptTokens: prompt,
            completionTokens: completion,
            finishReason: finishReason,
            streamComplete: true,
            reasoningContent: reasoning)
    }
}
