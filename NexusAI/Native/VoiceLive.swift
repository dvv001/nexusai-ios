// VoiceLive.swift — NexusAI「真·边听边干」语音模式（Freefall 路线）
//
// Gemini Live API over raw WebSocket (official docs, checked
// 2026-12-16: aistudio.google.com/docs/live-api/get-started-websocket):
// - Endpoint wss://generativelanguage.googleapis.com/ws/
//   google.ai.generativelanguage.v1beta.GenerativeService.
//   BidiGenerateContent?key=<API key> — the key comes from the
//   user's existing Gemini provider config (injected by the
//   v2 state layer), is never logged and never written
//   anywhere else.
// - First message must be setup {model, generationConfig,
//   systemInstruction, tools, realtimeInputConfig,
//   input/outputAudioTranscription}. Wait for setupComplete
//   before sending input; mic audio streams continuously while
//   voice mode is on (120 s of client inactivity closes 1008).
// - Mic audio: raw 16-bit PCM, 16 kHz, little-endian, base64 in
//   realtimeInput.audio {data, mimeType: "audio/pcm;rate=16000"},
//   sent in ~50 ms chunks (official guidance: 20-100 ms).
// - Model audio: 16-bit PCM 24 kHz in
//   serverContent.modelTurn.parts[].inlineData.data (base64).
// - Server-side VAD does turn-taking and barge-in
//   (activityHandling START_OF_ACTIVITY_INTERRUPTS): when the
//   user talks over the model, serverContent.interrupted arrives
//   and pending function calls are discarded
//   (toolCallCancellation). Client flushes queued playback.
// - toolCall.functionCalls[] -> execute locally -> reply with
//   toolResponse.functionResponses[] {id, name, response}.
// - Free tier: gemini-4-live within 65,000 tokens/minute;
//   audio-only sessions cap at ~15 minutes without context
//   compression (goAway precedes the close).
// - Region: Gemini API is not offered in mainland China / Hong
//   Kong; same constraint as the user's existing Gemini text
//   provider — needs his non-HK proxy node.
//
// Echo (build 30 device bug, fixed here): .voiceChat mode alone
// does NOT cancel echo. Apple's AVAudioSession.Mode.voiceChat
// doc: apps that use a chat mode but don't use Audio Unit
// Voice I/O or AVAudioEngine setVoiceProcessingEnabled(_:) get
// NO voice-specific processing — no echo cancellation, no AGC.
// Build 30 never enabled voice processing, so the speaker fed
// straight back into the mic, server VAD read the model's own
// voice as user barge-in, and the session interrupted itself
// every second. Fix, in order:
// 1. engine.inputNode.setVoiceProcessingEnabled(true) while the
//    engine is stopped, AFTER the playback graph is attached
//    (the canceller's reference is the engine's output), and
//    read the input format only after enabling (it changes).
// 2. A local energy gate as second line of defence: while model
//    audio is actually playing (plus a 350 ms tail), mic chunks
//    are held in a short ring buffer and only released upstream
//    when the level stays above a speech threshold for two
//    consecutive chunks — residual echo stays local, a real
//    voice opens the gate with its onset intact from the ring.
//    Still always-on with barge-in; never press-and-hold.
// 3. Server VAD tuned for phone-speaker use
//    (START_SENSITIVITY_LOW / END_SENSITIVITY_HIGH,
//    prefixPaddingMs 300, silenceDurationMs 600).
//
// Playback smoothness: model audio arrives over a proxied
// WebSocket with jitter; scheduling each chunk the instant it
// lands underruns audibly. Playback now pre-buffers ~350 ms at
// the start of a model turn (200 ms after a mid-turn underrun)
// before the player starts, and phase follows actual playback
// (dataPlayedBack completions), not chunk arrival — build 30
// flipped to "listening" on turnComplete while audio was still
// queued, which also fed the status flapping.
//
// UI: a compact bar above the input bar (VoiceLiveBar), not a
// sheet — chat stays visible and scrollable while talking.

import SwiftUI
import AVFoundation

