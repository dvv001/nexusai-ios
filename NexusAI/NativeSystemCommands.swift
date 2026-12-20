// NativeSystemCommands.swift
// Desire — apple-mail / apple-message / apple-call /
// apple-torch / apple-battery / apple-brightness / apple-wifi /
// apple-files / apple-camera / apple-qr / apple-translate /
// apple-shortcuts native tools.
//
// Feasibility (checked against Apple docs, 2026-12-18):
// - mail/message: MessageUI compose sheets; user taps send.
//   No silent sending exists for third-party apps.
// - call: tel:// / facetime:// open; system confirms dial.
// - torch/battery/brightness: AVCaptureDevice / UIDevice /
//   UIScreen, direct and real.
// - wifi: NWPathMonitor status only. SSID needs the
//   HotspotConfiguration entitlement + location; not claimed.
// - files: UIDocumentPicker import/export; user picks.
// - camera/qr scan: UIImagePickerController; qr generate:
//   CIFilter. Saved into photos/ so chat previews show.
// - translate: Translation framework headless session
//   (iOS 26+, languages must already be installed).
// - shortcuts: shortcuts://run-shortcut launch only; no
//   result callback is claimed.

import AVFoundation
import CoreImage
import Foundation
import MessageUI
import NaturalLanguage
import Network
import Translation
import UIKit
import UniformTypeIdentifiers

// MARK: - Shared presentation helpers

enum NativePresenter {
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }
            .first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    /// Present on main queue, wait (bounded) for completion.
    static func present<T>(
        deadlineSeconds: TimeInterval = 120,
        make: @escaping (UIViewController, @escaping (T) -> Void)
            -> UIViewController?
    ) -> T? {
        NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(deadlineSeconds)
        ) { done in
            DispatchQueue.main.async {
                guard let presenter = topViewController(),
                      let vc = make(presenter, done) else {
                    return
                }
                if let pop = vc.popoverPresentationController {
                    pop.sourceView = presenter.view
                    pop.sourceRect = CGRect(
                        x: presenter.view.bounds.midX,
                        y: presenter.view.bounds.midY,
                        width: 1, height: 1)
                }
                presenter.present(vc, animated: true)
            }
        }
    }

    static var retained: [AnyObject] = []
    static func retain(_ object: AnyObject) { retained.append(object) }
    static func release(_ object: AnyObject) {
        retained.removeAll { $0 === object }
    }
}

private func fail(_ tool: String, _ action: String,
                  _ stdoutFd: Int32, _ stderrFd: Int32,
                  _ error: NativeToolSupport.CommandError,
                  _ args: NativeToolSupport.Args,
                  help: String? = nil) -> Int32 {
    NativeToolSupport.fail(tool: tool, action: action, stdoutFd: stdoutFd,
                    stderrFd: stderrFd, error: error, args: args,
                    helpText: help)
}

private func succeed(_ tool: String, _ action: String,
                     _ stdoutFd: Int32, _ data: [String: Any],
                     _ args: NativeToolSupport.Args) -> Int32 {
    NativeToolSupport.succeed(tool: tool, action: action,
                       stdoutFd: stdoutFd, data: data, args: args)
}

// MARK: - apple-mail

@objc public final class NativeMailCommand: NSObject {
    private static let tool = "apple-mail"

