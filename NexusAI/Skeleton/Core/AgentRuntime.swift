import Foundation

/// v2 AgentRuntime actor: tool batching, tool output stream and
/// plain-text streaming over the sandbox bridge. Pure-v2 wiring
/// helpers below it carry the agent-loop guardrails the v2
/// package lacked (history wire building with tool pairing,
/// repeat/family guard, early-tool box for 边说边干, watchdog,
/// token estimation, argument stubbing, context shrinking);
/// AppStore drives the loop itself.
actor AgentRuntime {
    private let bridge: any NativeSandboxBridge
    private let transport = LLMTransport()
    private let toolEngine = ToolEngine.shared

    init(bridge: any NativeSandboxBridge) {
        self.bridge = bridge
    }

    func toolOutputStream() async -> AsyncStream<ToolOutputChunk> {
        await toolEngine.outputStream()
    }

    func runToolBatch(_ calls: [ToolCallPayload],
                      timeoutSeconds: TimeInterval = 45)
        async -> [(ToolExecutionRecord, String)] {
        await toolEngine.executeBatch(calls,
                                      timeoutSeconds: timeoutSeconds)
    }

    func runQuickShell(command: String,
                       timeoutSeconds: TimeInterval = 60) async throws
        -> BridgeShellResult {
        try await bridge.execShell(command: command,
                                   timeoutSeconds: timeoutSeconds)
    }

    /// Plain-text SSE probe (Settings "测试连接"). Never mock.
    func streamReply(
        provider: ProviderPreset,
        apiKey: String,
        systemPrompt: String,
        messages: [ChatMessage],
        useMockWhenNoKey: Bool
    ) -> AsyncThrowingStream<String, Error> {
        transport.streamResponse(
            provider: provider, apiKey: apiKey,
            systemPrompt: systemPrompt, messages: messages,
            useMockWhenNoKey: false)
    }
}

// MARK: - Loop guardrails (wiring)

enum AgentLoopLimits {
    static let maxSteps = 50
    static let wrapWarnStep = 42
    static let maxToolCallsPerStep = 8
    static let turnTokenHardBudget = 150_000
    static let historyTokenBudget = 48_000
    static let blockForceFinishLimit = 3
    static let inlineImageTotalCapBytes = 8 * 1024 * 1024
    static let earlyToolNames: Set<String> = [
        "shell_execute", "file_read", "memory_get"
    ]
}

/// 边说边干 executions started mid-stream, keyed by
/// name + normalised arguments (early ids are not stable).
/// MainActor-only access.
@MainActor
final class EarlyToolBox {
    struct Entry {
        var task: Task<ToolOutcome, Never>
        var started: Date
        var verdict: RepeatGuard.Verdict
    }
    private var queues: [String: [Entry]] = [:]
    private(set) var startedCount = 0

    static func key(name: String, argumentsJSON: String) -> String {
        name + "\u{1}" + LLMTransport.normalizedArgumentsJSON(argumentsJSON)
    }

    func enqueue(_ entry: Entry, name: String, argumentsJSON: String) {
        queues[Self.key(name: name, argumentsJSON: argumentsJSON),
               default: []].append(entry)
        startedCount += 1
    }

    func pop(name: String, argumentsJSON: String) -> Entry? {
        let key = Self.key(name: name, argumentsJSON: argumentsJSON)
        guard var queue = queues[key], !queue.isEmpty else { return nil }
        let entry = queue.removeFirst()
        queues[key] = queue.isEmpty ? nil : queue
        return entry
    }

    func cancelAll() {
        for queue in queues.values {
            for entry in queue { entry.task.cancel() }
        }
        queues = [:]
    }
}

/// Repeat + family guard: total counts per turn, not streaks.
@MainActor
final class RepeatGuard {
    struct Verdict {
        var blocked: Bool
        var blockMessage: String = ""
        var warning: String? = nil
    }

    private var counts: [String: Int] = [:]
    private var familyCounts: [String: Int] = [:]

    private static func limit(for name: String) -> Int {
        switch name {
        case "file_write", "memory_write", "schedule_task", "ask_user":
            return 1
        case "browser_use":
            return 2
        default:
            return 3
        }
    }

