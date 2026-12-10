// ISHOffloadSupport.swift
// NexusAI — shared plumbing for native offload commands (Batch A).
//
// Every apple-* command follows the apple-weather conventions proven on
// device in build 13: JSON envelope {ok,tool,action,data,timestamp} on
// stdout, error envelope {ok:false,tool,action,error:{code,message},
// timestamp}, --help text on stderr with exit 0, --compact / -q --quiet
// flags, exit codes 0 ok / 1 operation failed or not found / 2 invalid
// args / 3 permission denied or capability unavailable / 4 timeout or
// network. Handlers run synchronously on the guest task thread and cannot
// be killed by guest signals, so every wait must be bounded — use
// ISHOffload.awaitValue(deadline:) for async framework callbacks.
//
// Original code; CLI/JSON conventions mirror Open Minis so agent skills
// written against Minis keep working. No Minis source is reproduced.

import Foundation

enum ISHOffload {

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

    static func emit(_ fd: Int32, _ body: [String: Any],
                     compact: Bool, quiet: Bool) {
        // quiet: data only on success, error only on failure (Minis shape).
        let payload: Any = quiet ? (body["data"] ?? body["error"] ?? body)
                                 : body
        var options: JSONSerialization.WritingOptions = [.sortedKeys]
        if !compact { options.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(
                withJSONObject: payload, options: options) else {
            writeAll(fd, "{\"ok\":false,\"error\":{\"code\":\"internal_error\","
                         + "\"message\":\"JSON 序列化失败\"}}\n")
            return
        }
        writeAll(fd, data)
        writeAll(fd, "\n")
    }

    /// Emit success envelope and return 0.
    static func succeed(tool: String, action: String, stdoutFd: Int32,
                        data: [String: Any], args: Args) -> Int32 {
        emit(stdoutFd, envelope(tool: tool, action: action, data: data),
             compact: args.compact, quiet: args.quiet)
        return 0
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
            while offset < data.count {
                let written = Darwin.write(fd, base + offset,
                                           data.count - offset)
                if written <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += written
            }
        }
    }

    // MARK: - Bounded waiting for async framework callbacks

    /// Run an async operation and block the guest thread until it calls
    /// back or the deadline passes. The completion may fire late after a
    /// timeout; the box keeps state consistent either way. Callers must
    /// retain any delegate/manager objects until the callback fires or
    /// the deadline passes (keep a static "last waiter" if needed).
    static func awaitValue<T>(deadline: Date,
                              _ start: (@escaping (T) -> Void) -> Void) -> T? {
        final class Box {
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
        let box = Box()
        start { box.complete($0) }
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

    // MARK: - Guest path translation

    /// Host directory backing the shared workspace (Documents/workspace),
    /// bind-mounted into the guest at /var/nexus and /root/workspace.
    /// Created on demand. Commands that export files (photos, vision
    /// input) resolve guest paths under these prefixes to host paths.
    static var workspaceHostURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("workspace", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    /// Translate a guest path to a host path when it lives under a known
    /// bind mount (/var/nexus, /root/workspace, /var/external). Returns
    /// nil for paths inside the fakefs rootfs (not directly host-visible).
    /// Note: offload argv absolute paths arrive already translated by the
    /// engine when they resolve through a bind mount; this is the fallback
    /// for relative or untranslated paths.
    static func hostPath(forGuestPath path: String) -> String? {
        let prefixes: [(String, URL)] = [
            ("/var/nexus", workspaceHostURL),
            ("/root/workspace", workspaceHostURL),
        ]
        for (prefix, base) in prefixes {
            if path == prefix { return base.path }
            if path.hasPrefix(prefix + "/") {
                let rest = String(path.dropFirst(prefix.count + 1))
                // Reject traversal outside the shared folder.
                let joined = base.appendingPathComponent(rest)
                    .standardizedFileURL
                if joined.path.hasPrefix(base.standardizedFileURL.path) {
                    return joined.path
                }
                return nil
            }
        }
        if path.hasPrefix("/") { return nil }
        // Relative path: resolve inside the workspace.
        let joined = workspaceHostURL.appendingPathComponent(path)
            .standardizedFileURL
        if joined.path.hasPrefix(workspaceHostURL.standardizedFileURL.path) {
            return joined.path
        }
        return nil
    }
}
