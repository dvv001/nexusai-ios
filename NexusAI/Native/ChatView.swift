// ChatView.swift — NexusAI native (build 24, module C)
// Streaming chat: tool pills (expandable), context-usage estimate, stop
// button, attachment menu (fileImporter / PhotosPicker / camera) with
// serial processing and staged chips. Engine + store per CONTRACT.md.

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

struct ChatView: View {
    let sessionId: String
    @Binding var path: [NXRoute]

    @ObservedObject private var store = AppStore.shared
    @EnvironmentObject private var engine: AgentEngine

    @State private var input = ""
    @State private var pending: [PendingAttachment] = []
    @State private var processing = false
    @State private var showFileImporter = false
    @State private var showPhotosPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var alertMessage: String? = nil
    @FocusState private var inputFocused: Bool

    private var session: ChatSession? { store.session(id: sessionId) }
    private var messages: [ChatMessage] { session?.messages ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            messageList
            if store.activeProvider() == nil {
                providerBanner
            }
            inputBar
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(session?.title.isEmpty == false ? session!.title : "新对话")
                        .font(.headline)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): processFiles(urls)
            case .failure(let error): alertMessage = error.localizedDescription
            }
        }
        .photosPicker(isPresented: $showPhotosPicker,
                      selection: $photoItems,
                      maxSelectionCount: 10,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { items in
            guard !items.isEmpty else { return }
            photoItems = []
            processPhotos(items)
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(
                onImage: { data in
                    showCamera = false
                    processData(data, name: "photo.jpg", kind: "image")
                },
                onMovie: { url in
                    showCamera = false
                    processFiles([url])
                },
                onCancel: { showCamera = false })
                .ignoresSafeArea()
        }
        .alert("提示", isPresented: alertBinding) {
            Button("好", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } })
    }

    private var subtitle: String {
        let model = store.activeProvider()?.model ?? "未配置服务商"
        return "\(model) · 上下文 ≈ \(nxTokens(contextEstimate)) tokens"
    }

    /// Rough context size: chars / 2 over message text + tool payloads
    /// (same estimator the engine's truncation guard uses).
    private var contextEstimate: Int {
        var chars = 0
        for message in messages {
            chars += message.text.count
            for call in message.toolCalls {
                chars += call.argumentsJSON.count
                chars += call.resultPreview?.count ?? 0
            }
        }
        chars += engine.streamingText.count
        return chars / 2
    }

    // MARK: - Messages

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if messages.isEmpty && !engine.isRunning {
                        welcome
                    }
                    ForEach(messages) { message in
                        MessageView(message: message)
                            .id(message.id)
                    }
                    if engine.isRunning {
                        streamingView
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _ in scrollToBottom(proxy) }
            .onChange(of: engine.isRunning) { _ in scrollToBottom(proxy) }
            .onChange(of: engine.streamingText.count / 400) { _ in
                scrollToBottom(proxy)
            }
            .onAppear { scrollToBottom(proxy, animated: false) }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        if animated {
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("chat-bottom", anchor: .bottom)
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("你好，我是 NexusAI")
                .font(.title3.weight(.semibold))
            Text("我能在内置 Alpine 沙盒里跑命令、读写文件、操作浏览器。说一件事，我来动手。")
                .font(.subheadline)
                .foregroundColor(.secondary)
            ForEach(suggestions, id: \.self) { suggestion in
                Button {
                    input = suggestion
                    inputFocused = true
                } label: {
                    HStack {
                        Image(systemName: "sparkles")
                            .foregroundColor(.orange)
                        Text(suggestion)
                            .foregroundColor(.primary)
                            .multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 8)
    }

    // Not private: a private stored property would make ChatView's
    // memberwise initializer private and unreachable from RootView.
    let suggestions = [
        "看看沙盒里有什么，系统版本和可用空间",
        "写一个 Python 脚本统计 /var/nexus 下各文件夹大小",
        "打开浏览器查一下今天的科技新闻",
    ]

    @ViewBuilder
    private var streamingView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let toolTitle = engine.currentToolTitle {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(toolTitle)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(Capsule())
            }
            if engine.streamingText.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(engine.currentToolTitle == nil ? "思考中…" : "执行中…")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } else {
                MarkdownText(text: engine.streamingText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var providerBanner: some View {
        Button {
            path.append(.settings)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("尚未配置服务商，点这里去设置 API Key")
                    .font(.footnote)
                    .foregroundColor(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.orange.opacity(0.12))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Input bar

    private var inputBar: some View {
        VStack(spacing: 8) {
            if !pending.isEmpty || processing {
                chipsRow
            }
            HStack(alignment: .bottom, spacing: 10) {
                attachMenu
                TextField("发消息给 NexusAI…", text: $input, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($inputFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                if engine.isRunning {
                    Button {
                        engine.stop()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 32))
                            .foregroundColor(.red)
                    }
                    .accessibilityLabel("停止生成")
                } else {
                    Button {
                        send()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 32))
                            .foregroundColor(canSend ? .accentColor : Color(.tertiaryLabel))
                    }
                    .disabled(!canSend)
                    .accessibilityLabel("发送")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var canSend: Bool {
        !processing
            && (!input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !pending.isEmpty)
    }

    private var attachMenu: some View {
        Menu {
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    showFileImporter = true
                }
            } label: {
                Label("文件", systemImage: "doc")
            }
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    showPhotosPicker = true
                }
            } label: {
                Label("照片 / 视频", systemImage: "photo.on.rectangle")
            }
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if CameraPicker.isAvailable {
                        showCamera = true
                    } else {
                        alertMessage = "此设备没有可用相机。"
                    }
                }
            } label: {
                Label("相机", systemImage: "camera")
            }
            Divider()
            Button {
                path.append(.terminal)
            } label: {
                Label("终端", systemImage: "terminal")
            }
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if !ISHBrowserManager.shared.present() {
                        alertMessage = "内置浏览器暂时打不开，请稍后再试。"
                    }
                }
            } label: {
                Label("打开浏览器", systemImage: "safari")
            }
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 30))
                .foregroundColor(.secondary)
        }
        .accessibilityLabel("添加附件")
    }

    private var chipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pending) { item in
                    chip(for: item)
                }
                if processing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("处理附件中…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func chip(for item: PendingAttachment) -> some View {
        HStack(spacing: 8) {
            if let data = item.imageData, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: item.ref.kind == "video" ? "film" : "doc")
                    .foregroundColor(.secondary)
                    .frame(width: 36, height: 36)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.ref.name)
                    .font(.caption)
                    .lineLimit(1)
                Text(item.note ?? nxBytes(item.ref.sizeBytes))
                    .font(.caption2)
                    .foregroundColor(item.note == nil ? .secondary : .orange)
                    .lineLimit(1)
            }
            Button {
                pending.removeAll { $0.id == item.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("移除附件")
        }
        .padding(6)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Actions

    private func send() {
        guard canSend else { return }
        if store.activeProvider() == nil {
            alertMessage = "尚未配置服务商，请先到设置里添加并填入 API Key。"
            return
        }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = pending.map { $0.ref }
        let images = pending.compactMap { $0.imageData }
        input = ""
        pending = []
        inputFocused = false
        let userText = text.isEmpty ? "请查看我发的附件。" : text
        Task {
            await engine.run(sessionId: sessionId,
                             userText: userText,
                             attachments: attachments,
                             images: images)
        }
    }

    /// Serial file processing so the inline-image budget stays exact.
    private func processFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        processing = true
        let initialInlineBytes = pending.compactMap { $0.imageData?.count }.reduce(0, +)
        Task.detached(priority: .userInitiated) {
            var inlineBytes = initialInlineBytes
            var failures = 0
            for url in urls {
                if let item = AttachProcessor.save(
                    fileAt: url, currentInlineBytes: inlineBytes) {
                    inlineBytes += item.imageData?.count ?? 0
                    await MainActor.run { pending.append(item) }
                } else {
                    failures += 1
                }
            }
            await MainActor.run {
                processing = false
                if failures > 0 {
                    alertMessage = "有 \(failures) 个附件未能添加。"
                }
            }
        }
    }

    private func processData(_ data: Data, name: String, kind: String) {
        processing = true
        let inlineBytes = pending.compactMap { $0.imageData?.count }.reduce(0, +)
        Task.detached(priority: .userInitiated) {
            let item = AttachProcessor.save(
                data: data, suggestedName: name, kind: kind,
                currentInlineBytes: inlineBytes)
            await MainActor.run {
                processing = false
                if let item = item {
                    pending.append(item)
                } else {
                    alertMessage = "附件未能添加。"
                }
            }
        }
    }

    private func processPhotos(_ items: [PhotosPickerItem]) {
        processing = true
        let initialInlineBytes = pending.compactMap { $0.imageData?.count }.reduce(0, +)
        Task.detached(priority: .userInitiated) {
            var inlineBytes = initialInlineBytes
            var failures = 0
            for item in items {
                let type = item.supportedContentTypes.first
                let kind = AttachProcessor.kind(forUTType: type)
                let ext = type?.preferredFilenameExtension
                    ?? (kind == "video" ? "mov" : "jpg")
                do {
                    guard let data = try await item.loadTransferable(type: Data.self)
                    else {
                        failures += 1
                        continue
                    }
                    if let pendingItem = AttachProcessor.save(
                        data: data,
                        suggestedName: "photo.\(ext)",
                        kind: kind,
                        currentInlineBytes: inlineBytes) {
                        inlineBytes += pendingItem.imageData?.count ?? 0
                        await MainActor.run { pending.append(pendingItem) }
                    } else {
                        failures += 1
                    }
                } catch {
                    failures += 1
                }
            }
            await MainActor.run {
                processing = false
                if failures > 0 {
                    alertMessage = "有 \(failures) 个附件未能添加。"
                }
            }
        }
    }
}

