import SwiftUI
import UIKit
import ImageIO

// Sandbox file browser kept from build-31 HomeView.

struct SandboxView: View {
    @State private var stack: [URL] = [ISHOffload.workspaceHostURL]
    @State private var previewItem: PreviewItem? = nil
    /// Directory listing held in state (fix 59): refreshing swaps
    /// the data, not the List identity, so scroll position and
    /// row state survive. Metadata is stat'ed once per reload
    /// (fix 35), not per row/comparison in body.
    @State private var entries: [SandboxEntry] = []
    @State private var currentMissing = false
    @State private var deleteTarget: SandboxEntry? = nil

    private var current: URL { stack.last ?? ISHOffload.workspaceHostURL }

    struct SandboxEntry: Identifiable {
        let url: URL
        let isDirectory: Bool
        let size: Int
        /// Symlink whose resolved target escapes the workspace:
        /// listed (and deletable as a link) but never drilled
        /// into, previewed or shared — a guest-created
        /// `ln -s ../../..` must not turn this browser into a
        /// host-file browser/deleter.
        let escaped: Bool
        var id: String { url.path }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("沙盒路径", value: guestPath)
                    .font(.subheadline)
                if stack.count > 1 {
                    Button {
                        stack.removeLast()
                    } label: {
                        Label("返回上一级", systemImage: "arrow.turn.up.left")
                    }
                }
            }
            Section {
                if currentMissing {
                    // Fix 59: a deleted directory is not an empty
                    // one — say so and offer the way back.
                    VStack(alignment: .leading, spacing: 6) {
                        Label("这个文件夹已被删除",
                              systemImage: "folder.badge.questionmark")
                            .foregroundColor(.orange)
                        Text("它可能被智能体或终端里的命令移走或删掉了。返回上一级，或点右上角刷新。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                } else if entries.isEmpty {
                    Text("空文件夹")
                        .foregroundColor(.secondary)
                }
                ForEach(entries) { entry in
                    row(for: entry)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(current.lastPathComponent == "workspace"
                         ? "沙盒空间" : current.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新")
            }
        }
        .background { previewAnchor }
        .background { deleteAnchor }
        .onAppear { reload() }
        .onChange(of: stack) { _ in reload() }
    }

    private var previewAnchor: some View {
        Color.clear
            .sheet(item: $previewItem) { item in
                SandboxPreview(url: item.url)
            }
    }

    private var deleteAnchor: some View {
        Color.clear
            .alert("删除\(deleteTarget?.isDirectory == true ? "这个文件夹" : "这个文件")？",
                   isPresented: deleteBinding) {
                Button("删除", role: .destructive) {
                    if let target = deleteTarget {
                        try? FileManager.default
                            .removeItem(at: target.url)
                    }
                    deleteTarget = nil
                    reload()
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("「\(deleteTarget?.url.lastPathComponent ?? "")」将被删除，不可恢复。")
            }
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } })
    }

    private struct PreviewItem: Identifiable {
        let url: URL
        /// Stamp captured ONCE at tap time (identity for a
        /// replaced file), not stat'ed on every binding get.
        let id: String
        init(url: URL) {
            self.url = url
            let attrs = try? FileManager.default
                .attributesOfItem(atPath: url.path)
            let mtime = (attrs?[.modificationDate] as? Date)?
                .timeIntervalSince1970 ?? 0
            let size = attrs?[.size] as? Int ?? 0
            self.id = "\(url.path)|\(mtime)|\(size)"
        }
    }

    private var guestPath: String {
        let base = ISHOffload.workspaceHostURL.path
        let path = current.path
        if path == base { return "/var/nexus" }
        if path.hasPrefix(base + "/") {
            return "/var/nexus/" + String(path.dropFirst(base.count + 1))
        }
        return path
    }

    /// True when `url` resolves (symlinks included) to the
    /// workspace itself or a path strictly inside it.
    private func isContained(_ url: URL) -> Bool {
        let base = ISHOffload.workspaceHostURL.standardizedFileURL
            .resolvingSymlinksInPath().path
        let resolved = url.standardizedFileURL
            .resolvingSymlinksInPath().path
        return resolved == base || resolved.hasPrefix(base + "/")
    }

