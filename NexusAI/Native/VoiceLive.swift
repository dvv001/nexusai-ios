// VoiceLive.swift — NexusAI「真·边听边干」语音模式（Freefall 路线）
//
// Gemini Live API over raw WebSocket (official docs, checked
// 2026-12-16: aistudio.google.com/docs/live-api/get-started-websocket):
// - Endpoint wss://generativelanguage.googleapis.com/ws/
//   google.ai.generativelanguage.v1beta.GenerativeService.
//   BidiGenerateContent?key=<API key> — the key comes from the
//   user's existing Gemini provider config (KeychainStore), is
//   never logged and never written anywhere else.
// - First message must be setup {model, generationConfig,
//   systemInstruction, tools, input/outputAudioTranscription}.
//   Wait for setupComplete before sending input; 120 s of client
//   inactivity closes the socket (1008), so mic audio streams
//   continuously while the sheet is open.
// - Mic audio: raw 16-bit PCM, 16 kHz, little-endian, base64 in
//   realtimeInput.audio {data, mimeType: "audio/pcm;rate=16000"}.
// - Model audio: 16-bit PCM 24 kHz in
//   serverContent.modelTurn.parts[].inlineData.data (base64).
// - Server-side VAD does turn-taking and barge-in: when the user
//   talks over the model, serverContent.interrupted arrives and
//   pending function calls are discarded (toolCallCancellation).
//   Client must flush queued playback immediately on interrupted.
// - toolCall.functionCalls[] -> execute locally -> reply with
//   toolResponse.functionResponses[] {id, name, response}.
// - Free tier: gemini-4-live is free of charge within 65,000
//   tokens/minute; audio-only sessions cap at ~15 minutes
//   without context compression (goAway precedes the close).
// - Region: Gemini API is not offered in mainland China / Hong
//   Kong; same constraint as the user's existing Gemini text
//   provider — needs his non-HK proxy node. The WebSocket is a
//   plain wss:// connection, so a system-level proxy/VPN that
//   already carries his Gemini text traffic carries this too.
//
// Audio graph: AVAudioEngine input tap -> AVAudioConverter to
// 16 kHz mono Int16 -> WebSocket. Playback: AVAudioPlayerNode at
// 24 kHz float. AVAudioSession .playAndRecord + .voiceChat gives
// system echo cancellation so the model does not hear itself.

import SwiftUI
import AVFoundation

