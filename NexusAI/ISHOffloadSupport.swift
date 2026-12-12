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
            // must not spin or wedge the guest thread forever.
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

    /// Run an async operation and block the guest thread until it calls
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

    // MARK: - Guest path translation

    /// Host directory backing the shared workspace (Documents/workspace),
    /// bind-mounted into the guest at /var/nexus and /root/workspace.
    /// Created on demand. Commands that export files (photos, vision
    /// input) resolve guest paths under these prefixes to host paths.
    static var workspaceHostURL: URL { cachedWorkspaceHostURL }

    /// Computed once: this was a createDirectory syscall on every
    /// access, including SwiftUI body evaluations that read it.
    /// The directory is also created by the bridge at boot; if it
    /// is deleted mid-session the guest bind mount is broken anyway.
    private static let cachedWorkspaceHostURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("workspace", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Translate a guest path to a host path when it lives under a known
    /// bind mount (/var/nexus, /root/workspace, /var/external). Returns
    /// nil for paths inside the fakefs rootfs (not directly host-visible).
    /// Note: offload argv absolute paths arrive already translated by the
    /// engine when they resolve through a bind mount; this is the fallback
    /// for relative or untranslated paths.
    ///
    /// Containment is checked AFTER standardizing AND resolving
    /// symlinks on both sides, with a trailing-slash boundary: the old
    /// bare hasPrefix(base.path) accepted a sibling like
    /// "workspace-evil" for base "workspace", and a symlink inside the
    /// workspace pointing outside escaped entirely. For a not-yet-
    /// existing leaf (output file), resolvingSymlinksInPath still
    /// resolves the existing parent chain, which is what matters.
    static func hostPath(forGuestPath path: String) -> String? {
        var prefixes: [(String, URL)] = [
            ("/var/nexus", workspaceHostURL),
            ("/root/workspace", workspaceHostURL),
        ]
        // The external folder bind (/var/external) was documented
        // above but never actually translated: every guest path
        // under it returned nil and callers reported the file
        // missing. Resolve it only while it is really mounted.
        if let external = ISHKernelBridge.workspaceExternalPath() {
            prefixes.append(("/var/external",
                             URL(fileURLWithPath: external,
                                 isDirectory: true)))
        }
        for (prefix, base) in prefixes {
            if path == prefix {
                return resolvedContained(base, in: base)
            }
            if path.hasPrefix(prefix + "/") {
                let rest = String(path.dropFirst(prefix.count + 1))
                return resolvedContained(
                    base.appendingPathComponent(rest), in: base)
            }
        }
        if path.hasPrefix("/") {
            // Already-translated host path (the engine rewrites
            // bind-mount argv paths before the handler sees them):
            // accept it only when it is contained in a known base,
            // with the same symlink-aware check. Anything else
            // absolute is inside the fakefs rootfs or outside our
            // mounts and stays unresolvable.
            let candidate = URL(fileURLWithPath: path)
            for (_, base) in prefixes {
                if let resolved = resolvedContained(candidate,
                                                     in: base) {
                    return resolved
                }
            }
            return nil
        }
        // Relative path: resolve inside the workspace. An empty or
        // "." path is the workspace itself.
        if path.isEmpty || path == "." {
            return resolvedContained(workspaceHostURL,
                                     in: workspaceHostURL)
        }
        return resolvedContained(
            workspaceHostURL.appendingPathComponent(path),
            in: workspaceHostURL)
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

    /// Unique file name for offload artifacts. Millisecond timestamps
    /// collide when two results are offloaded in the same millisecond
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
