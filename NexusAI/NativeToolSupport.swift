// NativeToolSupport.swift
// Desire — shared plumbing for native tools (Batch A).
//
// Every apple-* command follows the apple-weather conventions proven on
// device in build 13: JSON envelope {ok,tool,action,data,timestamp} on
// stdout, error envelope {ok:false,tool,action,error:{code,message},
// timestamp}, --help text on stderr with exit 0, --compact / -q --quiet
// flags, exit codes 0 ok / 1 operation failed or not found / 2 invalid
// args / 3 permission denied or capability unavailable / 4 timeout or
// network. Handlers run synchronously on the tool thread and cannot
// be killed by cancellation, so every wait must be bounded — use
// NativeToolSupport.awaitValue(deadline:) for async framework callbacks.
//
// Original code; CLI/JSON conventions mirror Open Minis so agent skills
// written against Minis keep working. No Minis source is reproduced.

import Foundation

enum NativeToolSupport {

    struct CommandError: Error {
        let code: String
        let exit: Int32
        let message: String
        init(_ code: String, _ exit: Int32, _ message: String) {
            self.code = code
            self.exit = exit
            self.message = message
        }
        static func invalidArgs(_ message: String) -> CommandError {
            CommandError("invalid_args", 2, message)
        }
        static func permissionDenied(_ message: String) -> CommandError {
            CommandError("permission_denied", 3, message)
        }
        static func unavailable(_ message: String) -> CommandError {
            CommandError("unavailable", 3, message)
        }
        static func notFound(_ message: String) -> CommandError {
            CommandError("not_found", 1, message)
        }
        static func failed(_ message: String) -> CommandError {
            CommandError("operation_failed", 1, message)
        }
        static func timeout(_ message: String) -> CommandError {
            CommandError("timeout", 4, message)
        }
    }

    // MARK: - Argument parsing

    struct Args {
        var positionals: [String] = []
        var flags: Set<String> = []
        var values: [String: String] = [:]
        var unknown: String? = nil
        var compact: Bool { flags.contains("--compact") }
        var quiet: Bool { flags.contains("-q") || flags.contains("--quiet") }
        var help: Bool { flags.contains("--help") || flags.contains("-h") }
        func value(_ names: String...) -> String? {
            for name in names { if let v = values[name] { return v } }
            return nil
        }
        func intValue(_ names: String..., default fallback: Int) -> Int {
            for name in names {
                if let v = values[name], let n = Int(v) { return n }
            }
            return fallback
        }
        func doubleValue(_ names: String...) -> Double? {
            for name in names {
                if let v = values[name], let n = Double(v) { return n }
            }
            return nil
        }
    }

    /// valueOptions: options that consume the next argument (e.g. "--limit").
    /// boolFlags: recognized switches. Anything else starting with "-" is
    /// reported via Args.unknown so the caller can fail with exit 2.
    /// "--" stops option parsing; a lone "-" is a positional (stdin marker).
    static func parse(_ arguments: [String],
                      valueOptions: Set<String> = [],
                      boolFlags: Set<String> = []) -> Args {
        var args = Args()
        let knownBool: Set<String> = boolFlags.union(
            ["--compact", "-q", "--quiet", "--help", "-h"])
        var i = 0
        var positionalOnly = false
        while i < arguments.count {
            let arg = arguments[i]
            if positionalOnly {
                args.positionals.append(arg)
            } else if arg == "--" {
                positionalOnly = true
            } else if valueOptions.contains(arg) {
                if i + 1 < arguments.count {
                    args.values[arg] = arguments[i + 1]
                    i += 1
                } else if args.unknown == nil {
                    args.unknown = arg + " 缺少参数值"
                }
            } else if let eq = arg.firstIndex(of: "="),
                      arg.hasPrefix("--"),
                      knownBool.contains(String(arg[..<eq])) {
                // --flag=true for a boolean flag: report it instead
                // of silently treating it as a positional argument.
                if args.unknown == nil { args.unknown = arg }
            } else if let eq = arg.firstIndex(of: "="),
                      arg.hasPrefix("--"),
                      valueOptions.contains(String(arg[..<eq])) {
                args.values[String(arg[..<eq])] =
                    String(arg[arg.index(after: eq)...])
            } else if knownBool.contains(arg) {
                args.flags.insert(arg)
            } else if arg.hasPrefix("-") && arg != "-" {
                if args.unknown == nil { args.unknown = arg }
            } else {
                args.positionals.append(arg)
            }
            i += 1
        }
        return args
    }

