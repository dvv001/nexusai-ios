import CryptoKit
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Pure-v2 wiring layer (2026-12-18): the minimum glue the v2
// source package lacked to run against the retained sandbox /
// voice and the user's existing data — legacy store.json /
// SQLite payload migration shapes, tool titles, the system
// prompt + attachment note contract, env prefix, attachment
// intake limits/errors, camera picker, inbox GC. No old engine
// types are referenced; legacy shapes below exist only to decode
// old data once and convert it into v2 models.

// MARK: - Legacy data shapes (decode-only, for migration)


/// Tolerant legacy decoding helpers: per-element list decode,
/// string-or-number ids, ms/seconds/ISO timestamps. Old
/// store.json shapes varied across builds; migration must
/// salvage sessions instead of zeroing them on one mismatch.
enum LegacyDecode {
    static func list<T: Decodable, K: CodingKey>(
        _ type: T.Type, in container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> [T] {
        guard container.contains(key),
              var unkeyed = try? container.nestedUnkeyedContainer(
                  forKey: key) else { return [] }
        var out: [T] = []
        while !unkeyed.isAtEnd {
            if let value = try? unkeyed.decode(T.self) {
                out.append(value)
            } else {
                _ = try? unkeyed.decode(LegacySkip.self)
            }
        }
        return out
    }

    static func string<K: CodingKey>(
        in container: KeyedDecodingContainer<K>, forKey key: K
    ) -> String? {
        if let s = (try? container.decodeIfPresent(
            String.self, forKey: key)) ?? nil { return s }
        if let n = (try? container.decodeIfPresent(
            Double.self, forKey: key)) ?? nil {
            return n == n.rounded() ? String(Int64(n)) : String(n)
        }
        return nil
    }

    /// Milliseconds since 1970 from a number (ms or seconds)
    /// or an ISO8601 string.
    static func timestampMs<K: CodingKey>(
        in container: KeyedDecodingContainer<K>, forKey key: K
    ) -> Double? {
        if let n = (try? container.decodeIfPresent(
            Double.self, forKey: key)) ?? nil {
            // Seconds-scale values (< year 2100 in seconds)
            // get scaled to ms; ms values pass through.
            return n > 0 && n < 4_102_444_800 ? n * 1000 : n
        }
        if let s = (try? container.decodeIfPresent(
            String.self, forKey: key)) ?? nil {
            if let n = Double(s) {
                return n > 0 && n < 4_102_444_800 ? n * 1000 : n
            }
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime,
                                 .withFractionalSeconds]
            if let d = fmt.date(from: s) {
                return d.timeIntervalSince1970 * 1000
            }
            fmt.formatOptions = [.withInternetDateTime]
            if let d = fmt.date(from: s) {
                return d.timeIntervalSince1970 * 1000
            }
        }
        return nil
    }

    private struct LegacySkip: Decodable {
        init(from decoder: Decoder) throws {
            if var unkeyed = try? decoder.unkeyedContainer() {
                while !unkeyed.isAtEnd {
                    _ = try unkeyed.decode(LegacySkip.self)
                }
                return
            }
            if let keyed = try? decoder.container(
                keyedBy: LegacyAnyKey.self) {
                for key in keyed.allKeys {
                    _ = try keyed.decode(LegacySkip.self, forKey: key)
                }
                return
            }
            let single = try decoder.singleValueContainer()
            if single.decodeNil() { return }
            if (try? single.decode(Bool.self)) != nil { return }
            if (try? single.decode(Double.self)) != nil { return }
            _ = try? single.decode(String.self)
        }
    }

    private struct LegacyAnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

struct LegacyPersistedState: Decodable {
    var version: Int = 1
    var sessions: [LegacySession] = []
    var providers: [LegacyProvider] = []
    var activeProviderId: String = ""
    var soul: String = ""
    var memories: [String] = []
    var envVars: [String: String] = [:]
    var appearance: String = "system"
    var usage: [UsageDay] = []
    var logs: [String] = []

    private enum CodingKeys: String, CodingKey {
        case version, sessions, providers, activeProviderId, soul,
             memories, envVars, appearance, usage, logs
    }

    init() {}