    func check(name: String, argumentsJSON: String) -> Verdict {
        let signature = Self.signature(name: name,
                                       argumentsJSON: argumentsJSON)
        let count = (counts[signature] ?? 0) + 1
        counts[signature] = count
        let limit = Self.limit(for: name)
        if count > limit {
            return Verdict(
                blocked: true,
                blockMessage: "已拦截：\(name) 相同调用本轮已达上限 \(limit) 次，未再执行。请换方法，或根据已有结果直接回答。")
        }
        var warning: String? = nil
        if count == limit, limit > 1 {
            warning = "[提醒] \(name) 相同调用已达上限 \(limit) 次，再调用将被拦截。"
        }
        if let family = Self.familySignature(
            name: name, argumentsJSON: argumentsJSON) {
            let familyCount = (familyCounts[family] ?? 0) + 1
            familyCounts[family] = familyCount
            if familyCount > 2 {
                return Verdict(
                    blocked: true,
                    blockMessage: "已拦截：同一图片的 apple-vision 调用本轮已达上限 2 次（ocr+classify），未再执行。请根据已有结果直接回答，看不清就如实说。")
            }
            if familyCount == 2 {
                warning = "[提醒] 同一图片的 apple-vision 调用已达上限 2 次，再调用将被拦截。"
            }
        }
        return Verdict(blocked: false, warning: warning)
    }

    static func signature(name: String, argumentsJSON: String) -> String {
        var args = LLMTransport.jsonObject(from: argumentsJSON)
        args.removeValue(forKey: "tool_title")
        args.removeValue(forKey: "timeout_seconds")
        args.removeValue(forKey: "timeout")
        let normalized = normalize(args)
        let data = (try? JSONSerialization.data(
            withJSONObject: normalized, options: [.sortedKeys]))
            ?? Data()
        return name + "\u{1}" + String(decoding: data, as: UTF8.self)
    }

    private static func normalize(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (key, item) in dict {
                if ["content", "text", "prompt", "question"]
                    .contains(key), let string = item as? String {
                    out[key] = string
                } else if key == "command", let string = item as? String {
                    out[key] = collapseCommandSpaces(string)
                } else if let string = item as? String {
                    out[key] = string.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                } else {
                    out[key] = normalize(item)
                }
            }
            return out
        case let array as [Any]:
            return array.map(normalize)
        default:
            return value
        }
    }

    private static func collapseCommandSpaces(_ command: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "(?<=[^ \\t\\n])[ \\t]+",
            options: [.anchorsMatchLines]) else {
            return command.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(command.startIndex..., in: command)
        return regex.stringByReplacingMatches(
            in: command, range: range, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func familySignature(name: String,
                                argumentsJSON: String) -> String? {
        guard name == "shell_execute" else { return nil }
        let args = LLMTransport.jsonObject(from: argumentsJSON)
        guard let command = args["command"] as? String,
              firstCapture(pattern: "apple-vision\\s+(\\w+)",
                           in: command) != nil else { return nil }
        let rawImage = firstCapture(
            pattern: "([^\\s\"'()\\[\\]{}<>|;]+\\.(?:jpe?g|png|heic|heif|webp|gif|bmp|tiff?))",
            in: command) ?? ""
        let basename = rawImage.split(separator: "/").last
            .map(String.init) ?? rawImage
        return "apple-vision:\(basename.lowercased())"
    }

    private static func firstCapture(pattern: String,
                                     in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[captureRange])
    }
}

/// Failed-attempt token accounting for one step.
final class FailedUsageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var prompt = 0
    private var completion = 0
    private var storePrompt = 0
    private var storeCompletion = 0

    func add(prompt: Int, completion: Int, countInStore: Bool) {
        lock.lock()
        self.prompt += max(0, prompt)
        self.completion += max(0, completion)
        if countInStore {
            storePrompt += max(0, prompt)
            storeCompletion += max(0, completion)
        }
        lock.unlock()
    }

    /// Returns total tokens for the turn budget; store-counted
    /// part is reported through the closure.
    func fold(recordStore: (Int, Int) -> Void) -> Int {
        lock.lock()
        let total = prompt + completion
        let sp = storePrompt
        let sc = storeCompletion
        prompt = 0; completion = 0; storePrompt = 0; storeCompletion = 0
        lock.unlock()
        if sp + sc > 0 { recordStore(sp, sc) }
        return total
    }
}

enum AgentWire {
    // MARK: Token estimation

