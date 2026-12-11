//
//  Transport.swift
//  NexusAI Native (build 24) — module B: model transport.
//
//  Two wire protocols behind one internal shape:
//   * OpenAI-compatible Chat Completions (tools / tool_calls), SSE.
//   * Anthropic Messages (tool_use / tool_result blocks), SSE,
//     with prompt caching (cache_control on system + last tool).
//
//  Internal messages are provider-neutral (WireMessage). Conversion
//  merges consecutive same-role messages the way each API requires:
//   * Anthropic: strict user/assistant alternation; every tool_result
//     for one assistant turn folds into ONE user message (tool_result
//     blocks first), images fold into that same user message.
//   * OpenAI: consecutive plain user/assistant texts merge; tool
//     results stay one message each with their tool_call_id.
//
//  Guards living here: 429/5xx backoff retry x2 (only before any
//  streamed text was emitted, so a retry can never duplicate output),
//  120s idle timeout on streaming (watchdog, not just URLSession),
//  context-too-long classification for the engine's halve-and-retry.
//

import Foundation

// MARK: - Internal wire shapes

struct WireToolCall: Sendable {
    var id: String
    var name: String
    var argumentsJSON: String
}

struct WireMessage: Sendable {
    var role: String                 // user | assistant | tool
    var text: String = ""
    var toolCalls: [WireToolCall] = []   // assistant only
    var toolCallId: String? = nil        // tool only
    var toolName: String? = nil          // tool only (for stubs/logs)
    var images: [Data] = []              // current user turn only, JPEG/PNG
}

struct TransportResult: Sendable {
    var text: String
    var toolCalls: [WireToolCall]
    var promptTokens: Int
    var completionTokens: Int
    var finishReason: String
    var totalTokens: Int { promptTokens + completionTokens }
}

enum TransportError: LocalizedError {
    case missingKey
    case invalidEndpoint(String)
    case http(status: Int, message: String, retryAfter: Double?)
    case contextTooLong(String)
    case idleTimeout
    case stream(String)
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
        case .stream(let message):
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

    static func looksLikeContextError(_ message: String) -> Bool {
        let m = message.lowercased()
        let needles = [
            "context_length_exceeded", "context length", "maximum context",
            "too many tokens", "prompt is too long", "input is too long",
            "context window", "exceeds the maximum", "max_tokens",
            "上下文", "超出最大长度", "token 上限"
        ]
        // "max_tokens" alone is ambiguous (it is also a parameter
        // name); only count it with an exceed/too-large neighbour.
        for needle in needles {
            if needle == "max_tokens" {
                if m.contains("max_tokens") &&
                    (m.contains("exceed") || m.contains("too") || m.contains("超过")) {
                    return true
                }
                continue
            }
            if m.contains(needle) { return true }
        }
        return false
    }
}

// MARK: - Transport

enum AgentTransport {

    static let idleTimeoutSeconds: Double = 120
    static let maxStatusRetries = 2          // 429/5xx: retry x2
    private static let backoffSeconds: [Double] = [2, 5]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // Inactivity timeout at the socket layer; the watchdog below
        // is the authoritative 120s idle guard for SSE.
        config.timeoutIntervalForRequest = idleTimeoutSeconds
        config.timeoutIntervalForResource = 1800
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// One model request. `onText` receives the full accumulated text
    /// on every delta (MainActor). Throws TransportError /
    /// CancellationError.
    static func request(provider: ProviderConfig,
                        apiKey: String,
                        system: String,
                        messages: [WireMessage],
                        tools: [ToolDef],
                        onText: @escaping @MainActor (String) -> Void) async throws -> TransportResult {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TransportError.missingKey }
        let anthropic = provider.kind == "anthropic"
            || provider.baseURL.lowercased().contains("/v1/messages")
        let endpoint = try resolveEndpoint(baseURL: provider.baseURL, anthropic: anthropic)

        var attempt = 0
        while true {
            do {
                return try await perform(provider: provider, key: key,
                                         endpoint: endpoint, anthropic: anthropic,
                                         system: system, messages: messages,
                                         tools: tools, onText: onText)
            } catch let error as TransportError where error.isRetryableStatus
                        && attempt < maxStatusRetries {
                // perform() only surfaces a retryable status before
                // any body text was emitted (HTTP status is known
                // before the stream starts), so retrying cannot
                // duplicate visible output.
                let wait = min(error.retryAfterSeconds ?? backoffSeconds[attempt], 30)
                attempt += 1
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                try Task.checkCancellation()
            }
        }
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

