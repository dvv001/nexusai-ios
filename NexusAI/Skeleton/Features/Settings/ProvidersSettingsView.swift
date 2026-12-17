import SwiftUI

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
}

struct ProviderEditorView: View {
    @Environment(AppStore.self) private var store
    let providerID: String

    @State private var apiKey = ""
    @State private var model = ""
    @State private var baseURL = ""
    @State private var savedHint = false

    private var presetIndex: Int? {
        store.providers.firstIndex { $0.id == providerID }
    }

    var body: some View {
        Form {
            Section("连接配置") {
                TextField("模型名称", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                TextField("接口地址 (URL)", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                SecureField("API Key（加密存储于 Keychain）", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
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
        .onAppear {
            if let idx = presetIndex {
                model = store.providers[idx].model
                baseURL = store.providers[idx].baseURL
            }
            apiKey = KeychainStore.loadAPIKey(for: providerID)
        }
    }
}
