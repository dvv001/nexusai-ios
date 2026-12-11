// ISHInbox.swift
// NexusAI — queue for externally-originated prompts (Batch D).
//
// Everything that wants to hand the agent a task from outside the web core
// funnels through here: nexusai:// URLs (Shortcuts, share extension),
// App Intents, share-sheet payloads (ShareHandoff), and scheduled tasks.
// Items are persisted to Documents/inbox-queue.json so a prompt survives
// the app being killed before the web page is ready, and are injected
// into the page via window.__nexusInjectTask(text, {autoRun, source})
// once the WebView coordinator registers an evaluator.
//
// Registration contract: the coordinator must register the evaluator
// only when the page has finished loading AND __nexusInjectTask is
// defined. The injected JS also parks the task on
// window.__nexusPendingTasks when the function is missing, so a web core
// that drains that array on init loses nothing; a web core that does
// neither will drop the prompt — registration timing is the real guard.
//
// Threading: main-queue confined. Public entry points may be called from
// any queue; work hops to the main queue when needed.
//
// Original code. User-facing strings are Chinese.

import Foundation
import UIKit
import UserNotifications

final class ISHInbox {

    static let shared = ISHInbox()

    /// Upper bound on queued prompts; oldest are dropped past this so a
    /// runaway Shortcut cannot grow the queue without limit.
    private static let maxQueued = 100

    private struct QueuedPrompt: Codable {
        var id: String
        var text: String
        var source: String
        var autoRun: Bool
        var createdAt: TimeInterval
    }

    /// Runs JS in the web page. Set by the WebView coordinator; nil
    /// until the page is ready, in which case prompts stay queued.
    private var evaluator: ((String) -> Void)?

    /// Native UI handler (build 24): receives prompt text on main queue.
    var onNativePrompt: (@MainActor (String) -> Void)?

    /// Pending external URL action awaiting user confirmation.
    /// Posted via NotificationCenter "ISHInboxConfirmExternal" with
    /// userInfo title/body; UI calls confirmPendingExternal(true/false).
    private var pendingExternal: (() -> Void)?
    private(set) var pendingExternalTitle: String = ""
    private(set) var pendingExternalBody: String = ""

    func requestExternalConfirmation(title: String, body: String,
                                     action: @escaping () -> Void) {
        onMain { [self] in
            pendingExternal = action
            pendingExternalTitle = title
            pendingExternalBody = body
            NotificationCenter.default.post(
                name: Notification.Name("ISHInboxConfirmExternal"),
                object: nil,
                userInfo: ["title": title, "body": body])
        }
    }

    func confirmPendingExternal(_ approved: Bool) {
        onMain { [self] in
            let action = pendingExternal
            pendingExternal = nil
            pendingExternalTitle = ""
            pendingExternalBody = ""
            if approved { action?() }
        }
    }

    private var queue: [QueuedPrompt] = []

    private init() {
        queue = Self.loadPersistedQueue()
    }

    // MARK: - Web evaluator

    /// Called by the WebView coordinator when the page is ready to
    /// receive tasks. Flushes anything queued meanwhile.
    func registerWebEvaluator(_ evaluator: @escaping (String) -> Void) {
        onMain { [self] in
            self.evaluator = evaluator
            flush()
        }
    }

    /// Called when the WebView is torn down or starts reloading, so
    /// prompts queue up instead of being dispatched into a dead page.
    func clearWebEvaluator() {
        onMain { [self] in
            self.evaluator = nil
        }
    }

    // MARK: - Enqueue / flush

    /// Queue a prompt for the agent. When attachmentGuestPaths is
    /// non-empty, a 沙盒路径 line listing them is appended to the prompt
    /// so the agent knows where the files live inside the sandbox.
    /// Persists immediately; flushes at once if the page is ready.
    func enqueuePrompt(_ text: String,
                       source: String,
                       autoRun: Bool = true,
                       attachmentGuestPaths: [String] = []) {
        onMain { [self] in
            var fullText = text
            if !attachmentGuestPaths.isEmpty {
                fullText += "\n\n沙盒路径："
                    + attachmentGuestPaths.joined(separator: ", ")
            }
            queue.append(QueuedPrompt(
                id: UUID().uuidString,
                text: fullText,
                source: source,
                autoRun: autoRun,
                createdAt: Date().timeIntervalSince1970))
            if queue.count > Self.maxQueued {
                let dropped = queue.count - Self.maxQueued
                queue.removeFirst(dropped)
                NSLog("[ISHInbox] 队列超过上限，丢弃最旧的 %d 条提示", dropped)
            }
            persistQueue()
            flush()
        }
    }