    private final class Delegate: NSObject,
        MFMailComposeViewControllerDelegate {
        var done: ((String) -> Void)?
        func mailComposeController(
            _ controller: MFMailComposeViewController,
            didFinishWith result: MFMailComposeResult,
            error: Error?
        ) {
            controller.dismiss(animated: true)
            let name: String
            switch result {
            case .sent: name = "sent"
            case .saved: name = "saved_draft"
            case .cancelled: name = "cancelled"
            case .failed: name = "failed"
            @unknown default: name = "unknown"
            }
            done?(name)
            NativePresenter.release(self)
        }
    }

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--to", "--subject", "--body"])
        var rest = args.positionals
        if rest.first == "send" { rest.removeFirst() }
        let action = "send"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        let to = (args.value("--to") ?? "")
            .split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
        let subject = args.value("--subject") ?? ""
        let body = args.value("--body") ?? rest.joined(separator: " ")
        guard MFMailComposeViewController.canSendMail() else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("这台 iPhone 没设置邮件账户，发不了邮件（系统邮件未配置）。"),
                        args)
        }
        let result: String? = NativePresenter.present { _, done in
            let vc = MFMailComposeViewController()
            let delegate = Delegate()
            delegate.done = done
            NativePresenter.retain(delegate)
            vc.mailComposeDelegate = delegate
            if !to.isEmpty { vc.setToRecipients(to) }
            vc.setSubject(subject)
            vc.setMessageBody(body, isHTML: false)
            return vc
        }
        guard let result else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .timeout("邮件面板等了 120 秒没结果，未确认发送。"), args)
        }
        if result == "cancelled" || result == "failed" {
            return fail(tool, action, stdoutFd, stderrFd,
                        .failed(result == "cancelled"
                            ? "用户取消了邮件，未发送。"
                            : "邮件发送失败。"), args)
        }
        return succeed(tool, action, stdoutFd, [
            "result": result, "to": to, "subject": subject,
            "summary_zh": result == "sent"
                ? "邮件已由用户在系统面板确认发送。"
                : "邮件已存为草稿（用户选择）。",
        ], args)
    }

    private static let helpText = """
    apple-mail send --to a@b.com[,c@d.com] --subject 标题 --body 内容
    Opens the system mail compose sheet; user taps send.
    No silent sending exists for third-party apps.
    """
}

// MARK: - apple-message

@objc public final class NativeMessageCommand: NSObject {
    private static let tool = "apple-message"

    private final class Delegate: NSObject,
        MFMessageComposeViewControllerDelegate {
        var done: ((String) -> Void)?
        func messageComposeViewController(
            _ controller: MFMessageComposeViewController,
            didFinishWith result: MessageComposeResult
        ) {
            controller.dismiss(animated: true)
            let name: String
            switch result {
            case .sent: name = "sent"
            case .cancelled: name = "cancelled"
            case .failed: name = "failed"
            @unknown default: name = "unknown"
            }
            done?(name)
            NativePresenter.release(self)
        }
    }

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, valueOptions: ["--to", "--body"])
        var rest = args.positionals
        if rest.first == "send" { rest.removeFirst() }
        let action = "send"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        let to = (args.value("--to") ?? "")
            .split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
        let body = args.value("--body") ?? rest.joined(separator: " ")
        guard MFMessageComposeViewController.canSendText() else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("这台设备不能发短信（canSendText=false）。"),
                        args)
        }
        let result: String? = NativePresenter.present { _, done in
            let vc = MFMessageComposeViewController()
            let delegate = Delegate()
            delegate.done = done
            NativePresenter.retain(delegate)
            vc.messageComposeDelegate = delegate
            if !to.isEmpty { vc.recipients = to }
            vc.body = body
            return vc
        }
        guard let result else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .timeout("短信面板等了 120 秒没结果，未确认发送。"), args)
        }
        if result != "sent" {
            return fail(tool, action, stdoutFd, stderrFd,
                        .failed(result == "cancelled"
                            ? "用户取消了短信，未发送。"
                            : "短信发送失败。"), args)
        }
        return succeed(tool, action, stdoutFd, [
            "result": result, "to": to,
            "summary_zh": "短信已由用户在系统面板确认发送。",
        ], args)
    }

    private static let helpText = """
    apple-message send --to 13800000000 --body 内容
    Opens the system message compose sheet; user taps send.
    No silent sending exists for third-party apps.
    """
}

// MARK: - apple-call

