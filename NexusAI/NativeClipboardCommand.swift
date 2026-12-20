// NativeClipboardCommand.swift
// Desire — `apple-clipboard` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-clipboard (subcommands
// get/set/clear, --text/--compact/-q, JSON envelope on stdout, help on
// stderr, exit codes 0/1/2/3/4). Original implementation on UIPasteboard;
// no Minis source is reproduced.
//
// Threading: UIPasteboard is main-queue only, so every operation hops to
// the main queue and the tool thread waits with a 10 s deadline (the
// handler cannot be killed by cancellation). Note the iOS paste
// confirmation: reading text copied in another app can raise the system
// "Allow Paste" prompt; if the user declines, get returns no text —
// that is reported honestly via has_text/text, never fabricated.

import Foundation
import UIKit

@objc public final class NativeClipboardCommand: NSObject {

    private static let tool = "apple-clipboard"
    private typealias CommandError = NativeToolSupport.CommandError

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(10)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--text"])
        let subcommands: Set<String> = ["get", "set", "clear", "status"]
        var action = "get"
        var rest = args.positionals
        if let first = rest.first {
            if subcommands.contains(first) {
                action = first == "status" ? "get" : first
                rest.removeFirst()
            } else if !args.help {
                return NativeToolSupport.fail(
                    tool: tool, action: action, stdoutFd: stdoutFd,
                    stderrFd: stderrFd,
                    error: .invalidArgs(
                        "未知子命令 '\(first)'。用 --help 查看详情；写入文本请用 set。"),
                    args: args, helpText: helpText)
            }
        }
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args, stdoutFd: stdoutFd,
            stderrFd: stderrFd, helpText: helpText) {
            return stop
        }
        do {
            let data: [String: Any]
            switch action {
            case "set":
                let text = args.value("--text")
                    ?? rest.joined(separator: " ")
                data = try set(text: text, deadline: deadline)
            case "clear":
                guard rest.isEmpty else {
                    throw CommandError.invalidArgs("clear 不接受额外参数。")
                }
                data = try clear(deadline: deadline)
            default:
                guard rest.isEmpty else {
                    throw CommandError.invalidArgs("get 不接受额外参数。")
                }
                data = try get(deadline: deadline)
            }
            return NativeToolSupport.succeed(tool: tool, action: action,
                                      stdoutFd: stdoutFd, data: data,
                                      args: args)
        } catch let error as CommandError {
            return NativeToolSupport.fail(tool: tool, action: action,
                                   stdoutFd: stdoutFd, stderrFd: stderrFd,
                                   error: error, args: args)
        } catch {
            return NativeToolSupport.fail(tool: tool, action: action,
                                   stdoutFd: stdoutFd, stderrFd: stderrFd,
                                   error: .failed(error.localizedDescription),
                                   args: args)
        }
    }

    // MARK: - Main-queue bridge

    /// Run a pasteboard operation on the main queue, bounded by deadline.
    private static func onMain<T>(deadline: Date,
                                  _ work: @escaping () -> T) throws -> T {
        guard let value = NativeToolSupport.awaitValue(deadline: deadline, {
            (done: @escaping (T) -> Void) in
            DispatchQueue.main.async { done(work()) }
        }) else {
            throw CommandError.timeout("剪贴板操作超时（主线程未响应）。稍后重试。")
        }
        return value
    }

    // MARK: - Subcommands

    private static func get(deadline: Date) throws -> [String: Any] {
        try onMain(deadline: deadline) { () -> [String: Any] in
            let board = UIPasteboard.general
            // hasStrings/hasImages/hasURLs inspect types without loading
            // content (and without the paste prompt); reading .string is
            // what may prompt for cross-app content.
            let hasText = board.hasStrings
            let hasImage = board.hasImages
            let hasURL = board.hasURLs
            let text = hasText ? board.string : nil
            var data: [String: Any] = [
                "has_text": hasText,
                "has_image": hasImage,
                "has_url": hasURL,
                "change_count": board.changeCount,
                "types": board.types,
            ]
            if let text {
                data["text"] = text
                data["length"] = text.count
            } else {
                data["text"] = NSNull()
                data["length"] = 0
            }
            if hasURL, let url = board.url {
                data["url"] = url.absoluteString
            }
            if let text, !text.isEmpty {
                let preview = text.count > 60
                    ? String(text.prefix(60)) + "…"
                    : text
                data["summary_zh"] =
                    "剪贴板有文本（\(text.count) 字）：\(preview)"
            } else if hasImage {
                data["summary_zh"] = "剪贴板里是一张图片（无文本）。"
            } else if hasText {
                data["summary_zh"] =
                    "剪贴板有文本但未能读取（可能未通过系统的粘贴确认）。"
            } else {
                data["summary_zh"] = "剪贴板是空的。"
            }
            return data
        }
    }

    private static func set(text: String, deadline: Date) throws -> [String: Any] {
        guard !text.isEmpty else {
            throw CommandError.invalidArgs(
                "set 需要文本：apple-clipboard set <文本> 或 --text <文本>。")
        }
        return try onMain(deadline: deadline) { () -> [String: Any] in
            let board = UIPasteboard.general
            board.string = text
            return [
                "set": true,
                "length": text.count,
                "change_count": board.changeCount,
                "summary_zh": "已把 \(text.count) 字文本写入剪贴板。",
            ]
        }
    }

    private static func clear(deadline: Date) throws -> [String: Any] {
        try onMain(deadline: deadline) { () -> [String: Any] in
            let board = UIPasteboard.general
            board.items = []
            return [
                "cleared": true,
                "change_count": board.changeCount,
                "summary_zh": "剪贴板已清空。",
            ]
        }
    }

    private static let helpText = """
    apple-clipboard - Read and write the system clipboard (UIPasteboard)

    USAGE:
      apple-clipboard [command] [options]

    COMMANDS:
      get         Clipboard contents (default): text, has_image/has_url
                  flags, change_count, types
      set <text>  Write text (positionals joined, or --text <T>)
      clear       Empty the clipboard

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --text <T>          set: text to write (use -- before text that
                          starts with a dash)

    NOTES:
      Reading text copied in another app can raise the iOS "Allow
      Paste" confirmation; if declined, get reports has_text with null
      text instead of inventing content. Image clipboard content is
      reported via has_image only (no image bytes in JSON).

    EXAMPLES:
      apple-clipboard
      apple-clipboard get --compact -q
      apple-clipboard set 你好，世界
      apple-clipboard clear

    """
}