    /// Dispatch every queued prompt into the page, then remove exactly
    /// the dispatched items (anything enqueued re-entrantly during
    /// dispatch stays queued) and persist the remainder.
    /// No-op when no evaluator is registered or the queue is empty.
    func flush() {
        onMain { [self] in
            guard !queue.isEmpty else { return }
            if let onNativePrompt {
                let batch = queue
                for item in batch { MainActor.assumeIsolated { onNativePrompt(item.text) } }
                let dispatchedIDs = Set(batch.map { $0.id })
                queue.removeAll { dispatchedIDs.contains($0.id) }
                persistQueue()
                return
            }
            guard let evaluator else { return }
            let batch = queue
            for item in batch {
                evaluator(Self.injectScript(for: item))
            }
            let dispatchedIDs = Set(batch.map { $0.id })
            queue.removeAll { dispatchedIDs.contains($0.id) }
            persistQueue()
        }
    }

    /// JS that hands one task to the web core. Strings are JSON-encoded
    /// (never hand-escaped) so quotes, newlines and emoji in the prompt
    /// cannot break out of the literal.
    private static func injectScript(for item: QueuedPrompt) -> String {
        let textLiteral = jsStringLiteral(item.text)
        let sourceLiteral = jsStringLiteral(item.source)
        let autoRunLiteral = item.autoRun ? "true" : "false"
        return """
        (function () {
          var task = { text: \(textLiteral), autoRun: \(autoRunLiteral), \
        source: \(sourceLiteral) };
          if (typeof window.__nexusInjectTask === 'function') {
            window.__nexusInjectTask(task.text, \
        { autoRun: task.autoRun, source: task.source });
          } else {
            (window.__nexusPendingTasks = \
        window.__nexusPendingTasks || []).push(task);
          }
        })();
        """
    }