    private static func isReasoningModel(_ model: String) -> Bool {
        let m = model.lowercased()
        if m.contains("deepseek-reasoner") || m.contains("deepseek-r1") { return true }
        // o1/o3/o4 family, optionally vendor-prefixed.
        for prefix in ["o1", "o3", "o4"] {
            if m == prefix || m.hasPrefix(prefix + "-") || m.contains("/" + prefix + "-") {
                return true
            }
        }
        return false
    }

    // MARK: One attempt

    private static func perform(provider: ProviderConfig,
                                key: String,
                                endpoint: URL,
                                anthropic: Bool,
                                system: String,
                                messages: [WireMessage],
                                tools: [ToolDef],
                                onText: @escaping @MainActor (String) -> Void) async throws -> TransportResult {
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
            body = anthropicBody(provider: provider, system: system,
                                 messages: messages, tools: tools, stream: useStream)
        } else {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            body = openAIBody(provider: provider, endpoint: endpoint, system: system,
                              messages: messages, tools: tools, stream: useStream)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        if useStream {
            return try await performStreaming(request: request, anthropic: anthropic, onText: onText)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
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
        if TransportError.looksLikeContextError(message) {
            throw TransportError.contextTooLong(message)
        }
        var retryAfter: Double? = nil
        if let raw = http.value(forHTTPHeaderField: "Retry-After"),
           let seconds = Double(raw.trimmingCharacters(in: .whitespaces)) {
            retryAfter = seconds
        }
        throw TransportError.http(status: http.statusCode, message: message,
                                  retryAfter: retryAfter)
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

    private static func openAIBody(provider: ProviderConfig,
                                   endpoint: URL,
                                   system: String,
                                   messages: [WireMessage],
                                   tools: [ToolDef],
                                   stream: Bool) -> [String: Any] {
        var wire: [[String: Any]] = [["role": "system", "content": system]]
        for msg in messages {
            switch msg.role {
            case "tool":
                wire.append([
                    "role": "tool",
                    "tool_call_id": msg.toolCallId ?? "",
                    "content": msg.text.isEmpty ? "（无结果）" : msg.text
                ])
            case "assistant" where !msg.toolCalls.isEmpty:
                wire.append([
                    "role": "assistant",
                    "content": msg.text,
                    "tool_calls": msg.toolCalls.map { call in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": call.argumentsJSON.isEmpty ? "{}" : call.argumentsJSON
                            ]
                        ] as [String: Any]
                    }
                ])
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
                        "parameters": tool.schemaObject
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

    private static func anthropicBody(provider: ProviderConfig,
                                      system: String,
                                      messages: [WireMessage],
                                      tools: [ToolDef],
                                      stream: Bool) -> [String: Any] {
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
                appendUserBlocks([[
                    "type": "tool_result",
                    "tool_use_id": msg.toolCallId ?? "",
                    "content": msg.text.isEmpty ? "（无结果）" : msg.text
                ]])
            case "assistant" where !msg.toolCalls.isEmpty:
                var blocks: [[String: Any]] = []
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
                "input_schema": tool.schemaObject
            ]
        }
        // Prompt caching: breakpoint after the tool list and on the
        // system prompt (the two large, stable prefixes).
        if !toolDefs.isEmpty {
            toolDefs[toolDefs.count - 1]["cache_control"] = ["type": "ephemeral"]
        }

        var body: [String: Any] = [
            "model": provider.model,
            "max_tokens": 8192,
            "stream": stream,
            "system": [[
                "type": "text",
                "text": system,
                "cache_control": ["type": "ephemeral"]
            ]],
            "messages": out
        ]
        if !toolDefs.isEmpty { body["tools"] = toolDefs }
        if !isReasoningModel(provider.model) {
            body["temperature"] = 0.3
        }
        return body
    }

    // MARK: - Small helpers

    static func jsonObject(from string: String) -> [String: Any] {
        guard let data = string.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return [:] }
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

    /// Shared last-activity stamp for the idle watchdog.
    private final class ActivityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date()
        func touch() { lock.lock(); last = Date(); lock.unlock() }
        func idleSeconds() -> Double {
            lock.lock(); defer { lock.unlock() }
            return Date().timeIntervalSince(last)
        }
    }

    private static func performStreaming(request: URLRequest,
                                         anthropic: Bool,
                                         onText: @escaping @MainActor (String) -> Void) async throws -> TransportResult {
        let activity = ActivityBox()
        // Race the stream against the idle watchdog. Whichever
        // finishes first wins; cancelling the group cancels the
        // URLSession byte stream.
        return try await withThrowingTaskGroup(of: TransportResult.self) { group in
            group.addTask {
                try await streamBody(request: request, anthropic: anthropic,
                                     activity: activity, onText: onText)
            }
            group.addTask {
                while true {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    if activity.idleSeconds() > idleTimeoutSeconds {
                        throw TransportError.idleTimeout
                    }
                }
            }
            guard let first = try await group.next() else {
                throw TransportError.stream("空响应")
            }
            group.cancelAll()
            return first
        }
    }

