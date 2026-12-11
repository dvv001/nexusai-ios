// Attach.swift — NexusAI native (build 24, module C)
// Attachment intake: fileImporter / PhotosPicker / camera all funnel into
// AttachProcessor, which saves into ISHOffload.workspaceHostURL/inbox
// (guest /var/nexus/inbox), converts HEIC -> JPEG, and enforces the
// 8 MB total cap for inline (vision) image data. Callers process items
// serially so the inline budget accounting stays exact.

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// One attachment staged in the chat input bar, not yet sent.
struct PendingAttachment: Identifiable, Sendable {
    let id = UUID()
    var ref: AttachmentRef
    /// JPEG data for inline vision, nil when over budget / not an image.
    var imageData: Data?
    /// Short user-facing note, e.g. "图片过大，仅作为文件发送".
    var note: String?
}

enum AttachProcessor {
    /// Total inline image budget per message (contract: 8 MB).
    static let inlineCapBytes = 8 * 1024 * 1024
    /// Longest edge for inline images; bigger photos are downscaled.
    static let maxImageDimension: CGFloat = 2048

    static func inboxURL() -> URL {
        let url = ISHOffload.workspaceHostURL
            .appendingPathComponent("inbox", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    /// "image" | "video" | "file" from a filename extension.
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
        let e = ext.lowercased().filter { $0.isLetter || $0.isNumber }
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

    /// Downscale (if needed) + JPEG-encode. This is also the HEIC -> JPEG
    /// conversion: UIImage decodes HEIC natively, jpegData re-encodes.
    /// Quality steps down until the data fits `budget` or bottoms out.
    static func jpegData(from image: UIImage, budget: Int) -> Data? {
        var img = image
        let longest = max(image.size.width, image.size.height)
        if longest > maxImageDimension {
            let scale = maxImageDimension / longest
            let newSize = CGSize(width: image.size.width * scale,
                                 height: image.size.height * scale)
            let renderer = UIGraphicsImageRenderer(size: newSize)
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

    /// Save raw data (PhotosPicker / camera) into inbox.
    /// `currentInlineBytes` = inline image bytes already staged.
    static func save(data: Data,
                     suggestedName: String,
                     kind: String,
                     currentInlineBytes: Int) -> PendingAttachment? {
        var outData = data
        var ext = (suggestedName as NSString).pathExtension
        var imageData: Data? = nil
        var note: String? = nil

        if kind == "image" {
            if let image = UIImage(data: data) {
                let budget = max(0, inlineCapBytes - currentInlineBytes)
                if let jpeg = jpegData(from: image, budget: budget) {
                    outData = jpeg
                    ext = "jpg"
                    if jpeg.count <= budget {
                        imageData = jpeg
                    } else {
                        note = "图片过大，仅作为文件发送"
                    }
                }
            } else {
                note = "图片无法解码，仅作为文件发送"
            }
            if ext.isEmpty { ext = "jpg" }
        }
        if kind == "video" && ext.isEmpty { ext = "mov" }
        if kind == "file" && ext.isEmpty { ext = "bin" }

        let name = uniqueInboxName(base: suggestedName, ext: ext)
        let dest = inboxURL().appendingPathComponent(name)
        do {
            try outData.write(to: dest, options: .atomic)
        } catch {
            return nil
        }
        return PendingAttachment(
            ref: makeRef(name: name, size: outData.count, kind: kind),
            imageData: imageData,
            note: note)
    }

    /// Save a picked file URL (fileImporter / camera movie) into inbox.
    /// Images go through the same JPEG/budget path; other files are copied
    /// stream-wise by FileManager so big videos never load into memory.
    static func save(fileAt url: URL,
                     currentInlineBytes: Int) -> PendingAttachment? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let ext = url.pathExtension
        let kind = kind(forExtension: ext)
        let base = url.lastPathComponent

        if kind == "image" {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return save(data: data, suggestedName: base, kind: kind,
                        currentInlineBytes: currentInlineBytes)
        }

        let name = uniqueInboxName(base: base, ext: ext)
        let dest = inboxURL().appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            // Camera movies live in tmp and may need a move fallback copy.
            guard let data = try? Data(contentsOf: url),
                  (try? data.write(to: dest, options: .atomic)) != nil else {
                return nil
            }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path))?[.size] as? Int ?? 0
        return PendingAttachment(
            ref: makeRef(name: name, size: size, kind: kind),
            imageData: nil,
            note: nil)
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
                                context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate,
                             UINavigationControllerDelegate {
        let parent: CameraPicker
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
