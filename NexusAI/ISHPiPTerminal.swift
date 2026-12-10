//
//  ISHPiPTerminal.swift
//  NexusAI
//
//  Picture-in-Picture terminal preview for the embedded iSH sandbox.
//
//  Honest limitation (by design of the executor, not of this view):
//  ---------------------------------------------------------------
//  The sandbox executor is BATCH: a command's stdout/stderr only come
//  back when the command finishes. There is no live stdout stream to
//  show, so this PiP window shows exactly what is knowable:
//    * the currently running command + a 1-second elapsed timer, and
//    * the tail (last ~10 lines) of the most recently finished outputs.
//  It must never be described to the user as a live terminal.
//
//  Coordinator requirements (not handled in this file):
//    * Info.plist: UIBackgroundModes must contain "audio", otherwise
//      PiP stops as soon as the app leaves the foreground. No
//      entitlement is needed (free AltStore sideload is fine).
//    * ISHSandbox must provide SandboxEvent + addEventObserver exactly
//      as assumed below; callbacks may arrive on an arbitrary queue.
//
//  Anchor-view choice:
//  -------------------
//  AVPictureInPictureController needs the AVSampleBufferDisplayLayer
//  to live in a visible view hierarchy when PiP starts; a 1x1 or
//  off-screen / near-transparent anchor makes startPictureInPicture()
//  fail or silently no-op on some iOS versions. So the anchor is a
//  real, visible 240x135 rounded terminal preview pinned to the
//  bottom-trailing corner above the web view, with a close button.
//  It doubles as the in-app preview: if the user taps PiP's restore
//  button to come back to the app, the preview stays on screen (and
//  keeps updating) until closed via its button or toggle(). While
//  PiP itself is active the anchor is hidden (alpha = 0) so it does
//  not duplicate the floating window inside the app.
//

import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import UIKit

/// PiP terminal preview for sandbox activity.
///
/// Threading: main-queue confined. `toggle()`, `start()`, `stop()` and
/// `isActive` must be called on the main queue (NativeBridge does).
/// Sandbox events are hopped to the main queue internally.
final class ISHPiPTerminal: NSObject {

    static let shared = ISHPiPTerminal()

    // MARK: - Public state

    /// Whether PiP is supported on this device at all.
    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// True while the terminal is on screen in any form: the in-app
    /// preview anchor is attached, or PiP is active. (PiP start is
    /// asynchronous, so `isPictureInPictureActive` alone would report
    /// false during the start transition.)
    var isActive: Bool {
        controller?.isPictureInPictureActive == true || anchorView != nil
    }

    // MARK: - Session objects (created per start, torn down on stop)

    private var anchorView: UIView?
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var controller: AVPictureInPictureController?
    /// Set in willStart; distinguishes "PiP is starting/active, stop
    /// must go through stopPictureInPicture()" from "only the preview
    /// is showing, tear down immediately".
    private var pipHasStarted = false
    /// Set when the user restores from PiP back into the app: keep the
    /// in-app preview instead of tearing the whole session down.
    private var keepPreviewAfterStop = false

    // MARK: - Sandbox state (main queue only)

    private enum LineKind {
        case command
        case stdout
        case stderr
    }

    private struct TerminalLine {
        let text: String
        let kind: LineKind
    }

    private var currentCommand: String?
    private var currentStartedAt: Date?
    /// Set when the user manually closes the terminal while a command
    /// is running: auto-start stays off for the rest of that command
    /// and re-arms on the next .started event (Minis-style auto popup,
    /// manual close respected).
    private var suppressAutoStart = false
    private var lastExitInfo: String?
    private var historyLines: [TerminalLine] = []
    private var elapsedTimer: Timer?

    // MARK: - Init

    private override init() {
        super.init()
        // Registered exactly once for the life of the singleton, even
        // while PiP is stopped, so history is already populated the
        // first time the user opens the terminal.
        ISHSandbox.shared.addEventObserver { [weak self] event in
            DispatchQueue.main.async {
                self?.handle(event)
            }
        }
    }

    // MARK: - Public controls (main queue)

