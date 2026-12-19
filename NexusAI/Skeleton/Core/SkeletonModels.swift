import Foundation
import SwiftUI

// v2 Models (file renamed SkeletonModels.swift at the user's
// approval, to avoid the duplicate-filename clash in the repo).
// Pure-v2 wiring fields are marked as such: they carry what the
// v2 shapes alone could not (tool-call pairing, thought
// signature, sandbox guest path, quote/reaction) so migrated
// sessions lose nothing. Decoding is tolerant throughout:
// missing fields fall back to defaults.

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
    /// Wiring: path inside the sandbox (e.g.
    /// /var/nexus/inbox/photo.jpg) so tools can read the file.
    var guestPath: String = ""
    /// Wiring: "image" | "video" | "file".
    var kind: String = "file"

    var isImage: Bool { mimeType.hasPrefix("image/") || kind == "image" }
    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }
    // Display aliases used by the transport probe / chips.
    var name: String { filename }
    var sizeBytes: Int { Int(clamping: byteSize) }

    private enum CodingKeys: String, CodingKey {
        case id, sessionID, messageID, sha256, filename, mimeType,
             byteSize, relativePath, thumbnailRelativePath, width,
             height, createdAt, guestPath, kind
    }

    init(id: UUID = UUID(), sessionID: UUID? = nil,
         messageID: UUID? = nil, sha256: String, filename: String,
         mimeType: String, byteSize: Int64, relativePath: String,
         thumbnailRelativePath: String? = nil, width: Int? = nil,
         height: Int? = nil, createdAt: Date = .now,
         guestPath: String = "", kind: String = "file") {
        self.id = id
        self.sessionID = sessionID
        self.messageID = messageID
        self.sha256 = sha256
        self.filename = filename
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.relativePath = relativePath
        self.thumbnailRelativePath = thumbnailRelativePath
        self.width = width
        self.height = height
        self.createdAt = createdAt
        self.guestPath = guestPath
        self.kind = kind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID)
        messageID = try c.decodeIfPresent(UUID.self, forKey: .messageID)
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        filename = try c.decodeIfPresent(String.self, forKey: .filename)
            ?? "附件"
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType)
            ?? "application/octet-stream"
        byteSize = try c.decodeIfPresent(Int64.self, forKey: .byteSize) ?? 0
        relativePath = try c.decodeIfPresent(String.self,
                                             forKey: .relativePath) ?? ""
        thumbnailRelativePath = try c.decodeIfPresent(
            String.self, forKey: .thumbnailRelativePath)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
            ?? .now
        guestPath = try c.decodeIfPresent(String.self, forKey: .guestPath)
            ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
            ?? (mimeType.hasPrefix("image/") ? "image"
                : mimeType.hasPrefix("video/") ? "video" : "file")
    }
}

struct ToolCallPayload: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var argumentsJSON: String
    /// Wiring: Gemini thought signature, echoed verbatim on replay.
    var thoughtSignature: String = ""

    private enum CodingKeys: String, CodingKey {
        case id, name, argumentsJSON, thoughtSignature
    }

    init(id: String, name: String, argumentsJSON: String,
         thoughtSignature: String = "") {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.thoughtSignature = thoughtSignature
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
            ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        argumentsJSON = try c.decodeIfPresent(String.self,
                                              forKey: .argumentsJSON)
            ?? "{}"
        thoughtSignature = try c.decodeIfPresent(
            String.self, forKey: .thoughtSignature) ?? ""
    }
}