    // MARK: - Output

    static func isoNow() -> String { iso(Date()) }

    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    static func envelope(tool: String, action: String,
                         data: [String: Any]) -> [String: Any] {
        ["ok": true, "tool": tool, "action": action,
         "data": data, "timestamp": isoNow()]
    }

    /// Returns false when the payload was not JSON-serializable
    /// (NaN/Inf numbers, Date/URL values slipped into data): the
    /// internal_error envelope is emitted instead, and callers must
    /// not report success for it.
    @discardableResult
    static func emit(_ fd: Int32, _ body: [String: Any],
                     compact: Bool, quiet: Bool) -> Bool {
        // quiet: data only on success, error only on failure (Minis shape).
        let payload: Any = quiet ? (body["data"] ?? body["error"] ?? body)
                                 : body
        var options: JSONSerialization.WritingOptions = [.sortedKeys]
        if !compact { options.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(
                withJSONObject: payload, options: options) else {
            writeAll(fd, "{\"ok\":false,\"error\":{\"code\":\"internal_error\","
                         + "\"message\":\"JSON 序列化失败\"}}\n")
            return false
        }
        writeAll(fd, data)
        writeAll(fd, "\n")
        return true
    }

    /// Emit success envelope and return 0 (1 if serialization failed
    /// and an internal_error envelope went out instead).
    static func succeed(tool: String, action: String, stdoutFd: Int32,
                        data: [String: Any], args: Args) -> Int32 {
        emit(stdoutFd, envelope(tool: tool, action: action, data: data),
             compact: args.compact, quiet: args.quiet) ? 0 : 1
    }

    /// Emit error envelope and return the error's exit code.
    static func fail(tool: String, action: String,
                     stdoutFd: Int32, stderrFd: Int32,
                     error: CommandError, args: Args,
                     helpText: String? = nil) -> Int32 {
        if let helpText { writeAll(stderrFd, helpText) }
        let body: [String: Any] = [
            "ok": false,
            "tool": tool,
            "action": action,
            "error": ["code": error.code, "message": error.message],
            "timestamp": isoNow(),
        ]
        emit(stdoutFd, body, compact: args.compact, quiet: args.quiet)
        return error.exit
    }

    /// Standard preamble: returns an exit code if the invocation should
    /// stop here (--help or unknown option), nil to proceed.
    static func preamble(tool: String, action: String, args: Args,
                         stdoutFd: Int32, stderrFd: Int32,
                         helpText: String) -> Int32? {
        if args.help {
            writeAll(stderrFd, helpText)
            return 0
        }
        if let unknown = args.unknown {
            return fail(tool: tool, action: action, stdoutFd: stdoutFd,
                        stderrFd: stderrFd,
                        error: .invalidArgs("未知选项 '\(unknown)'。用 --help 查看详情。"),
                        args: args, helpText: helpText)
        }
        return nil
    }

    static func writeAll(_ fd: Int32, _ string: String) {
        writeAll(fd, Data(string.utf8))
    }

    static func writeAll(_ fd: Int32, _ data: Data) {
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            // Bounded: a non-blocking fd whose reader stopped draining
            // must not spin or wedge the tool thread forever.
            let deadline = Date().addingTimeInterval(5)
            while offset < data.count {
                // Deadline on every path: EINTR storms and
                // zero-length writes used to spin here unbounded.
                if Date() >= deadline { break }
                let written = Darwin.write(fd, base + offset,
                                           data.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written == 0 { break }
                if written < 0, errno == EINTR { continue }
                if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    if Date() >= deadline { break }
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT),
                                     revents: 0)
                    _ = Darwin.poll(&pfd, 1, 100)
                    continue
                }
                break
            }
        }
    }

    // MARK: - Bounded waiting for async framework callbacks

    /// Run an async operation and block the tool thread until it calls
    /// back or the deadline passes. The completion may fire late after a
    /// timeout; the box keeps state consistent either way. Callers must
    /// retain any delegate/manager objects until the callback fires or
    /// the deadline passes (keep a static "last waiter" if needed).
    private final class AwaitBox<T> {
        let semaphore = DispatchSemaphore(value: 0)
        var value: T?
        var finished = false
        let lock = NSLock()
        func complete(_ v: T) {
            lock.lock()
            if !finished {
                finished = true
                value = v
                semaphore.signal()
            }
            lock.unlock()
        }
    }

    static func awaitValue<T>(deadline: Date,
                              _ start: (@escaping (T) -> Void) -> Void) -> T? {
        let box = AwaitBox<T>()
        start { box.complete($0) }
        // A completion that already fired (synchronously, or while
        // start() itself blocked past the deadline) is a result,
        // not a timeout: check before discarding it.
        box.lock.lock()
        let already = box.value
        box.lock.unlock()
        if already != nil { return already }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { return nil }
        _ = box.semaphore.wait(timeout: .now() + remaining)
        box.lock.lock()
        defer { box.lock.unlock() }
        return box.value
    }

    /// Remaining seconds until deadline, clamped at 0.
    static func remaining(_ deadline: Date) -> TimeInterval {
        max(0, deadline.timeIntervalSinceNow)
    }

    // MARK: - App file paths

    /// App documents directory for tool files (attachments inbox,
    /// browser screenshots, photo exports, file_read/file_write).
    /// The physical folder keeps its pre-4.0 name so existing
    /// files survive the overwrite install; user-facing paths are
    /// relative (e.g. "inbox/photo.jpg").
    static var filesHostURL: URL { cachedFilesHostURL }

    private static let cachedFilesHostURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("workspace", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Resolve an app-relative file path to a host path, contained
    /// in filesHostURL after standardizing and resolving symlinks.
    /// Legacy pre-4.0 absolute prefixes in stored records/prompts
    /// are translated to the same directory so old attachments and
    /// image previews keep working; they are never advertised.
    static func hostPath(forAppPath path: String) -> String? {
        var relative = path.trimmingCharacters(in: .whitespaces)
        for prefix in ["/var/nexus", "/root/workspace"] {
            if relative == prefix { relative = "" }
            else if relative.hasPrefix(prefix + "/") {
                relative = String(relative.dropFirst(prefix.count + 1))
            }
        }
        if relative.hasPrefix("/") {
            // Absolute host path: accept only when contained.
            return resolvedContained(URL(fileURLWithPath: relative),
                                     in: filesHostURL)
        }
        if relative.isEmpty || relative == "." {
            return resolvedContained(filesHostURL, in: filesHostURL)
        }
        return resolvedContained(
            filesHostURL.appendingPathComponent(relative),
            in: filesHostURL)
    }

    /// Standardize + resolve symlinks, then require the result to be
    /// the base itself or strictly under base + "/".
    private static func resolvedContained(_ candidate: URL,
                                          in base: URL) -> String? {
        let resolvedBase = base.standardizedFileURL
            .resolvingSymlinksInPath().path
        let resolved = candidate.standardizedFileURL
            .resolvingSymlinksInPath().path
        if resolved == resolvedBase { return resolved }
        if resolved.hasPrefix(resolvedBase + "/") { return resolved }
        return nil
    }

    // MARK: - Collision-free file names

    /// Unique file name for tool artifacts. Millisecond timestamps
    /// collide when two results are produced in the same millisecond
    /// (parallel tool calls, retry loops) and silently overwrite each
    /// other; a UUID suffix cannot collide in practice.
    static func uniqueFileName(prefix: String = "",
                               extension ext: String = "") -> String {
        let stem = prefix.isEmpty
            ? UUID().uuidString
            : "\(prefix)-\(UUID().uuidString)"
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }
}