    /// Starts if stopped, stops if active. Returns the resulting
    /// active state (false if PiP is unsupported or start was refused).
    @discardableResult
    func toggle() -> Bool {
        if isActive {
            stop()
            return false
        }
        return start()
    }

    /// Shows the in-app preview and starts PiP from it.
    /// Returns false (showing nothing) when PiP is unsupported or no
    /// key window is available yet.
    @discardableResult
    func start() -> Bool {
        guard isSupported else {
            NSLog("[ISHPiPTerminal] 本机不支持画中画，无法启动")
            return false
        }
        guard anchorView == nil else {
            // Preview already up (e.g. restored from PiP, or PiP
            // failed to start earlier): make it visible/current, and
            // retry PiP if no controller is attached.
            anchorView?.alpha = 1
            renderFrame()
            if controller == nil, let displayLayer {
                beginPictureInPicture(with: displayLayer)
            }
            return true
        }
        guard let window = Self.keyWindow() else {
            NSLog("[ISHPiPTerminal] 找不到 key window，无法启动画中画")
            return false
        }

        activateAudioSession()

        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspectFill
        layer.backgroundColor = Self.backgroundColor.cgColor
        configureTimebase(for: layer)

        let anchor = makeAnchorView(displayLayer: layer)
        window.addSubview(anchor)
        NSLayoutConstraint.activate([
            anchor.widthAnchor.constraint(equalToConstant: 240),
            anchor.heightAnchor.constraint(equalToConstant: 135),
            anchor.leadingAnchor.constraint(
                equalTo: window.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            anchor.bottomAnchor.constraint(
                equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -12),
        ])
        anchor.layoutIfNeeded()
        layer.frame = anchor.bounds

        anchorView = anchor
        displayLayer = layer
        pipHasStarted = false
        keepPreviewAfterStop = false

        // Enqueue one frame before creating the controller so PiP
        // never starts on an empty layer.
        renderFrame()
        startElapsedTimerIfNeeded()

        beginPictureInPicture(with: layer)
        return true
    }

    private func beginPictureInPicture(with layer: AVSampleBufferDisplayLayer) {
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        controller = pip
        pipHasStarted = false

        // Start on the next runloop turn: the layer must be in the
        // hierarchy and have presented a frame first, otherwise
        // startPictureInPicture() can fail immediately.
        DispatchQueue.main.async { [weak self, weak pip] in
            guard let self, let pip, self.controller === pip else { return }
            pip.startPictureInPicture()
        }
    }

    /// Stops PiP (if running) and removes the in-app preview.
    func stop() {
        if currentCommand != nil { suppressAutoStart = true }
        guard anchorView != nil || controller != nil else { return }
        keepPreviewAfterStop = false
        if pipHasStarted, let controller {
            // Delegate (didStop / failedToStart) performs cleanup.
            controller.stopPictureInPicture()
        } else {
            cleanupSession()
        }
    }

    // MARK: - Anchor view

    private func makeAnchorView(displayLayer: AVSampleBufferDisplayLayer) -> UIView {
        let anchor = UIView()
        anchor.translatesAutoresizingMaskIntoConstraints = false
        anchor.backgroundColor = Self.backgroundColor
        anchor.layer.cornerRadius = 12
        anchor.layer.masksToBounds = true
        anchor.layer.borderWidth = 1
        anchor.layer.borderColor = UIColor(red: 0.18, green: 0.28, blue: 0.36, alpha: 1).cgColor
        anchor.accessibilityLabel = "NexusAI 沙盒终端预览"

        displayLayer.frame = anchor.bounds
        anchor.layer.addSublayer(displayLayer)

        let closeButton = UIButton(type: .custom)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setTitle("×", for: .normal)
        closeButton.setTitleColor(.white, for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 18, weight: .medium)
        closeButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        closeButton.layer.cornerRadius = 14
        closeButton.accessibilityLabel = "关闭沙盒终端"
        closeButton.addTarget(self, action: #selector(closeButtonTapped), for: .touchUpInside)
        anchor.addSubview(closeButton)
        NSLayoutConstraint.activate([
            closeButton.widthAnchor.constraint(equalToConstant: 28),
            closeButton.heightAnchor.constraint(equalToConstant: 28),
            closeButton.topAnchor.constraint(equalTo: anchor.topAnchor, constant: 6),
            closeButton.trailingAnchor.constraint(equalTo: anchor.trailingAnchor, constant: -6),
        ])
        return anchor
    }

    @objc private func closeButtonTapped() {
        stop()
    }

    private func cleanupSession() {
        stopElapsedTimer()
        controller = nil
        displayLayer = nil
        anchorView?.removeFromSuperview()
        anchorView = nil
        pipHasStarted = false
        keepPreviewAfterStop = false
    }

    private static func keyWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    /// PiP over a sample-buffer layer still needs a playback audio
    /// session to survive backgrounding (paired with the "audio"
    /// background mode the coordinator adds to Info.plist).
    /// `.mixWithOthers` so we never duck or interrupt other audio.
    /// The session is deliberately not deactivated on stop: NexusAI's
    /// own speech playback shares it, and deactivating could cut that
    /// off mid-sentence.
    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            NSLog("[ISHPiPTerminal] 激活音频会话失败，画中画可能无法在后台保持：%@", "\(error)")
        }
    }