@objc public final class NativeCallCommand: NSObject {
    private static let tool = "apple-call"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, boolFlags: ["--facetime", "--video"])
        var rest = args.positionals
        if rest.first == "call" { rest.removeFirst() }
        let action = "call"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        let raw = rest.joined(separator: "")
        let number = raw.filter { $0.isNumber || $0 == "+" }
        guard number.filter({ $0.isNumber }).count >= 3 else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .invalidArgs("号码无效。用法：apple-call 13800000000"),
                        args, help: helpText)
        }
        let facetime = args.flags.contains("--facetime")
            || args.flags.contains("--video")
        let scheme = facetime ? "facetime" : "tel"
        guard let url = URL(string: "\(scheme)://\(number)") else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .invalidArgs("号码无法组成拨号链接。"), args)
        }
        let opened: Bool? = NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(10)
        ) { done in
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { ok in
                    done(ok)
                }
            }
        }
        guard opened == true else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("系统没能打开拨号（\(scheme)://）。"),
                        args)
        }
        return succeed(tool, action, stdoutFd, [
            "number": number, "via": scheme,
            "summary_zh": facetime
                ? "已打开 FaceTime，是否接通由用户和对方决定。"
                : "已打开拨号，系统会让用户确认，是否接通未知。",
        ], args)
    }

    private static let helpText = """
    apple-call <号码> [--facetime]
    Opens tel:// (or facetime://); system asks user to confirm.
    """
}

// MARK: - apple-torch

@objc public final class NativeTorchCommand: NSObject {
    private static let tool = "apple-torch"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, valueOptions: ["--level"])
        let action = args.positionals.first ?? "status"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        guard let device = AVCaptureDevice.default(for: .video),
              device.hasTorch else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("这台设备没有手电筒（或相机不可用）。"), args)
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            switch action {
            case "on":
                let level = min(max(
                    args.doubleValue("--level") ?? 1.0, 0.05), 1.0)
                try device.setTorchModeOn(level: Float(level))
            case "off":
                device.torchMode = .off
            case "toggle":
                if device.torchMode == .on {
                    device.torchMode = .off
                } else {
                    try device.setTorchModeOn(level: 1.0)
                }
            case "status":
                break
            default:
                return fail(tool, action, stdoutFd, stderrFd,
                            .invalidArgs("未知子命令。用 on/off/toggle/status。"),
                            args, help: helpText)
            }
            let on = device.torchMode == .on
            return succeed(tool, action, stdoutFd, [
                "on": on,
                "level": on ? Double(device.torchLevel) : 0,
                "summary_zh": on ? "手电筒已开。" : "手电筒已关。",
                "note": "app 切后台后系统可能自动关灯。",
            ], args)
        } catch {
            return fail(tool, action, stdoutFd, stderrFd,
                        .failed("手电筒操作失败：\(error.localizedDescription)"),
                        args)
        }
    }

    private static let helpText = """
    apple-torch on [--level 0.05-1] | off | toggle | status
    """
}

// MARK: - apple-battery

@objc public final class NativeBatteryCommand: NSObject {
    private static let tool = "apple-battery"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments)
        let action = "status"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: "apple-battery — 电量/充电状态\n") { return stop }
        struct Info { var level: Float; var state: String }
        let info: Info? = NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(5)
        ) { done in
            DispatchQueue.main.async {
                UIDevice.current.isBatteryMonitoringEnabled = true
                let state: String
                switch UIDevice.current.batteryState {
                case .charging: state = "charging"
                case .full: state = "full"
                case .unplugged: state = "unplugged"
                default: state = "unknown"
                }
                done(Info(level: UIDevice.current.batteryLevel,
                          state: state))
            }
        }
        guard let info, info.level >= 0 else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("读不到电量。"), args)
        }
        let percent = Int((info.level * 100).rounded())
        return succeed(tool, action, stdoutFd, [
            "percent": percent, "state": info.state,
            "low_power_mode": ProcessInfo.processInfo
                .isLowPowerModeEnabled,
            "summary_zh": "电量 \(percent)%，状态 \(info.state)。",
        ], args)
    }
}

// MARK: - apple-brightness