    /// JSON-encode a string into a JS string literal, quotes included.
    private static func jsStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(
                withJSONObject: value, options: [.fragmentsAllowed]),
           let literal = String(data: data, encoding: .utf8) {
            return literal
        }
        // JSONSerialization does not fail on a plain String in practice;
        // this fallback keeps the JS syntactically valid regardless.
        return "\"\""
    }

    // MARK: - Persistence

    private static var queueFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        return docs.appendingPathComponent("inbox-queue.json")
    }

    private static func loadPersistedQueue() -> [QueuedPrompt] {
        let file = queueFileURL
        guard let data = try? Data(contentsOf: file) else { return [] }
        if let decoded = try? JSONDecoder().decode([QueuedPrompt].self,
                                                   from: data) {
            return decoded
        }
        // Corrupt queue file: move it aside instead of silently
        // overwriting whatever prompts it held, then start empty.
        let aside = file.deletingLastPathComponent().appendingPathComponent(
            "inbox-queue.corrupt-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: file, to: aside)
        NSLog("[ISHInbox] 队列文件损坏，已移至 %@", aside.lastPathComponent)
        return []
    }

    /// Main queue only.
    private func persistQueue() {
        do {
            let data = try JSONEncoder().encode(queue)
            try data.write(to: Self.queueFileURL, options: [.atomic])
        } catch {
            NSLog("[ISHInbox] 保存队列失败：%@", error.localizedDescription)
        }
    }

    // MARK: - URL scheme

    /// Handle a nexusai:// URL. Returns true when the URL was recognized
    /// and accepted; false for a foreign scheme, an unknown action, or a
    /// malformed request (missing text/command), so the caller can tell
    /// the difference instead of assuming success.
    ///
    ///   nexusai://prompt?text=<...>&run=0|1[&source=<...>]
    ///   nexusai://shell?command=<...>
    ///   nexusai://share?id=<uuid> | nexusai://share?pasteboard=1
    ///   nexusai://open
    ///
    /// SECURITY NOTE: any app or web page can open a nexusai:// URL, so
    /// shell?command= is effectively unauthenticated sandbox execution
    /// for anything that can trigger the scheme. That is the Shortcuts
    /// integration working as specified; it runs inside the Alpine
    /// sandbox only, and the result is surfaced by notification. If that
    /// trade-off ever stops being acceptable, gate shell behind a
    /// user-set token query parameter here.
    @discardableResult
    func handle(url: URL) -> Bool {
        guard url.scheme?.lowercased() == ShareHandoff.urlScheme else {
            return false
        }
        let components = URLComponents(url: url,
                                       resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            if let value = item.value { query[item.name] = value }
        }
        // Action is the host (nexusai://prompt?...); fall back to the
        // first path component (nexusai:///prompt?...) for robustness.
        var action = url.host?.lowercased() ?? ""
        if action.isEmpty {
            action = url.pathComponents
                .first(where: { $0 != "/" })?.lowercased() ?? ""
        }

        switch action {
        case "", "open":
            // Just foregrounding the app; nothing to queue.
            return true

        case "prompt":
            guard let text = query["text"],
                  !text.trimmingCharacters(in: .whitespacesAndNewlines)
                      .isEmpty else { return false }
            let source = query["source"] ?? "url"
            requestExternalConfirmation(
                title: "外部请求：发送提示词",
                body: text) { [weak self] in
                self?.enqueuePrompt(text, source: source, autoRun: true)
            }
            return true

        case "shell":
            guard let command = query["command"],
                  !command.trimmingCharacters(in: .whitespacesAndNewlines)
                      .isEmpty else { return false }
            requestExternalConfirmation(
                title: "外部请求：执行沙盒命令",
                body: command) { [weak self] in
                self?.runShellCommand(command)
            }
            return true

        case "share":
            if query["pasteboard"] == "1" {
                consumePasteboard()
            } else {
                // id, when present, is only a hint: consume everything
                // pending so an earlier missed share is not stranded.
                consumeSharePayloads()
            }
            return true

        default:
            return false
        }
    }

    // MARK: - Shell via URL

    /// Run a sandbox command and report the outcome by local
    /// notification (exit code + stdout tail). The result is NOT fed
    /// back as a prompt; this route is for Shortcuts-style automation.
    private func runShellCommand(_ command: String) {
        ISHSandbox.shared.exec(command: command, timeout: 60) { result in
            // Completion arrives on the sandbox serial queue.
            DispatchQueue.main.async {
                switch result {
                case .success(let shell):
                    let tailSource = shell.stdout.isEmpty
                        ? shell.stderr : shell.stdout
                    var body = "退出码 \(shell.exitCode)"
                    if shell.timedOut { body += "（超时）" }
                    let tail = Self.tail(of: tailSource, maxChars: 300)
                    if !tail.isEmpty { body += "\n" + tail }
                    Self.postNotification(
                        title: shell.exitCode == 0
                            ? "NexusAI 沙盒命令完成"
                            : "NexusAI 沙盒命令失败",
                        body: body)
                case .failure(let error):
                    Self.postNotification(
                        title: "NexusAI 沙盒命令失败",
                        body: error.localizedDescription)
                }
            }
        }
    }

    private static func tail(of text: String, maxChars: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        return "…" + String(trimmed.suffix(maxChars))
    }

    /// Post a local notification now, requesting authorization first if
    /// it has never been asked. If the user has denied notifications the
    /// result is logged, not faked — there is no other surface here.
    private static func postNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                deliver(center: center, title: title, body: body)
            case .notDetermined:
                center.requestAuthorization(
                    options: [.alert, .sound, .badge]) { granted, _ in
                    if granted {
                        deliver(center: center, title: title, body: body)
                    } else {
                        NSLog("[ISHInbox] 通知未授权，命令结果未送达：%@",
                              body)
                    }
                }
            default:
                NSLog("[ISHInbox] 通知被拒绝，命令结果未送达：%@", body)
            }
        }
    }

    private static func deliver(center: UNUserNotificationCenter,
                                title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        // A nil trigger delivers immediately.
        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { error in
            if let error {
                NSLog("[ISHInbox] 发送通知失败：%@",
                      error.localizedDescription)
            }
        }
    }

    // MARK: - Share payloads

    /// Consume every pending share payload: copy attachments into the
    /// shared workspace (guest /var/nexus/inbox/), build a prompt per
    /// payload, queue it, and mark the payload consumed. Failures are
    /// reported inside the prompt itself — the agent and the user see
    /// what actually happened instead of a silent drop.
    func consumeSharePayloads() {
        onMain { [self] in
            for payload in ShareHandoff.pendingPayloads() {
                let prompt = promptText(for: payload)
                enqueuePrompt(prompt, source: "share", autoRun: true)
                // Consume even when the attachment copy failed: the
                // failure is already in the prompt, and leaving the
                // payload would re-queue the same failure on every
                // foreground. The group-container attachment is kept.
                ShareHandoff.consume(payload)
            }
        }
    }

    /// Pasteboard fallback (no App Group): queue whatever text the
    /// extension left, or save a pasteboard image into the workspace.
    /// The pasteboard is never cleared — it may hold the user's own data.
    func consumePasteboard() {
        onMain { [self] in
            let pasteboard = UIPasteboard.general
            // The extension's fallback can leave text, an image, or both
            // (image share with accompanying text) — read all of it.
            var text: String? = nil
            if let raw = pasteboard.string,
               !raw.trimmingCharacters(in: .whitespacesAndNewlines)
                   .isEmpty {
                text = raw
            }
            if let image = pasteboard.image,
               let png = image.pngData() {
                let name = "share-\(Int(Date().timeIntervalSince1970)).png"
                var prompt: String
                if let guestPath = saveToWorkspaceInbox(data: png,
                                                        fileName: name) {
                    prompt = "用户分享了图片，已保存到沙盒 "
                        + "\(guestPath)，请查看并处理。"
                } else {
                    prompt = "用户分享了图片，但保存到沙盒失败，"
                        + "无法处理该图片。"
                }
                if let text { prompt += "\n\(text)" }
                enqueuePrompt(prompt, source: "share-pasteboard",
                              autoRun: true)
                return
            }
            if let text {
                enqueuePrompt(text, source: "share-pasteboard",
                              autoRun: true)
                return
            }
            NSLog("[ISHInbox] share?pasteboard=1 但剪贴板为空，未排队任何提示")
        }
    }

    /// Build the agent prompt for one payload, copying its attachment
    /// into the workspace first when it has one. Main queue only.
    private func promptText(for payload: ShareHandoff.Payload) -> String {
        let accompanying = payload.text?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasText = !(accompanying ?? "").isEmpty

        switch payload.kind {
        case "url":
            var prompt = "请处理这个链接：\(payload.url ?? "")"
            if hasText { prompt += "\n\(accompanying ?? "")" }
            return prompt

        case "file", "image":
            let label = payload.kind == "image" ? "图片" : "文件"
            var prompt: String
            if let source = ShareHandoff.attachmentURL(for: payload) {
                let name = ShareHandoff.sanitizedFileName(
                    payload.fileName ?? source.lastPathComponent,
                    kind: payload.kind)
                if let guestPath = copyToWorkspaceInbox(source: source,
                                                        fileName: name) {
                    prompt = "用户分享了\(label)，已保存到沙盒 "
                        + "\(guestPath)，请查看并处理。"
                } else {
                    prompt = "用户分享了\(label)「\(name)」，"
                        + "但复制到沙盒失败，无法读取该\(label)。"
                }
            } else if payload.attachmentRelativePath != nil {
                prompt = "用户分享了\(label)，但附件文件已丢失，"
                    + "无法读取该\(label)。"
            } else {
                prompt = "用户分享了\(label)，但没有收到附件内容。"
            }
            if hasText { prompt += "\n\(accompanying ?? "")" }
            return prompt

        default: // "text" and anything unexpected: use what we have.
            if hasText { return accompanying ?? "" }
            if let url = payload.url, !url.isEmpty {
                return "请处理这个链接：\(url)"
            }
            return "用户分享了内容，但内容为空，无法处理。"
        }
    }

    // MARK: - Workspace inbox files

    /// Host directory backing guest /var/nexus/inbox/.
    private var workspaceInboxURL: URL {
        ISHOffload.workspaceHostURL
            .appendingPathComponent("inbox", isDirectory: true)
    }

    /// Copy a file into the workspace inbox, de-colliding the name
    /// (name-2.ext, name-3.ext, ...). Returns the guest path, or nil
    /// when the copy failed.
    private func copyToWorkspaceInbox(source: URL,
                                      fileName: String) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: workspaceInboxURL,
                                   withIntermediateDirectories: true)
            let dest = deCollidedURL(in: workspaceInboxURL,
                                     fileName: fileName)
            try fm.copyItem(at: source, to: dest)
            return "/var/nexus/inbox/\(dest.lastPathComponent)"
        } catch {
            NSLog("[ISHInbox] 复制分享附件失败：%@",
                  error.localizedDescription)
            return nil
        }
    }

    /// Write data into the workspace inbox. Returns the guest path, or
    /// nil when the write failed.
    private func saveToWorkspaceInbox(data: Data,
                                      fileName: String) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: workspaceInboxURL,
                                   withIntermediateDirectories: true)
            let dest = deCollidedURL(in: workspaceInboxURL,
                                     fileName: fileName)
            try data.write(to: dest, options: [.atomic])
            return "/var/nexus/inbox/\(dest.lastPathComponent)"
        } catch {
            NSLog("[ISHInbox] 保存分享图片失败：%@",
                  error.localizedDescription)
            return nil
        }
    }

    private func deCollidedURL(in directory: URL,
                               fileName: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty
                ? "\(base)-\(counter)"
                : "\(base)-\(counter).\(ext)"
            candidate = directory.appendingPathComponent(name)
            counter += 1
        }
        return candidate
    }

    // MARK: - Threading

    /// Run work on the main queue: inline when already there (so a
    /// register-then-flush from the coordinator is synchronous), async
    /// hop otherwise.
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