    private static func streamBody(request: URLRequest,
                                   anthropic: Bool,
                                   activity: ActivityBox,
                                   onText: @escaping @MainActor (String) -> Void) async throws -> TransportResult {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw TransportError.network(error.localizedDescription)
        }
        activity.touch()

        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if !(200...299).contains(status) {
            // Drain a bounded error body, then classify. No text has
            // been emitted yet, so 429/5xx retry stays safe.
            var data = Data()
            do {
                for try await byte in bytes {
                    data.append(byte)
                    if data.count >= 64 * 1024 { break }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Body unreadable; the status alone still classifies.
            }
            try checkStatus(response: response, data: data)
            throw TransportError.http(status: status, message: "HTTP \(status)",
                                      retryAfter: nil)
        }

        var parser = SSEParser(anthropic: anthropic)
        do {
            for try await line in bytes.lines {
                activity.touch()
                if let fullText = parser.consume(line: line) {
                    await onText(fullText)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as TransportError {
            throw error
        } catch {
            // Mid-stream drop: keep partial output if we have any,
            // labelled, instead of presenting it as complete.
            if parser.hasPartialOutput {
                var result = parser.result()
                result.text += "\n\n[流式输出中断：\(error.localizedDescription)]"
                return result
            }
            throw TransportError.network(error.localizedDescription)
        }
        return try parser.finish()
    }

    /// Incremental SSE consumer for both protocols.
    private struct SSEParser {
        let anthropic: Bool
        private(set) var text = ""
        private var finishReason = ""
        private var promptTokens = 0
        private var completionTokens = 0
        private var streamError: String? = nil
        // OpenAI: tool_calls keyed by delta index.
        private var openAICalls: [Int: WireToolCall] = [:]
        // Anthropic: content blocks keyed by block index.
        private var anthropicCalls: [Int: WireToolCall] = [:]

        // Explicit init: the synthesized memberwise initializer would be
        // private (private stored properties above) and unreachable from
        // AgentTransport.
        init(anthropic: Bool) {
            self.anthropic = anthropic
        }

        var hasPartialOutput: Bool {
            !text.isEmpty || !openAICalls.isEmpty || !anthropicCalls.isEmpty
        }

        /// Returns the full accumulated text when it changed.
        mutating func consume(line rawLine: String) -> String? {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { return nil }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !payload.isEmpty, payload != "[DONE]",
                  let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let dict = obj as? [String: Any] else { return nil }

            if let err = dict["error"] as? [String: Any],
               let message = err["message"] as? String {
                streamError = message
                return nil
            }
            return anthropic ? consumeAnthropic(dict) : consumeOpenAI(dict)
        }

        private mutating func consumeOpenAI(_ dict: [String: Any]) -> String? {
            if let usage = dict["usage"] as? [String: Any] {
                if let p = usage["prompt_tokens"] as? Int { promptTokens = p }
                if let c = usage["completion_tokens"] as? Int { completionTokens = c }
                if promptTokens == 0, let total = usage["total_tokens"] as? Int {
                    promptTokens = total
                }
            }
            guard let choices = dict["choices"] as? [[String: Any]],
                  let choice = choices.first else { return nil }
            if let reason = choice["finish_reason"] as? String, !reason.isEmpty {
                finishReason = reason
            }
            guard let delta = choice["delta"] as? [String: Any] else { return nil }
            var changed: String? = nil
            if let content = delta["content"] as? String, !content.isEmpty {
                text += content
                changed = text
            }
            if let calls = delta["tool_calls"] as? [[String: Any]] {
                for call in calls {
                    let index = (call["index"] as? Int) ?? openAICalls.count
                    var current = openAICalls[index]
                        ?? WireToolCall(id: "", name: "", argumentsJSON: "")
                    if let id = call["id"] as? String, !id.isEmpty { current.id = id }
                    if let fn = call["function"] as? [String: Any] {
                        if let name = fn["name"] as? String { current.name += name }
                        if let args = fn["arguments"] as? String {
                            current.argumentsJSON += args
                        }
                    }
                    openAICalls[index] = current
                }
            }
            return changed
        }

        private mutating func consumeAnthropic(_ dict: [String: Any]) -> String? {
            switch dict["type"] as? String {
            case "message_start":
                if let message = dict["message"] as? [String: Any],
                   let usage = message["usage"] as? [String: Any] {
                    promptTokens += (usage["input_tokens"] as? Int) ?? 0
                    promptTokens += (usage["cache_creation_input_tokens"] as? Int) ?? 0
                    promptTokens += (usage["cache_read_input_tokens"] as? Int) ?? 0
                }
            case "content_block_start":
                let index = (dict["index"] as? Int) ?? anthropicCalls.count
                if let block = dict["content_block"] as? [String: Any] {
                    if block["type"] as? String == "tool_use" {
                        anthropicCalls[index] = WireToolCall(
                            id: (block["id"] as? String) ?? "",
                            name: (block["name"] as? String) ?? "",
                            argumentsJSON: "")
                    } else if block["type"] as? String == "text",
                              let initial = block["text"] as? String, !initial.isEmpty {
                        text += initial
                        return text
                    }
                }
            case "content_block_delta":
                let index = (dict["index"] as? Int) ?? 0
                guard let delta = dict["delta"] as? [String: Any] else { return nil }
                switch delta["type"] as? String {
                case "text_delta":
                    if let chunk = delta["text"] as? String, !chunk.isEmpty {
                        text += chunk
                        return text
                    }
                case "input_json_delta":
                    if var call = anthropicCalls[index] {
                        call.argumentsJSON += (delta["partial_json"] as? String) ?? ""
                        anthropicCalls[index] = call
                    }
                default:
                    break
                }
            case "message_delta":
                if let delta = dict["delta"] as? [String: Any],
                   let reason = delta["stop_reason"] as? String, !reason.isEmpty {
                    finishReason = reason
                }
                if let usage = dict["usage"] as? [String: Any],
                   let out = usage["output_tokens"] as? Int {
                    completionTokens = out
                }
            default:
                break // ping, content_block_stop, message_stop, ...
            }
            return nil
        }

        func result() -> TransportResult {
            let source = anthropic ? anthropicCalls : openAICalls
            let calls = source.keys.sorted().compactMap { index -> WireToolCall? in
                guard var call = source[index], !call.name.isEmpty else { return nil }
                if call.id.isEmpty { call.id = "call_" + UUID().uuidString }
                if call.argumentsJSON.isEmpty { call.argumentsJSON = "{}" }
                return call
            }
            return TransportResult(text: text, toolCalls: calls,
                                   promptTokens: promptTokens,
                                   completionTokens: completionTokens,
                                   finishReason: finishReason)
        }

        func finish() throws -> TransportResult {
            if let streamError {
                if TransportError.looksLikeContextError(streamError) {
                    throw TransportError.contextTooLong(streamError)
                }
                if !hasPartialOutput {
                    throw TransportError.stream(streamError)
                }
                var partial = result()
                partial.text += "\n\n[流式输出中断：\(streamError)]"
                return partial
            }
            return result()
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
            var calls: [WireToolCall] = []
            for block in (dict["content"] as? [[String: Any]]) ?? [] {
                switch block["type"] as? String {
                case "text":
                    text += (block["text"] as? String) ?? ""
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
            let prompt = ((usage["input_tokens"] as? Int) ?? 0)
                + ((usage["cache_creation_input_tokens"] as? Int) ?? 0)
                + ((usage["cache_read_input_tokens"] as? Int) ?? 0)
            return TransportResult(
                text: text,
                toolCalls: calls.filter { !$0.name.isEmpty },
                promptTokens: prompt,
                completionTokens: (usage["output_tokens"] as? Int) ?? 0,
                finishReason: (dict["stop_reason"] as? String) ?? "")
        }
        let choice = ((dict["choices"] as? [[String: Any]]) ?? []).first ?? [:]
        let message = (choice["message"] as? [String: Any]) ?? [:]
        var calls: [WireToolCall] = []
        for raw in (message["tool_calls"] as? [[String: Any]]) ?? [] {
            guard let fn = raw["function"] as? [String: Any],
                  let name = fn["name"] as? String, !name.isEmpty else { continue }
            calls.append(WireToolCall(
                id: (raw["id"] as? String) ?? "call_" + UUID().uuidString,
                name: name,
                argumentsJSON: (fn["arguments"] as? String) ?? "{}"))
        }
        let usage = (dict["usage"] as? [String: Any]) ?? [:]
        return TransportResult(
            text: (message["content"] as? String) ?? "",
            toolCalls: calls,
            promptTokens: (usage["prompt_tokens"] as? Int) ?? 0,
            completionTokens: (usage["completion_tokens"] as? Int) ?? 0,
            finishReason: (choice["finish_reason"] as? String) ?? "")
    }
}
