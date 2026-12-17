// AttachmentPipeline — user v2 engine. SHA-256 dedup, ImageIO
// downsample thumbnails, NSCache, orphan GC (v2 core).
// Pure-v2 wiring additions: inbox staging into the sandbox
// workspace (guestPath contract), read-back of the stored image
// for the vision request, GIF/WebP kept as original files, and
// the single-file cap raised to the existing 50 MB intake limit.

import CryptoKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum AttachmentError: LocalizedError, Sendable {
    case fileTooLarge(maxMB: Int)
    case imageDecodeFailed
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let mb): return "附件超过限制（最大 \(mb) MB）"
        case .imageDecodeFailed: return "图片解码失败，可能已损坏或格式不支持"
        case .writeFailed(let msg): return "附件写入失败：\(msg)"
        }
    }
}

/// Pure Apple native attachment pipeline:
/// - CryptoKit SHA-256 content-hash deduplication
/// - ImageIO CGImageSource downsampling (never decodes full bitmap into RAM)
/// - Background JPEG compression & thumbnail generation
/// - NSCache lazy thumbnail cache + orphaned file garbage collection
actor AttachmentPipeline {
    static let shared = AttachmentPipeline(sqlite: .shared)

    let maxFileSizeBytes: Int64 = 50 * 1024 * 1024 // 50 MB (wiring: existing intake cap)
    private let rootDir: URL
    private let thumbDir: URL
    private let sqlite: SQLiteStore
    private let thumbnailCache = NSCache<NSString, UIImage>()

    init(sqlite: SQLiteStore) {
        self.sqlite = sqlite
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let attachments = base.appendingPathComponent("NexusAI/Attachments", isDirectory: true)
        let thumbs = attachments.appendingPathComponent("Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
        self.rootDir = attachments
        self.thumbDir = thumbs
        self.thumbnailCache.countLimit = 80
    }

    func importImageData(_ data: Data, originalFilename: String, sessionID: UUID?) async throws -> AttachmentRecord {
        if Int64(data.count) > maxFileSizeBytes {
            throw AttachmentError.fileTooLarge(maxMB: 50)
        }
        try Task.checkCancellation()

        let sha = sha256Hex(data)
        if let existing = try? await sqlite.findAttachmentBySHA256(sha) {
            return AttachmentRecord(
                sessionID: sessionID,
                messageID: nil,
                sha256: existing.sha256,
                filename: originalFilename,
                mimeType: existing.mimeType,
                byteSize: existing.byteSize,
                relativePath: existing.relativePath,
                thumbnailRelativePath: existing.thumbnailRelativePath,
                width: existing.width,
                height: existing.height,
                kind: "image"
            )
        }

        // Downsample via ImageIO without decoding full raw bitmap
        guard let cgImage = downsampleImage(data: data, maxPixelSize: 1600) else {
            throw AttachmentError.imageDecodeFailed
        }
        let uiImage = UIImage(cgImage: cgImage)
        let compressed = uiImage.jpegData(compressionQuality: 0.82) ?? data

        let relPath = "\(sha).jpg"
        let destURL = rootDir.appendingPathComponent(relPath)
        try compressed.write(to: destURL, options: [.atomic])

        var thumbRel: String?
        if let thumbCG = downsampleImage(data: data, maxPixelSize: 240) {
            let thumbUI = UIImage(cgImage: thumbCG)
            if let thumbData = thumbUI.jpegData(compressionQuality: 0.72) {
                let rel = "Thumbnails/\(sha)_thumb.jpg"
                let thumbURL = rootDir.appendingPathComponent(rel)
                try thumbData.write(to: thumbURL, options: [.atomic])
                thumbRel = rel
                thumbnailCache.setObject(thumbUI, forKey: rel as NSString)
            }
        }

        let record = AttachmentRecord(
            sessionID: sessionID,
            messageID: nil,
            sha256: sha,
            filename: originalFilename,
            mimeType: "image/jpeg",
            byteSize: Int64(compressed.count),
            relativePath: relPath,
            thumbnailRelativePath: thumbRel,
            width: cgImage.width,
            height: cgImage.height,
            kind: "image"
        )
        try await sqlite.upsertAttachment(record)
        return record
    }

    func importFile(from sourceURL: URL, sessionID: UUID?) async throws -> AttachmentRecord {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let size = (attrs[.size] as? Int64) ?? 0
        if size > maxFileSizeBytes {
            throw AttachmentError.fileTooLarge(maxMB: 50)
        }

        let data = try Data(contentsOf: sourceURL, options: [.mappedIfSafe])
        try Task.checkCancellation()

        let ext = sourceURL.pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        // Wiring: animated GIF / WebP keep the original file
        // (downsampling would flatten them); they ride as files,
        // not inline vision images.
        if mime.hasPrefix("image/"), mime != "image/gif",
           mime != "image/webp" {
            return try await importImageData(data, originalFilename: sourceURL.lastPathComponent, sessionID: sessionID)
        }

        let sha = sha256Hex(data)
        if let existing = try? await sqlite.findAttachmentBySHA256(sha) {
            return AttachmentRecord(
                sessionID: sessionID,
                messageID: nil,
                sha256: existing.sha256,
                filename: sourceURL.lastPathComponent,
                mimeType: existing.mimeType,
                byteSize: existing.byteSize,
                relativePath: existing.relativePath,
                thumbnailRelativePath: existing.thumbnailRelativePath,
                kind: AttachmentKind.kind(forExtension: ext)
            )
        }

        let safeExt = ext.isEmpty ? "bin" : ext
        let relPath = "\(sha).\(safeExt)"
        let destURL = rootDir.appendingPathComponent(relPath)
        try data.write(to: destURL, options: [.atomic])

        let record = AttachmentRecord(
            sessionID: sessionID,
            messageID: nil,
            sha256: sha,
            filename: sourceURL.lastPathComponent,
            mimeType: mime,
            byteSize: Int64(data.count),
            relativePath: relPath,
            kind: AttachmentKind.kind(forExtension: ext)
        )
        try await sqlite.upsertAttachment(record)
        return record
    }

    func thumbnail(for record: AttachmentRecord) -> UIImage? {
        guard let rel = record.thumbnailRelativePath else { return nil }
        if let cached = thumbnailCache.object(forKey: rel as NSString) {
            return cached
        }
        let url = rootDir.appendingPathComponent(rel)
        guard let img = UIImage(contentsOfFile: url.path) else { return nil }
        thumbnailCache.setObject(img, forKey: rel as NSString)
        return img
    }

    func garbageCollectOrphans() async -> Int {
        guard let referenced = try? await sqlite.allReferencedAttachmentPaths() else { return 0 }
        var removed = 0
        for dir in [rootDir, thumbDir] {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names {
                let url = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                if isDir.boolValue { continue }
                let rel = (dir == thumbDir) ? "Thumbnails/\(name)" : name
                if !referenced.contains(rel) {
                    if (try? FileManager.default.removeItem(at: url)) != nil {
                        removed += 1
                    }
                }
            }
        }
        return removed
    }

    /// Register a file already staged in the sandbox inbox:
    /// hash, dedup against SQLite, thumbnail for images. The file
    /// itself stays in the inbox (guest path contract unchanged).
    @discardableResult
    func registerExistingFile(at url: URL, filename: String) async -> AttachmentRecord? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe])
        else { return nil }
        let sha = sha256Hex(data)
        if let existing = try? await sqlite.findAttachmentBySHA256(sha) {
            return existing
        }
        let ext = url.pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType
            ?? "application/octet-stream"
        var thumbRel: String?
        var width: Int?
        var height: Int?
        if mime.hasPrefix("image/"),
           let thumbCG = downsampleImage(data: data, maxPixelSize: 240) {
            width = thumbCG.width
            height = thumbCG.height
            let thumbUI = UIImage(cgImage: thumbCG)
            if let thumbData = thumbUI.jpegData(compressionQuality: 0.72) {
                let rel = "Thumbnails/\(sha)_thumb.jpg"
                let thumbURL = rootDir.appendingPathComponent(rel)
                if (try? thumbData.write(to: thumbURL, options: [.atomic])) != nil {
                    thumbRel = rel
                    thumbnailCache.setObject(thumbUI, forKey: rel as NSString)
                }
            }
        }
        let record = AttachmentRecord(
            sessionID: nil, messageID: nil, sha256: sha,
            filename: filename, mimeType: mime,
            byteSize: Int64(data.count),
            relativePath: "inbox/\(filename)",
            thumbnailRelativePath: thumbRel, width: width, height: height,
            guestPath: "/var/nexus/inbox/\(filename)",
            kind: AttachmentKind.kind(forExtension: ext))
        try? await sqlite.upsertAttachment(record)
        return record
    }


    // MARK: - Pure-v2 wiring (inbox staging + read-back)

    /// Copy the stored file into the sandbox workspace inbox and
    /// stamp the guest path tools use. Idempotent when the inbox
    /// copy already exists.
    func stageInInbox(_ record: AttachmentRecord) async
        -> AttachmentRecord {
        var record = record
        if !record.guestPath.isEmpty,
           let host = ISHOffload.hostPath(forGuestPath: record.guestPath),
           FileManager.default.fileExists(atPath: host) {
            return record
        }
        let source: URL?
        if !record.relativePath.isEmpty,
           !record.relativePath.hasPrefix("inbox/") {
            source = rootDir.appendingPathComponent(record.relativePath)
        } else if !record.guestPath.isEmpty,
                  let host = ISHOffload.hostPath(
                      forGuestPath: record.guestPath) {
            source = URL(fileURLWithPath: host)
        } else {
            source = nil
        }
        guard let source,
              FileManager.default.fileExists(atPath: source.path) else {
            return record
        }
        let inbox = ISHOffload.workspaceHostURL
            .appendingPathComponent("inbox", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: inbox, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var inboxCopy = inbox
        try? inboxCopy.setResourceValues(values)
        let stem = Self.sanitizedStem(
            (record.filename as NSString).deletingPathExtension)
        let ext = Self.sanitizedExtension(
            (record.filename as NSString).pathExtension,
            fallback: source.pathExtension)
        let stamp = Int(Date().timeIntervalSince1970)
        var name = "\(stamp)-\(stem).\(ext)"
        var attempt = 2
        while FileManager.default.fileExists(
            atPath: inbox.appendingPathComponent(name).path) {
            name = "\(stamp)-\(stem)-\(attempt).\(ext)"
            attempt += 1
            if attempt > 99 { break }
        }
        let dest = inbox.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: source, to: dest)
        } catch {
            return record
        }
        record.guestPath = "/var/nexus/inbox/\(name)"
        if record.byteSize == 0,
           let attrs = try? FileManager.default
               .attributesOfItem(atPath: dest.path),
           let size = attrs[.size] as? NSNumber {
            record.byteSize = size.int64Value
        }
        try? await sqlite.upsertAttachment(record)
        return record
    }

    /// Read back the stored bytes (vision inline payload).
    nonisolated func readData(for record: AttachmentRecord) -> Data? {
        if !record.relativePath.isEmpty,
           !record.relativePath.hasPrefix("inbox/") {
            let url = rootDir.appendingPathComponent(record.relativePath)
            if let data = try? Data(contentsOf: url,
                                    options: [.mappedIfSafe]) {
                return data
            }
        }
        if !record.guestPath.isEmpty,
           let host = ISHOffload.hostPath(forGuestPath: record.guestPath) {
            return try? Data(contentsOf: URL(fileURLWithPath: host),
                             options: [.mappedIfSafe])
        }
        return nil
    }

    /// Stamp session/message ids onto the metadata row.
    func register(_ record: AttachmentRecord, sessionID: UUID?,
                  messageID: UUID?) async {
        var record = record
        record.sessionID = sessionID
        record.messageID = messageID
        try? await sqlite.upsertAttachment(record)
    }

    private static func sanitizedStem(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "-" || scalar == "_" {
                return Character(scalar)
            }
            return "-"
        }
        var stem = String(String(cleaned).prefix(40))
        while stem.hasPrefix("-") { stem.removeFirst() }
        while stem.hasSuffix("-") { stem.removeLast() }
        return stem.isEmpty ? "attachment" : stem
    }

    private static func sanitizedExtension(_ raw: String,
                                           fallback: String) -> String {
        let candidate = raw.isEmpty ? fallback : raw
        let cleaned = candidate.lowercased().filter {
            $0.isLetter || $0.isNumber
        }
        return cleaned.isEmpty ? "bin" : String(cleaned.prefix(16))
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func downsampleImage(data: Data, maxPixelSize: CGFloat) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions)
    }
}