    init(from decoder: Decoder) throws {
        // Per-field tolerant: one malformed field (or one bad
        // session element) must never zero out the sessions.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? nil ?? 1
        sessions = LegacyDecode.list(LegacySession.self, in: c, forKey: .sessions)
        providers = LegacyDecode.list(LegacyProvider.self, in: c, forKey: .providers)
        activeProviderId = (try? c.decodeIfPresent(
            String.self, forKey: .activeProviderId)) ?? nil ?? ""
        soul = (try? c.decodeIfPresent(String.self, forKey: .soul)) ?? nil ?? ""
        memories = (try? c.decodeIfPresent([String].self,
                                         forKey: .memories)) ?? nil ?? []
        envVars = (try? c.decodeIfPresent([String: String].self,
                                        forKey: .envVars)) ?? nil ?? [:]
        appearance = (try? c.decodeIfPresent(String.self,
                                           forKey: .appearance)) ?? nil ?? "system"
        usage = (try? c.decodeIfPresent([UsageDay].self, forKey: .usage)) ?? nil ?? []
        logs = (try? c.decodeIfPresent([String].self, forKey: .logs)) ?? nil ?? []
    }
}

struct LegacySession: Decodable {
    var id: String = UUID().uuidString
    var title: String = "新对话"
    var createdAt: Double = 0
    var updatedAt: Double = 0
    var messages: [LegacyMessage] = []

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, updatedAt, messages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = LegacyDecode.string(in: c, forKey: .id) ?? UUID().uuidString
        title = LegacyDecode.string(in: c, forKey: .title) ?? "新对话"
        createdAt = Self.clampMs(
            LegacyDecode.timestampMs(in: c, forKey: .createdAt) ?? 0)
        updatedAt = Self.clampMs(
            LegacyDecode.timestampMs(in: c, forKey: .updatedAt)
                ?? createdAt)
        messages = LegacyDecode.list(LegacyMessage.self, in: c, forKey: .messages)
    }

    static func clampMs(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else {
            return Date().timeIntervalSince1970 * 1000
        }
        return min(value, 4_102_444_800_000)
    }
}

struct LegacyMessage: Decodable {
    var id: String = UUID().uuidString
    var role: String = "assistant"
    var text: String = ""
    var toolCalls: [ToolCallRecord] = []
    var toolCallId: String?
    var toolName: String?
    var createdAt: Double = 0
    var attachments: [LegacyAttachment] = []
    var reaction: String?
    var quoteText: String?
    var quoteRole: String?

    private enum CodingKeys: String, CodingKey {
        case id, role, text, content, toolCalls, toolCallId, toolName,
             createdAt, attachments, reaction, quoteText, quoteRole
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = LegacyDecode.string(in: c, forKey: .id) ?? UUID().uuidString
        role = LegacyDecode.string(in: c, forKey: .role) ?? "assistant"
        text = LegacyDecode.string(in: c, forKey: .text)
            ?? LegacyDecode.string(in: c, forKey: .content) ?? ""
        toolCalls = LegacyDecode.list(ToolCallRecord.self, in: c, forKey: .toolCalls)
        toolCallId = LegacyDecode.string(in: c, forKey: .toolCallId)
        toolName = LegacyDecode.string(in: c, forKey: .toolName)
        createdAt = LegacySession.clampMs(
            LegacyDecode.timestampMs(in: c, forKey: .createdAt) ?? 0)
        attachments = LegacyDecode.list(LegacyAttachment.self, in: c, forKey: .attachments)
        reaction = LegacyDecode.string(in: c, forKey: .reaction)
        quoteText = LegacyDecode.string(in: c, forKey: .quoteText)
        quoteRole = LegacyDecode.string(in: c, forKey: .quoteRole)
    }
}

struct LegacyAttachment: Decodable {
    var id: String = UUID().uuidString
    var name: String = "附件"
    var guestPath: String = ""
    var sizeBytes: Int = 0
    var kind: String = "file"

    private enum CodingKeys: String, CodingKey {
        case id, name, guestPath, sizeBytes, kind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
            ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "附件"
        guestPath = try c.decodeIfPresent(String.self, forKey: .guestPath)
            ?? ""
        sizeBytes = min(max(0, try c.decodeIfPresent(
            Int.self, forKey: .sizeBytes) ?? 0), 2_000_000_000)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
    }
}

struct LegacyProvider: Decodable {
    var id: String = UUID().uuidString
    var name: String = "未命名服务商"
    var baseURL: String = ""
    var model: String = ""
    var kind: String = "openai"
    var streaming: Bool = true

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, model, kind, streaming
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
            ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name)
            ?? "未命名服务商"
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "openai"
        streaming = try c.decodeIfPresent(Bool.self, forKey: .streaming)
            ?? true
    }

    var preset: ProviderPreset {
        ProviderPreset(
            id: id, name: name, baseURL: baseURL, model: model,
            apiProtocol: kind == "anthropic" ? .anthropic
                : .openAICompatible,
            streaming: streaming)
    }
}