@objc public final class NativeBrightnessCommand: NSObject {
    private static let tool = "apple-brightness"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments)
        let action = args.positionals.first ?? "get"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        var target: Double? = nil
        if action == "set" {
            guard let raw = args.positionals.dropFirst().first,
                  let value = Double(raw) else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .invalidArgs("用法：apple-brightness set 0.5（0-1，或 50 表示 50%）"),
                            args, help: helpText)
            }
            target = value > 1 ? value / 100 : value
            target = min(max(target ?? 0.5, 0), 1)
        } else if action != "get" {
            return fail(tool, action, stdoutFd, stderrFd,
                        .invalidArgs("未知子命令。用 get/set。"),
                        args, help: helpText)
        }
        let level: Double? = NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(5)
        ) { done in
            DispatchQueue.main.async {
                if let target {
                    UIScreen.main.brightness = CGFloat(target)
                }
                done(Double(UIScreen.main.brightness))
            }
        }
        guard let level else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("亮度操作超时。"), args)
        }
        return succeed(tool, action, stdoutFd, [
            "brightness": level,
            "percent": Int((level * 100).rounded()),
            "summary_zh": "屏幕亮度 \(Int((level * 100).rounded()))%。",
        ], args)
    }

    private static let helpText = """
    apple-brightness get | set <0-1 或百分比>
    """
}

// MARK: - apple-wifi

@objc public final class NativeWifiCommand: NSObject {
    private static let tool = "apple-wifi"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments)
        let action = "status"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        struct Info {
            var status: String
            var interfaces: [String]
            var expensive: Bool
            var constrained: Bool
        }
        let info: Info? = NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(10)
        ) { done in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let status: String
                switch path.status {
                case .satisfied: status = "online"
                case .unsatisfied: status = "offline"
                case .requiresConnection: status = "requires_connection"
                @unknown default: status = "unknown"
                }
                let ifaces = path.availableInterfaces.map { iface in
                    switch iface.type {
                    case .wifi: return "wifi"
                    case .cellular: return "cellular"
                    case .wiredEthernet: return "ethernet"
                    case .loopback: return "loopback"
                    default: return "other"
                    }
                }
                done(Info(status: status, interfaces: ifaces,
                          expensive: path.isExpensive,
                          constrained: path.isConstrained))
                monitor.cancel()
            }
            monitor.start(queue: DispatchQueue.global())
        }
        guard let info else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .timeout("网络状态读取超时。"), args)
        }
        let onWifi = info.interfaces.contains("wifi")
            && info.status == "online"
        return succeed(tool, action, stdoutFd, [
            "status": info.status,
            "interfaces": info.interfaces,
            "on_wifi": onWifi,
            "expensive": info.expensive,
            "constrained": info.constrained,
            "ssid": NSNull(),
            "summary_zh": info.status == "online"
                ? (onWifi ? "已连 Wi-Fi（读不到 SSID 名称，系统限制）。"
                          : "已联网，当前走 \(info.interfaces.joined(separator: "/"))。")
                : "当前无网络连接。",
            "note": "SSID 需要 HotspotConfiguration 授权+定位，免费侧载拿不到，不假装。",
        ], args)
    }

    private static let helpText = """
    apple-wifi — 网络状态（Wi-Fi/蜂窝/离线）。SSID 读不到（系统限制）。
    """
}

// MARK: - apple-files

@objc public final class NativeFilesCommand: NSObject {
    private static let tool = "apple-files"

