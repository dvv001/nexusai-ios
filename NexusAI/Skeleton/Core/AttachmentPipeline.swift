// AttachmentPipeline — user v2 engine (2026-12-18 merge).
// SHA-256 dedup, ImageIO downsample thumbnails, NSCache, orphan GC
// (v2 verbatim core). Wired as the registry/thumbnail layer behind
// AttachProcessor: inbox staging, content sniffing, EXIF stripping
// and guest paths stay with AttachProcessor (sandbox contract);
// every staged attachment is registered here (hash + thumbnail +
// SQLite metadata) without changing where the file lives.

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

    let maxFileSizeBytes: Int64 = 30 * 1024 * 1024 // 30 MB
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
            throw AttachmentError.fileTooLarge(maxMB: 30)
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
                height: existing.height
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
            height: cgImage.height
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
            throw AttachmentError.fileTooLarge(maxMB: 30)
        }

        let data = try Data(contentsOf: sourceURL, options: [.mappedIfSafe])
        try Task.checkCancellation()

        let ext = sourceURL.pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        if mime.hasPrefix("image/") {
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
                thumbnailRelativePath: existing.thumbnailRelativePath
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
            relativePath: relPath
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

    /// Register a file AttachProcessor already staged in the inbox:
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
            thumbnailRelativePath: thumbRel, width: width, height: height)
        try? await sqlite.upsertAttachment(record)
        return record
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