@MainActor
final class VoiceLiveSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, listening, speaking, tool(String), failed(String), ended
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var userTranscript = ""
    @Published private(set) var modelTranscript = ""

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var toolTask: Task<Void, Never>?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var converter: AVAudioConverter?
    private var setupDone = false
    private var stopped = false

    private static let model = "models/gemini-4-live"
    private static let playbackFormat =
        AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!

    var isActive: Bool {
        switch phase {
        case .connecting, .listening, .speaking, .tool: return true
        default: return false
        }
    }

    // MARK: - Provider lookup

    /// The user's existing Gemini provider (base URL or model
    /// mentions gemini / generativelanguage), active one first.
    private func geminiKey() -> String? {
        let store = AppStore.shared
        let ordered = store.providers.sorted {
            $0.id == store.activeProviderId && $1.id != store.activeProviderId
        }
        for provider in ordered {
            let hay = (provider.baseURL + " " + provider.model + " "
                       + provider.name).lowercased()
            guard hay.contains("gemini")
                    || hay.contains("generativelanguage") else { continue }
            if let key = KeychainStore.get(providerId: provider.id),
               !key.isEmpty {
                return key
            }
        }
        return nil
    }

    // MARK: - Lifecycle

    func start() {
        guard !isActive else { return }
        stopped = false
        setupDone = false
        userTranscript = ""
        modelTranscript = ""
        guard let key = geminiKey() else {
            phase = .failed("没找到 Gemini 服务商的 Key。先在设置里配好 Gemini 服务商（语音模式用同一把 Key）。")
            return
        }
        phase = .connecting
        Task { await self.requestMicAndConnect(key: key) }
    }

    func stop() {
        stopped = true
        toolTask?.cancel()
        receiveTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        stopAudio()
        if isActive || phase == .connecting { phase = .ended }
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
        let declarations: [[String: Any]] = AgentTools.all
            .filter { $0.name != "ask_user" }
            .map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": Self.geminiSchema(tool.schemaObject),
                ]
            }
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
                        不知道就说不知道，不要编造。
                        """,
                    ]],
                ],
                "tools": [["functionDeclarations": declarations]],
                "inputAudioTranscription": [:] as [String: Any],
                "outputAudioTranscription": [:] as [String: Any],
            ],
        ]
    }

    /// JSON Schema -> Gemini Schema: type values are uppercase
    /// enums (OBJECT/STRING/NUMBER/ARRAY/...), everything else
    /// (properties/required/description/items) carries over.
    private static func geminiSchema(_ value: Any) -> Any {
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
            if phase == .connecting { phase = .listening }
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
        }
        if let toolCall = dict["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]] {
            runToolCalls(calls)
        }
        guard let content = dict["serverContent"] as? [String: Any]
        else { return }
        if (content["interrupted"] as? Bool) == true {
            flushPlayback()
            if isActive { phase = .listening }
        }
        if let input = content["inputTranscription"] as? [String: Any],
           let text = input["text"] as? String, !text.isEmpty {
            userTranscript = text
        }
        if let output = content["outputTranscription"] as? [String: Any],
           let text = output["text"] as? String, !text.isEmpty {
            modelTranscript += text
        }
        if let turn = content["modelTurn"] as? [String: Any],
           let parts = turn["parts"] as? [[String: Any]] {
            for part in parts {
                guard let inline = part["inlineData"] as? [String: Any],
                      let b64 = inline["data"] as? String,
                      let pcm = Data(base64Encoded: b64) else { continue }
                playPCM24(pcm)
                if isActive { phase = .speaking }
            }
        }
        if (content["turnComplete"] as? Bool) == true, isActive {
            phase = .listening
            modelTranscript = ""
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
                let title = (args["tool_title"] as? String)
                    ?? AgentTools.defaultTitle(for: name)
                self.phase = .tool(title)
                let outcome = await AgentTools.execute(
                    name: name, argumentsJSON: argsJSON)
                if Task.isCancelled || self.stopped {
                    // Interrupted while running: server already
                    // discarded this call, do not send a response
                    // for it.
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
            self.sendJSON(["toolResponse": [
                "functionResponses": responses,
            ]])
            if self.isActive { self.phase = .listening }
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

    // MARK: - Audio

    private func startAudio() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord, mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            fail(error)
            return
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode,
                       format: Self.playbackFormat)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000,
            channels: 1, interleaved: true),
            let conv = AVAudioConverter(from: inputFormat, to: target)
        else {
            phase = .failed("麦克风格式不支持。")
            return
        }
        converter = conv
        input.installTap(onBus: 0, bufferSize: 2048,
                         format: inputFormat) { [weak self] buffer, _ in
            self?.sendMicBuffer(buffer, converter: conv, target: target)
        }
        engine.prepare()
        do {
            try engine.start()
            player.play()
        } catch {
            fail(error)
        }
    }

    /// Runs on the audio tap thread; only touches the converter
    /// and the WebSocket send (both thread-safe), never UI state.
    nonisolated private func sendMicBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        target: AVAudioFormat
    ) {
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
        let bytes = Data(bytes: channel[0],
                         count: Int(converted.frameLength) * 2)
        Task { @MainActor [weak self] in
            guard let self, self.setupDone, !self.stopped else { return }
            self.sendJSON(["realtimeInput": ["audio": [
                "data": bytes.base64EncodedString(),
                "mimeType": "audio/pcm;rate=16000",
            ]]])
        }
    }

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
        if !player.isPlaying { player.play() }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    /// Barge-in: drop everything queued so the old answer does
    /// not talk over the user's new turn.
    private func flushPlayback() {
        player.stop()
        player.play()
    }

    private func stopAudio() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        player.stop()
        converter = nil
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - Sheet UI

struct VoiceLiveView: View {
    @StateObject private var session = VoiceLiveSession()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: iconName)
                .font(.system(size: 64))
                .foregroundColor(session.isActive ? .accentColor : .secondary)
            Text(statusText)
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if !session.userTranscript.isEmpty {
                Text("你：\(session.userTranscript)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .lineLimit(3)
            }
            if !session.modelTranscript.isEmpty {
                Text(session.modelTranscript)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .lineLimit(4)
            }
            Text("直接说话就行，不用按住。它说话时你插话，它会停下来听。")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
            Button(role: .destructive) {
                session.stop()
                dismiss()
            } label: {
                Label("结束语音", systemImage: "phone.down.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .onAppear { session.start() }
        .onDisappear { session.stop() }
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