// MARK: - Direct native tool dispatcher (4.0)

/// Runs a native apple-* tool directly in-process. Handlers keep their proven synchronous
/// run(arguments:stdoutFd:stderrFd:) shape; the dispatcher feeds
/// them pipes, captures both streams concurrently (so a large
/// snapshot cannot deadlock on a full pipe buffer), and returns
/// the captured text. A handler cannot be killed once started,
/// so timeout/cancellation abandon the wait and discard the late
/// result; every handler bounds its own waits internally.
enum NativeToolDispatcher {

    struct Result: Sendable {
        var stdout: String
        var stderr: String
        var exitCode: Int32
        var timedOut: Bool = false
        var cancelled: Bool = false
        var truncated: Bool = false
        var isError: Bool { exitCode != 0 || timedOut || cancelled }
    }

    typealias Handler = ([String], Int32, Int32) -> Int32

    /// Every genuinely usable native tool, by its apple-* name.
    static let handlers: [String: Handler] = [
        "apple-weather": NativeWeatherCommand.run,
        "apple-calendar": NativeCalendarCommand.run,
        "apple-reminders": NativeRemindersCommand.run,
        "apple-contacts": NativeContactsCommand.run,
        "apple-speak": NativeSpeakCommand.run,
        "apple-clipboard": NativeClipboardCommand.run,
        "apple-location": NativeLocationCommand.run,
        "apple-photos": NativePhotosCommand.run,
        "apple-notes": NativeNotesCommand.run,
        "apple-mail": NativeMailCommand.run,
        "apple-message": NativeMessageCommand.run,
        "apple-call": NativeCallCommand.run,
        "apple-torch": NativeTorchCommand.run,
        "apple-battery": NativeBatteryCommand.run,
        "apple-brightness": NativeBrightnessCommand.run,
        "apple-wifi": NativeWifiCommand.run,
        "apple-files": NativeFilesCommand.run,
        "apple-camera": NativeCameraCommand.run,
        "apple-qr": NativeQRCommand.run,
        "apple-translate": NativeTranslateCommand.run,
        "apple-shortcuts": NativeShortcutsCommand.run,
        "apple-music": NativeMusicCommand.run,
        "apple-vision": NativeVisionCommand.run,
        "apple-maps": NativeMapsCommand.run,
        "apple-alarm": NativeAlarmCommand.run,
        "apple-bluetooth": NativeBluetoothCommand.run,
        "apple-listen": NativeListenCommand.run,
        "apple-speech": NativeListenCommand.run,
        "apple-health": NativeHealthCommand.run,
        "apple-healthkit": NativeHealthCommand.run,
        "apple-home": NativeHomeCommand.run,
        "apple-homekit": NativeHomeCommand.run,
        "apple-nfc": NativeNFCCommand.run,
        "browser-use": NativeBrowserCommand.run,
    ]

