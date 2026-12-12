// HomeView.swift — NexusAI native (build 24, module C)
// Session list grouped 今天 / 本周 / 本月 / 更早, search, new chat,
// swipe delete, rename. Top-right terminal menu: 终端 / 沙盒空间 /
// 打开浏览器 / 设置. SandboxView (沙盒空间) also lives in this file.

import SwiftUI
import UIKit

struct HomeView: View {
    @ObservedObject private var store = AppStore.shared
    // Not @ObservedObject on the engine: body never reads it, and
    // observing re-renders the list on every streaming publish.
    // Delete gates read AgentEngine.shared directly.
    @Binding var path: [NXRoute]
    @State private var searchText = ""
    @State private var browserAlert = false
    @State private var renameTarget: ChatSession? = nil
    @State private var renameText = ""
    @State private var deleteTarget: ChatSession? = nil
    @State private var deleteBlockedAlert = false
    @State private var lastNavAt = Date.distantPast
    /// Search result cached in state (fix 35): filtering scans
    /// message text, so it runs on query/session changes only,
    /// never repeatedly inside body.
    @State private var filteredSessions: [ChatSession] =
        AppStore.shared.sessions.sorted { $0.updatedAt > $1.updatedAt }
    @State private var searchTask: Task<Void, Never>? = nil

    /// Fix 56: one push per tap burst; double taps cannot stack
    /// duplicate routes (or two fresh chats).
    private func pushRoute(_ route: NXRoute) {
        let now = Date()
        guard path.last != route,
              now.timeIntervalSince(lastNavAt) > 0.6 else { return }
        lastNavAt = now
        path.append(route)
    }

    private func pushNewChat() {
        let now = Date()
        guard now.timeIntervalSince(lastNavAt) > 0.6 else { return }
        lastNavAt = now
        path.append(.chat(UUID().uuidString))
    }