/// Wiring record for one executed tool call (expandable pill +
/// history replay). Status: running | done | error | blocked.
struct ToolCallRecord: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var title: String
    var argumentsJSON: String
    var resultPreview: String?
    var durationMs: Int?
    var status: String
    /// Gemini thought signature; must echo verbatim on replay.
    var thoughtSignature: String?

    init(id: String = UUID().uuidString, name: String,
         title: String = "", argumentsJSON: String = "{}",
         resultPreview: String? = nil, durationMs: Int? = nil,
         status: String = "running", thoughtSignature: String? = nil) {
        self.id = id
        self.name = name
        self.title = title.isEmpty ? name : title
        self.argumentsJSON = argumentsJSON
        self.resultPreview = resultPreview
        self.durationMs = durationMs.map { min(max(0, $0), 86_400_000) }
        self.status = Self.normalizedStatus(status)
        self.thoughtSignature = thoughtSignature
    }

    static func normalizedStatus(_ status: String) -> String {
        switch status {
        case "running", "done", "error", "blocked": return status
        default: return "done"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, title, argumentsJSON, resultPreview,
             durationMs, status, thoughtSignature
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
            ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? name
        argumentsJSON = try c.decodeIfPresent(String.self,
                                              forKey: .argumentsJSON)
            ?? "{}"
        resultPreview = try c.decodeIfPresent(String.self,
                                              forKey: .resultPreview)
        durationMs = (try c.decodeIfPresent(Int.self, forKey: .durationMs))
            .map { min(max(0, $0), 86_400_000) }
        status = Self.normalizedStatus(
            try c.decodeIfPresent(String.self, forKey: .status) ?? "done")
        thoughtSignature = try c.decodeIfPresent(
            String.self, forKey: .thoughtSignature)
    }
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

struct ToolOutputChunk: Identifiable, Sendable {
    let id: UUID = UUID()
    let callID: String
    let toolName: String
    let text: String
    let isError: Bool
    let timestamp: Date = .now
}

struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var sessionID: UUID?
    var role: MessageRole
    var content: String
    var toolRecords: [ToolExecutionRecord] = []
    /// Wiring: executed tool calls on an assistant step.
    var toolCalls: [ToolCallRecord] = []
    var attachments: [AttachmentRecord] = []
    var isStreaming: Bool = false
    var errorText: String?
    var createdAt: Date = .now
    /// Wiring: tool-result pairing (role == .tool).
    var toolCallID: String?
    var toolName: String?
    /// Wiring: reasoning echo for thinking models.
    var reasoningContent: String = ""
    var reasoningSignature: String = ""
    /// Wiring: migrated reaction / quote snapshot.
    var reaction: String?
    var quoteText: String?
    var quoteRole: String?

    private enum CodingKeys: String, CodingKey {
        case id, sessionID, role, content, toolRecords, toolCalls,
             attachments, isStreaming, errorText, createdAt,
             toolCallID, toolName, reasoningContent,
             reasoningSignature, reaction, quoteText, quoteRole
    }

    init(id: UUID = UUID(), sessionID: UUID? = nil, role: MessageRole,
         content: String, toolRecords: [ToolExecutionRecord] = [],
         toolCalls: [ToolCallRecord] = [],
         attachments: [AttachmentRecord] = [],
         isStreaming: Bool = false, errorText: String? = nil,
         createdAt: Date = .now, toolCallID: String? = nil,
         toolName: String? = nil, reasoningContent: String = "",
         reasoningSignature: String = "", reaction: String? = nil,
         quoteText: String? = nil, quoteRole: String? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.role = role
        self.content = content
        self.toolRecords = toolRecords
        self.toolCalls = toolCalls
        self.attachments = attachments
        self.isStreaming = isStreaming
        self.errorText = errorText
        self.createdAt = createdAt
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.reasoningContent = reasoningContent
        self.reasoningSignature = reasoningSignature
        self.reaction = reaction
        self.quoteText = quoteText
        self.quoteRole = quoteRole
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID)
        role = try c.decodeIfPresent(MessageRole.self, forKey: .role)
            ?? .assistant
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        toolRecords = try c.decodeIfPresent(
            [ToolExecutionRecord].self, forKey: .toolRecords) ?? []
        toolCalls = try c.decodeIfPresent(
            [ToolCallRecord].self, forKey: .toolCalls) ?? []
        attachments = try c.decodeIfPresent(
            [AttachmentRecord].self, forKey: .attachments) ?? []
        isStreaming = try c.decodeIfPresent(Bool.self,
                                            forKey: .isStreaming) ?? false
        errorText = try c.decodeIfPresent(String.self, forKey: .errorText)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
            ?? .now
        toolCallID = try c.decodeIfPresent(String.self, forKey: .toolCallID)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        reasoningContent = try c.decodeIfPresent(
            String.self, forKey: .reasoningContent) ?? ""
        reasoningSignature = try c.decodeIfPresent(
            String.self, forKey: .reasoningSignature) ?? ""
        reaction = try c.decodeIfPresent(String.self, forKey: .reaction)
        quoteText = try c.decodeIfPresent(String.self, forKey: .quoteText)
        quoteRole = try c.decodeIfPresent(String.self, forKey: .quoteRole)
    }
}

