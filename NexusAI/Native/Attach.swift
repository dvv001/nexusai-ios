// Attach.swift — NexusAI native (build 26)
// Attachment intake: fileImporter / PhotosPicker / camera all funnel into
// AttachProcessor, which saves into ISHOffload.workspaceHostURL/inbox
// (guest /var/nexus/inbox) and enforces the attachment limits below.
//
// Build 26 hardening:
// - Images are identified by content (ImageIO type sniffing), never by
//   filename extension alone, in both directions: a renamed image is
//   still treated as an image, a non-image with an image extension is
//   not forced down the image path.
// - Still images are downsampled DURING decode via
//   CGImageSourceCreateThumbnailAtIndex (max pixel size 2048, EXIF
//   orientation applied by ImageIO), so a 48 MP HEIC is never decoded
//   at full resolution just to be shrunk. Re-encoding (JPEG/PNG from a
//   decoded CGImage) also strips EXIF/GPS by construction.
// - Animated GIF and WebP are preserved byte-for-byte (re-encoding
//   would kill animation / fidelity); transparent images encode as
//   PNG instead of being flattened onto JPEG. Preserved originals
//   that carry EXIF/GPS are metadata-stripped first, and an image
//   that cannot be decoded is stripped or REJECTED with an explicit
//   reason — the raw original with GPS never lands in inbox.
// - Copy failures fall back to a chunked stream copy for small files
//   only (never a whole-file in-memory load), and name collisions
//   always rename, never overwrite.
// - Size / count / free-space validation lives here so every intake
//   path shares it. Callers that want the explicit rejection reason
//   use the saveResult variants; save(...) keeps the old Optional
//   shape for existing call sites.

import SwiftUI
import UIKit
import Darwin
import UniformTypeIdentifiers
import ImageIO

/// One attachment staged in the chat input bar, not yet sent.
struct PendingAttachment: Identifiable, Sendable {
    let id = UUID()
    var ref: AttachmentRef
    /// JPEG/PNG data for inline vision, nil when over budget / not an
    /// inline-able image (GIF/WebP originals are file-only).
    var imageData: Data?
    /// Short user-facing note, e.g. "图片过大，仅作为文件发送".
    var note: String?
}

/// Why an attachment was refused. `userMessage` is safe to show as-is.
enum AttachRejection: Error, Equatable {
    case tooLarge(bytes: Int, limit: Int)
    case totalTooLarge(limit: Int)
    case tooManyAttachments(limit: Int)
    case insufficientSpace(needed: Int64, available: Int64)
    case undecodableImage
    case copyFailed

    var userMessage: String {
        switch self {
        case .tooLarge(let bytes, let limit):
            return String(format: "附件约 %.1f MB，超过 %.0f MB 上限，未添加。",
                          Double(bytes) / (1024 * 1024),
                          Double(limit) / (1024 * 1024))
        case .totalTooLarge(let limit):
            return String(format: "一条消息的附件总大小超过 %.0f MB 上限，未添加。",
                          Double(limit) / (1024 * 1024))
        case .tooManyAttachments(let limit):
            return "一条消息最多添加 \(limit) 个附件，未添加。"
        case .insufficientSpace:
            return "设备剩余空间不足，附件未添加。"
        case .undecodableImage:
            return "图片无法解码，且无法安全去除其中的位置等元数据，已拒绝添加（未保存原文件）。"
        case .copyFailed:
            return "附件复制失败，未添加。"
        }
    }
}

enum AttachProcessor {
    /// Total inline image budget per message (contract: 8 MB).
    static let inlineCapBytes = 8 * 1024 * 1024
    /// Longest edge (PIXELS) for inline images; bigger photos are
    /// downsampled during decode.
    static let maxImageDimension = 2048
    /// Hard cap for one attachment. Matches the share extension and
    /// the Store import cap so every intake path agrees.
    static let maxAttachmentBytes = 50 * 1024 * 1024
    /// Attachments per message. Matches PhotosPicker maxSelectionCount.
    static let maxAttachmentsPerMessage = 10
    /// Total staged bytes per message. Without this, 10 x 50 MB
    /// files could be staged (and inbox-copied) in one message.
    /// Callers pass `currentTotalBytes` (sum of staged ref sizes);
    /// the default keeps old call sites compiling but unenforced.
    static let maxTotalBytesPerMessage = 100 * 1024 * 1024
    /// Copy-failure fallback streams only files up to this size; a
    /// bigger file whose copyItem failed is refused instead of being
    /// pulled through memory.
    static let streamFallbackCapBytes = 16 * 1024 * 1024

