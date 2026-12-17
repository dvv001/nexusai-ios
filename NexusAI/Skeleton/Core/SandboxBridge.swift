import Foundation

/// Protocol decoupling the native SwiftUI frontend from the compiled
/// iSH / Alpine Linux / Tailscale / rclone / apple-* runtime inside NexusAI.
/// (Skeleton protocol, verbatim; ShellResult renamed BridgeShellResult
/// because ISHSandbox already owns a ShellResult type.)
protocol NativeSandboxBridge: Sendable {
    func execShell(command: String, timeoutSeconds: TimeInterval) async throws -> BridgeShellResult
    func showBrowser() async throws
    func pickWorkspaceFolder() async throws -> String?
    func workspaceStatus() async throws -> String
    func listSchedules() async throws -> [ScheduledTaskItem]
    func createSchedule(title: String, cronOrText: String, prompt: String) async throws -> ScheduledTaskItem
    func deleteSchedule(id: String) async throws
}

/// Real bridge to the retained sandbox runtime. No mock
/// anywhere: shell goes to ISHSandbox (serial FIFO queue, boot,
/// timeout, cancellation), browser presents ISHBrowserManager,
/// schedules go to ISHScheduler, workspace is /var/nexus
/// (ISHOffload). Env vars are injected by AppStore (pure-v2).
final class RealSandboxBridge: NativeSandboxBridge, @unchecked Sendable {
    var envProvider: (@MainActor () -> [String: String])?

    func execShell(command: String,
                   timeoutSeconds: TimeInterval) async throws -> BridgeShellResult {
        let start = Date()
        // Env vars configured in Settings ride along, same as the
        // agent's shell_execute path.
        let env = await envProvider?() ?? [:]
        let prefix = EnvWiring.envPrefix(env)
        let fullCommand = prefix + command
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let handle = ISHSandbox.shared.exec(
                    command: fullCommand,
                    timeout: timeoutSeconds
                ) { result in
                    switch result {
                    case .success(let shell):
                        continuation.resume(returning: BridgeShellResult(
                            stdout: shell.stdout,
                            stderr: shell.stderr,
                            exitCode: Int32(clamping: shell.exitCode),
                            elapsedMs: shell.durationMs,
                            timedOut: shell.timedOut,
                            cancelled: shell.cancelled,
                            truncated: shell.truncated))
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
                // Stash the handle so task cancellation can reach it.
                CancelBox.shared.store(handle, for: fullCommand)
                _ = start
            }
        } onCancel: {
            CancelBox.shared.cancel(for: fullCommand)
        }
    }

    func showBrowser() async throws {
        await MainActor.run {
            _ = ISHBrowserManager.shared.present()
        }
    }

    func pickWorkspaceFolder() async throws -> String? {
        // The workspace is fixed at guest /var/nexus; folder
        // browsing lives in SandboxFilesView (Home toolbar).
        return ISHOffload.workspaceHostURL.path
    }

    func workspaceStatus() async throws -> String {
        let url = ISHOffload.workspaceHostURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        return "工作区 /var/nexus（\(url.path)），目录项大小 \(size) 字节"
    }

    func listSchedules() async throws -> [ScheduledTaskItem] {
        ISHScheduler.shared.list().map { task in
            ScheduledTaskItem(
                id: task.id,
                title: task.title,
                scheduleText: Self.scheduleText(task),
                prompt: task.payload)
        }
    }

    func createSchedule(title: String, cronOrText: String,
                        prompt: String) async throws -> ScheduledTaskItem {
        let (hour, minute) = Self.parseTime(cronOrText)
        let task = ISHScheduler.shared.create(
            title: title, kind: "prompt", payload: prompt,
            hour: hour, minute: minute, weekdays: [])
        return ScheduledTaskItem(
            id: task.id, title: task.title,
            scheduleText: Self.scheduleText(task), prompt: task.payload)
    }

    func deleteSchedule(id: String) async throws {
        _ = ISHScheduler.shared.delete(id: id)
    }

    private static func scheduleText(
        _ task: ISHScheduler.ScheduledTask) -> String {
        let time = String(format: "%02d:%02d", task.hour, task.minute)
        if task.weekdays.isEmpty { return "每天 \(time)" }
        let names = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let days = task.weekdays.map { names[min(max($0, 1), 7)] }
            .joined(separator: "、")
        return "\(days) \(time)"
    }

    /// Accept "08:30", "每天 08:30", "8点30" style text; default 08:30.
    private static func parseTime(_ text: String) -> (Int, Int) {
        let digits = text.components(separatedBy: CharacterSet.decimalDigits.inverted)
            .filter { !$0.isEmpty }
        if digits.count >= 2,
           let h = Int(digits[0]), let m = Int(digits[1]),
           (0...23).contains(h), (0...59).contains(m) {
            return (h, m)
        }
        if digits.count == 1, let h = Int(digits[0]), (0...23).contains(h) {
            return (h, 0)
        }
        return (8, 30)
    }
}

/// Cancellation handles for in-flight bridge shell jobs, keyed by
/// command text (bridge jobs are user-initiated, low volume).
private final class CancelBox: @unchecked Sendable {
    static let shared = CancelBox()
    private let lock = NSLock()
    private var handles: [String: SandboxExecHandle] = [:]

    func store(_ handle: SandboxExecHandle, for command: String) {
        lock.lock()
        handles[command] = handle
        lock.unlock()
    }

    func cancel(for command: String) {
        lock.lock()
        let handle = handles.removeValue(forKey: command)
        lock.unlock()
        handle?.cancel()
    }
}