    private func reload() {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: current.path, isDirectory: &isDir)
        // A symlinked directory escaping the workspace is
        // treated as missing: never list outside the sandbox.
        currentMissing = !exists || !isDir.boolValue
            || !isContained(current)
        guard !currentMissing else {
            entries = []
            return
        }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: current,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []
        entries = urls.map { url in
            let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .fileSizeKey])
            return SandboxEntry(
                url: url,
                isDirectory: values?.isDirectory ?? false,
                size: values?.fileSize ?? 0,
                escaped: !isContained(url))
        }.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.url.lastPathComponent
                .localizedStandardCompare(b.url.lastPathComponent)
                == .orderedAscending
        }
    }

    @ViewBuilder
    private func row(for entry: SandboxEntry) -> some View {
        Button {
            guard !entry.escaped else { return }
            if entry.isDirectory {
                // Guard double-tap stacking the same folder (56).
                if stack.last != entry.url {
                    stack.append(entry.url)
                }
            } else {
                previewItem = PreviewItem(url: entry.url)
            }
        } label: {
            HStack(spacing: 12) {
                NXRowIcon(systemName: entry.isDirectory
                          ? "folder.fill" : iconName(for: entry.url),
                          color: entry.isDirectory ? .orange : .gray)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.url.lastPathComponent)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if entry.escaped {
                        Text("指向沙盒外的链接，已禁用打开")
                            .font(.caption)
                            .foregroundColor(.orange)
                    } else if !entry.isDirectory {
                        Text(nxBytes(entry.size))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteTarget = entry
            } label: {
                Label("删除", systemImage: "trash")
            }
            if !entry.isDirectory, !entry.escaped {
                ShareLink(item: entry.url) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                .tint(.blue)
            }
        }
    }

    private func iconName(for url: URL) -> String {
        switch AttachmentKind.kind(forExtension: url.pathExtension) {
        case "image": return "photo"
        case "video": return "film"
        default:
            return ["md", "txt", "json", "log", "py", "js", "sh", "swift"]
                .contains(url.pathExtension.lowercased()) ? "doc.text" : "doc"
        }
    }
}

private struct SandboxPreview: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage? = nil
    @State private var text: String? = nil
    @State private var loaded = false
    @State private var fileMissing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle(url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        // Fix 35/59: read once on appear (bounded ImageIO decode
        // for pictures), not on every body pass; a vanished file
        // says so instead of "cannot preview".
        .task(id: url.path) {
            guard FileManager.default.fileExists(atPath: url.path)
            else {
                fileMissing = true
                loaded = true
                return
            }
            // Off the main actor, and the size cap is checked
            // BEFORE reading: Data(contentsOf:) on a multi-GB
            // sandbox file would OOM before any count check.
            let path = url.path
            let isImage = AttachmentKind.kind(
                forExtension: url.pathExtension) == "image"
            let result = await Task.detached(
                priority: .userInitiated) { () -> (UIImage?, String?) in
                if isImage {
                    return (sandboxThumbnail(atPath: path,
                                             maxPixel: 1800), nil)
                }
                let size = (try? FileManager.default
                    .attributesOfItem(atPath: path))?[.size]
                    as? Int ?? Int.max
                guard size <= 512 * 1024,
                      let data = try? Data(
                        contentsOf: URL(fileURLWithPath: path))
                else { return (nil, nil) }
                return (nil, String(data: data, encoding: .utf8))
            }.value
            guard !Task.isCancelled else { return }
            image = result.0
            text = result.1
            loaded = true
        }
    }

    @ViewBuilder
    private var content: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        } else if let text {
            Text(text)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
        } else if !loaded {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else {
            VStack(spacing: 10) {
                Image(systemName: fileMissing
                      ? "doc.badge.exclamationmark" : "doc")
                    .font(.system(size: 36, weight: .light))
                    .foregroundColor(.secondary)
                Text(fileMissing
                     ? "这个文件已不在沙盒里，可能已被删除。"
                     : "此文件无法预览，可用右上角分享导出。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        }
    }
}


// MARK: - Local helpers (pure-v2 wiring; formerly shared UI file)

private struct NXRowIcon: View {
    let systemName: String
    let color: Color
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 30, height: 30)
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: 8,
                                        style: .continuous))
    }
}

private func nxBytes(_ n: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
}

/// Bounded ImageIO thumbnail decode (never full-resolution).
private func sandboxThumbnail(atPath path: String,
                              maxPixel: Int) -> UIImage? {
    let url = URL(fileURLWithPath: path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil)
    else { return nil }
    let options = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel
    ] as CFDictionary
    guard let cg = CGImageSourceCreateThumbnailAtIndex(
        source, 0, options) else { return nil }
    return UIImage(cgImage: cg)
}