    static func inboxURL() -> URL {
        let url = ISHOffload.workspaceHostURL
            .appendingPathComponent("inbox", isDirectory: true)
        // This is called in naming loops; only create + mark
        // excluded-from-backup when missing (setResourceValues on
        // every call is needless I/O). Plaintext user files stay
        // out of iCloud/device backup from the moment the inbox
        // exists, not only after the user opens Settings.
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true)
            EngineStore.excludeFromBackup(url)
        }
        return url
    }

    /// Delete inbox files for `refs` whose guestPath is not in
    /// `keepingGuestPaths`. Containment is checked after symlink
    /// resolution, so a crafted ref (/var/nexus/inbox/../secret, or
    /// a symlink pointing out) never deletes outside the inbox.
    /// Used by EngineStore after load-cap drops and backup import;
    /// ChatView's chip/session GC has its own equivalent.
    static func removeUnreferencedInboxFiles(
        _ refs: [AttachmentRef], keepingGuestPaths: Set<String>
    ) {
        let inboxResolved = inboxURL()
            .standardizedFileURL.resolvingSymlinksInPath().path
        for ref in refs
        where ref.guestPath.hasPrefix("/var/nexus/inbox/")
            && !keepingGuestPaths.contains(ref.guestPath) {
            let name = String(ref.guestPath.dropFirst("/var/nexus/inbox/".count))
            guard !name.isEmpty, !name.contains("/") else { continue }
            let dest = inboxURL().appendingPathComponent(name)
            let resolved = dest.standardizedFileURL
                .resolvingSymlinksInPath().path
            guard resolved.hasPrefix(inboxResolved + "/") else { continue }
            try? FileManager.default.removeItem(at: dest)
        }
    }

    // MARK: - Validation (shared by every intake path)

    /// Nil when `byteCount` more bytes may be staged on top of
    /// `currentCount` already-staged attachments: count cap, single
    /// -file cap, and a free-space pre-check against the inbox volume.
    static func validate(byteCount: Int,
                         currentCount: Int,
                         currentTotalBytes: Int = 0) -> AttachRejection? {
        if byteCount < 0 || currentTotalBytes < 0 { return .copyFailed }
        if currentCount >= maxAttachmentsPerMessage {
            return .tooManyAttachments(limit: maxAttachmentsPerMessage)
        }
        if byteCount > maxAttachmentBytes {
            return .tooLarge(bytes: byteCount, limit: maxAttachmentBytes)
        }
        if currentTotalBytes > maxTotalBytesPerMessage - byteCount {
            return .totalTooLarge(limit: maxTotalBytesPerMessage)
        }
        if let free = freeSpaceBytes(), Int64(byteCount) > free {
            return .insufficientSpace(needed: Int64(byteCount),
                                      available: free)
        }
        return nil
    }

    /// Free space on the inbox volume, nil when the system won't say
    /// (validation then skips the space check rather than blocking).
    static func freeSpaceBytes() -> Int64? {
        let values = try? inboxURL().resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let plain = values?.volumeAvailableCapacity {
            return Int64(plain)
        }
        return nil
    }

    // MARK: - Kind classification

    /// "image" | "video" | "file" from a filename extension. Only a
    /// hint (icons, picker defaults): save paths sniff content first.
    static func kind(forExtension ext: String) -> String {
        let e = ext.lowercased()
        if ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp"].contains(e) {
            return "image"
        }
        if ["mov", "mp4", "m4v", "avi", "mkv", "webm"].contains(e) {
            return "video"
        }
        return "file"
    }

    static func kind(forUTType type: UTType?) -> String {
        guard let type = type else { return "file" }
        if type.conforms(to: .image) { return "image" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "video" }
        return "file"
    }

    /// Content-sniffed image type, nil when ImageIO does not recognise
    /// the bytes as an image at all.
    private static func sniffedImageType(_ source: CGImageSource) -> UTType? {
        guard let raw = CGImageSourceGetType(source),
              let type = UTType(raw as String),
              type.conforms(to: .image) else { return nil }
        return type
    }

    // MARK: - Inbox naming / writing (rename on collision, never overwrite)

    /// Unique, shell-safe filename inside inbox: <ts>-<sanitized base>.<ext>
    private static func uniqueInboxName(base: String, ext: String) -> String {
        let ts = Int(Date().timeIntervalSince1970)
        var stem = base
        if let dot = stem.lastIndex(of: ".") {
            stem = String(stem[stem.startIndex..<dot])
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var clean = String(stem.unicodeScalars.map {
            allowed.contains($0) ? Character($0) : "-"
        })
        if clean.isEmpty || clean.allSatisfy({ $0 == "-" }) { clean = "attachment" }
        if clean.count > 40 { clean = String(clean.prefix(40)) }
        let e = String(ext.lowercased()
            .filter { $0.isLetter || $0.isNumber }.prefix(16))
        var name = e.isEmpty ? "\(ts)-\(clean)" : "\(ts)-\(clean).\(e)"
        var counter = 1
        while FileManager.default.fileExists(
            atPath: inboxURL().appendingPathComponent(name).path) {
            counter += 1
            name = e.isEmpty ? "\(ts)-\(clean)-\(counter)"
                             : "\(ts)-\(clean)-\(counter).\(e)"
        }
        return name
    }

    private static func makeRef(name: String, size: Int, kind: String) -> AttachmentRef {
        AttachmentRef(id: UUID().uuidString,
                      name: name,
                      guestPath: "/var/nexus/inbox/\(name)",
                      sizeBytes: size,
                      kind: kind)
    }

    /// Write data to a fresh inbox name. If the chosen name was taken
    /// between picking and writing, pick another — an existing inbox
    /// file is never overwritten.
    private static func writeToInbox(data: Data, base: String,
                                     ext: String) -> String? {
        for _ in 0..<8 {
            let name = uniqueInboxName(base: base, ext: ext)
            let dest = inboxURL().appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: dest.path) { continue }
            // Write to a unique temp, then move: moveItem refuses
            // to overwrite, so a name taken between check and
            // write can never clobber another attachment (a plain
            // atomic write to dest would).
            let temp = inboxURL().appendingPathComponent(
                "nx-tmp-\(UUID().uuidString)")
            do {
                try data.write(to: temp, options: .atomic)
                try FileManager.default.moveItem(at: temp, to: dest)
                return name
            } catch {
                try? FileManager.default.removeItem(at: temp)
                if FileManager.default.fileExists(atPath: dest.path) {
                    continue // lost the name race; pick another
                }
                return nil
            }
        }
        return nil
    }

    /// Chunked stream copy (256 KB at a time) to a fresh inbox name.
    /// Used as the copyItem fallback for small files and to preserve
    /// GIF/WebP originals without loading them whole.
    private static func streamCopyToInbox(from url: URL, base: String,
                                          ext: String) -> (name: String, size: Int)? {
        for _ in 0..<8 {
            let name = uniqueInboxName(base: base, ext: ext)
            let dest = inboxURL().appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: dest.path) { continue }
            // O_EXCL: createFile would truncate an existing file
            // if the name was taken after the check above.
            let fd = open(dest.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if fd < 0 { continue }
            do {
                // Writer first: it owns the fd (closeOnDealloc), so
                // a throwing reader init cannot leak the descriptor.
                let writer = FileHandle(fileDescriptor: fd,
                                        closeOnDealloc: true)
                let reader = try FileHandle(forReadingFrom: url)
                var total = 0
                while let chunk = try reader.read(upToCount: 256 * 1024),
                      !chunk.isEmpty {
                    total += chunk.count
                    guard total <= maxAttachmentBytes else {
                        throw AttachRejection.tooLarge(
                            bytes: total, limit: maxAttachmentBytes)
                    }
                    try writer.write(contentsOf: chunk)
                }
                try writer.close()
                try reader.close()
                return (name, total)
            } catch {
                try? FileManager.default.removeItem(at: dest)
                return nil
            }
        }
        return nil
    }

    /// Copy a file into inbox: FileManager copy first; on failure a
    /// streamed copy, but only for small files (a large file that
    /// copyItem refused is rejected, never loaded whole into memory).
    private static func copyToInbox(from url: URL, base: String,
                                    ext: String,
                                    knownSize: Int?) -> (name: String, size: Int)? {
        var collisions = 0
        for _ in 0..<8 {
            let name = uniqueInboxName(base: base, ext: ext)
            let dest = inboxURL().appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: dest.path) { continue }
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                let size = knownSize
                    ?? ((try? FileManager.default.attributesOfItem(
                            atPath: dest.path))?[.size] as? Int ?? 0)
                return (name, size)
            } catch {
                if FileManager.default.fileExists(atPath: dest.path) {
                    // Collision raced us, or copyItem left a partial:
                    // the two are indistinguishable, so never delete
                    // or overwrite the occupant — rename and retry,
                    // but only twice so a repeatedly-partial copy
                    // cannot litter inbox with orphan fragments.
                    collisions += 1
                    if collisions <= 2 { continue }
                    guard let size = knownSize,
                          size <= streamFallbackCapBytes else { return nil }
                    return streamCopyToInbox(from: url, base: base, ext: ext)
                }
                guard let size = knownSize,
                      size <= streamFallbackCapBytes else { return nil }
                return streamCopyToInbox(from: url, base: base, ext: ext)
            }
        }
        return nil
    }

    // MARK: - Image encoding

    /// Downscale (if needed) + JPEG-encode an already-decoded image.
    /// Pixel-correct: image.size is in POINTS, so the longest edge is
    /// size * scale, and the renderer format is pinned to scale 1 so
    /// a @3x screen does not silently triple the output pixels.
    /// Prefer the ImageIO path in processImage for encoded data; this
    /// remains for callers holding a UIImage.
    static func jpegData(from image: UIImage, budget: Int) -> Data? {
        var img = image
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        let longest = max(pixelWidth, pixelHeight)
        if longest > CGFloat(maxImageDimension) {
            let ratio = CGFloat(maxImageDimension) / longest
            // max(1,…): an extreme panorama must not round the
            // short edge to a zero-size renderer.
            let newSize = CGSize(
                width: max(1, (pixelWidth * ratio).rounded()),
                height: max(1, (pixelHeight * ratio).rounded()))
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: newSize,
                                                   format: format)
            img = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: newSize))
            }
        }
        for quality: CGFloat in [0.85, 0.65, 0.45, 0.3] {
            if let data = img.jpegData(compressionQuality: quality),
               data.count <= budget {
                return data
            }
        }
        return img.jpegData(compressionQuality: 0.3)
    }

    /// Decode at most maxImageDimension pixels on the longest edge,
    /// straight from the encoded source (HEIC included): ImageIO
    /// downsamples during decode and applies EXIF orientation, so
    /// the full-resolution bitmap never exists.
    private static func downsampledImage(_ source: CGImageSource) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxImageDimension,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary)
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            return true
        default:
            return false
        }
    }

    /// True when frame 0 carries EXIF/GPS/TIFF/IPTC/MakerApple
    /// dictionaries with content — or when properties cannot be
    /// read at all (unproven-clean originals are never preserved
    /// raw; they go through stripping or are rejected).
    private static func hasSensitiveMetadata(_ source: CGImageSource) -> Bool {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [String: Any] else { return true }
        for key in [kCGImagePropertyExifDictionary as String,
                    kCGImagePropertyGPSDictionary as String,
                    kCGImagePropertyTIFFDictionary as String,
                    kCGImagePropertyIPTCDictionary as String,
                    kCGImagePropertyMakerAppleDictionary as String] {
            if let dict = props[key] as? [String: Any], !dict.isEmpty {
                return true
            }
        }
        return false
    }

    /// Re-containerise the original frames with EXIF/GPS/TIFF/IPTC/
    /// MakerApple dictionaries removed, preserving format, animation
    /// and per-frame properties (GIF delays). Verified by re-reading
    /// the result; nil when stripping cannot be proven clean.
    private static func strippedOriginalData(source: CGImageSource,
                                             type: UTType) -> Data? {
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else { return nil }
        let stripKeys = [
            kCGImagePropertyExifDictionary as String,
            kCGImagePropertyGPSDictionary as String,
            kCGImagePropertyTIFFDictionary as String,
            kCGImagePropertyIPTCDictionary as String,
            kCGImagePropertyMakerAppleDictionary as String,
        ]
        // Empty-dict override first, NSNull override as the alternate
        // spelling; the verification pass below decides which worked.
        let overrides: [[String: Any]] = [
            Dictionary(uniqueKeysWithValues: stripKeys.map { ($0, [String: Any]()) }),
            Dictionary(uniqueKeysWithValues: stripKeys.map { ($0, NSNull() as Any) }),
        ]
        for override in overrides {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(
                out, type.identifier as CFString, frameCount, nil)
            else { continue }
            for index in 0..<frameCount {
                CGImageDestinationAddImageFromSource(
                    dest, source, index, override as CFDictionary)
            }
            guard CGImageDestinationFinalize(dest), out.length > 0,
                  let check = CGImageSourceCreateWithData(out as CFData, nil),
                  !hasSensitiveMetadata(check) else { continue }
            return out as Data
        }
        return nil
    }

    private enum ImageOutcome {
        /// Re-encoded still (JPEG, or PNG when transparent).
        case encoded(data: Data, ext: String, inline: Data?, note: String?)
        /// Original bytes kept (animated GIF / WebP, metadata-clean).
        case preservedOriginal(ext: String, note: String?)
        /// Original format kept but metadata stripped (or undecodable
        /// image salvaged by stripping).
        case stripped(data: Data, ext: String, note: String?)
        case rejected(AttachRejection)
    }

    /// Decide an image's fate from its sniffed type. Works purely on
    /// the ImageIO source, so the common still-image path never loads
    /// a big file whole into memory.
    private static func processImage(source: CGImageSource,
                                     type: UTType,
                                     currentInlineBytes: Int) -> ImageOutcome {
        let ext = type.preferredFilenameExtension ?? "jpg"
        let frameCount = CGImageSourceGetCount(source)
        let isAnimatedGIF = type.conforms(to: .gif) && frameCount > 1
        let isAnimatedPNG = type.conforms(to: .png) && frameCount > 1
        let isWebP = type.identifier == "org.webmproject.webp"
            || type.preferredFilenameExtension == "webp"

        if isAnimatedGIF || isAnimatedPNG || isWebP {
            let note = isWebP
                ? "WebP 已保留原文件，未作为图片内联发送"
                : "动图已保留原文件，未作为图片内联发送"
            if !hasSensitiveMetadata(source) {
                return .preservedOriginal(ext: ext, note: note)
            }
            // Carries EXIF/GPS: strip, or refuse — never inbox raw.
            guard let stripped = strippedOriginalData(source: source,
                                                      type: type) else {
                return .rejected(.undecodableImage)
            }
            return .stripped(data: stripped, ext: ext, note: note)
        }

        guard let cgImage = downsampledImage(source) else {
            // Sniffed as an image but undecodable: salvage only as a
            // metadata-stripped original, else explicit rejection.
            // The raw bytes (possible GPS) never reach inbox.
            if let stripped = strippedOriginalData(source: source,
                                                   type: type) {
                return .stripped(
                    data: stripped, ext: ext,
                    note: "图片无法解码，已去除元数据后仅作为文件发送")
            }
            return .rejected(.undecodableImage)
        }

        // Orientation already applied by ImageIO; scale 1 = pixels.
        let image = UIImage(cgImage: cgImage, scale: 1, orientation: .up)
        let budget = max(0, inlineCapBytes - currentInlineBytes)
        if hasAlpha(cgImage) {
            guard let png = image.pngData() else {
                return .rejected(.undecodableImage)
            }
            if png.count <= budget {
                return .encoded(data: png, ext: "png", inline: png, note: nil)
            }
            return .encoded(data: png, ext: "png", inline: nil,
                            note: "图片过大，仅作为文件发送")
        }
        guard let jpeg = jpegData(from: image, budget: budget) else {
            return .rejected(.undecodableImage)
        }
        if jpeg.count <= budget {
            return .encoded(data: jpeg, ext: "jpg", inline: jpeg, note: nil)
        }
        return .encoded(data: jpeg, ext: "jpg", inline: nil,
                        note: "图片过大，仅作为文件发送")
    }

    private static func finishImage(_ outcome: ImageOutcome,
                                    base: String,
                                    writeOriginal: (String) -> (name: String, size: Int)?)
        -> Result<PendingAttachment, AttachRejection> {
        switch outcome {
        case .rejected(let reason):
            return .failure(reason)
        case .encoded(let data, let ext, let inline, let note):
            // Re-encoding can grow past the single-file cap even
            // when the input was under it (e.g. PNG of a noisy
            // 2048px photo); enforce the cap on what lands.
            guard data.count <= maxAttachmentBytes else {
                return .failure(.tooLarge(bytes: data.count,
                                          limit: maxAttachmentBytes))
            }
            guard let name = writeToInbox(data: data, base: base, ext: ext)
            else { return .failure(.copyFailed) }
            return .success(PendingAttachment(
                ref: makeRef(name: name, size: data.count, kind: "image"),
                imageData: inline, note: note))
        case .stripped(let data, let ext, let note):
            // File-only: a stripped original is never inlined.
            guard data.count <= maxAttachmentBytes else {
                return .failure(.tooLarge(bytes: data.count,
                                          limit: maxAttachmentBytes))
            }
            guard let name = writeToInbox(data: data, base: base, ext: ext)
            else { return .failure(.copyFailed) }
            return .success(PendingAttachment(
                ref: makeRef(name: name, size: data.count, kind: "image"),
                imageData: nil, note: note))
        case .preservedOriginal(let ext, let note):
            guard let written = writeOriginal(ext) else {
                return .failure(.copyFailed)
            }
            return .success(PendingAttachment(
                ref: makeRef(name: written.name, size: written.size,
                             kind: "image"),
                imageData: nil, note: note))
        }
    }

    /// v2 engine merge: register staged attachments with
    /// AttachmentPipeline (SHA-256 dedup + thumbnail + SQLite
    /// metadata). Fire-and-forget; staging result never depends on it.
    private static func registerWithPipeline(_ pending: PendingAttachment) {
        let url = inboxURL().appendingPathComponent(pending.ref.name)
        let name = pending.ref.name
        Task.detached(priority: .utility) {
            await AttachmentPipeline.shared.registerExistingFile(
                at: url, filename: name)
        }
    }

    // MARK: - Save entry points

    /// Save raw data (PhotosPicker / camera) into inbox.
    /// `currentInlineBytes` = inline image bytes already staged;
    /// `currentCount` = attachments already staged (limit check).
    static func saveResult(data: Data,
                           suggestedName: String,
                           kind: String,
                           currentInlineBytes: Int,
                           currentCount: Int = 0,
                           currentTotalBytes: Int = 0)
        -> Result<PendingAttachment, AttachRejection> {
        if let rejection = validate(byteCount: data.count,
                                    currentCount: currentCount,
                                    currentTotalBytes: currentTotalBytes) {
            return .failure(rejection)
        }
        let source = CGImageSourceCreateWithData(data as CFData, nil)
        if let source, let type = sniffedImageType(source) {
            // Content wins over the caller's kind/extension.
            let outcome = processImage(source: source, type: type,
                                       currentInlineBytes: currentInlineBytes)
            let result = finishImage(outcome, base: suggestedName) { ext in
                writeToInbox(data: data, base: suggestedName, ext: ext)
                    .map { ($0, data.count) }
            }
            if case .success(let pending) = result {
                registerWithPipeline(pending)
            }
            return result
        }
        if kind == "image" {
            // Claimed image, unrecognisable bytes: refuse rather than
            // inbox an unexamined original that may carry GPS.
            return .failure(.undecodableImage)
        }
        let safeKind = kind == "video" ? "video" : "file"
        var ext = (suggestedName as NSString).pathExtension
        if ext.isEmpty || Self.kind(forExtension: ext) == "image" {
            // Non-image bytes must not land under an image
            // extension (content sniffing said otherwise).
            ext = safeKind == "video" ? "mov" : "bin"
        }
        guard let name = writeToInbox(data: data, base: suggestedName,
                                      ext: ext) else {
            return .failure(.copyFailed)
        }
        let pending = PendingAttachment(
            ref: makeRef(name: name, size: data.count, kind: safeKind),
            imageData: nil, note: nil)
        registerWithPipeline(pending)
        return .success(pending)
    }

    static func save(data: Data,
                     suggestedName: String,
                     kind: String,
                     currentInlineBytes: Int,
                     currentCount: Int = 0) -> PendingAttachment? {
        try? saveResult(data: data, suggestedName: suggestedName, kind: kind,
                        currentInlineBytes: currentInlineBytes,
                        currentCount: currentCount).get()
    }

    /// Save a picked file URL (fileImporter / camera movie) into inbox.
    /// Size is checked before anything is read; images are sniffed by
    /// content and downsampled from the file URL without loading the
    /// whole file; other files are copied stream-wise by FileManager.
    static func saveResult(fileAt url: URL,
                           currentInlineBytes: Int,
                           currentCount: Int = 0,
                           currentTotalBytes: Int = 0)
        -> Result<PendingAttachment, AttachRejection> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let base = url.lastPathComponent
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?
            .fileSize
        if let fileSize,
           let rejection = validate(byteCount: fileSize,
                                    currentCount: currentCount,
                                    currentTotalBytes: currentTotalBytes) {
            return .failure(rejection)
        }
        if fileSize == nil, currentCount >= maxAttachmentsPerMessage {
            return .failure(.tooManyAttachments(
                limit: maxAttachmentsPerMessage))
        }

        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let type = sniffedImageType(source) {
            let outcome = processImage(source: source, type: type,
                                       currentInlineBytes: currentInlineBytes)
            let result = finishImage(outcome, base: base) { ext in
                copyToInbox(from: url, base: base, ext: ext,
                            knownSize: fileSize)
            }
            // Size was maybe unknown up front (preserved/stripped
            // originals): enforce the cap on what actually landed.
            if case .success(let item) = result,
               item.ref.sizeBytes > maxAttachmentBytes
                || currentTotalBytes
                    > maxTotalBytesPerMessage - item.ref.sizeBytes {
                try? FileManager.default.removeItem(
                    at: inboxURL().appendingPathComponent(item.ref.name))
                return .failure(item.ref.sizeBytes > maxAttachmentBytes
                    ? .tooLarge(bytes: item.ref.sizeBytes,
                                limit: maxAttachmentBytes)
                    : .totalTooLarge(limit: maxTotalBytesPerMessage))
            }
            if case .success(let pending) = result {
                registerWithPipeline(pending)
            }
            return result
        }

        // Not an image by content (whatever the extension claims).
        var ext = url.pathExtension
        let kind = Self.kind(forExtension: ext) == "video" ? "video" : "file"
        if Self.kind(forExtension: ext) == "image" { ext = "bin" }
        guard let copied = copyToInbox(from: url, base: base, ext: ext,
                                       knownSize: fileSize) else {
            return .failure(.copyFailed)
        }
        if copied.size > maxAttachmentBytes
            || currentTotalBytes > maxTotalBytesPerMessage - copied.size {
            // Size was unknown up front and it turned out oversized:
            // remove our copy rather than keep an over-limit file.
            try? FileManager.default.removeItem(
                at: inboxURL().appendingPathComponent(copied.name))
            return .failure(copied.size > maxAttachmentBytes
                ? .tooLarge(bytes: copied.size, limit: maxAttachmentBytes)
                : .totalTooLarge(limit: maxTotalBytesPerMessage))
        }
        let pending = PendingAttachment(
            ref: makeRef(name: copied.name, size: copied.size, kind: kind),
            imageData: nil, note: nil)
        registerWithPipeline(pending)
        return .success(pending)
    }

    static func save(fileAt url: URL,
                     currentInlineBytes: Int,
                     currentCount: Int = 0) -> PendingAttachment? {
        try? saveResult(fileAt: url,
                        currentInlineBytes: currentInlineBytes,
                        currentCount: currentCount).get()
    }
}

// MARK: - Camera (UIImagePickerController representable)

/// Camera capture for photo or video. Exactly one of the closures fires:
/// onImage(jpeg-ready raw data) / onMovie(temp file URL) / onCancel.
struct CameraPicker: UIViewControllerRepresentable {
    var onImage: (Data) -> Void
    var onMovie: (URL) -> Void
    var onCancel: () -> Void

    static var isAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.image", "public.movie"]
        picker.videoMaximumDuration = 120
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController,
                                context: Context) {
        // SwiftUI may rebuild the representable with fresh closures;
        // the coordinator must not fire the stale ones.
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate,
                             UINavigationControllerDelegate {
        var parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let url = info[.mediaURL] as? URL {
                parent.onMovie(url)
            } else if let image = info[.originalImage] as? UIImage,
                      let data = image.jpegData(compressionQuality: 0.9) {
                parent.onImage(data)
            } else {
                parent.onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.onCancel()
        }
    }
}
