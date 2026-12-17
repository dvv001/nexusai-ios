//
//  Agent.swift
//  NexusAI Native (build 24) — module B: agent engine.
//
//  One agent, native function calling, eight tools (Tools.swift),
//  two transports (Transport.swift). The loop's guardrails, all
//  enforced here rather than trusted to the model:
//
//   * History token-budget truncation (CJK-weighted estimate,
//     system/schema/user overhead reserved): old tool results
//     stubbed first, then oldest turn groups dropped with
//     tool_call/result pairing kept legal.
//   * Per-turn hard token budget 150k: crossing it forces a
//     no-tools wrap-up step; no further tool execution after that.
//   * Repeat + family guard with TOTAL counts per turn (not just
//     consecutive streaks): identical call over its per-tool limit
//     (3, side-effecting tools 1-2) or same-family call >2
//     (any apple-vision subcommand on one image — the OCR loop)
//     is blocked, not executed. Total blocks >=3 forces wrap-up.
//   * At most 8 tool_calls executed per step; overflow is stubbed
//     (and does not count toward the block limit).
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
//   * stop() cancels the turn task and requests sandbox
//     cancellation (queued job never runs, running job is
//     killed via SandboxExecHandle); its result is discarded.
//   * Tool output is capped at the source and again at 4000 chars
//     (Tools.capResult, full text offloaded).
//   * Incremental merge persistence by message id (a mid-run
//     rename/delete/import is never overwritten by our stale
//     copy): forced save after the user message, each assistant
//     step and each step end; per-tool-result saves debounced.
//   * Incomplete streams (streamComplete=false) keep their
//     partial text labelled and never execute tool calls.
//   * 边说边干 (trial, after walidboulanouar/freefall): a tool
//     call whose arguments finish streaming mid-reply starts
//     executing immediately (shell_execute / file_read /
//     memory_get only — write-side tools and ask_user still wait
//     for the complete response), overlapping the rest of the
//     stream. The step loop then reuses that execution instead
//     of running the call twice; repeat-guard verdicts are taken
//     at early-start time so counts never double.
//   * run() returns Bool when busy; enqueue() queues prompts.
//     runningSessionId isolates streaming/stop per session.
//

import Foundation
import Combine

@MainActor
final class AgentEngine: ObservableObject {

    static let shared = AgentEngine()

    @Published var isRunning: Bool = false
    /// Session currently running (UUID form for UI isolation:
    /// streaming/stop only apply to this session's view). Nil when
    /// idle, or when the running session id is not a UUID (legacy /
    /// imported ids) — use `runningSessionKey` for exact matching.
    @Published var runningSessionId: UUID? = nil
    @Published var runningSessionKey: String? = nil
    @Published var streamingText: String = ""
    @Published var currentToolTitle: String? = nil
    /// Prompts waiting behind the running turn (enqueue interface).
    @Published var queuedPromptCount: Int = 0
    /// Last persistence failure, surfaced for UI; nil = healthy.
    @Published var lastPersistError: String? = nil

    // Guardrail constants.
    nonisolated static let maxSteps = 50
    nonisolated static let wrapWarnStep = 42
    nonisolated static let maxToolCallsPerStep = 8
    nonisolated static let turnTokenHardBudget = 150_000
    nonisolated static let historyTokenBudget = 48_000   // est. tokens, chars/2
    nonisolated static let repeatLimit = 3               // 4th identical call blocked
    nonisolated static let familyLimit = 2               // 3rd same-family call blocked
    nonisolated static let blockForceFinishLimit = 3     // total blocks -> wrap up
    nonisolated static let inlineImageTotalCapBytes = 8 * 1024 * 1024

    private var runTask: Task<Void, Never>?
    private var stopRequested = false

    private struct QueuedPrompt {
        var sessionId: String
        var userText: String
        var attachments: [AttachmentRef]
        var images: [Data]
        var quoteText: String?
        var quoteRole: String?
    }
    private var promptQueue: [QueuedPrompt] = []
    static let maxQueuedPrompts = 20

    /// 边说边干 executions started mid-stream for the current
    /// step, keyed by name + normalised arguments (ids are not
    /// stable early: some gateways send them late or not at all,
    /// and sanitisation may suffix duplicates). Identical calls
    /// queue FIFO so each final call pops at most one early run.
    /// MainActor-only access (engine + callbacks are @MainActor).
    private final class EarlyToolBox {
        struct Entry {
            var task: Task<ToolOutcome, Never>
            var started: Date
            var verdict: RepeatGuard.Verdict
        }
        private var queues: [String: [Entry]] = [:]
        private(set) var startedCount = 0

        static func key(name: String, argumentsJSON: String) -> String {
            name + "\u{1}"
                + LLMTransport.normalizedArgumentsJSON(argumentsJSON)
        }
        func enqueue(_ entry: Entry, name: String, argumentsJSON: String) {
            queues[Self.key(name: name, argumentsJSON: argumentsJSON),
                   default: []].append(entry)
            startedCount += 1
        }
        func pop(name: String, argumentsJSON: String) -> Entry? {
            let key = Self.key(name: name, argumentsJSON: argumentsJSON)
            guard var queue = queues[key], !queue.isEmpty else { return nil }
            let entry = queue.removeFirst()
            queues[key] = queue.isEmpty ? nil : queue
            return entry
        }
        func cancelAll() {
            for queue in queues.values {
                for entry in queue { entry.task.cancel() }
            }
            queues = [:]
        }
    }
    /// The running step's early box, so stop() can cancel
    /// mid-stream executions (they are unstructured tasks and
    /// would otherwise outlive the turn's cancellation).
    private var activeEarlyBox: EarlyToolBox? = nil

    // Streaming publish throttle: deltas accumulate in the buffer;
    // the @Published string updates at most every 80ms so a long
    // reply is not O(n^2) republishing/re-rendering.
    private var streamingBuffer = ""
    private var lastStreamPublish = Date.distantPast

    // Per-turn persistence merge state (see persist()): the message
    // ids/title as loaded, so a rename/delete/import that lands
    // mid-run is merged instead of being overwritten by our copy.
    private var persistBaseMessageIds: Set<String> = []
    /// Base ids plus everything adopted from the store on later
    /// persists (e.g. imported messages): only ids outside this
    /// set (or our own written ids) are this turn's delta.
    private var persistKnownMessageIds: Set<String> = []
    private var persistBaseTitle: String = ""
    private var persistBaseExisted = false
    private var persistWrittenMessageIds: Set<String> = []
    private var persistSessionDeleted = false
    /// Reaction each message carried at the last persist sync,
    /// by id. Key presence = baseline known (value may be nil),
    /// so persist() can tell a mid-run clear (store nil differs
    /// from a baseline emoji) from untouched (store == baseline).
    private var persistBaseReactions: [String: String?] = [:]

    init() {}

    // MARK: - Public API (CONTRACT)

