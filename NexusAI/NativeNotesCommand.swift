// NativeNotesCommand.swift
// Desire — `apple-notes` native tool.
//
// Capability boundary (honest): Apple Notes has NO public API
// for third-party apps — no framework, no documented URL
// scheme to create/read notes (mobilenotes:// only opens the
// app / a note by private UUID; Shortcuts' Create Note action
// is private to Shortcuts and needs a user-built shortcut).
// The one real, supported path is the system share sheet:
// present UIActivityViewController with the text, the user
// taps 备忘录 and saves. So `create` pops the share sheet and
// waits for the user's tap; it reports exactly what happened
// (saved / cancelled / shared elsewhere) and never claims a
// note exists before the user confirms. Reading or listing
// existing notes is impossible and is not offered.

import Foundation
import UIKit

@objc public final class NativeNotesCommand: NSObject {

    private static let tool = "apple-notes"
    private typealias CommandError = NativeToolSupport.CommandError

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, valueOptions: ["--title", "--body", "--file"])
        var rest = args.positionals
        var action = "create"
        if let first = rest.first {
            if first == "create" {
                rest.removeFirst()
            } else if !args.help {
                // Bare text is the note body; anything else that
                // looks like a subcommand we do not support
                // (list/read/...) gets an honest refusal.
                if ["list", "read", "get", "search", "show"]
                    .contains(first) {
                    return NativeToolSupport.fail(
                        tool: tool, action: first, stdoutFd: stdoutFd,
                        stderrFd: stderrFd,
                        error: .unavailable(
                            "备忘录没有公开 API，第三方 app 读不了已有备忘录（list/read 做不到）。只能新建：apple-notes create --title 标题 --body 内容，会弹出分享面板，用户点「备忘录」保存。"),
                        args: args, helpText: helpText)
                }
            }
        }
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args, stdoutFd: stdoutFd,
            stderrFd: stderrFd, helpText: helpText) {
            return stop
        }

        var body = args.value("--body") ?? rest.joined(separator: " ")
        if let file = args.value("--file") {
            guard let host = NativeToolSupport.hostPath(forAppPath: file),
                  let text = try? String(contentsOfFile: host,
                                         encoding: .utf8) else {
                return NativeToolSupport.fail(
                    tool: tool, action: action, stdoutFd: stdoutFd,
                    stderrFd: stderrFd,
                    error: .notFound("读不到文件 \(file)（相对路径，如 inbox/note.txt）。"),
                    args: args)
            }
            body = text
        }
        let title = args.value("--title")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = [title, body.trimmingCharacters(
            in: .whitespacesAndNewlines)]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        guard !text.isEmpty else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs(
                    "内容为空。用法：apple-notes create --title 标题 --body 内容"),
                args: args, helpText: helpText)
        }

        // Present the share sheet and wait for the user. The
        // tool thread blocks; bound the wait at 120 s.
        struct Outcome {
            var completed: Bool
            var activity: String?
            var presented: Bool
        }
        let deadline = Date().addingTimeInterval(120)
        let outcome = NativeToolSupport.awaitValue(deadline: deadline) { done in
            DispatchQueue.main.async {
                guard let presenter = topViewController() else {
                    done(Outcome(completed: false, activity: nil,
                                 presented: false))
                    return
                }
                let sheet = UIActivityViewController(
                    activityItems: [text], applicationActivities: nil)
                sheet.completionWithItemsHandler = {
                    activityType, completed, _, _ in
                    done(Outcome(
                        completed: completed,
                        activity: activityType?.rawValue,
                        presented: true))
                }
                if let pop = sheet.popoverPresentationController {
                    pop.sourceView = presenter.view
                    pop.sourceRect = CGRect(
                        x: presenter.view.bounds.midX,
                        y: presenter.view.bounds.midY,
                        width: 1, height: 1)
                }
                presenter.present(sheet, animated: true)
            }
        }
        guard let outcome else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .timeout(
                    "分享面板等了 120 秒用户还没确认，备忘录未创建。"),
                args: args)
        }
        guard outcome.presented else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .unavailable(
                    "现在弹不出分享面板（app 不在前台或界面忙），备忘录未创建。"),
                args: args)
        }
        guard outcome.completed else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .failed("用户取消了分享，备忘录未创建。"),
                args: args)
        }
        let toNotes = outcome.activity?.contains("mobilenotes") == true
            || outcome.activity?.contains("Notes") == true
        return NativeToolSupport.succeed(
            tool: tool, action: action, stdoutFd: stdoutFd,
            data: [
                "created": toNotes,
                "via": "share_sheet",
                "activity": outcome.activity ?? "unknown",
                "title": title,
                "chars": text.count,
                "summary_zh": toNotes
                    ? "用户已在分享面板确认，备忘录已保存（标题：\(title.isEmpty ? "（正文首行）" : title)）。"
                    : "用户把内容分享到了别处（\(outcome.activity ?? "未知")），没有存进备忘录。",
                "note": "备忘录无公开 API：只能这样新建（需用户在分享面板点备忘录保存），读不了已有备忘录。",
            ],
            args: args)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }
            .first { $0.isKeyWindow }
            ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    private static let helpText = """
    apple-notes - Create an Apple Notes note (share sheet)

    USAGE:
      apple-notes create --title <标题> --body <内容>
      apple-notes create <正文>
      apple-notes create --file inbox/note.txt

    NOTES:
      Apple Notes has no public API. Create pops the system
      share sheet; the user taps 备忘录 (Notes) and saves.
      Reading/listing existing notes is impossible for
      third-party apps and is not offered.

    """
}
