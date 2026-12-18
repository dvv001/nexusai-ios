// ToolEngine — user v2 engine: actor concurrency gate, per-tool
// timeout, live output stream, native dispatch. Pure-v2 wiring:
// the registry is the real 8 tools (every one requires
// tool_title) and dispatch runs them against the retained
// sandbox / browser / scheduler, with env vars and memories
// injected by AppStore. Sandbox-touching tools
// (shell_execute / file_write / browser_use) pass a serial gate
// (max 1) because iSH executes one command at a time.
// v2's extra native tools stay dispatchable but unadvertised.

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
        case .timeout(let tool, let sec):
            return "工具 \(tool) 执行超时（\(Int(sec))s）"
        case .sandboxViolation(let path):
            return "越界路径访问被拒绝：\(path)"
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

/// Wiring outcome of one real tool execution.
struct ToolOutcome: Sendable {
    var text: String
    var isError: Bool = false
    var askQuestion: String? = nil
    /// Sandbox image paths (guest paths) for chat previews.
    var imagePaths: [String] = []
}

actor ToolEngine {
    static let shared = ToolEngine()

    let maxConcurrency: Int
    private let workspaceURL: URL
    private var runningCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var sandboxRunning = false
    private var sandboxWaiters: [CheckedContinuation<Void, Never>] = []
    private var outputContinuations:
        [UUID: AsyncStream<ToolOutputChunk>.Continuation] = [:]

    // Wiring context injected by AppStore (env / memories live in
    // the v2 state layer, not in the tool engine).
    private var envProvider: (@MainActor () -> [String: String])?
    private var memoryProvider: (@MainActor () -> [String])?
    private var memoryWriter: (@MainActor (String) -> Bool)?

    private static let sandboxSerialTools: Set<String> = [
        "shell_execute", "file_write", "browser_use"
    ]
    private static let realTools: Set<String> = [
        "shell_execute", "file_read", "file_write", "browser_use",
        "memory_write", "memory_get", "schedule_task", "ask_user"
    ]

    static let resultCapChars = 4000
    private static let fileReadCapBytes = 256 * 1024
    private static let fileWriteHostCapBytes = 2 * 1024 * 1024
    private static let fileWriteShellCapChars = 384 * 1024

    init(maxConcurrency: Int = 4) {
        self.maxConcurrency = max(1, maxConcurrency)
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let ws = docs.appendingPathComponent("Workspace",
                                             isDirectory: true)
        try? FileManager.default.createDirectory(
            at: ws, withIntermediateDirectories: true)
        self.workspaceURL = ws
    }

    func configure(
        envProvider: @escaping @MainActor () -> [String: String],
        memoryProvider: @escaping @MainActor () -> [String],
        memoryWriter: @escaping @MainActor (String) -> Bool
    ) {
        self.envProvider = envProvider
        self.memoryProvider = memoryProvider
        self.memoryWriter = memoryWriter
    }

    // MARK: - Registry (the real 8 tools)

    static let registry: [AgentToolDefinition] = [
        AgentToolDefinition(
            name: "shell_execute",
            description: "在 Alpine Linux 沙盒里执行 shell 命令。原生能力都是命令：apple-weather（天气，裸跑按定位）、apple-calendar list、apple-reminders list、apple-contacts、apple-speak \"文字\"（朗读）、apple-clipboard get/set、apple-location、apple-photos、apple-notes create（新建备忘录，分享面板确认）、apple-mail send（发邮件，系统面板确认）、apple-message send（发短信，面板确认）、apple-call 号码（拨号确认）、apple-torch on/off（手电筒）、apple-battery（电量）、apple-brightness get/set（亮度）、apple-wifi（网络状态，读不到 SSID）、apple-files import/export（选文件进出沙盒）、apple-camera（拍照贴聊天）、apple-qr generate/scan（二维码）、apple-translate --to en 文字（离线翻译，语言包需已下载）、apple-shortcuts run --name 名字（启动快捷指令，拿不到结果）、apple-music、apple-vision ocr/classify <图片路径>、apple-maps、apple-alarm、apple-bluetooth、apple-listen、ffmpeg、minis-browser-use navigate <url> / screenshot / snapshot、apple-drive（网盘）、nexus-proxy。每个命令加 --help 看用法。工作区 /var/nexus 持久化。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题，5-10 个字，如「获取当前天气」"},\
            "command":{"type":"string","description":"要执行的 shell 命令"},\
            "timeout_seconds":{"type":"number","description":"超时秒数，默认 120，上限 300"}},\
            "required":["tool_title","command"]}
            """),
        AgentToolDefinition(
            name: "file_read",
            description: "读取沙盒里的文本文件（如 /var/nexus/...）。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "path":{"type":"string","description":"文件路径"}},\
            "required":["tool_title","path"]}
            """),
        AgentToolDefinition(
            name: "file_write",
            description: "把文本写入沙盒文件（覆盖），父目录自动创建。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "path":{"type":"string","description":"文件路径"},\
            "content":{"type":"string","description":"文件内容"}},\
            "required":["tool_title","path","content"]}
            """),
        AgentToolDefinition(
            name: "browser_use",
            description: "操作内置浏览器：navigate 打开网址，snapshot 看页面结构，screenshot 截图存 /var/nexus/browser/，click/type/fill 需先 snapshot 拿 ref，show 把浏览器打开给用户看/登录。需要登录时不要索要密码/验证码/手机号，引导用户点「+」→「打开浏览器」自己登录。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "action":{"type":"string","description":"navigate|snapshot|screenshot|click|type|fill|extract|tabs|back|forward|reload|show|hide"},\
            "url":{"type":"string","description":"navigate 时的网址"},\
            "args":{"type":"string","description":"其他动作的附加参数（原样拼到命令后）"}},\
            "required":["tool_title","action"]}
            """),
        AgentToolDefinition(
            name: "memory_write",
            description: "把一条长期记忆存下来（用户偏好、重要事实），以后对话可读。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "text":{"type":"string","description":"要记住的内容，一句话"}},\
            "required":["tool_title","text"]}
            """),
        AgentToolDefinition(
            name: "memory_get",
            description: "读取全部长期记忆。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"}},\
            "required":["tool_title"]}
            """),
        AgentToolDefinition(
            name: "schedule_task",
            description: "建定时任务：每天（或指定星期）hour:minute 执行 prompt（到点发通知并排队运行）。weekdays 用 1=周日…7=周六，省略表示每天。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "title":{"type":"string","description":"任务名"},\
            "prompt":{"type":"string","description":"到点要执行的任务描述"},\
            "hour":{"type":"number","description":"时 0-23"},\
            "minute":{"type":"number","description":"分 0-59"},\
            "weekdays":{"type":"array","items":{"type":"number"},"description":"可选，1=周日…7=周六"}},\
            "required":["tool_title","title","prompt","hour","minute"]}
            """),
        AgentToolDefinition(
            name: "ask_user",
            description: "信息不足、必须由用户决定时，向用户提问并结束本轮。",
            parametersSchemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "question":{"type":"string","description":"要问用户的问题"}},\
            "required":["tool_title","question"]}
            """)
    ]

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

    // MARK: - Concurrency gates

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
        if !sandboxWaiters.isEmpty {
            sandboxWaiters.removeFirst().resume()
        }
    }

    // MARK: - Execution

    /// Agent-path entry: run one real tool through the gates.
    func executeRealTool(name: String, argumentsJSON: String) async
        -> ToolOutcome {
        let serial = Self.sandboxSerialTools.contains(name)
        if serial { await acquireSandbox() }
        await acquireSlot()
        var outcome = await executeInner(name: name,
                                         argumentsJSON: argumentsJSON)
        releaseSlot()
        if serial { releaseSandbox() }
        // Merge preset + scanned sandbox image paths for previews.
        var merged: [String] = []
        for raw in outcome.imagePaths
            + Self.existingImagePaths(in: outcome.text) {
            let path = Self.canonicalImagePath(raw)
            guard !merged.contains(path),
                  let host = ISHOffload.hostPath(forGuestPath: path),
                  FileManager.default.fileExists(atPath: host)
            else { continue }
            merged.append(path)
            if merged.count >= 6 { break }
        }
        outcome.imagePaths = merged
        if !outcome.imagePaths.isEmpty {
            outcome.text += "\n[图片预览已显示在聊天中，用户能直接看到，"
                + "点开可全屏查看/分享/存相册："
                + outcome.imagePaths.joined(separator: "、") + "]"
        }
        emit(callID: name, toolName: name, text: outcome.text,
             isError: outcome.isError)
        return outcome
    }

    func executeBatch(_ calls: [ToolCallPayload],
                      timeoutSeconds: TimeInterval = 45)
        async -> [(ToolExecutionRecord, String)] {
        await withTaskGroup(of: (ToolExecutionRecord, String).self) {
            group in
            for call in calls {
                group.addTask {
                    await self.execute(call,
                                       timeoutSeconds: timeoutSeconds)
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
                title: ToolTitles.title(name: call.name,
                                        argumentsJSON: call.argumentsJSON),
                detail: String(output.prefix(160)),
                elapsedMs: elapsed, succeeded: true)
            return (record, output)
        } catch {
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            let msg = error.localizedDescription
            emit(callID: call.id, toolName: call.name, text: msg,
                 isError: true)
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
                throw ToolExecutionError.timeout(tool: toolName,
                                                 seconds: seconds)
            }
            guard let first = try await group.next() else {
                throw ToolExecutionError.timeout(tool: toolName,
                                                 seconds: seconds)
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
            throw ToolExecutionError.invalidArguments(
                "无法解析 JSON 参数：\(raw)")
        }
        return obj
    }

    // MARK: - Real tool dispatch (wiring)

    private func envPrefix() async -> String {
        guard let envProvider else { return "" }
        let env = await envProvider()
        return EnvWiring.envPrefix(env)
    }

    private func executeInner(name: String, argumentsJSON: String) async
        -> ToolOutcome {
        // Malformed arguments must fail loudly, never degrade to
        // {} and execute with silently-empty fields.
        guard LLMTransport.isValidArgumentsJSON(argumentsJSON) else {
            return ToolOutcome(
                text: "工具参数不是合法 JSON 对象，未执行。请重新调用并给出完整参数。",
                isError: true)
        }
        let args = LLMTransport.jsonObject(from: argumentsJSON)
        switch name {
        case "shell_execute":
            // Build 33: models sometimes send the command as
            // "script" instead of the schema's "command" (seen
            // on device, 7 failed retries). Accept both,
            // "command" first.
            var command = ((args["command"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if command.isEmpty {
                command = ((args["script"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !command.isEmpty else {
                return ToolOutcome(text: "命令为空，未执行。", isError: true)
            }
            let rawTimeout = (args["timeout_seconds"] as? NSNumber)?
                .doubleValue ?? 120
            let timeout = rawTimeout.isFinite
                ? min(300, max(1, rawTimeout)) : 120
            return await Self.shell(await envPrefix() + command,
                                    timeout: timeout)

        case "file_read":
            guard let path = args["path"] as? String, !path.isEmpty else {
                return ToolOutcome(text: "缺少 path，未执行。",
                                   isError: true)
            }
            return await Self.readFile(path: path)

        case "file_write":
            guard let path = args["path"] as? String, !path.isEmpty else {
                return ToolOutcome(text: "缺少 path，未执行。",
                                   isError: true)
            }
            guard let content = args["content"] as? String else {
                return ToolOutcome(
                    text: "缺少 content（或 content 不是字符串），未执行，文件未被改动。请带上完整 content 重新调用。",
                    isError: true)
            }
            return await Self.writeFile(path: path, content: content)

        case "browser_use":
            return await browser(args: args)

        case "memory_write":
            let text = ((args["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                return ToolOutcome(text: "记忆内容为空，未保存。",
                                   isError: true)
            }
            let clipped = String(text.prefix(500))
            guard let memoryWriter else {
                return ToolOutcome(text: "记忆存储未就绪，未保存。",
                                   isError: true)
            }
            let added = await memoryWriter(clipped)
            return ToolOutcome(text: added
                ? "已记住：\(clipped)" : "这条已经记过了：\(clipped)")

        case "memory_get":
            let memories = await memoryProvider?() ?? []
            return ToolOutcome(text: memories.isEmpty
                ? "（暂无长期记忆）" : memories.joined(separator: "\n"))

        case "schedule_task":
            let hour = (args["hour"] as? NSNumber)?.intValue ?? -1
            let minute = (args["minute"] as? NSNumber)?.intValue ?? -1
            guard (0...23).contains(hour), (0...59).contains(minute) else {
                return ToolOutcome(
                    text: "定时任务时间无效：hour 须 0-23、minute 须 0-59，未创建。",
                    isError: true)
            }
            let title = ((args["title"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = ((args["prompt"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !prompt.isEmpty else {
                return ToolOutcome(
                    text: "定时任务缺少 title/prompt，未创建。",
                    isError: true)
            }
            var weekdays: [Int] = []
            if let rawWeekdays = args["weekdays"] {
                guard let raw = rawWeekdays as? [Any] else {
                    return ToolOutcome(
                        text: "weekdays 须为数字数组（1=周日…7=周六），未创建。",
                        isError: true)
                }
                let parsed = raw.compactMap {
                    ($0 as? NSNumber)?.intValue
                }
                guard parsed.count == raw.count,
                      parsed.allSatisfy({ (1...7).contains($0) }) else {
                    return ToolOutcome(
                        text: "weekdays 含无效值（须 1=周日…7=周六），未创建。",
                        isError: true)
                }
                weekdays = Array(Set(parsed)).sorted()
            }
            let task = ISHScheduler.shared.create(
                title: title, kind: "prompt", payload: prompt,
                hour: hour, minute: minute, weekdays: weekdays)
            let when = weekdays.isEmpty ? "每天"
                : "星期 \(weekdays.map(String.init).joined(separator: ","))"
            return ToolOutcome(
                text: "定时任务已建（id \(task.id)）：\(when) "
                    + String(format: "%02d:%02d", hour, minute)
                    + " 执行「\(title)」。"
                    + "注意 iOS 后台唤醒时机由系统决定，到点发通知并排队，打开 app 时补跑。")

        case "ask_user":
            let question = ((args["question"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !question.isEmpty else {
                return ToolOutcome(text: "问题为空，未提问。",
                                   isError: true)
            }
            return ToolOutcome(text: "已向用户提问，等待回复。",
                               askQuestion: question)

        default:
            return ToolOutcome(text: "未知工具：\(name)，未执行。",
                               isError: true)
        }
    }

    private func browser(args: [String: Any]) async -> ToolOutcome {
        let actions = ["navigate", "snapshot", "screenshot", "click",
                       "type", "fill", "extract", "tabs", "back",
                       "forward", "reload", "show", "hide"]
        let rawAction = ((args["action"] as? String) ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard actions.contains(rawAction) else {
            return ToolOutcome(
                text: "browser_use action 无效：「\(rawAction)」。可用：\(actions.joined(separator: "|"))，未执行。",
                isError: true)
        }
        if rawAction == "show" {
            let shown = await MainActor.run {
                ISHBrowserManager.shared.present()
            }
            return ToolOutcome(text: shown
                ? "浏览器已打开给用户。需要登录时让用户在浏览器里自己完成，登录完关闭浏览器回来发「好了」。"
                : "浏览器打开失败（无可用窗口）。", isError: !shown)
        }
        var command = "minis-browser-use \(rawAction)"
        if let url = args["url"] as? String, !url.isEmpty {
            command += " " + EnvWiring.shellQuote(url)
        }
        if let extra = args["args"] as? String, !extra.isEmpty {
            command += " " + extra
        }
        return await Self.shell(await envPrefix() + command, timeout: 180)
    }

    // MARK: - Sandbox shell (stop-aware)

    private final class ResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var continuation: CheckedContinuation<ToolOutcome, Never>?
        private var pending: ToolOutcome?
        private var handle: SandboxExecHandle?
        private var cancelRequested = false

        func setHandle(_ handle: SandboxExecHandle) {
            lock.lock()
            self.handle = handle
            let cancel = cancelRequested
            lock.unlock()
            if cancel { handle.cancel() }
        }

        func cancelSandbox() {
            lock.lock()
            cancelRequested = true
            let handle = self.handle
            lock.unlock()
            handle?.cancel()
        }

        func install(
            _ continuation: CheckedContinuation<ToolOutcome, Never>
        ) {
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

    static func shell(_ command: String, timeout: TimeInterval) async
        -> ToolOutcome {
        let box = ResumeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation)
                let handle = ISHSandbox.shared.exec(
                    command: command, timeout: timeout) { result in
                    switch result {
                    case .success(let shellResult):
                        box.resume(ToolOutcome(
                            text: formatShellResult(
                                shellResult, command: command),
                            isError: shellResult.exitCode != 0
                                || shellResult.cancelled))
                    case .failure(let error):
                        box.resume(ToolOutcome(
                            text: "沙盒执行失败：\(error.localizedDescription)",
                            isError: true))
                    }
                }
                box.setHandle(handle)
            }
        } onCancel: {
            box.cancelSandbox()
            box.resume(ToolOutcome(
                text: "（已停止，沙盒命令已请求取消，结果已丢弃）",
                isError: true))
        }
    }

    private static func formatShellResult(
        _ result: ShellResult, command: String
    ) -> String {
        var parts: [String] = []
        if !result.stdout.isEmpty { parts.append(result.stdout) }
        if !result.stderr.isEmpty {
            parts.append("[stderr]\n" + result.stderr)
        }
        if result.cancelled { parts.append("[已取消]") }
        if result.timedOut { parts.append("[超时，已被沙盒终止]") }
        if result.truncated { parts.append("[输出过长，已在源头截断]") }
        parts.append("[exit \(result.exitCode)]")
        var text = parts.joined(separator: "\n")
        if command.contains("apple-vision") {
            text = compactVisionResult(text)
        }
        return text
    }

    static func compactVisionResult(_ text: String) -> String {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"), start < end else {
            return text
        }
        let jsonPart = String(text[start...end])
        guard let data = jsonPart.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return text }
        var keep: [String: Any] = [:]
        for key in ["text", "summary_zh", "summary", "label", "labels",
                    "classification", "classifications", "results",
                    "faces", "count"] {
            if let value = dict[key] { keep[key] = value }
        }
        let exitNote = text.contains("[exit ") ? "\n[exit 见原文]" : ""
        guard !keep.isEmpty else {
            return String(jsonPart.prefix(1200)) + exitNote
        }
        guard let outData = try? JSONSerialization
            .data(withJSONObject: keep) else { return text }
        var out = String(decoding: outData, as: UTF8.self)
        if out.count > 1500 { out = String(out.prefix(1500)) + "…" }
        return out + exitNote
    }

    // MARK: - File read / write

    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp",
        "tif", "tiff"
    ]

    static func isImagePath(_ path: String) -> Bool {
        imageExtensions.contains(
            (path as NSString).pathExtension.lowercased())
    }

    static func canonicalImagePath(_ path: String) -> String {
        var path = path.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix("nexus://") {
            path = "/var/nexus/" + String(path.dropFirst("nexus://".count))
        } else if path == "/root/workspace" {
            path = "/var/nexus"
        } else if path.hasPrefix("/root/workspace/") {
            path = "/var/nexus"
                + String(path.dropFirst("/root/workspace".count))
        } else if !path.hasPrefix("/") {
            path = "/var/nexus/" + path
        }
        return path
    }

    static func existingImagePaths(in text: String) -> [String] {
        let text = text.count > 32_000
            ? String(text.prefix(16_000)) + "\n"
                + String(text.suffix(16_000))
            : text
        guard text.contains("nexus") || text.contains("/var/external")
        else { return [] }
        var found: [String] = []
        let pattern = "(?:/var/nexus|/root/workspace|/var/external|nexus://)"
            + "[^\\s\"')\\]，。；：、<>]+?\\."
            + "(?:png|jpe?g|gif|webp|heic|heif|bmp|tiff?)(?![\\w.])"
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            let path = canonicalImagePath(String(text[r]))
            guard !found.contains(path),
                  let host = ISHOffload.hostPath(forGuestPath: path),
                  FileManager.default.fileExists(atPath: host)
            else { continue }
            found.append(path)
            if found.count >= 6 { break }
        }
        return found
    }

    private static func readFile(path: String) async -> ToolOutcome {
        if isImagePath(path) {
            if let hostPath = ISHOffload.hostPath(forGuestPath: path),
               FileManager.default.fileExists(atPath: hostPath) {
                let size = (try? FileManager.default
                    .attributesOfItem(atPath: hostPath))?[.size]
                    as? NSNumber
                return ToolOutcome(
                    text: "图片文件 \(path)"
                        + (size.map { "（\($0.intValue) 字节）" } ?? ""),
                    imagePaths: [path])
            }
            return ToolOutcome(text: "图片不存在：\(path)", isError: true)
        }
        if let hostPath = ISHOffload.hostPath(forGuestPath: path) {
            let url = URL(fileURLWithPath: hostPath)
            guard FileManager.default.fileExists(atPath: hostPath) else {
                return ToolOutcome(text: "文件不存在：\(path)",
                                   isError: true)
            }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: fileReadCapBytes)
                    ?? Data()
                let attributes = try? FileManager.default
                    .attributesOfItem(atPath: hostPath)
                let size = (attributes?[.size] as? NSNumber)?.intValue
                    ?? data.count
                if data.contains(0) {
                    return ToolOutcome(
                        text: "二进制文件 \(path)（\(size) 字节），不是文本，未返回内容。需要时用 shell 处理（如 file/xxd/ffmpeg）。")
                }
                var text = String(decoding: data, as: UTF8.self)
                if size > data.count {
                    text += "\n[文件共 \(size) 字节，只读了前 \(data.count) 字节]"
                }
                return ToolOutcome(text: text.isEmpty ? "（空文件）" : text)
            } catch {
                return ToolOutcome(
                    text: "读取失败：\(error.localizedDescription)",
                    isError: true)
            }
        }
        return await shell(
            "head -c \(fileReadCapBytes) -- \(EnvWiring.shellQuote(path))",
            timeout: 60)
    }

    private static func writeFile(path: String, content: String) async
        -> ToolOutcome {
        if let hostPath = ISHOffload.hostPath(forGuestPath: path) {
            let bytes = content.utf8.count
            guard bytes <= fileWriteHostCapBytes else {
                return ToolOutcome(
                    text: "内容 \(bytes) 字节，超过单次写入上限 \(fileWriteHostCapBytes) 字节。请分段追加写入或拆多个文件。",
                    isError: true)
            }
            do {
                let url = URL(fileURLWithPath: hostPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try content.write(to: url, atomically: true,
                                  encoding: .utf8)
                return ToolOutcome(text: "已写入 \(path)（\(bytes) 字节）")
            } catch {
                return ToolOutcome(
                    text: "写入失败：\(error.localizedDescription)",
                    isError: true)
            }
        }
        guard content.count <= fileWriteShellCapChars else {
            return ToolOutcome(
                text: "内容超过 384KB，单次写入会超 shell 参数上限。请分段追加写入（cat >> heredoc 或拆多个文件）。",
                isError: true)
        }
        let dir = (path as NSString).deletingLastPathComponent
        let parent = dir.isEmpty ? "/" : dir
        let b64 = Data(content.utf8).base64EncodedString()
        return await shell(
            "mkdir -p \(EnvWiring.shellQuote(parent)) && printf %s \(EnvWiring.shellQuote(b64)) | base64 -d > \(EnvWiring.shellQuote(path))",
            timeout: 60)
    }

    // MARK: - Result cap + watchdog (wiring)

    static func capResult(_ text: String) -> String {
        guard text.count > resultCapChars else { return text }
        let half = resultCapChars / 2
        let head = String(text.prefix(half))
        let tail = String(text.suffix(half))
        var note = "\n…[中间省略 \(text.count - resultCapChars) 字符]…\n"
        if text.count <= 512 * 1024 {
            let dir = ISHOffload.workspaceHostURL
                .appendingPathComponent("offloads", isDirectory: true)
            let name = ISHOffload.uniqueFileName(extension: "txt")
            do {
                try FileManager.default.createDirectory(
                    at: dir, withIntermediateDirectories: true)
                try text.write(to: dir.appendingPathComponent(name),
                               atomically: true, encoding: .utf8)
                note += "[全文已存 /var/nexus/offloads/\(name)，需要时用 file_read 读]\n"
            } catch {
                note += "[全文存档失败]\n"
            }
        } else {
            note += "[全文过大未存档]\n"
        }
        return head + note + tail
    }

    static func watchdogSeconds(name: String,
                                argumentsJSON: String) -> Double {
        switch name {
        case "shell_execute":
            let args = LLMTransport.jsonObject(from: argumentsJSON)
            let raw = (args["timeout_seconds"] as? NSNumber)?
                .doubleValue ?? 120
            let timeout = raw.isFinite ? min(300, max(1, raw)) : 120
            return timeout + 90
        case "browser_use":
            return 270
        default:
            return 90
        }
    }

    // MARK: - v2 native dispatch (unadvertised extras)

    private func dispatchNative(name: String, callID: String,
                                args: [String: Any],
                                timeoutSeconds: TimeInterval) async throws
        -> String {
        await acquireSlot()
        defer { releaseSlot() }
        switch name {
        case "http_fetch":
            guard let urlStr = args["url"] as? String,
                  let url = URL(string: urlStr) else {
                throw ToolExecutionError.invalidArguments("缺少有效 url 参数")
            }
            var req = URLRequest(url: url)
            req.httpMethod = (args["method"] as? String)?
                .uppercased() ?? "GET"
            req.timeoutInterval = min(timeoutSeconds, 30)
            if let body = args["body"] as? String {
                req.httpBody = Data(body.utf8)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let preview = String(data: data.prefix(65_536),
                                 encoding: .utf8)
                ?? "<binary \(data.count) bytes>"
            return "HTTP \(code)\n\(preview)"

        case "file_list":
            let rel = (args["path"] as? String) ?? ""
            let dir = rel.isEmpty ? workspaceURL
                : try resolveWorkspaceURL(rel)
            let items = try FileManager.default
                .contentsOfDirectory(atPath: dir.path)
            return items.sorted().joined(separator: "\n")

        case "device_info":
            let model = await MainActor.run { UIDevice.current.model }
            let systemVersion = await MainActor.run {
                UIDevice.current.systemVersion
            }
            let memGB = Double(ProcessInfo.processInfo.physicalMemory)
                / 1_073_741_824.0
            let attrs = try? FileManager.default.attributesOfFileSystem(
                forPath: NSHomeDirectory())
            let freeGB = Double((attrs?[.systemFreeSize] as? Int64) ?? 0)
                / 1_073_741_824.0
            return String(
                format: "Device: %@\niOS: %@\nRAM: %.1f GB\nFree Disk: %.1f GB",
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
            guard let expr = args["expression"] as? String,
                  !expr.isEmpty else {
                throw ToolExecutionError.invalidArguments(
                    "缺少 expression 参数")
            }
            let allowed = CharacterSet(charactersIn: "0123456789.+-*/() ")
            guard expr.unicodeScalars.allSatisfy({
                allowed.contains($0)
            }) else {
                throw ToolExecutionError.invalidArguments(
                    "表达式仅支持数字与 + - * / ( )")
            }
            let expression = NSExpression(format: expr)
            guard let value = expression.expressionValue(with: nil,
                                                         context: nil)
            else {
                throw ToolExecutionError.executionFailed("无法求值：\(expr)")
            }
            return "\(value)"

        case "regex_match":
            guard let pattern = args["pattern"] as? String,
                  let text = args["text"] as? String else {
                throw ToolExecutionError.invalidArguments(
                    "缺少 pattern 或 text 参数")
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
        guard candidate.path.hasPrefix(
            workspaceURL.standardizedFileURL.path) else {
            throw ToolExecutionError.sandboxViolation(relativePath)
        }
        return candidate
    }
}
