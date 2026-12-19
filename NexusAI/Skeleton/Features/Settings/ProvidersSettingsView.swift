import SwiftUI
import UniformTypeIdentifiers

struct ProvidersSettingsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        List {
            ForEach(store.providers) { preset in
                NavigationLink {
                    ProviderEditorView(providerID: preset.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                                .font(.body)
                            Text(preset.model)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if preset.id == store.activeProviderID {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if store.providers.count > 1 {
                        Button(role: .destructive) {
                            deleteProvider(preset.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle("模型供应商")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    let id = "custom-\(UUID().uuidString.prefix(8))"
                    store.providers.append(ProviderPreset(
                        id: id, name: "自定义服务商",
                        baseURL: "https://api.openai.com/v1/chat/completions",
                        model: "", apiProtocol: .openAICompatible))
                    store.saveAsync()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加服务商")
            }
        }
    }

    /// 真删供应商并落盘（kv_settings providers/activeProviderID）。
    /// 只剩一个时不许删；删掉当前选中时切到剩余第一个。
    private func deleteProvider(_ id: String) {
        guard store.providers.count > 1 else { return }
        store.providers.removeAll { $0.id == id }
        if store.activeProviderID == id, let first = store.providers.first {
            store.activeProviderID = first.id
        }
        store.saveAsync()
    }
}

struct ProviderEditorView: View {
    @Environment(AppStore.self) private var store
    let providerID: String

    @State private var apiKey = ""
    @State private var model = ""
    @State private var baseURL = ""
    @State private var savedHint = false
    @State private var showModelImporter = false
    @State private var modelStatus = ""
    @State private var importing = false

    private var isLocalNexFunc: Bool {
        presetIndex.map {
            store.providers[$0].apiProtocol == .localNexFunc
        } ?? false
    }

    private var presetIndex: Int? {
        store.providers.firstIndex { $0.id == providerID }
    }

    var body: some View {
        Form {
            if isLocalNexFunc {
                Section("NexFunc-1B 本地模型") {
                    Text(NexFuncModelStore.isImported
                         ? "已导入模型（\(NexFuncModelStore.importedSizeBytes / 1_000_000) MB），本地推理，不需要 API Key。"
                         : "还没有导入模型。请选择 NexFunc-1B 的 .gguf 文件（约 1.07 GB）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(importing ? "导入中…" : "导入 GGUF 模型") {
                        showModelImporter = true
                    }
                    .disabled(importing)
                    if NexFuncModelStore.isImported {
                        Button("删除已导入模型", role: .destructive) {
                            Task {
                                await NexFuncEngine.shared.unload()
                                NexFuncModelStore.removeModel()
                                modelStatus = "模型已删除。"
                            }
                        }
                    }
                    if !modelStatus.isEmpty {
                        Text(modelStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section("连接配置") {
                TextField("模型名称", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                if !isLocalNexFunc {
                TextField("接口地址 (URL)", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                SecureField("API Key（加密存储于 Keychain）", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                }
            }

            Section {
                Button("设为当前使用模型并保存") {
                    if let idx = presetIndex {
                        store.providers[idx].model = model.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.providers[idx].baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    KeychainStore.saveAPIKey(apiKey, for: providerID)
                    store.activeProviderID = providerID
                    store.saveAsync()
                    savedHint = true
                }
                if savedHint {
                    Text("已保存（密钥已写入系统 Keychain）")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .navigationTitle(presetIndex.map { store.providers[$0].name } ?? "编辑供应商")
        .fileImporter(isPresented: $showModelImporter,
                      allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url):
                importing = true
                Task.detached(priority: .userInitiated) {
                    do {
                        let bytes = try NexFuncModelStore
                            .importModel(from: url)
                        await MainActor.run {
                            importing = false
                            modelStatus = "导入完成（\(bytes / 1_000_000) MB）。设为当前使用模型后即可在聊天里直接问天气。"
                        }
                    } catch {
                        await MainActor.run {
                            importing = false
                            modelStatus = "导入失败：\(error.localizedDescription)"
                        }
                    }
                }
            case .failure(let error):
                modelStatus = "选择文件失败：\(error.localizedDescription)"
            }
        }
        .onAppear {
            if let idx = presetIndex {
                model = store.providers[idx].model
                baseURL = store.providers[idx].baseURL
            }
            apiKey = KeychainStore.loadAPIKey(for: providerID)
        }
    }
}