    var body: some View {
        Group {
            if filteredSessions.isEmpty {
                emptyState
            } else {
                sessionList
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("NexusAI")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索对话")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    pushRoute(.settings)
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 16) {
                    Menu {
                        Button {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                pushRoute(.terminal)
                            }
                        } label: {
                            Label("终端", systemImage: "terminal")
                        }
                        Button {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                pushRoute(.sandbox)
                            }
                        } label: {
                            Label("沙盒空间", systemImage: "folder")
                        }
                        Button {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                if !ISHBrowserManager.shared.present() {
                                    browserAlert = true
                                }
                            }
                        } label: {
                            Label("打开浏览器", systemImage: "safari")
                        }
                        Divider()
                        Button {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                pushRoute(.settings)
                            }
                        } label: {
                            Label("设置", systemImage: "gearshape")
                        }
                    } label: {
                        Image(systemName: "terminal")
                    }
                    .accessibilityLabel("终端菜单")

                    Button {
                        pushNewChat()
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新建对话")
                }
            }
        }
        // Fix 54: each presentation on its own background anchor —
        // stacking alerts on one view makes SwiftUI drop some.
        .background { browserAlertAnchor }
        .background { renameAlertAnchor }
        .background { deleteAlertAnchor }
        .background { deleteBlockedAnchor }
        .onAppear { recomputeFiltered() }
        .onChange(of: store.sessions) { _ in recomputeFiltered() }
        .onChange(of: searchText) { _ in
            // Debounce typing; the scan touches every message.
            searchTask?.cancel()
            searchTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                recomputeFiltered()
            }
        }
    }

    private var browserAlertAnchor: some View {
        Color.clear
            .alert("浏览器暂时打不开", isPresented: $browserAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("内置浏览器未能呈现，请稍后再试。")
            }
    }

    private var renameAlertAnchor: some View {
        Color.clear
            .alert("重命名对话", isPresented: renameBinding) {
                TextField("标题", text: $renameText)
                Button("取消", role: .cancel) { renameTarget = nil }
                Button("保存") { commitRename() }
            }
    }

    /// Fix 39: deletion always confirms first (no full-swipe).
    private var deleteAlertAnchor: some View {
        Color.clear
            .alert("删除这个对话？", isPresented: deleteBinding) {
                Button("删除", role: .destructive) { confirmDelete() }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("「\(deleteTarget?.title ?? "")」的全部消息将被删除，不可恢复。")
            }
    }

    private var deleteBlockedAnchor: some View {
        Color.clear
            .alert("正在生成", isPresented: $deleteBlockedAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("这个对话正在生成回复，先停止生成再删除。")
            }
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } })
    }

    private func requestDelete(_ session: ChatSession) {
        // Deleting the running session would be undone by the
        // engine's next persist; refuse up front (fix 13 gate).
        if AgentEngine.shared.isRunning(sessionId: session.id) {
            deleteBlockedAlert = true
            return
        }
        deleteTarget = session
    }

    private func confirmDelete() {
        guard let target = deleteTarget else { return }
        deleteTarget = nil
        // Re-check at execution time (fix 31 pattern).
        if AgentEngine.shared.isRunning(sessionId: target.id) {
            deleteBlockedAlert = true
            return
        }
        let live = store.session(id: target.id) ?? target
        let orphanRefs = live.messages.flatMap { $0.attachments }
        // A queued (not yet running) prompt for this session
        // would recreate it when the engine drains its queue.
        AgentEngine.shared.cancelQueued(sessionId: target.id)
        store.deleteSession(id: target.id)
        // Fix 52: inbox files of the deleted session go with it,
        // unless another session still references them.
        nxRemoveUnreferencedInboxFiles(orphanRefs,
                                       sessions: store.sessions)
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
    }

    private func commitRename() {
        // Live lookup: upserting the alert-time snapshot would
        // clobber messages that landed while the alert was up.
        guard let target = renameTarget,
              var session = store.session(id: target.id) else {
            renameTarget = nil
            return
        }
        let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            session.title = title
            store.upsertSession(session)
        }
        renameTarget = nil
    }

    // MARK: - Data

    private func recomputeFiltered() {
        let sorted = store.sessions.sorted { $0.updatedAt > $1.updatedAt }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            filteredSessions = sorted
            return
        }
        filteredSessions = sorted.filter { session in
            session.title.localizedCaseInsensitiveContains(query)
                || session.messages.contains {
                    $0.text.localizedCaseInsensitiveContains(query)
                }
        }
    }

    /// (section title, sessions) in display order, empty sections dropped.
    private var groups: [(String, [ChatSession])] {
        let cal = Calendar.current
        let now = Date()
        let weekInterval = cal.dateInterval(of: .weekOfYear, for: now)
        let monthInterval = cal.dateInterval(of: .month, for: now)
        var today: [ChatSession] = []
        var week: [ChatSession] = []
        var month: [ChatSession] = []
        var earlier: [ChatSession] = []
        for session in filteredSessions {
            let date = nxDate(epoch: session.updatedAt)
            if cal.isDateInToday(date) {
                today.append(session)
            } else if let interval = weekInterval,
                      interval.contains(date) {
                week.append(session)
            } else if let interval = monthInterval,
                      interval.contains(date) {
                month.append(session)
            } else {
                earlier.append(session)
            }
        }
        return [("今天", today), ("本周", week), ("本月", month), ("更早", earlier)]
            .filter { !$0.1.isEmpty }
    }

    // MARK: - Subviews

    private var sessionList: some View {
        List {
            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                Section(header: Text(group.0)) {
                    ForEach(group.1) { session in
                        Button {
                            pushRoute(.chat(session.id))
                        } label: {
                            SessionRow(session: session)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing,
                                      allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                requestDelete(session)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                renameText = session.title
                                renameTarget = session
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(.orange)
                        }
                        .contextMenu {
                            Button {
                                renameText = session.title
                                renameTarget = session
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                requestDelete(session)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: searchText.isEmpty ? "bubble.left.and.bubble.right"
                                                 : "magnifyingglass")
                .font(.system(size: 44, weight: .light))
                .foregroundColor(.secondary)
            Text(searchText.isEmpty ? "还没有对话" : "没有找到匹配的对话")
                .font(.headline)
            Text(searchText.isEmpty
                 ? "点右上角的笔，开始第一次对话。\n智能体能在沙盒里跑命令、写文件、开浏览器。"
                 : "换个关键词试试。")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            if searchText.isEmpty {
                Button {
                    pushNewChat()
                } label: {
                    Label("新建对话", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
    }
}

private struct SessionRow: View {
    let session: ChatSession

    var body: some View {
        HStack(spacing: 12) {
            NXRowIcon(systemName: "bubble.left.fill", color: .blue)
            VStack(alignment: .leading, spacing: 3) {
                Text(session.title.isEmpty ? "新对话" : session.title)
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(preview)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(nxRelativeTime(session.updatedAt))
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var preview: String {
        let last = session.messages.last(where: {
            ($0.role == "user" || $0.role == "assistant") && !$0.text.isEmpty
        })
        guard let text = last?.text else { return "暂无消息" }
        // Truncate before transforming so a huge message is never
        // copied whole for a one-line preview (fix 35).
        let head = String(text.prefix(80))
        let oneLine = head.replacingOccurrences(of: "\n", with: " ")
        return oneLine.count > 60 ? String(oneLine.prefix(60)) + "…"
                                  : oneLine
    }
}

// MARK: - 沙盒空间 (workspace file browser)

/// Browses ISHOffload.workspaceHostURL (guest /var/nexus). Folders drill
/// down, text/image files preview in a sheet, anything can be shared or
/// deleted. No dead entries: every row does something.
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
        switch AttachProcessor.kind(forExtension: url.pathExtension) {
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
            let isImage = AttachProcessor.kind(
                forExtension: url.pathExtension) == "image"
            let result = await Task.detached(
                priority: .userInitiated) { () -> (UIImage?, String?) in
                if isImage {
                    return (NXThumbnailCache.thumbnail(
                        atPath: path, maxPixel: 1800), nil)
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