@MainActor
final class VoiceLiveSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, listening, speaking, tool(String), failed(String), ended
    }

    // Pure-v2 wiring: injected by ChatView from AppStore.
    var geminiKeyProvider: (@MainActor () -> String?)?
    var toolDeclarationsProvider: (@MainActor () -> [[String: Any]])?
    var executeTool: (@MainActor (String, String) async
        -> (text: String, isError: Bool))?
    /// One finished voice turn (user + model transcript), for
    /// writing into the chat record. Injected by ChatView.
    var onVoiceTurn: (@MainActor (String, String) -> Void)?

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var userTranscript = ""
    @Published private(set) var modelTranscript = ""

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var toolTask: Task<Void, Never>?
    private var prebufferTask: Task<Void, Never>?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let uplink = MicUplink()
    private var graphBuilt = false
    private var tapInstalled = false
    private var audioRunning = false
    private var setupDone = false
    private var stopped = false

    // Playback / turn state (drives phase; see updatePhase).
    private var toolTitle: String?
    private var modelTurnOpen = false
    private var turnCompleteSeen = false
    private var awaitingNewModelTurn = false
    private var awaitingNewUserTurn = false
    private var pendingUserText = ""
    private var pendingModelText = ""
    private var pendingFrames = 0
    private var playbackRunning = false
    private var needsPrebuffer = true
    private var playbackGeneration = 0

    private static let model = "models/gemini-4-live"
    private static let playbackFormat =
        AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    /// ~350 ms of 24 kHz audio before a turn starts playing.
    private static let prebufferFrames = 8_400
    /// ~200 ms to re-buffer after a mid-turn underrun.
    private static let rebufferFrames = 4_800

    var isActive: Bool {
        switch phase {
        case .connecting, .listening, .speaking, .tool: return true
        default: return false
        }
    }

    // MARK: - Provider lookup

    /// The user's existing Gemini provider key, injected by
    /// the v2 state layer (active provider first).
    private func geminiKey() -> String? {
        geminiKeyProvider?()
    }

    // MARK: - Lifecycle

    func start() {
        guard !isActive else { return }
        stopped = false
        setupDone = false
        userTranscript = ""
        modelTranscript = ""
        resetTurnState()
        guard let key = geminiKey() else {
            phase = .failed("没找到 Gemini 服务商的 Key。先在设置里配好 Gemini 服务商（语音模式用同一把 Key）。")
            return
        }
        phase = .connecting
        Task { await self.requestMicAndConnect(key: key) }
    }

    func stop() {
        flushVoiceTurn()
        stopped = true
        toolTask?.cancel()
        receiveTask?.cancel()
        prebufferTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        stopAudio()
        if isActive { phase = .ended }
    }

    /// Hand one finished turn's transcripts to the chat record.
    private func flushVoiceTurn() {
        let user = pendingUserText.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let model = pendingModelText.trimmingCharacters(
            in: .whitespacesAndNewlines)
        pendingUserText = ""
        pendingModelText = ""
        guard !user.isEmpty || !model.isEmpty else { return }
        onVoiceTurn?(user, model)
    }

    private func resetTurnState() {
        toolTitle = nil
        modelTurnOpen = false
        turnCompleteSeen = false
        awaitingNewModelTurn = false
        awaitingNewUserTurn = false
        pendingFrames = 0
        playbackRunning = false
        needsPrebuffer = true
        playbackGeneration += 1
    }

    /// Single place that derives phase from turn/playback state,
    /// so chunk arrival, turnComplete and playback completion
    /// cannot flap the status between listening/speaking.
    private func updatePhase() {
        switch phase {
        case .idle, .failed, .ended:
            return
        default:
            break
        }
        if let toolTitle {
            phase = .tool(toolTitle)
        } else if modelTurnOpen || pendingFrames > 0 {
            phase = .speaking
        } else if setupDone {
            phase = .listening
        } else {
            phase = .connecting
        }
    }

    private func requestMicAndConnect(key: String) async {
        let granted: Bool
        if #available(iOS 17.0, *) {
            granted = await AVAudioApplication.requestRecordPermission()
        } else {
            granted = await withCheckedContinuation { cont in
                AVAudioSession.sharedInstance().requestRecordPermission {
                    cont.resume(returning: $0)
                }
            }
        }
        guard granted else {
            phase = .failed("麦克风权限未开启。到系统设置 → NexusAI → 麦克风打开后再试。")
            return
        }
        guard !stopped else { return }
        connect(key: key)
    }

    private func connect(key: String) {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "generativelanguage.googleapis.com"
        components.path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = components.url else {
            phase = .failed("连接地址无效。")
            return
        }
        let ws = URLSession.shared.webSocketTask(with: url)
        task = ws
        ws.resume()
        sendJSON(setupMessage())
        receiveTask = Task { await self.receiveLoop(ws) }
    }

    // MARK: - Setup message

    private func setupMessage() -> [String: Any] {
        let declarations: [[String: Any]] =
            toolDeclarationsProvider?() ?? []
        return [
            "setup": [
                "model": Self.model,
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                    "speechConfig": [
                        "languageCode": "zh-CN",
                    ],
                ],
                "systemInstruction": [
                    "parts": [[
                        "text": """
                        你是 NexusAI，用户手机里的智能体。用简体中文口语回答，短句，先说结论。\
                        你能调用工具在手机的 Alpine Linux 沙盒里干活：用户话还没说完、意思已经完整时，\
                        就立刻调用工具开始干，不要等他把话说完，也不要先复述一遍。\
                        干活时简短告诉用户正在做什么；工具结果回来后用一两句话汇报。\
                        危险或不可逆的操作（删除、发送、付款、改密码）先口头确认再执行。\
                        跑命令用 shell_execute 工具，命令写在 command 参数里，\
                        每个工具调用必须带 tool_title（给用户看的简短标题）。\
                        查天气直接用 shell_execute 跑 apple-weather（裸跑就是用户当前位置，不要问城市、不要说读不到位置）；\
                        查位置用 shell_execute 跑 apple-location。\
                        用户要看相册照片时用 shell_execute 跑 apple-photos latest（最新一张），\
                        或先 apple-photos list 拿 id 再 apple-photos export --id <id>；\
                        导出的照片会自动贴进聊天显示，不要只口头描述。\
                        用户要记备忘录时用 shell_execute 跑 apple-notes create --title 标题 --body 内容，\
                        会弹分享面板，用户点备忘录才保存；备忘录读不了已有的，不要假装能读。\
                        需要真实数据时必须调用工具，不要口头编造结果。\
                        不知道就说不知道，不要编造。
                        """,
                    ]],
                ],
                "tools": [["functionDeclarations": declarations]],
                // Phone-speaker VAD tuning: low start sensitivity
                // so residual echo does not read as barge-in, but
                // activity still interrupts (real barge-in kept).
                "realtimeInputConfig": [
                    "automaticActivityDetection": [
                        "disabled": false,
                        "startOfSpeechSensitivity": "START_SENSITIVITY_LOW",
                        "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
                        "prefixPaddingMs": 300,
                        "silenceDurationMs": 600,
                    ],
                    "activityHandling": "START_OF_ACTIVITY_INTERRUPTS",
                    "turnCoverage": "TURN_INCLUDES_ONLY_ACTIVITY",
                ],
                "inputAudioTranscription": [:] as [String: Any],
                "outputAudioTranscription": [:] as [String: Any],
            ],
        ]
    }

    /// JSON Schema -> Gemini Schema: type values are uppercase
    /// enums (OBJECT/STRING/NUMBER/ARRAY/...), everything else
    /// (properties/required/description/items) carries over.
    static func geminiSchema(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if k == "type", let t = v as? String {
                    out[k] = t.uppercased()
                } else {
                    out[k] = geminiSchema(v)
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map { geminiSchema($0) }
        }
        return value
    }

    // MARK: - Wire IO

    private func sendJSON(_ object: [String: Any]) {
        guard let task,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.fail(error) }
        }
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) async {
        while !stopped {
            do {
                let message = try await ws.receive()
                let data: Data?
                switch message {
                case .string(let text): data = text.data(using: .utf8)
                case .data(let raw): data = raw
                @unknown default: data = nil
                }
                guard let data,
                      let object = try? JSONSerialization.jsonObject(with: data),
                      let dict = object as? [String: Any] else { continue }
                handle(dict)
            } catch {
                if !stopped { fail(error) }
                return
            }
        }
    }

    private func handle(_ dict: [String: Any]) {
        if dict["setupComplete"] != nil {
            setupDone = true
            startAudio()
            updatePhase()
            return
        }
        if dict["goAway"] != nil {
            // Server is about to close (session length cap).
            phase = .failed("这一轮语音会话到时限了，关掉重开即可继续。")
            stop()
            return
        }
        if let cancellation = dict["toolCallCancellation"] as? [String: Any],
           let ids = cancellation["ids"] as? [String], !ids.isEmpty {
            // User interrupted; server discarded pending calls.
            // A tool already running locally cannot be un-run;
            // its result is dropped when it returns (see below).
            toolTask?.cancel()
            toolTitle = nil
            updatePhase()
        }
        if let toolCall = dict["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]] {
            runToolCalls(calls)
        }
        guard let content = dict["serverContent"] as? [String: Any]
        else { return }
        if (content["interrupted"] as? Bool) == true {
            flushPlayback()
            updatePhase()
        }
        if let input = content["inputTranscription"] as? [String: Any],
           let text = input["text"] as? String, !text.isEmpty {
            // Transcription arrives as incremental fragments;
            // append (build 30 overwrote, showing fragments).
            if awaitingNewUserTurn {
                userTranscript = ""
                awaitingNewUserTurn = false
            }
            userTranscript += text
            pendingUserText += text
        }
        if let output = content["outputTranscription"] as? [String: Any],
           let text = output["text"] as? String, !text.isEmpty {
            if awaitingNewModelTurn {
                modelTranscript = ""
                awaitingNewModelTurn = false
            }
            modelTranscript += text
            pendingModelText += text
        }
        if let turn = content["modelTurn"] as? [String: Any],
           let parts = turn["parts"] as? [[String: Any]] {
            for part in parts {
                guard let inline = part["inlineData"] as? [String: Any],
                      let b64 = inline["data"] as? String,
                      let pcm = Data(base64Encoded: b64) else { continue }
                playPCM24(pcm)
            }
        }
        if (content["turnComplete"] as? Bool) == true {
            // The server is done sending; playback may still be
            // queued. Stay "speaking" until it actually drains
            // (updatePhase + completion handlers), and flush a
            // short reply that never reached the pre-buffer.
            turnCompleteSeen = true
            flushVoiceTurn()
            modelTurnOpen = false
            awaitingNewModelTurn = true
            if pendingFrames > 0 && !playbackRunning {
                startPlayback()
            }
            updatePhase()
        }
    }

    private func runToolCalls(_ calls: [[String: Any]]) {
        toolTask?.cancel()
        toolTask = Task { [weak self] in
            guard let self else { return }
            var responses: [[String: Any]] = []
            for call in calls {
                let name = call["name"] as? String ?? ""
                let id = call["id"] as? String ?? ""
                let args = call["args"] as? [String: Any] ?? [:]
                let argsJSON = (try? JSONSerialization.data(
                    withJSONObject: args))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                self.toolTitle = (args["tool_title"] as? String)
                    ?? ToolTitles.defaultTitle(for: name)
                self.updatePhase()
                let outcome: (text: String, isError: Bool)
                if let executeTool = self.executeTool {
                    outcome = await executeTool(name, argsJSON)
                } else {
                    outcome = (text: "工具执行未就绪。", isError: true)
                }
                if Task.isCancelled || self.stopped {
                    // Interrupted while running: server already
                    // discarded this call, do not send a response
                    // for it.
                    self.toolTitle = nil
                    self.updatePhase()
                    return
                }
                let clipped = String(outcome.text.prefix(4000))
                responses.append([
                    "id": id,
                    "name": name,
                    "response": outcome.isError
                        ? ["error": clipped]
                        : ["result": clipped],
                ])
            }
            self.toolTitle = nil
            self.sendJSON(["toolResponse": [
                "functionResponses": responses,
            ]])
            self.updatePhase()
        }
    }

    private func fail(_ error: Error) {
        guard !stopped else { return }
        stopped = true
        stopAudio()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        phase = .failed(
            "语音连接断了：\(error.localizedDescription)。"
            + "Gemini 在大陆/香港直连会被地区拦，确认代理节点不是香港再试。")
    }

    // MARK: - Audio graph

    private func startAudio() {
        guard !audioRunning, let task else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord, mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP])
            // 20 ms I/O buffer: low latency without starving the
            // tap (a request, not a guarantee).
            try? session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            fail(error)
            return
        }
        // Attach the playback graph BEFORE enabling voice
        // processing: the echo canceller's reference signal is
        // the engine's output, so the output path must exist
        // when the voice-processing I/O unit comes up.
        if !graphBuilt {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode,
                           format: Self.playbackFormat)
            graphBuilt = true
        }
        let input = engine.inputNode
        if !input.isVoiceProcessingEnabled {
            do {
                // The actual echo canceller (plus noise
                // suppression / AGC). Only switchable while the
                // engine is stopped; enabling on the input node
                // enables it on the output node too.
                try input.setVoiceProcessingEnabled(true)
            } catch {
                // Fall through: the local energy gate and server
                // VAD tuning still guard against self-interrupt,
                // just with less margin.
            }
        }
        // Read the input format only now — enabling voice
        // processing changes it (rate/channels).
        let inputFormat = input.outputFormat(forBus: 0)
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000,
            channels: 1, interleaved: true),
            let converter = AVAudioConverter(from: inputFormat,
                                             to: target)
        else {
            phase = .failed("麦克风格式不支持。")
            return
        }
        uplink.configure(task: task, converter: converter,
                         target: target) { [weak self] error in
            Task { @MainActor in self?.fail(error) }
        }
        if !tapInstalled {
            let uplink = self.uplink
            input.installTap(onBus: 0, bufferSize: 2048,
                             format: inputFormat) { buffer, _ in
                uplink.process(buffer)
            }
            tapInstalled = true
        }
        engine.prepare()
        do {
            try engine.start()
            audioRunning = true
            uplink.setEnabled(true)
        } catch {
            fail(error)
        }
    }

    private func stopAudio() {
        uplink.setEnabled(false)
        uplink.setPlaybackActive(false)
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
        player.stop()
        audioRunning = false
        resetTurnState()
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Playback (pre-buffered, completion-tracked)

    private func playPCM24(_ pcm: Data) {
        let frames = pcm.count / 2
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: Self.playbackFormat,
                frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frames {
                channel[0][i] = Float(Int16(littleEndian: samples[i]))
                    / 32768.0
            }
        }
        if awaitingNewModelTurn {
            modelTranscript = ""
            awaitingNewModelTurn = false
        }
        modelTurnOpen = true
        turnCompleteSeen = false
        awaitingNewUserTurn = true
        pendingFrames += frames
        let generation = playbackGeneration
        player.scheduleBuffer(
            buffer, completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                self?.playbackFinished(frames: frames,
                                       generation: generation)
            }
        }
        if !playbackRunning {
            let threshold = needsPrebuffer
                ? Self.prebufferFrames : Self.rebufferFrames
            if pendingFrames >= threshold {
                startPlayback()
            } else {
                schedulePrebufferTimeout()
            }
        }
        updatePhase()
    }

    private func startPlayback() {
        prebufferTask?.cancel()
        player.play()
        playbackRunning = true
        needsPrebuffer = false
        // From here the speaker is live: gate the mic uplink
        // against residual echo (see MicUplink).
        uplink.setPlaybackActive(true)
    }

    /// A short reply may never reach the pre-buffer threshold
    /// and (if turnComplete is delayed) must not sit silent.
    private func schedulePrebufferTimeout() {
        prebufferTask?.cancel()
        prebufferTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, !Task.isCancelled, !self.stopped,
                  self.pendingFrames > 0, !self.playbackRunning
            else { return }
            self.startPlayback()
        }
    }

    private func playbackFinished(frames: Int, generation: Int) {
        guard generation == playbackGeneration else { return }
        pendingFrames = max(0, pendingFrames - frames)
        guard pendingFrames == 0 else { return }
        playbackRunning = false
        uplink.setPlaybackActive(false)
        if modelTurnOpen && !turnCompleteSeen {
            // Mid-turn underrun: pause so the next chunks
            // re-buffer instead of dribbling out gap by gap.
            player.pause()
        }
        needsPrebuffer = true
        updatePhase()
    }

    /// Barge-in: drop everything queued so the old answer does
    /// not talk over the user's new turn. Completion handlers
    /// for the flushed buffers fire too; the generation bump
    /// makes them no-ops.
    private func flushPlayback() {
        playbackGeneration += 1
        prebufferTask?.cancel()
        player.stop()
        pendingFrames = 0
        playbackRunning = false
        modelTurnOpen = false
        turnCompleteSeen = false
        needsPrebuffer = true
        uplink.setPlaybackActive(false)
    }
}

