//
//  ISHSandbox.swift
//  NexusAI
//
//  Swift facade over the ish-arm64 kernel bridge (ISHKernelBridge, ObjC,
//  exposed through the bridging header). Gives the rest of the app one
//  small, safe entry point for running shell commands inside the embedded
//  Alpine sandbox.
//
//  Design notes
//  ------------
//  * Lazy boot: nothing happens at app launch. The rootfs install and the
//    kernel boot run on the first exec() call, so users who never touch the
//    sandbox pay nothing (no install time, no resident kernel).
//  * Strictly serial: every operation (install, boot, execute) runs on one
//    FIFO DispatchQueue. The iSH kernel is a single in-process guest; two
//    commands at once would interleave on the same guest state, and the
//    bridge's executeCommand is blocking by contract. One queue also means
//    boot can never block the main thread, and the boot state machine below
//    needs no locks — it is only ever touched on this queue.
//  * Jetsam rationale: the target device is a 4 GB iPhone 12. The kernel,
//    the guest address space and the app itself share one process and one
//    memory budget; a memory-hungry guest command can get the whole app
//    jetsam-killed. Serial execution (one command at a time), a hard
//    per-stream byte cap at the bridge, and a clamped timeout are the
//    guardrails that keep a runaway command from taking the app down with
//    it more often than strictly necessary.
//  * Sticky failure: kernel boot is irreversible. If install or boot fails
//    halfway, the guest may be left half-mounted, and retrying boot in the
//    same process is unsafe. So the first failure is remembered forever
//    (for this process) and every later exec() fails fast with the same
//    message, telling the user to restart the app.
//

import Foundation

/// Result of one sandbox command, shaped for model consumption: text is
/// already lossy-decoded and char-truncated (see ISHSandbox).
struct ShellResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int
    let timedOut: Bool
    let durationMs: Int
    /// True if either stream was truncated, at the bridge byte cap or at
    /// the model-visible char cap.
    let truncated: Bool
}

/// Errors that prevent a command from running at all. A command that ran
/// and failed (non-zero exit, timeout, even launch failure) is NOT an
/// error here — it comes back as a ShellResult so the model sees it as
/// data. All messages are user-facing Chinese.
enum SandboxError: LocalizedError {
    /// Rootfs install failed; payload is the underlying message.
    case rootfsInstallFailed(String)
    /// Kernel boot failed; payload is the underlying message.
    case kernelBootFailed(String)
    /// A previous install/boot failure is sticky for this process.
    /// Payload is the full user-facing message, including the
    /// restart-the-app instruction.
    case stickyFailure(String)

    var errorDescription: String? {
        switch self {
        case .rootfsInstallFailed(let message):
            return "沙盒文件系统安装失败：\(message)"
        case .kernelBootFailed(let message):
            return "沙盒内核启动失败：\(message)"
        case .stickyFailure(let message):
            return message
        }
    }
}

/// Execution event for observers (Batch D PiP terminal preview).
/// The executor is batch — output only exists when a command finishes —
/// so `started` carries no output and `finished` carries stream tails.
struct SandboxEvent {
    enum Kind { case started, finished }
    let kind: Kind
    let command: String
    let exitCode: Int?
    let stdoutTail: String
    let stderrTail: String
    let durationMs: Int?
}

final class ISHSandbox {

    static let shared = ISHSandbox()

    /// Event observers, called on the sandbox serial queue (hop to main
    /// for UI). Registration is append-only; observers live for the
    /// process lifetime (PiP preview registers once).
    private var eventObservers: [(SandboxEvent) -> Void] = []
    private let observerLock = NSLock()

    func addEventObserver(_ observer: @escaping (SandboxEvent) -> Void) {
        observerLock.lock()
        eventObservers.append(observer)
        observerLock.unlock()
    }

    private func emit(_ event: SandboxEvent) {
        observerLock.lock()
        let observers = eventObservers
        observerLock.unlock()
        observers.forEach { $0(event) }
    }

    /// Per-stream byte cap handed to the bridge. Anything beyond this is
    /// discarded by the bridge (tail dropped) and flagged as truncated.
    private static let outputCapBytes = 256 * 1024

    /// Model-visible char caps. stdout gets the larger budget because that
    /// is where command output the model reasons about lives; stderr is
    /// mostly diagnostics.
    private static let stdoutCharCap = 6000
    private static let stderrCharCap = 2000

    /// The one queue everything runs on. FIFO, so commands execute in the
    /// order they were submitted.
    private let queue = DispatchQueue(label: "com.example.nexusai.ish.serial",
                                      qos: .userInitiated)

    /// Boot state machine. Accessed ONLY on `queue` — no locks needed.
    private enum BootState {
        case notBooted
        case booted
        /// Sticky: payload is the full user-facing failure message.
        case failed(String)
    }
    private var bootState: BootState = .notBooted

    private init() {}

