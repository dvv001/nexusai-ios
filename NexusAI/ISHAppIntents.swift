// ISHAppIntents.swift
// NexusAI — App Intents / App Shortcuts (Batch D, system integration).
//
// Exposes three actions to Siri, Spotlight and the Shortcuts app:
//   * RunPromptIntent   — hand a task to the agent (opens the app).
//   * RunShellIntent    — run one command in the iSH sandbox and return
//                         its stdout as a Shortcuts value (stays in the
//                         background, app does not open).
//   * AskWithFileIntent — drop a file into the shared workspace inbox and
//                         ask the agent about it (opens the app).
//
// App Intents need no entitlement and no Info.plist registration; the
// compiler discovers these types in the app target, which suits the free
// AltStore sideload profile. NexusShortcuts below must remain the ONLY
// AppShortcutsProvider in the target — the system allows exactly one.
//
// Threading / lifetime notes:
//   * perform() runs in the app process. With openAppWhenRun = true the
//     system foregrounds the app around perform(); with false it may
//     launch the app in the background just to run the intent.
//   * Prompts go through ISHInbox, which persists the queue and injects
//     into the web core when it is ready, so enqueueing before the UI /
//     web view has finished launching (or before a kill) is safe.
//   * Background intent execution has a system time budget (roughly
//     30 s typical, not guaranteed). For RunShellIntent the sandbox
//     boot — rootfs install on first ever use, kernel boot on first use
//     per process — counts against that budget, so a cold start plus a
//     slow command can be cut off by the system even though the timeout
//     parameter allows up to 120 s. Long or interactive work should use
//     RunPromptIntent (opens the app) instead.
//
// Original code. Titles and Siri phrases are Chinese; every App Shortcut
// phrase embeds \(.applicationName) as the framework requires.

import AppIntents
import Foundation

// MARK: - Shared error type

/// Error surfaced to Siri / Shortcuts with a Chinese message.
/// CustomLocalizedStringResourceConvertible is the framework's preferred
/// way to control the exact wording the system shows and speaks.
enum NexusIntentError: Error, CustomLocalizedStringResourceConvertible {
    case message(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .message(let text):
            return "\(text)"
        }
    }
}

// MARK: - 让 NexusAI 执行任务

struct RunPromptIntent: AppIntent {

    static var title: LocalizedStringResource = "让 NexusAI 执行任务"
    static var description = IntentDescription(
        "打开 NexusAI，把任务交给智能体执行。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "任务",
               requestValueDialog: IntentDialog("想让 NexusAI 做什么？"))
    var prompt: String

    static var parameterSummary: some ParameterSummary {
        Summary("让 NexusAI 执行：\(\.$prompt)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let task = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else {
            throw NexusIntentError.message("任务内容不能为空。")
        }
        // ISHInbox persists the prompt and injects it once the web core
        // is ready, so this is safe even on a cold launch.
        ISHInbox.shared.enqueuePrompt(task,
                                      source: "shortcut",
                                      autoRun: true,
                                      attachmentGuestPaths: [])
        return .result(dialog: "已交给 NexusAI 执行")
    }
}

// MARK: - 在 NexusAI 沙盒运行命令

struct RunShellIntent: AppIntent {

    static var title: LocalizedStringResource = "在 NexusAI 沙盒运行命令"
    static var description = IntentDescription(
        "不打开 App，直接在 NexusAI 的 Linux 沙盒里运行一条命令，"
        + "并把标准输出作为结果返回，可供快捷指令的后续步骤使用。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "命令",
               requestValueDialog: IntentDialog("要运行什么命令？"))
    var command: String