    static var toolNames: [String] { handlers.keys.sorted() }

    private final class CaptureBox: @unchecked Sendable {
        let lock = NSLock()
        var stdout = Data()
        var stderr = Data()
        var truncated = false
        var finished = false
        var exitCode: Int32 = -1
        let done = DispatchSemaphore(value: 0)
        static let cap = 1024 * 1024

        func append(_ data: Data, isStdout: Bool) {
            lock.lock()
            if isStdout {
                if stdout.count < Self.cap {
                    stdout.append(data.prefix(Self.cap - stdout.count))
                }
                if stdout.count >= Self.cap { truncated = true }
            } else {
                if stderr.count < Self.cap {
                    stderr.append(data.prefix(Self.cap - stderr.count))
                }
                if stderr.count >= Self.cap { truncated = true }
            }
            lock.unlock()
        }

        func finish(exitCode: Int32) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            self.exitCode = exitCode
            lock.unlock()
            done.signal()
        }

        func snapshot(timedOut: Bool, cancelled: Bool) -> Result {
            lock.lock()
            defer { lock.unlock() }
            return Result(
                stdout: String(decoding: stdout, as: UTF8.self),
                stderr: String(decoding: stderr, as: UTF8.self),
                exitCode: finished ? exitCode : -1,
                timedOut: timedOut, cancelled: cancelled,
                truncated: truncated)
        }
    }

    static func run(tool: String, arguments: [String],
                    timeout: TimeInterval = 120) async -> Result {
        guard let handler = handlers[tool] else {
            return Result(
                stdout: "", stderr: "未知原生工具：\(tool)",
                exitCode: 2)
        }
        let box = CaptureBox()
        let outPipe = Pipe()
        let errPipe = Pipe()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { box.append(data, isStdout: true) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { box.append(data, isStdout: false) }
        }
        let outFD = outPipe.fileHandleForWriting.fileDescriptor
        let errFD = errPipe.fileHandleForWriting.fileDescriptor
        DispatchQueue.global(qos: .userInitiated).async {
            let code = handler(arguments, outFD, errFD)
            // Close write ends so readers see EOF, then finish.
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            // Give readability handlers a beat to drain.
            Thread.sleep(forTimeInterval: 0.05)
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            box.finish(exitCode: code)
        }
        let bounded = timeout.isFinite
            ? min(300, max(1, timeout)) : 120
        let waitBox = WaitBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waitBox.set(continuation)
                DispatchQueue.global(qos: .utility).async {
                    let wait = box.done.wait(
                        timeout: .now() + bounded)
                    if wait == .timedOut {
                        waitBox.resume(box.snapshot(
                            timedOut: true, cancelled: false))
                    } else {
                        waitBox.resume(box.snapshot(
                            timedOut: false, cancelled: false))
                    }
                }
            }
        } onCancel: {
            // The handler itself cannot be killed once started;
            // stop waiting now and discard its late result.
            waitBox.resume(box.snapshot(
                timedOut: false, cancelled: true))
        }
    }

    /// Continuation that resumes exactly once, whichever of
    /// finish / timeout / cancellation arrives first.
    private final class WaitBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation:
            CheckedContinuation<Result, Never>?
        private var pending: Result?

        func set(_ continuation: CheckedContinuation<Result, Never>) {
            lock.lock()
            if let pending {
                self.pending = nil
                lock.unlock()
                continuation.resume(returning: pending)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func resume(_ result: Result) {
            lock.lock()
            if let continuation {
                self.continuation = nil
                lock.unlock()
                continuation.resume(returning: result)
            } else if pending == nil {
                pending = result
                lock.unlock()
            } else {
                lock.unlock()
            }
        }
    }

    /// Human-readable rendering of a tool result: never raw JSON.
    /// Prefers the envelope's summary_zh, then error message,
    /// then plain fields; falls back to plain stdout/stderr.
    static func humanText(_ result: Result) -> String {
        let stdout = result.stdout.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let data = stdout.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data),
           let envelope = object as? [String: Any] {
            if let error = envelope["error"] as? [String: Any],
               let message = error["message"] as? String,
               !message.isEmpty {
                return message
            }
            if let payload = envelope["data"] as? [String: Any] {
                for key in ["summary_zh", "summary", "text",
                            "message"] {
                    if let value = payload[key] as? String,
                       !value.isEmpty {
                        return value
                    }
                }
                let lines = payload.keys.sorted().compactMap {
                    key -> String? in
                    guard let value = payload[key],
                          !(value is NSNull) else { return nil }
                    if let text = value as? String {
                        return "\(key)：\(text)"
                    }
                    if let number = value as? NSNumber {
                        return "\(key)：\(number.stringValue)"
                    }
                    if let list = value as? [Any] {
                        let items = list.compactMap {
                            ($0 as? String)
                                ?? ($0 as? NSNumber)?.stringValue
                        }
                        return items.isEmpty
                            ? nil
                            : "\(key)：\(items.joined(separator: "、"))"
                    }
                    return nil
                }
                if !lines.isEmpty {
                    return lines.joined(separator: "\n")
                }
            }
            if envelope["ok"] as? Bool == true {
                return "已完成。"
            }
        }
        if !stdout.isEmpty { return stdout }
        let stderr = result.stderr.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !stderr.isEmpty { return stderr }
        return result.isError ? "执行失败。" : "已完成，无输出。"
    }
}