    /// Run a shell command in the sandbox, booting it lazily on first use.
    ///
    /// - Parameters:
    ///   - command: shell command line, passed to the guest shell as-is.
    ///   - timeout: seconds before the bridge kills the command. Clamped
    ///     to 1...300; callers normally pass 60.
    ///   - completion: called on the sandbox's serial queue, NOT the main
    ///     queue. Hop queues yourself if you need UI updates.
    func exec(command: String,
              timeout: TimeInterval,
              completion: @escaping (Result<ShellResult, SandboxError>) -> Void) {
        queue.async { [self] in
            // Sticky failure: fail fast, same message every time.
            if case .failed(let message) = bootState {
                completion(.failure(.stickyFailure(message)))
                return
            }

            if case .notBooted = bootState {
                if let error = bootLocked() {
                    completion(.failure(error))
                    return
                }
            }

            let clampedTimeout = min(max(timeout, 1), 300)
            emit(SandboxEvent(kind: .started, command: command,
                              exitCode: nil, stdoutTail: "",
                              stderrTail: "", durationMs: nil))
            let raw = ISHKernelBridge.shared().executeCommand(
                command,
                timeout: clampedTimeout,
                outputCap: UInt(Self.outputCapBytes))

            var stderrText = String(decoding: raw.stderrData, as: UTF8.self)
            if raw.launchFailed {
                // Deliberate choice: launch failure is .success data, not
                // .failure. The kernel is up; only this command could not
                // start. Returning it as a ShellResult (exitCode -1, note
                // prepended to stderr) lets the model see what happened and
                // react, instead of the call vanishing into an error path
                // the model never reads.
                stderrText = "沙盒启动命令失败（exitCode=-1）\n" + stderrText
            }

            let stdout = Self.truncateForModel(
                String(decoding: raw.stdoutData, as: UTF8.self),
                cap: Self.stdoutCharCap)
            let stderr = Self.truncateForModel(stderrText,
                                               cap: Self.stderrCharCap)

            let result = ShellResult(
                stdout: stdout.text,
                stderr: stderr.text,
                exitCode: Int(raw.exitCode),
                timedOut: raw.timedOut,
                durationMs: Int(raw.durationMs),
                truncated: raw.stdoutTruncated || raw.stderrTruncated
                    || stdout.truncated || stderr.truncated)
            emit(SandboxEvent(kind: .finished, command: command,
                              exitCode: result.exitCode,
                              stdoutTail: String(result.stdout.suffix(2000)),
                              stderrTail: String(result.stderr.suffix(1000)),
                              durationMs: result.durationMs))
            completion(.success(result))
        }
    }

    /// Boot the kernel if needed (for the interactive PTY terminal,
    /// which then talks to ISHKernelBridge directly — a terminal session
    /// is long-lived and must not occupy this serial queue).
    /// Completion is called on the sandbox queue.
    func ensureBooted(completion: @escaping (Result<Void, SandboxError>) -> Void) {
        queue.async { [self] in
            if case .failed(let message) = bootState {
                completion(.failure(.stickyFailure(message)))
                return
            }
            if case .notBooted = bootState {
                if let error = bootLocked() {
                    completion(.failure(error))
                    return
                }
            }
            completion(.success(()))
        }
    }

    /// Install the rootfs (if needed) and boot the kernel.
    /// Must be called on `queue`. Returns nil on success; on failure,
    /// records the sticky state and returns the error to deliver.
    private func bootLocked() -> SandboxError? {
        do {
            try ISHRootfsManager.shared.installIfNeeded()
        } catch {
            return recordStickyFailure(
                SandboxError.rootfsInstallFailed(error.localizedDescription))
        }

        do {
            try ISHKernelBridge.shared().boot(
                withRootPath: ISHRootfsManager.shared.rootfsPath.path)
        } catch {
            return recordStickyFailure(
                SandboxError.kernelBootFailed(error.localizedDescription))
        }

        bootState = .booted
        return nil
    }

    /// Remember the failure for the rest of the process and build the
    /// user-facing message. Boot is irreversible and a half-mounted guest
    /// is unsafe to retry, so the only recovery offered is an app restart.
    private func recordStickyFailure(_ error: SandboxError) -> SandboxError {
        let message = (error.errorDescription ?? "沙盒启动失败")
            + "。沙盒在本进程内无法重试，请完全退出并重新打开 NexusAI 后再试。"
        bootState = .failed(message)
        return .stickyFailure(message)
    }

    /// Char-cap a stream for the model: if over the cap, keep the head
    /// half and the tail half (the start usually says what ran, the end
    /// usually says how it finished) joined by a visible marker.
    private static func truncateForModel(_ text: String, cap: Int)
        -> (text: String, truncated: Bool)
    {
        guard text.count > cap else { return (text, false) }
        let half = cap / 2
        let head = text.prefix(half)
        let tail = text.suffix(cap - half)
        return ("\(head)\n…[输出过长，已截断]…\n\(tail)", true)
    }
}
