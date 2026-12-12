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
//  * Strictly serial execution: one command at a time on one FIFO queue.
//    The iSH kernel is a single in-process guest; two commands at once
//    would interleave on the same guest state, and the bridge's
//    executeCommand is blocking by contract.
//  * Cancellable, backpressured queue: exec() returns a handle. A job
//    still queued can be cancelled and is removed without ever running;
//    cancelling the running job asks the bridge to kill its process
//    group. The pending queue is capped — past the cap, submissions fail
//    fast instead of piling up behind a 300 s command. The timeout
//    budget includes queue wait: a job that cannot even start within
//    its budget completes as timed-out without running, and a job that
//    waited gets only the remaining budget to execute (first-boot time
//    is excluded from the deduction, with a floor, so the one-time
//    rootfs install cannot eat the first command's whole budget).
//  * Boot is coordinated separately from the exec queue: ensureBooted
//    answers immediately once booted (it used to queue behind a running
//    300 s command, so opening the terminal could hang for minutes),
//    and waiters during an in-progress boot get their own deadline.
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
    /// Bridge execution time only; queue wait and first-boot time
    /// are not included.
    let durationMs: Int
    /// True if either stream was truncated, at the bridge byte cap or at
    /// the model-visible char cap.
    let truncated: Bool
    /// True when the job was cancelled (queued: never ran; running:
    /// process group killed).
    var cancelled: Bool = false
    /// True when a resource limit (process count / disk quota) stopped
    /// or refused the command; details are appended to stderr.
    var resourceLimited: Bool = false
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
    /// Pending-queue cap reached; submission refused (backpressure).
    case queueFull
    /// Boot did not finish within the caller's deadline. Boot itself
    /// continues in the background; a later call may succeed.
    case bootTimeout

    var errorDescription: String? {
        switch self {
        case .rootfsInstallFailed(let message):
            return "沙盒文件系统安装失败：\(message)"
        case .kernelBootFailed(let message):
            return "沙盒内核启动失败：\(message)"
        case .stickyFailure(let message):
            return message
        case .queueFull:
            return "沙盒命令队列已满，请等当前命令结束后再试。"
        case .bootTimeout:
            return "沙盒启动超时（仍在后台启动），请稍后再试。"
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

/// Cancellation handle for one exec() submission.
final class SandboxExecHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelAction: (() -> Void)?
    private var cancelledFlag = false
    /// Safe to read from any thread (the flag is lock-guarded; a
    /// plain stored property read raced with cancel()'s write).
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledFlag
    }

    fileprivate func setCancelAction(_ action: @escaping () -> Void) {
        lock.lock()
        cancelAction = action
        let already = cancelledFlag
        lock.unlock()
        if already { action() }
    }

    /// Queued job: removed, never runs, completion fires promptly with
    /// a cancelled ShellResult. Running job: the bridge kills the
    /// process group and the completion fires with the partial output.
    /// Cancelling twice, or after completion, is a no-op.
    func cancel() {
        lock.lock()
        if cancelledFlag { lock.unlock(); return }
        cancelledFlag = true
        let action = cancelAction
        lock.unlock()
        action?()
    }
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

    /// Backpressure: at most this many jobs may wait behind the running
    /// one. Agent loops submit serially, so hitting this means a stuck
    /// command plus a retry storm — failing fast is the honest answer.
    private static let maxPendingJobs = 8

    /// The one queue commands execute on. FIFO.
    private let queue = DispatchQueue(label: "com.example.nexusai.ish.serial",
                                      qos: .userInitiated)

    // MARK: - Boot coordination (independent of the exec queue)

    private enum BootState {
        case notBooted
        case booting
        case booted
        /// Sticky: payload is the full user-facing failure message.
        case failed(String)
    }
    private var bootState: BootState = .notBooted
    private let bootCondition = NSCondition()
    private var bootWaiters: [(id: UUID,
                               completion: (Result<Void, SandboxError>) -> Void)] = []

    private init() {}

    /// Claim boot ownership or report the current state. Returns:
    /// nil = already booted; .some(error) = sticky failure;
    /// .bootingByOther = wait; .claimed = caller must boot.
    private enum BootClaim { case booted, failed(SandboxError), byOther, claimed }
    private func claimBoot() -> BootClaim {
        bootCondition.lock()
        defer { bootCondition.unlock() }
        switch bootState {
        case .booted: return .booted
        case .failed(let message): return .failed(.stickyFailure(message))
        case .booting: return .byOther
        case .notBooted:
            bootState = .booting
            return .claimed
        }
    }

    /// Perform install+boot. Only the claim owner calls this, on a
    /// background queue (exec queue or boot queue). Publishes the
    /// outcome and wakes every waiter exactly once.
    private func performBoot() -> SandboxError? {
        var failure: SandboxError?
        do {
            try ISHRootfsManager.shared.installIfNeeded()
        } catch {
            failure = .rootfsInstallFailed(error.localizedDescription)
        }
        if failure == nil {
            do {
                try ISHKernelBridge.shared().boot(
                    withRootPath: ISHRootfsManager.shared.rootfsPath.path)
            } catch {
                failure = .kernelBootFailed(error.localizedDescription)
            }
        }
        if failure == nil {
            // Restore the persisted proxy routing after an app
            // restart: guestEnvironment() is cache-only and returns
            // [] until the first apply(), so without this the guest
            // would silently connect direct. Runs once (claim owner
            // only), on this background queue, before .booted is
            // published — so the first exec/PTY shell already sees
            // the proxied environment. Failure is non-fatal: boot
            // still succeeds and the guest just stays direct until
            // the next nexus-proxy change re-applies.
            _ = try? ISHProxySupport.apply()
        }
        bootCondition.lock()
        let waiters = bootWaiters
        bootWaiters.removeAll()
        if let failure {
            // Boot is irreversible and a half-mounted guest is unsafe
            // to retry; the only recovery offered is an app restart.
            let message = (failure.errorDescription ?? "沙盒启动失败")
                + "。沙盒在本进程内无法重试，请完全退出并重新打开 NexusAI 后再试。"
            bootState = .failed(message)
            bootCondition.broadcast()
            bootCondition.unlock()
            waiters.forEach { $0.completion(.failure(.stickyFailure(message))) }
            return .stickyFailure(message)
        }
        bootState = .booted
        bootCondition.broadcast()
        bootCondition.unlock()
        waiters.forEach { $0.completion(.success(())) }
        return nil
    }

    /// Blocking boot for the exec queue: claim, wait for another
    /// booter, or boot inline. Waiting is bounded by `deadline`;
    /// on expiry the boot continues without us.
    private func bootBlocking(deadline: Date) -> SandboxError? {
        switch claimBoot() {
        case .booted: return nil
        case .failed(let error): return error
        case .claimed: return performBoot()
        case .byOther:
            bootCondition.lock()
            while case .booting = bootState {
                if !bootCondition.wait(until: deadline) { break }
            }
            let state = bootState
            bootCondition.unlock()
            switch state {
            case .booted: return nil
            case .failed(let message): return .stickyFailure(message)
            default: return .bootTimeout
            }
        }
    }

    /// Boot the kernel if needed (for the interactive PTY terminal,
    /// which then talks to ISHKernelBridge directly — a terminal session
    /// is long-lived and must not occupy the exec queue).
    ///
    /// Never queues behind a running command: if the kernel is already
    /// booted this completes immediately on the caller's queue. During
    /// an in-progress boot the waiter gets its own deadline instead of
    /// hanging until some 300 s command finishes. Completion queue is
    /// unspecified (boot queue / timer queue); hop for UI.
    func ensureBooted(timeout: TimeInterval = 120,
                      completion: @escaping (Result<Void, SandboxError>) -> Void) {
        // A NaN/infinite timeout would poison the asyncAfter
        // deadlines below; clamp to a sane finite budget.
        let timeout = timeout.isFinite
            ? min(max(timeout, 1), 600) : 120
        switch claimBoot() {
        case .booted:
            completion(.success(()))
        case .failed(let error):
            completion(.failure(error))
        case .claimed:
            // The claimer gets the same deadline discipline as waiters:
            // boot continues in the background past it, but this
            // caller is not hung indefinitely. Exactly-once via lock.
            let onceLock = NSLock()
            var completed = false
            let completeOnce: (Result<Void, SandboxError>) -> Void = { result in
                onceLock.lock()
                if completed { onceLock.unlock(); return }
                completed = true
                onceLock.unlock()
                completion(result)
            }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                if let error = performBoot() {
                    completeOnce(.failure(error))
                } else {
                    completeOnce(.success(()))
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + max(timeout, 1)) {
                completeOnce(.failure(.bootTimeout))
            }
        case .byOther:
            let id = UUID()
            bootCondition.lock()
            // Re-check under the lock: boot may have finished between
            // claimBoot and here (performBoot drains waiters under
            // the same lock, so registering now is still race-free).
            switch bootState {
            case .booted:
                bootCondition.unlock()
                completion(.success(()))
                return
            case .failed(let message):
                bootCondition.unlock()
                completion(.failure(.stickyFailure(message)))
                return
            default:
                bootWaiters.append((id, completion))
                bootCondition.unlock()
            }
            // Deadline: remove the waiter and fail it if boot is
            // still running. Whoever removes it owns its completion.
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + max(timeout, 1)) { [self] in
                bootCondition.lock()
                let index = bootWaiters.firstIndex { $0.id == id }
                if let index { bootWaiters.remove(at: index) }
                bootCondition.unlock()
                if index != nil {
                    completion(.failure(.bootTimeout))
                }
            }
        }
    }

    // MARK: - Exec jobs

    private final class Job: @unchecked Sendable {
        enum Phase { case pending, running, done }
        let command: String
        let timeout: TimeInterval          // clamped budget, incl. queue wait
        let submittedAt = Date()
        let completion: (Result<ShellResult, SandboxError>) -> Void
        private let lock = NSLock()
        private var phase: Phase = .pending
        private var cancelRequested = false

        init(command: String, timeout: TimeInterval,
             completion: @escaping (Result<ShellResult, SandboxError>) -> Void) {
            self.command = command
            self.timeout = timeout
            self.completion = completion
        }

        /// pending -> running. False if cancelled while queued.
        func beginRunning() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if phase != .pending || cancelRequested { return false }
            phase = .running
            return true
        }

        /// Exactly-once completion gate.
        func finish(_ result: Result<ShellResult, SandboxError>) {
            lock.lock()
            if phase == .done { lock.unlock(); return }
            phase = .done
            lock.unlock()
            completion(result)
        }

        var isDone: Bool {
            lock.lock(); defer { lock.unlock() }
            return phase == .done
        }

        /// Returns true when the job was still queued (caller removes
        /// it and completes it as cancelled without running).
        func requestCancel() -> Bool {
            lock.lock(); defer { lock.unlock() }
            cancelRequested = true
            return phase == .pending
        }

        var wasCancelRequested: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelRequested
        }
    }

    private let jobsLock = NSLock()
    private var pendingJobs: [Job] = []
    private var runningJob: Job?

    /// Run a shell command in the sandbox, booting it lazily on first use.
    ///
    /// - Parameters:
    ///   - command: shell command line, passed to the guest shell as-is.
    ///   - timeout: total budget in seconds INCLUDING queue wait,
    ///     clamped to 1...300; callers normally pass 60.
    ///   - completion: called on the sandbox's serial queue for jobs
    ///     that ran; a job cancelled while queued completes promptly on
    ///     a utility queue instead of waiting for the queue to drain.
    ///     Hop queues yourself if you need UI updates.
    /// - Returns: a cancellation handle (ignore it if unwanted).
    @discardableResult
    func exec(command: String,
              timeout: TimeInterval,
              completion: @escaping (Result<ShellResult, SandboxError>) -> Void)
        -> SandboxExecHandle
    {
        let handle = SandboxExecHandle()
        let clampedTimeout = timeout.isFinite
            ? min(max(timeout, 1), 300) : 60
        let job = Job(command: command, timeout: clampedTimeout,
                      completion: completion)
        // Non-zero token identifying this job to the bridge, so a
        // cancel that lands after this job finished cannot kill the
        // next command that happens to be running by then.
        let token = UInt64.random(in: 1...UInt64.max)

        jobsLock.lock()
        if pendingJobs.count >= Self.maxPendingJobs {
            jobsLock.unlock()
            // Still honour cancellation: without a cancel action a
            // handle cancelled in this window silently produced the
            // queue-full failure instead of a cancelled result.
            handle.setCancelAction { [weak job] in
                job?.finish(.success(ShellResult(
                    stdout: "", stderr: "命令已取消（未执行）\n",
                    exitCode: -1, timedOut: false, durationMs: 0,
                    truncated: false, cancelled: true)))
            }
            // Fail fast on a utility queue, never inline on the caller.
            DispatchQueue.global(qos: .utility).async {
                job.finish(.failure(.queueFull))
            }
            return handle
        }
        pendingJobs.append(job)
        jobsLock.unlock()

        handle.setCancelAction { [weak self, weak job] in
            guard let self, let job else { return }
            if job.requestCancel() {
                // Still queued: remove and complete without running.
                jobsLock.lock()
                pendingJobs.removeAll { $0 === job }
                jobsLock.unlock()
                DispatchQueue.global(qos: .utility).async {
                    job.finish(.success(ShellResult(
                        stdout: "", stderr: "命令已取消（未执行）\n",
                        exitCode: -1, timedOut: false, durationMs: 0,
                        truncated: false, cancelled: true)))
                }
            } else if !job.isDone {
                // Running: ask the bridge to kill this job's process
                // group (token-checked bridge-side).
                ISHKernelBridge.shared().cancelCommand(withToken: token)
            }
        }

        queue.async { [self] in
            jobsLock.lock()
            pendingJobs.removeAll { $0 === job }
            jobsLock.unlock()
            guard job.beginRunning() else { return }  // cancelled queued
            jobsLock.lock()
            runningJob = job
            jobsLock.unlock()
            defer {
                jobsLock.lock()
                if runningJob === job { runningJob = nil }
                jobsLock.unlock()
            }
            run(job, token: token)
        }
        return handle
    }

    /// Execute one job on the serial queue.
    private func run(_ job: Job, token: UInt64) {
        let queueWait = Date().timeIntervalSince(job.submittedAt)
        // Timeout includes queueing: a job that waited out its whole
        // budget never starts.
        if queueWait >= job.timeout {
            job.finish(.success(ShellResult(
                stdout: "",
                stderr: "命令排队超时（等待 \(Int(queueWait)) 秒，未执行）\n",
                exitCode: -1, timedOut: true,
                durationMs: Int(queueWait * 1000), truncated: false)))
            return
        }

        if let error = bootBlocking(
            deadline: Date().addingTimeInterval(
                max(job.timeout - queueWait, 30))) {
            job.finish(.failure(error))
            return
        }
        if job.wasCancelRequested {
            job.finish(.success(ShellResult(
                stdout: "", stderr: "命令已取消（未执行）\n",
                exitCode: -1, timedOut: false,
                durationMs: Int(Date().timeIntervalSince(job.submittedAt) * 1000),
                truncated: false, cancelled: true)))
            return
        }

        // Remaining execution budget: total minus queue wait (which
        // was measured before boot, so one-time install/boot time is
        // excluded), with a 10 s floor so a long queue wait cannot
        // leave a zero budget either.
        let remaining = max(job.timeout - queueWait, 10)

        emit(SandboxEvent(kind: .started, command: job.command,
                          exitCode: nil, stdoutTail: "",
                          stderrTail: "", durationMs: nil))
        let raw = ISHKernelBridge.shared().executeCommand(
            job.command,
            timeout: remaining,
            outputCap: UInt(Self.outputCapBytes),
            token: token)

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
        if let note = raw.limitNote, !note.isEmpty {
            stderrText += (stderrText.isEmpty || stderrText.hasSuffix("\n")
                           ? "" : "\n") + note + "\n"
        }
        if raw.timedOut, !raw.killConfirmed {
            stderrText += "[警告：超时后未能确认进程组完全终止，可能仍有残留进程]\n"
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
                || stdout.truncated || stderr.truncated,
            cancelled: raw.cancelled,
            resourceLimited: raw.resourceLimited)
        emit(SandboxEvent(kind: .finished, command: job.command,
                          exitCode: result.exitCode,
                          stdoutTail: String(result.stdout.suffix(2000)),
                          stderrTail: String(result.stderr.suffix(1000)),
                          durationMs: result.durationMs))
        job.finish(.success(result))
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
