// ToolEngine — user v2 engine (2026-12-18 merge), adapted to the
// real tool set. The v2 actor concurrency gate, per-tool timeout,
// live output stream and native dispatch are kept; the registry is
// the real 8 tools (schemas from AgentTools.all) and dispatch for
// those 8 routes to AgentTools.execute, so shell still runs in the
// real iSH/Alpine sandbox. Sandbox-touching tools
// (shell_execute / file_write / browser_use) pass a serial gate
// (max 1) because iSH executes one command at a time — the gate
// must never let shell commands truly run concurrently in the
// sandbox. Read-only / native tools use the v2 gate (max 4).
// v2's extra native tools (http_fetch, file_list, device_info,
// clipboard, datetime, math, regex) stay dispatchable but are not
// advertised to the model; the advertised set remains the 8.

import Foundation
import UIKit

enum ToolExecutionError: LocalizedError, Sendable {
    case unknownTool(String)
    case invalidArguments(String)
    case timeout(tool: String, seconds: TimeInterval)
    case sandboxViolation(String)
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .unknownTool(let name): return "未知工具：\(name)"
        case .invalidArguments(let msg): return "工具参数错误：\(msg)"
        case .timeout(let tool, let sec): return "工具 \(tool) 执行超时（\(Int(sec))s）"
        case .sandboxViolation(let path): return "越界路径访问被拒绝：\(path)"
        case .executionFailed(let msg): return "工具执行失败：\(msg)"
        }
    }
}

struct AgentToolDefinition: Sendable {
    let name: String
    let description: String
    /// JSON schema as text (Sendable); parsed on demand.
    let parametersSchemaJSON: String

    var parametersSchema: [String: Any] {
        LLMTransport.jsonObject(from: parametersSchemaJSON)
    }

    func openAISchema() -> [String: Any] {
        ["type": "function",
         "function": ["name": name, "description": description,
                      "parameters": parametersSchema]]
    }

    func anthropicSchema() -> [String: Any] {
        ["name": name, "description": description,
         "input_schema": parametersSchema]
    }
}

