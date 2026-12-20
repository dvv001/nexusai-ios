// NativeAppIntents.swift
// Desire — App Intents / App Shortcuts (system integration).
//
// Exposes two actions to Siri, Spotlight and the Shortcuts app:
//   * RunPromptIntent   — hand a task to the agent (opens the app).
//   * AskWithFileIntent — drop a file into the app inbox and ask
//                         the agent about it (opens the app).
//
// App Intents need no entitlement and no Info.plist registration;
// the compiler discovers these types in the app target, which
// suits the free AltStore sideload profile. NexusShortcuts below
// must remain the ONLY AppShortcutsProvider in the target.
//
// Prompts go through NativeInbox, which persists the queue, so
// enqueueing before the UI has finished launching is safe.
// Titles and Siri phrases are Chinese; every App Shortcut phrase
// embeds \(.applicationName) as the framework requires.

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

// MARK: - 让 Desire 执行任务

struct RunPromptIntent: AppIntent {

    static var title: LocalizedStringResource = "让 Desire 执行任务"
    static var description = IntentDescription(
        "打开 Desire，把任务交给智能体执行。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "任务",
               requestValueDialog: IntentDialog("想让 Desire 做什么？"))
    var prompt: String

    static var parameterSummary: some ParameterSummary {
        Summary("让 Desire 执行：\(\.$prompt)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let task = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else {
            throw NexusIntentError.message("任务内容不能为空。")
        }
        // NativeInbox persists the prompt and injects it once the web core
        // is ready, so this is safe even on a cold launch.
        NativeInbox.shared.enqueuePrompt(task,
                                      source: "shortcut",
                                      autoRun: true,
                                      attachmentFilePaths: [])
        return .result(dialog: "已交给 Desire 执行")
    }
}

// MARK: - 带文件问 Desire

struct AskWithFileIntent: AppIntent {

    static var title: LocalizedStringResource = "带文件问 Desire"
    static var description = IntentDescription(
        "把文件存入 Desire 的 app 文件目录，并打开 App 让智能体查看处理。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "文件")
    var file: IntentFile

    /// Optional: when omitted the system does not prompt for it (that is
    /// how optional parameters behave), and perform() substitutes a
    /// default instruction.
    @Parameter(title: "问题（可选）")
    var prompt: String?

    static var parameterSummary: some ParameterSummary {
        Summary("带文件问 Desire") {
            \.$file
            \.$prompt
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // App files inbox/; tools address it as inbox/<name>.
        let inboxURL = NativeToolSupport.filesHostURL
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

        NativeInbox.shared.enqueuePrompt(
            effectivePrompt,
            source: "shortcut-file",
            autoRun: true,
            attachmentFilePaths: ["inbox/\(fileName)"])
        return .result(dialog: "文件已交给 Desire 处理")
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