    private final class Delegate: NSObject,
        UIDocumentPickerDelegate {
        var done: (([URL]) -> Void)?
        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            done?(urls)
            NativePresenter.release(self)
        }
        func documentPickerWasCancelled(
            _ controller: UIDocumentPickerViewController
        ) {
            done?([])
            NativePresenter.release(self)
        }
    }

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments)
        let action = args.positionals.first ?? "import"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }

        if action == "import" {
            let urls: [URL]? = NativePresenter.present { _, done in
                let picker = UIDocumentPickerViewController(
                    forOpeningContentTypes: [.item], asCopy: true)
                picker.allowsMultipleSelection = true
                let delegate = Delegate()
                delegate.done = done
                NativePresenter.retain(delegate)
                picker.delegate = delegate
                return picker
            }
            guard let urls, !urls.isEmpty else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .failed("用户取消了选文件，未导入。"), args)
            }
            var imported: [String] = []
            for url in urls {
                let name = NativeToolSupport.uniqueFileName(
                    prefix: "", extension: url.pathExtension.isEmpty
                        ? "bin" : url.pathExtension)
                let destName = url.lastPathComponent.isEmpty
                    ? name : url.lastPathComponent
                let dest = NativeToolSupport.filesHostURL
                    .appendingPathComponent(destName)
                try? FileManager.default.removeItem(at: dest)
                if (try? FileManager.default.copyItem(
                    at: url, to: dest)) != nil {
                    imported.append(destName)
                }
            }
            guard !imported.isEmpty else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .failed("文件复制进 app 文件目录失败。"), args)
            }
            return succeed(tool, action, stdoutFd, [
                "imported": imported,
                "summary_zh": "已导入 \(imported.count) 个文件到 app 文件目录：\(imported.joined(separator: "、"))",
            ], args)
        }

        if action == "export" {
            guard let filePath = args.positionals.dropFirst().first,
                  let host = NativeToolSupport.hostPath(forAppPath: filePath),
                  FileManager.default.fileExists(atPath: host) else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .notFound("找不到要导出的文件。用法：apple-files export x.txt"),
                            args, help: helpText)
            }
            let urls: [URL]? = NativePresenter.present { _, done in
                let picker = UIDocumentPickerViewController(
                    forExporting: [URL(fileURLWithPath: host)],
                    asCopy: true)
                let delegate = Delegate()
                delegate.done = done
                NativePresenter.retain(delegate)
                picker.delegate = delegate
                return picker
            }
            guard let urls, !urls.isEmpty else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .failed("用户取消了导出。"), args)
            }
            return succeed(tool, action, stdoutFd, [
                "exported": filePath,
                "summary_zh": "用户已把 \(filePath) 保存到所选位置。",
            ], args)
        }

        return fail(tool, action, stdoutFd, stderrFd,
                    .invalidArgs("未知子命令。用 import/export。"),
                    args, help: helpText)
    }

    private static let helpText = """
    apple-files import            弹文件选择器，导入到 app 文件目录
    apple-files export <相对路径>  把 app 文件存到用户选的位置
    """
}

// MARK: - apple-camera / apple-qr

private final class NativeImagePickerDelegate: NSObject,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    var done: ((UIImage?) -> Void)?
    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info:
            [UIImagePickerController.InfoKey: Any]
    ) {
        picker.dismiss(animated: true)
        done?(info[.originalImage] as? UIImage)
        NativePresenter.release(self)
    }
    func imagePickerControllerDidCancel(
        _ picker: UIImagePickerController
    ) {
        picker.dismiss(animated: true)
        done?(nil)
        NativePresenter.release(self)
    }
}

private func capturePhoto() -> UIImage?? {
    NativePresenter.present(deadlineSeconds: 180) { _, done in
        guard UIImagePickerController.isSourceTypeAvailable(.camera)
        else {
            done(nil)
            return nil
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        let delegate = NativeImagePickerDelegate()
        delegate.done = done
        NativePresenter.retain(delegate)
        picker.delegate = delegate
        return picker
    }
}

@objc public final class NativeCameraCommand: NSObject {
    private static let tool = "apple-camera"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, valueOptions: ["--name"])
        let action = "capture"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        guard UIImagePickerController.isSourceTypeAvailable(.camera)
        else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("相机不可用。"), args)
        }
        guard let image = capturePhoto() ?? nil else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .failed("用户取消拍照，或等了 180 秒没拍。"), args)
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.9) else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .failed("照片编码失败。"), args)
        }
        var name = args.value("--name") ?? ""
        name = (name as NSString).lastPathComponent
        if name.isEmpty {
            name = "camera-\(Int(Date().timeIntervalSince1970)).jpg"
        } else if !name.lowercased().hasSuffix(".jpg") {
            name += ".jpg"
        }
        let photosDir = NativeToolSupport.filesHostURL
            .appendingPathComponent("photos", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: photosDir, withIntermediateDirectories: true)
        let dest = photosDir.appendingPathComponent(name)
        do {
            try jpeg.write(to: dest, options: .atomic)
        } catch {
            return fail(tool, action, stdoutFd, stderrFd,
                        .failed("保存照片失败：\(error.localizedDescription)"),
                        args)
        }
        return succeed(tool, action, stdoutFd, [
            "path": "photos/\(name)", "bytes": jpeg.count,
            "summary_zh": "已拍照并保存到 photos/\(name)，聊天里会显示预览。",
        ], args)
    }

    private static let helpText = """
    apple-camera [--name x.jpg] — 打开相机拍照，存到 photos/ 并贴进聊天。
    """
}

