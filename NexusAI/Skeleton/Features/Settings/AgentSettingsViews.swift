import SwiftUI

struct UsageSettingsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        List {
            Section("总览") {
                LabeledContent("累计 Token（真实用量）", value: "\(store.usage.totalTokens)")
            }
            Section("按模型") {
                if store.usage.byModel.isEmpty {
                    Text("暂无记录").foregroundStyle(.secondary)
                } else {
                    ForEach(store.usage.byModel.sorted(by: { $0.value > $1.value }), id: \.key) { model, count in
                        LabeledContent(model, value: "\(count)")
                    }
                }
            }
            Section {
                Button("清空统计", role: .destructive) {
                    EngineStore.shared.clearUsage()
                    store.refreshFromEngine()
                }
            }
        }
        .navigationTitle("用量统计")
    }
}

struct ToolsListView: View {
    var body: some View {
        List(AgentToolInfo.builtIn) { tool in
            HStack(spacing: 12) {
                Image(systemName: tool.symbolName)
                    .frame(width: 24)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tool.displayName)
                        .font(.body.monospaced())
                    Text(tool.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("内置工具")
    }
}

struct SoulEditorView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        VStack {
            TextEditor(text: $store.soulPrompt)
                .font(.body)
                .padding(12)
        }
        .navigationTitle("Soul Prompt")
        .onDisappear {
            store.saveAsync()
        }
    }
}

struct MemoryListView: View {
    @Environment(AppStore.self) private var store
    @State private var newKey = ""
    @State private var newValue = ""

    var body: some View {
        List {
            Section("新增记忆") {
                TextField("键（如：偏好语言）", text: $newKey)
                TextField("内容（如：简体中文）", text: $newValue)
                Button("添加") {
                    let k = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !k.isEmpty, !v.isEmpty else { return }
                    store.memories.append(MemoryEntry(key: k, value: v))
                    store.saveAsync()
                    newKey = ""
                    newValue = ""
                }
            }
            Section("已保存记忆") {
                if store.memories.isEmpty {
                    Text("暂无记忆条目").foregroundStyle(.secondary)
                } else {
                    ForEach(store.memories) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.key).font(.headline)
                            Text(entry.value).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        store.memories.remove(atOffsets: offsets)
                        store.saveAsync()
                    }
                }
            }
        }
        .navigationTitle("长期记忆")
    }
}

struct EnvVarsView: View {
    @Environment(AppStore.self) private var store
    @State private var key = ""
    @State private var val = ""

    var body: some View {
        List {
            Section("添加环境变量") {
                TextField("KEY", text: $key)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled(true)
                TextField("VALUE", text: $val)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Button("保存变量") {
                    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !k.isEmpty else { return }
                    store.envVars[k] = val
                    store.saveAsync()
                    key = ""
                    val = ""
                }
            }
            Section("当前变量") {
                ForEach(store.envVars.keys.sorted(), id: \.self) { k in
                    LabeledContent(k, value: store.envVars[k] ?? "")
                }
                .onDelete { offsets in
                    let sorted = store.envVars.keys.sorted()
                    for idx in offsets {
                        store.envVars.removeValue(forKey: sorted[idx])
                    }
                    store.saveAsync()
                }
            }
        }
        .navigationTitle("环境变量")
    }
}

struct SchedulesView: View {
    @Environment(AppStore.self) private var store
    @State private var items: [ScheduledTaskItem] = []
    @State private var newTitle = ""
    @State private var newTime = "08:30"
    @State private var newPrompt = ""

    var body: some View {
        List {
            Section("新增定时任务") {
                TextField("任务名", text: $newTitle)
                TextField("时间（如 08:30）", text: $newTime)
                TextField("到点执行的指令", text: $newPrompt)
                Button("添加") {
                    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let prompt = newPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty, !prompt.isEmpty else { return }
                    Task {
                        _ = try? await store.bridge.createSchedule(
                            title: title, cronOrText: newTime, prompt: prompt)
                        items = (try? await store.bridge.listSchedules()) ?? items
                        newTitle = ""; newPrompt = ""
                    }
                }
            }
            Section("已保存任务") {
            if items.isEmpty {
                Text("暂无定时任务").foregroundStyle(.secondary)
            } else {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.body.weight(.semibold))
                        Text("\(item.scheduleText) · \(item.prompt)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    Task {
                        for idx in offsets {
                            try? await store.bridge.deleteSchedule(id: items[idx].id)
                        }
                        items = (try? await store.bridge.listSchedules()) ?? items
                    }
                }
            }
            }
        }
        .navigationTitle("定时任务")
        .task {
            items = (try? await store.bridge.listSchedules()) ?? []
        }
    }
}

struct LogsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        List {
            ForEach(store.logs.reversed()) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    // Engine log lines carry their own timestamp prefix.
                    Text(entry.message)
                        .font(.footnote)
                }
            }
        }
        .navigationTitle("运行日志")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空") {
                    EngineStore.shared.clearLogs()
                    store.refreshFromEngine()
                }
            }
        }
    }
}
