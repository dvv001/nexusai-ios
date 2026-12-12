//
//  Agent.swift
//  NexusAI Native (build 24) — module B: agent engine.
//
//  One agent, native function calling, eight tools (Tools.swift),
//  two transports (Transport.swift). The loop's guardrails, all
//  enforced here rather than trusted to the model:
//
//   * History token-budget truncation (est. chars/2): old tool
//     results stubbed first, then oldest turn groups dropped with
//     tool_call/result pairing kept legal.
//   * Per-turn hard token budget 150k: crossing it forces a
//     no-tools wrap-up step; no further tool execution after that.
//   * Repeat + family guard with TOTAL counts per turn (not just
//     consecutive streaks): identical call >3 or same-family call
//     >2 (apple-vision ocr/classify on one image — the OCR loop)
//     is blocked, not executed. Total blocks >=3 forces wrap-up.
//   * At most 8 tool_calls executed per step; overflow is stubbed.
//   * Step cap 50, wrap-up warning at 42, last 2 steps no-tools.
//   * Vision images ride only the first request of the turn, then
//     are stripped from the wire (never persisted, never resent).
//   * Large tool arguments are stubbed in the wire and in storage
//     after execution (file_write content is not resent every step).
//   * 429/5xx backoff retry x2 and 120s idle timeout live in
//     Transport; context-too-long here halves the history budget
//     and retries (up to 3 halvings).
//   * finishReason is checked: length/max_tokens with truncated
//     tool arguments never executes; content_filter/refusal and
//     empty responses end honestly instead of looping.
//   * stop() cancels the turn task; a sandbox command already
//     queued cannot be cancelled (serial queue) — its result is
//     discarded and the user is told so.
//   * Tool output is capped at the source and again at 4000 chars
//     (Tools.capResult, full text offloaded).
//   * Incremental persistence: session is upserted + saved after
//     the user message, after every assistant tool-call step, and
//     after every single tool result.
//

import Foundation
import Combine

@MainActor
final class AgentEngine: ObservableObject {

    static let shared = AgentEngine()

    @Published var isRunning: Bool = false
    @Published var streamingText: String = ""
    @Published var currentToolTitle: String? = nil

    // Guardrail constants.
    static let maxSteps = 50
    static let wrapWarnStep = 42
    static let maxToolCallsPerStep = 8
    static let turnTokenHardBudget = 150_000
    static let historyTokenBudget = 48_000   // est. tokens, chars/2
    static let repeatLimit = 3               // 4th identical call blocked
    static let familyLimit = 2               // 3rd same-family call blocked
    static let blockForceFinishLimit = 3     // total blocks -> wrap up
    static let inlineImageTotalCapBytes = 8 * 1024 * 1024

    private var runTask: Task<Void, Never>?
    private var stopRequested = false

    init() {}

    // MARK: - Public API (CONTRACT)

