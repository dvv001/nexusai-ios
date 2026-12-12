//
//  ShareViewController.swift
//  NexusAI Share Extension (Batch D, system integration)
//
//  Custom minimal share UI (deliberately NOT SLComposeServiceViewController):
//  on appear it extracts the shared content, hands it to the main app via
//  ShareHandoff (App Group container, pasteboard fallback), foregrounds the
//  main app, and completes the request. No storyboard; UI is programmatic.
//
//  Opening the main app: NSExtensionContext.open(_:) is documented for Today
//  widgets and returns false from a share extension, so after trying it we
//  fall back to walking the responder chain to UIApplication and performing
//  the legacy openURL: selector. That fallback is a long-standing private-ish
//  trick: it is an App Store review risk (extensions are not supposed to
//  launch their containing app this way) and must not ship in a store build.
//  For this personal AltStore sideload it is acceptable and is the only way
//  to jump straight into NexusAI after sharing.
//
//  Memory: share extensions are killed around ~120 MB. Attachments are
//  capped at 50 MB (checked before reading file data where possible, and
//  images are taken as encoded data rather than decoded when possible).
//

import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {

    // MARK: - Constants

    /// Hard cap for a single attachment; the extension memory limit is
    /// roughly 120 MB and writePayload copies the data once more.
    private static let maxAttachmentBytes = 50 * 1024 * 1024
    /// Text/URL ceilings matching the app's message cap; a shared
    /// book-length text must not become a multi-MB payload JSON /
    /// pasteboard item. Text truncates with a visible marker.
    private static let maxTextChars = 200_000
    private static let maxURLChars = 8_192

    private enum TypeID {
        static let url = "public.url"
        static let plainText = "public.plain-text"
        static let image = "public.image"
        static let fileURL = "public.file-url"
        static let data = "public.data"
    }

    private struct Extracted: Sendable {
        var kind: String
        var text: String?
        var url: String?
        var attachmentData: Data?
        var attachmentFileName: String?
    }

    private enum ShareError: Error, Sendable {
        case message(String)
    }

    // MARK: - UI

    private let spinner = UIActivityIndicatorView(style: .large)
    private let statusLabel = UILabel()
    private let actionButton = UIButton(type: .system)

    /// Set once the request has been completed or cancelled; guards against
    /// double-completion when extraction finishes after the user cancels.
    private var finished = false
    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        Task { [weak self] in await self?.process() }
    }

    private func buildUI() {
        view.backgroundColor = .systemBackground

        statusLabel.text = "正在发送到 NexusAI…"
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.textColor = .label
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        actionButton.setTitle("取消", for: .normal)
        actionButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        actionButton.addTarget(self, action: #selector(actionTapped),
                               for: .touchUpInside)

        spinner.startAnimating()

        let stack = UIStackView(arrangedSubviews: [spinner, statusLabel,
                                                   actionButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: view.trailingAnchor, constant: -32),
        ])
    }

    @objc private func actionTapped() {
        // Both 取消 (while working) and 关闭 (error state) end the request
        // without handing anything off.
        guard !finished else { return }
        finished = true
        let error = NSError(
            domain: "com.example.nexusai.share", code: 0,
            userInfo: [NSLocalizedDescriptionKey: "用户取消分享"])
        extensionContext?.cancelRequest(withError: error)
    }

    private func showError(_ message: String) {
        spinner.stopAnimating()
        spinner.isHidden = true
        statusLabel.text = message
        statusLabel.textColor = .systemRed
        actionButton.setTitle("关闭", for: .normal)
    }

    // MARK: - Flow

    private func process() async {
        do {
            let extracted = try await extract()
            await MainActor.run { self.handOff(extracted) }
        } catch let error as ShareError {
            await MainActor.run {
                if case .message(let text) = error, !self.finished {
                    self.showError(text)
                }
            }
        } catch {
            await MainActor.run {
                if !self.finished {
                    self.showError("读取分享内容失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// Write the payload via ShareHandoff, then foreground the main app.
    /// Runs on the main actor (pasteboard fallback wants the main queue).
    private func handOff(_ extracted: Extracted) {
        guard !finished else { return }
        let payloadID = UUID().uuidString
        let result = ShareHandoff.writePayload(
            kind: extracted.kind,
            text: extracted.text,
            url: extracted.url,
            attachmentData: extracted.attachmentData,
            attachmentFileName: extracted.attachmentFileName,
            id: payloadID)
        switch result {
        case .appGroup:
            openMainApp(url: ShareHandoff.openAppURL(for: payloadID))
        case .pasteboardFallback:
            openMainApp(url: ShareHandoff.openAppURL(for: nil))
        case .failed(let message):
            showError(message)
        }
    }

    private func openMainApp(url: URL) {
        guard !finished else { return }
        guard let context = extensionContext else {
            openViaResponderChain(url)
            complete()
            return
        }
        // Documented path first (works for Today widgets; expected to
        // return false from a share extension).
        context.open(url) { [weak self] success in
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                if !success {
                    self.openViaResponderChain(url)
                }
                self.complete()
            }
        }
    }

    /// Fallback: walk the responder chain to UIApplication and perform the
    /// legacy openURL: selector. UIApplication.shared is unavailable in
    /// extensions, hence the chain walk and the class-name check instead of
    /// a direct reference. App Store risk — see file header.
    private func openViaResponderChain(_ url: URL) {
        let selector = NSSelectorFromString("openURL:")
        var responder: UIResponder? = self
        while let current = responder {
            if NSStringFromClass(type(of: current)) == "UIApplication",
               current.responds(to: selector) {
                _ = current.perform(selector, with: url)
                return
            }
            responder = current.next
        }
        // No UIApplication found: the payload is already saved, so the main
        // app will pick it up next time it is opened manually.
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        // Small delay so the openURL above takes effect before the
        // extension process is torn down.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil,
                                                    completionHandler: nil)
        }
    }

    // MARK: - Extraction

    /// Collect text/URL from every attachment; the first file or image
    /// provider wins as the single attachment.
    private func extract() async throws -> Extracted {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }

        var text: String?
        var urlString: String?
        var attachmentData: Data?
        var attachmentFileName: String?
        var attachmentIsImage = false

        for provider in providers {
            let isFile = provider.hasItemConformingToTypeIdentifier(
                TypeID.fileURL)
            let isImage = provider.hasItemConformingToTypeIdentifier(
                TypeID.image)

            if isFile || isImage {
                if attachmentData == nil {
                    if isFile {
                        let loaded = try await loadFile(provider)
                        attachmentData = loaded.data
                        attachmentFileName = loaded.fileName
                        attachmentIsImage = false
                    } else {
                        let loaded = try await loadImage(provider)
                        attachmentData = loaded.data
                        attachmentFileName = loaded.fileName
                        attachmentIsImage = true
                    }
                }
                continue
            }

            if urlString == nil,
               provider.hasItemConformingToTypeIdentifier(TypeID.url) {
                urlString = try await loadURLString(provider)
                continue
            }

            if text == nil,
               provider.hasItemConformingToTypeIdentifier(TypeID.plainText) {
                text = try await loadText(provider)
                continue
            }

            if attachmentData == nil,
               provider.hasItemConformingToTypeIdentifier(TypeID.data) {
                let loaded = try await loadGenericData(provider)
                attachmentData = loaded.data
                attachmentFileName = loaded.fileName
                attachmentIsImage = false
            }
        }

        // Some hosts put the text on the item itself instead of an
        // attachment.
        if text == nil {
            text = items.compactMap { $0.attributedContentText?.string }
                .first { !$0.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty }
        }

        var cleanText = text?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let value = cleanText, value.count > Self.maxTextChars {
            cleanText = String(value.prefix(Self.maxTextChars))
                + "\n…（分享内容过长，已截断）"
        }
        var cleanURL = urlString?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let value = cleanURL, value.count > Self.maxURLChars {
            // A truncated URL is a broken URL; drop it and keep
            // any accompanying text/attachment instead.
            cleanURL = nil
        }
        var finalText = (cleanText?.isEmpty == false) ? cleanText : nil
        let finalURL = (cleanURL?.isEmpty == false) ? cleanURL : nil
        if finalText != nil, finalText == finalURL {
            finalText = nil // Safari often sends the same string twice.
        }

        let kind: String
        if attachmentData != nil {
            kind = attachmentIsImage ? "image" : "file"
        } else if finalURL != nil {
            kind = "url"
        } else if finalText != nil {
            kind = "text"
        } else {
            throw ShareError.message("没有可分享的内容。")
        }

        return Extracted(kind: kind, text: finalText, url: finalURL,
                         attachmentData: attachmentData,
                         attachmentFileName: attachmentFileName)
    }

    // MARK: - Attachment loaders

    private func loadFile(_ provider: NSItemProvider) async throws
        -> (data: Data, fileName: String) {
        // File representation first: size is checked on disk BEFORE
        // the bytes are read into the extension's ~120 MB budget.
        if let loaded = try await loadFileRepresentation(
            provider, forTypeIdentifier: TypeID.fileURL) {
            return (loaded.data,
                    fileName(provider: provider,
                             fallback: loaded.fileName))
        }
        let item = try await provider.loadItem(
            forTypeIdentifier: TypeID.fileURL, options: nil)
        if let data = item as? Data {
            // Already materialised by the system; the cap can only be
            // enforced after the fact on this fallback path.
            try checkSize(data.count)
            return (data, fileName(provider: provider, fallback: "shared-file"))
        }
        guard let url = item as? URL else {
            throw ShareError.message("无法读取分享的文件。")
        }
        return (try readFile(at: url), url.lastPathComponent)
    }

    /// Load via a temporary file representation so the size cap is
    /// enforced before reading. Returns nil when the provider has no
    /// file representation (caller falls back); throws ShareError
    /// when the file is over the cap — that must NOT fall back to an
    /// in-memory load of the same oversized payload. The temp file
    /// is deleted when the completion handler returns, so the read
    /// happens inside it.
    private func loadFileRepresentation(
        _ provider: NSItemProvider,
        forTypeIdentifier typeID: String
    ) async throws -> (data: Data, fileName: String)? {
        try await withCheckedThrowingContinuation { cont in
            provider.loadFileRepresentation(
                forTypeIdentifier: typeID) { [self] url, _ in
                guard let url else {
                    cont.resume(returning: nil)
                    return
                }
                do {
                    let data = try readFile(at: url)
                    cont.resume(returning: (data, url.lastPathComponent))
                } catch let error as ShareError {
                    cont.resume(throwing: error)
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Size-checked data load: file representation (check-then-read)
    /// first, in-memory representation only as fallback.
    private func loadDataChecked(
        _ provider: NSItemProvider,
        forTypeIdentifier typeID: String
    ) async throws -> Data {
        if let loaded = try await loadFileRepresentation(
            provider, forTypeIdentifier: typeID) {
            return loaded.data
        }
        let data = try await loadData(provider, forTypeIdentifier: typeID)
        try checkSize(data.count)
        return data
    }

    /// NSItemProvider has no async loadDataRepresentation; bridge it.
    private func loadData(_ provider: NSItemProvider,
                          forTypeIdentifier typeID: String) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, error in
                if let data { cont.resume(returning: data) }
                else { cont.resume(throwing: error ?? ShareError.message("无法读取分享的内容。")) }
            }
        }
    }

    private func loadImage(_ provider: NSItemProvider) async throws
        -> (data: Data, fileName: String) {
        // Prefer the encoded bytes (JPEG/HEIC/PNG) over a decoded UIImage:
        // far less memory in the extension, and no re-encode quality loss.
        let concreteType = provider.registeredTypeIdentifiers.first {
            $0 != TypeID.image && UTType($0)?.conforms(to: .image) == true
        }
        if let concreteType {
            do {
                let data = try await loadDataChecked(
                    provider, forTypeIdentifier: concreteType)
                let ext = UTType(concreteType)?.preferredFilenameExtension
                    ?? "jpg"
                return (data, fileName(provider: provider,
                                       fallback: "shared-image.\(ext)",
                                       ensuringExtension: ext))
            } catch let error as ShareError {
                throw error // oversized: do not retry in memory
            } catch {
                // No usable data representation; fall through.
            }
        }

        let item = try await provider.loadItem(
            forTypeIdentifier: TypeID.image, options: nil)
        if let data = item as? Data {
            try checkSize(data.count)
            return (data, fileName(provider: provider,
                                   fallback: "shared-image.jpg",
                                   ensuringExtension: "jpg"))
        }
        if let url = item as? URL {
            return (try readFile(at: url), url.lastPathComponent)
        }
        if let image = item as? UIImage {
            guard let data = image.jpegData(compressionQuality: 0.9) else {
                throw ShareError.message("无法处理分享的图片。")
            }
            try checkSize(data.count)
            return (data, fileName(provider: provider,
                                   fallback: "shared-image.jpg",
                                   ensuringExtension: "jpg"))
        }
        throw ShareError.message("无法读取分享的图片。")
    }

    private func loadGenericData(_ provider: NSItemProvider) async throws
        -> (data: Data, fileName: String) {
        let typeID = provider.registeredTypeIdentifiers.first {
            UTType($0)?.conforms(to: .data) == true
        } ?? TypeID.data
        let data: Data
        do {
            data = try await loadDataChecked(provider,
                                             forTypeIdentifier: typeID)
        } catch let error as ShareError {
            throw error // oversized: do not retry in memory
        } catch {
            guard let item = try? await provider.loadItem(
                forTypeIdentifier: typeID, options: nil),
                  let loaded = item as? Data else {
                throw ShareError.message("无法读取分享的文件。")
            }
            try checkSize(loaded.count)
            data = loaded
        }
        let ext = UTType(typeID)?.preferredFilenameExtension ?? "bin"
        return (data, fileName(provider: provider,
                               fallback: "shared-file.\(ext)",
                               ensuringExtension: ext))
    }

    private func loadURLString(_ provider: NSItemProvider) async throws
        -> String? {
        let item = try await provider.loadItem(
            forTypeIdentifier: TypeID.url, options: nil)
        if let url = item as? URL { return url.absoluteString }
        if let string = item as? String { return string }
        if let data = item as? Data {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    private func loadText(_ provider: NSItemProvider) async throws
        -> String? {
        let item = try await provider.loadItem(
            forTypeIdentifier: TypeID.plainText, options: nil)
        if let string = item as? String { return string }
        if let data = item as? Data {
            return String(data: data, encoding: .utf8)
        }
        if let url = item as? URL { return url.absoluteString }
        return nil
    }

    // MARK: - Helpers

    /// Read a (possibly security-scoped) file URL, refusing anything over
    /// the cap before it is loaded into memory.
    private nonisolated func readFile(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey])
            .fileSize {
            try checkSize(size)
        }
        let data = try Data(contentsOf: url)
        try checkSize(data.count)
        return data
    }

    private nonisolated func checkSize(_ byteCount: Int) throws {
        guard byteCount <= Self.maxAttachmentBytes else {
            let mb = Double(byteCount) / (1024 * 1024)
            throw ShareError.message(String(
                format: "附件约 %.1f MB，超过 50 MB 上限，无法发送。", mb))
        }
    }

    /// Prefer the host app's suggested name; guarantee an extension so the
    /// main app can tell what the attachment is.
    private nonisolated func fileName(provider: NSItemProvider, fallback: String,
                          ensuringExtension ext: String? = nil) -> String {
        var name = provider.suggestedName?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { name = fallback }
        if name.count > 200 {
            // Keep the extension; the stem is what gets clipped.
            let ext = (name as NSString).pathExtension
            let stem = (name as NSString).deletingPathExtension
            name = ext.isEmpty || ext.count > 16
                ? String(name.prefix(200))
                : String(stem.prefix(199 - ext.count)) + ".\(ext)"
        }
        if let ext {
            let current = (name as NSString).pathExtension.lowercased()
            let equivalent = (current == "jpg" && ext == "jpeg")
                || (current == "jpeg" && ext == "jpg")
            if current.isEmpty {
                name += ".\(ext)"
            } else if current != ext && !equivalent {
                // Suggested name disagrees with the actual type:
                // trust the type so the main app is not misled.
                name = (name as NSString).deletingPathExtension
                    + ".\(ext)"
            }
        }
        return name
    }
}
