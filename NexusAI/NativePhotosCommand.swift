// NativePhotosCommand.swift
// Desire — `apple-photos` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-photos (list/export
// subcommands, assets with id/created/width/height/location, JSON
// envelope, --help on stderr, exit codes 0/1/2/3/4); original code, no
// Minis source reproduced.
//
// Threading/deadline: run(...) blocks the tool thread; every async
// Photos call is awaited through NativeToolSupport.awaitValue with a 30 s total
// deadline (iCloud originals may need a download — network access is
// allowed and a slow fetch surfaces as exit 4, never a hang).
//
// Permission: PHPhotoLibrary readWrite (NSPhotoLibraryUsageDescription),
// requested lazily. Limited access is handled honestly: list/export work
// on the user-selected subset and every response carries
// access:"limited" so the agent knows the library view is partial.
// Denied/restricted -> exit 3 with Chinese guidance.
//
// Export: original image data is decoded and re-encoded as JPEG into the
// app files (photos/<name>), downscaled to a
// 2048 px long edge when larger, so caller tools get a bounded file.
// original_bytes / downscaled report exactly what happened.

import Foundation
import Photos
import UIKit

@objc public final class NativePhotosCommand: NSObject {

    private static let tool = "apple-photos"
    private static let exportMaxDimension: CGFloat = 2048

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments,
                                    valueOptions: ["--limit", "--id",
                                                   "--name"])
        let subcommands = ["list", "export", "latest"]
        let action = subcommands.contains(args.positionals.first ?? "")
            ? args.positionals[0] : "list"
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
        let deadline = Date().addingTimeInterval(30)

        // Authorization (lazy prompt on first use).
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            let granted = NativeToolSupport.awaitValue(deadline: deadline) { done in
                PHPhotoLibrary.requestAuthorization(for: .readWrite) {
                    done($0)
                }
            }
            guard let granted else {
                return fail(.timeout("等待相册授权超时。确认授权弹窗后重试。"))
            }
            status = granted
        }
        guard status == .authorized || status == .limited else {
            return fail(.permissionDenied(
                "相册权限未开启。请在 设置 > 隐私与安全性 > 照片 中允许 Desire 访问（全部或选中的照片），然后重试。"))
        }
        let access = status == .limited ? "limited" : "full"

        switch action {
        case "list":
            let limit = min(max(args.intValue("--limit", default: 20), 1),
                            200)
            let options = PHFetchOptions()
            options.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: false)]
            options.fetchLimit = limit
            let fetch = PHAsset.fetchAssets(with: options)
            var assets: [[String: Any]] = []
            fetch.enumerateObjects { asset, _, _ in
                assets.append(describe(asset))
            }
            var data: [String: Any] = [
                "assets": assets, "count": assets.count, "access": access,
                "summary_zh": "最近 \(assets.count) 项媒体（按拍摄时间倒序）。",
            ]
            if access == "limited" {
                data["note"] = "当前为「选中的照片」有限访问，只看得到用户选定的子集。"
            }
            return NativeToolSupport.succeed(tool: tool, action: action,
                                      stdoutFd: stdoutFd, data: data,
                                      args: args)

        case "export", "latest":
            let asset: PHAsset?
            if action == "latest" {
                let options = PHFetchOptions()
                options.sortDescriptors = [
                    NSSortDescriptor(key: "creationDate", ascending: false)]
                options.fetchLimit = 1
                asset = PHAsset.fetchAssets(with: .image, options: options)
                    .firstObject
                guard asset != nil else {
                    return fail(.notFound(access == "limited"
                        ? "有限访问的选中照片里没有图片。请在设置里多选几张，或改用 list 查看。"
                        : "相册里没有图片。"))
                }
            } else {
                var rest = args.positionals
                rest.removeFirst() // "export"
                guard let id = args.value("--id") ?? rest.first else {
                    return fail(.invalidArgs(
                        "export 需要 --id <asset-id>（先用 apple-photos list 查 id）。"),
                        help: true)
                }
                asset = PHAsset.fetchAssets(withLocalIdentifiers: [id],
                                            options: nil).firstObject
                guard asset != nil else {
                    return fail(.notFound(
                        "找不到 id 为「\(id)」的照片（可能已被删除，或不在有限访问的选中范围内）。先用 apple-photos list 确认。"))
                }
            }
            guard let asset else {
                return fail(.notFound("找不到要导出的照片。"))
            }
            guard asset.mediaType == .image else {
                return fail(.failed(
                    "该媒体不是图片（media_type=\(mediaTypeName(asset.mediaType))），export 只支持图片。"))
            }
            switch exportJPEG(asset: asset,
                              requestedName: args.value("--name"),
                              deadline: deadline) {
            case .failure(let error):
                return fail(error)
            case .success(var data):
                data["access"] = access
                data["asset"] = describe(asset)
                return NativeToolSupport.succeed(tool: tool, action: action,
                                          stdoutFd: stdoutFd, data: data,
                                          args: args)
            }

        default:
            return fail(.invalidArgs("未知子命令。"), help: true)
        }
    }

    // MARK: - Export

    private static func exportJPEG(asset: PHAsset,
                                   requestedName: String?,
                                   deadline: Date)
        -> Result<[String: Any], NativeToolSupport.CommandError> {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true // iCloud originals
        options.isSynchronous = false

        struct Payload {
            let data: Data?
            let uti: String?
            let error: String?
        }
        let payload = NativeToolSupport.awaitValue(deadline: deadline) { done in
            PHImageManager.default().requestImageDataAndOrientation(
                for: asset, options: options) { data, uti, _, info in
                // Degraded previews arrive first in some modes; with
                // highQualityFormat only the final image is delivered.
                if let degraded = info?[PHImageResultIsDegradedKey]
                    as? Bool, degraded {
                    return
                }
                let err = (info?[PHImageErrorKey] as? NSError)?
                    .localizedDescription
                done(Payload(data: data, uti: uti, error: err))
            }
        }
        guard let payload else {
            return .failure(.timeout(
                "导出照片超时（总时限 30 秒，可能是 iCloud 原图下载慢）。网络好时重试。"))
        }
        guard let originalData = payload.data else {
            return .failure(.failed(
                "读取照片数据失败\(payload.error.map { "：\($0)" } ?? "")。"))
        }
        guard let image = UIImage(data: originalData) else {
            return .failure(.failed("照片数据无法解码，无法导出为 JPEG。"))
        }

        let longEdge = max(image.size.width, image.size.height)
            * image.scale
        let downscaled = longEdge > exportMaxDimension
        let outputImage: UIImage
        if downscaled {
            let ratio = exportMaxDimension / longEdge
            let target = CGSize(width: image.size.width * image.scale * ratio,
                                height: image.size.height * image.scale * ratio)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            outputImage = UIGraphicsImageRenderer(size: target,
                                                  format: format)
                .image { _ in
                    image.draw(in: CGRect(origin: .zero, size: target))
                }
        } else if image.imageOrientation != .up {
            // Bake orientation into pixels so app tools see it upright.
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            outputImage = UIGraphicsImageRenderer(size: image.size,
                                                  format: format)
                .image { _ in
                    image.draw(in: CGRect(origin: .zero, size: image.size))
                }
        } else {
            outputImage = image
        }
        guard let jpeg = outputImage.jpegData(compressionQuality: 0.9)
        else {
            return .failure(.failed("JPEG 编码失败。"))
        }

        let name = sanitizedName(requestedName, asset: asset)
        let photosDir = NativeToolSupport.filesHostURL
            .appendingPathComponent("photos", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: photosDir, withIntermediateDirectories: true)
        let hostURL = photosDir.appendingPathComponent(name)
        do {
            try jpeg.write(to: hostURL, options: .atomic)
        } catch {
            return .failure(.failed(
                "写入 app 文件目录失败：\(error.localizedDescription)"))
        }
        return .success([
            "path": "photos/\(name)",
            "name": name,
            "bytes": jpeg.count,
            "original_bytes": originalData.count,
            "original_format": payload.uti ?? "unknown",
            "width": Int(outputImage.size.width * outputImage.scale),
            "height": Int(outputImage.size.height * outputImage.scale),
            "downscaled": downscaled,
            "summary_zh": "已导出到 photos/\(name)（\(jpeg.count) 字节 JPEG"
                + (downscaled ? "，已缩小到长边 2048px" : "") + "）。",
        ])
    }

    /// Basename only, forced .jpg; default derives from creation date.
    private static func sanitizedName(_ requested: String?,
                                      asset: PHAsset) -> String {
        if let requested {
            var base = (requested as NSString).lastPathComponent
            if base.lowercased().hasSuffix(".jpg")
                || base.lowercased().hasSuffix(".jpeg") {
                base = (base as NSString).deletingPathExtension
            }
            let cleaned = base.unicodeScalars.filter {
                CharacterSet.alphanumerics
                    .union(CharacterSet(charactersIn: "-_"))
                    .contains($0)
            }
            let name = String(String.UnicodeScalarView(cleaned))
            if !name.isEmpty { return name + ".jpg" }
        }
        let stamp = asset.creationDate.map {
            Int($0.timeIntervalSince1970)
        } ?? Int(Date().timeIntervalSince1970)
        return "photo-\(stamp).jpg"
    }

    // MARK: - Description

    private static func describe(_ asset: PHAsset) -> [String: Any] {
        var entry: [String: Any] = [
            "id": asset.localIdentifier,
            "width": asset.pixelWidth,
            "height": asset.pixelHeight,
            "media_type": mediaTypeName(asset.mediaType),
            "is_favorite": asset.isFavorite,
        ]
        if let created = asset.creationDate {
            entry["created"] = NativeToolSupport.iso(created)
        }
        if asset.mediaType == .video {
            entry["duration_s"] = asset.duration
        }
        if let location = asset.location {
            entry["location"] = [
                "latitude": location.coordinate.latitude,
                "longitude": location.coordinate.longitude,
            ]
        }
        return entry
    }

    private static func mediaTypeName(_ type: PHAssetMediaType) -> String {
        switch type {
        case .image: return "image"
        case .video: return "video"
        case .audio: return "audio"
        default: return "unknown"
        }
    }

    private static let helpText = """
    apple-photos - Photo library access (Photos framework)

    USAGE:
      apple-photos [list] [--limit N]
      apple-photos export --id <asset-id> [--name <filename>]
      apple-photos latest [--name <filename>]

    COMMANDS:
      list      Recent assets metadata, newest first (default)
      export    Write one photo as JPEG into photos/, return file path
      latest    Export the most recent photo

    OPTIONS:
      --help, -h        Show this help message
      --compact         Minimize JSON output
      -q, --quiet       Output only data field
      --limit <N>       list count (default: 20, max: 200)
      --id <asset-id>   Asset id from list output
      --name <filename> Export filename (basename only, forced .jpg)

    NOTES:
      First use prompts for photo access. Limited ("selected photos")
      access works on that subset only and is reported as access:"limited".
      Exports are JPEG, downscaled to a 2048px long edge when larger
      (original_bytes/downscaled say what happened). iCloud originals are
      downloaded on demand inside a 30s deadline.

    EXAMPLES:
      apple-photos list --limit 5 -q
      apple-photos latest
      apple-photos export --id <id-from-list> --name receipt.jpg

    """
}