    /// Seconds before the sandbox kills the command. Optional in the
    /// Shortcuts editor; nil means the 60 s default. Clamped to
    /// 1...120 in perform() — and note the background execution budget
    /// (see file header) may still cut a cold/slow run off earlier.
    @Parameter(title: "超时（秒）")
    var timeoutSeconds: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("在 NexusAI 沙盒运行：\(\.$command)") {
            \.$timeoutSeconds
        }
    }

    func perform() async throws
        -> some IntentResult & ReturnsValue<String> & ProvidesDialog
    {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else {
            throw NexusIntentError.message("命令不能为空。")
        }
        let timeout = min(max(timeoutSeconds ?? 60, 1), 120)

        let shellResult: ShellResult
        do {
            shellResult = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<ShellResult, Error>) in
                ISHSandbox.shared.exec(command: line,
                                       timeout: TimeInterval(timeout)) { outcome in
                    switch outcome {
                    case .success(let result):
                        continuation.resume(returning: result)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch let error as SandboxError {
            // SandboxError messages are already user-facing Chinese.
            throw NexusIntentError.message(
                error.errorDescription ?? "沙盒执行失败。")
        } catch {
            throw NexusIntentError.message(
                "沙盒执行失败：\(error.localizedDescription)")
        }

        // The sandbox already caps stdout for model consumption; keep
        // the tail for Shortcuts so a chatty command does not flood the
        // next action. If stdout is empty (typical for a failing
        // command), fall back to the stderr tail so the failure is not
        // silent in the returned value.
        let stdoutTail = Self.tail(of: shellResult.stdout)
        let value = stdoutTail.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty
            ? Self.tail(of: shellResult.stderr)
            : stdoutTail

        let dialog: IntentDialog = shellResult.timedOut
            ? "命令超时，已被终止（退出码 \(shellResult.exitCode)）"
            : "命令已完成，退出码 \(shellResult.exitCode)"
        return .result(value: value, dialog: dialog)
    }

    /// Last `limit` characters of `text`, with a visible marker when
    /// the head was dropped.
    private static func tail(of text: String, limit: Int = 4000) -> String {
        guard text.count > limit else { return text }
        return "…[前部已截断]…\n" + String(text.suffix(limit))
    }
}

// MARK: - 带文件问 NexusAI

struct AskWithFileIntent: AppIntent {

    static var title: LocalizedStringResource = "带文件问 NexusAI"
    static var description = IntentDescription(
        "把文件存入 NexusAI 的共享工作区，并打开 App 让智能体查看处理。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "文件")
    var file: IntentFile

    /// Optional: when omitted the system does not prompt for it (that is
    /// how optional parameters behave), and perform() substitutes a
    /// default instruction.
    @Parameter(title: "问题（可选）")
    var prompt: String?

    static var parameterSummary: some ParameterSummary {
        Summary("带文件问 NexusAI") {
            \.$file
            \.$prompt
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Host side: <workspace>/inbox/, bind-mounted into the guest at
        // /var/nexus, so the guest sees the file at /var/nexus/inbox/.
        let inboxURL = ISHOffload.workspaceHostURL
            .appendingPathComponent("inbox", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: inboxURL, withIntermediateDirectories: true)
        } catch {
            throw NexusIntentError.message(
                "无法创建收件文件夹：\(error.localizedDescription)")
        }

        let fileName = Self.uniqueFileName(
            Self.sanitizedFileName(file.filename), in: inboxURL)
        let destinationURL = inboxURL.appendingPathComponent(fileName)
        do {
            try file.data.write(to: destinationURL, options: [.atomic])
        } catch {
            throw NexusIntentError.message(
                "文件保存失败：\(error.localizedDescription)")
        }

        let trimmedPrompt = prompt?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let effectivePrompt: String
        if let trimmedPrompt, !trimmedPrompt.isEmpty {
            effectivePrompt = trimmedPrompt
        } else {
            effectivePrompt = "请查看并处理这个文件。"
        }

        ISHInbox.shared.enqueuePrompt(
            effectivePrompt,
            source: "shortcut-file",
            autoRun: true,
            attachmentGuestPaths: ["/var/nexus/inbox/\(fileName)"])
        return .result(dialog: "文件已交给 NexusAI 处理")
    }

    /// Reduce an incoming filename to a single safe path component:
    /// drop any directory part, replace separators and control
    /// characters, and strip leading dots/spaces so the result can
    /// never escape the inbox or become a hidden file. Unicode names
    /// (e.g. Chinese) are preserved as-is.
    private static func sanitizedFileName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
        let forbidden = CharacterSet(charactersIn: "/:\\")
            .union(.controlCharacters)
        name = name.components(separatedBy: forbidden).joined(separator: "_")
        while let first = name.first, first == "." || first == " " {
            name.removeFirst()
        }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "attachment" : name
    }

    /// If `name` already exists in `directory`, insert " (2)", " (3)",
    /// … before the extension until the name is free, so an incoming
    /// file never overwrites an earlier one still awaiting the agent.
    private static func uniqueFileName(_ name: String,
                                       in directory: URL) -> String {
        let fileManager = FileManager.default
        func exists(_ candidate: String) -> Bool {
            fileManager.fileExists(
                atPath: directory.appendingPathComponent(candidate).path)
        }
        guard exists(name) else { return name }

        let nsName = name as NSString
        let ext = nsName.pathExtension
        let base = ext.isEmpty ? name : nsName.deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty
                ? "\(base) (\(counter))"
                : "\(base) (\(counter)).\(ext)"
            if !exists(candidate) { return candidate }
            counter += 1
        }
    }
}

// MARK: - App Shortcuts (Siri phrases)

struct NexusShortcuts: AppShortcutsProvider {

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RunPromptIntent(),
            phrases: [
                "用\(.applicationName)执行任务",
                "让\(.applicationName)执行任务",
            ],
            shortTitle: "执行任务",
            systemImageName: "sparkles")
        AppShortcut(
            intent: RunShellIntent(),
            phrases: [
                "让\(.applicationName)跑命令",
                "用\(.applicationName)运行命令",
                "在\(.applicationName)沙盒运行命令",
            ],
            shortTitle: "运行命令",
            systemImageName: "terminal")
        AppShortcut(
            intent: AskWithFileIntent(),
            phrases: [
                "把文件发给\(.applicationName)",
                "带文件问\(.applicationName)",
                "用\(.applicationName)处理文件",
            ],
            shortTitle: "带文件提问",
            systemImageName: "paperclip")
    }

    /// Matches the app's blue accent.
    static var shortcutTileColor: ShortcutTileColor = .blue
}
