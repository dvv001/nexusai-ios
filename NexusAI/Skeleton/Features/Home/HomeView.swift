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

        VStack(alignment: .leading, spacing: 0) {
            Text("Desire")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(
                    LinearGradient(
                        colors: [.orange, .pink, .purple],
                        startPoint: .leading,
                        endPoint: .trailing))
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            Group {
            if filteredSessions.isEmpty {
                ContentUnavailableView {
                    Label(store.searchQuery.isEmpty ? "还没有对话" : "没有匹配的对话", systemImage: "sparkles")
                } description: {
                    Text(store.searchQuery.isEmpty ? "点击右下角新建对话，开始聊天。" : "换个关键词试试。")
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
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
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
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(session.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(Self.fixedTime(session.updatedAt))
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

    /// Fixed timestamp (no per-second relative ticking):
    /// today "今天 04:57", this week "周四 04:57",
    /// older "12月15日".
    private static func fixedTime(_ date: Date) -> String {
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(date) {
            fmt.dateFormat = "HH:mm"
            return "今天 " + fmt.string(from: date)
        }
        let days = cal.dateComponents(
            [.day],
            from: cal.startOfDay(for: date),
            to: cal.startOfDay(for: Date())).day ?? 99
        if days >= 0 && days < 7 {
            fmt.dateFormat = "EEE HH:mm"
            return fmt.string(from: date)
        }
        if cal.component(.year, from: date)
            == cal.component(.year, from: Date()) {
            fmt.dateFormat = "M月d日"
        } else {
            fmt.dateFormat = "yyyy年M月d日"
        }
        return fmt.string(from: date)
    }
}