// MARK: - Mic uplink (tap thread -> WebSocket, echo-gated)

/// Owns everything the audio tap thread touches, behind a lock,
/// so mic chunks are converted, gated and sent in order without
/// hopping through the main actor (build 30 spawned a main-actor
/// Task per chunk: no ordering guarantee, and JSON+base64 work
/// competed with the UI every ~40 ms).
final class MicUplink: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var converter: AVAudioConverter?
    private var target: AVAudioFormat?
    private var onError: ((Error) -> Void)?
    private var enabled = false

    /// Converted PCM waiting to fill a ~50 ms send chunk
    /// (800 samples at 16 kHz).
    private var pending = Data()
    private static let chunkBytes = 1_600

    // Echo gate state. While model audio is playing (plus tail),
    // chunks are held in `ring`; a sustained above-threshold
    // level (a real voice, not residual echo) opens the gate and
    // the ring is flushed first so the onset is not clipped.
    private var playbackActive = false
    private var playbackEndedAt = Date.distantPast
    private var gateOpen = false
    private var loudStreak = 0
    private var ring = Data()
    /// Keep at most ~500 ms of held audio (16 kHz PCM16).
    private static let ringCapBytes = 16_000
    /// Speech threshold while gated. Residual echo after voice
    /// processing sits well below this; a voice at arm's length
    /// clears it. Two consecutive ~40 ms chunks must clear it.
    private static let gateThresholdDBFS: Float = -36
    private static let gateTailSeconds: TimeInterval = 0.35

    func configure(task: URLSessionWebSocketTask,
                   converter: AVAudioConverter,
                   target: AVAudioFormat,
                   onError: @escaping (Error) -> Void) {
        lock.lock()
        self.task = task
        self.converter = converter
        self.target = target
        self.onError = onError
        pending.removeAll()
        ring.removeAll()
        gateOpen = false
        loudStreak = 0
        lock.unlock()
    }

    func setEnabled(_ on: Bool) {
        lock.lock()
        enabled = on
        if !on {
            pending.removeAll()
            ring.removeAll()
            gateOpen = false
            loudStreak = 0
        }
        lock.unlock()
    }

    func setPlaybackActive(_ active: Bool) {
        lock.lock()
        if active && !playbackActive {
            // Fresh playback: gate starts closed again.
            gateOpen = false
            loudStreak = 0
            ring.removeAll()
        }
        if !active && playbackActive {
            playbackEndedAt = Date()
        }
        playbackActive = active
        lock.unlock()
    }

    /// Runs on the audio tap thread.
    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, let converter, let target else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(
            Double(buffer.frameLength) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(
            pcmFormat: target, frameCapacity: capacity) else { return }
        var fed = false
        var conversionError: NSError?
        let status = converter.convert(to: converted,
                                       error: &conversionError) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, converted.frameLength > 0,
              let channel = converted.int16ChannelData else { return }
        let frames = Int(converted.frameLength)
        let chunk = Data(bytes: channel[0], count: frames * 2)

        let gated = playbackActive
            || Date().timeIntervalSince(playbackEndedAt)
                < Self.gateTailSeconds
        if gated && !gateOpen {
            ring.append(chunk)
            if ring.count > Self.ringCapBytes {
                ring.removeFirst(ring.count - Self.ringCapBytes)
            }
            if Self.levelDBFS(channel[0], frames: frames)
                > Self.gateThresholdDBFS {
                loudStreak += 1
            } else {
                loudStreak = 0
            }
            guard loudStreak >= 2 else { return }
            // Real voice: open the gate, send the held onset
            // first, then stream normally (barge-in preserved).
            gateOpen = true
            pending.append(ring)
            ring.removeAll()
        } else {
            if !gated {
                gateOpen = false
                loudStreak = 0
                if !ring.isEmpty {
                    // Playback ended while audio was held and it
                    // never cleared the gate: it was echo or
                    // noise, drop it rather than sending stale
                    // audio as a new turn.
                    ring.removeAll()
                }
            }
            pending.append(chunk)
        }
        while pending.count >= Self.chunkBytes {
            let slice = pending.prefix(Self.chunkBytes)
            pending.removeFirst(Self.chunkBytes)
            send(Data(slice))
        }
    }

    private static func levelDBFS(_ samples: UnsafePointer<Int16>,
                                  frames: Int) -> Float {
        guard frames > 0 else { return -120 }
        var sum: Float = 0
        for i in 0..<frames {
            let s = Float(samples[i]) / 32768.0
            sum += s * s
        }
        let rms = (sum / Float(frames)).squareRoot()
        guard rms > 0 else { return -120 }
        return 20 * log10f(rms)
    }

    /// Caller holds the lock; WebSocket send is thread-safe and
    /// chunks therefore go out in tap order.
    private func send(_ pcm: Data) {
        guard let task else { return }
        let text = "{\"realtimeInput\":{\"audio\":{\"data\":\""
            + pcm.base64EncodedString()
            + "\",\"mimeType\":\"audio/pcm;rate=16000\"}}}"
        let onError = self.onError
        task.send(.string(text)) { error in
            if let error { onError?(error) }
        }
    }
}