// MARK: - Legacy -> v2 conversion

enum PureV2Migration {
    /// Stable UUID for a legacy non-UUID id, so a re-run of the
    /// migration converts to the same row instead of duplicating.
    static func uuid(forLegacyId id: String) -> UUID {
        if let uuid = UUID(uuidString: id) { return uuid }
        let digest = SHA256.hash(data: Data(id.utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3],
                           bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static func convert(_ legacy: LegacySession) -> ChatSession {
        let sessionID = uuid(forLegacyId: legacy.id)
        let messages = legacy.messages.map { msg -> ChatMessage in
            let role: MessageRole
            switch msg.role {
            case "user": role = .user
            case "tool": role = .tool
            case "assistant": role = .assistant
            default: role = .system
            }
            return ChatMessage(
                id: uuid(forLegacyId: msg.id),
                sessionID: sessionID,
                role: role,
                content: msg.text,
                toolRecords: msg.toolCalls.map {
                    ToolExecutionRecord(
                        callID: $0.id, name: $0.name, title: $0.title,
                        detail: $0.resultPreview ?? $0.status,
                        elapsedMs: $0.durationMs ?? 0,
                        succeeded: $0.status != "error"
                            && $0.status != "blocked")
                },
                toolCalls: msg.toolCalls,
                attachments: msg.attachments.map {
                    convert($0, sessionID: sessionID,
                            messageID: uuid(forLegacyId: msg.id))
                },
                createdAt: Date(timeIntervalSince1970: msg.createdAt / 1000),
                toolCallID: msg.toolCallId,
                toolName: msg.toolName,
                reaction: msg.reaction,
                quoteText: msg.quoteText,
                quoteRole: msg.quoteRole)
        }
        return ChatSession(
            id: sessionID, title: legacy.title, messages: messages,
            createdAt: Date(timeIntervalSince1970: legacy.createdAt / 1000),
            updatedAt: Date(timeIntervalSince1970: legacy.updatedAt / 1000))
    }

    static func convert(_ legacy: LegacyAttachment,
                        sessionID: UUID?, messageID: UUID?)
        -> AttachmentRecord {
        let ext = (legacy.name as NSString).pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType
            ?? (legacy.kind == "image" ? "image/jpeg"
                : legacy.kind == "video" ? "video/mp4"
                : "application/octet-stream")
        return AttachmentRecord(
            id: uuid(forLegacyId: legacy.id),
            sessionID: sessionID, messageID: messageID,
            sha256: "", filename: legacy.name, mimeType: mime,
            byteSize: Int64(legacy.sizeBytes), relativePath: "",
            guestPath: legacy.guestPath, kind: legacy.kind)
    }

    static func memoryEntry(fromLine line: String) -> MemoryEntry {
        if let sep = line.range(of: ": ") ?? line.range(of: "：") {
            return MemoryEntry(
                key: String(line[..<sep.lowerBound]),
                value: String(line[sep.upperBound...]),
                raw: line)
        }
        return MemoryEntry(key: "记忆", value: line, raw: line)
    }
}

// MARK: - Tool titles

enum ToolTitles {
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

    static func title(name: String, argumentsJSON: String) -> String {
        if argumentsJSON.count > 8192 {
            return extractToolTitle(argumentsJSON)
                ?? defaultTitle(for: name)
        }
        let args = LLMTransport.jsonObject(from: argumentsJSON)
        if let title = args["tool_title"] as? String,
           !title.trimmingCharacters(in: .whitespaces).isEmpty {
            return title
        }
        return defaultTitle(for: name)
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
        if let data = ("\"" + raw + "\"").data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(
               with: data, options: [.allowFragments]) as? String,
           !value.trimmingCharacters(in: .whitespaces).isEmpty {
            return value
        }
        return raw.isEmpty ? nil : raw
    }
}

// MARK: - Env vars

enum EnvWiring {
    static func validEnv(_ env: [String: String]) -> [String: String] {
        env.filter { key, value in
            key.count <= 128 && value.count <= 8192
                && key.range(of: "^[A-Za-z_][A-Za-z0-9_]*$",
                             options: .regularExpression) != nil
        }
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `export K='v' ...; ` prefix for sandbox commands.
    static func envPrefix(_ env: [String: String]) -> String {
        let valid = validEnv(env)
        guard !valid.isEmpty else { return "" }
        let pairs = valid.keys.sorted().map {
            "\($0)=\(shellQuote(valid[$0] ?? ""))"
        }
        return "export " + pairs.joined(separator: " ") + "; "
    }
}

// MARK: - System prompt + attachment note

enum AgentPrompt {
    static func build(soul: String, memoryLines: [String]) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let dateStr = formatter.string(from: Date())

        var prompt = """
        你是 NexusAI，运行在用户 iPhone 上的个人智能体，带一个 Alpine Linux 沙盒和原生系统能力。
        今天是 \(dateStr)。用户在深圳（除非工具结果显示别处）。

        ## 工具
        用 shell_execute 跑命令。原生命令：apple-weather（裸跑按定位查天气）、apple-calendar list（日程）、apple-reminders list（提醒）、apple-contacts、apple-speak "文字"（朗读）、apple-clipboard get/set、apple-location、apple-photos、apple-notes create --title 标题 --body 内容（新建备忘录，弹分享面板需用户点备忘录保存；读不了已有备忘录）、apple-mail send（发邮件，系统面板确认）、apple-message send（发短信，面板确认）、apple-call 号码（拨号确认）、apple-torch on/off（手电筒）、apple-battery（电量）、apple-brightness get/set（亮度）、apple-wifi（网络状态，读不到 SSID）、apple-files import/export（选文件进出沙盒）、apple-camera（拍照贴聊天）、apple-qr generate/scan（二维码）、apple-translate --to en 文字（离线翻译，语言包需已下载）、apple-shortcuts run --name 名字（启动快捷指令，拿不到结果）、apple-music、apple-vision ocr/classify <图片路径>、apple-maps、apple-alarm、apple-bluetooth、apple-listen、ffmpeg、minis-browser-use（浏览器）、apple-drive（网盘）、nexus-proxy。命令 --help 看用法。工作区 /var/nexus 持久化，/root/workspace 是同一目录。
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
        - 用户要看相册照片时，用 shell_execute 跑 apple-photos：最新一张跑 apple-photos latest；指定某张先 apple-photos list 拿 id 再 apple-photos export --id <id>。导出到 /var/nexus 的照片会自动贴进聊天显示。不要只 list 就口头描述照片，必须 export/latest 把图贴出来。

        ## 登录网站（硬规则）
        - 绝不索要用户的密码、验证码、手机号，也不要让用户把这些发到聊天里。
        - 需要登录网站时：先用 browser_use navigate 打开该站登录页，再用 ask_user 告诉用户：点输入框左侧「+」→「打开浏览器」，在浏览器里自己完成登录（密码/验证码只输入浏览器），登录完关闭浏览器、回来发「好了」，你再继续。登录态会持久保存，下次不用再登。
        """

        if !memoryLines.isEmpty {
            prompt += "\n\n## 长期记忆\n"
                + memoryLines.suffix(30).map { "- \($0)" }
                    .joined(separator: "\n")
        }
        let skills = skillNames()
        if !skills.isEmpty {
            prompt += "\n\n## 技能\n沙盒 /var/nexus/skills/ 下有技能文件："
                + skills.joined(separator: "、")
                + "。任务相关时先用 file_read 读对应 .md 再照做。"
        }
        let soulText = soul.trimmingCharacters(in: .whitespacesAndNewlines)
        if !soulText.isEmpty {
            prompt += "\n\n## 用户自定义指令（灵魂）\n" + soulText
        }
        return prompt
    }

    private static func skillNames() -> [String] {
        let dir = ISHOffload.workspaceHostURL
            .appendingPathComponent("skills", isDirectory: true)
        let names = (try? FileManager.default
            .contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".md") }.sorted()
            .prefix(50).map { $0 }
    }

    /// Attachment note appended to the wire user message. Image
    /// wording must match what actually rides the wire (inline
    /// flags per image, stripped after the first response,
    /// history never resent).
    static func attachmentNote(
        _ attachments: [AttachmentRecord],
        inlinedImageFlags: [Bool]? = nil,
        stripped: Bool = false,
        isHistory: Bool = false
    ) -> String {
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
                } else if let inlinedImageFlags,
                          index < inlinedImageFlags.count,
                          inlinedImageFlags[index] {
                    how = "图片已随消息发送，可直接看；沙盒里也有原文件"
                } else {
                    how = "未内联：超过 8MB 内联上限，未随消息发送，你看不到这张图。最多跑一次全图 apple-vision ocr 加一次 apple-vision classify 就直接回答；严禁裁剪/分段/换参数反复 OCR。结果不足就如实说看不清、标注不确定"
                }
            case "video":
                how = "视频文件；需要时用 ffmpeg 抽帧/转码/提取音频"
            default:
                how = "用 file_read 或 shell 读取"
            }
            let path = item.guestPath.isEmpty ? item.filename
                : item.guestPath
            return "- \(path)（\(formatSize(Int(clamping: item.byteSize)))）\(how)"
        }
        return "\n\n[附件已存入沙盒]\n" + lines.joined(separator: "\n")
    }

    private static func formatSize(_ bytes: Int) -> String {
        let n = max(0, bytes)
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 {
            return String(format: n < 10 * 1024 ? "%.1f KB" : "%.0f KB",
                          Double(n) / 1024)
        }
        return String(format: n < 10 * 1024 * 1024 ? "%.1f MB" : "%.0f MB",
                      Double(n) / 1024 / 1024)
    }
}

