import Foundation

// NexusAI native data models (build 24, module A).
//
// Conventions shared by Agent (B) and Views (C):
// - All timestamps (`createdAt` / `updatedAt`) are **milliseconds since
//   1970**, matching the legacy WebApp (`Date.now()`), so imported legacy
//   sessions keep their ordering. Use `EngineSession.nowMs()` /
//   `Date(timeIntervalSince1970: ms / 1000)` to convert.
// - `role` is one of "user" | "assistant" | "tool" | "system-note".
//   Tool results are their own messages with role "tool", `toolCallId`
//   pointing at the originating `ToolCallRecord.id`, and `toolName` set.
// - `ToolCallRecord.status` is "running" | "done" | "error" | "blocked".
// - `AttachmentRef.kind` is "image" | "video" | "file"; `guestPath` is the
//   path inside the sandbox (e.g. "/var/nexus/inbox/photo.jpg").
// - `ProviderConfig.kind` is "openai" | "anthropic". The API key is NEVER
//   part of this struct; it lives only in the Keychain (see Keychain.swift),
//   keyed by provider `id`.
// - Decoding is tolerant: missing fields fall back to defaults, so older
//   store.json files and hand-edited backups do not fail the whole load.

struct EngineSession: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String
    var title: String
    var createdAt: Double
    var updatedAt: Double
    var messages: [EngineMessage]

    init(id: String = UUID().uuidString,
         title: String = "新对话",
         createdAt: Double = EngineSession.nowMs(),
         updatedAt: Double = EngineSession.nowMs(),
         messages: [EngineMessage] = []) {
        self.id = id
        self.title = title
        self.createdAt = EngineSession.clampMs(createdAt)
        self.updatedAt = EngineSession.clampMs(updatedAt)
        self.messages = messages
    }

    static func nowMs() -> Double {
        return Date().timeIntervalSince1970 * 1000
    }

    /// Timestamps must stay finite and in a sane range: a hand-edited
    /// or imported 1e999 decodes to +inf, which then makes every
    /// JSONEncoder save throw (non-conforming float) forever and
    /// breaks ordering comparisons. Non-finite becomes "now",
    /// out-of-range clamps to [1970, 2100].
    static func clampMs(_ value: Double) -> Double {
        guard value.isFinite else { return nowMs() }
        return min(max(value, 0), 4_102_444_800_000)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, updatedAt, messages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "新对话"
        createdAt = EngineSession.clampMs(
            try c.decodeIfPresent(Double.self, forKey: .createdAt)
                ?? EngineSession.nowMs())
        updatedAt = EngineSession.clampMs(
            try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? createdAt)
        messages = try c.decodeIfPresent([EngineMessage].self, forKey: .messages) ?? []
    }
}

struct EngineMessage: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String
    var role: String // user | assistant | tool | system-note
    var text: String
    var toolCalls: [ToolCallRecord]
    var toolCallId: String?
    var toolName: String?
    var createdAt: Double
    var attachments: [AttachmentRef]
    /// Emoji reaction pinned to the bubble (build 25). Optional so
    /// older store.json / backups decode unchanged.
    var reaction: String?
    /// Quoted message this one replies to (build 25): snapshot of
    /// its text + role, so the quote survives the original being
    /// deleted. Optional for old-data compatibility.
    var quoteText: String?
    var quoteRole: String?

    /// Only the four known roles may persist. A stored "system"
    /// message would be an injection vector if any history builder
    /// ever forwarded it verbatim; it becomes a display-only
    /// system-note, anything else unknown becomes assistant
    /// (matching the backup importer's conversion).
    static func normalizedRole(_ role: String) -> String {
        switch role {
        case "user", "assistant", "tool", "system-note": return role
        case "system": return "system-note"
        default: return "assistant"
        }
    }

    init(id: String = UUID().uuidString,
         role: String,
         text: String = "",
         toolCalls: [ToolCallRecord] = [],
         toolCallId: String? = nil,
         toolName: String? = nil,
         createdAt: Double = EngineSession.nowMs(),
         attachments: [AttachmentRef] = [],
         reaction: String? = nil,
         quoteText: String? = nil,
         quoteRole: String? = nil) {
        self.id = id
        self.role = EngineMessage.normalizedRole(role)
        self.text = text
        self.toolCalls = toolCalls
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.createdAt = EngineSession.clampMs(createdAt)
        self.attachments = attachments
        self.reaction = reaction
        self.quoteText = quoteText
        self.quoteRole = quoteRole
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, text, toolCalls, toolCallId, toolName, createdAt,
             attachments, reaction, quoteText, quoteRole
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        role = EngineMessage.normalizedRole(
            try c.decodeIfPresent(String.self, forKey: .role) ?? "assistant")
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        toolCalls = try c.decodeIfPresent([ToolCallRecord].self, forKey: .toolCalls) ?? []
        toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        createdAt = EngineSession.clampMs(
            try c.decodeIfPresent(Double.self, forKey: .createdAt)
                ?? EngineSession.nowMs())
        attachments = try c.decodeIfPresent([AttachmentRef].self, forKey: .attachments) ?? []
        reaction = try c.decodeIfPresent(String.self, forKey: .reaction)
        quoteText = try c.decodeIfPresent(String.self, forKey: .quoteText)
        quoteRole = try c.decodeIfPresent(String.self, forKey: .quoteRole)
    }
}