// MARK: - Message rendering

private struct MessageView: View {
    let message: ChatMessage

    var body: some View {
        switch message.role {
        case "user":
            userBubble
        case "tool":
            ToolResultPill(name: message.toolName ?? "工具",
                           text: message.text)
        case "system-note":
            Text(message.text)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
        default: // assistant
            assistantBody
        }
    }

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    AttachmentChips(refs: message.attachments)
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .foregroundColor(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 18,
                                                    style: .continuous))
                        .textSelection(.enabled)
                }
            }
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = message.text
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
        }
    }

    private var assistantBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(message.toolCalls) { call in
                ToolCallPill(call: call)
            }
            if !message.text.isEmpty {
                MarkdownText(text: message.text)
            }
            if !message.attachments.isEmpty {
                AttachmentChips(refs: message.attachments)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            if !message.text.isEmpty {
                Button {
                    UIPasteboard.general.string = message.text
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
            }
        }
    }
}

/// Inline-markdown text with plain-text fallback.
struct MarkdownText: View {
    let text: String
    var body: some View {
        if let attributed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            Text(attributed)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Expandable pill for one tool call: title + status, tap to see
/// arguments and result preview.
private struct ToolCallPill: View {
    let call: ToolCallRecord
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    statusIcon
                    Text(call.title.isEmpty ? call.name : call.title)
                        .font(.footnote)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if let ms = call.durationMs, call.status != "running" {
                        Text(durationText(ms))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !call.argumentsJSON.isEmpty {
                        detailBlock(title: "参数", body: call.argumentsJSON)
                    }
                    if let result = call.resultPreview, !result.isEmpty {
                        detailBlock(title: "结果", body: result)
                    }
                    if call.argumentsJSON.isEmpty
                        && (call.resultPreview ?? "").isEmpty {
                        Text("暂无详情")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch call.status {
        case "running":
            ProgressView().controlSize(.small)
        case "error", "blocked":
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundColor(.orange)
                .font(.footnote)
        default:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
                .font(.footnote)
        }
    }

    private func detailBlock(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
            Text(body)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func durationText(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.1fs", Double(ms) / 1000)
    }
}

/// Expandable pill for a standalone tool-result message.
private struct ToolResultPill: View {
    let name: String
    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text(name)
                        .font(.footnote)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            if expanded {
                Text(text.isEmpty ? "（无输出）" : text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Sent-attachment chips inside a message; image thumbnails load from
/// the workspace inbox when the file is still there.
private struct AttachmentChips: View {
    let refs: [AttachmentRef]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(refs) { ref in
                HStack(spacing: 8) {
                    thumbnail(for: ref)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ref.name)
                            .font(.caption)
                            .lineLimit(1)
                        Text("\(nxBytes(ref.sizeBytes)) · \(ref.guestPath)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(6)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private func thumbnail(for ref: AttachmentRef) -> some View {
        if ref.kind == "image",
           let host = ISHOffload.hostPath(forGuestPath: ref.guestPath),
           let image = UIImage(contentsOfFile: host) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            Image(systemName: ref.kind == "video" ? "film" : "doc")
                .foregroundColor(.secondary)
                .frame(width: 40, height: 40)
        }
    }
}