    /// Run one turn now. Returns false (prompt NOT accepted) when
    /// another turn is running — callers must not silently lose the
    /// prompt: use `enqueue` to queue it instead.
    @discardableResult
    func run(sessionId: String, userText: String,
             attachments: [AttachmentRef], images: [Data],
             quoteText: String? = nil, quoteRole: String? = nil) async -> Bool {
        guard claimSlot(sessionId: sessionId) else { return false }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(sessionId: sessionId, userText: userText,
                               attachments: attachments, images: images,
                               quoteText: quoteText, quoteRole: quoteRole)
        }
        runTask = task
        await task.value
        finishSlotAndDrain()
        return true
    }

    /// Queue a prompt behind the running turn (runs immediately
    /// when idle). Returns false only when the queue is full.
    @discardableResult
    func enqueue(sessionId: String, userText: String,
                 attachments: [AttachmentRef], images: [Data],
                 quoteText: String? = nil, quoteRole: String? = nil) -> Bool {
        guard promptQueue.count < Self.maxQueuedPrompts else { return false }
        promptQueue.append(QueuedPrompt(
            sessionId: sessionId, userText: userText,
            attachments: attachments, images: images,
            quoteText: quoteText, quoteRole: quoteRole))
        queuedPromptCount = promptQueue.count
        if !isRunning {
            drainQueue()
        }
        return true
    }

    /// Drop queued (not yet running) prompts for one session.
    func cancelQueued(sessionId: String) {
        promptQueue.removeAll { $0.sessionId == sessionId }
        queuedPromptCount = promptQueue.count
    }

    func isRunning(sessionId: String) -> Bool {
        isRunning && runningSessionKey == sessionId
    }

    /// Stop the running turn. With a sessionId, only stops when
    /// that session is the one running (a stop button in another
    /// session's view must not kill this turn), and drops that
    /// session's queued prompts. Without one, stops whatever runs
    /// (legacy call sites).
    func stop(sessionId: String? = nil) {
        if let sessionId {
            cancelQueued(sessionId: sessionId)
            guard runningSessionKey == sessionId else { return }
        } else {
            // Legacy stop-all: queued prompts must not spring to
            // life the moment the stopped turn releases the slot.
            promptQueue.removeAll()
            queuedPromptCount = 0
        }
        stopRequested = true
        activeEarlyBox?.cancelAll()
        runTask?.cancel()
    }

    private func claimSlot(sessionId: String) -> Bool {
        guard !isRunning else { return false }
        // FIFO: a queued prompt owns the next slot; never jump it.
        guard promptQueue.isEmpty else {
            drainQueue()
            return false
        }
        isRunning = true
        runningSessionKey = sessionId
        runningSessionId = UUID(uuidString: sessionId)
        stopRequested = false
        streamingBuffer = ""
        streamingText = ""
        currentToolTitle = nil
        return true
    }

    /// Release the slot, or hand it straight to the next queued
    /// prompt (slot stays claimed so a fresh run() cannot jump the
    /// queue).
    private func finishSlotAndDrain() {
        runTask = nil
        streamingBuffer = ""
        streamingText = ""
        currentToolTitle = nil
        if promptQueue.isEmpty {
            isRunning = false
            runningSessionKey = nil
            runningSessionId = nil
            return
        }
        drainQueue()
    }

    private func drainQueue() {
        guard !promptQueue.isEmpty else {
            isRunning = false
            runningSessionKey = nil
            runningSessionId = nil
            return
        }
        let next = promptQueue.removeFirst()
        queuedPromptCount = promptQueue.count
        // Claim (or re-claim for the next session) without going
        // through run()'s busy check.
        isRunning = true
        runningSessionKey = next.sessionId
        runningSessionId = UUID(uuidString: next.sessionId)
        stopRequested = false
        streamingBuffer = ""
        streamingText = ""
        currentToolTitle = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(sessionId: next.sessionId,
                               userText: next.userText,
                               attachments: next.attachments,
                               images: next.images,
                               quoteText: next.quoteText,
                               quoteRole: next.quoteRole)
            self.finishSlotAndDrain()
        }
        runTask = task
    }

    /// Append one streamed delta; publish throttled.
    private func appendStreamingDelta(_ delta: String) {
        streamingBuffer += delta
        let now = Date()
        // Publishing copies the whole buffer; widen the interval
        // as it grows so a very long reply stays near-linear.
        let interval = streamingBuffer.count > 30_000 ? 0.3 : 0.08
        if now.timeIntervalSince(lastStreamPublish) >= interval {
            lastStreamPublish = now
            streamingText = streamingBuffer
        }
    }

    private func resetStreaming() {
        streamingBuffer = ""
        streamingText = ""
        lastStreamPublish = .distantPast
    }

    // MARK: - Turn execution

    private func execute(sessionId: String, userText: String,
                         attachments: [AttachmentRef], images: [Data],
                         quoteText: String? = nil,
                         quoteRole: String? = nil) async {
        let store = EngineStore.shared
        let loaded = store.session(id: sessionId)
        var session = loaded ?? EngineSession(
            id: sessionId, title: "新对话",
            createdAt: EngineSession.nowMs(),
            updatedAt: EngineSession.nowMs(), messages: [])
        // Merge baseline for persist(): what the store held when
        // the turn started.
        persistBaseMessageIds = Set(session.messages.map { $0.id })
        persistKnownMessageIds = persistBaseMessageIds
        persistBaseTitle = session.title
        persistBaseExisted = loaded != nil
        persistWrittenMessageIds = []
        persistSessionDeleted = false
        snapshotPersistReactions(session.messages)

        // Inline images: enforce the total cap here too (the attach
        // UI caps at 8MB; never trust a single layer with base64).
        // An over-cap image is skipped (marked 未内联 in the note),
        // not a hard break — a later smaller image can still ride.
        var inlineImages: [Data] = []
        var inlineFlags: [Bool] = []
        var inlineBytes = 0
        for image in images {
            if inlineBytes + image.count > Self.inlineImageTotalCapBytes {
                inlineFlags.append(false)
                continue
            }
            inlineImages.append(image)
            inlineFlags.append(true)
            inlineBytes += image.count
        }

        // Persist the user message first (incremental save #1).
        let userMessage = EngineMessage(
            id: UUID().uuidString, role: "user", text: userText,
            toolCalls: [], toolCallId: nil, toolName: nil,
            createdAt: EngineSession.nowMs(), attachments: attachments,
            quoteText: quoteText, quoteRole: quoteRole)
        session.messages.append(userMessage)
        if session.title.isEmpty || session.title == "新对话" {
            let seed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !seed.isEmpty { session.title = String(seed.prefix(24)) }
        }
        persist(&session, force: true)

        guard let provider = store.activeProvider() else {
            finishWithAssistant(&session,
                                text: "还没有配置模型服务商，请先在设置里添加一个（接口地址、模型、API Key）。")
            return
        }
        let apiKey = EngineKeychain.get(providerId: provider.id) ?? ""
        guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else {
            finishWithAssistant(&session,
                                text: "「\(provider.name)」还没有填写 API Key，请先在设置里配置。")
            return
        }

        let system = AgentPrompt.build()
        // The history budget must leave room for what every request
        // also carries: system prompt, tool schemas, and this
        // turn's (possibly very long) user message + images.
        let schemaTokens = Self.estimateTokens(tools: AgentTools.all)
        let userWireText = Self.quotePrefix(quoteText: quoteText,
                                            quoteRole: quoteRole) + userText
        let overheadTokens = Self.estimateTokens(system) + schemaTokens
            + Self.estimateTokens(userWireText)
            + inlineImages.count * 1500
        var historyBudget = max(2_000,
                                Self.historyTokenBudget - overheadTokens)
        var historyWire = Self.buildHistoryWire(
            from: session.messages.filter { $0.id != userMessage.id },
            budgetTokens: historyBudget)
        // Attachment note wording matches the wire exactly: first
        // `inlineImages.count` image attachments are inline, the
        // rest are marked 未内联 (over the 8MB cap).
        func userNote(stripped: Bool) -> String {
            AgentPrompt.attachmentNote(
                attachments, vision: !inlineImages.isEmpty,
                inlinedImageFlags: inlineFlags,
                stripped: stripped)
        }
        var turnWire: [WireMessage] = [WireMessage(
            role: "user",
            text: userWireText + userNote(stripped: false),
            images: inlineImages)]
        var imagesStripped = inlineImages.isEmpty
        func stripImagesFromWire() {
            guard !imagesStripped else { return }
            imagesStripped = true
            for index in turnWire.indices { turnWire[index].images = [] }
            // Rewrite the note so it no longer claims the images
            // are visible on later steps.
            if !turnWire.isEmpty {
                turnWire[0].text = userWireText + userNote(stripped: true)
            }
        }

        let guardState = RepeatGuard()
        var usageTotal = 0
        var blockTotal = 0
        var forceFinishReason: String? = nil   // budget | blocks | steps
        var wrapWarned = false
        var emptyRetries = 0
        var firstResponseDone = false
        var turnUsedCallIds = Set<String>()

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
            // 边说边干 box lives per step, outside the halving
            // loop: if a retry re-emits the same call, the final
            // loop pops the already-started run instead of
            // executing the side effect twice.
            let earlyBox = EarlyToolBox()
            activeEarlyBox = earlyBox
            var result: TransportResult? = nil
            var halvings = 0
            // Failed attempts (transport retries, context halvings)
            // still cost tokens; fold them into the turn budget and
            // usage instead of leaking them.
            let failedUsage = FailedUsageBox()
            while result == nil {
                let requestMessages = historyWire + turnWire
                let estimatedPrompt = Self.estimateTokens(system)
                    + (noTools ? 0 : schemaTokens)
                    + requestMessages.reduce(0) {
                        $0 + Self.estimateTokens($1)
                    }
                do {
                    let response = try await LLMTransport.request(
                        provider: provider, apiKey: apiKey, system: system,
                        messages: requestMessages,
                        tools: noTools ? [] : AgentTools.all,
                        estimatedPromptTokens: estimatedPrompt,
                        onFailedAttempt: { prompt, completion, countInStore in
                            failedUsage.add(prompt: prompt,
                                            completion: completion,
                                            countInStore: countInStore)
                        },
                        onText: { [weak self] delta in
                            self?.appendStreamingDelta(delta)
                        },
                        onToolCallReady: { [weak self] call in
                            // Wrap-up steps must not execute tools,
                            // early or otherwise.
                            guard !noTools else { return }
                            self?.startEarlyTool(call, box: earlyBox,
                                                 guardState: guardState)
                        })
                    result = response
                } catch is CancellationError {
                    usageTotal += failedUsage.foldIntoStore(
                        store: store, model: provider.model)
                    finishStopped(&session)
                    return
                } catch let error as TransportError {
                    if case .contextTooLong = error, halvings < 3 {
                        // The rejected request counts toward the turn
                        // budget (not store usage: context rejections
                        // are not billed) so halving cannot loop
                        // for free.
                        failedUsage.add(prompt: estimatedPrompt,
                                        completion: 0, countInStore: false)
                        halvings += 1
                        historyBudget = max(1_000, historyBudget / 2)
                        let hadImages = turnWire.contains {
                            !$0.images.isEmpty
                        }
                        let shrunk = Self.shrinkForContext(
                            historyWire: &historyWire, turnWire: &turnWire,
                            budgetTokens: historyBudget)
                        if hadImages { stripImagesFromWire() }
                        store.log("上下文超限，历史预算减半至约 \(historyBudget) token 重试（第 \(halvings) 次）")
                        if shrunk { continue }
                    }
                    usageTotal += failedUsage.foldIntoStore(
                        store: store, model: provider.model)
                    finishWithAssistant(&session, text: "出错：\(error.localizedDescription)")
                    return
                } catch {
                    usageTotal += failedUsage.foldIntoStore(
                        store: store, model: provider.model)
                    finishWithAssistant(&session, text: "出错：\(error.localizedDescription)")
                    return
                }
            }
            guard var response = result else { return }
            usageTotal += failedUsage.foldIntoStore(
                store: store, model: provider.model)

            // Entry normalisation: empty/duplicate ids, malformed
            // arguments JSON — cleaned once here so storage, wire
            // and execution all see the same safe calls.
            response.toolCalls = LLMTransport.sanitizedToolCalls(
                response.toolCalls, usedIds: &turnUsedCallIds)

            // Vision images are stripped after the first response:
            // later steps (and later turns) never resend base64,
            // and the attachment note is rewritten to match.
            if !firstResponseDone {
                firstResponseDone = true
                stripImagesFromWire()
            }

            // ---- usage accounting. Reported usage already includes
            // system/schema/user text; only the missing side is
            // estimated (estimating both sides on top of a partial
            // report would double-count).
            var promptTokens = max(0, response.promptTokens)
            var completionTokens = max(0, response.completionTokens)
            if promptTokens == 0 {
                promptTokens = Self.estimateTokens(system)
                    + (noTools ? 0 : schemaTokens)
                    + (historyWire + turnWire).reduce(0) {
                        $0 + Self.estimateTokens($1)
                    }
            }
            if completionTokens == 0
                && (!response.text.isEmpty || !response.toolCalls.isEmpty
                    || !response.reasoningContent.isEmpty) {
                completionTokens = Self.estimateTokens(response.text)
                    + Self.estimateTokens(response.reasoningContent)
                    + response.toolCalls.reduce(0) {
                        $0 + Self.estimateTokens($1.name)
                            + Self.estimateTokens($1.argumentsJSON)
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

            // ---- incomplete stream: partial text is kept and
            // labelled, tool calls are NEVER executed (their
            // arguments may be truncated mid-JSON).
            if !response.streamComplete {
                var text = response.text
                if text.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty {
                    text = "（流式输出中断，未收到完整回复。需要继续就发「继续」。）"
                } else if !text.contains("流式输出中断") {
                    text += "\n\n[流式输出中断，回复未完成，工具未执行。需要继续就发「继续」。]"
                }
                if earlyBox.startedCount > 0 {
                    // Honesty over the old invariant: 边说边干 may
                    // already have run (or be running) a tool from
                    // this cut stream. Cancel what is unfinished;
                    // a finished side effect cannot be undone and
                    // its result is not fed back this turn.
                    earlyBox.cancelAll()
                    text += "\n\n[注：边说边干已提前启动 \(earlyBox.startedCount) 个工具，未完成的已请求取消；已完成的副作用无法撤销，结果未喂回模型。]"
                }
                finishWithAssistant(&session, text: text)
                return
            }
            // Any real content resets the empty-reply retry, so a
            // later step that comes back empty gets its own retry.
            if !response.text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
                || !response.toolCalls.isEmpty {
                emptyRetries = 0
            }

            // ---- finishReason checks
            let reason = response.finishReason.lowercased()
            let truncated = reason == "length" || reason == "max_tokens"
            if reason == "content_filter" || reason == "refusal" {
                var text = response.text.isEmpty
                    ? "模型拒绝了这次请求（finishReason: \(response.finishReason)），没有生成内容。"
                    : response.text + "\n\n[输出被内容策略中断]"
                if earlyBox.startedCount > 0 {
                    earlyBox.cancelAll()
                    text += "\n\n[注：边说边干已提前启动 \(earlyBox.startedCount) 个工具，未完成的已请求取消；已完成的副作用无法撤销，结果未喂回模型。]"
                }
                finishWithAssistant(&session, text: text)
                return
            }
            if truncated && !response.toolCalls.isEmpty {
                // Truncated tool arguments must never execute —
                // except a 边说边干 call whose arguments had
                // already closed before the cut; that one may
                // have run, so say so instead of claiming none did.
                var text = (response.text.isEmpty ? "" : response.text + "\n\n")
                    + "[输出达到长度上限，工具调用参数被截断，未执行。需要继续就发「继续」。]"
                if earlyBox.startedCount > 0 {
                    earlyBox.cancelAll()
                    text += "\n\n[注：边说边干已提前启动 \(earlyBox.startedCount) 个参数完整的工具，未完成的已请求取消；已完成的副作用无法撤销，结果未喂回模型。]"
                }
                finishWithAssistant(&session, text: text)
                return
            }
            if response.toolCalls.isEmpty {
                if response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if emptyRetries < 1 && step < Self.maxSteps - 1 {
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
            let callTitles = response.toolCalls.map {
                AgentTools.title(of: $0)
            }
            let records = response.toolCalls.enumerated().map { index, call in
                ToolCallRecord(
                    id: call.id, name: call.name,
                    title: callTitles[index],
                    argumentsJSON: Self.stubLargeArguments(call.argumentsJSON),
                    resultPreview: nil, durationMs: nil, status: "running",
                    thoughtSignature: call.thoughtSignature.isEmpty
                        ? nil : call.thoughtSignature)
            }
            session.messages.append(EngineMessage(
                id: assistantMessageId, role: "assistant", text: response.text,
                toolCalls: records, toolCallId: nil, toolName: nil,
                createdAt: EngineSession.nowMs(), attachments: []))
            var assistantWire = WireMessage(
                role: "assistant", text: response.text,
                toolCalls: response.toolCalls)
            // Thinking models require reasoning echoed back on the
            // next request of a tool-call turn.
            assistantWire.reasoningContent = response.reasoningContent
            assistantWire.reasoningSignature = response.reasoningSignature
            turnWire.append(assistantWire)
            persist(&session, force: true)
            resetStreaming()

            if budgetJustCrossed {
                // Hard budget: crossing it means NO further tool
                // execution, including this response's calls. Stub
                // them all and force the no-tools wrap-up next step.
                for call in response.toolCalls {
                    if let early = earlyBox.pop(
                        name: call.name, argumentsJSON: call.argumentsJSON),
                       !early.verdict.blocked {
                        // 边说边干 already ran it before the budget
                        // verdict was knowable; feed the real
                        // result back rather than a false 未执行 stub.
                        let outcome = await early.task.value
                        appendToolResult(
                            &session, turnWire: &turnWire,
                            assistantMessageId: assistantMessageId,
                            call: call,
                            text: AgentTools.capResult(outcome.text)
                                + "\n[边说边干提前执行，本轮 token 已达硬预算上限]",
                            status: outcome.isError ? "error" : "done",
                            durationMs: Int(Date().timeIntervalSince(early.started) * 1000),
                            imagePaths: outcome.imagePaths)
                    } else {
                        appendToolResult(&session, turnWire: &turnWire,
                                         assistantMessageId: assistantMessageId,
                                         call: call,
                                         text: "（本轮 token 已达硬预算上限 \(Self.turnTokenHardBudget)，未执行）",
                                         status: "blocked", durationMs: 0)
                    }
                }
                turnWire.append(WireMessage(
                    role: "user", text: Self.forceFinishReminder("budget")))
                persist(&session, force: true)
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
                let title = callTitles[index]
                // 边说边干: if this call already started mid-stream,
                // its guard verdict was taken then — checking again
                // would double-count it toward the repeat limits.
                let early = earlyBox.pop(name: call.name,
                                         argumentsJSON: call.argumentsJSON)
                let verdict = early?.verdict ?? guardState.check(
                    name: call.name, argumentsJSON: call.argumentsJSON)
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
                let started = early?.started ?? Date()
                let outcome: ToolOutcome
                if let early {
                    // Already running (or done) since mid-stream:
                    // await that run, never execute twice.
                    outcome = await early.task.value
                } else {
                    outcome = await Self.executeWithWatchdog(
                        name: call.name, argumentsJSON: call.argumentsJSON)
                }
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
                // Overflow is stubbed but does NOT count toward the
                // repeat-block force-finish limit: emitting too
                // many calls in one step is a formatting excess,
                // not a stuck loop (the step cap still bounds it).
                // Exception: a call 边说边干 already started (early
                // completion order can differ from final order)
                // feeds its real result back instead of a false
                // 未执行 stub.
                if let early = earlyBox.pop(
                    name: call.name, argumentsJSON: call.argumentsJSON),
                   !early.verdict.blocked {
                    let outcome = await early.task.value
                    appendToolResult(
                        &session, turnWire: &turnWire,
                        assistantMessageId: assistantMessageId,
                        call: call,
                        text: AgentTools.capResult(outcome.text)
                            + "\n[边说边干提前执行，超出单步上限]",
                        status: outcome.isError ? "error" : "done",
                        durationMs: Int(Date().timeIntervalSince(early.started) * 1000),
                        imagePaths: outcome.imagePaths)
                } else {
                    appendToolResult(&session, turnWire: &turnWire,
                                     assistantMessageId: assistantMessageId,
                                     call: call,
                                     text: "已拦截：单步工具调用超过 \(Self.maxToolCallsPerStep) 个，本次未执行。请分步调用。",
                                     status: "blocked", durationMs: 0)
                }
            }
            // Step end: force the debounced per-result saves to disk.
            persist(&session, force: true)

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

    /// 边说边干 entry point: Transport hands over a tool call the
    /// moment its arguments finish streaming. Trial scope is
    /// deliberately narrow — shell_execute (the long pole worth
    /// overlapping) plus the two read-only tools. Write-side
    /// tools (file_write / memory_write / schedule_task /
    /// browser_use) and ask_user keep waiting for the complete
    /// response, so finishReason / budget / truncation verdicts
    /// still gate their side effects. The repeat guard is checked
    /// here, once; a blocked call is queued as an already-decided
    /// entry so the step loop reports it without re-checking.
    private func startEarlyTool(_ call: WireToolCall,
                                box: EarlyToolBox,
                                guardState: RepeatGuard) {
        guard !stopRequested,
              box.startedCount < Self.maxToolCallsPerStep else { return }
        let name = call.name.trimmingCharacters(in: .whitespaces)
        guard ["shell_execute", "file_read", "memory_get"].contains(name)
        else { return }
        let verdict = guardState.check(name: name,
                                       argumentsJSON: call.argumentsJSON)
        let title = AgentTools.title(of: call)
        if verdict.blocked {
            box.enqueue(EarlyToolBox.Entry(
                task: Task { ToolOutcome(text: verdict.blockMessage,
                                         isError: true) },
                started: Date(), verdict: verdict),
                name: name, argumentsJSON: call.argumentsJSON)
            return
        }
        currentToolTitle = title
        let argumentsJSON = call.argumentsJSON
        let task = Task { @MainActor [weak self] in
            let outcome = await Self.executeWithWatchdog(
                name: name, argumentsJSON: argumentsJSON)
            if self?.currentToolTitle == title {
                self?.currentToolTitle = nil
            }
            return outcome
        }
        box.enqueue(EarlyToolBox.Entry(task: task, started: Date(),
                                       verdict: verdict),
                    name: name, argumentsJSON: argumentsJSON)
    }

    /// Run one tool with an upper bound on the wait. A hung tool
    /// must not wedge isRunning forever: on watchdog expiry the
    /// wait is abandoned (cancelling the tool task; a sandbox
    /// command already queued may still run, result discarded)
    /// and an error result is fed back instead. A real race (not a
    /// task group, whose scope exit would wait for the hung child).
    @MainActor
    static func executeWithWatchdog(name: String,
                                    argumentsJSON: String) async -> ToolOutcome {
        let limit = AgentTools.watchdogSeconds(
            name: name, argumentsJSON: argumentsJSON)
        let race = ToolRaceBox()
        let toolTask = Task { @MainActor in
            // v2 engine merge: dispatch through ToolEngine gates
            // (sandbox-touching tools serial, others max-4); the
            // watchdog race below is unchanged.
            let outcome = await ToolEngine.shared.executeRealTool(
                name: name, argumentsJSON: argumentsJSON)
            race.resume(outcome)
        }
        let watchdogTask = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled else { return }
            race.resume(ToolOutcome(
                text: "工具 \(name) 超过 \(Int(limit)) 秒未返回，已放弃等待并请求取消（沙盒命令会被终止，结果已丢弃）。请换方法或缩小任务重试。",
                isError: true))
        }
        // Stop must abandon the wait immediately, not at watchdog
        // expiry: parent cancellation resumes the race and cancels
        // the tool task (shell waiters resume via their own
        // cancellation handler, which cancels the sandbox job).
        let outcome = await withTaskCancellationHandler {
            await race.wait()
        } onCancel: {
            toolTask.cancel()
            race.resume(ToolOutcome(
                text: "（已停止，沙盒命令已请求取消，结果已丢弃）",
                isError: true))
        }
        toolTask.cancel()
        watchdogTask.cancel()
        return outcome
    }

    /// Resume-once race between a tool task and its watchdog.
    private final class ToolRaceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ToolOutcome, Never>?
        private var pending: ToolOutcome?
        private var resumed = false

        func wait() async -> ToolOutcome {
            await withCheckedContinuation { continuation in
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

    /// Merge-incremental persistence. Our in-memory copy is stale
    /// the moment the user renames/deletes/imports mid-run, so we
    /// never upsert it wholesale:
    /// - session deleted (or import replaced it away) mid-run:
    ///   do not resurrect it; the turn finishes unpersisted.
    /// - title renamed mid-run: current title wins.
    /// - messages deleted mid-run stay deleted (base messages and
    ///   previously-written delta messages alike); messages added
    ///   by an import are preserved; only this turn's new/updated
    ///   messages are applied, by id.
    /// `force` writes immediately (step end / turn end) and its
    /// real result is awaited via saveAsync(); the per-tool-
    /// result saves are debounced through the store.
    private func persist(_ session: inout EngineSession, force: Bool = false) {
        let store = EngineStore.shared
        if persistSessionDeleted { return }
        guard let current = store.session(id: session.id) else {
            if persistBaseExisted || !persistWrittenMessageIds.isEmpty {
                // Existed when the turn started (or we already
                // wrote it) and is now gone: deleted mid-run.
                persistSessionDeleted = true
                return
            }
            // Brand-new session: first write.
            session.updatedAt = EngineSession.nowMs()
            store.upsertSession(session)
            persistWrittenMessageIds = Set(
                session.messages.map { $0.id })
                .subtracting(persistBaseMessageIds)
            if let stored = store.session(id: session.id) {
                session = stored
            }
            persistKnownMessageIds.formUnion(
                session.messages.map { $0.id })
            snapshotPersistReactions(session.messages)
            saveAfterPersist(force: force)
            return
        }
        var merged = current
        // Title: ours only wins when nobody touched it since load
        // (auto-title from the first user message).
        if current.title == persistBaseTitle {
            merged.title = session.title
        }
        var mergedById: [String: Int] = [:]
        for (index, message) in merged.messages.enumerated() {
            mergedById[message.id] = index
        }
        for message in session.messages
        where !persistKnownMessageIds.contains(message.id)
            || persistWrittenMessageIds.contains(message.id) {
            if let index = mergedById[message.id] {
                // Already written once: apply our update (tool
                // record status/preview) but keep user-side fields
                // that may have changed since (reaction). Compare
                // the store reaction against the last-sync
                // baseline: any difference is a user set/change/
                // clear mid-run and wins — including a clear to
                // nil, which a plain nil-check would resurrect
                // from our stale copy. Untouched (store ==
                // baseline) keeps our copy's value.
                var updated = message
                let storeReaction = merged.messages[index].reaction
                if let baseline = persistBaseReactions[message.id] {
                    if storeReaction != baseline {
                        updated.reaction = storeReaction
                    }
                } else if updated.reaction == nil {
                    // No baseline recorded: never clobber a
                    // store-side reaction with our nil.
                    updated.reaction = storeReaction
                }
                merged.messages[index] = updated
            } else if persistWrittenMessageIds.contains(message.id) {
                // We wrote it, then it was deleted mid-run: the
                // deletion wins, do not resurrect.
                continue
            } else {
                mergedById[message.id] = merged.messages.count
                merged.messages.append(message)
                persistWrittenMessageIds.insert(message.id)
            }
        }
        merged.updatedAt = EngineSession.nowMs()
        store.upsertSession(merged)
        if let stored = store.session(id: session.id) {
            session = stored
        } else {
            session = merged
        }
        persistKnownMessageIds.formUnion(session.messages.map { $0.id })
        persistKnownMessageIds.formUnion(persistWrittenMessageIds)
        snapshotPersistReactions(session.messages)
        saveAfterPersist(force: force)
    }

    /// Record the reactions as of this sync as the merge
    /// baseline. updateValue (not subscript assignment) so a
    /// nil reaction is stored as a known baseline instead of
    /// removing the key.
    private func snapshotPersistReactions(_ messages: [EngineMessage]) {
        persistBaseReactions = [:]
        for message in messages {
            persistBaseReactions.updateValue(
                message.reaction, forKey: message.id)
        }
    }

    private func saveAfterPersist(force: Bool) {
        let store = EngineStore.shared
        if force {
            // save(force:) only reports acceptance — the write
            // lands async on the store's serial writer queue, so
            // reading lastSaveError here would read the PREVIOUS
            // write's result (false success / stale failure).
            // saveAsync() awaits this write's real result; writes
            // complete in enqueue order, so the last persist's
            // result is the one that sticks. (The store already
            // logs write failures itself; no duplicate log here.)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if await store.saveAsync() {
                    self.lastPersistError = nil
                } else {
                    self.lastPersistError = store.lastSaveError
                        ?? "保存失败（未知错误）"
                }
            }
        } else {
            // upsertSession already scheduled the store's debounced
            // save; mirror any failure it reported.
            if let error = store.lastSaveError {
                lastPersistError = error
            }
        }
    }

    private func finishWithAssistant(_ session: inout EngineSession, text: String) {
        session.messages.append(EngineMessage(
            id: UUID().uuidString, role: "assistant", text: text,
            toolCalls: [], toolCallId: nil, toolName: nil,
            createdAt: EngineSession.nowMs(), attachments: []))
        persist(&session, force: true)
    }

    private func finishStopped(_ session: inout EngineSession) {
        // Keep whatever partial text had streamed, labelled, rather
        // than discarding the user's half-answer on stop.
        let partial = streamingBuffer.isEmpty
            ? streamingText : streamingBuffer
        if !partial.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty {
            session.messages.append(EngineMessage(
                id: UUID().uuidString, role: "assistant",
                text: partial + "\n\n[已停止，回复未完成，工具未执行]",
                toolCalls: [], toolCallId: nil, toolName: nil,
                createdAt: EngineSession.nowMs(), attachments: []))
        }
        resetStreaming()
        session.messages.append(EngineMessage(
            id: UUID().uuidString, role: "system-note",
            text: "已停止。如有沙盒命令在跑，已请求取消（排队的不会再跑，运行中的会被终止），结果不会再喂给模型。",
            toolCalls: [], toolCallId: nil, toolName: nil,
            createdAt: EngineSession.nowMs(), attachments: []))
        persist(&session, force: true)
    }

    /// Append one tool result to the persisted session AND the wire,
    /// update its ToolCallRecord, stub the wire copy of its (possibly
    /// huge) arguments. Persistence is debounced here; the step
    /// end forces it to disk.
    private func appendToolResult(_ session: inout EngineSession,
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
        // Paths arrive canonicalised from Tools; dedupe + real
        // size here too so the attachment chip never shows a
        // duplicate or a bogus "0 B".
        var seenImagePaths = Set<String>()
        let imageRefs = imagePaths.compactMap { path -> AttachmentRef? in
            guard seenImagePaths.insert(path).inserted else { return nil }
            var sizeBytes = 0
            if let host = ISHOffload.hostPath(forGuestPath: path),
               let attrs = try? FileManager.default
                   .attributesOfItem(atPath: host),
               let size = attrs[.size] as? NSNumber {
                sizeBytes = size.intValue
            }
            return AttachmentRef(
                name: (path as NSString).lastPathComponent,
                guestPath: path, sizeBytes: sizeBytes, kind: "image")
        }
        session.messages.append(EngineMessage(
            id: UUID().uuidString, role: "tool", text: text,
            toolCalls: [], toolCallId: call.id, toolName: call.name,
            createdAt: EngineSession.nowMs(), attachments: imageRefs))
        turnWire.append(WireMessage(role: "tool", text: text,
                                    toolCallId: call.id, toolName: call.name))
        // Large-argument placeholder: the executed call's arguments
        // (e.g. file_write content) are never resent to the model.
        // Ids are unique per turn and the owning assistant message
        // is the most recent one: search backwards and stop at the
        // match instead of re-stubbing every earlier call per result.
        stubSearch: for index in turnWire.indices.reversed()
        where turnWire[index].role == "assistant" {
            for callIndex in turnWire[index].toolCalls.indices
            where turnWire[index].toolCalls[callIndex].id == call.id {
                turnWire[index].toolCalls[callIndex].argumentsJSON =
                    Self.stubLargeArguments(turnWire[index].toolCalls[callIndex].argumentsJSON)
                break stubSearch
            }
        }
        persist(&session)
    }

    // MARK: - Token estimation (CJK-weighted)

    /// Rough token estimate: CJK/kana/hangul characters cost ~1
    /// token each (chars/2 badly undercounted Chinese), other
    /// characters ~0.3 (ASCII averages ~3-4 chars/token, JSON
    /// punctuation denser). Empty text estimates 0.
    static func estimateTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var weighted = 0.0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF,   // CJK
                 0x3040...0x30FF,                    // kana
                 0xAC00...0xD7AF,                    // hangul
                 0xF900...0xFAFF:                    // CJK compat
                weighted += 1.0
            default:
                weighted += 0.3
            }
        }
        return max(1, Int(weighted.rounded()))
    }

    static func estimateTokens(_ message: WireMessage) -> Int {
        var total = estimateTokens(message.text)
            + estimateTokens(message.reasoningContent)
        for call in message.toolCalls {
            total += estimateTokens(call.name)
                + estimateTokens(call.argumentsJSON)
                + estimateTokens(call.thoughtSignature)
        }
        total += message.images.count * 1500
        return total
    }

    /// Tool definitions ride every request; their schemas are part
    /// of the prompt budget, not free.
    static func estimateTokens(tools: [ToolDef]) -> Int {
        tools.reduce(0) {
            $0 + estimateTokens($1.name)
                + estimateTokens($1.description)
                + estimateTokens($1.schemaJSON)
        }
    }

    // MARK: - Large-argument stubbing

    /// Placeholder for large tool arguments, in storage and in the
    /// wire after execution. Structure (and tool_title/path) is
    /// preserved; long string values are clipped with a note.
    static func stubLargeArguments(_ argumentsJSON: String) -> String {
        // Invalid arguments never ride the wire/storage as-is.
        guard LLMTransport.isValidArgumentsJSON(argumentsJSON) else {
            return "{}"
        }
        guard estimateTokens(argumentsJSON) > 600 else {
            return LLMTransport.normalizedArgumentsJSON(argumentsJSON)
        }
        let args = AgentTools.parseArgs(argumentsJSON)
        guard !args.isEmpty else { return "{}" }
        var stubbed = stubValue(args, depth: 0) as? [String: Any] ?? [:]
        var serialized = serializeJSON(stubbed)
        // Many medium values can still add up: drop the largest
        // remaining values (keeping tool_title/path) until it fits.
        while estimateTokens(serialized) > 600, stubbed.count > 1 {
            let droppable = stubbed.keys.filter {
                $0 != "tool_title" && $0 != "path"
                    && (stubbed[$0] as? String) != "[大参数已省略]"
            }
            if droppable.isEmpty { break }
            guard let largest = droppable.max(by: {
                estimateTokens(serializeJSON(stubbed[$0] ?? ""))
                    < estimateTokens(serializeJSON(stubbed[$1] ?? ""))
            }) else { break }
            stubbed[largest] = "[大参数已省略]"
            serialized = serializeJSON(stubbed)
            // No early break on "all values small": many 220-char
            // values still sum past the cap, and each pass omits
            // one more key, so the loop always makes progress.
        }
        return serialized
    }

    /// Recursive stub: long strings clipped at any depth, long
    /// arrays truncated, deep nesting collapsed — a huge payload
    /// nested inside an object/array cannot slip past the stub.
    private static func stubValue(_ value: Any, depth: Int) -> Any {
        switch value {
        case let string as String:
            if string.count > 400 {
                return String(string.prefix(200))
                    + "…[大参数已省略，原 \(string.count) 字符]"
            }
            return string
        case let dict as [String: Any]:
            if depth >= 4 { return "[深层参数已省略]" }
            return dict.mapValues { stubValue($0, depth: depth + 1) }
        case let array as [Any]:
            if depth >= 4 { return "[深层参数已省略]" }
            let kept = array.prefix(20).map {
                stubValue($0, depth: depth + 1)
            }
            if array.count > 20 {
                return kept + ["[其余 \(array.count - 20) 项已省略]"]
            }
            return kept
        default:
            return value
        }
    }

    private static func serializeJSON(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                withJSONObject: value, options: [.sortedKeys]) else {
            // Scalar fragment (number/bool/string): describe it
            // instead of "{}" so size estimates stay honest.
            if let string = value as? String { return string }
            return String(describing: value)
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

    static func buildHistoryWire(from messages: [EngineMessage],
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
                        message.attachments, vision: false,
                        isHistory: true)))
            case "assistant":
                // sanitize() normalises + stubs arguments once;
                // stubbing here too would parse every payload twice.
                let calls = message.toolCalls.map { record in
                    WireToolCall(
                        id: record.id, name: record.name,
                        argumentsJSON: record.argumentsJSON,
                        thoughtSignature: record.thoughtSignature ?? "")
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
    /// get a placeholder result, malformed calls stripped, empty /
    /// duplicate call ids re-minted (with their tool results
    /// remapped to match), and every arguments payload normalised
    /// so a poisoned history entry cannot break every later turn.
    static func sanitize(_ input: [WireMessage]) -> [WireMessage] {
        var out: [WireMessage] = []
        var pending: [String] = []
        var usedIds = Set<String>()
        // Original id -> queue of re-minted ids awaiting their
        // tool result (duplicate originals consume in order).
        var remap: [String: [String]] = [:]
        func flushPending() {
            for id in pending {
                out.append(WireMessage(role: "tool", text: "（已中断，无结果）",
                                       toolCallId: id))
            }
            pending = []
            remap = [:]
        }
        for message in input {
            if message.role == "tool" {
                guard let originalId = message.toolCallId,
                      !originalId.isEmpty else { continue }
                var effectiveId = originalId
                if var queue = remap[originalId], !queue.isEmpty {
                    effectiveId = queue.removeFirst()
                    remap[originalId] = queue
                }
                guard let index = pending.firstIndex(of: effectiveId) else {
                    continue
                }
                pending.remove(at: index)
                var cleaned = message
                cleaned.toolCallId = effectiveId
                out.append(cleaned)
                continue
            }
            flushPending()
            if message.role == "assistant" && !message.toolCalls.isEmpty {
                var calls: [WireToolCall] = []
                for var call in message.toolCalls {
                    call.name = call.name
                        .trimmingCharacters(in: .whitespaces)
                    guard !call.name.isEmpty else { continue }
                    let originalId = call.id
                        .trimmingCharacters(in: .whitespaces)
                    call.id = originalId
                    if call.id.isEmpty || usedIds.contains(call.id) {
                        call.id = "call_" + UUID().uuidString
                    }
                    usedIds.insert(call.id)
                    if !originalId.isEmpty {
                        // Queue EVERY effective id for this original
                        // in encounter order, original first: tool
                        // results (all carrying the original id)
                        // then pair in order. Queueing only the
                        // re-minted id swapped duplicate results.
                        remap[originalId, default: []].append(call.id)
                    }
                    call.argumentsJSON = stubLargeArguments(
                        call.argumentsJSON)
                    calls.append(call)
                }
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
    /// as a last resort shrink the single largest message by
    /// estimated tokens — text, tool arguments and reasoning all
    /// count, so a giant file_write argument cannot hide from the
    /// truncator the way it did when only text length was compared.
    static func truncate(_ input: [WireMessage], budgetTokens: Int,
                         preserveFirstUserGroup: Bool = false) -> [WireMessage] {
        var wire = input
        // Per-message estimates computed once and maintained
        // incrementally: re-estimating the whole wire per dropped
        // group is O(n^2) character scans on the main actor.
        var estimates = wire.map { estimateTokens($0) }
        var total = estimates.reduce(0, +)
        var dropped = false
        var guardIterations = 0
        while total > budgetTokens {
            guardIterations += 1
            if guardIterations > 500 { break }
            let userIndices = wire.indices.filter { wire[$0].role == "user" }
            if !preserveFirstUserGroup && userIndices.count > 2 {
                // Drop everything before the second user message.
                // (Never for the current turn's wire: that would
                // drop the user's actual request.)
                let cut = userIndices[1]
                total -= estimates[..<cut].reduce(0, +)
                wire.removeFirst(cut)
                estimates.removeFirst(cut)
                dropped = true
                continue
            }
            guard let largest = estimates.indices.max(by: {
                estimates[$0] < estimates[$1]
            }) else { break }
            let before = estimates[largest]
            // Reasoning is the first thing to go.
            if !wire[largest].reasoningContent.isEmpty {
                wire[largest].reasoningContent = ""
                wire[largest].reasoningSignature = ""
            }
            // Stub tool arguments aggressively.
            for callIndex in wire[largest].toolCalls.indices {
                wire[largest].toolCalls[callIndex].argumentsJSON =
                    stubLargeArguments(
                        wire[largest].toolCalls[callIndex].argumentsJSON)
            }
            var shrunk = estimateTokens(wire[largest])
            if shrunk < before {
                total -= before - shrunk
                estimates[largest] = shrunk
                dropped = true
                continue
            }
            // Then halve the text.
            let text = wire[largest].text
            guard text.count > 400 else { break }
            let keep = max(200, text.count / 4)
            wire[largest].text = String(text.prefix(keep))
                + "\n…[历史已截断，原 \(text.count) 字符]…\n"
                + String(text.suffix(keep))
            shrunk = estimateTokens(wire[largest])
            total -= before - shrunk
            estimates[largest] = shrunk
            dropped = true
        }
        if dropped, let firstUser = wire.firstIndex(where: { $0.role == "user" }),
           !wire[firstUser].text.hasPrefix("[上下文已因 token 预算截断]") {
            // Guard the prefix: shrinkForContext re-truncates the
            // same wire per halving, stacking the note each time.
            wire[firstUser].text = "[上下文已因 token 预算截断]\n\n" + wire[firstUser].text
        }
        return wire
    }

    /// Context-too-long recovery: strip images, re-truncate history
    /// to the halved budget, and if there is no history left, stub
    /// this turn's tool results/arguments/reasoning. Returns false
    /// when nothing shrank (the error then surfaces to the user
    /// instead of looping).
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
        for index in turnWire.indices {
            if !turnWire[index].reasoningContent.isEmpty {
                turnWire[index].reasoningContent = ""
                turnWire[index].reasoningSignature = ""
                changed = true
            }
            for callIndex in turnWire[index].toolCalls.indices {
                let stubbed = stubLargeArguments(
                    turnWire[index].toolCalls[callIndex].argumentsJSON)
                if stubbed != turnWire[index].toolCalls[callIndex].argumentsJSON {
                    turnWire[index].toolCalls[callIndex].argumentsJSON = stubbed
                    changed = true
                }
            }
            if turnWire[index].role == "tool"
                && turnWire[index].text.count > 600 {
                let truncated = String(turnWire[index].text.prefix(600))
                    + "\n…[上下文超限，工具结果已截断]…"
                // Already-truncated text truncates to itself;
                // claiming change would retry an identical request.
                if truncated != turnWire[index].text {
                    turnWire[index].text = truncated
                    changed = true
                }
            }
        }
        // Last resort: truncate the turn itself (keeps pairing by
        // cutting at user boundaries / shrinking largest first).
        if !changed {
            let before = turnWire.reduce(0) { $0 + estimateTokens($1) }
            turnWire = truncate(turnWire,
                                budgetTokens: max(1_000, budgetTokens),
                                preserveFirstUserGroup: true)
            let after = turnWire.reduce(0) { $0 + estimateTokens($1) }
            if after < before { changed = true }
        }
        return changed
    }
}

/// Accumulates the token cost of failed attempts (transport
/// retries, context halvings) within one model request, so the
/// turn budget and usage stats do not leak them. `countInStore`
/// separates provider-billed failures from budget-only ones
/// (context rejections are not billed).
@MainActor
final class FailedUsageBox {
    private var budgetPrompt = 0
    private var budgetCompletion = 0
    private var storePrompt = 0
    private var storeCompletion = 0

    func add(prompt: Int, completion: Int, countInStore: Bool) {
        budgetPrompt += max(0, prompt)
        budgetCompletion += max(0, completion)
        if countInStore {
            storePrompt += max(0, prompt)
            storeCompletion += max(0, completion)
        }
    }

    /// Fold into store usage; returns the budget total to add to
    /// the turn's usageTotal. Resets the box.
    func foldIntoStore(store: EngineStore, model: String) -> Int {
        if storePrompt + storeCompletion > 0 {
            store.addUsage(model: model, prompt: storePrompt,
                           completion: storeCompletion)
        }
        let total = budgetPrompt + budgetCompletion
        budgetPrompt = 0; budgetCompletion = 0
        storePrompt = 0; storeCompletion = 0
        return total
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

    /// Identical-call limit per tool. Side-effecting tools get a
    /// much lower ceiling: re-writing the same file / re-saving the
    /// same memory / re-creating the same schedule is never
    /// progress, so the 2nd identical call is already blocked.
    static func repeatLimit(for name: String) -> Int {
        switch name {
        case "file_write", "memory_write", "schedule_task", "ask_user":
            return 1
        case "browser_use":
            return 2
        default:
            return AgentEngine.repeatLimit
        }
    }

    func check(name: String, argumentsJSON: String) -> Verdict {
        let signature = Self.signature(name: name, argumentsJSON: argumentsJSON)
        let count = (signatureCounts[signature] ?? 0) + 1
        signatureCounts[signature] = count
        let limit = Self.repeatLimit(for: name)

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
        if count > limit {
            return Verdict(blocked: true, blockMessage:
                "已拦截：同一工具相同参数本轮已调用 \(count) 次且无进展，本次未执行。不要再原样重试——换方法，或停下来向用户汇报卡在哪。")
        }
        var warnings: [String] = []
        // Limit-1 tools (file_write/memory_write/...) hit count ==
        // limit on their FIRST, legitimate call; warning there
        // appended "下一次将被拦截" noise to every such result.
        if count == limit && limit > 1 {
            warnings.append("[提醒：这已是本轮第 \(limit) 次相同调用。若仍无进展，下一次将被拦截，请换方法或汇报。]")
        }
        if family != nil && familyCount == AgentEngine.familyLimit {
            warnings.append("[提醒：同类操作已调用 \(AgentEngine.familyLimit) 次，下一次同类调用将被拦截。请根据已有结果直接回答，不要再换参数重试。]")
        }
        return Verdict(blocked: false,
                       warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
    }

    /// Canonical signature: tool name + arguments minus tool_title
    /// and timeout knobs (changing only timeout_seconds must not
    /// evade the repeat guard), hashed (FNV-1a) so a huge
    /// file_write payload is not kept as a dictionary key.
    static func signature(name: String, argumentsJSON: String) -> String {
        var args = AgentTools.parseArgs(argumentsJSON)
        args.removeValue(forKey: "tool_title")
        args.removeValue(forKey: "timeout_seconds")
        args.removeValue(forKey: "timeout")
        let normalized = normalize(args, key: nil)
        let data = (try? JSONSerialization.data(
            withJSONObject: normalized, options: [.sortedKeys])) ?? Data()
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return name + "|" + String(hash, radix: 16)
    }

    /// Whitespace handling by field: payload fields (content /
    /// text / prompt) keep their whitespace exactly — collapsing
    /// it would call two different files identical and block a
    /// legitimate write. Commands collapse runs of spaces/tabs
    /// (not line-leading indentation, so heredoc bodies survive)
    /// so `ls  -la` cannot evade the guard. Other strings trim.
    private static func normalize(_ value: Any, key: String?) -> Any {
        switch value {
        case let string as String:
            switch key {
            case "content", "text", "prompt", "question":
                return string
            case "command":
                return collapseCommandWhitespace(string)
            default:
                return string.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }
        case let dict as [String: Any]:
            return Dictionary(uniqueKeysWithValues: dict.map {
                ($0.key, normalize($0.value, key: $0.key))
            })
        case let array as [Any]:
            return array.map { normalize($0, key: key) }
        default:
            return value
        }
    }

    private static func collapseCommandWhitespace(_ command: String) -> String {
        // Collapse [space/tab]+ that is not at a line start.
        guard let regex = try? NSRegularExpression(
            pattern: "(?<=[^ \t\n])[ \t]+",
            options: [.anchorsMatchLines]) else {
            return command.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(command.startIndex..., in: command)
        return regex.stringByReplacingMatches(
            in: command, range: range, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Vision family: ANY apple-vision subcommand (ocr / classify /
    /// ...) on the same image basename — the prompt allows one ocr
    /// + one classify per image, so the family limit of 2 covers
    /// exactly that and blocks crop/region retries. The image
    /// pattern accepts Chinese/unicode filenames and quoted paths,
    /// not just [\\w.-].
    static func familySignature(name: String, argumentsJSON: String) -> String? {
        guard name == "shell_execute" else { return nil }
        let args = AgentTools.parseArgs(argumentsJSON)
        guard let command = args["command"] as? String else { return nil }
        guard firstCapture(
                pattern: "apple-vision\\s+(\\w+)", in: command) != nil
        else { return nil }
        let rawImage = firstCapture(
            pattern: "([^\\s\"'()\\[\\]{}<>|;]+\\.(?:jpe?g|png|heic|heif|webp|gif|bmp|tiff?))",
            in: command) ?? ""
        let basename = rawImage.split(separator: "/").last
            .map(String.init) ?? rawImage
        return "apple-vision:\(basename.lowercased())"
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
