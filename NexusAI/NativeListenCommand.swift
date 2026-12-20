// NativeListenCommand.swift
// Desire — `apple-listen` native tool (Batch A; coordinator
// also registers Minis' name `apple-speech` to this class).
//
// CLI/JSON conventions mirror Open Minis' apple-speech (transcribe via mic,
// --lang/--seconds, transcript + confidence, JSON envelope, --help on
// stderr, exit codes 0/1/2/3/4); original code, no Minis source reproduced.
//
// Threading/deadline: run(...) blocks the tool thread for the whole
// recording. Total deadline = --seconds (clamped 1-30, default 5) + 15 s
// for permission prompts and final-result delivery. The audio engine and
// recognition task are stopped on EVERY exit path (defer-style cleanup in
// Session.stop(), idempotent), and the audio session is restored
// (deactivated with notifyOthersOnDeactivation) afterwards.
//
// Permissions (lazy, first use): speech recognition
// (NSSpeechRecognitionUsageDescription) + microphone
// (NSMicrophoneUsageDescription). Denied/restricted -> exit 3 with Chinese
// guidance. On-device recognition is used when the recognizer supports it
// (reported as on_device); otherwise recognition may go to Apple's servers
// and needs network — that is stated in the output, never hidden.

import AVFoundation
import Foundation
import Speech

@objc public final class NativeListenCommand: NSObject {

    private static let tool = "apple-listen"

    /// Keeps the most recent session alive past a timeout return so late
    /// audio/recognition callbacks never land on a deallocated object.
    private static var retainedSession: Session?

    private final class Session {
        let engine = AVAudioEngine()
        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
        private let lock = NSLock()
        private var stopped = false
        private(set) var transcript = ""
        private(set) var confidence: Double?
        private(set) var segmentCount = 0
        private(set) var isFinal = false
        private(set) var recognitionError: String?

        func record(result: SFSpeechRecognitionResult?, error: Error?) {
            lock.lock(); defer { lock.unlock() }
            if let result {
                let best = result.bestTranscription
                transcript = best.formattedString
                segmentCount = best.segments.count
                let scored = best.segments.map(\.confidence)
                    .filter { $0 > 0 }
                confidence = scored.isEmpty ? nil
                    : Double(scored.reduce(0, +)) / Double(scored.count)
                isFinal = result.isFinal
            }
            if let error, recognitionError == nil {
                recognitionError = error.localizedDescription
            }
        }

        var snapshot: (transcript: String, confidence: Double?,
                       segments: Int, isFinal: Bool, error: String?) {
            lock.lock(); defer { lock.unlock() }
            return (transcript, confidence, segmentCount, isFinal,
                    recognitionError)
        }