// MARK: - Attachment intake limits / errors

enum AttachmentIntakeLimits {
    static let inlineCapBytes = 8 * 1024 * 1024
    static let maxAttachmentBytes = 50 * 1024 * 1024
    static let maxAttachmentsPerMessage = 10
    static let maxTotalBytesPerMessage = 100 * 1024 * 1024
}

enum AttachmentIntakeError: Error, Equatable {
    case tooMany(limit: Int)
    case tooLarge(bytes: Int, limit: Int)
    case totalTooLarge(limit: Int)
    case undecodableImage
    case copyFailed(String)

    var userMessage: String {
        switch self {
        case .tooMany(let limit):
            return "每条消息最多添加 \(limit) 个附件。"
        case .tooLarge(let bytes, let limit):
            return "附件 \(bytes / 1024 / 1024)MB，超过单文件上限 \(limit / 1024 / 1024)MB，未添加。"
        case .totalTooLarge(let limit):
            return "附件总大小超过上限 \(limit / 1024 / 1024)MB，未添加。"
        case .undecodableImage:
            return "图片无法解码，可能已损坏或格式不支持，未添加。"
        case .copyFailed(let message):
            return "附件添加失败：\(message)"
        }
    }
}

enum AttachmentKind {
    static func kind(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp":
            return "image"
        case "mov", "mp4", "m4v", "avi", "mkv", "webm":
            return "video"
        default:
            return "file"
        }
    }

    static func kind(forUTType type: UTType?) -> String {
        guard let type else { return "file" }
        if type.conforms(to: .image) { return "image" }
        if type.conforms(to: .movie) || type.conforms(to: .video) {
            return "video"
        }
        return "file"
    }
}

