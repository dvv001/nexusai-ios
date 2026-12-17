import Foundation
import SwiftUI

enum AppearanceMode: String, CaseIterable, Codable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum MessageRole: String, Codable, Sendable {
    case system
    case user
    case assistant
    case tool
}

struct ToolExecutionRecord: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var callID: String = UUID().uuidString
    var name: String
    var title: String
    var detail: String
    var elapsedMs: Int
    var succeeded: Bool
}

struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    let role: MessageRole
    var content: String
    var toolRecords: [ToolExecutionRecord] = []
    /// Real engine tool calls (build-31 ToolCallRecord) for expandable pills.
    var toolCalls: [ToolCallRecord] = []
    var attachments: [AttachmentRef] = []
    var isStreaming: Bool = false
    var errorText: String?
    var createdAt: Date = .now
}

struct ChatSession: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String
    var messages: [ChatMessage] = []
    var createdAt: Date = .now
    var updatedAt: Date = .now

    var previewText: String {
        guard let last = messages.last(where: { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return "空对话"
        }
        return last.content
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var groupTitle: String {
        let cal = Calendar.current
        if cal.isDateInToday(updatedAt) { return "今天" }
        if cal.isDate(updatedAt, equalTo: .now, toGranularity: .weekOfYear) { return "本周" }
        if cal.isDate(updatedAt, equalTo: .now, toGranularity: .month) { return "本月" }
        return "更早"
    }
}

enum ProviderProtocol: String, Codable, Sendable {
    case openAICompatible
    case anthropic
}

struct ProviderPreset: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var baseURL: String
    var model: String
    var apiProtocol: ProviderProtocol

    static let defaults: [ProviderPreset] = [
        .init(
            id: "deepseek",
            name: "DeepSeek 官方",
            baseURL: "https://api.deepseek.com/v1/chat/completions",
            model: "deepseek-chat",
            apiProtocol: .openAICompatible
        ),
        .init(
            id: "claude",
            name: "Anthropic Claude",
            baseURL: "https://api.anthropic.com/v1/messages",
            model: "claude-3-7-sonnet-latest",
            apiProtocol: .anthropic
        ),
        .init(
            id: "siliconflow",
            name: "硅基流动 SiliconFlow",
            baseURL: "https://api.siliconflow.cn/v1/chat/completions",
            model: "deepseek-ai/DeepSeek-V3",
            apiProtocol: .openAICompatible
        ),
        .init(
            id: "qwen",
            name: "阿里百炼（通义千问）",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
            model: "qwen-plus",
            apiProtocol: .openAICompatible
        ),
        .init(
            id: "openai",
            name: "OpenAI 官方",
            baseURL: "https://api.openai.com/v1/chat/completions",
            model: "gpt-4o-mini",
            apiProtocol: .openAICompatible
        ),
        .init(
            id: "kimi",
            name: "月之暗面 Kimi",
            baseURL: "https://api.moonshot.cn/v1/chat/completions",
            model: "moonshot-v1-32k",
            apiProtocol: .openAICompatible
        ),
        .init(
            id: "gemini",
            name: "Google Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
            model: "gemini-2.5-flash",
            apiProtocol: .openAICompatible
        )
    ]

    var contextWindowTokens: Int {
        let lower = model.lowercased()
        if lower.contains("claude") || lower.contains("200k") { return 200_000 }
        if lower.contains("gemini") { return 1_000_000 }
        if lower.contains("32k") { return 32_000 }
        return 128_000
    }
}

struct AgentToolInfo: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
    let summary: String
    let symbolName: String

    static let builtIn: [AgentToolInfo] = [
        .init(id: "shell_execute", displayName: "shell_execute", summary: "在 Alpine Linux 沙盒执行命令", symbolName: "terminal"),
        .init(id: "file_read", displayName: "file_read", summary: "读取沙盒或共享工作区文件", symbolName: "doc.text"),
        .init(id: "file_write", displayName: "file_write", summary: "写入文本或代码文件", symbolName: "square.and.pencil"),
        .init(id: "browser_use", displayName: "browser_use", summary: "调用内置浏览器浏览与抓取网页", symbolName: "safari"),
        .init(id: "memory_write", displayName: "memory_write", summary: "保存用户长期记忆条目", symbolName: "brain.head.profile"),
        .init(id: "memory_get", displayName: "memory_get", summary: "检索已保存的长期记忆", symbolName: "magnifyingglass"),
        .init(id: "schedule_task", displayName: "schedule_task", summary: "创建或管理后台定时任务", symbolName: "calendar.badge.clock"),
        .init(id: "ask_user", displayName: "ask_user", summary: "任务参数不明确时向用户确认", symbolName: "questionmark.bubble")
    ]
}

struct MemoryEntry: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var key: String
    var value: String
    var updatedAt: Date = .now
    /// Original engine memory line, preserved verbatim on write-back
    /// so memory_write tool entries are never reformatted.
    var raw: String? = nil
}

struct UsageStats: Codable, Sendable {
    var totalTokens: Int = 0
    var byModel: [String: Int] = [:]
}

struct ScheduledTaskItem: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var title: String
    var scheduleText: String
    var prompt: String
}

struct LogEntry: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var level: String
    var message: String
    var timestamp: Date = .now
}

struct PersistedState: Codable, Sendable {
    var sessions: [ChatSession] = []
    var providers: [ProviderPreset] = ProviderPreset.defaults
    var activeProviderID: String = ProviderPreset.defaults[0].id
    var appearance: AppearanceMode = .system
    var soulPrompt: String = "你是 NexusAI，运行在 iPhone 原生 SwiftUI 客户端上的多工具智能体。回答简洁直接。"
    var memories: [MemoryEntry] = []
    var envVars: [String: String] = [:]
    var usage: UsageStats = UsageStats()
    var logs: [LogEntry] = []
    var useMockWhenNoKey: Bool = false // full-swap: no mock/demo data by default; real provider + Keychain key only
}

struct BridgeShellResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
    let elapsedMs: Int
}


// MARK: - v2 engine model types (2026-12-18 engine merge)

struct AttachmentRecord: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var sessionID: UUID?
    var messageID: UUID?
    var sha256: String
    var filename: String
    var mimeType: String
    var byteSize: Int64
    var relativePath: String
    var thumbnailRelativePath: String?
    var width: Int?
    var height: Int?
    var createdAt: Date = .now

    var isImage: Bool { mimeType.hasPrefix("image/") }
    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }
}

struct ToolCallPayload: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var argumentsJSON: String
    /// Gemini 3 thought signature, echoed verbatim on replay.
    var thoughtSignature: String = ""
}

struct ToolOutputChunk: Identifiable, Sendable {
    let id: UUID = UUID()
    let callID: String
    let toolName: String
    let text: String
    let isError: Bool
    let timestamp: Date = .now
}