    static func estimateTokens(_ text: String) -> Int {
        var tokens = 0.0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v) {
                tokens += 1.0
            } else {
                tokens += 0.3
            }
        }
        return Int(tokens.rounded(.up))
    }

    static func estimateTokens(_ message: WireMessage) -> Int {
        var total = estimateTokens(message.text)
            + estimateTokens(message.reasoningContent)
            + message.images.count * 1500
        for call in message.toolCalls {
            total += estimateTokens(call.name)
                + estimateTokens(call.argumentsJSON)
        }
        return total
    }

    static func estimateTokens(tools: [AgentToolDefinition]) -> Int {
        tools.reduce(0) {
            $0 + estimateTokens($1.name) + estimateTokens($1.description)
                + estimateTokens($1.parametersSchemaJSON)
        }
    }

    // MARK: History building

    static func quotePrefix(quoteText: String?,
                            quoteRole: String?) -> String {
        guard let quoteText,
              !quoteText.trimmingCharacters(
                  in: .whitespacesAndNewlines).isEmpty else { return "" }
        let who = quoteRole == "user" ? "用户" : "助手"
        return "[引用\(who)上一条：\(String(quoteText.prefix(2000)))]\n"
    }

    static func buildHistoryWire(from messages: [ChatMessage],
                                 budgetTokens: Int) -> [WireMessage] {
        var wire: [WireMessage] = []
        for message in messages {
            switch message.role {
            case .user:
                var text = quotePrefix(quoteText: message.quoteText,
                                       quoteRole: message.quoteRole)
                    + message.content
                text += AgentPrompt.attachmentNote(
                    message.attachments, isHistory: true)
                wire.append(WireMessage(role: "user", text: text))
            case .assistant:
                wire.append(WireMessage(
                    role: "assistant", text: message.content,
                    toolCalls: message.toolCalls.map {
                        WireToolCall(
                            id: $0.id, name: $0.name,
                            argumentsJSON: stubLargeArguments(
                                $0.argumentsJSON),
                            thoughtSignature: $0.thoughtSignature ?? "")
                    },
                    reasoningContent: message.reasoningContent,
                    reasoningSignature: message.reasoningSignature))
            case .tool:
                wire.append(WireMessage(
                    role: "tool", text: message.content,
                    toolCallId: message.toolCallID,
                    toolName: message.toolName))
            case .system:
                continue
            }
        }
        wire = sanitize(wire)
        wire = stubOldToolResults(wire, keepRecent: 4)
        return truncate(wire, budgetTokens: budgetTokens)
    }

    /// Repair tool_call/result pairing: drop orphan/duplicate
    /// results, stub unanswered calls, remint empty/duplicate ids.
    static func sanitize(_ wire: [WireMessage]) -> [WireMessage] {
        var out: [WireMessage] = []
        var seenCallIds = Set<String>()
        var answeredIds = Set<String>()
        var pendingRemaps: [(old: String, new: String)] = []
        // First pass: collect call ids (reminting duplicates).
        var remapped: [WireMessage] = []
        for var message in wire {
            if message.role == "assistant", !message.toolCalls.isEmpty {
                var calls: [WireToolCall] = []
                for var call in message.toolCalls {
                    call.name = call.name
                        .trimmingCharacters(in: .whitespaces)
                    guard !call.name.isEmpty else { continue }
                    if call.id.isEmpty || seenCallIds.contains(call.id) {
                        let old = call.id
                        call.id = "call_" + UUID().uuidString
                        // Remap the next unanswered result with the
                        // old id by marking it in a side table via
                        // toolName-independent queue below.
                        pendingRemaps.append((old: old, new: call.id))
                    }
                    seenCallIds.insert(call.id)
                    call.argumentsJSON = stubLargeArguments(
                        call.argumentsJSON)
                    calls.append(call)
                }
                message.toolCalls = calls
            }
            remapped.append(message)
        }
        // Apply remaps in order to tool results.
        var remapQueue = pendingRemaps
        pendingRemaps = []
        for var message in remapped {
            if message.role == "tool" {
                var id = message.toolCallId ?? ""
                if let index = remapQueue.firstIndex(where: {
                    $0.old == id
                }) {
                    id = remapQueue[index].new
                    remapQueue.remove(at: index)
                    message.toolCallId = id
                }
                guard seenCallIds.contains(id),
                      !answeredIds.contains(id) else { continue }
                answeredIds.insert(id)
                if message.text.isEmpty { message.text = "（无结果）" }
                out.append(message)
            } else {
                if message.role == "assistant",
                   message.text.isEmpty, message.toolCalls.isEmpty {
                    message.text = "（无回复）"
                }
                if message.role == "user", message.text.isEmpty {
                    message.text = "（空）"
                }
                out.append(message)
            }
        }
        // Stub unanswered calls right after their assistant step.
        var final: [WireMessage] = []
        for message in out {
            final.append(message)
            if message.role == "assistant" {
                for call in message.toolCalls
                where !answeredIds.contains(call.id) {
                    // Only stub when no result follows anywhere;
                    // results already appended later still count
                    // as answered (answeredIds is global).
                    final.append(WireMessage(
                        role: "tool", text: "（已中断，无结果）",
                        toolCallId: call.id, toolName: call.name))
                    answeredIds.insert(call.id)
                }
            }
        }
        return final
    }


    static func stubOldToolResults(_ wire: [WireMessage],
                                   keepRecent: Int) -> [WireMessage] {
        let toolIndices = wire.indices.filter { wire[$0].role == "tool" }
        guard toolIndices.count > keepRecent else { return wire }
        let stubIndices = Set(toolIndices.dropLast(keepRecent))
        return wire.enumerated().map { index, message in
            guard stubIndices.contains(index),
                  message.text.count > 240 else { return message }
            var copy = message
            let firstLine = message.text
                .split(separator: "\n", maxSplits: 1)
                .first.map(String.init) ?? ""
            copy.text = "[旧工具结果已省略（\(message.toolName ?? "tool")，原 \(message.text.count) 字符）：\(String(firstLine.prefix(120)))…]"
            return copy
        }
    }

    static func truncate(_ wire: [WireMessage],
                         budgetTokens: Int) -> [WireMessage] {
        var wire = wire
        func total() -> Int {
            wire.reduce(0) { $0 + estimateTokens($1) }
        }
        // Drop oldest turn groups (user + following) first.
        while total() > budgetTokens {
            let userIndices = wire.indices.filter {
                wire[$0].role == "user"
            }
            guard userIndices.count > 2,
                  let first = userIndices.first,
                  let second = userIndices.dropFirst().first else {
                break
            }
            wire.removeSubrange(first..<second)
            if let firstUser = wire.firstIndex(where: {
                $0.role == "user"
            }), !wire[firstUser].text.hasPrefix("[上下文已因 token 预算截断]") {
                wire[firstUser].text = "[上下文已因 token 预算截断]\n"
                    + wire[firstUser].text
            }
        }
        // Still over: shrink the largest message.
        var guardCount = 0
        while total() > budgetTokens, guardCount < 40 {
            guardCount += 1
            guard let index = wire.indices.max(by: {
                estimateTokens(wire[$0]) < estimateTokens(wire[$1])
            }) else { break }
            var message = wire[index]
            if !message.reasoningContent.isEmpty {
                message.reasoningContent = ""
                message.reasoningSignature = ""
            } else if message.text.count > 400 {
                let quarter = message.text.count / 4
                message.text = String(message.text.prefix(quarter))
                    + "\n…[已截断]…\n"
                    + String(message.text.suffix(quarter))
            } else if !message.toolCalls.isEmpty {
                message.toolCalls = message.toolCalls.map {
                    var call = $0
                    call.argumentsJSON = "{}"
                    return call
                }
            } else {
                break
            }
            wire[index] = message
        }
        return sanitize(wire)
    }

    /// Context-too-long recovery: strip images, truncate history,
    /// stub turn arguments/reasoning, clip tool results.
    @discardableResult
    static func shrinkForContext(historyWire: inout [WireMessage],
                                 turnWire: inout [WireMessage],
                                 budgetTokens: Int) -> Bool {
        var changed = false
        for index in turnWire.indices where !turnWire[index].images.isEmpty {
            turnWire[index].images = []
            changed = true
        }
        let before = historyWire.reduce(0) { $0 + estimateTokens($1) }
        historyWire = truncate(historyWire, budgetTokens: budgetTokens)
        if historyWire.reduce(0, { $0 + estimateTokens($1) }) < before {
            changed = true
        }
        for index in turnWire.indices {
            if !turnWire[index].reasoningContent.isEmpty {
                turnWire[index].reasoningContent = ""
                turnWire[index].reasoningSignature = ""
                changed = true
            }
            for callIndex in turnWire[index].toolCalls.indices {
                let stubbed = stubLargeArguments(
                    turnWire[index].toolCalls[callIndex].argumentsJSON,
                    tokenLimit: 120)
                if stubbed != turnWire[index].toolCalls[callIndex]
                    .argumentsJSON {
                    turnWire[index].toolCalls[callIndex]
                        .argumentsJSON = stubbed
                    changed = true
                }
            }
            if turnWire[index].role == "tool",
               turnWire[index].text.count > 600 {
                turnWire[index].text =
                    String(turnWire[index].text.prefix(600)) + "…[已截断]"
                changed = true
            }
        }
        return changed
    }

    // MARK: Argument stubbing

    static func stubLargeArguments(_ raw: String,
                                   tokenLimit: Int = 600) -> String {
        let normalized = LLMTransport.normalizedArgumentsJSON(raw)
        guard estimateTokens(normalized) > tokenLimit else {
            return normalized
        }
        guard let data = normalized.data(using: .utf8),
              var dict = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any] else { return "{}" }
        dict = stubValue(dict, depth: 0) as? [String: Any] ?? dict
        func encode(_ dict: [String: Any]) -> String {
            guard let out = try? JSONSerialization.data(
                withJSONObject: dict, options: [.sortedKeys]) else {
                return "{}"
            }
            return String(decoding: out, as: UTF8.self)
        }
        var result = encode(dict)
        // Still over: drop largest non-essential values.
        while estimateTokens(result) > tokenLimit {
            let candidates = dict.keys.filter {
                $0 != "tool_title" && $0 != "path"
            }
            guard let largest = candidates.max(by: {
                estimateTokens(String(describing: dict[$0] ?? ""))
                    < estimateTokens(String(describing: dict[$1] ?? ""))
            }) else { break }
            dict[largest] = "[已省略]"
            result = encode(dict)
        }
        return result
    }

    private static func stubValue(_ value: Any, depth: Int) -> Any {
        switch value {
        case let string as String:
            if string.count > 400 {
                return String(string.prefix(200))
                    + "…[原长 \(string.count) 字符]"
            }
            return string
        case let array as [Any]:
            if depth >= 4 { return "[已折叠]" }
            return array.prefix(20).map { stubValue($0, depth: depth + 1) }
        case let dict as [String: Any]:
            if depth >= 4 { return "[已折叠]" }
            return dict.mapValues { stubValue($0, depth: depth + 1) }
        default:
            return value
        }
    }

    // MARK: Watchdog execution

    @MainActor
    static func executeWithWatchdog(name: String,
                                    argumentsJSON: String) async
        -> ToolOutcome {
        let limit = ToolEngine.watchdogSeconds(
            name: name, argumentsJSON: argumentsJSON)
        let race = ToolRaceBox()
        let toolTask = Task { @MainActor in
            let outcome = await ToolEngine.shared.executeRealTool(
                name: name, argumentsJSON: argumentsJSON)
            race.resume(outcome)
        }
        let watchdogTask = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled else { return }
            race.resume(ToolOutcome(
                text: "工具 \(name) 超过 \(Int(limit)) 秒未返回，已放弃等待并请求取消（沙盒命令会被终止，结果已丢弃）。请换方法或缩小任务重试。",
                isError: true))
        }
        let outcome = await withTaskCancellationHandler {
            await race.wait()
        } onCancel: {
            toolTask.cancel()
            race.resume(ToolOutcome(
                text: "（已停止，沙盒命令已请求取消，结果已丢弃）",
                isError: true))
        }
        toolTask.cancel()
        watchdogTask.cancel()
        return outcome
    }

    private final class ToolRaceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation:
            CheckedContinuation<ToolOutcome, Never>?
        private var pending: ToolOutcome?
        private var resumed = false

        func wait() async -> ToolOutcome {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let pending {
                    self.pending = nil
                    lock.unlock()
                    continuation.resume(returning: pending)
                    return
                }
                self.continuation = continuation
                lock.unlock()
            }
        }

        func resume(_ outcome: ToolOutcome) {
            lock.lock()
            guard !resumed else { lock.unlock(); return }
            resumed = true
            guard let continuation else {
                pending = outcome
                lock.unlock()
                return
            }
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: outcome)
        }
    }

    static func forceFinishReminder(_ reason: String) -> String {
        switch reason {
        case "budget":
            return "[系统提醒] 本轮 token 已达硬预算上限（\(AgentLoopLimits.turnTokenHardBudget)）。不要再调工具，立刻根据已有结果给出最终结论；信息不足就如实说明。"
        case "blocks":
            return "[系统提醒] 重复/同类调用拦截已达上限。不要再调工具，立刻根据已有结果直接回答；信息不足就如实说卡在哪、标注不确定。"
        default:
            return "[系统提醒] 请立刻收尾，给出最终结论，不要再调工具。"
        }
    }
}