    // MARK: - Sandbox events

    private func handle(_ event: SandboxEvent) {
        switch event.kind {
        case .started:
            currentCommand = event.command
            currentStartedAt = Date()
            // Minis-style: pop the terminal window automatically when
            // a sandbox command starts (foreground only; start()
            // itself guards PiP support and key window).
            if !suppressAutoStart, !isActive,
               UIApplication.shared.applicationState == .active {
                start()
            }
            startElapsedTimerIfNeeded()
        case .finished:
            // Executor is serial, so a finish always belongs to the
            // running command even if the strings differ cosmetically.
            currentCommand = nil
            currentStartedAt = nil
            suppressAutoStart = false
            stopElapsedTimer()
            appendHistory(for: event)
            if let exitCode = event.exitCode {
                lastExitInfo = "上次结束 · 退出码 \(exitCode)"
            } else {
                lastExitInfo = "上次结束 · 退出码未知"
            }
            if let durationMs = event.durationMs {
                lastExitInfo! += " · 用时 \(Self.formatDuration(ms: durationMs))"
            }
        }
        // Only repaint when something is on screen; state above is
        // kept regardless so the next start() shows current data.
        if anchorView != nil {
            renderFrame()
        }
    }

    private func appendHistory(for event: SandboxEvent) {
        historyLines.append(TerminalLine(text: "$ \(event.command)", kind: .command))
        for line in Self.nonEmptyLines(event.stdoutTail) {
            historyLines.append(TerminalLine(text: line, kind: .stdout))
        }
        for line in Self.nonEmptyLines(event.stderrTail) {
            historyLines.append(TerminalLine(text: line, kind: .stderr))
        }
        // Keep a modest backlog; only the last ~10 lines are drawn.
        if historyLines.count > 60 {
            historyLines.removeFirst(historyLines.count - 60)
        }
    }

