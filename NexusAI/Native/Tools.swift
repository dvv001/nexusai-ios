//
//  Tools.swift
//  NexusAI Native (build 24) — module B: tool definitions, tool
//  execution, system prompt.
//
//  Eight tools, every one requires tool_title. All native capability
//  (apple-* commands, ffmpeg, browser, drives) lives behind
//  shell_execute / browser_use in the Alpine sandbox, exactly as in
//  the WebApp build; this is a native reimplementation, not a port.
//
//  Output discipline: results are capped at the source (file_read
//  reads a bounded prefix, shell output is already capped by
//  ISHSandbox) and again by capResult() before they reach the model
//  or the persisted session. Full text of an over-cap result is
//  offloaded to workspace/offloads/ on the host filesystem directly
//  (no base64-through-argv like the JS build needed).
//

import Foundation

struct ToolDef: Sendable {
    var name: String
    var description: String
    var schemaJSON: String

    var schemaObject: [String: Any] {
        AgentTransport.jsonObject(from: schemaJSON)
    }
}

struct ToolOutcome: Sendable {
    var text: String
    var isError: Bool = false
    var askQuestion: String? = nil
    /// Sandbox image paths (guest paths) this result produced or
    /// referenced; the chat renders a real preview for each.
    var imagePaths: [String] = []
}

enum AgentTools {

    static let resultCapChars = 4000
    private static let fileReadCapBytes = 256 * 1024
    private static let fileWriteHostCapBytes = 2 * 1024 * 1024
    private static let fileWriteShellCapChars = 384 * 1024

    // MARK: - Definitions (all require tool_title)