// MARK: - Compact voice bar (above the input bar, no sheet)

/// One-line voice strip: status + latest transcript + end
/// button. Chat stays visible and scrollable underneath —
/// build 30's full-screen sheet covered the conversation.
struct VoiceLiveBar: View {
    @ObservedObject var session: VoiceLiveSession
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 22))
                .foregroundColor(session.isActive
                                 ? .accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(statusText)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(isFailed ? 3 : 1)
                if let transcriptLine {
                    Text(transcriptLine)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            if isFailed {
                Button("重试") { session.start() }
                    .font(.caption.weight(.semibold))
            }
            Button {
                session.stop()
                onClose()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("结束语音")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground))
        .onDisappear { session.stop() }
    }

    private var isFailed: Bool {
        if case .failed = session.phase { return true }
        return false
    }

    /// Show whichever side spoke last: model while it talks,
    /// otherwise the user's latest words.
    private var transcriptLine: String? {
        switch session.phase {
        case .speaking, .tool:
            return session.modelTranscript.isEmpty
                ? nil : session.modelTranscript
        default:
            return session.userTranscript.isEmpty
                ? nil : "你：\(session.userTranscript)"
        }
    }

    private var iconName: String {
        switch session.phase {
        case .tool: return "wrench.and.screwdriver.fill"
        case .speaking: return "speaker.wave.2.fill"
        case .failed: return "exclamationmark.triangle.fill"
        default: return "waveform.circle.fill"
        }
    }

    private var statusText: String {
        switch session.phase {
        case .idle: return "准备中…"
        case .connecting: return "连接中…"
        case .listening: return "在听，说吧"
        case .speaking: return "NexusAI 正在说"
        case .tool(let title): return "正在干：\(title)"
        case .failed(let message): return message
        case .ended: return "已结束"
        }
    }
}
