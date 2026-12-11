// SettingsView.swift — NexusAI native (build 24, module C)
// Build-21 style grouped cards with colored circle icons. Every row leads
// to a working page: providers CRUD + Keychain key, token usage,
// appearance, skills (workspace/skills/*.md), soul, memory, env vars,
// storage cleanup, backup export/import, logs, permissions, about.

import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SettingsView: View {
    @ObservedObject private var store = AppStore.shared

    var body: some View {
        List {
            Section {
                NavigationLink {
                    ProvidersView()
                } label: {
                    settingRow(icon: "server.rack", color: .blue,
                               title: "服务商",
                               value: store.activeProvider().map {
                                   "\($0.name) · \($0.model)"
                               } ?? "未配置")
                }
                HStack(spacing: 12) {
                    NXRowIcon(systemName: "circle.lefthalf.filled", color: .indigo)
                    Text("外观")
                    Spacer()
                    Picker("外观", selection: appearanceBinding) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
                NavigationLink {
                    UsageView()
                } label: {
                    settingRow(icon: "chart.bar.fill", color: .green,
                               title: "Token 用量",
                               value: "今日 \(nxTokens(todayTokens))")
                }
            }

            Section(header: Text("智能体")) {
                NavigationLink {
                    SkillsView()
                } label: {
                    settingRow(icon: "wand.and.stars", color: .purple,
                               title: "技能", value: "/var/nexus/skills")
                }
                NavigationLink {
                    SoulView()
                } label: {
                    settingRow(icon: "heart.fill", color: .pink,
                               title: "灵魂",
                               value: store.soul.isEmpty ? "未填写" : "已填写")
                }
                NavigationLink {
                    MemoryView()
                } label: {
                    settingRow(icon: "brain.head.profile", color: .orange,
                               title: "记忆", value: "\(store.memories.count) 条")
                }
                NavigationLink {
                    EnvView()
                } label: {
                    settingRow(icon: "terminal.fill", color: .gray,
                               title: "环境变量", value: "\(store.envVars.count) 个")
                }
            }

            Section(header: Text("数据")) {
                NavigationLink {
                    StorageView()
                } label: {
                    settingRow(icon: "internaldrive.fill", color: .teal,
                               title: "存储", value: "")
                }
                NavigationLink {
                    BackupView()
                } label: {
                    settingRow(icon: "arrow.up.arrow.down.circle.fill", color: .blue,
                               title: "备份与恢复", value: "")
                }
                NavigationLink {
                    LogsView()
                } label: {
                    settingRow(icon: "list.bullet.rectangle.fill", color: .brown,
                               title: "日志", value: "\(store.logs.count) 条")
                }
            }

            Section {
                NavigationLink {
                    PermissionsView()
                } label: {
                    settingRow(icon: "lock.shield.fill", color: .red,
                               title: "权限说明", value: "")
                }
                NavigationLink {
                    AboutView()
                } label: {
                    settingRow(icon: "info.circle.fill", color: .gray,
                               title: "关于", value: appVersion)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var appearanceBinding: Binding<String> {
        Binding(get: { store.appearance },
                set: { store.appearance = $0; store.save() })
    }

    private var todayTokens: Int {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        let today = fmt.string(from: Date())
        guard let day = store.usage.first(where: { $0.day == today }) else { return 0 }
        return day.promptTokens + day.completionTokens
    }

    private func settingRow(icon: String, color: Color,
                            title: String, value: String) -> some View {
        HStack(spacing: 12) {
            NXRowIcon(systemName: icon, color: color)
            Text(title)
            Spacer()
            if !value.isEmpty {
                Text(value)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private var appVersion: String {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "?"
    let build = info?["CFBundleVersion"] as? String ?? "?"
    return "\(version) (\(build))"
}

// MARK: - Providers

private struct ProviderDraft: Identifiable {
    var id: String
    var name: String
    var baseURL: String
    var model: String
    var kind: String
    var streaming: Bool
    var isNew: Bool
}

private struct ProvidersView: View {
    @ObservedObject private var store = AppStore.shared
    @State private var editing: ProviderDraft? = nil

    var body: some View {
        List {
            Section(footer: Text("API Key 只保存在系统钥匙串（Keychain）里，不写入备份文件。点一行编辑，左滑删除。")) {
                if store.providers.isEmpty {
                    Text("还没有服务商，点右上角 + 添加。")
                        .foregroundColor(.secondary)
                }
                ForEach(store.providers) { provider in
                    Button {
                        editing = ProviderDraft(
                            id: provider.id, name: provider.name,
                            baseURL: provider.baseURL, model: provider.model,
                            kind: provider.kind, streaming: provider.streaming,
                            isNew: false)
                    } label: {
                        HStack(spacing: 12) {
                            NXRowIcon(systemName: "server.rack",
                                      color: provider.id == store.activeProviderId
                                          ? .blue : .gray)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.name)
                                    .foregroundColor(.primary)
                                Text("\(provider.model) · \(provider.kind == "anthropic" ? "Anthropic" : "OpenAI 兼容")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if provider.id == store.activeProviderId {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.blue)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            delete(provider)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        if provider.id != store.activeProviderId {
                            Button {
                                store.activeProviderId = provider.id
                                store.save()
                            } label: {
                                Label("设为当前", systemImage: "checkmark")
                            }
                            .tint(.blue)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("服务商")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button("DeepSeek") { addPreset(deepSeekPreset) }
                    Button("OpenAI 兼容（自定义）") { addPreset(openAIPreset) }
                    Button("Anthropic") { addPreset(anthropicPreset) }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加服务商")
            }
        }
        .sheet(item: $editing) { draft in
            ProviderEditView(draft: draft)
        }
    }

    private var deepSeekPreset: ProviderDraft {
        ProviderDraft(id: UUID().uuidString, name: "DeepSeek",
                      baseURL: "https://api.deepseek.com/v1",
                      model: "deepseek-chat", kind: "openai",
                      streaming: true, isNew: true)
    }
    private var openAIPreset: ProviderDraft {
        ProviderDraft(id: UUID().uuidString, name: "OpenAI",
                      baseURL: "https://api.openai.com/v1",
                      model: "gpt-4o-mini", kind: "openai",
                      streaming: true, isNew: true)
    }
    private var anthropicPreset: ProviderDraft {
        ProviderDraft(id: UUID().uuidString, name: "Anthropic",
                      baseURL: "https://api.anthropic.com",
                      model: "claude-sonnet-4-5", kind: "anthropic",
                      streaming: true, isNew: true)
    }

    private func addPreset(_ draft: ProviderDraft) {
        editing = draft
    }

    private func delete(_ provider: ProviderConfig) {
        store.providers.removeAll { $0.id == provider.id }
        _ = KeychainStore.delete(providerId: provider.id)
        if store.activeProviderId == provider.id {
            store.activeProviderId = store.providers.first?.id ?? ""
        }
        store.save()
    }
}

private struct ProviderEditView: View {
    @ObservedObject private var store = AppStore.shared
    @Environment(\.dismiss) private var dismiss
    let draft: ProviderDraft

    @State private var name: String
    @State private var baseURL: String
    @State private var model: String
    @State private var kind: String
    @State private var streaming: Bool
    @State private var apiKey: String
    @State private var makeActive: Bool
    @State private var showKey = false

    init(draft: ProviderDraft) {
        self.draft = draft
        _name = State(initialValue: draft.name)
        _baseURL = State(initialValue: draft.baseURL)
        _model = State(initialValue: draft.model)
        _kind = State(initialValue: draft.kind)
        _streaming = State(initialValue: draft.streaming)
        _apiKey = State(initialValue: KeychainStore.get(providerId: draft.id) ?? "")
        _makeActive = State(initialValue: draft.isNew)
    }

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !baseURL.trimmingCharacters(in: .whitespaces).isEmpty
            && !model.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("基本")) {
                    TextField("名称", text: $name)
                    TextField("接口地址 Base URL", text: $baseURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("模型 Model", text: $model)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Picker("协议", selection: $kind) {
                        Text("OpenAI 兼容").tag("openai")
                        Text("Anthropic").tag("anthropic")
                    }
                    Toggle("流式输出", isOn: $streaming)
                    Toggle("设为当前服务商", isOn: $makeActive)
                }
                Section(header: Text("API Key"),
                        footer: Text("Key 只存系统钥匙串，不进备份。清空输入框并保存 = 删除已存的 Key。")) {
                    HStack {
                        if showKey {
                            TextField("sk-…", text: $apiKey)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                        } else {
                            SecureField("sk-…", text: $apiKey)
                        }
                        Button {
                            showKey.toggle()
                        } label: {
                            Image(systemName: showKey ? "eye.slash" : "eye")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(draft.isNew ? "添加服务商" : "编辑服务商")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!isValid)
                }
            }
        }
    }

    private func save() {
        let config = ProviderConfig(
            id: draft.id,
            name: name.trimmingCharacters(in: .whitespaces),
            baseURL: baseURL.trimmingCharacters(in: .whitespaces),
            model: model.trimmingCharacters(in: .whitespaces),
            kind: kind,
            streaming: streaming)
        if let index = store.providers.firstIndex(where: { $0.id == draft.id }) {
            store.providers[index] = config
        } else {
            store.providers.append(config)
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            _ = KeychainStore.delete(providerId: draft.id)
        } else {
            _ = KeychainStore.set(key: key, providerId: draft.id)
        }
        if makeActive || store.activeProviderId.isEmpty {
            store.activeProviderId = draft.id
        }
        store.save()
        dismiss()
    }
}

// MARK: - Usage

private struct UsageView: View {
    @ObservedObject private var store = AppStore.shared

    var body: some View {
        List {
            Section(header: Text("总计")) {
                LabeledContent("输入 Tokens", value: nxTokens(totalPrompt))
                LabeledContent("输出 Tokens", value: nxTokens(totalCompletion))
                LabeledContent("合计", value: nxTokens(totalPrompt + totalCompletion))
            }
            if !byModel.isEmpty {
                Section(header: Text("按模型")) {
                    ForEach(Array(byModel.enumerated()), id: \.offset) { _, entry in
                        LabeledContent(entry.0, value: nxTokens(entry.1))
                    }
                }
            }
            Section(header: Text("按天")) {
                if store.usage.isEmpty {
                    Text("暂无用量记录，聊一次就会有了。")
                        .foregroundColor(.secondary)
                }
                ForEach(sortedDays, id: \.day) { day in
                    HStack {
                        Text(day.day)
                        Spacer()
                        Text("入 \(nxTokens(day.promptTokens)) · 出 \(nxTokens(day.completionTokens))")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Token 用量")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var totalPrompt: Int { store.usage.reduce(0) { $0 + $1.promptTokens } }
    private var totalCompletion: Int { store.usage.reduce(0) { $0 + $1.completionTokens } }
    private var sortedDays: [UsageDay] { store.usage.sorted { $0.day > $1.day } }
    private var byModel: [(String, Int)] {
        var totals: [String: Int] = [:]
        for day in store.usage {
            for (model, count) in day.byModel {
                totals[model, default: 0] += count
            }
        }
        return totals.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }
}

// MARK: - Skills

private struct SkillFile: Identifiable {
    let name: String          // without .md
    let url: URL
    var id: String { url.path }
}

private struct SkillsView: View {
    @State private var skills: [SkillFile] = []
    @State private var editing: SkillFile? = nil
    @State private var creating = false

    private var skillsDir: URL {
        ISHOffload.workspaceHostURL.appendingPathComponent("skills", isDirectory: true)
    }

    var body: some View {
        List {
            Section(footer: Text("技能是 /var/nexus/skills/ 下的 .md 文件。智能体开聊时会知道技能名单，需要时自己读取。")) {
                if skills.isEmpty {
                    Text("暂无技能。点右上角新建，或让智能体把技能文件写到 /var/nexus/skills/。")
                        .foregroundColor(.secondary)
                }
                ForEach(skills) { skill in
                    Button {
                        editing = skill
                    } label: {
                        HStack(spacing: 12) {
                            NXRowIcon(systemName: "wand.and.stars", color: .purple)
                            Text(skill.name)
                                .foregroundColor(.primary)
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
                            try? FileManager.default.removeItem(at: skill.url)
                            reload()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("技能")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    creating = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建技能")
            }
        }
        .onAppear { reload() }
        .sheet(item: $editing) { skill in
            SkillEditView(skill: skill) { reload() }
        }
        .sheet(isPresented: $creating) {
            SkillEditView(skill: nil) { reload() }
        }
    }

    private func reload() {
        try? FileManager.default.createDirectory(
            at: skillsDir, withIntermediateDirectories: true)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: skillsDir, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []
        skills = urls
            .filter { $0.pathExtension.lowercased() == "md" }
            .map { SkillFile(name: $0.deletingPathExtension().lastPathComponent,
                             url: $0) }
            .sorted { $0.name < $1.name }
    }
}

private struct SkillEditView: View {
    let skill: SkillFile?
    var onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var content: String
    @State private var errorMessage: String? = nil

    init(skill: SkillFile?, onSaved: @escaping () -> Void) {
        self.skill = skill
        self.onSaved = onSaved
        _name = State(initialValue: skill?.name ?? "")
        _content = State(initialValue: skill.flatMap {
            try? String(contentsOf: $0.url, encoding: .utf8)
        } ?? "# 技能名称\n\n写下这个技能的用途和步骤，智能体会照着做。\n")
    }

    private var cleanName: String {
        name.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ".md", with: "")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if skill == nil {
                    TextField("技能文件名（不含 .md）", text: $name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(12)
                        .background(Color(.secondarySystemGroupedBackground))
                    Divider()
                }
                TextEditor(text: $content)
                    .font(.system(.body, design: .monospaced))
                    .padding(8)
            }
            .navigationTitle(skill?.name ?? "新建技能")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(cleanName.isEmpty)
                }
            }
            .alert("保存失败", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private func save() {
        let dir = ISHOffload.workspaceHostURL
            .appendingPathComponent("skills", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let url = skill?.url
            ?? dir.appendingPathComponent(cleanName + ".md")
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            onSaved()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Soul

private struct SoulView: View {
    @ObservedObject private var store = AppStore.shared
    @State private var text: String = ""
    @State private var loaded = false
    @State private var savedFlash = false

    var body: some View {
        VStack(spacing: 0) {
            Text("灵魂是智能体的长期人设与行为准则，每次开聊都会带上。写清楚它是谁、怎么说话、什么不能做。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            TextEditor(text: $text)
                .padding(.horizontal, 8)
            HStack {
                Text("\(text.count) 字")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                if savedFlash {
                    Label("已保存", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("灵魂")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    store.soul = text
                    store.save()
                    savedFlash = true
                }
            }
        }
        .onAppear {
            if !loaded {
                text = store.soul
                loaded = true
            }
        }
    }
}

// MARK: - Memory

private struct MemoryEditItem: Identifiable {
    let id = UUID()
    var index: Int?       // nil = new
    var text: String
}

private struct MemoryView: View {
    @ObservedObject private var store = AppStore.shared
    @State private var editing: MemoryEditItem? = nil

    var body: some View {
        List {
            Section(footer: Text("记忆会带进每次对话。智能体也能用 memory_write 自己记。")) {
                if store.memories.isEmpty {
                    Text("暂无记忆。点右上角添加，或在对话里让智能体记住。")
                        .foregroundColor(.secondary)
                }
                ForEach(Array(store.memories.enumerated()), id: \.offset) { index, memory in
                    Button {
                        editing = MemoryEditItem(index: index, text: memory)
                    } label: {
                        HStack(spacing: 12) {
                            NXRowIcon(systemName: "brain.head.profile", color: .orange)
                            Text(memory)
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.memories.remove(at: index)
                            store.save()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("记忆")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    editing = MemoryEditItem(index: nil, text: "")
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加记忆")
            }
        }
        .sheet(item: $editing) { item in
            MemoryEditView(item: item)
        }
    }
}

private struct MemoryEditView: View {
    @ObservedObject private var store = AppStore.shared
    @Environment(\.dismiss) private var dismiss
    let item: MemoryEditItem
    @State private var text: String

    init(item: MemoryEditItem) {
        self.item = item
        _text = State(initialValue: item.text)
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .padding(8)
                .navigationTitle(item.index == nil ? "添加记忆" : "编辑记忆")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            let value = text.trimmingCharacters(
                                in: .whitespacesAndNewlines)
                            if !value.isEmpty {
                                if let index = item.index,
                                   store.memories.indices.contains(index) {
                                    store.memories[index] = value
                                } else {
                                    store.memories.append(value)
                                }
                                store.save()
                            }
                            dismiss()
                        }
                        .disabled(text.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Env vars

private struct EnvEditItem: Identifiable {
    let id = UUID()
    var originalKey: String?
    var key: String
    var value: String
}

private struct EnvView: View {
    @ObservedObject private var store = AppStore.shared
    @State private var editing: EnvEditItem? = nil

    private var keys: [String] { store.envVars.keys.sorted() }

    var body: some View {
        List {
            Section(footer: Text("环境变量会注入智能体的 shell 和原生终端。注意：这里存的是明文，不要放密码类秘密。")) {
                if keys.isEmpty {
                    Text("暂无环境变量。")
                        .foregroundColor(.secondary)
                }
                ForEach(keys, id: \.self) { key in
                    Button {
                        editing = EnvEditItem(originalKey: key, key: key,
                                              value: store.envVars[key] ?? "")
                    } label: {
                        HStack {
                            Text(key)
                                .font(.system(.body, design: .monospaced))
                                .foregroundColor(.primary)
                            Spacer()
                            Text(store.envVars[key] ?? "")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.envVars.removeValue(forKey: key)
                            store.save()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("环境变量")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    editing = EnvEditItem(originalKey: nil, key: "", value: "")
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加环境变量")
            }
        }
        .sheet(item: $editing) { item in
            EnvEditView(item: item)
        }
    }
}

private struct EnvEditView: View {
    @ObservedObject private var store = AppStore.shared
    @Environment(\.dismiss) private var dismiss
    let item: EnvEditItem
    @State private var key: String
    @State private var value: String

    init(item: EnvEditItem) {
        self.item = item
        _key = State(initialValue: item.key)
        _value = State(initialValue: item.value)
    }

    private var keyValid: Bool {
        let k = key.trimmingCharacters(in: .whitespaces)
        guard let first = k.first, first.isLetter || first == "_" else { return false }
        return k.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("变量名，如 MY_TOKEN", text: $key)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                        .font(.system(.body, design: .monospaced))
                    TextField("值", text: $value)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    if !key.isEmpty && !keyValid {
                        Text("变量名只能用字母、数字和下划线，且不能以数字开头。")
                            .foregroundColor(.orange)
                    }
                }
            }
            .navigationTitle(item.originalKey == nil ? "添加变量" : "编辑变量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let k = key.trimmingCharacters(in: .whitespaces)
                        if let original = item.originalKey, original != k {
                            store.envVars.removeValue(forKey: original)
                        }
                        store.envVars[k] = value
                        store.save()
                        dismiss()
                    }
                    .disabled(!keyValid)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Storage

private struct StorageView: View {
    @State private var workspaceBytes: Int? = nil
    @State private var screenshotCount = 0
    @State private var screenshotBytes = 0
    @State private var offloadCount = 0
    @State private var offloadBytes = 0
    @State private var inboxCount = 0
    @State private var inboxBytes = 0
    @State private var confirmCleanup: CleanupKind? = nil

    private enum CleanupKind: String, Identifiable {
        case screenshots, offloads, inbox
        var id: String { rawValue }
        var title: String {
            switch self {
            case .screenshots: return "删除全部浏览器截图？"
            case .offloads: return "删除全部卸载文件？"
            case .inbox: return "清空附件收件箱？"
            }
        }
        var message: String {
            switch self {
            case .screenshots: return "/var/nexus/browser/ 下的 .png 截图会被删除，浏览器下载的文件不受影响。"
            case .offloads: return "/var/nexus/offloads/ 下的大输出存档会被删除。旧对话里引用这些文件的结果将无法再打开全文。"
            case .inbox: return "/var/nexus/inbox/ 下你发过的附件原文件会被删除，旧对话里的附件缩略图将不再显示。"
            }
        }
    }

    var body: some View {
        List {
            Section(header: Text("占用")) {
                LabeledContent("沙盒空间总计",
                               value: workspaceBytes.map(nxBytes) ?? "统计中…")
                LabeledContent("浏览器截图",
                               value: "\(screenshotCount) 张 · \(nxBytes(screenshotBytes))")
                LabeledContent("工具卸载文件",
                               value: "\(offloadCount) 个 · \(nxBytes(offloadBytes))")
                LabeledContent("附件收件箱",
                               value: "\(inboxCount) 个 · \(nxBytes(inboxBytes))")
            }
            Section(header: Text("清理")) {
                Button(role: .destructive) {
                    confirmCleanup = .screenshots
                } label: {
                    Label("清理浏览器截图", systemImage: "photo")
                }
                .disabled(screenshotCount == 0)
                Button(role: .destructive) {
                    confirmCleanup = .offloads
                } label: {
                    Label("清理工具卸载文件", systemImage: "doc.badge.gearshape")
                }
                .disabled(offloadCount == 0)
                Button(role: .destructive) {
                    confirmCleanup = .inbox
                } label: {
                    Label("清空附件收件箱", systemImage: "tray")
                }
                .disabled(inboxCount == 0)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("存储")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("重新统计")
            }
        }
        .onAppear { refresh() }
        .confirmationDialog(confirmCleanup?.title ?? "",
                            isPresented: confirmBinding,
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let kind = confirmCleanup { cleanup(kind) }
                confirmCleanup = nil
            }
            Button("取消", role: .cancel) { confirmCleanup = nil }
        } message: {
            Text(confirmCleanup?.message ?? "")
        }
    }

    private var confirmBinding: Binding<Bool> {
        Binding(get: { confirmCleanup != nil },
                set: { if !$0 { confirmCleanup = nil } })
    }

    private func refresh() {
        let base = ISHOffload.workspaceHostURL
        Task.detached(priority: .utility) {
            let total = Self.directorySize(base)
            let shots = Self.files(in: base.appendingPathComponent("browser"),
                                   extension: "png")
            let offloads = Self.files(in: base.appendingPathComponent("offloads"),
                                      extension: nil)
            let inbox = Self.files(in: base.appendingPathComponent("inbox"),
                                   extension: nil)
            await MainActor.run {
                workspaceBytes = total
                screenshotCount = shots.count
                screenshotBytes = shots.bytes
                offloadCount = offloads.count
                offloadBytes = offloads.bytes
                inboxCount = inbox.count
                inboxBytes = inbox.bytes
            }
        }
    }

    private func cleanup(_ kind: CleanupKind) {
        let base = ISHOffload.workspaceHostURL
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            switch kind {
            case .screenshots:
                let dir = base.appendingPathComponent("browser")
                let urls = (try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: nil)) ?? []
                for url in urls where url.pathExtension.lowercased() == "png" {
                    try? fm.removeItem(at: url)
                }
            case .offloads:
                Self.removeContents(of: base.appendingPathComponent("offloads"))
            case .inbox:
                Self.removeContents(of: base.appendingPathComponent("inbox"))
            }
            await MainActor.run { refresh() }
        }
    }

    private static func removeContents(of dir: URL) {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        for url in urls { try? fm.removeItem(at: url) }
    }

    private static func files(in dir: URL,
                              extension ext: String?) -> (count: Int, bytes: Int) {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        var count = 0
        var bytes = 0
        for url in urls {
            if let ext = ext, url.pathExtension.lowercased() != ext { continue }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if values?.isDirectory == true { continue }
            count += 1
            bytes += values?.fileSize ?? 0
        }
        return (count, bytes)
    }

    private static func directorySize(_ dir: URL) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if values?.isDirectory != true {
                total += values?.fileSize ?? 0
            }
        }
        return total
    }
}

// MARK: - Backup

private struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct BackupView: View {
    @ObservedObject private var store = AppStore.shared
    @State private var exportDocument: BackupDocument? = nil
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var alertMessage: String? = nil

    var body: some View {
        List {
            Section(footer: Text("备份包含对话、服务商配置（不含 API Key）、灵魂、记忆、环境变量、外观和用量。导入旧版（Web 版）备份也可以，其中的 Key 会转存钥匙串。")) {
                Button {
                    exportDocument = BackupDocument(data: store.exportBackupData())
                    showExporter = true
                } label: {
                    Label("导出备份", systemImage: "square.and.arrow.up")
                }
                Button {
                    showImporter = true
                } label: {
                    Label("导入备份", systemImage: "square.and.arrow.down")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $showExporter,
                      document: exportDocument,
                      contentType: .json,
                      defaultFilename: "nexusai-backup.json") { result in
            switch result {
            case .success:
                alertMessage = "备份已导出。"
            case .failure(let error):
                alertMessage = "导出失败：\(error.localizedDescription)"
            }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json, .item],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .alert("备份", isPresented: alertBinding) {
            Button("好", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            alertMessage = "导入失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                try store.importBackup(data: data)
                store.save()
                alertMessage = "导入完成。服务商、对话和记忆已恢复；如备份不含 Key，请到服务商页补填。"
            } catch {
                alertMessage = "导入失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Logs

private struct LogsView: View {
    @ObservedObject private var store = AppStore.shared

    var body: some View {
        List {
            if store.logs.isEmpty {
                Text("暂无日志。")
                    .foregroundColor(.secondary)
            }
            ForEach(Array(store.logs.reversed().enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        UIPasteboard.general.string = store.logs.joined(separator: "\n")
                    } label: {
                        Label("复制全部", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        store.clearLogs()
                    } label: {
                        Label("清空日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("日志操作")
            }
        }
    }
}

// MARK: - Permissions

private struct PermissionsView: View {
    var body: some View {
        List {
            Section(footer: Text("免费签名（侧载）下，部分系统能力（健康、HomeKit、NFC 等）受签名限制，智能体调用时会如实说明，不会假装成功。")) {
                permissionRow(icon: "camera.fill", color: .gray, title: "相机",
                              detail: "拍照发给智能体查看和分析")
                permissionRow(icon: "photo.fill", color: .green, title: "照片",
                              detail: "从相册选择照片/视频发送；智能体导出图片到相册")
                permissionRow(icon: "bell.fill", color: .red, title: "通知",
                              detail: "定时任务和后台命令完成时提醒")
                permissionRow(icon: "location.fill", color: .blue, title: "位置",
                              detail: "查天气等需要当前位置时使用")
                permissionRow(icon: "mic.fill", color: .orange, title: "麦克风",
                              detail: "语音输入与录音转写")
                permissionRow(icon: "doc.fill", color: .indigo, title: "文件",
                              detail: "选择文件发给智能体；导出/导入备份")
            }
            Section {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("打开系统设置", systemImage: "gearshape")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("权限说明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func permissionRow(icon: String, color: Color,
                               title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            NXRowIcon(systemName: icon, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - About

private struct AboutView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 64, height: 64)
                        .background(Color.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 16,
                                                    style: .continuous))
                    Text("NexusAI")
                        .font(.title3.weight(.semibold))
                    Text("版本 \(appVersion)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            Section {
                Text("NexusAI 是住在你手机里的智能体：内置 Alpine Linux 沙盒，能跑命令、读写文件、操作浏览器，并把技能、灵魂和记忆保存在本机。")
                LabeledContent("沙盒空间", value: "/var/nexus")
                LabeledContent("界面", value: "原生 SwiftUI")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}
