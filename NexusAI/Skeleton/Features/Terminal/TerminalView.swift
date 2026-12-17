import SwiftUI
import UIKit

struct TerminalView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var commandInput = ""
    @State private var ptyMode = false
    @State private var history: [String] = []
    @State private var historyIndex: Int?
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("终端模式", selection: $ptyMode) {
                    Text("命令").tag(false)
                    Text("PTY 交互").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(red: 0.03, green: 0.06, blue: 0.07))

                if ptyMode {
                    // Real PTY terminal (build-31 backend + view).
                    PTYTerminalView()
                } else {
                VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(store.terminalLog)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(Color(red: 0.84, green: 0.90, blue: 0.89))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(12)
                            .id("term-bottom")
                    }
                    .onChange(of: store.terminalLog) { _, _ in
                        proxy.scrollTo("term-bottom", anchor: .bottom)
                    }
                }

                Divider()
                    .background(Color.white.opacity(0.12))

                HStack(spacing: 8) {
                    Text("root@nexus:~#")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.teal)
                    TextField("输入命令", text: $commandInput)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.white)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .submitLabel(.go)
                        .focused($inputFocused)
                        .onSubmit {
                            submitCommand()
                        }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(red: 0.05, green: 0.09, blue: 0.10))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        toolbarChip("隐藏键盘") { inputFocused = false }
                        toolbarChip("粘贴") {
                            if let paste = UIPasteboard.general.string {
                                commandInput += paste
                            }
                        }
                        toolbarChip("复制全部") {
                            UIPasteboard.general.string = store.terminalLog
                        }
                        toolbarChip("↑") { stepHistory(up: true) }
                        toolbarChip("↓") { stepHistory(up: false) }
                        toolbarChip("Tab") { commandInput += "\t" }
                        toolbarChip("清屏") { store.terminalLog = "" }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .background(Color(red: 0.04, green: 0.07, blue: 0.08))
            }
                }
                }
            }
            .background(Color(red: 0.03, green: 0.06, blue: 0.07))
            .navigationTitle("沙盒终端")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.terminalLog = ""
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("清屏")
                }
            }
            .onAppear {
                TerminalSession.shared.environmentProvider = {
                    store.envVars
                }
                inputFocused = true
            }
        }
    }

    private func submitCommand() {
        let cmd = commandInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        history.append(cmd)
        historyIndex = nil
        commandInput = ""
        store.runTerminalCommand(cmd)
    }

    private func stepHistory(up: Bool) {
        guard !history.isEmpty else { return }
        if up {
            let next = (historyIndex ?? history.count) - 1
            historyIndex = max(0, next)
        } else if let idx = historyIndex {
            historyIndex = min(history.count - 1, idx + 1)
        }
        if let idx = historyIndex {
            commandInput = history[idx]
        }
    }

    private func toolbarChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.teal)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(red: 0.09, green: 0.15, blue: 0.16), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