    func run(sessionId: String, userText: String,
             attachments: [AttachmentRef], images: [Data],
             quoteText: String? = nil, quoteRole: String? = nil) async {
        guard !isRunning else { return }
        isRunning = true
        stopRequested = false
        streamingText = ""
        currentToolTitle = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(sessionId: sessionId, userText: userText,
                               attachments: attachments, images: images,
                               quoteText: quoteText, quoteRole: quoteRole)
        }
        runTask = task
        await task.value
        runTask = nil
        isRunning = false
        streamingText = ""
        currentToolTitle = nil
    }

    func stop() {
        stopRequested = true
        runTask?.cancel()
    }

    // MARK: - Turn execution

    private func execute(sessionId: String, userText: String,
                         attachments: [AttachmentRef], images: [Data],
                         quoteText: String? = nil,
                         quoteRole: String? = nil) async {
        let store = AppStore.shared
        var session = store.session(id: sessionId) ?? ChatSession(
            id: sessionId, title: "新对话",
            createdAt: ChatSession.nowMs(),
            updatedAt: ChatSession.nowMs(), messages: [])

        // Inline images: enforce the total cap here too (the attach
        // UI caps at 8MB; never trust a single layer with base64).
        var inlineImages: [Data] = []
        var inlineBytes = 0
        for image in images {
            if inlineBytes + image.count > Self.inlineImageTotalCapBytes { break }
            inlineImages.append(image)
            inlineBytes += image.count
        }

        // Persist the user message first (incremental save #1).
        let userMessage = ChatMessage(
            id: UUID().uuidString, role: "user", text: userText,
            toolCalls: [], toolCallId: nil, toolName: nil,
            createdAt: ChatSession.nowMs(), attachments: attachments,
            quoteText: quoteText, quoteRole: quoteRole)
        session.messages.append(userMessage)
        if session.title.isEmpty || session.title == "新对话" {
            let seed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !seed.isEmpty { session.title = String(seed.prefix(24)) }
        }
        persist(&session)

        guard let provider = store.activeProvider() else {
            finishWithAssistant(&session,
                                text: "还没有配置模型服务商，请先在设置里添加一个（接口地址、模型、API Key）。")
            return
        }
        let apiKey = KeychainStore.get(providerId: provider.id) ?? ""
        guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else {
            finishWithAssistant(&session,
                                text: "「\(provider.name)」还没有填写 API Key，请先在设置里配置。")
            return
        }

        let system = AgentPrompt.build()
        var historyBudget = Self.historyTokenBudget
        var historyWire = Self.buildHistoryWire(
            from: Array(session.messages.dropLast()), budgetTokens: historyBudget)
        var turnWire: [WireMessage] = [WireMessage(
            role: "user",
            text: Self.quotePrefix(quoteText: quoteText,
                                   quoteRole: quoteRole)
                + userText + AgentPrompt.attachmentNote(
                attachments, vision: !inlineImages.isEmpty),
            images: inlineImages)]

        let guardState = RepeatGuard()
        var usageTotal = 0
        var blockTotal = 0
        var forceFinishReason: String? = nil   // budget | blocks | steps
        var wrapWarned = false
        var emptyRetries = 0
        var firstResponseDone = false

        for step in 0..<Self.maxSteps {
            if stopRequested || Task.isCancelled {
                finishStopped(&session)
                return
            }
            if !wrapWarned && step >= Self.wrapWarnStep && forceFinishReason == nil {
                wrapWarned = true
                turnWire.append(WireMessage(role: "user", text:
                    "[系统提醒] 本轮步数即将用完（剩约 \(Self.maxSteps - step) 步）。请尽快收尾：能回答就直接给出结论，不要再开新的工具链。"))
            }
            // Last two steps run without tools so the turn always
            // ends with a real answer, not the step-cap notice.
            let noTools = forceFinishReason != nil || step >= Self.maxSteps - 2

            // ---- one model request, with context-halving retries
            var result: TransportResult? = nil
            var halvings = 0
            while result == nil {
                do {
                    let requestMessages = historyWire + turnWire
                    let response = try await AgentTransport.request(
                        provider: provider, apiKey: apiKey, system: system,
                        messages: requestMessages,
                        tools: noTools ? [] : AgentTools.all,
                        onText: { [weak self] full in
                            self?.streamingText = full
                        })
                    result = response
                } catch is CancellationError {
                    finishStopped(&session)
                    return
                } catch let error as TransportError {
                    if case .contextTooLong = error, halvings < 3 {
                        halvings += 1
                        historyBudget = max(2_000, historyBudget / 2)
                        let shrunk = Self.shrinkForContext(
                            historyWire: &historyWire, turnWire: &turnWire,
                            budgetTokens: historyBudget)
                        store.log("上下文超限，历史预算减半至约 \(historyBudget) token 重试（第 \(halvings) 次）")
                        if shrunk { continue }
                    }
                    finishWithAssistant(&session, text: "出错：\(error.localizedDescription)")
                    return
                } catch {
                    finishWithAssistant(&session, text: "出错：\(error.localizedDescription)")
                    return
                }
            }
            guard let response = result else { return }

            // Vision images are stripped after the first response:
            // later steps (and later turns) never resend base64.
            if !firstResponseDone {
                firstResponseDone = true
                for index in turnWire.indices { turnWire[index].images = [] }
            }

            // ---- usage accounting (actual, else chars/2 estimate)
            var promptTokens = response.promptTokens
            var completionTokens = response.completionTokens
            if promptTokens + completionTokens == 0 {
                promptTokens = Self.estimateTokens(system)
                    + (historyWire + turnWire).reduce(0) { $0 + Self.estimateTokens($1) }
                completionTokens = Self.estimateTokens(response.text)
                    + response.toolCalls.reduce(0) {
                        $0 + Self.estimateTokens($1.argumentsJSON)
                    }
            }
            usageTotal += promptTokens + completionTokens
            store.addUsage(model: provider.model,
                           prompt: promptTokens, completion: completionTokens)
            var budgetJustCrossed = false
            if usageTotal >= Self.turnTokenHardBudget, forceFinishReason == nil {
                forceFinishReason = "budget"
                budgetJustCrossed = true
            }

            // ---- finishReason checks
            let reason = response.finishReason.lowercased()
            let truncated = reason == "length" || reason == "max_tokens"
            if reason == "content_filter" || reason == "refusal" {
                let text = response.text.isEmpty
                    ? "模型拒绝了这次请求（finishReason: \(response.finishReason)），没有生成内容。"
                    : response.text + "\n\n[输出被内容策略中断]"
                finishWithAssistant(&session, text: text)
                return
            }
            if truncated && !response.toolCalls.isEmpty {
                // Truncated tool arguments must never execute.
                let text = (response.text.isEmpty ? "" : response.text + "\n\n")
                    + "[输出达到长度上限，工具调用参数被截断，未执行。需要继续就发「继续」。]"
                finishWithAssistant(&session, text: text)
                return
            }
            if response.toolCalls.isEmpty {
                if response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if emptyRetries < 1 && !noTools {
                        emptyRetries += 1
                        turnWire.append(WireMessage(role: "user", text:
                            "[系统提醒] 上一条回复是空的。请直接回答，或调用工具获取所需数据。"))
                        continue
                    }
                    finishWithAssistant(&session, text: "（模型返回了空回复，没有生成内容。换个说法再试一次。）")
                    return
                }
                let text = truncated
                    ? response.text + "\n\n[输出达到长度上限被截断。需要继续就发「继续」。]"
                    : response.text
                finishWithAssistant(&session, text: text)
                return
            }
            if noTools {
                // Wrap-up step but the model still emitted tool
                // calls (some gateways ignore the missing tools
                // list). Do not execute; end with what we have.
                let text = response.text.isEmpty
                    ? "（已达本轮上限，先停在这里。需要继续就发「继续」。）"
                    : response.text
                finishWithAssistant(&session, text: text)
                return
            }

            // ---- persist assistant tool-call step before executing
            let assistantMessageId = UUID().uuidString
            let records = response.toolCalls.map { call in
                ToolCallRecord(
                    id: call.id, name: call.name,
                    title: AgentTools.title(of: call),
                    argumentsJSON: Self.stubLargeArguments(call.argumentsJSON),
                    resultPreview: nil, durationMs: nil, status: "running")
            }
            session.messages.append(ChatMessage(
                id: assistantMessageId, role: "assistant", text: response.text,
                toolCalls: records, toolCallId: nil, toolName: nil,
                createdAt: ChatSession.nowMs(), attachments: []))
            turnWire.append(WireMessage(role: "assistant", text: response.text,
                                        toolCalls: response.toolCalls))
            persist(&session)
            streamingText = ""

            if budgetJustCrossed {
                // Hard budget: crossing it means NO further tool
                // execution, including this response's calls. Stub
                // them all and force the no-tools wrap-up next step.
                for call in response.toolCalls {
                    appendToolResult(&session, turnWire: &turnWire,
                                     assistantMessageId: assistantMessageId,
                                     call: call,
                                     text: "（本轮 token 已达硬预算上限 \(Self.turnTokenHardBudget)，未执行）",
                                     status: "blocked", durationMs: 0)
                }
                turnWire.append(WireMessage(
                    role: "user", text: Self.forceFinishReminder("budget")))
                continue
            }

            // ---- execute calls (<=8; overflow stubbed + counted)
            let executable = Array(response.toolCalls.prefix(Self.maxToolCallsPerStep))
            let overflow = Array(response.toolCalls.dropFirst(Self.maxToolCallsPerStep))
            var askQuestion: String? = nil
            var stoppedMidStep = false

            for (index, call) in executable.enumerated() {
                if stopRequested || Task.isCancelled {
                    stoppedMidStep = true
                    for remaining in executable[index...] {
                        appendToolResult(&session, turnWire: &turnWire,
                                         assistantMessageId: assistantMessageId,
                                         call: remaining,
                                         text: "（已停止，未执行）",
                                         status: "blocked", durationMs: 0)
                    }
                    break
                }
                let title = AgentTools.title(of: call)
                let verdict = guardState.check(name: call.name,
                                               argumentsJSON: call.argumentsJSON)
                if verdict.blocked {
                    blockTotal += 1
                    appendToolResult(&session, turnWire: &turnWire,
                                     assistantMessageId: assistantMessageId,
                                     call: call, text: verdict.blockMessage,
                                     status: "blocked", durationMs: 0)
                    if blockTotal >= Self.blockForceFinishLimit {
                        // Stub the rest of this step unexecuted and
                        // force a no-tools wrap-up next step.
                        for remaining in executable[(index + 1)...] {
                            appendToolResult(&session, turnWire: &turnWire,
                                             assistantMessageId: assistantMessageId,
                                             call: remaining,
                                             text: "（拦截已达上限，本轮强制收尾，未执行）",
                                             status: "blocked", durationMs: 0)
                        }
                        if forceFinishReason == nil { forceFinishReason = "blocks" }
                        break
                    }
                    continue
                }

                currentToolTitle = title
                let started = Date()
                let outcome = await AgentTools.execute(
                    name: call.name, argumentsJSON: call.argumentsJSON)
                let durationMs = Int(Date().timeIntervalSince(started) * 1000)
                currentToolTitle = nil

                var resultText = AgentTools.capResult(outcome.text)
                if let warning = verdict.warning {
                    resultText += "\n" + warning
                }
                appendToolResult(&session, turnWire: &turnWire,
                                 assistantMessageId: assistantMessageId,
                                 call: call, text: resultText,
                                 status: outcome.isError ? "error" : "done",
                                 durationMs: durationMs,
                                 imagePaths: outcome.imagePaths)
                store.log("tool \(call.name)「\(title)」\(durationMs)ms"
                          + (outcome.isError ? " 失败" : ""))
                if let question = outcome.askQuestion {
                    askQuestion = question
                    // Remaining calls still need results for pairing.
                    for remaining in executable[(index + 1)...] {
                        appendToolResult(&session, turnWire: &turnWire,
                                         assistantMessageId: assistantMessageId,
                                         call: remaining,
                                         text: "（已向用户提问，本轮结束，未执行）",
                                         status: "blocked", durationMs: 0)
                    }
                    break
                }
            }
            for call in overflow {
                blockTotal += 1
                appendToolResult(&session, turnWire: &turnWire,
                                 assistantMessageId: assistantMessageId,
                                 call: call,
                                 text: "已拦截：单步工具调用超过 \(Self.maxToolCallsPerStep) 个，本次未执行。请分步调用。",
                                 status: "blocked", durationMs: 0)
            }
            persist(&session)

            if stoppedMidStep {
                finishStopped(&session)
                return
            }
            if let askQuestion {
                finishWithAssistant(&session, text: askQuestion)
                return
            }
            if blockTotal >= Self.blockForceFinishLimit, forceFinishReason == nil {
                forceFinishReason = "blocks"
            }
            if let forceFinishReason {
                turnWire.append(WireMessage(role: "user", text: Self.forceFinishReminder(forceFinishReason)))
            }
            // Next step: model sees tool results and continues.
        }

        finishWithAssistant(&session,
                            text: "（已达单轮步数上限 \(Self.maxSteps)，先停在这里。需要继续就发「继续」。）")
    }

    private static func forceFinishReminder(_ reason: String) -> String {
        switch reason {
        case "budget":
            return "[系统提醒] 本轮 token 已达硬预算上限（\(turnTokenHardBudget)）。不要再调工具，立刻根据已有结果给出最终结论；信息不足就如实说明。"
        case "blocks":
            return "[系统提醒] 重复/同类调用拦截已达上限。不要再调工具，立刻根据已有结果直接回答；信息不足就如实说卡在哪、标注不确定。"
        default:
            return "[系统提醒] 请立刻收尾，给出最终结论，不要再调工具。"
        }
    }

    // MARK: - Persistence helpers (incremental save each step)

    private func persist(_ session: inout ChatSession) {
        session.updatedAt = ChatSession.nowMs()
        AppStore.shared.upsertSession(session)
        AppStore.shared.save(force: true)
    }

    private func finishWithAssistant(_ session: inout ChatSession, text: String) {
        session.messages.append(ChatMessage(
            id: UUID().uuidString, role: "assistant", text: text,
            toolCalls: [], toolCallId: nil, toolName: nil,
            createdAt: ChatSession.nowMs(), attachments: []))
        persist(&session)
    }

    private func finishStopped(_ session: inout ChatSession) {
        session.messages.append(ChatMessage(
            id: UUID().uuidString, role: "system-note",
            text: "已停止。沙盒串行队列里已排队的命令无法取消，可能还会跑完，但结果不会再喂给模型。",
            toolCalls: [], toolCallId: nil, toolName: nil,
            createdAt: ChatSession.nowMs(), attachments: []))
        persist(&session)
    }

    /// Append one tool result to the persisted session AND the wire,
    /// update its ToolCallRecord, stub the wire copy of its (possibly
    /// huge) arguments, and save immediately.
    private func appendToolResult(_ session: inout ChatSession,
                                  turnWire: inout [WireMessage],
                                  assistantMessageId: String,
                                  call: WireToolCall,
                                  text: String,
                                  status: String,
                                  durationMs: Int,
                                  imagePaths: [String] = []) {
        if let messageIndex = session.messages.firstIndex(where: { $0.id == assistantMessageId }),
           let recordIndex = session.messages[messageIndex].toolCalls
               .firstIndex(where: { $0.id == call.id }) {
            session.messages[messageIndex].toolCalls[recordIndex].status = status
            session.messages[messageIndex].toolCalls[recordIndex].durationMs = durationMs
            session.messages[messageIndex].toolCalls[recordIndex].resultPreview =
                String(text.prefix(2000))
        }
        // Image results ride on the tool message as attachments so
        // the chat renders a real preview (tap: fullscreen/share).
        let imageRefs = imagePaths.map { path in
            AttachmentRef(
                name: (path as NSString).lastPathComponent,
                guestPath: path, sizeBytes: 0, kind: "image")
        }
        session.messages.append(ChatMessage(
            id: UUID().uuidString, role: "tool", text: text,
            toolCalls: [], toolCallId: call.id, toolName: call.name,
            createdAt: ChatSession.nowMs(), attachments: imageRefs))
        turnWire.append(WireMessage(role: "tool", text: text,
                                    toolCallId: call.id, toolName: call.name))
        // Large-argument placeholder: the executed call's arguments
        // (e.g. file_write content) are never resent to the model.
        for index in turnWire.indices where turnWire[index].role == "assistant" {
            for callIndex in turnWire[index].toolCalls.indices
            where turnWire[index].toolCalls[callIndex].id == call.id {
                turnWire[index].toolCalls[callIndex].argumentsJSON =
                    Self.stubLargeArguments(turnWire[index].toolCalls[callIndex].argumentsJSON)
            }
        }
        persist(&session)
    }

    // MARK: - Token estimation (chars/2, per contract)

    static func estimateTokens(_ text: String) -> Int {
        max(1, text.count / 2)
    }

    static func estimateTokens(_ message: WireMessage) -> Int {
        var total = estimateTokens(message.text)
        for call in message.toolCalls {
            total += estimateTokens(call.name) + estimateTokens(call.argumentsJSON)
        }
        total += message.images.count * 1500
        return total
    }

    // MARK: - Large-argument stubbing

    /// Placeholder for large tool arguments, in storage and in the
    /// wire after execution. Structure (and tool_title/path) is
    /// preserved; long string values are clipped with a note.
    static func stubLargeArguments(_ argumentsJSON: String) -> String {
        guard argumentsJSON.count > 2000 else { return argumentsJSON }
        let args = AgentTools.parseArgs(argumentsJSON)
        guard !args.isEmpty else {
            return "{\"_stub\":\"大参数已省略，原 \(argumentsJSON.count) 字符\"}"
        }
        var stubbed: [String: Any] = [:]
        for (key, value) in args {
            if let string = value as? String, string.count > 400 {
                stubbed[key] = String(string.prefix(200))
                    + "…[大参数已省略，原 \(string.count) 字符]"
            } else {
                stubbed[key] = value
            }
        }
        guard let data = try? JSONSerialization.data(
                withJSONObject: stubbed, options: [.sortedKeys]) else {
            return "{\"_stub\":\"大参数已省略，原 \(argumentsJSON.count) 字符\"}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - History wire: rebuild, sanitise, stub, truncate

    /// Reply-quote context prepended to the wire text (the bubble
    /// itself only shows a summary). Capped so quoting a huge tool
    /// output cannot blow the context.
    static func quotePrefix(quoteText: String?,
                            quoteRole: String?) -> String {
        guard let quoteText,
              !quoteText.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty else { return "" }
        let who = quoteRole == "user" ? "我之前说的"
            : quoteRole == "tool" ? "工具输出" : "你之前说的"
        return "[引用\(who)：\(String(quoteText.prefix(2000)))]\n"
    }

    static func buildHistoryWire(from messages: [ChatMessage],
                                 budgetTokens: Int) -> [WireMessage] {
        var wire: [WireMessage] = []
        for message in messages {
            switch message.role {
            case "user":
                wire.append(WireMessage(
                    role: "user",
                    text: quotePrefix(quoteText: message.quoteText,
                                      quoteRole: message.quoteRole)
                        + message.text + AgentPrompt.attachmentNote(
                        message.attachments, vision: false)))
            case "assistant":
                let calls = message.toolCalls.map { record in
                    WireToolCall(id: record.id, name: record.name,
                                 argumentsJSON: stubLargeArguments(record.argumentsJSON))
                }
                wire.append(WireMessage(role: "assistant", text: message.text,
                                        toolCalls: calls))
            case "tool":
                wire.append(WireMessage(role: "tool", text: message.text,
                                        toolCallId: message.toolCallId,
                                        toolName: message.toolName))
            default:
                continue // system-note and anything unknown: not sent
            }
        }
        wire = sanitize(wire)
        stubOldToolResults(&wire, keepRecent: 4)
        return truncate(wire, budgetTokens: budgetTokens)
    }

    /// Repair pairing so the API always sees a legal sequence:
    /// orphan/duplicate tool results dropped, unanswered tool calls
    /// get a placeholder result, malformed calls stripped.
    static func sanitize(_ input: [WireMessage]) -> [WireMessage] {
        var out: [WireMessage] = []
        var pending: [String] = []
        func flushPending() {
            for id in pending {
                out.append(WireMessage(role: "tool", text: "（已中断，无结果）",
                                       toolCallId: id))
            }
            pending = []
        }
        for message in input {
            if message.role == "tool" {
                guard let id = message.toolCallId,
                      let index = pending.firstIndex(of: id) else { continue }
                pending.remove(at: index)
                out.append(message)
                continue
            }
            flushPending()
            if message.role == "assistant" && !message.toolCalls.isEmpty {
                let calls = message.toolCalls.filter { !$0.id.isEmpty && !$0.name.isEmpty }
                if !calls.isEmpty {
                    var cleaned = message
                    cleaned.toolCalls = calls
                    out.append(cleaned)
                    pending = calls.map { $0.id }
                    continue
                }
                var plain = message
                plain.toolCalls = []
                if plain.text.isEmpty { plain.text = "（无回复）" }
                out.append(plain)
                continue
            }
            var plain = message
            if plain.text.isEmpty {
                plain.text = plain.role == "assistant" ? "（无回复）" : "（空）"
            }
            out.append(plain)
        }
        flushPending()
        return out
    }

    /// Old tool results become summary stubs; only the most recent
    /// few stay verbatim.
    static func stubOldToolResults(_ wire: inout [WireMessage], keepRecent: Int) {
        let toolIndices = wire.indices.filter { wire[$0].role == "tool" }
        let stubCount = max(0, toolIndices.count - keepRecent)
        for index in toolIndices.prefix(stubCount) {
            let original = wire[index].text
            guard original.count > 240 else { continue }
            let firstLine = original.split(separator: "\n").first.map(String.init) ?? ""
            let name = wire[index].toolName ?? "tool"
            wire[index].text = "[旧工具结果已省略（\(name)，原 \(original.count) 字符）："
                + String(firstLine.prefix(120)) + "…]"
        }
    }

    /// Drop oldest turn groups (cut only at user boundaries, so
    /// tool pairing survives) until the estimate fits the budget;
    /// as a last resort, halve the longest texts.
    static func truncate(_ input: [WireMessage], budgetTokens: Int) -> [WireMessage] {
        var wire = input
        func total() -> Int { wire.reduce(0) { $0 + estimateTokens($1) } }
        var dropped = false
        while total() > budgetTokens {
            let userIndices = wire.indices.filter { wire[$0].role == "user" }
            if userIndices.count > 2 {
                // Drop everything before the second user message.
                wire.removeFirst(userIndices[1])
                dropped = true
                continue
            }
            // Few groups left: halve the longest tool/user text.
            guard let longest = wire.indices.max(by: {
                wire[$0].text.count < wire[$1].text.count
            }), wire[longest].text.count > 400 else { break }
            let text = wire[longest].text
            let keep = max(200, text.count / 4)
            wire[longest].text = String(text.prefix(keep))
                + "\n…[历史已截断，原 \(text.count) 字符]…\n"
                + String(text.suffix(keep))
            dropped = true
        }
        if dropped, let firstUser = wire.firstIndex(where: { $0.role == "user" }) {
            wire[firstUser].text = "[较早的历史已因 token 预算截断]\n\n" + wire[firstUser].text
        }
        return wire
    }

    /// Context-too-long recovery: strip images, re-truncate history
    /// to the halved budget, and if there is no history left, stub
    /// this turn's tool results. Returns false when nothing shrank
    /// (the error then surfaces to the user instead of looping).
    static func shrinkForContext(historyWire: inout [WireMessage],
                                 turnWire: inout [WireMessage],
                                 budgetTokens: Int) -> Bool {
        var changed = false
        for index in turnWire.indices where !turnWire[index].images.isEmpty {
            turnWire[index].images = []
            changed = true
        }
        if !historyWire.isEmpty {
            let before = historyWire.reduce(0) { $0 + estimateTokens($1) }
            historyWire = truncate(historyWire, budgetTokens: budgetTokens)
            let after = historyWire.reduce(0) { $0 + estimateTokens($1) }
            if after < before { changed = true }
            if changed { return true }
        }
        for index in turnWire.indices where turnWire[index].role == "tool"
            && turnWire[index].text.count > 600 {
            turnWire[index].text = String(turnWire[index].text.prefix(600))
                + "\n…[上下文超限，工具结果已截断]…"
            changed = true
        }
        return changed
    }
}

// MARK: - Repeat / family guard (total counts per turn)

/// Identical calls and same-family variants are counted in TOTAL
/// across the turn (interleaving other calls does not reset the
/// count). Identical: 3 execute, 4th blocked. Family (apple-vision
/// ocr/classify/... on the same image, any crop/region flags):
/// 2 execute, 3rd blocked — crop-OCR retries never get clearer.
final class RepeatGuard {

    struct Verdict {
        var blocked: Bool
        var warning: String? = nil
        var blockMessage: String = ""
    }

    private var signatureCounts: [String: Int] = [:]
    private var familyCounts: [String: Int] = [:]

    func check(name: String, argumentsJSON: String) -> Verdict {
        let signature = Self.signature(name: name, argumentsJSON: argumentsJSON)
        let count = (signatureCounts[signature] ?? 0) + 1
        signatureCounts[signature] = count

        let family = Self.familySignature(name: name, argumentsJSON: argumentsJSON)
        var familyCount = 0
        if let family {
            familyCount = (familyCounts[family] ?? 0) + 1
            familyCounts[family] = familyCount
        }

        if family != nil && familyCount > AgentEngine.familyLimit {
            return Verdict(blocked: true, blockMessage:
                "已拦截：同类操作（\(family ?? "")）本轮已调用 \(familyCount) 次，换裁剪/参数重试不会有新结果，本次未执行。立刻根据已有结果直接回答用户；信息不足就如实说看不清并标注不确定，不要再调工具。")
        }
        if count > AgentEngine.repeatLimit {
            return Verdict(blocked: true, blockMessage:
                "已拦截：同一工具相同参数本轮已调用 \(count) 次且无进展，本次未执行。不要再原样重试——换方法，或停下来向用户汇报卡在哪。")
        }
        var warnings: [String] = []
        if count == AgentEngine.repeatLimit {
            warnings.append("[提醒：这已是本轮第 \(AgentEngine.repeatLimit) 次相同调用。若仍无进展，下一次将被拦截，请换方法或汇报。]")
        }
        if family != nil && familyCount == AgentEngine.familyLimit {
            warnings.append("[提醒：同类操作已调用 \(AgentEngine.familyLimit) 次，下一次同类调用将被拦截。请根据已有结果直接回答，不要再换参数重试。]")
        }
        return Verdict(blocked: false,
                       warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
    }

    /// Canonical signature: tool name + arguments minus tool_title,
    /// whitespace-normalised, hashed (FNV-1a) so a huge file_write
    /// payload is not kept as a dictionary key.
    static func signature(name: String, argumentsJSON: String) -> String {
        var args = AgentTools.parseArgs(argumentsJSON)
        args.removeValue(forKey: "tool_title")
        let normalized = normalize(args)
        let data = (try? JSONSerialization.data(
            withJSONObject: normalized, options: [.sortedKeys])) ?? Data()
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return name + "|" + String(hash, radix: 16)
    }

    private static func normalize(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return string.split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
        case let dict as [String: Any]:
            return dict.mapValues { normalize($0) }
        case let array as [Any]:
            return array.map { normalize($0) }
        default:
            return value
        }
    }

    /// OCR family: apple-vision subcommand + image basename, so
    /// `cd /var/nexus/inbox && apple-vision ocr a.jpg` and the
    /// full-path form land in the same family.
    static func familySignature(name: String, argumentsJSON: String) -> String? {
        guard name == "shell_execute" else { return nil }
        let args = AgentTools.parseArgs(argumentsJSON)
        guard let command = args["command"] as? String else { return nil }
        guard let subcommand = firstCapture(
                pattern: "apple-vision\\s+(\\w+)", in: command) else { return nil }
        let image = firstCapture(
            pattern: "([\\w.\\-]+\\.(?:jpe?g|png|heic|heif|webp|gif|bmp|tiff?))",
            in: command)?.lowercased() ?? ""
        return "apple-vision:\(subcommand):\(image)"
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
                pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captureRange])
    }
}
