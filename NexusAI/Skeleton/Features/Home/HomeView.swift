import SwiftUI

struct HomeView: View {
    @Environment(AppStore.self) private var store

    private var filteredSessions: [ChatSession] {
        let q = store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.sessions }
        return store.sessions.filter {
            $0.title.lowercased().contains(q) || $0.previewText.lowercased().contains(q)
        }
    }

    private var groupedSessions: [(group: String, items: [ChatSession])] {
        let order = ["今天", "本周", "本月", "更早"]
        let dict = Dictionary(grouping: filteredSessions, by: \.groupTitle)
        return order.compactMap { key in
            guard let items = dict[key], !items.isEmpty else { return nil }
            return (key, items)
        }
    }

    var body: some View {
        @Bindable var store = store

        Group {
            if filteredSessions.isEmpty {
                ContentUnavailableView {
                    Label(store.searchQuery.isEmpty ? "还没有对话" : "没有匹配的对话", systemImage: "sparkles")
                } description: {
                    Text(store.searchQuery.isEmpty ? "点击右下角新建对话，或从右上角打开沙盒终端。" : "换个关键词试试。")
                } actions: {
                    if store.searchQuery.isEmpty {
                        Button("开始新对话") {
                            _ = store.createSession()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } else {
                List {
                    ForEach(groupedSessions, id: \.group) { section in
                        Section(section.group) {
                            ForEach(section.items) { session in
                                NavigationLink(value: session.id) {
                                    SessionRowView(session: session)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        store.deleteSession(id: session.id)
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
        }
        .navigationTitle("NexusAI")
        .searchable(text: $store.searchQuery, prompt: "搜索对话")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    store.isShowingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    store.isShowingSandboxFiles = true
                } label: {
                    Image(systemName: "folder")
                }
                .accessibilityLabel("沙盒文件")

                Button {
                    store.isShowingTerminal = true
                } label: {
                    Image(systemName: "terminal")
                }
                .accessibilityLabel("终端")

                Button {
                    _ = store.createSession()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("新建对话")
            }
        }
    }
}

private struct SessionRowView: View {
    let session: ChatSession

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 40, height: 40)
                Text(String(session.title.prefix(1)))
                    .font(.headline)
                    .foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(session.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(session.updatedAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(session.previewText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}