@objc public final class NativeQRCommand: NSObject {
    private static let tool = "apple-qr"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, valueOptions: ["--name", "--file"])
        let action = args.positionals.first ?? "generate"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }

        if action == "generate" {
            let text = args.positionals.dropFirst()
                .joined(separator: " ")
            guard !text.isEmpty else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .invalidArgs("用法：apple-qr generate <文字或链接>"),
                            args, help: helpText)
            }
            guard let filter = CIFilter(name: "CIQRCodeGenerator")
            else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .unavailable("二维码生成器不可用。"), args)
            }
            filter.setValue(Data(text.utf8), forKey: "inputMessage")
            filter.setValue("M", forKey: "inputCorrectionLevel")
            guard let output = filter.outputImage else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .failed("二维码生成失败。"), args)
            }
            let scaled = output.transformed(
                by: CGAffineTransform(scaleX: 12, y: 12))
            let context = CIContext()
            guard let cg = context.createCGImage(
                scaled, from: scaled.extent),
                  let png = UIImage(cgImage: cg).pngData() else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .failed("二维码图片编码失败。"), args)
            }
            var name = (args.value("--name") ?? "")
            name = (name as NSString).lastPathComponent
            if name.isEmpty {
                name = "qr-\(Int(Date().timeIntervalSince1970)).png"
            } else if !name.lowercased().hasSuffix(".png") {
                name += ".png"
            }
            let photosDir = NativeToolSupport.filesHostURL
                .appendingPathComponent("photos", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: photosDir, withIntermediateDirectories: true)
            let dest = photosDir.appendingPathComponent(name)
            do {
                try png.write(to: dest, options: .atomic)
            } catch {
                return fail(tool, action, stdoutFd, stderrFd,
                            .failed("保存二维码失败：\(error.localizedDescription)"),
                            args)
            }
            return succeed(tool, action, stdoutFd, [
                "path": "photos/\(name)", "text": text,
                "summary_zh": "二维码已生成 photos/\(name)，聊天里会显示。",
            ], args)
        }

        if action == "scan" {
            var image: UIImage? = nil
            if let file = args.value("--file") {
                if let host = NativeToolSupport.hostPath(forAppPath: file) {
                    image = UIImage(contentsOfFile: host)
                }
                guard image != nil else {
                    return fail(tool, action, stdoutFd, stderrFd,
                                .notFound("读不到图片 \(file)。"), args)
                }
            } else {
                guard UIImagePickerController
                    .isSourceTypeAvailable(.camera) else {
                    return fail(tool, action, stdoutFd, stderrFd,
                                .unavailable("相机不可用。"), args)
                }
                image = capturePhoto() ?? nil
                guard image != nil else {
                    return fail(tool, action, stdoutFd, stderrFd,
                                .failed("用户取消扫码拍照。"), args)
                }
            }
            guard let ci = image.flatMap({ CIImage(image: $0) }),
                  let detector = CIDetector(
                    ofType: CIDetectorTypeQRCode, context: nil,
                    options: [CIDetectorAccuracy:
                                CIDetectorAccuracyHigh]) else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .failed("二维码识别器不可用。"), args)
            }
            let features = detector.features(in: ci)
                .compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            guard !features.isEmpty else {
                return fail(tool, action, stdoutFd, stderrFd,
                            .notFound("照片里没识别到二维码。"), args)
            }
            return succeed(tool, action, stdoutFd, [
                "codes": features,
                "summary_zh": "识别到二维码：\(features.joined(separator: "；"))",
            ], args)
        }

        return fail(tool, action, stdoutFd, stderrFd,
                    .invalidArgs("未知子命令。用 generate/scan。"),
                    args, help: helpText)
    }

    private static let helpText = """
    apple-qr generate <文字> [--name x.png]   生成二维码贴进聊天
    apple-qr scan [--file inbox/x.jpg]   拍照或读图识别二维码
    """
}

