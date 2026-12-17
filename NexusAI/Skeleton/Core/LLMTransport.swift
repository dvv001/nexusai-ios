// Skeleton LLMTransport (SSE via URLSession AsyncBytes), mock removed.
// Role in the full swap: provider connectivity test from Settings.
// The chat/agent path itself runs through AgentEngine +
// AgentTransport (tool calling, early tool execution, retries),
// which this plain-text stream cannot replace without losing tools.

import Foundation

enum LLMTransportError: LocalizedError {
    case invalidURL
    case missingAPIKey
    case httpError(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "模型接口地址无效。"
        case .missingAPIKey:
            return "未配置 API Key，请前往「设置 → 模型供应商」填写密钥。"
        case .httpError(let code, let msg):
            return "请求失败（HTTP \(code)）：\(msg)"
        }
    }
}

struct LLMTransport: Sendable {
    func streamResponse(
        provider: ProviderPreset,
        apiKey: String,
        systemPrompt: String,
        messages: [ChatMessage],
        useMockWhenNoKey: Bool
    ) -> AsyncThrowingStream<String, Error> {
        // Full-swap: no mock/demo stream. A missing key is an
        // honest error; the user fills his own key in Settings.
        _ = useMockWhenNoKey
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return liveStream(provider: provider, apiKey: trimmedKey, systemPrompt: systemPrompt, messages: messages)
    }

    private func liveStream(
        provider: ProviderPreset,
        apiKey: String,
        systemPrompt: String,
        messages: [ChatMessage]
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !apiKey.isEmpty else {
                        throw LLMTransportError.missingAPIKey
                    }
                    guard let url = URL(string: provider.baseURL) else {
                        throw LLMTransportError.invalidURL
                    }

                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 180
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")

                    switch provider.apiProtocol {
                    case .openAICompatible:
                        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                        var apiMessages: [[String: String]] = []
                        if !systemPrompt.isEmpty {
                            apiMessages.append(["role": "system", "content": systemPrompt])
                        }
                        for msg in messages.suffix(40) where msg.role == .user || msg.role == .assistant {
                            apiMessages.append(["role": msg.role.rawValue, "content": msg.content])
                        }
                        let payload: [String: Any] = [
                            "model": provider.model,
                            "messages": apiMessages,
                            "stream": true
                        ]
                        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

                    case .anthropic:
                        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                        let apiMessages: [[String: String]] = messages.suffix(40)
                            .filter { $0.role == .user || $0.role == .assistant }
                            .map { ["role": $0.role.rawValue, "content": $0.content] }
                        var payload: [String: Any] = [
                            "model": provider.model,
                            "max_tokens": 4096,
                            "messages": apiMessages,
                            "stream": true
                        ]
                        if !systemPrompt.isEmpty {
                            payload["system"] = systemPrompt
                        }
                        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
                    }

                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw LLMTransportError.httpError(statusCode: -1, message: "无效的 HTTP 响应")
                    }
                    guard (200...299).contains(http.statusCode) else {
                        var bodyText = ""
                        for try await line in bytes.lines {
                            bodyText += line
                            if bodyText.count > 400 { break }
                        }
                        throw LLMTransportError.httpError(statusCode: http.statusCode, message: bodyText)
                    }

                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard line.hasPrefix("data:") else { continue }
                        let dataStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if dataStr == "[DONE]" { break }
                        guard let data = dataStr.data(using: .utf8),
                              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            continue
                        }

                        if provider.apiProtocol == .openAICompatible {
                            if let choices = json["choices"] as? [[String: Any]],
                               let delta = choices.first?["delta"] as? [String: Any],
                               let text = delta["content"] as? String {
                                continuation.yield(text)
                            }
                        } else {
                            if let type = json["type"] as? String,
                               type == "content_block_delta",
                               let delta = json["delta"] as? [String: Any],
                               let text = delta["text"] as? String {
                                continuation.yield(text)
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