struct ToolCallRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var title: String
    /// Raw JSON arguments. After execution, large values should be stubbed
    /// by the agent; the store also stubs finished records over ~8 KB when
    /// persisting, so a huge file_write cannot bloat store.json forever.
    var argumentsJSON: String
    var resultPreview: String?
    var durationMs: Int?
    var status: String // running | done | error | blocked
    /// Gemini 3 thought signature (build 28): opaque token from
    /// tool_calls[].extra_content.google.thought_signature that
    /// MUST be echoed verbatim when this call is replayed in
    /// history, or Gemini 400s. Optional for old-data compat.
    var thoughtSignature: String?

    init(id: String = UUID().uuidString,
         name: String,
         title: String = "",
         argumentsJSON: String = "{}",
         resultPreview: String? = nil,
         durationMs: Int? = nil,
         status: String = "running",
         thoughtSignature: String? = nil) {
        self.id = id
        self.name = name
        self.title = title.isEmpty ? name : title
        self.argumentsJSON = argumentsJSON
        self.resultPreview = resultPreview
        self.durationMs = durationMs.map { min(max(0, $0), 86_400_000) }
        self.status = ToolCallRecord.normalizedStatus(status)
        self.thoughtSignature = thoughtSignature
    }

    static func normalizedStatus(_ status: String) -> String {
        switch status {
        case "running", "done", "error", "blocked": return status
        default: return "done"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, title, argumentsJSON, resultPreview, durationMs, status,
             thoughtSignature
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? name
        argumentsJSON = try c.decodeIfPresent(String.self, forKey: .argumentsJSON) ?? "{}"
        resultPreview = try c.decodeIfPresent(String.self, forKey: .resultPreview)
        durationMs = (try c.decodeIfPresent(Int.self, forKey: .durationMs)).map { min(max(0, $0), 86_400_000) }
        status = ToolCallRecord.normalizedStatus(
            try c.decodeIfPresent(String.self, forKey: .status) ?? "done")
        thoughtSignature = try c.decodeIfPresent(
            String.self, forKey: .thoughtSignature)
    }
}

struct AttachmentRef: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var guestPath: String
    var sizeBytes: Int
    var kind: String // image | video | file

    init(id: String = UUID().uuidString,
         name: String,
         guestPath: String,
         sizeBytes: Int = 0,
         kind: String = "file") {
        self.id = id
        self.name = name
        self.guestPath = guestPath
        self.sizeBytes = min(max(0, sizeBytes), 2_000_000_000)
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, guestPath, sizeBytes, kind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "附件"
        guestPath = try c.decodeIfPresent(String.self, forKey: .guestPath) ?? ""
        sizeBytes = min(max(0, try c.decodeIfPresent(Int.self, forKey: .sizeBytes) ?? 0), 2_000_000_000)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
    }
}

struct ProviderConfig: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var baseURL: String
    var model: String
    var kind: String // openai | anthropic
    var streaming: Bool
    // NOTE: no apiKey field by design. Keys live in EngineKeychain only,
    // so neither store.json nor an exported backup can contain one.

    init(id: String = UUID().uuidString,
         name: String,
         baseURL: String,
         model: String,
         kind: String = "openai",
         streaming: Bool = true) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.kind = kind
        self.streaming = streaming
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, model, kind, streaming
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "未命名服务商"
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "openai"
        streaming = try c.decodeIfPresent(Bool.self, forKey: .streaming) ?? true
    }
}

struct UsageDay: Codable, Equatable, Hashable, Sendable {
    /// Local calendar day, "yyyy-MM-dd".
    var day: String
    var promptTokens: Int
    var completionTokens: Int
    /// model -> prompt+completion tokens that day.
    var byModel: [String: Int]

    /// Saturating: imported/hand-edited counts can be near Int.max,
    /// and a plain `+` would trap. Values are also clamped on decode
    /// and again by the store, this is the last line of defence.
    var totalTokens: Int {
        let (sum, overflow) = promptTokens.addingReportingOverflow(completionTokens)
        return overflow ? Int.max : max(0, sum)
    }

    init(day: String,
         promptTokens: Int = 0,
         completionTokens: Int = 0,
         byModel: [String: Int] = [:]) {
        self.day = day
        self.promptTokens = UsageDay.clampTokens(promptTokens)
        self.completionTokens = UsageDay.clampTokens(completionTokens)
        self.byModel = byModel
            .mapValues { UsageDay.clampTokens($0) }
            .filter { $0.value > 0 }
    }

    static let maxTokensPerField = 2_000_000_000

    static func clampTokens(_ value: Int) -> Int {
        return min(max(0, value), maxTokensPerField)
    }

    /// Saturating add capped at `maxTokensPerField`.
    static func saturatingAdd(_ a: Int, _ b: Int) -> Int {
        let x = clampTokens(a)
        let y = clampTokens(b)
        return x >= maxTokensPerField - y ? maxTokensPerField : x + y
    }

    private enum CodingKeys: String, CodingKey {
        case day, promptTokens, completionTokens, byModel
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        // Clamp to a plausible per-day ceiling so later sums cannot
        // overflow even if the file was hand-edited to Int.max.
        promptTokens = UsageDay.clampTokens(
            try c.decodeIfPresent(Int.self, forKey: .promptTokens) ?? 0)
        completionTokens = UsageDay.clampTokens(
            try c.decodeIfPresent(Int.self, forKey: .completionTokens) ?? 0)
        byModel = (try c.decodeIfPresent([String: Int].self, forKey: .byModel) ?? [:])
            .mapValues { UsageDay.clampTokens($0) }
            .filter { $0.value > 0 }
    }
}