// MARK: - apple-translate

@objc public final class NativeTranslateCommand: NSObject {
    private static let tool = "apple-translate"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, valueOptions: ["--from", "--to"])
        let action = "translate"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        let text = args.positionals.joined(separator: " ")
        guard !text.isEmpty else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .invalidArgs("用法：apple-translate --to en 你好（--from 可省略自动识别）"),
                        args, help: helpText)
        }
        guard #available(iOS 26.0, *) else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("无界面翻译需要 iOS 26+，这台系统版本不够。"),
                        args)
        }
        let target = args.value("--to") ?? "zh-Hans"
        var source = args.value("--from") ?? ""
        if source.isEmpty {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(text)
            source = recognizer.dominantLanguage?.rawValue ?? ""
        }
        guard !source.isEmpty else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .invalidArgs("识别不出源语言，请加 --from en/zh/ja 等。"),
                        args)
        }
        struct Outcome { var text: String?; var error: String? }
        let outcome: Outcome? = NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(30)
        ) { done in
            Task {
                do {
                    let session = try TranslationSession(
                        installedSource: Locale.Language(
                            identifier: source),
                        target: Locale.Language(identifier: target))
                    let response = try await session.translate(text)
                    done(Outcome(text: response.targetText,
                                 error: nil))
                } catch {
                    done(Outcome(text: nil,
                                 error: error.localizedDescription))
                }
            }
        }
        guard let outcome else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .timeout("翻译超时。"), args)
        }
        guard let translated = outcome.text else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable(
                            "翻译失败：\(outcome.error ?? "未知")。多半是语言包没下载——先在系统「翻译」app 里下载 \(source) 和 \(target) 语言包再试。"),
                        args)
        }
        return succeed(tool, action, stdoutFd, [
            "source": source, "target": target,
            "original": text, "translated": translated,
            "summary_zh": translated,
        ], args)
    }

    private static let helpText = """
    apple-translate [--from en] --to zh-Hans <文字>
    系统 Translation 框架离线翻译（iOS 26+，语言包需已下载）。
    """
}

// MARK: - apple-shortcuts

@objc public final class NativeShortcutsCommand: NSObject {
    private static let tool = "apple-shortcuts"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(
            arguments, valueOptions: ["--name", "--input"])
        var rest = args.positionals
        if rest.first == "run" { rest.removeFirst() }
        let action = "run"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd,
            helpText: helpText) { return stop }
        let name = args.value("--name") ?? rest.first ?? ""
        guard !name.isEmpty else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .invalidArgs("用法：apple-shortcuts run --name 快捷指令名 [--input 文字]"),
                        args, help: helpText)
        }
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        var items = [URLQueryItem(name: "name", value: name)]
        if let input = args.value("--input") {
            items.append(URLQueryItem(name: "input", value: input))
        }
        components.queryItems = items
        guard let url = components.url else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .invalidArgs("快捷指令名无法组成链接。"), args)
        }
        let opened: Bool? = NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(10)
        ) { done in
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { ok in
                    done(ok)
                }
            }
        }
        guard opened == true else {
            return fail(tool, action, stdoutFd, stderrFd,
                        .unavailable("打不开快捷指令 app。"), args)
        }
        return succeed(tool, action, stdoutFd, [
            "name": name, "launched": true,
            "summary_zh": "已启动快捷指令「\(name)」（会切到快捷指令 app；拿不到运行结果，指令不存在时系统会报错）。",
            "note": "只能启动，不能读结果/列出已有快捷指令。",
        ], args)
    }

    private static let helpText = """
    apple-shortcuts run --name <名字> [--input <文字>]
    启动已有快捷指令；拿不到结果，不能列出指令。
    """
}