struct ChatSession: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String
    var messages: [ChatMessage] = []
    var createdAt: Date = .now
    var updatedAt: Date = .now

    var previewText: String {
        guard let last = messages.last(where: {
            $0.role != .tool
                && !$0.content.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty
        }) else {
            return "空对话"
        }
        return last.content
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var messageCount: Int { messages.count }

    var groupTitle: String {
        let cal = Calendar.current
        if cal.isDateInToday(updatedAt) { return "今天" }
        if cal.isDate(updatedAt, equalTo: .now, toGranularity: .weekOfYear) {
            return "本周"
        }
        if cal.isDate(updatedAt, equalTo: .now, toGranularity: .month) {
            return "本月"
        }
        return "更早"
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, messages, createdAt, updatedAt
    }

    init(id: UUID = UUID(), title: String,
         messages: [ChatMessage] = [], createdAt: Date = .now,
         updatedAt: Date = .now) {
        self.id = id
        self.title = title
        self.messages = messages
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "新对话"
        messages = try c.decodeIfPresent([ChatMessage].self,
                                         forKey: .messages) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
            ?? .now
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
            ?? createdAt
    }
}

enum ProviderProtocol: String, Codable, Sendable {
    case openAICompatible
    case anthropic
    /// NexFunc-1B on-device (llama.cpp + executor, no API key).
    case localNexFunc
}

struct ProviderPreset: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var baseURL: String
    var model: String
    var apiProtocol: ProviderProtocol
    /// Wiring: migrated streaming preference (default on).
    var streaming: Bool = true

    static let defaults: [ProviderPreset] = [
        .init(id: "nexfunc-local", name: "NexFunc-1B（本地）",
              baseURL: "", model: "NexFunc-1B Q8_0",
              apiProtocol: .localNexFunc),
        .init(id: "deepseek", name: "DeepSeek 官方",
              baseURL: "https://api.deepseek.com/v1/chat/completions",
              model: "deepseek-chat", apiProtocol: .openAICompatible),
        .init(id: "claude", name: "Anthropic Claude",
              baseURL: "https://api.anthropic.com/v1/messages",
              model: "claude-3-7-sonnet-latest",
              apiProtocol: .anthropic),
        .init(id: "siliconflow", name: "硅基流动 SiliconFlow",
              baseURL: "https://api.siliconflow.cn/v1/chat/completions",
              model: "deepseek-ai/DeepSeek-V3",
              apiProtocol: .openAICompatible),
        .init(id: "qwen", name: "阿里百炼（通义千问）",
              baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
              model: "qwen-plus", apiProtocol: .openAICompatible),
        .init(id: "openai", name: "OpenAI 官方",
              baseURL: "https://api.openai.com/v1/chat/completions",
              model: "gpt-4o-mini", apiProtocol: .openAICompatible),
        .init(id: "kimi", name: "月之暗面 Kimi",
              baseURL: "https://api.moonshot.cn/v1/chat/completions",
              model: "moonshot-v1-32k", apiProtocol: .openAICompatible),
        .init(id: "gemini", name: "Google Gemini",
              baseURL: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
              model: "gemini-2.5-flash", apiProtocol: .openAICompatible)
    ]

    var contextWindowTokens: Int {
        let lower = model.lowercased()
        if lower.contains("claude") || lower.contains("200k") {
            return 200_000
        }
        if lower.contains("gemini") { return 1_000_000 }
        if lower.contains("32k") { return 32_000 }
        return 128_000
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, model, apiProtocol, streaming
    }

    init(id: String, name: String, baseURL: String, model: String,
         apiProtocol: ProviderProtocol, streaming: Bool = true) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.apiProtocol = apiProtocol
        self.streaming = streaming
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
            ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name)
            ?? "未命名服务商"
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        apiProtocol = try c.decodeIfPresent(ProviderProtocol.self,
                                            forKey: .apiProtocol)
            ?? .openAICompatible
        streaming = try c.decodeIfPresent(Bool.self, forKey: .streaming)
            ?? true
    }
}