        /// Idempotent teardown: engine, tap, recognition, audio session.
        func stop() {
            lock.lock()
            if stopped { lock.unlock(); return }
            stopped = true
            lock.unlock()
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            request?.endAudio()
            task?.cancel()
            try? AVAudioSession.sharedInstance()
                .setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments,
                                    valueOptions: ["--lang", "--seconds"])
        // Accept Minis' subcommand word as a no-op prefix.
        var positionals = args.positionals
        if positionals.first == "transcribe" || positionals.first == "mic" {
            positionals.removeFirst()
        }
        let action = "transcribe"
        if let stop = NativeToolSupport.preamble(tool: tool, action: action,
                                          args: args, stdoutFd: stdoutFd,
                                          stderrFd: stderrFd,
                                          helpText: helpText) {
            return stop
        }
        guard positionals.isEmpty else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs("未知参数 '\(positionals[0])'。用法：apple-listen [--seconds 5] [--lang zh-CN]"),
                args: args, helpText: helpText)
        }
        let lang = args.value("--lang") ?? "zh-CN"
        let seconds = min(max(args.intValue("--seconds", default: 5), 1), 30)
        let deadline = Date().addingTimeInterval(TimeInterval(seconds + 15))

        func fail(_ error: NativeToolSupport.CommandError) -> Int32 {
            NativeToolSupport.fail(tool: tool, action: action, stdoutFd: stdoutFd,
                            stderrFd: stderrFd, error: error, args: args)
        }

        // 1) Speech-recognition authorization (lazy prompt on first use).
        let speechAuth = NativeToolSupport.awaitValue(deadline: deadline) { done in
            SFSpeechRecognizer.requestAuthorization { done($0) }
        }
        guard let speechAuth else {
            return fail(.timeout("等待语音识别授权超时。确认授权弹窗后重试。"))
        }
        guard speechAuth == .authorized else {
            return fail(.permissionDenied(
                "语音识别权限未开启。请在 设置 > 隐私与安全性 > 语音识别 中允许 Desire，然后重试。"))
        }

        // 2) Microphone authorization.
        let micGranted = NativeToolSupport.awaitValue(deadline: deadline) { done in
            AVAudioSession.sharedInstance().requestRecordPermission { done($0) }
        }
        guard let micGranted else {
            return fail(.timeout("等待麦克风授权超时。确认授权弹窗后重试。"))
        }
        guard micGranted else {
            return fail(.permissionDenied(
                "麦克风权限未开启。请在 设置 > 隐私与安全性 > 麦克风 中允许 Desire，然后重试。"))
        }

        // 3) Recognizer for the requested locale.
        guard let recognizer = SFSpeechRecognizer(
                locale: Locale(identifier: lang)) else {
            return fail(.unavailable(
                "系统不支持语言 \(lang) 的语音识别。换 --lang（如 zh-CN、en-US）重试。"))
        }
        guard recognizer.isAvailable else {
            return fail(.unavailable(
                "语音识别服务当前不可用（可能无网络且该语言无离线模型）。稍后重试。"))
        }
        let onDevice = recognizer.supportsOnDeviceRecognition

        // 4) Record + recognize. Cleanup runs on every path below.
        let session = Session()
        retainedSession = session
        defer { session.stop() }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.record, mode: .measurement,
                                         options: [.duckOthers])
            try audioSession.setActive(true, options: [])
        } catch {
            return fail(.failed("无法启动录音：\(error.localizedDescription)"))
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if onDevice { request.requiresOnDeviceRecognition = true }
        session.request = request

        let input = session.engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            return fail(.failed("麦克风输入格式无效，无法录音。"))
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            buffer, _ in
            request.append(buffer)
        }
        session.engine.prepare()
        do {
            try session.engine.start()
        } catch {
            return fail(.failed("录音引擎启动失败：\(error.localizedDescription)"))
        }
        session.task = recognizer.recognitionTask(with: request) {
            result, error in
            session.record(result: result, error: error)
        }

        // Record for the requested window (stop early on a final result
        // or a recognition error), always inside the total deadline.
        let recordUntil = min(Date().addingTimeInterval(TimeInterval(seconds)),
                              deadline.addingTimeInterval(-5))
        while Date() < recordUntil {
            let snap = session.snapshot
            if snap.isFinal || snap.error != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // End of audio: give the recognizer the remaining budget to
        // deliver the final transcript.
        request.endAudio()
        while Date() < deadline {
            let snap = session.snapshot
            if snap.isFinal || snap.error != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let snap = session.snapshot
        session.stop()

        if snap.transcript.isEmpty, let message = snap.error {
            // "No speech detected" style errors with an empty transcript
            // are an honest empty result, not a crash; other errors fail.
            let lowered = message.lowercased()
            if !(lowered.contains("no speech") || lowered.contains("203")
                 || lowered.contains("cancel")) {
                return fail(.failed("语音识别失败：\(message)"))
            }
        }

        var data: [String: Any] = [
            "text": snap.transcript,
            "heard": !snap.transcript.isEmpty,
            "lang": lang,
            "seconds": seconds,
            "on_device": onDevice,
            "segments": snap.segments,
            "summary_zh": snap.transcript.isEmpty
                ? "录音 \(seconds) 秒，未识别到语音。"
                : "识别结果：\(snap.transcript)",
        ]
        if let confidence = snap.confidence {
            data["confidence"] = confidence
        }
        if !onDevice {
            data["note"] = "该语言不支持离线识别，本次识别可能经 Apple 服务器处理。"
        }
        return NativeToolSupport.succeed(tool: tool, action: action,
                                  stdoutFd: stdoutFd, data: data, args: args)
    }

    private static let helpText = """
    apple-listen - Speech-to-text from the microphone (alias: apple-speech)

    USAGE:
      apple-listen [transcribe] [options]

    OPTIONS:
      --help, -h        Show this help message
      --compact         Minimize JSON output
      -q, --quiet       Output only data field
      --seconds <N>     Recording length, 1-30 (default: 5)
      --lang <code>     Recognition language (default: zh-CN, e.g. en-US)

    NOTES:
      Blocks for the recording window plus final-result delivery
      (hard deadline: seconds + 15). First use prompts for speech
      recognition and microphone permission. on_device:true means the
      audio never left the phone; otherwise recognition may use Apple's
      servers. Empty text with heard:false means no speech was detected.

    EXAMPLES:
      apple-listen
      apple-listen --seconds 10 --lang zh-CN -q
      apple-speech transcribe --seconds 3 --lang en-US

    """
}
