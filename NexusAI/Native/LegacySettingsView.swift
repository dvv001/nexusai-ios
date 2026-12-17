// SettingsView.swift — NexusAI native (build 24, module C)
// Build-21 style grouped cards with colored circle icons. Every row leads
// to a working page: providers CRUD + Keychain key, token usage,
// appearance, skills (workspace/skills/*.md), soul, memory, env vars,
// storage cleanup, backup export/import, logs, permissions, about.

import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LegacySettingsView: View {
    @ObservedObject private var store = EngineStore.shared
    @State private var confirmRetryLoad = false

    var body: some View {
        List {
            if store.isReadOnlyProtected || store.storeLoadNotice != nil
                || store.lastSaveError != nil || store.truncationNotice != nil {
                Section(header: Text("数据状态")) {
                    if let notice = store.storeLoadNotice {
                        Label(notice, systemImage: store.isReadOnlyProtected
                              ? "lock.fill" : "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundColor(store.isReadOnlyProtected ? .red : .orange)
                    }
                    if store.isReadOnlyProtected {
                        Button("重新读取 store.json") { confirmRetryLoad = true }
                    }
                    if let error = store.lastSaveError, error != store.storeLoadNotice {
                        Label("保存失败：\(error)", systemImage: "xmark.octagon.fill")
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    if let notice = store.truncationNotice {
                        Label(notice, systemImage: "scissors")
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                }
            }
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
                    .disabled(store.isReadOnlyProtected)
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
                    LegacyLogsView()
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
        .onAppear { excludeInboxFromBackup() }
        .background {
            Color.clear.confirmationDialog(
                "重新读取 store.json？", isPresented: $confirmRetryLoad,
                titleVisibility: .visible) {
                Button("重新读取") {
                    if !store.retryLoadFromDisk() {
                        // Notice/lastSaveError already updated by the store.
                    }
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("只读保护期间在内存里做的改动会被磁盘上的数据覆盖。原文件不会被写入。")
            }
        }
    }

    private var appearanceBinding: Binding<String> {
        Binding(get: { store.appearance },
                set: { store.appearance = $0; store.save() })
    }

    private var todayTokens: Int {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let today = fmt.string(from: Date())
        guard let day = store.usage.first(where: { $0.day == today }) else { return 0 }
        return day.totalTokens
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

/// The attachment inbox holds user files in plaintext; keep it out
/// of iCloud/device backup (store.json is handled by EngineStore).
private func excludeInboxFromBackup() {
    let inbox = ISHOffload.workspaceHostURL
        .appendingPathComponent("inbox", isDirectory: true)
    if FileManager.default.fileExists(atPath: inbox.path) {
        EngineStore.excludeFromBackup(inbox)
    }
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
    /// Snapshot at open time for conflict detection (nil = new).
    var baseline: ProviderConfig? = nil
    var wasActive: Bool = false
}

private struct ProvidersView: View {
    @ObservedObject private var store = EngineStore.shared
    @State private var editing: ProviderDraft? = nil
    @State private var pendingDelete: ProviderConfig? = nil
    @State private var alertMessage: String? = nil

    var body: some View {
        List {
            Section(footer: Text("API Key 只保存在系统钥匙串（Keychain）里，不写入备份文件。点一行设为当前，点右侧箭头编辑，左滑删除。")) {
                if store.providers.isEmpty {
                    Text("还没有服务商，点右上角 + 添加。")
                        .foregroundColor(.secondary)
                }
                ForEach(store.providers) { provider in
                    HStack(spacing: 12) {
                        // Row body tap = switch to this provider
                        // (no-op when already active). Editing lives
                        // on the separate chevron button at right.
                        Button {
                            activate(provider)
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
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(provider.id == store.activeProviderId
                            ? "\(provider.name)，当前服务商"
                            : "设为当前服务商：\(provider.name)")
                        Button {
                            edit(provider)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                                .frame(width: 32, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("编辑服务商：\(provider.name)")
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDelete = provider
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .disabled(store.providers.count <= 1)
                        if provider.id != store.activeProviderId {
                            Button {
                                activate(provider)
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
        // Each presentation gets its own background anchor: stacking
        // sheet/dialog/alert on one view makes SwiftUI drop some.
        .background {
            Color.clear.sheet(item: $editing) { draft in
                ProviderEditView(draft: draft)
            }
        }
        .background {
            Color.clear.confirmationDialog(
                "删除服务商「\(pendingDelete?.name ?? "")」？",
                isPresented: pendingDeleteBinding, titleVisibility: .visible) {
                Button("删除服务商和它的 Key", role: .destructive) {
                    if let provider = pendingDelete { delete(provider) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("该服务商的配置和钥匙串里的 API Key 都会被删除，不能恢复。")
            }
        }
        .background {
            Color.clear.alert("服务商", isPresented: alertBinding) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private var pendingDeleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } })
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })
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

    /// Switch the active provider. Tapping the already-active row
    /// is a no-op (no save, no alert).
    private func activate(_ provider: ProviderConfig) {
        guard provider.id != store.activeProviderId else { return }
        let previousActive = store.activeProviderId
        store.activeProviderId = provider.id
        if !store.save(force: true) {
            // Refused (read-only): roll memory back so UI never
            // shows a switch that will revert on restart.
            store.activeProviderId = previousActive
            alertMessage = store.lastSaveError ?? "保存失败"
        }
    }

    private func edit(_ provider: ProviderConfig) {
        editing = ProviderDraft(
            id: provider.id, name: provider.name,
            baseURL: provider.baseURL, model: provider.model,
            kind: provider.kind, streaming: provider.streaming,
            isNew: false, baseline: provider,
            wasActive: provider.id == store.activeProviderId)
    }

    private func delete(_ provider: ProviderConfig) {
        Task {
            // Persist first, then delete the key; failures surface
            // instead of silently leaving config/key inconsistent.
            if !(await store.deleteProvider(id: provider.id)) {
                alertMessage = store.lastSaveError ?? "删除失败"
            }
        }
    }
}

private struct ProviderEditView: View {
    @ObservedObject private var store = EngineStore.shared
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
    @State private var keyDirty = false
    @State private var keyLoadError: String? = nil
    @State private var errorMessage: String? = nil
    @State private var isSaving = false
    /// Config as it was when the editor opened, to detect the
    /// provider being changed/deleted underneath the snapshot.
    private let baseline: ProviderConfig?

    init(draft: ProviderDraft) {
        self.draft = draft
        _name = State(initialValue: draft.name)
        _baseURL = State(initialValue: draft.baseURL)
        _model = State(initialValue: draft.model)
        _kind = State(initialValue: draft.kind)
        _streaming = State(initialValue: draft.streaming)
        // Distinguish "no key stored" from "keychain read failed":
        // the latter must never be treated as an empty field that
        // deletes the real key on save.
        switch EngineKeychain.getResult(providerId: draft.id) {
        case .success(let key):
            _apiKey = State(initialValue: key ?? "")
            _keyLoadError = State(initialValue: nil)
        case .failure(let error):
            _apiKey = State(initialValue: "")
            _keyLoadError = State(initialValue: error.localizedDescription)
        }
        // Toggle must reflect reality: on when new, or when this is
        // already the active provider.
        _makeActive = State(initialValue: draft.isNew || draft.wasActive)
        baseline = draft.baseline
    }

    private var isAlreadyActive: Bool {
        !draft.isNew && store.activeProviderId == draft.id
    }

    private var isValid: Bool {
        // Length caps mirror EngineStore normalization, so a save is
        // never silently clipped on disk behind the editor's back.
        let n = name.trimmingCharacters(in: .whitespaces)
        let u = baseURL.trimmingCharacters(in: .whitespaces)
        let m = model.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && n.count <= 200
            && !u.isEmpty && u.count <= 2000
            && !m.isEmpty && m.count <= 500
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
                        .disabled(isAlreadyActive)
                    if isAlreadyActive {
                        Text("这已经是当前服务商；要切换请在列表里点另一个服务商。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
                Section(header: Text("API Key"),
                        footer: Text(keyFooter)) {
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
                    .onChange(of: apiKey) { _ in keyDirty = true }
                    if let keyLoadError = keyLoadError {
                        Label("读取已存 Key 失败：\(keyLoadError)。"
                              + "不修改输入框直接保存不会动原 Key；"
                              + "输入新 Key 保存会覆盖它。",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                }
            }
            .navigationTitle(draft.isNew ? "添加服务商" : "编辑服务商")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存") { save() }
                        .disabled(!isValid || isSaving)
                }
            }
            .background {
                Color.clear.alert("保存失败", isPresented: errorBinding) {
                    Button("好", role: .cancel) { errorMessage = nil }
                } message: {
                    Text(errorMessage ?? "")
                }
            }
        }
    }

    private var keyFooter: String {
        "Key 只存系统钥匙串，不进备份。清空输入框并保存 = 删除已存的 Key。"
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private func save() {
        // Snapshot conflict: provider changed/deleted while editing.
        if !draft.isNew {
            let current = store.providers.first { $0.id == draft.id }
            guard current != nil, current == baseline else {
                errorMessage = "这个服务商在编辑期间已被修改或删除，"
                    + "为避免覆盖新数据，未保存。请关闭后重新打开。"
                return
            }
        }
        let config = ProviderConfig(
            id: draft.id,
            name: name.trimmingCharacters(in: .whitespaces),
            baseURL: baseURL.trimmingCharacters(in: .whitespaces),
            model: model.trimmingCharacters(in: .whitespaces),
            kind: kind,
            streaming: streaming)
        if draft.isNew,
           !store.providers.contains(where: { $0.id == draft.id }),
           store.providers.count >= EngineStore.maxProviders {
            errorMessage = "服务商已达上限（\(EngineStore.maxProviders) 个），未添加。"
            return
        }
        let previousProviders = store.providers
        let previousActive = store.activeProviderId
        if let index = store.providers.firstIndex(where: { $0.id == draft.id }) {
            store.providers[index] = config
        } else {
            store.providers.append(config)
        }
        if makeActive || store.activeProviderId.isEmpty {
            store.activeProviderId = draft.id
        }

        // Transaction: persist config first, then Keychain. Any
        // failure rolls memory back, reports, and keeps the editor
        // open instead of dismissing as if it saved.
        isSaving = true
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldTouchKey = keyDirty || keyLoadError == nil
        let expectedProviders = store.providers
        let expectedActive = store.activeProviderId
        Task {
            guard await store.saveAsync() else {
                if store.providers == expectedProviders,
                   store.activeProviderId == expectedActive {
                    store.providers = previousProviders
                    store.activeProviderId = previousActive
                }
                isSaving = false
                errorMessage = store.lastSaveError ?? "落盘失败，未保存"
                return
            }
            // The provider may have been deleted/replaced (import)
            // while the save was in flight; writing its key then
            // would create an orphan secret for a gone provider.
            guard store.providers.contains(where: { $0.id == draft.id }) else {
                isSaving = false
                errorMessage = "这个服务商在保存期间已被删除，未写入 Key。请关闭后重新打开。"
                return
            }
            if shouldTouchKey {
                let result: Result<Void, EngineKeychain.KeychainError>
                if key.isEmpty {
                    result = EngineKeychain.deleteResult(providerId: draft.id)
                } else {
                    result = EngineKeychain.setResult(key: key, providerId: draft.id)
                }
                if case .failure(let error) = result {
                    var rollbackNote = "已回滚配置"
                    if store.providers == expectedProviders,
                       store.activeProviderId == expectedActive {
                        store.providers = previousProviders
                        store.activeProviderId = previousActive
                        if !(await store.saveAsync()) {
                            rollbackNote = "回滚落盘也失败，重启后以磁盘为准"
                        }
                    } else {
                        rollbackNote = "期间配置又有改动，未覆盖新改动"
                    }
                    isSaving = false
                    errorMessage = "Key 保存失败，\(rollbackNote)：\(error.localizedDescription)"
                    return
                }
            }
            isSaving = false
            dismiss()
        }
    }
}

// MARK: - Usage

private struct UsageView: View {
    @ObservedObject private var store = EngineStore.shared

    var body: some View {
        List {
            Section(header: Text("总计")) {
                LabeledContent("输入 Tokens", value: nxTokens(totalPrompt))
                LabeledContent("输出 Tokens", value: nxTokens(totalCompletion))
                LabeledContent("合计", value: nxTokens(UsageDay.saturatingAdd(totalPrompt, totalCompletion)))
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

    private var totalPrompt: Int {
        store.usage.reduce(0) { UsageDay.saturatingAdd($0, $1.promptTokens) }
    }
    private var totalCompletion: Int {
        store.usage.reduce(0) { UsageDay.saturatingAdd($0, $1.completionTokens) }
    }
    private var sortedDays: [UsageDay] { store.usage.sorted { $0.day > $1.day } }
    private var byModel: [(String, Int)] {
        var totals: [String: Int] = [:]
        for day in store.usage {
            for (model, count) in day.byModel {
                totals[model] = UsageDay.saturatingAdd(totals[model] ?? 0, count)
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
    @State private var pendingDelete: SkillFile? = nil
    @State private var alertMessage: String? = nil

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
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDelete = skill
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
        .background {
            Color.clear.sheet(item: $editing) { skill in
                SkillEditView(skill: skill) { reload() }
            }
        }
        .background {
            Color.clear.sheet(isPresented: $creating) {
                SkillEditView(skill: nil) { reload() }
            }
        }
        .background {
            Color.clear.confirmationDialog(
                "删除技能「\(pendingDelete?.name ?? "")」？",
                isPresented: pendingDeleteBinding, titleVisibility: .visible) {
                Button("删除技能文件", role: .destructive) {
                    if let skill = pendingDelete {
                        do {
                            try FileManager.default.removeItem(at: skill.url)
                        } catch {
                            alertMessage = "删除失败：\(error.localizedDescription)"
                        }
                        reload()
                    }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("/var/nexus/skills/\(pendingDelete?.name ?? "").md 会被删除，不能恢复。")
            }
        }
        .background {
            Color.clear.alert("技能", isPresented: alertBinding) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private var pendingDeleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } })
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })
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
    /// File content when the editor opened; if it changed on disk
    /// meanwhile, saving would silently overwrite the newer version.
    private let baselineContent: String?
    private let loadFailed: Bool

    init(skill: SkillFile?, onSaved: @escaping () -> Void) {
        self.skill = skill
        self.onSaved = onSaved
        _name = State(initialValue: skill?.name ?? "")
        if let skill = skill {
            // Never load an unbounded file into the editor (the
            // agent can write arbitrarily large skill files).
            let fileSize = (try? skill.url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if fileSize <= 2 * 1024 * 1024,
               let existing = try? String(contentsOf: skill.url, encoding: .utf8) {
                _content = State(initialValue: existing)
                baselineContent = existing
                loadFailed = false
            } else {
                // Never substitute the template for an unreadable
                // file — saving would destroy the original.
                _content = State(initialValue: "")
                baselineContent = nil
                loadFailed = true
            }
        } else {
            _content = State(initialValue:
                "# 技能名称\n\n写下这个技能的用途和步骤，智能体会照着做。\n")
            baselineContent = nil
            loadFailed = false
        }
    }

    private var cleanName: String {
        var value = name.trimmingCharacters(in: .whitespaces)
        if value.lowercased().hasSuffix(".md") {
            value = String(value.dropLast(3))
        }
        return value
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
    }

    private var nameIsValid: Bool {
        // Leading dot would create a hidden file the list skips.
        !cleanName.isEmpty && !cleanName.hasPrefix(".")
            && cleanName.count <= 100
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
                if loadFailed {
                    Label("原技能文件读不了，已禁止保存，避免覆盖原文件。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                TextEditor(text: $content)
                    .font(.system(.body, design: .monospaced))
                    .padding(8)
                    .disabled(loadFailed)
            }
            .navigationTitle(skill?.name ?? "新建技能")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!nameIsValid || loadFailed)
                }
            }
            .background {
                Color.clear.alert("保存失败", isPresented: errorBinding) {
                    Button("好", role: .cancel) { errorMessage = nil }
                } message: {
                    Text(errorMessage ?? "")
                }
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
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
        } catch {
            errorMessage = "创建技能目录失败：\(error.localizedDescription)"
            return
        }
        let url: URL
        if let skill = skill {
            // Conflict: file changed (or vanished) while editing.
            let current = try? String(contentsOf: skill.url, encoding: .utf8)
            guard current == baselineContent else {
                errorMessage = "技能文件在编辑期间已被修改或删除，"
                    + "为避免覆盖新内容，未保存。请关闭后重新打开。"
                return
            }
            url = skill.url
        } else {
            url = dir.appendingPathComponent(cleanName + ".md")
            // New skill must never silently overwrite an existing one.
            guard !FileManager.default.fileExists(atPath: url.path) else {
                errorMessage = "技能「\(cleanName)」已存在，未覆盖。换个名字，"
                    + "或从列表打开它编辑。"
                return
            }
        }
        // Same ceiling as the load path: a huge paste must not
        // create a skill file the editor itself refuses to reopen.
        guard content.utf8.count <= 2 * 1024 * 1024 else {
            errorMessage = "技能内容超过 2 MB，未保存。"
            return
        }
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
    @ObservedObject private var store = EngineStore.shared
    @State private var text: String = ""
    @State private var baseline: String = ""
    @State private var loaded = false
    @State private var savedFlash = false
    @State private var saveError: String? = nil
    @State private var confirmOverwrite = false

    var body: some View {
        VStack(spacing: 0) {
            Text("灵魂是智能体的长期人设与行为准则，每次开聊都会带上。写清楚它是谁、怎么说话、什么不能做。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            TextEditor(text: $text)
                .padding(.horizontal, 8)
                .onChange(of: text) { _ in
                    // Any edit after a save clears the "saved" flash.
                    if savedFlash { savedFlash = false }
                }
            HStack {
                Text("\(text.count) 字")
                    .font(.caption)
                    .foregroundColor(text.count > 4000 ? .orange : .secondary)
                if text.count > 4000 {
                    Text("超过 4000 字，落盘时会被截断")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                Spacer()
                if let saveError = saveError {
                    Label(saveError, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundColor(.red)
                        .lineLimit(2)
                } else if savedFlash {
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
                Button("保存") { saveTapped() }
            }
        }
        .onAppear {
            if !loaded {
                text = store.soul
                baseline = store.soul
                loaded = true
            }
        }
        .background {
            Color.clear.confirmationDialog(
                "灵魂已被别处修改", isPresented: $confirmOverwrite,
                titleVisibility: .visible) {
                Button("用我的版本覆盖", role: .destructive) { performSave() }
                Button("放弃我的修改，载入新版本") {
                    text = store.soul
                    baseline = store.soul
                    savedFlash = false
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("你打开编辑页之后，灵魂内容在别处变过。直接保存会覆盖新版本。")
            }
        }
    }

    private func saveTapped() {
        // Snapshot conflict: soul changed elsewhere while editing.
        if store.soul != baseline && store.soul != text {
            confirmOverwrite = true
            return
        }
        performSave()
    }

    private func performSave() {
        let savedText = text
        store.soul = savedText
        Task {
            if await store.saveAsync() {
                baseline = savedText
                saveError = nil
                // Edits made while saving are not saved yet.
                savedFlash = (text == savedText)
            } else {
                savedFlash = false
                saveError = store.lastSaveError ?? "保存失败"
                // Roll the unsaved text out of live memory (unless
                // something newer landed meanwhile), so a later
                // unrelated save cannot persist a rejected edit.
                if store.soul == savedText {
                    store.soul = baseline
                }
            }
        }
    }
}

// MARK: - Memory

/// Identity is the memory text plus its occurrence among duplicates,
/// not the list offset: offsets shift when another memory is added
/// or removed while an editor is open, which used to make the editor
/// overwrite whichever memory landed on the old index.
private struct MemoryEditItem: Identifiable {
    let id = UUID()
    var originalText: String?   // nil = new
    var occurrence: Int         // nth copy of originalText (0-based)
    var text: String
}

private struct MemoryRow: Identifiable {
    var id: String { "\(occurrence)\u{1}\(text)" }
    var index: Int
    var occurrence: Int
    var text: String
}

private struct MemoryView: View {
    @ObservedObject private var store = EngineStore.shared
    @State private var editing: MemoryEditItem? = nil
    @State private var pendingDelete: MemoryRow? = nil
    @State private var alertMessage: String? = nil

    private var rows: [MemoryRow] {
        var seen: [String: Int] = [:]
        return store.memories.enumerated().map { index, text in
            let occurrence = seen[text, default: 0]
            seen[text] = occurrence + 1
            return MemoryRow(index: index, occurrence: occurrence, text: text)
        }
    }

    var body: some View {
        List {
            Section(footer: Text("记忆会带进每次对话。智能体也能用 memory_write 自己记。")) {
                if store.memories.isEmpty {
                    Text("暂无记忆。点右上角添加，或在对话里让智能体记住。")
                        .foregroundColor(.secondary)
                }
                ForEach(rows) { row in
                    Button {
                        editing = MemoryEditItem(originalText: row.text,
                                                 occurrence: row.occurrence,
                                                 text: row.text)
                    } label: {
                        HStack(spacing: 12) {
                            NXRowIcon(systemName: "brain.head.profile", color: .orange)
                            Text(row.text)
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDelete = row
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
                    editing = MemoryEditItem(originalText: nil, occurrence: 0, text: "")
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加记忆")
            }
        }
        .background {
            Color.clear.sheet(item: $editing) { item in
                MemoryEditView(item: item)
            }
        }
        .background {
            Color.clear.confirmationDialog(
                "删除这条记忆？", isPresented: pendingDeleteBinding,
                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let row = pendingDelete { delete(row) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text(pendingDelete?.text ?? "")
            }
        }
        .background {
            Color.clear.alert("记忆", isPresented: alertBinding) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private var pendingDeleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } })
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })
    }

    /// Delete by stable identity (text + occurrence), re-resolved at
    /// delete time so a shifted list cannot delete the wrong memory.
    private func delete(_ row: MemoryRow) {
        var seen = 0
        for index in store.memories.indices where store.memories[index] == row.text {
            if seen == row.occurrence {
                let previous = store.memories
                store.memories.remove(at: index)
                if !store.save(force: true) {
                    store.memories = previous
                    alertMessage = store.lastSaveError ?? "保存失败"
                }
                return
            }
            seen += 1
        }
        alertMessage = "这条记忆已经不存在了，未删除其他记忆。"
    }
}

private struct MemoryEditView: View {
    @ObservedObject private var store = EngineStore.shared
    @Environment(\.dismiss) private var dismiss
    let item: MemoryEditItem
    @State private var text: String
    @State private var errorMessage: String? = nil

    init(item: MemoryEditItem) {
        self.item = item
        _text = State(initialValue: item.text)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .padding(8)
                if text.count > 500 {
                    Text("超过 500 字，落盘时会被截断（当前 \(text.count) 字）")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .padding(.bottom, 8)
                } else if item.originalText == nil,
                          store.memories.count >= 100 {
                    Text("记忆已达 100 条上限，新增的落盘时可能挤掉最旧的")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle(item.originalText == nil ? "添加记忆" : "编辑记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") { save() }
                            .disabled(text.trimmingCharacters(
                                in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .background {
                    Color.clear.alert("保存失败", isPresented: errorBinding) {
                        Button("好", role: .cancel) { errorMessage = nil }
                    } message: {
                        Text(errorMessage ?? "")
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private func save() {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let previousMemories = store.memories
        if let original = item.originalText {
            // Re-resolve the stable identity; if it vanished while
            // editing, append as new instead of overwriting whatever
            // now sits at the old offset.
            var seen = 0
            var resolved: Int? = nil
            for index in store.memories.indices where store.memories[index] == original {
                if seen == item.occurrence { resolved = index; break }
                seen += 1
            }
            if let index = resolved {
                store.memories[index] = value
            } else {
                store.memories.append(value)
            }
        } else {
            store.memories.append(value)
        }
        if store.save(force: true) {
            dismiss()
        } else {
            // Refused save must not leave the edit in live memory:
            // cancelling the sheet would otherwise keep it, and a
            // later save would persist a cancelled change.
            store.memories = previousMemories
            errorMessage = store.lastSaveError ?? "保存失败"
        }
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
    @ObservedObject private var store = EngineStore.shared
    @State private var editing: EnvEditItem? = nil
    @State private var pendingDeleteKey: String? = nil
    @State private var alertMessage: String? = nil

    private var keys: [String] { store.envVars.keys.sorted() }

    var body: some View {
        List {
            Section(footer: Text("环境变量会注入智能体的 shell 和原生终端。注意：这里存的是明文，不要放密码类秘密；备份文件里也是明文。")) {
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
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDeleteKey = key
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
        .background {
            Color.clear.sheet(item: $editing) { item in
                EnvEditView(item: item)
            }
        }
        .background {
            Color.clear.confirmationDialog(
                "删除环境变量 \(pendingDeleteKey ?? "")？",
                isPresented: pendingDeleteBinding, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let key = pendingDeleteKey {
                        let previousEnv = store.envVars
                        store.envVars.removeValue(forKey: key)
                        if !store.save(force: true) {
                            store.envVars = previousEnv
                            alertMessage = store.lastSaveError ?? "保存失败"
                        }
                    }
                    pendingDeleteKey = nil
                }
                Button("取消", role: .cancel) { pendingDeleteKey = nil }
            } message: {
                Text("智能体的 shell 将不再注入这个变量。")
            }
        }
        .background {
            Color.clear.alert("环境变量", isPresented: alertBinding) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private var pendingDeleteBinding: Binding<Bool> {
        Binding(get: { pendingDeleteKey != nil },
                set: { if !$0 { pendingDeleteKey = nil } })
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })
    }
}

private struct EnvEditView: View {
    @ObservedObject private var store = EngineStore.shared
    @Environment(\.dismiss) private var dismiss
    let item: EnvEditItem
    @State private var key: String
    @State private var value: String
    @State private var errorMessage: String? = nil

    init(item: EnvEditItem) {
        self.item = item
        _key = State(initialValue: item.key)
        _value = State(initialValue: item.value)
    }

    private var keyValid: Bool {
        // ASCII only, matching EngineStore.isValidEnvName: a name the
        // store would drop on persist must not pass the editor.
        let k = key.trimmingCharacters(in: .whitespaces)
        guard k.count <= 128, let first = k.first,
              first == "_" || (first.isASCII && first.isLetter)
        else { return false }
        return k.allSatisfy {
            $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber))
        }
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
                        Text("变量名只能用字母、数字和下划线，且不能以数字开头，最长 128 字。")
                            .foregroundColor(.orange)
                    } else if value.count > 8192 {
                        Text("值超过 8192 字，落盘时会被截断。")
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
                    Button("保存") { save() }
                        .disabled(!keyValid)
                }
            }
            .background {
                Color.clear.alert("保存失败", isPresented: errorBinding) {
                    Button("好", role: .cancel) { errorMessage = nil }
                } message: {
                    Text(errorMessage ?? "")
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private func save() {
        let k = key.trimmingCharacters(in: .whitespaces)
        // Baseline conflict: the variable changed/was deleted
        // while editing; do not silently overwrite the new value.
        if let original = item.originalKey,
           store.envVars[original] != item.value {
            errorMessage = "变量 \(original) 在编辑期间已被修改或删除，"
                + "为避免覆盖新值，未保存。请关闭后重新打开。"
            return
        }
        if item.originalKey == nil, store.envVars.count >= 100 {
            errorMessage = "环境变量已达上限（100 个），未添加。"
            return
        }
        // Renaming onto an existing variable must not silently
        // overwrite it; same for adding a duplicate name.
        if k != item.originalKey, store.envVars[k] != nil {
            errorMessage = "变量 \(k) 已存在，未覆盖。换个名字，或先删除已有的。"
            return
        }
        let previousEnv = store.envVars
        if let original = item.originalKey, original != k {
            store.envVars.removeValue(forKey: original)
        }
        store.envVars[k] = value
        if store.save(force: true) {
            dismiss()
        } else {
            store.envVars = previousEnv
            errorMessage = store.lastSaveError ?? "保存失败"
        }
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
    @State private var cleanupMessage: String? = nil
    @State private var refreshGeneration = 0

    /// One predicate per kind, shared by counting AND deleting, so
    /// the numbers shown are exactly what cleanup will remove.
    /// Only top-level regular files match: subdirectories (and their
    /// contents) are never counted and never deleted.
    nonisolated private enum CleanupKind: String, Identifiable {
        case screenshots, offloads, inbox
        var id: String { rawValue }
        var directoryName: String {
            switch self {
            case .screenshots: return "browser"
            case .offloads: return "offloads"
            case .inbox: return "inbox"
            }
        }
        var title: String {
            switch self {
            case .screenshots: return "删除全部浏览器截图？"
            case .offloads: return "删除全部卸载文件？"
            case .inbox: return "清空附件收件箱？"
            }
        }
        var message: String {
            switch self {
            case .screenshots:
                return "只删除 /var/nexus/browser/ 顶层 screenshot_*.png 截图；"
                    + "浏览器下载的其他文件和子文件夹不受影响。"
            case .offloads:
                return "只删除 /var/nexus/offloads/ 顶层文件，子文件夹不动。"
                    + "旧对话里引用这些文件的结果将无法再打开全文。"
            case .inbox:
                return "只删除 /var/nexus/inbox/ 顶层附件文件，子文件夹不动。"
                    + "旧对话里的附件缩略图将不再显示，"
                    + "输入框里还没发送的附件也会失效。"
            }
        }
        func matches(_ url: URL) -> Bool {
            switch self {
            case .screenshots:
                // Browser screenshots are named screenshot_<ms>.png;
                // any other .png in browser/ is a user download.
                return url.lastPathComponent.hasPrefix("screenshot_")
                    && url.pathExtension.lowercased() == "png"
            case .offloads, .inbox:
                return true
            }
        }
    }

    var body: some View {
        List {
            Section(header: Text("占用")) {
                LabeledContent("沙盒空间总计",
                               value: workspaceBytes.map(nxBytes) ?? "统计中…")
                LabeledContent("浏览器截图 (screenshot_*.png)",
                               value: "\(screenshotCount) 张 · \(nxBytes(screenshotBytes))")
                LabeledContent("工具卸载文件",
                               value: "\(offloadCount) 个 · \(nxBytes(offloadBytes))")
                LabeledContent("附件收件箱",
                               value: "\(inboxCount) 个 · \(nxBytes(inboxBytes))")
                if let cleanupMessage = cleanupMessage {
                    Text(cleanupMessage)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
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
        .background {
            Color.clear.confirmationDialog(
                confirmCleanup?.title ?? "", isPresented: confirmBinding,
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
    }

    private var confirmBinding: Binding<Bool> {
        Binding(get: { confirmCleanup != nil },
                set: { if !$0 { confirmCleanup = nil } })
    }

    private func refresh() {
        refreshGeneration += 1
        let generation = refreshGeneration
        let base = ISHOffload.workspaceHostURL
        Task.detached(priority: .utility) {
            excludeInboxFromBackup()
            let total = Self.directorySize(base)
            let shots = Self.matchingFiles(in: base, kind: .screenshots)
            let offloads = Self.matchingFiles(in: base, kind: .offloads)
            let inbox = Self.matchingFiles(in: base, kind: .inbox)
            await MainActor.run {
                // Drop stale results if a newer refresh started.
                guard generation == refreshGeneration else { return }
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
            // Same listing/predicate as counting: top-level regular
            // files only, no recursion into subdirectories.
            let targets = Self.matchingURLs(in: base, kind: kind)
            var deleted = 0
            var failed = 0
            for url in targets {
                do {
                    try FileManager.default.removeItem(at: url)
                    deleted += 1
                } catch {
                    failed += 1
                }
            }
            await MainActor.run {
                cleanupMessage = failed == 0
                    ? "已删除 \(deleted) 个文件。"
                    : "已删除 \(deleted) 个文件，\(failed) 个删除失败。"
                refresh()
            }
        }
    }

    /// Top-level regular files in the kind's directory that match
    /// its predicate. Hidden files and directories never match.
    nonisolated private static func matchingURLs(
        in base: URL, kind: CleanupKind
    ) -> [URL] {
        let dir = base.appendingPathComponent(kind.directoryName, isDirectory: true)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        return urls.filter { url in
            guard kind.matches(url) else { return false }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory != true
        }
    }

    nonisolated private static func matchingFiles(
        in base: URL, kind: CleanupKind
    ) -> (count: Int, bytes: Int) {
        var bytes = 0
        let urls = matchingURLs(in: base, kind: kind)
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            bytes += values?.fileSize ?? 0
        }
        return (urls.count, bytes)
    }

    nonisolated private static func directorySize(_ dir: URL) -> Int {
        let fm = FileManager.default
        // Total includes hidden files (caches etc.); only the
        // cleanup predicates skip them.
        guard let enumerator = fm.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: []) else { return 0 }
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
    @ObservedObject private var store = EngineStore.shared
    @State private var exportDocument: BackupDocument? = nil
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var showExportWarning = false
    @State private var pendingImport: EngineStore.PreparedImport? = nil
    @State private var isWorking = false
    @State private var alertMessage: String? = nil
    @State private var orphanKeyCount: Int? = nil
    @State private var orphanKeyError: String? = nil
    @State private var confirmOrphanCleanup = false

    var body: some View {
        List {
            statusSection
            backupSection
            keychainSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshOrphanCount() }
        // Every presentation on its own background anchor (build 26):
        // exporter + importer + dialogs + alert + sheet stacked on
        // the List made SwiftUI silently drop some of them.
        .background {
            Color.clear.fileExporter(
                isPresented: $showExporter,
                document: exportDocument,
                contentType: .json,
                defaultFilename: "nexusai-backup.json") { result in
                switch result {
                case .success:
                    alertMessage = "备份已导出。提醒：不含 API Key 和附件文件，"
                        + "环境变量与对话是明文，请妥善保管。"
                case .failure(let error):
                    alertMessage = "导出失败：\(error.localizedDescription)"
                }
            }
        }
        .background {
            Color.clear.fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json, .item],
                allowsMultipleSelection: false) { result in
                handleImport(result)
            }
        }
        .background {
            Color.clear.confirmationDialog(
                "导出备份？", isPresented: $showExportWarning,
                titleVisibility: .visible) {
                Button("继续导出") { startExport() }
                Button("取消", role: .cancel) { }
            } message: {
                Text("备份包含对话、服务商配置、灵魂、记忆、环境变量和用量。\n"
                     + "· 不含 API Key（只在钥匙串）\n"
                     + "· 不含附件文件本身（只有引用，恢复后附件可能打不开）\n"
                     + "· 环境变量和对话是明文，拿到文件的人能直接看到")
            }
        }
        .background {
            Color.clear.sheet(item: $pendingImport) { prepared in
                ImportConfirmView(
                    preview: prepared.preview,
                    isWorking: isWorking,
                    onCancel: { pendingImport = nil },
                    onConfirm: { confirmImport(prepared) })
            }
        }
        .background {
            Color.clear.confirmationDialog(
                "清除钥匙串残留？", isPresented: $confirmOrphanCleanup,
                titleVisibility: .visible) {
                Button("清除 \(orphanKeyCount ?? 0) 个残留 Key", role: .destructive) {
                    cleanOrphanKeys()
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("这些 Key 对应的服务商已经不存在（删除/导入时钥匙串操作失败留下的）。"
                     + "清除不影响现有服务商的 Key。")
            }
        }
        .background {
            Color.clear.alert("备份", isPresented: alertBinding) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if store.isReadOnlyProtected || store.lastSaveError != nil
            || store.truncationNotice != nil {
            Section(header: Text("数据状态")) {
                if let notice = store.storeLoadNotice {
                    Label(notice, systemImage: "lock.fill")
                        .font(.footnote)
                        .foregroundColor(.red)
                }
                if let error = store.lastSaveError, error != store.storeLoadNotice {
                    Label("保存失败：\(error)", systemImage: "xmark.octagon.fill")
                        .font(.footnote)
                        .foregroundColor(.red)
                }
                if let notice = store.truncationNotice {
                    Label(notice, systemImage: "scissors")
                        .font(.footnote)
                        .foregroundColor(.orange)
                }
            }
        }
    }

    private var backupSection: some View {
        Section(footer: Text("备份包含对话、服务商配置（不含 API Key）、灵魂、记忆、环境变量、外观和用量；不含附件文件本身。环境变量与对话在备份里是明文。导入前会先预览计数并请你确认；导入旧版（Web 版）备份也可以，其中的 Key 会转存钥匙串。")) {
            Button {
                showExportWarning = true
            } label: {
                Label(isWorking ? "处理中…" : "导出备份",
                      systemImage: "square.and.arrow.up")
            }
            .disabled(isWorking)
            Button {
                showImporter = true
            } label: {
                Label("导入备份", systemImage: "square.and.arrow.down")
            }
            .disabled(isWorking || store.isReadOnlyProtected)
            if store.isReadOnlyProtected {
                Text("只读保护中，不能导入。先在设置主页重新读取 store.json。")
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        }
    }

    private var keychainSection: some View {
        Section(header: Text("钥匙串"),
                footer: Text("残留 Key 是服务商已删除、但钥匙串删除失败时留下的。清理只删无主 Key。")) {
            HStack {
                Label("残留 Key", systemImage: "key.fill")
                Spacer()
                Text(orphanKeyError ?? orphanKeyCount.map { "\($0) 个" } ?? "统计中…")
                    .foregroundColor(.secondary)
            }
            Button(role: .destructive) {
                confirmOrphanCleanup = true
            } label: {
                Label("清除钥匙串残留", systemImage: "trash")
            }
            .disabled(isWorking || (orphanKeyCount ?? 0) == 0)
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })
    }

    private func refreshOrphanCount() {
        switch EngineKeychain.allAccountIdsResult() {
        case .success(let ids):
            let keeping = Set(store.providers.map { $0.id })
            orphanKeyCount = ids.filter { !keeping.contains($0) }.count
            orphanKeyError = nil
        case .failure(let error):
            orphanKeyCount = nil
            orphanKeyError = "读取失败"
            alertMessage = "读取钥匙串失败：\(error.localizedDescription)"
        }
    }

    private func cleanOrphanKeys() {
        let keeping = Set(store.providers.map { $0.id })
        let result = EngineKeychain.deleteOrphans(keeping: keeping)
        refreshOrphanCount()
        if result.failures.isEmpty {
            alertMessage = "已清除 \(result.deleted.count) 个残留 Key。"
        } else {
            alertMessage = "已清除 \(result.deleted.count) 个，"
                + "\(result.failures.count) 个失败：\(result.failures.joined(separator: "；"))"
        }
    }

    private func startExport() {
        isWorking = true
        Task {
            do {
                // Encoding off the main thread; failure is reported,
                // never presented as a successful empty export.
                let data = try await store.exportBackupDataAsync()
                exportDocument = BackupDocument(data: data)
                showExporter = true
            } catch {
                alertMessage = "导出失败：\(error.localizedDescription)"
            }
            isWorking = false
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            alertMessage = "导入失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            isWorking = true
            Task {
                do {
                    // Size checked before reading; read + parse off
                    // the main thread; nothing applied yet.
                    let data = try await Self.readImportFile(url)
                    pendingImport = try await store.previewImport(data: data)
                } catch {
                    alertMessage = "导入失败：\(error.localizedDescription)"
                }
                isWorking = false
            }
        }
    }

    private func confirmImport(_ prepared: EngineStore.PreparedImport) {
        isWorking = true
        Task {
            let message: String
            do {
                try await store.applyPreparedImport(prepared)
                refreshOrphanCount()
                message = "导入完成。服务商、对话和记忆已恢复；"
                    + "附件文件不在备份里，旧附件可能打不开；"
                    + "如备份不含 Key，请到服务商页补填。"
            } catch {
                message = "导入失败：\(error.localizedDescription)"
            }
            pendingImport = nil
            isWorking = false
            // Present the alert after the sheet dismissal settles,
            // or SwiftUI may drop it.
            try? await Task.sleep(nanoseconds: 400_000_000)
            alertMessage = message
        }
    }

    /// Read an import file off the main thread, refusing oversized
    /// files from their metadata before loading them into memory.
    nonisolated private static func readImportFile(_ url: URL) async throws -> Data {
        return try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > EngineStore.maxImportBytes {
                throw EngineStore.BackupError.tooLarge
            }
            let data = try Data(contentsOf: url)
            guard data.count <= EngineStore.maxImportBytes else {
                throw EngineStore.BackupError.tooLarge
            }
            return data
        }.value
    }
}

/// Import preview + explicit confirmation. Nothing has been applied
/// or deleted when this is shown; cancelling drops the prepared
/// import (including any legacy keys it carries) untouched.
private struct ImportConfirmView: View {
    let preview: EngineStore.ImportPreview
    var isWorking: Bool
    var onCancel: () -> Void
    var onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("将要导入")) {
                    ForEach(Array(preview.summaryLines.enumerated()),
                            id: \.offset) { _, line in
                        Text(line)
                            .font(.subheadline)
                    }
                }
                Section(footer: Text("确认后会先落盘、再改钥匙串；任一步失败都会回滚并报错。当前数据中被覆盖的部分不能恢复，建议先导出一份现有备份。")) {
                    Button(role: .destructive) {
                        onConfirm()
                    } label: {
                        Label(isWorking ? "导入中…" : "确认导入并覆盖",
                              systemImage: "square.and.arrow.down")
                    }
                    .disabled(isWorking)
                    Button("取消，不导入") { onCancel() }
                        .disabled(isWorking)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("确认导入")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isWorking)
    }
}

// MARK: - Logs

private struct LegacyLogsView: View {
    @ObservedObject private var store = EngineStore.shared
    @State private var confirmClear = false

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
        .background {
            Color.clear.confirmationDialog(
                "清空全部日志？", isPresented: $confirmClear,
                titleVisibility: .visible) {
                Button("清空", role: .destructive) { store.clearLogs() }
                Button("取消", role: .cancel) { }
            } message: {
                Text("共 \(store.logs.count) 条，清空后不能恢复。")
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        UIPasteboard.general.string = store.logs.joined(separator: "\n")
                    } label: {
                        Label("复制全部", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        confirmClear = true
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
                permissionRow(icon: "calendar", color: .red, title: "日历与提醒事项",
                              detail: "智能体通过 apple-calendar / apple-reminders 读写日程")
                permissionRow(icon: "person.crop.circle.fill", color: .gray,
                              title: "通讯录",
                              detail: "智能体通过 apple-contacts 查找联系人")
                permissionRow(icon: "waveform", color: .purple, title: "语音识别",
                              detail: "智能体通过 apple-listen 把语音转成文字")
                permissionRow(icon: "music.note", color: .pink, title: "媒体库",
                              detail: "智能体通过 apple-music 查看和控制播放")
                permissionRow(icon: "antenna.radiowaves.left.and.right",
                              color: .blue, title: "蓝牙",
                              detail: "智能体通过 apple-bluetooth 查看附近设备")
                permissionRow(icon: "wifi", color: .teal, title: "本地网络",
                              detail: "智能体连接局域网内的设备和文件服务")
                permissionRow(icon: "heart.fill", color: .red,
                              title: "健康 / HomeKit / NFC",
                              detail: "免费签名可能不可用，调用时会如实说明")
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
