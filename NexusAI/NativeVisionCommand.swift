// NativeVisionCommand.swift
// Desire — `apple-vision` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-vision (ocr/classify/
// barcode subcommands, text/lines/classifications/barcodes fields with
// confidence + bbox, JSON envelope, --help on stderr, exit codes
// 0/1/2/3/4); original code, no Minis source reproduced.
//
// Threading/deadline: run(...) blocks the tool thread; Vision's
// perform() is synchronous and cannot be interrupted once started, so the
// input image is capped (long edge <= 4096 px via ImageIO thumbnailing)
// to keep one request well inside the 30 s total deadline on phone
// hardware. No permission needed — input is a file the app can already
// see, resolved through the app files directory.
//
// Path resolution: NativeToolSupport.hostPath(forAppPath:) first; if that file
// does not exist but the literal path does (engine may already have
// translated a bind-mount path), the literal path is used. Otherwise
// exit 1 with guidance to place the image in app files.

import Foundation
import ImageIO
import Vision

@objc public final class NativeVisionCommand: NSObject {

    private static let tool = "apple-vision"
    private static let maxDimension = 4096

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments,
                                    valueOptions: ["--limit", "--lang"])
        let subcommands = ["ocr", "classify", "barcode"]
        let action = subcommands.contains(args.positionals.first ?? "")
            ? args.positionals[0] : "ocr"
        if let stop = NativeToolSupport.preamble(tool: tool, action: action,
                                          args: args, stdoutFd: stdoutFd,
                                          stderrFd: stderrFd,
                                          helpText: helpText) {
            return stop
        }
        func fail(_ error: NativeToolSupport.CommandError,
                  help: Bool = false) -> Int32 {
            NativeToolSupport.fail(tool: tool, action: action, stdoutFd: stdoutFd,
                            stderrFd: stderrFd, error: error, args: args,
                            helpText: help ? helpText : nil)
        }

        var rest = args.positionals
        if subcommands.contains(rest.first ?? "") { rest.removeFirst() }
        guard let filePath = rest.first, rest.count == 1 else {
            return fail(.invalidArgs(
                "用法：apple-vision <ocr|classify|barcode> <图片路径>（相对路径，如 inbox/photo.jpg）"),
                help: true)
        }
        let deadline = Date().addingTimeInterval(30)

        // Resolve file path -> host path.
        let fm = FileManager.default
        let hostCandidate = NativeToolSupport.hostPath(forAppPath: filePath)
        let hostPath: String
        if let hostCandidate, fm.fileExists(atPath: hostCandidate) {
            hostPath = hostCandidate
        } else if fm.fileExists(atPath: filePath) {
            hostPath = filePath
        } else {
            return fail(.notFound(
                "找不到图片「\(filePath)」。请先把图片放进 app 文件目录（如 inbox/），再用相对路径调用。"))
        }

        guard let image = loadImage(atPath: hostPath) else {
            return fail(.failed(
                "无法解码图片「\(filePath)」（格式不支持或文件损坏）。支持 JPEG/PNG/HEIC 等系统可解码格式。"))
        }
        guard Date() < deadline else {
            return fail(.timeout("图片处理超时（总时限 30 秒）。换一张小一点的图片重试。"))
        }

        let handler = VNImageRequestHandler(cgImage: image.cgImage,
                                            orientation: image.orientation,
                                            options: [:])
        let limit = min(max(args.intValue("--limit", default: 10), 1), 50)

        do {
            switch action {
            case "classify":
                let request = VNClassifyImageRequest()
                try handler.perform([request])
                let observations = (request.results ?? [])
                    .filter { $0.confidence > 0.01 }
                    .prefix(limit)
                let labels: [[String: Any]] = observations.map {
                    ["label": $0.identifier,
                     "confidence": Double($0.confidence)]
                }
                var data: [String: Any] = [
                    "classifications": labels,
                    "count": labels.count,
                    "image": imageInfo(image, filePath: filePath),
                ]
                if let top = labels.first,
                   let label = top["label"] as? String,
                   let conf = top["confidence"] as? Double {
                    data["summary_zh"] = String(
                        format: "最可能的类别：%@（置信度 %.0f%%，标签为英文）。",
                        label, conf * 100)
                } else {
                    data["summary_zh"] = "未能识别出明确类别。"
                }
                return NativeToolSupport.succeed(tool: tool, action: action,
                                          stdoutFd: stdoutFd, data: data,
                                          args: args)

            case "barcode":
                let request = VNDetectBarcodesRequest()
                try handler.perform([request])
                let codes: [[String: Any]] = (request.results ?? []).map {
                    var entry: [String: Any] = [
                        "symbology": $0.symbology.rawValue,
                        "confidence": Double($0.confidence),
                        "bbox": bbox($0.boundingBox),
                    ]
                    if let payload = $0.payloadStringValue {
                        entry["payload"] = payload
                    }
                    return entry
                }
                let payloads = codes.compactMap { $0["payload"] as? String }
                return NativeToolSupport.succeed(
                    tool: tool, action: action, stdoutFd: stdoutFd,
                    data: ["barcodes": codes, "count": codes.count,
                           "image": imageInfo(image, filePath: filePath),
                           "summary_zh": codes.isEmpty
                               ? "图片中未检测到条码/二维码。"
                               : "检测到 \(codes.count) 个码：\(payloads.joined(separator: "；"))"],
                    args: args)

            default: // ocr
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                request.usesLanguageCorrection = true
                try handler.perform([request])
                var lines: [[String: Any]] = []
                var texts: [String] = []
                for observation in request.results ?? [] {
                    guard let top = observation.topCandidates(1).first
                    else { continue }
                    texts.append(top.string)
                    lines.append([
                        "text": top.string,
                        "confidence": Double(top.confidence),
                        "bbox": bbox(observation.boundingBox),
                    ])
                }
                let fullText = texts.joined(separator: "\n")
                return NativeToolSupport.succeed(
                    tool: tool, action: action, stdoutFd: stdoutFd,
                    data: ["text": fullText, "lines": lines,
                           "count": lines.count,
                           "image": imageInfo(image, filePath: filePath),
                           "summary_zh": lines.isEmpty
                               ? "图片中未识别到文字。"
                               : "识别到 \(lines.count) 行文字，共 \(fullText.count) 字。"],
                    args: args)
            }
        } catch {
            if Date() >= deadline {
                return fail(.timeout("图片分析超时（总时限 30 秒）。换一张小一点的图片重试。"))
            }
            return fail(.failed("图片分析失败：\(error.localizedDescription)"))
        }
    }

    // MARK: - Image loading (capped size, EXIF orientation preserved)

    private struct LoadedImage {
        let cgImage: CGImage
        let orientation: CGImagePropertyOrientation
        let width: Int
        let height: Int
        let downscaled: Bool
    }

    private static func loadImage(atPath path: String) -> LoadedImage? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?
            .intValue ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?
            .intValue ?? 0
        let orientationRaw = (props?[kCGImagePropertyOrientation]
            as? NSNumber)?.uint32Value ?? 1
        let orientation = CGImagePropertyOrientation(
            rawValue: orientationRaw) ?? .up

        let needsDownscale = max(width, height) > maxDimension
        let cgImage: CGImage?
        if needsDownscale {
            // Thumbnail decode caps memory/CPU for huge photos while
            // keeping aspect; Vision accuracy at 4096px is ample.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
                kCGImageSourceCreateThumbnailWithTransform: false,
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary)
        } else {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard let cgImage else { return nil }
        return LoadedImage(cgImage: cgImage, orientation: orientation,
                           width: width > 0 ? width : cgImage.width,
                           height: height > 0 ? height : cgImage.height,
                           downscaled: needsDownscale)
    }

    private static func imageInfo(_ image: LoadedImage,
                                  filePath: String) -> [String: Any] {
        ["path": filePath, "width": image.width, "height": image.height,
         "downscaled_for_analysis": image.downscaled]
    }

    /// Vision bounding boxes are normalized (0-1), origin bottom-left.
    private static func bbox(_ rect: CGRect) -> [String: Any] {
        ["x": Double(rect.origin.x), "y": Double(rect.origin.y),
         "width": Double(rect.size.width),
         "height": Double(rect.size.height)]
    }

    private static let helpText = """
    apple-vision - On-device image analysis (Vision framework)

    USAGE:
      apple-vision <ocr|classify|barcode> <image-path> [options]

    COMMANDS:
      ocr        Recognize text (Chinese + English, accurate level)
      classify   Top image classification labels (English identifiers)
      barcode    Detect barcodes / QR codes and their payloads

    OPTIONS:
      --help, -h        Show this help message
      --compact         Minimize JSON output
      -q, --quiet       Output only data field
      --limit <N>       Max classify labels (default: 10, max: 50)

    NOTES:
      The image must live in the app files directory: pass a relative path
      such as inbox/photo.jpg. bbox values are normalized 0-1 with a
      bottom-left origin (Vision convention). Images with a long edge over
      4096px are downscaled for analysis only; the file is untouched.

    EXAMPLES:
      apple-vision ocr inbox/receipt.jpg -q
      apple-vision classify inbox/cat.jpg --limit 5
      apple-vision barcode inbox/qr.png

    """
}