struct AgentToolInfo: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
    let summary: String
    let symbolName: String

    /// The real advertised tool set (8), wired to the sandbox.
    static let builtIn: [AgentToolInfo] = [
        .init(id: "shell_execute", displayName: "shell_execute",
              summary: "在 Alpine Linux 沙盒执行命令", symbolName: "terminal"),
        .init(id: "file_read", displayName: "file_read",
              summary: "读取沙盒或共享工作区文件", symbolName: "doc.text"),
        .init(id: "file_write", displayName: "file_write",
              summary: "写入文本或代码文件",
              symbolName: "square.and.pencil"),
        .init(id: "browser_use", displayName: "browser_use",
              summary: "调用内置浏览器浏览与抓取网页", symbolName: "safari"),
        .init(id: "memory_write", displayName: "memory_write",
              summary: "保存用户长期记忆条目",
              symbolName: "brain.head.profile"),
        .init(id: "memory_get", displayName: "memory_get",
              summary: "检索已保存的长期记忆",
              symbolName: "magnifyingglass"),
        .init(id: "schedule_task", displayName: "schedule_task",
              summary: "创建或管理后台定时任务",
              symbolName: "calendar.badge.clock"),
        .init(id: "ask_user", displayName: "ask_user",
              summary: "任务参数不明确时向用户确认",
              symbolName: "questionmark.bubble")
    ]
}

struct MemoryEntry: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var key: String
    var value: String
    var updatedAt: Date = .now
    /// Wiring: original memory line, preserved verbatim so
    /// tool-written entries are never reformatted.
    var raw: String? = nil

    var line: String { raw ?? "\(key): \(value)" }
}

struct UsageStats: Codable, Sendable {
    var totalTokens: Int = 0
    var byModel: [String: Int] = [:]
}

/// Wiring: per-day usage, migrated from the old store.
struct UsageDay: Codable, Hashable, Sendable {
    var day: String
    var promptTokens: Int = 0
    var completionTokens: Int = 0
    var byModel: [String: Int] = [:]

    var totalTokens: Int {
        let (sum, overflow) = promptTokens
            .addingReportingOverflow(completionTokens)
        return overflow ? Int.max : max(0, sum)
    }

    private enum CodingKeys: String, CodingKey {
        case day, promptTokens, completionTokens, byModel
    }

    init(day: String, promptTokens: Int = 0,
         completionTokens: Int = 0, byModel: [String: Int] = [:]) {
        self.day = day
        self.promptTokens = Self.clamp(promptTokens)
        self.completionTokens = Self.clamp(completionTokens)
        self.byModel = byModel.mapValues(Self.clamp)
            .filter { $0.value > 0 }
    }

    static func clamp(_ value: Int) -> Int {
        min(max(0, value), 2_000_000_000)
    }

    static func saturatingAdd(_ a: Int, _ b: Int) -> Int {
        let x = clamp(a)
        let y = clamp(b)
        return x >= 2_000_000_000 - y ? 2_000_000_000 : x + y
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        promptTokens = Self.clamp(
            try c.decodeIfPresent(Int.self, forKey: .promptTokens) ?? 0)
        completionTokens = Self.clamp(
            try c.decodeIfPresent(Int.self, forKey: .completionTokens) ?? 0)
        byModel = (try c.decodeIfPresent([String: Int].self,
                                         forKey: .byModel) ?? [:])
            .mapValues(Self.clamp).filter { $0.value > 0 }
    }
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
    var soulPrompt: String = ""
    var memories: [MemoryEntry] = []
    var envVars: [String: String] = [:]
    var usage: UsageStats = UsageStats()
    var logs: [LogEntry] = []
    var useMockWhenNoKey: Bool = false
}

struct BridgeShellResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
    let elapsedMs: Int
    var timedOut: Bool = false
    var cancelled: Bool = false
    var truncated: Bool = false
}

/// Wiring: one staged attachment waiting in the composer.
/// `imageData` is the inline vision payload (nil when the image
/// is over the inline budget or not an image).
struct PendingAttachment: Identifiable, Sendable {
    var id: UUID = UUID()
    var record: AttachmentRecord
    var imageData: Data?
    var note: String?
}
