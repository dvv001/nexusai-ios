// TerminalView.swift — NexusAI native (build 24, module C)
// Native line terminal over ISHSandbox batch exec (no PTY in the bridge).
// Output flows top-down from a prompt at the top; cwd is tracked by
// wrapping each command and parsing a marker line; env vars from
// AppStore are injected; history with up/down; paste/copy/clear toolbar.

import SwiftUI
import UIKit

struct TermLine: Identifiable {
    let id = UUID()
    var text: String
    var kind: Kind
    enum Kind { case command, output, error, note }
}

@MainActor
final class TerminalModel: ObservableObject {
    @Published var lines: [TermLine] = []
    @Published var cwd: String = "/var/nexus"
    @Published var isRunning = false

    private(set) var history: [String] = []
    private var historyIndex: Int? = nil

    init() {
        lines = [
            TermLine(text: "NexusAI 终端 — Alpine 沙盒（行式，无 PTY）", kind: .note),
            TermLine(text: "整条命令执行后返回输出；vim/top 等全屏程序不可用。首次执行需启动沙盒，会慢一些。", kind: .note),
            TermLine(text: "工作目录 /var/nexus 与沙盒空间共享。", kind: .note),
        ]
    }

    var prompt: String { "\(cwd) $" }

    func clear() {
        lines = []
    }

    func allText() -> String {
        lines.map { $0.text }.joined(separator: "\n")
    }

    /// History navigation: direction -1 = older, +1 = newer.
    func historyStep(_ direction: Int, current: String) -> String? {
        guard !history.isEmpty else { return nil }
        if direction < 0 {
            let next = (historyIndex ?? history.count) - 1
            guard next >= 0 else { return nil }
            historyIndex = next
            return history[next]
        } else {
            guard let index = historyIndex else { return nil }
            let next = index + 1
            if next >= history.count {
                historyIndex = nil
                return ""
            }
            historyIndex = next
            return history[next]
        }
    }

    func run(_ rawCommand: String) {
        let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, !isRunning else { return }
        history.append(command)
        historyIndex = nil
        lines.append(TermLine(text: "\(prompt) \(command)", kind: .command))

        if command == "clear" {
            clear()
            return
        }
        if command == "exit" || command == "logout" {
            lines.append(TermLine(text: "行式终端没有会话可退出，返回上一页即可。", kind: .note))
            return
        }

        isRunning = true
        let wrapped = Self.wrap(command: command, cwd: cwd,
                                envPrefix: AppStore.shared.envPrefix())
        ISHSandbox.shared.exec(command: wrapped, timeout: 120) { [weak self] result in
            // Completion arrives on the sandbox queue; hop to main actor.
            Task { @MainActor in
                guard let self = self else { return }
                self.isRunning = false
                switch result {
                case .success(let shell):
                    self.absorb(shell)
                case .failure(let error):
                    self.lines.append(TermLine(
                        text: error.localizedDescription, kind: .error))
                }
            }
        }
    }

    private func absorb(_ shell: ShellResult) {
        var stdout = shell.stdout
        // Parse and strip the trailing cwd/exit marker line.
        var exitCode = shell.exitCode
        let marker = "__NX_CWD__:"
        if let range = stdout.range(of: marker, options: .backwards) {
            let tail = String(stdout[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = tail.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                let newCwd = String(parts[0])
                if newCwd.hasPrefix("/") { cwd = newCwd }
                if let code = Int(parts[1]) { exitCode = code }
            }
            stdout = String(stdout[stdout.startIndex..<range.lowerBound])
        }
        appendLines(stdout, kind: .output)
        appendLines(shell.stderr, kind: .error)
        if shell.timedOut {
            lines.append(TermLine(text: "[超时，已终止 · \(shell.durationMs)ms]",
                                  kind: .error))
        } else if exitCode != 0 {
            lines.append(TermLine(text: "[退出码 \(exitCode) · \(shell.durationMs)ms]",
                                  kind: .note))
        }
        if shell.truncated {
            lines.append(TermLine(text: "[输出过长，已截断]", kind: .note))
        }
    }

    private func appendLines(_ text: String, kind: TermLine.Kind) {
        var body = text
        while body.hasSuffix("\n") { body.removeLast() }
        guard !body.isEmpty else { return }
        for line in body.components(separatedBy: "\n") {
            lines.append(TermLine(text: line, kind: kind))
        }
        // Keep the buffer bounded on a 4 GB phone.
        if lines.count > 2000 {
            lines.removeFirst(lines.count - 2000)
        }
    }

    /// env exports + cd into tracked cwd + command + marker echo.
    /// The marker reports $PWD after the command (so `cd` sticks) and
    /// the command's exit code.
    private static func wrap(command: String, cwd: String,
                             envPrefix: String) -> String {
        return envPrefix
            + "cd \(shellQuote(cwd)) 2>/dev/null; "
            + "{ \(command); }; __nx_ec=$?; "
            + "echo \"__NX_CWD__:$PWD:$__nx_ec\""
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct TerminalView: View {
    @StateObject private var model = TerminalModel()
    @State private var input = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            outputView
            Divider()
            toolbarRow
            inputRow
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    model.clear()
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("清屏")
            }
        }
        .onAppear { inputFocused = true }
    }

    private var outputView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.lines) { line in
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundColor(color(for: line.kind))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if model.isRunning {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("执行中…")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    Color.clear.frame(height: 1).id("term-bottom")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .onChange(of: model.lines.count) { _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("term-bottom", anchor: .bottom)
                }
            }
            .onTapGesture { inputFocused = true }
        }
    }

    private func color(for kind: TermLine.Kind) -> Color {
        switch kind {
        case .command: return .primary
        case .output: return .primary
        case .error: return .red
        case .note: return .secondary
        }
    }

    private var toolbarRow: some View {
        HStack(spacing: 18) {
            toolbarButton(icon: "doc.on.clipboard", label: "粘贴") {
                if let text = UIPasteboard.general.string {
                    input += text.replacingOccurrences(of: "\n", with: " ")
                }
                inputFocused = true
            }
            toolbarButton(icon: "doc.on.doc", label: "复制输出") {
                UIPasteboard.general.string = model.allText()
            }
            Spacer()
            toolbarButton(icon: "chevron.up", label: "上一条") {
                if let text = model.historyStep(-1, current: input) {
                    input = text
                }
            }
            toolbarButton(icon: "chevron.down", label: "下一条") {
                if let text = model.historyStep(1, current: input) {
                    input = text
                }
            }
            toolbarButton(icon: "eraser", label: "清屏") {
                model.clear()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground))
    }

    private func toolbarButton(icon: String, label: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundColor(.primary)
                .frame(width: 36, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var inputRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(model.prompt)
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
            TextField("", text: $input)
                .font(.system(.footnote, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($inputFocused)
                .submitLabel(.send)
                .onSubmit { submit() }
            Button {
                submit()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(model.isRunning ? Color(.tertiaryLabel)
                                                     : .accentColor)
                    .frame(width: 36, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(model.isRunning)
            .accessibilityLabel("执行")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func submit() {
        let command = input
        input = ""
        model.run(command)
    }
}
