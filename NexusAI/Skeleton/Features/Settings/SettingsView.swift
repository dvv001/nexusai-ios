import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var storageLabel = "计算中…"
    @State private var backupPreview: String?
    @State private var testResult: String?
    @State private var showClearSessionsConfirm = false

    /// Real bundle version, e.g. "3.0 (36)".
    private static var bundleVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        @Bindable var store = store

        Form {
            Section("模型") {
                NavigationLink {
                    ProvidersSettingsView()
                } label: {
                    LabeledContent("模型供应商", value: store.activeProvider.name)
                }
                NavigationLink {
                    UsageSettingsView()
                } label: {
                    LabeledContent("用量统计", value: "\(store.usage.totalTokens) tokens")
                }
                Button("测试当前模型连接") {
                    Task { testResult = await store.testActiveProvider() }
                }
                if let testResult {
                    Text(testResult)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("界面") {
                Picker("外观", selection: $store.appearance) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .onChange(of: store.appearance) { _, _ in
                    store.saveAsync()
                }
            }

            Section("智能体") {
                NavigationLink("内置工具（8 个）") {
                    ToolsListView()
                }
                NavigationLink("系统人格（Soul Prompt）") {
                    SoulEditorView()
                }
                NavigationLink("长期记忆（\(store.memories.count) 条）") {
                    MemoryListView()
                }
                NavigationLink("环境变量（\(store.envVars.count) 项）") {
                    EnvVarsView()
                }
                NavigationLink("定时任务") {
                    SchedulesView()
                }
            }

            Section("存储与备份") {
                LabeledContent("本地会话数据库", value: storageLabel)
                Button("复制全部数据备份 JSON") {
                    Task {
                        let json = await store.exportBackupJSON()
                        UIPasteboard.general.string = json
                        backupPreview = "已复制到剪贴板（\(json.count) 字符）"
                    }
                }
                if let backupPreview {
                    Text(backupPreview)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Button(role: .destructive) {
                    showClearSessionsConfirm = true
                } label: {
                    Text("清空全部会话（\(store.sessions.count) 条）")
                        .foregroundStyle(.red)
                }
                .disabled(store.sessions.isEmpty)
                .confirmationDialog(
                    "清空全部会话？",
                    isPresented: $showClearSessionsConfirm,
                    titleVisibility: .visible
                ) {
                    Button("清空全部会话", role: .destructive) {
                        store.clearAllSessions()
                        Task {
                            storageLabel = await store.storageSizeLabel()
                        }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("将删除全部 \(store.sessions.count) 条会话及其消息，不可恢复。模型 Key、设置和沙盒文件不受影响。")
                }
            }

            Section("系统") {
                NavigationLink("运行日志（\(store.logs.count) 条）") {
                    LogsView()
                }
            }

            Section("关于") {
                LabeledContent("应用", value: "Desire")
                LabeledContent("版本", value: Self.bundleVersion)
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { dismiss() }
            }
        }
        .task {
            storageLabel = await store.storageSizeLabel()
        }
    }
}