// MARK: - Inbox GC

/// Delete inbox files for `records` that no session message
/// still references. Only /var/nexus/inbox/ paths are touched,
/// and symlink escapes are never followed.
func removeUnreferencedInboxFiles(
    _ records: [AttachmentRecord],
    keepingGuestPaths: Set<String>
) {
    let inboxHost = ISHOffload.workspaceHostURL
        .appendingPathComponent("inbox", isDirectory: true).path
    let inboxResolved = URL(fileURLWithPath: inboxHost)
        .standardizedFileURL.resolvingSymlinksInPath().path
    for record in records {
        let guestPath = record.guestPath
        guard guestPath.hasPrefix("/var/nexus/inbox/"),
              !keepingGuestPaths.contains(guestPath) else { continue }
        let name = String(guestPath.dropFirst("/var/nexus/inbox/".count))
        guard !name.isEmpty, !name.contains("/") else { continue }
        let url = URL(fileURLWithPath: inboxHost)
            .appendingPathComponent(name)
        let resolved = url.standardizedFileURL
            .resolvingSymlinksInPath().path
        guard resolved == inboxResolved + "/" + name
                || resolved.hasPrefix(inboxResolved + "/") else {
            continue
        }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Camera picker

/// Camera capture for photo or video. Exactly one closure fires.
struct CameraPicker: UIViewControllerRepresentable {
    var onImage: (Data) -> Void
    var onMovie: (URL) -> Void
    var onCancel: () -> Void

    static var isAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context)
        -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.image", "public.movie"]
        picker.videoMaximumDuration = 120
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController,
                                context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate,
                             UINavigationControllerDelegate {
        var parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info:
                [UIImagePickerController.InfoKey: Any]
        ) {
            if let url = info[.mediaURL] as? URL {
                parent.onMovie(url)
            } else if let image = info[.originalImage] as? UIImage,
                      let data = image.jpegData(compressionQuality: 0.9) {
                parent.onImage(data)
            } else {
                parent.onCancel()
            }
        }

        func imagePickerControllerDidCancel(
            _ picker: UIImagePickerController
        ) {
            parent.onCancel()
        }
    }
}