    static let all: [ToolDef] = [
        ToolDef(
            name: "shell_execute",
            description: "在 Alpine Linux 沙盒里执行 shell 命令。原生能力都是命令：apple-weather（天气，裸跑按定位）、apple-calendar list、apple-reminders list、apple-contacts、apple-speak \"文字\"（朗读）、apple-clipboard get/set、apple-location、apple-photos、apple-music、apple-vision ocr/classify <图片路径>、apple-health、apple-home、apple-maps、apple-alarm、apple-bluetooth、apple-listen、apple-nfc、ffmpeg、minis-browser-use navigate <url> / screenshot / snapshot、apple-drive（网盘）、nexus-proxy。每个命令加 --help 看用法。工作区 /var/nexus 持久化。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题，5-10 个字，如「获取当前天气」"},\
            "command":{"type":"string","description":"要执行的 shell 命令"},\
            "timeout_seconds":{"type":"number","description":"超时秒数，默认 120，上限 300"}},\
            "required":["tool_title","command"]}
            """),
        ToolDef(
            name: "file_read",
            description: "读取沙盒里的文本文件（如 /var/nexus/...）。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "path":{"type":"string","description":"文件路径"}},\
            "required":["tool_title","path"]}
            """),
        ToolDef(
            name: "file_write",
            description: "把文本写入沙盒文件（覆盖），父目录自动创建。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "path":{"type":"string","description":"文件路径"},\
            "content":{"type":"string","description":"文件内容"}},\
            "required":["tool_title","path","content"]}
            """),
        ToolDef(
            name: "browser_use",
            description: "操作内置浏览器：navigate 打开网址，snapshot 看页面结构，screenshot 截图存 /var/nexus/browser/，click/type/fill 需先 snapshot 拿 ref，show 把浏览器打开给用户看/登录。需要登录时不要索要密码/验证码/手机号，引导用户点「+」→「打开浏览器」自己登录。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "action":{"type":"string","description":"navigate|snapshot|screenshot|click|type|fill|extract|tabs|back|forward|reload|show|hide"},\
            "url":{"type":"string","description":"navigate 时的网址"},\
            "args":{"type":"string","description":"其他动作的附加参数（原样拼到命令后）"}},\
            "required":["tool_title","action"]}
            """),
        ToolDef(
            name: "memory_write",
            description: "把一条长期记忆存下来（用户偏好、重要事实），以后对话可读。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "text":{"type":"string","description":"要记住的内容，一句话"}},\
            "required":["tool_title","text"]}
            """),
        ToolDef(
            name: "memory_get",
            description: "读取全部长期记忆。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"}},\
            "required":["tool_title"]}
            """),
        ToolDef(
            name: "schedule_task",
            description: "建定时任务：每天（或指定星期）hour:minute 执行 prompt（到点发通知并排队运行）。weekdays 用 1=周日…7=周六，省略表示每天。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "title":{"type":"string","description":"任务名"},\
            "prompt":{"type":"string","description":"到点要执行的任务描述"},\
            "hour":{"type":"number","description":"时 0-23"},\
            "minute":{"type":"number","description":"分 0-59"},\
            "weekdays":{"type":"array","items":{"type":"number"},"description":"可选，1=周日…7=周六"}},\
            "required":["tool_title","title","prompt","hour","minute"]}
            """),
        ToolDef(
            name: "ask_user",
            description: "信息不足、必须由用户决定时，向用户提问并结束本轮。",
            schemaJSON: """
            {"type":"object","properties":{\
            "tool_title":{"type":"string","description":"给用户看的简短标题"},\
            "question":{"type":"string","description":"要问用户的问题"}},\
            "required":["tool_title","question"]}
            """)
    ]

    // MARK: - Argument helpers

    static func parseArgs(_ argumentsJSON: String) -> [String: Any] {
        AgentTransport.jsonObject(from: argumentsJSON)
    }

    /// Chinese display name per tool, used whenever the model omits
    /// tool_title (or an old session stored the raw tool name).
    static func defaultTitle(for name: String) -> String {
        switch name {
        case "shell_execute": return "执行命令"
        case "file_read": return "读取文件"
        case "file_write": return "写入文件"
        case "browser_use": return "操作浏览器"
        case "memory_write": return "保存记忆"
        case "memory_get": return "读取记忆"
        case "schedule_task": return "创建定时任务"
        case "ask_user": return "向你提问"
        default: return name.isEmpty ? "工具" : name
        }
    }

    static func title(of call: WireToolCall) -> String {
        // Large payloads (file_write content): a full JSON parse
        // just for the title is main-thread jank, and the engine
        // asks more than once per call. Extract tool_title
        // textually (the lookbehind keeps an escaped quote inside
        // a string value from matching).
        if call.argumentsJSON.count > 8192 {
            return extractToolTitle(call.argumentsJSON)
                ?? defaultTitle(for: call.name)
        }
        let args = parseArgs(call.argumentsJSON)
        if let title = args["tool_title"] as? String,
           !title.trimmingCharacters(in: .whitespaces).isEmpty {
            return title
        }
        return defaultTitle(for: call.name)
    }

    private static func extractToolTitle(_ json: String) -> String? {
        let pattern = "(?<!\\\\)\"tool_title\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: json, range: NSRange(json.startIndex..., in: json)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: json) else {
            return nil
        }
        let raw = String(json[range])
        // Unescape via JSON fragment parsing.
        if let data = ("\"" + raw + "\"").data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(
               with: data, options: [.allowFragments]) as? String,
           !value.trimmingCharacters(in: .whitespaces).isEmpty {
            return value
        }
        return raw.isEmpty ? nil : raw
    }

    // MARK: - Sandbox image detection (chat previews)

    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp",
        "tif", "tiff",
    ]

    /// Canonical guest spelling for an image path, so the
    /// attachment mounted by the engine and the path the chat UI
    /// rescans out of the tool text dedupe to ONE preview (the UI
    /// dedupes by exact string): /root/workspace and nexus://
    /// fold to /var/nexus, a relative path resolves under
    /// /var/nexus. /var/external keeps its spelling (the text
    /// scan below recognises it too).
    static func canonicalImagePath(_ path: String) -> String {
        var path = path.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix("nexus://") {
            path = "/var/nexus/" + String(path.dropFirst("nexus://".count))
        } else if path == "/root/workspace" {
            path = "/var/nexus"
        } else if path.hasPrefix("/root/workspace/") {
            path = "/var/nexus" + String(path.dropFirst("/root/workspace".count))
        } else if !path.hasPrefix("/") {
            path = "/var/nexus/" + path
        }
        return path
    }

    static func isImagePath(_ path: String) -> Bool {
        imageExtensions.contains(
            (path as NSString).pathExtension.lowercased())
    }

    /// Extract sandbox image paths mentioned in a tool result and
    /// keep only those whose host file actually exists, so the chat
    /// never renders a broken preview. Handles /var/nexus/...,
    /// /root/workspace/... and nexus://... spellings.
    static func existingImagePaths(in text: String) -> [String] {
        // Scan head + tail of a huge result: the produced-image
        // path is usually printed at the end, but a command that
        // prints the path first and then dumps >16k of output
        // would lose it to a tail-only scan (and the engine's
        // capResult keeps head+tail, so the UI rescan of the
        // persisted text must agree with this scan). A full regex
        // pass over megabytes on the main actor is jank.
        let text = text.count > 32_000
            ? String(text.prefix(16_000)) + "\n" + String(text.suffix(16_000))
            : text
        guard text.contains("nexus") || text.contains("/var/external")
        else { return [] }
        var found: [String] = []
        // The (?![\w.]) boundary stops "/var/nexus/a.png.bak" (or
        // "a.png2") matching the different, existing "a.png".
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

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `export K='v' ...; ` prefix from user env vars. Invalid names
    /// are dropped rather than breaking the whole command.
    @MainActor
    static func envPrefix() -> String {
        let env = EngineStore.shared.envVars
        let valid = env.filter { key, _ in
            key.range(of: "^[A-Za-z_][A-Za-z0-9_]*$",
                      options: .regularExpression) != nil
        }
        guard !valid.isEmpty else { return "" }
        let pairs = valid.keys.sorted().map { "\($0)=\(shellQuote(valid[$0] ?? ""))" }
        return "export " + pairs.joined(separator: " ") + "; "
    }

    // MARK: - Sandbox bridge (async, stop-aware)

    /// Resume-once box: stop() can abandon the wait while the
    /// sandbox serial queue still runs the command to completion
    /// (the queue has no cancellation; the result is discarded).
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
        /// Actually cancel the sandbox job (queued: never runs;
        /// running: process group killed), not just abandon the
        /// wait and leave it hogging the serial queue.
        func cancelSandbox() {
            lock.lock()
            cancelRequested = true
            let handle = self.handle
            lock.unlock()
            handle?.cancel()
        }
        func install(_ continuation: CheckedContinuation<ToolOutcome, Never>) {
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

    static func shell(_ command: String, timeout: TimeInterval) async -> ToolOutcome {
        let box = ResumeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation)
                let handle = ISHSandbox.shared.exec(
                    command: command, timeout: timeout) { result in
                    switch result {
                    case .success(let shellResult):
                        box.resume(ToolOutcome(
                            text: formatShellResult(shellResult, command: command),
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
            box.resume(ToolOutcome(text: "（已停止，沙盒命令已请求取消，结果已丢弃）",
                                   isError: true))
        }
    }

    private static func formatShellResult(_ result: ShellResult, command: String) -> String {
        var parts: [String] = []
        if !result.stdout.isEmpty { parts.append(result.stdout) }
        if !result.stderr.isEmpty { parts.append("[stderr]\n" + result.stderr) }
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

    /// apple-vision returns verbose JSON (per-line coordinates etc.).
    /// Keep only the human-meaningful fields.
    static func compactVisionResult(_ text: String) -> String {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"), start < end else { return text }
        let jsonPart = String(text[start...end])
        guard let data = jsonPart.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return text }
        var keep: [String: Any] = [:]
        for key in ["text", "summary_zh", "summary", "label", "labels",
                    "classification", "classifications", "results", "faces", "count"] {
            if let value = dict[key] { keep[key] = value }
        }
        let exitNote = text.contains("[exit ") ? "\n[exit 见原文]" : ""
        guard !keep.isEmpty else {
            return String(jsonPart.prefix(1200)) + exitNote
        }
        guard let outData = try? JSONSerialization.data(withJSONObject: keep) else {
            return text
        }
        var out = String(decoding: outData, as: UTF8.self)
        if out.count > 1500 { out = String(out.prefix(1500)) + "…" }
        return out + exitNote
    }

    // MARK: - Result cap + offload

    /// Cap a tool result for model + persistence. Over-cap full text
    /// is offloaded under workspace/offloads/ (host write, direct).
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

    /// Upper bound the engine waits for one tool call before
    /// abandoning the wait (the sandbox serial queue itself cannot
    /// be cancelled; its result is discarded). Without this a hung
    /// tool wedges isRunning forever. Shell gets its own timeout
    /// plus queue-wait headroom.
    static func watchdogSeconds(name: String,
                                argumentsJSON: String) -> Double {
        switch name {
        case "shell_execute":
            let raw = (parseArgs(argumentsJSON)["timeout_seconds"]
                as? NSNumber)?.doubleValue ?? 120
            let timeout = raw.isFinite ? min(300, max(1, raw)) : 120
            return timeout + 90
        case "browser_use":
            return 270
        default:
            return 90
        }
    }

    // MARK: - Execution

    @MainActor
    static func execute(name: String, argumentsJSON: String) async -> ToolOutcome {
        var outcome = await executeInner(name: name,
                                         argumentsJSON: argumentsJSON)
        // Any sandbox image this result produced/referenced (browser
        // screenshot, ffmpeg frame, generated chart...) gets a real
        // in-chat preview; tell the model so it never fabricates
        // "already opened it for you".
        // Merge preset paths (file_read) with scanned ones, all
        // canonicalised + existence-checked + deduped: a preset
        // "/root/workspace/a.png" or relative "browser/a.png"
        // mounted verbatim would not string-match the UI's text
        // rescan ("/var/nexus/a.png") and the same image would
        // preview twice in the turn grouping.
        var mergedPaths: [String] = []
        for raw in outcome.imagePaths + existingImagePaths(in: outcome.text) {
            let path = canonicalImagePath(raw)
            guard !mergedPaths.contains(path),
                  let host = ISHOffload.hostPath(forGuestPath: path),
                  FileManager.default.fileExists(atPath: host)
            else { continue }
            mergedPaths.append(path)
            if mergedPaths.count >= 6 { break }
        }
        outcome.imagePaths = mergedPaths
        if !outcome.imagePaths.isEmpty {
            outcome.text += "\n[图片预览已显示在聊天中，用户能直接看到，"
                + "点开可全屏查看/分享/存相册："
                + outcome.imagePaths.joined(separator: "、") + "]"
        }
        return outcome
    }

    @MainActor
    private static func executeInner(name: String,
                                     argumentsJSON: String) async -> ToolOutcome {
        // Entry normalisation: malformed/truncated arguments JSON
        // must fail loudly here, never degrade to {} and execute
        // with silently-empty fields (file_write truncating a file
        // to empty was the worst case).
        guard AgentTransport.isValidArgumentsJSON(argumentsJSON) else {
            return ToolOutcome(
                text: "工具参数不是合法 JSON 对象，未执行。请重新调用并给出完整参数。",
                isError: true)
        }
        let args = parseArgs(argumentsJSON)
        switch name {
        case "shell_execute":
            let command = ((args["command"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else {
                return ToolOutcome(text: "命令为空，未执行。", isError: true)
            }
            let rawTimeout = (args["timeout_seconds"] as? NSNumber)?.doubleValue ?? 120
            let timeout = rawTimeout.isFinite
                ? min(300, max(1, rawTimeout)) : 120
            return await shell(envPrefix() + command, timeout: timeout)

        case "file_read":
            guard let path = args["path"] as? String, !path.isEmpty else {
                return ToolOutcome(text: "缺少 path，未执行。", isError: true)
            }
            return await readFile(path: path)

        case "file_write":
            guard let path = args["path"] as? String, !path.isEmpty else {
                return ToolOutcome(text: "缺少 path，未执行。", isError: true)
            }
            // Missing/non-string content must never become "" —
            // that would truncate the target file to empty. An
            // explicit empty string is a deliberate clear and is
            // allowed.
            guard let content = args["content"] as? String else {
                return ToolOutcome(
                    text: "缺少 content（或 content 不是字符串），未执行，文件未被改动。请带上完整 content 重新调用。",
                    isError: true)
            }
            return await writeFile(path: path, content: content)

        case "browser_use":
            return await browser(args: args)

        case "memory_write":
            let text = ((args["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                return ToolOutcome(text: "记忆内容为空，未保存。", isError: true)
            }
            let store = EngineStore.shared
            let clipped = String(text.prefix(500))
            if store.memories.contains(clipped) {
                return ToolOutcome(text: "这条已经记过了：\(clipped)")
            }
            store.memories.append(clipped)
            if store.memories.count > 100 {
                store.memories.removeFirst(store.memories.count - 100)
            }
            store.save(force: true)
            return ToolOutcome(text: "已记住：\(clipped)")

        case "memory_get":
            let memories = EngineStore.shared.memories
            return ToolOutcome(text: memories.isEmpty
                ? "（暂无长期记忆）" : memories.joined(separator: "\n"))

        case "schedule_task":
            let hour = (args["hour"] as? NSNumber)?.intValue ?? -1
            let minute = (args["minute"] as? NSNumber)?.intValue ?? -1
            guard (0...23).contains(hour), (0...59).contains(minute) else {
                return ToolOutcome(text: "定时任务时间无效：hour 须 0-23、minute 须 0-59，未创建。",
                                   isError: true)
            }
            let title = ((args["title"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = ((args["prompt"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !prompt.isEmpty else {
                return ToolOutcome(text: "定时任务缺少 title/prompt，未创建。", isError: true)
            }
            var weekdays: [Int] = []
            if let rawWeekdays = args["weekdays"] {
                // Present but malformed (e.g. "1,2" string, or
                // out-of-range numbers) must fail loudly: silently
                // dropping it created a DAILY task the user never
                // asked for.
                guard let raw = rawWeekdays as? [Any] else {
                    return ToolOutcome(
                        text: "weekdays 须为数字数组（1=周日…7=周六），未创建。",
                        isError: true)
                }
                let parsed = raw.compactMap { ($0 as? NSNumber)?.intValue }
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
            let when = weekdays.isEmpty ? "每天" : "星期 \(weekdays.map(String.init).joined(separator: ","))"
            return ToolOutcome(text: "定时任务已建（id \(task.id)）：\(when) "
                + String(format: "%02d:%02d", hour, minute) + " 执行「\(title)」。"
                + "注意 iOS 后台唤醒时机由系统决定，到点发通知并排队，打开 app 时补跑。")

        case "ask_user":
            let question = ((args["question"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !question.isEmpty else {
                return ToolOutcome(text: "问题为空，未提问。", isError: true)
            }
            return ToolOutcome(text: "已向用户提问，等待回复。", askQuestion: question)

        default:
            return ToolOutcome(text: "未知工具：\(name)，未执行。", isError: true)
        }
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
        // Workspace files are host-visible: read a bounded prefix
        // directly (cap at the source, no shell round-trip).
        if let hostPath = ISHOffload.hostPath(forGuestPath: path) {
            let url = URL(fileURLWithPath: hostPath)
            guard FileManager.default.fileExists(atPath: hostPath) else {
                return ToolOutcome(text: "文件不存在：\(path)", isError: true)
            }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: fileReadCapBytes) ?? Data()
                let attributes = try? FileManager.default
                    .attributesOfItem(atPath: hostPath)
                let size = (attributes?[.size] as? NSNumber)?.intValue ?? data.count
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
                return ToolOutcome(text: "读取失败：\(error.localizedDescription)",
                                   isError: true)
            }
        }
        // Inside the fakefs rootfs: bounded head through the shell.
        return await shell("head -c \(fileReadCapBytes) -- \(shellQuote(path))",
                           timeout: 60)
    }

    private static func writeFile(path: String, content: String) async -> ToolOutcome {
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
                try content.write(to: url, atomically: true, encoding: .utf8)
                return ToolOutcome(text: "已写入 \(path)（\(bytes) 字节）")
            } catch {
                return ToolOutcome(text: "写入失败：\(error.localizedDescription)",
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
            "mkdir -p \(shellQuote(parent)) && printf %s \(shellQuote(b64)) | base64 -d > \(shellQuote(path))",
            timeout: 60)
    }

    @MainActor
    private static func browser(args: [String: Any]) async -> ToolOutcome {
        let actions = ["navigate", "snapshot", "screenshot", "click", "type",
                       "fill", "extract", "tabs", "back", "forward",
                       "reload", "show", "hide"]
        let rawAction = ((args["action"] as? String) ?? "")
            .trimmingCharacters(in: .whitespaces)
        // Unknown/missing action must fail loudly: silently
        // substituting snapshot made the model believe its click/
        // navigate happened and act on a page it never opened.
        guard actions.contains(rawAction) else {
            return ToolOutcome(
                text: "browser_use action 无效：「\(rawAction)」。可用：\(actions.joined(separator: "|"))，未执行。",
                isError: true)
        }
        let action = rawAction
        if action == "show" {
            let shown = ISHBrowserManager.shared.present()
            return ToolOutcome(text: shown
                ? "浏览器已打开给用户。需要登录时让用户在浏览器里自己完成，登录完关闭浏览器回来发「好了」。"
                : "浏览器打开失败（无可用窗口）。", isError: !shown)
        }
        var command = "minis-browser-use \(action)"
        if let url = args["url"] as? String, !url.isEmpty {
            command += " " + shellQuote(url)
        }
        if let extra = args["args"] as? String, !extra.isEmpty {
            command += " " + extra
        }
        return await shell(envPrefix() + command, timeout: 180)
    }
}

// MARK: - System prompt + attachment note

enum AgentPrompt {

    @MainActor
    static func build() -> String {
        let store = EngineStore.shared
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let dateStr = formatter.string(from: Date())

        var prompt = """
        你是 NexusAI，运行在用户 iPhone 上的个人智能体，带一个 Alpine Linux 沙盒和原生系统能力。
        今天是 \(dateStr)。用户在深圳（除非工具结果显示别处）。

        ## 工具
        用 shell_execute 跑命令。原生命令：apple-weather（裸跑按定位查天气）、apple-calendar list（日程）、apple-reminders list（提醒）、apple-contacts、apple-speak "文字"（朗读）、apple-clipboard get/set、apple-location、apple-photos、apple-music、apple-vision ocr/classify <图片路径>、apple-health、apple-home、apple-maps、apple-alarm、apple-bluetooth、apple-listen、apple-nfc、ffmpeg、minis-browser-use（浏览器）、apple-drive（网盘）、nexus-proxy。命令 --help 看用法。工作区 /var/nexus 持久化，/root/workspace 是同一目录。
        每个工具调用必须带 tool_title：5-10 个字、中文、给用户看，如「获取当前天气」。
        用户通过「+」添加的附件存在沙盒 /var/nexus/inbox/，消息末尾会列出路径；按路径用工具读取，不要让用户重新发。

        ## 执行纪律
        - 需要数据就立刻调工具，不要描述意图，不要说「我来帮你查」然后停下。
        - 只说查到的。没查的不要提，不要编造日程、新闻、数字。工具失败就如实说失败。
        - 回答简洁：结论先行，Markdown 列表呈现要点，不要写报告、不要复述工具原始 JSON。
        - 一次任务做完再回答；多步任务连续调工具，不要中途停下来汇报进度。
        - 同一命令/工具失败或无进展，不要原样重试：先分析原因、换方法；连续两次无进展就停下来如实汇报卡在哪。
        - 用户要求朗读/播报时，用 apple-speak 朗读你的最终回答全文。
        - 信息不足必须用户决定时用 ask_user。

        ## 图片（硬规则）
        - 附件图片若已随消息发送，你能直接看，不要再跑 OCR。图片只随本轮第一条请求发送，之后会从请求中剥离；剥离后不要声称现在还能直接看到图，需要细节时按沙盒路径读取或 OCR 一次。
        - 标注「未内联」的图片（超过 8MB 内联上限）没有随消息发送，你看不到它：对每张这样的图最多跑一次全图 apple-vision ocr 加一次 apple-vision classify，然后立刻根据结果回答。
        - 历史消息里的附件图片不会随新一轮请求重发，消息里会标注路径；不要因为看到历史附件标注就重新 OCR，只有用户本轮问到那张图时才按路径处理。
        - 严禁反复裁剪、分段、换区域/参数重试 OCR——裁剪识别不会变清楚，只会烧步数和 token。
        - OCR/classify 结果不足以确定答案时，如实说看不清、给出基于已有文字的推测并标注不确定，建议用户换视觉模型或补一张更清晰的图；不要继续调工具硬猜。

        ## 展示图片（硬规则）
        - 工具结果里出现的沙盒图片（浏览器截图 /var/nexus/browser/*.png、生成的图表/照片等）会自动在聊天中显示预览，用户能直接看到、点开全屏、分享、存相册。你只需报出路径并说明图里是什么。
        - 严禁声称「已打开/已展示/就是刚才那张」而实际没有图片预览出现；严禁拿打开网页冒充展示截图（browser_use show 打开的是网页，不是截图图片）。
        - 用户要看某张已有图片时，用 file_read 读它的沙盒路径即可触发预览，不要重新截图、不要打开浏览器。

        ## 登录网站（硬规则）
        - 绝不索要用户的密码、验证码、手机号，也不要让用户把这些发到聊天里。
        - 需要登录网站时：先用 browser_use navigate 打开该站登录页，再用 ask_user 告诉用户：点输入框左侧「+」→「打开浏览器」（或右上角「…」→「打开浏览器」），在浏览器里自己完成登录（密码/验证码只输入浏览器），登录完关闭浏览器、回来发「好了」，你再继续。登录态会持久保存，下次不用再登。
        """

        if !store.memories.isEmpty {
            prompt += "\n\n## 长期记忆\n"
                + store.memories.suffix(30).map { "- \($0)" }.joined(separator: "\n")
        }
        let skills = skillNames()
        if !skills.isEmpty {
            prompt += "\n\n## 技能\n沙盒 /var/nexus/skills/ 下有技能文件："
                + skills.joined(separator: "、")
                + "。任务相关时先用 file_read 读对应 .md 再照做。"
        }
        let soul = store.soul.trimmingCharacters(in: .whitespacesAndNewlines)
        if !soul.isEmpty {
            prompt += "\n\n## 用户自定义指令（灵魂）\n" + soul
        }
        return prompt
    }

    private static func skillNames() -> [String] {
        let dir = ISHOffload.workspaceHostURL
            .appendingPathComponent("skills", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".md") }.sorted().prefix(50).map { $0 }
    }

    /// Text block appended to the wire user message so the model
    /// knows where attachments live.
    ///
    /// Image wording must match what actually rides the wire:
    /// - `inlinedImageCount`: how many of the image attachments (in
    ///   order) are inline in this request; the rest are over the
    ///   8MB cap and are explicitly marked 未内联. nil = legacy
    ///   behaviour driven by `vision` alone.
    /// - `stripped`: images were inline on the first request of the
    ///   turn and have since been removed from the wire; the note
    ///   is rewritten so it no longer claims they are visible.
    /// - `isHistory`: a past turn's attachments. The note is
    ///   neutral — it must not claim the model cannot see images
    ///   (that induced a fresh OCR loop every turn).
    static func attachmentNote(_ attachments: [AttachmentRef],
                               vision: Bool,
                               inlinedImageCount: Int? = nil,
                               inlinedImageFlags: [Bool]? = nil,
                               stripped: Bool = false,
                               isHistory: Bool = false) -> String {
        guard !attachments.isEmpty else { return "" }
        var imageIndex = 0
        let lines = attachments.map { item -> String in
            let how: String
            switch item.kind {
            case "image":
                let index = imageIndex
                imageIndex += 1
                if isHistory {
                    how = "历史附件图片，本轮未随消息发送；不要因此重新 OCR，用户本轮问到时再按此路径读取"
                } else if stripped {
                    how = "图片不在当前请求中（内联图片只随首轮请求发送、之后剥离），不要声称现在还能直接看到；需要细节时按此路径读取或最多 OCR/classify 各一次"
                } else if let inlinedImageFlags {
                    // Per-image truth: an over-cap image is skipped
                    // and a later smaller one still rides, so a
                    // plain count would label them backwards.
                    how = index < inlinedImageFlags.count
                        && inlinedImageFlags[index]
                        ? "图片已随消息发送，可直接看；沙盒里也有原文件"
                        : "未内联：超过 8MB 内联上限，未随消息发送，你看不到这张图。最多跑一次全图 apple-vision ocr 加一次 apple-vision classify 就直接回答；严禁裁剪/分段/换参数反复 OCR。结果不足就如实说看不清、标注不确定"
                } else if let inlinedImageCount {
                    how = index < inlinedImageCount
                        ? "图片已随消息发送，可直接看；沙盒里也有原文件"
                        : "未内联：超过 8MB 内联上限，未随消息发送，你看不到这张图。最多跑一次全图 apple-vision ocr 加一次 apple-vision classify 就直接回答；严禁裁剪/分段/换参数反复 OCR。结果不足就如实说看不清、标注不确定"
                } else if vision {
                    how = "图片已随消息发送，可直接看；沙盒里也有原文件"
                } else {
                    how = "未内联：未随消息发送，你看不到这张图。最多跑一次全图 apple-vision ocr 加一次 apple-vision classify 就直接回答；严禁裁剪/分段/换参数反复 OCR。结果不足就如实说看不清、标注不确定"
                }
            case "video":
                how = "视频文件；需要时用 ffmpeg 抽帧/转码/提取音频"
            default:
                how = "用 file_read 或 shell 读取"
            }
            return "- \(item.guestPath)（\(formatSize(item.sizeBytes))）\(how)"
        }
        return "\n\n[附件已存入沙盒]\n" + lines.joined(separator: "\n")
    }

    private static func formatSize(_ bytes: Int) -> String {
        let n = max(0, bytes)
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 {
            return String(format: n < 10 * 1024 ? "%.1f KB" : "%.0f KB", Double(n) / 1024)
        }
        return String(format: n < 10 * 1024 * 1024 ? "%.1f MB" : "%.0f MB",
                      Double(n) / 1024 / 1024)
    }
}
