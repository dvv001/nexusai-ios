// HomeView.swift — NexusAI native (build 24, module C)
// Session list grouped 今天 / 本周 / 本月 / 更早, search, new chat,
// swipe delete, rename. Top-right terminal menu: 终端 / 沙盒空间 /
// 打开浏览器 / 设置. SandboxView (沙盒空间) also lives in this file.

import SwiftUI
import UIKit

struct HomeView: View {
    @ObservedObject private var store = AppStore.shared
    @Binding var path: [NXRoute]
    @State private var searchText = ""
    @State private var browserAlert = false
    @State private var renameTarget: ChatSession? = nil
    @State private var renameText = ""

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
                    path.append(.settings)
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
                                path.append(.terminal)
                            }
                        } label: {
                            Label("终端", systemImage: "terminal")
                        }
                        Button {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                path.append(.sandbox)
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
                                path.append(.settings)
                            }
                        } label: {
                            Label("设置", systemImage: "gearshape")
                        }
                    } label: {
                        Image(systemName: "terminal")
                    }
                    .accessibilityLabel("终端菜单")

                    Button {
                        path.append(.chat(UUID().uuidString))
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新建对话")
                }
            }
        }
        .alert("浏览器暂时打不开", isPresented: $browserAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("内置浏览器未能呈现，请稍后再试。")
        }
        .alert("重命名对话", isPresented: renameBinding) {
            TextField("标题", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("保存") { commitRename() }
        }
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
    }

    private func commitRename() {
        guard var session = renameTarget else { return }
        let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            session.title = title
            store.upsertSession(session)
            store.save()
        }
        renameTarget = nil
    }

    // MARK: - Data

    private var filteredSessions: [ChatSession] {
        let sorted = store.sessions.sorted { $0.updatedAt > $1.updatedAt }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return sorted }
        return sorted.filter { session in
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
        var today: [ChatSession] = []
        var week: [ChatSession] = []
        var month: [ChatSession] = []
        var earlier: [ChatSession] = []
        for session in filteredSessions {
            let date = nxDate(epoch: session.updatedAt)
            if cal.isDateInToday(date) {
                today.append(session)
            } else if let interval = cal.dateInterval(of: .weekOfYear, for: now),
                      interval.contains(date) {
                week.append(session)
            } else if let interval = cal.dateInterval(of: .month, for: now),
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
                            path.append(.chat(session.id))
                        } label: {
                            SessionRow(session: session)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.deleteSession(id: session.id)
                                store.save()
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
                                store.deleteSession(id: session.id)
                                store.save()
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
                    path.append(.chat(UUID().uuidString))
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
        let oneLine = text.replacingOccurrences(of: "\n", with: " ")
        return oneLine.count > 60 ? String(oneLine.prefix(60)) + "…" : oneLine
    }
}

// MARK: - 沙盒空间 (workspace file browser)

/// Browses ISHOffload.workspaceHostURL (guest /var/nexus). Folders drill
/// down, text/image files preview in a sheet, anything can be shared or
/// deleted. No dead entries: every row does something.
struct SandboxView: View {
    @State private var stack: [URL] = [ISHOffload.workspaceHostURL]
    @State private var refreshToken = 0
    @State private var previewURL: URL? = nil

    private var current: URL { stack.last ?? ISHOffload.workspaceHostURL }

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
                if entries.isEmpty {
                    Text("空文件夹")
                        .foregroundColor(.secondary)
                }
                ForEach(entries, id: \.path) { url in
                    row(for: url)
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
                    refreshToken += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新")
            }
        }
        .sheet(item: previewBinding) { item in
            SandboxPreview(url: item.url)
        }
        .id(refreshToken)
    }

    private struct PreviewItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private var previewBinding: Binding<PreviewItem?> {
        Binding(get: { previewURL.map { PreviewItem(url: $0) } },
                set: { previewURL = $0?.url })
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

    private var entries: [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: current,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []
        return urls.sorted { a, b in
            let aDir = isDirectory(a), bDir = isDirectory(b)
            if aDir != bDir { return aDir }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent)
                == .orderedAscending
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
    }

    private func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    @ViewBuilder
    private func row(for url: URL) -> some View {
        let dir = isDirectory(url)
        Button {
            if dir {
                stack.append(url)
            } else {
                previewURL = url
            }
        } label: {
            HStack(spacing: 12) {
                NXRowIcon(systemName: dir ? "folder.fill" : iconName(for: url),
                          color: dir ? .orange : .gray)
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.lastPathComponent)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if !dir {
                        Text(nxBytes(fileSize(url)))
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
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                try? FileManager.default.removeItem(at: url)
                refreshToken += 1
            } label: {
                Label("删除", systemImage: "trash")
            }
            if !dir {
                ShareLink(item: url) {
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
    }

    @ViewBuilder
    private var content: some View {
        if AttachProcessor.kind(forExtension: url.pathExtension) == "image",
           let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        } else if let text = textContent {
            Text(text)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc")
                    .font(.system(size: 36, weight: .light))
                    .foregroundColor(.secondary)
                Text("此文件无法预览，可用右上角分享导出。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        }
    }

    private var textContent: String? {
        guard let data = try? Data(contentsOf: url), data.count <= 512 * 1024,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }
}