actor ToolEngine {
    static let shared = ToolEngine()

    let maxConcurrency: Int
    private let workspaceURL: URL
    private var runningCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var sandboxRunning = false
    private var sandboxWaiters: [CheckedContinuation<Void, Never>] = []
    private var outputContinuations: [UUID: AsyncStream<ToolOutputChunk>.Continuation] = [:]

    /// Tools that touch the single iSH sandbox instance: strictly
    /// serial, exactly as the sandbox queue itself is.
    private static let sandboxSerialTools: Set<String> = [
        "shell_execute", "file_write", "browser_use"
    ]
    /// The real advertised tool set.
    private static let realTools: Set<String> = [
        "shell_execute", "file_read", "file_write", "browser_use",
        "memory_write", "memory_get", "schedule_task", "ask_user"
    ]

    init(maxConcurrency: Int = 4) {
        self.maxConcurrency = max(1, maxConcurrency)
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let ws = docs.appendingPathComponent("Workspace", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: ws, withIntermediateDirectories: true)
        self.workspaceURL = ws
    }

    /// Registry = the real 8 tools, schemas verbatim from AgentTools.
    static var registry: [AgentToolDefinition] {
        AgentTools.all.map {
            AgentToolDefinition(name: $0.name, description: $0.description,
                                parametersSchemaJSON: $0.schemaJSON)
        }
    }

    // MARK: - Live output stream (v2)

    func outputStream() -> AsyncStream<ToolOutputChunk> {
        let id = UUID()
        return AsyncStream { continuation in
            self.outputContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        outputContinuations.removeValue(forKey: id)
    }

    private func emit(callID: String, toolName: String, text: String,
                      isError: Bool = false) {
        let chunk = ToolOutputChunk(callID: callID, toolName: toolName,
                                    text: text, isError: isError)
        for cont in outputContinuations.values { cont.yield(chunk) }
    }

    // MARK: - Concurrency gates (v2 gate + sandbox serial gate)

    private func acquireSlot() async {
        if runningCount < maxConcurrency {
            runningCount += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
        runningCount += 1
    }

    private func releaseSlot() {
        runningCount = max(0, runningCount - 1)
        if !waiters.isEmpty { waiters.removeFirst().resume() }
    }

    private func acquireSandbox() async {
        if !sandboxRunning {
            sandboxRunning = true
            return
        }
        await withCheckedContinuation { sandboxWaiters.append($0) }
        sandboxRunning = true
    }

    private func releaseSandbox() {
        sandboxRunning = false
        if !sandboxWaiters.isEmpty { sandboxWaiters.removeFirst().resume() }
    }

    // MARK: - Execution

    /// Agent-path entry: run one real tool through the gates and
    /// return the engine's ToolOutcome unchanged (image previews,
    /// ask_user question, error flag all preserved).
    func executeRealTool(name: String, argumentsJSON: String) async -> ToolOutcome {
        let serial = Self.sandboxSerialTools.contains(name)
        if serial { await acquireSandbox() }
        await acquireSlot()
        let outcome = await AgentTools.execute(
            name: name, argumentsJSON: argumentsJSON)
        releaseSlot()
        if serial { releaseSandbox() }
        emit(callID: name, toolName: name, text: outcome.text,
             isError: outcome.isError)
        return outcome
    }

    func executeBatch(_ calls: [ToolCallPayload],
                      timeoutSeconds: TimeInterval = 45)
        async -> [(ToolExecutionRecord, String)] {
        await withTaskGroup(of: (ToolExecutionRecord, String).self) { group in
            for call in calls {
                group.addTask {
                    await self.execute(call, timeoutSeconds: timeoutSeconds)
                }
            }
            var results: [(ToolExecutionRecord, String)] = []
            for await item in group { results.append(item) }
            return results
        }
    }

    func execute(_ call: ToolCallPayload,
                 timeoutSeconds: TimeInterval = 45)
        async -> (ToolExecutionRecord, String) {
        let start = Date()
        do {
            let output: String
            if Self.realTools.contains(call.name) {
                let outcome = await executeRealTool(
                    name: call.name, argumentsJSON: call.argumentsJSON)
                if outcome.isError {
                    throw ToolExecutionError.executionFailed(outcome.text)
                }
                output = outcome.text
            } else {
                let args = try parseArguments(call.argumentsJSON)
                output = try await withTimeout(
                    seconds: timeoutSeconds, toolName: call.name) {
                    try await self.dispatchNative(
                        name: call.name, callID: call.id, args: args,
                        timeoutSeconds: timeoutSeconds)
                }
            }
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            emit(callID: call.id, toolName: call.name, text: output)
            let record = ToolExecutionRecord(
                callID: call.id, name: call.name,
                title: AgentTools.title(
                    of: WireToolCall(id: call.id, name: call.name,
                                     argumentsJSON: call.argumentsJSON)),
                detail: String(output.prefix(160)),
                elapsedMs: elapsed, succeeded: true)
            return (record, output)
        } catch {
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            let msg = error.localizedDescription
            emit(callID: call.id, toolName: call.name, text: msg, isError: true)
            let record = ToolExecutionRecord(
                callID: call.id, name: call.name, title: call.name,
                detail: msg, elapsedMs: elapsed, succeeded: false)
            return (record, "ERROR: \(msg)")
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval, toolName: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(
                    nanoseconds: UInt64(max(1, seconds) * 1_000_000_000))
                throw ToolExecutionError.timeout(tool: toolName, seconds: seconds)
            }
            guard let first = try await group.next() else {
                throw ToolExecutionError.timeout(tool: toolName, seconds: seconds)
            }
            group.cancelAll()
            return first
        }
    }

    private func parseArguments(_ raw: String) throws -> [String: Any] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            throw ToolExecutionError.invalidArguments("无法解析 JSON 参数：\(raw)")
        }
        return obj
    }

    // MARK: - v2 native dispatch (non-advertised extras only;
    // file_read/file_write/shell_execute go to the real tools above)

    private func dispatchNative(name: String, callID: String,
                                args: [String: Any],
                                timeoutSeconds: TimeInterval) async throws -> String {
        await acquireSlot()
        defer { releaseSlot() }
        switch name {
        case "http_fetch":
            guard let urlStr = args["url"] as? String,
                  let url = URL(string: urlStr) else {
                throw ToolExecutionError.invalidArguments("缺少有效 url 参数")
            }
            var req = URLRequest(url: url)
            req.httpMethod = (args["method"] as? String)?.uppercased() ?? "GET"
            req.timeoutInterval = min(timeoutSeconds, 30)
            if let body = args["body"] as? String {
                req.httpBody = Data(body.utf8)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let preview = String(data: data.prefix(65_536), encoding: .utf8)
                ?? "<binary \(data.count) bytes>"
            return "HTTP \(code)\n\(preview)"

        case "file_list":
            let rel = (args["path"] as? String) ?? ""
            let dir = rel.isEmpty ? workspaceURL : try resolveWorkspaceURL(rel)
            let items = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            return items.sorted().joined(separator: "\n")

        case "device_info":
            let model = await MainActor.run { UIDevice.current.model }
            let systemVersion = await MainActor.run { UIDevice.current.systemVersion }
            let memGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
            let attrs = try? FileManager.default.attributesOfFileSystem(
                forPath: NSHomeDirectory())
            let freeGB = Double((attrs?[.systemFreeSize] as? Int64) ?? 0)
                / 1_073_741_824.0
            return String(format: "Device: %@\niOS: %@\nRAM: %.1f GB\nFree Disk: %.1f GB",
                          model, systemVersion, memGB, freeGB)

        case "clipboard_get":
            return await MainActor.run { UIPasteboard.general.string ?? "" }

        case "clipboard_set":
            guard let text = args["text"] as? String else {
                throw ToolExecutionError.invalidArguments("缺少 text 参数")
            }
            await MainActor.run { UIPasteboard.general.string = text }
            return "已复制到剪贴板（\(text.count) 字符）"

        case "datetime_now":
            let fmt = ISO8601DateFormatter()
            fmt.timeZone = .current
            fmt.formatOptions = [.withInternetDateTime, .withTimeZone]
            return "\(fmt.string(from: .now)) (\(TimeZone.current.identifier))"

        case "math_eval":
            guard let expr = args["expression"] as? String, !expr.isEmpty else {
                throw ToolExecutionError.invalidArguments("缺少 expression 参数")
            }
            let allowed = CharacterSet(charactersIn: "0123456789.+-*/() ")
            guard expr.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                throw ToolExecutionError.invalidArguments(
                    "表达式仅支持数字与 + - * / ( )")
            }
            let expression = NSExpression(format: expr)
            guard let value = expression.expressionValue(with: nil, context: nil)
            else {
                throw ToolExecutionError.executionFailed("无法求值：\(expr)")
            }
            return "\(value)"

        case "regex_match":
            guard let pattern = args["pattern"] as? String,
                  let text = args["text"] as? String else {
                throw ToolExecutionError.invalidArguments("缺少 pattern 或 text 参数")
            }
            let regex = try NSRegularExpression(pattern: pattern)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let matches = regex.matches(in: text, range: range)
                .compactMap { match -> String? in
                    Range(match.range, in: text).map { String(text[$0]) }
                }
            return matches.isEmpty ? "无匹配" : matches.joined(separator: "\n")

        default:
            throw ToolExecutionError.unknownTool(name)
        }
    }

    private func resolveWorkspaceURL(_ relativePath: String) throws -> URL {
        let cleaned = relativePath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty, !cleaned.contains("..") else {
            throw ToolExecutionError.sandboxViolation(relativePath)
        }
        let candidate = workspaceURL.appendingPathComponent(cleaned)
            .standardizedFileURL
        guard candidate.path.hasPrefix(workspaceURL.standardizedFileURL.path)
        else {
            throw ToolExecutionError.sandboxViolation(relativePath)
        }
        return candidate
    }
}
