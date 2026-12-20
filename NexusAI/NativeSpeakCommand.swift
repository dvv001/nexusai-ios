// NativeSpeakCommand.swift
// Desire — `apple-speak` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-speak (speak/stop/status,
// --lang/--rate, JSON envelope, --help on stderr, exit codes 0/1/2/3/4);
// original code, no Minis source reproduced.
//
// Threading/deadline: run(...) blocks the tool thread. Default mode
// starts speech and returns immediately (the synthesizer is a retained
// static, so the utterance survives the command returning). --wait blocks
// until the utterance finishes, hard-capped at 60 s; on cap expiry the
// command still returns ok with completed:false (speech keeps playing).
// No permission needed. Audio session follows the NativeBridge speak
// pattern proven on device: .playback + .spokenAudio + .duckOthers so the
// silent switch does not mute speech.

import AVFoundation
import Foundation

@objc public final class NativeSpeakCommand: NSObject {

    private static let tool = "apple-speak"

    /// Retained for the life of the process: a deallocated synthesizer
    /// stops mid-utterance, and default mode returns while still speaking.
    private static let synthesizer = AVSpeechSynthesizer()
    private static let waiter = FinishWaiter()

    private final class FinishWaiter: NSObject, AVSpeechSynthesizerDelegate {
        private let lock = NSLock()
        private var semaphore: DispatchSemaphore?
        private var finishedUtterance: AVSpeechUtterance?

        func arm() -> DispatchSemaphore {
            lock.lock(); defer { lock.unlock() }
            let sem = DispatchSemaphore(value: 0)
            semaphore = sem
            finishedUtterance = nil
            return sem
        }

        var lastFinished: AVSpeechUtterance? {
            lock.lock(); defer { lock.unlock() }
            return finishedUtterance
        }

        private func signal(_ utterance: AVSpeechUtterance) {
            lock.lock()
            finishedUtterance = utterance
            let sem = semaphore
            semaphore = nil
            lock.unlock()
            sem?.signal()
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                               didFinish utterance: AVSpeechUtterance) {
            signal(utterance)
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                               didCancel utterance: AVSpeechUtterance) {
            signal(utterance)
        }
    }

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments,
                                    valueOptions: ["--lang", "--rate"],
                                    boolFlags: ["--wait"])
        let first = args.positionals.first
        let action = (first == "stop" || first == "status") ? first! : "speak"
        if let stop = NativeToolSupport.preamble(tool: tool, action: action,
                                          args: args, stdoutFd: stdoutFd,
                                          stderrFd: stderrFd,
                                          helpText: helpText) {
            return stop
        }

        switch action {
        case "stop":
            let wasSpeaking = synthesizer.isSpeaking
            DispatchQueue.main.async {
                synthesizer.stopSpeaking(at: .immediate)
            }
            return NativeToolSupport.succeed(
                tool: tool, action: action, stdoutFd: stdoutFd,
                data: ["stopped": wasSpeaking, "speaking": false,
                       "summary_zh": wasSpeaking ? "已停止朗读。" : "当前没有在朗读。"],
                args: args)
        case "status":
            let speaking = synthesizer.isSpeaking
            return NativeToolSupport.succeed(
                tool: tool, action: action, stdoutFd: stdoutFd,
                data: ["speaking": speaking, "paused": synthesizer.isPaused,
                       "summary_zh": speaking ? "正在朗读。" : "当前没有朗读。"],
                args: args)
        default:
            break
        }

        let text = args.positionals.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs("缺少要朗读的文本。用法：apple-speak <文本> [--lang zh-CN] [--rate 0.5] [--wait]"),
                args: args, helpText: helpText)
        }
        let lang = args.value("--lang") ?? "zh-CN"
        var rate = args.doubleValue("--rate") ?? 0.5
        guard rate > 0, rate <= 1 else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs("--rate 必须在 (0, 1] 之间（默认 0.5）。"),
                args: args)
        }
        rate = min(max(rate, Double(AVSpeechUtteranceMinimumSpeechRate)),
                   Double(AVSpeechUtteranceMaximumSpeechRate))
        let wait = args.flags.contains("--wait")

        let utterance = AVSpeechUtterance(string: text)
        let voice = AVSpeechSynthesisVoice(language: lang)
        utterance.voice = voice
        utterance.rate = Float(rate)

        synthesizer.delegate = waiter
        let sem = wait ? waiter.arm() : nil
        DispatchQueue.main.async {
            // .soloAmbient (the default) is muted by the silent switch;
            // .playback ignores it, .spokenAudio is TTS-tuned, duckOthers
            // lowers other audio instead of stopping it.
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio,
                                     options: [.duckOthers])
            try? session.setActive(true, options: [])
            synthesizer.speak(utterance)
        }

        var completed = false
        if let sem {
            // Bounded wait: a native handler cannot be signal-killed, so
            // never block the tool thread past 60 s for one utterance.
            completed = sem.wait(timeout: .now() + 60) == .success
                && waiter.lastFinished === utterance
            if completed {
                DispatchQueue.main.async {
                    try? AVAudioSession.sharedInstance()
                        .setActive(false, options: [.notifyOthersOnDeactivation])
                }
            }
        }

        var data: [String: Any] = [
            "speaking": !completed,
            "text_chars": text.count,
            "lang": lang,
            "rate": rate,
            "waited": wait,
            "voice_found": voice != nil,
            "summary_zh": wait
                ? (completed ? "朗读完成（共 \(text.count) 字）。"
                             : "朗读超过 60 秒等待上限，仍在继续播放。")
                : "开始朗读（共 \(text.count) 字）。",
        ]
        if wait { data["completed"] = completed }
        if voice == nil {
            data["note"] = "未找到语言 \(lang) 的语音，已用系统默认语音朗读。"
        }
        return NativeToolSupport.succeed(tool: tool, action: action,
                                  stdoutFd: stdoutFd, data: data, args: args)
    }

    private static let helpText = """
    apple-speak - Speak text aloud (AVSpeechSynthesizer)

    USAGE:
      apple-speak <text...> [options]
      apple-speak stop
      apple-speak status

    OPTIONS:
      --help, -h        Show this help message
      --compact         Minimize JSON output
      -q, --quiet       Output only data field
      --lang <code>     Voice language (default: zh-CN, e.g. en-US, zh-HK)
      --rate <0-1>      Speech rate (default: 0.5)
      --wait            Block until speech finishes (max 60s wait)

    NOTES:
      Default mode returns immediately with speaking:true; speech continues
      in the background. Use --wait when the next step must not overlap the
      voice. Long text is queued as one utterance; `apple-speak stop`
      interrupts it.

    EXAMPLES:
      apple-speak 你好，世界
      apple-speak --lang en-US --rate 0.45 --wait "Task finished"
      apple-speak stop

    """
}