    private static func nonEmptyLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.count > 200 ? String($0.prefix(200)) : $0 }
    }

    // MARK: - Elapsed timer

    private func startElapsedTimerIfNeeded() {
        guard currentCommand != nil, anchorView != nil, elapsedTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.renderFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    // MARK: - Frame rendering

    private static let frameWidth = 480
    private static let frameHeight = 270
    private static let backgroundColor = UIColor(
        red: 11.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0, alpha: 1) // #0B0F14
    private static let greenColor = UIColor(
        red: 0.35, green: 0.95, blue: 0.55, alpha: 1)
    private static let textColor = UIColor(
        red: 0.84, green: 0.89, blue: 0.94, alpha: 1)
    private static let mutedColor = UIColor(
        red: 0.45, green: 0.55, blue: 0.65, alpha: 1)
    private static let errorColor = UIColor(
        red: 1.0, green: 0.62, blue: 0.42, alpha: 1)

    /// Draws the current state into a 480x270 pixel buffer and
    /// enqueues it. Called on sandbox events, on start, and once per
    /// second while a command runs (elapsed clock); never polled
    /// while idle.
    private func renderFrame() {
        guard let displayLayer else { return }
        if displayLayer.status == .failed {
            NSLog("[ISHPiPTerminal] 显示层失败，正在重置：%@",
                  "\(String(describing: displayLayer.error))")
            displayLayer.flush()
        }
        guard let image = drawTerminalImage(),
              let pixelBuffer = makePixelBuffer(from: image),
              let sampleBuffer = makeSampleBuffer(from: pixelBuffer)
        else {
            NSLog("[ISHPiPTerminal] 生成画中画帧失败")
            return
        }
        displayLayer.enqueue(sampleBuffer)
    }

    private func drawTerminalImage() -> UIImage? {
        let size = CGSize(width: Self.frameWidth, height: Self.frameHeight)
        let renderer = UIGraphicsImageRenderer(size: size)
        // Snapshot state up front; drawing closures should not read
        // mutable properties piecemeal.
        let command = currentCommand
        let startedAt = currentStartedAt
        let exitInfo = lastExitInfo
        let lines = Array(historyLines.suffix(10))

        return renderer.image { context in
            let cg = context.cgContext
            Self.backgroundColor.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            let padding: CGFloat = 16
            let contentWidth = size.width - padding * 2

            // Title row: name on the left, run state on the right.
            Self.drawText(
                "NexusAI 沙盒",
                in: CGRect(x: padding, y: 12, width: contentWidth - 90, height: 24),
                font: .systemFont(ofSize: 18, weight: .semibold),
                color: Self.greenColor)
            Self.drawText(
                command == nil ? "空闲" : "运行中",
                in: CGRect(x: size.width - padding - 80, y: 14, width: 80, height: 22),
                font: .systemFont(ofSize: 14, weight: .medium),
                color: command == nil ? Self.mutedColor : Self.greenColor,
                alignment: .right)

            // Divider.
            UIColor(red: 0.16, green: 0.24, blue: 0.31, alpha: 1).setFill()
            cg.fill(CGRect(x: padding, y: 44, width: contentWidth, height: 1))

            // Current command (or idle placeholder) + elapsed / last exit.
            let mono = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
            let monoSmall = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            if let command {
                Self.drawText(
                    "$ \(command)",
                    in: CGRect(x: padding, y: 52, width: contentWidth, height: 20),
                    font: mono, color: .white)
                let elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? 0
                Self.drawText(
                    "已运行 \(Self.formatElapsed(seconds: elapsed))（输出在命令结束后显示）",
                    in: CGRect(x: padding, y: 76, width: contentWidth, height: 18),
                    font: monoSmall, color: Self.mutedColor)
            } else {
                Self.drawText(
                    "（空闲，等待命令）",
                    in: CGRect(x: padding, y: 52, width: contentWidth, height: 20),
                    font: mono, color: Self.mutedColor)
                Self.drawText(
                    exitInfo ?? "尚无已完成的命令",
                    in: CGRect(x: padding, y: 76, width: contentWidth, height: 18),
                    font: monoSmall, color: Self.mutedColor)
            }

            // Tail of finished output, last ~10 lines.
            if lines.isEmpty {
                Self.drawText(
                    "暂无输出",
                    in: CGRect(x: padding, y: 104, width: contentWidth, height: 18),
                    font: monoSmall, color: Self.mutedColor)
            } else {
                var y: CGFloat = 102
                for line in lines {
                    let color: UIColor
                    switch line.kind {
                    case .command: color = Self.greenColor
                    case .stdout: color = Self.textColor
                    case .stderr: color = Self.errorColor
                    }
                    Self.drawText(
                        line.text,
                        in: CGRect(x: padding, y: y, width: contentWidth, height: 16),
                        font: monoSmall, color: color)
                    y += 15
                }
            }
        }
    }

    private static func drawText(
        _ text: String,
        in rect: CGRect,
        font: UIFont,
        color: UIColor,
        alignment: NSTextAlignment = .left
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
    }

    private func makePixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        guard let cgImage = image.cgImage else { return nil }
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
        ]
        var pixelBuffer: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Self.frameWidth,
            Self.frameHeight,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer)
        guard createStatus == kCVReturnSuccess, let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: Self.frameWidth,
                height: Self.frameHeight,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }

        // CGContext origin is bottom-left, UIImage drawing is
        // top-left: flip so the frame is not upside down.
        context.translateBy(x: 0, y: CGFloat(Self.frameHeight))
        context.scaleBy(x: 1, y: -1)
        context.draw(
            cgImage,
            in: CGRect(x: 0, y: 0, width: Self.frameWidth, height: Self.frameHeight))
        return pixelBuffer
    }

    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription)
        guard formatStatus == noErr, let formatDescription else { return nil }

        // Presentation time on the host clock, matching the layer's
        // control timebase (see configureTimebase). Duration is a
        // nominal 1s; the next frame replaces this one by PTS, and
        // the layer retains the last frame while idle.
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        guard createStatus == noErr else { return nil }
        return sampleBuffer
    }

    /// The display layer needs a timebase on the same clock as the
    /// frames' presentation timestamps, running at rate 1, or frames
    /// are treated as not-yet-due / long-expired and never shown.
    private func configureTimebase(for layer: AVSampleBufferDisplayLayer) {
        var timebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase)
        guard status == noErr, let timebase else {
            NSLog("[ISHPiPTerminal] 创建 timebase 失败（%d），帧可能不显示", status)
            return
        }
        CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
        CMTimebaseSetRate(timebase, rate: 1.0)
        layer.controlTimebase = timebase
    }

    // MARK: - Formatting

    private static func formatElapsed(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    private static func formatDuration(ms: Int) -> String {
        if ms < 1000 {
            return "\(ms) 毫秒"
        }
        return String(format: "%.1f 秒", Double(ms) / 1000.0)
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension ISHPiPTerminal: AVPictureInPictureSampleBufferPlaybackDelegate {

    /// This is a live status view, not pausable media.
    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool { false }

    /// Live range: no seekable timeline.
    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        NSLog("[ISHPiPTerminal] 画中画渲染尺寸变为 %dx%d",
              newRenderSize.width, newRenderSize.height)
        // Frames are fixed at 480x270 and aspect-fill scaled by the
        // layer, so no re-render is needed for a size change; just
        // repaint once so the new window is never blank.
        renderFrame()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // Nothing to play or pause; always report the current frame.
        NSLog("[ISHPiPTerminal] 系统请求 setPlaying=%@（状态视图，忽略）",
              playing ? "true" : "false")
        renderFrame()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension ISHPiPTerminal: AVPictureInPictureControllerDelegate {

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        pipHasStarted = true
        NSLog("[ISHPiPTerminal] 画中画即将启动")
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        NSLog("[ISHPiPTerminal] 画中画已启动")
        // Hide the in-app anchor so the terminal is not duplicated
        // inside the app while the floating window is up. The layer
        // stays in the hierarchy, which PiP requires.
        anchorView?.alpha = 0
        renderFrame()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        NSLog("[ISHPiPTerminal] 画中画启动失败，保留应用内预览：%@", "\(error)")
        // Keep the preview visible and usable; drop only the
        // controller so a later toggle() closes the preview and the
        // next start() retries PiP from scratch.
        controller = nil
        pipHasStarted = false
        anchorView?.alpha = 1
        renderFrame()
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        NSLog("[ISHPiPTerminal] 画中画即将停止")
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        NSLog("[ISHPiPTerminal] 画中画已停止")
        if keepPreviewAfterStop {
            // User restored into the app: keep the live preview.
            keepPreviewAfterStop = false
            controller = nil
            pipHasStarted = false
            anchorView?.alpha = 1
            renderFrame()
            startElapsedTimerIfNeeded()
        } else {
            if currentCommand != nil { suppressAutoStart = true }
            cleanupSession()
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void
    ) {
        NSLog("[ISHPiPTerminal] 用户从画中画恢复到应用")
        keepPreviewAfterStop = true
        anchorView?.alpha = 1
        renderFrame()
        completionHandler(true)
    }
}
