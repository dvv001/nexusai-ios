// ChatView.swift — NexusAI native (build 24, module C)
// Streaming chat: tool pills (expandable), context-usage estimate, stop
// button, attachment menu (fileImporter / PhotosPicker / camera) with
// serial processing and staged chips. Engine + store per CONTRACT.md.

import SwiftUI
import Photos
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import UIKit
import AVFoundation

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
    @State private var showAttachPanel = false
    @State private var alertMessage: String? = nil
    @State private var quoting: ChatMessage? = nil
    @State private var selecting: SelectTextItem? = nil
    @State private var deleteCandidate: ChatMessage? = nil
    @StateObject private var speaker = MessageSpeaker()
    @FocusState private var inputFocused: Bool

    private var session: ChatSession? { store.session(id: sessionId) }
    private var messages: [ChatMessage] { session?.messages ?? [] }

    var body: some View {
        mainContent
            .animation(.easeOut(duration: 0.18), value: showAttachPanel)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { titleToolbar }
            // Each presentation modifier on its OWN anchor view:
            // stacking them on one view makes SwiftUI silently drop
            // some (build 24 bug). Anchors are separate computed
            // views so the type checker never sees one giant chain
            // (build 25: "unable to type-check in reasonable time").
            .background { fileImporterAnchor }
            .background { photosPickerAnchor }
            .background { cameraAnchor }
            .background { selectTextAnchor }
            .background { deleteAlertAnchor }
            .onChange(of: photoItems) { items in
                guard !items.isEmpty else { return }
                photoItems = []
                processPhotos(items)
            }
            .alert("提示", isPresented: alertBinding) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
    }

    private var mainContent: some View {
        ZStack(alignment: .bottomLeading) {
            VStack(spacing: 0) {
                messageList
                if store.activeProvider() == nil {
                    providerBanner
                }
                inputBar
            }
            if showAttachPanel {
                attachOverlay
            }
        }
    }

    @ViewBuilder
    private var attachOverlay: some View {
        Color.black.opacity(0.001)
            .ignoresSafeArea()
            .onTapGesture { showAttachPanel = false }
        attachPanel
            .padding(.leading, 12)
            .padding(.bottom, 76)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var titleText: String {
        guard let title = session?.title, !title.isEmpty else {
            return "新对话"
        }
        return title
    }

    @ToolbarContentBuilder
    private var titleToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(titleText)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var fileImporterAnchor: some View {
        Color.clear
            .fileImporter(isPresented: $showFileImporter,
                          allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    processFiles(urls)
                case .failure(let error):
                    alertMessage = error.localizedDescription
                }
            }
    }

    private var photosPickerAnchor: some View {
        Color.clear
            .photosPicker(isPresented: $showPhotosPicker,
                          selection: $photoItems,
                          maxSelectionCount: 10,
                          matching: .any(of: [.images, .videos]))
    }

    private var cameraAnchor: some View {
        Color.clear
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
    }

    private var selectTextAnchor: some View {
        Color.clear
            .sheet(item: $selecting) { item in
                SelectTextView(message: item.message)
            }
    }

    private var deleteAlertAnchor: some View {
        Color.clear
            .alert("删除这条消息？", isPresented: deleteBinding) {
                Button("删除", role: .destructive) {
                    confirmDelete()
                }
                Button("取消", role: .cancel) {
                    deleteCandidate = nil
                }
            } message: {
                Text("删除后不可恢复；带工具调用的消息会连同其工具结果一起删。")
            }
    }

    private func confirmDelete() {
        if let target = deleteCandidate {
            store.deleteMessage(sessionId: sessionId,
                                messageId: target.id)
            if quoting?.id == target.id {
                quoting = nil
            }
        }
        deleteCandidate = nil
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } })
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
                        messageRow(message)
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

    private func messageRow(_ message: ChatMessage) -> some View {
        let paths: [String] = previewPathsByMessage[message.id] ?? []
        return MessageView(
            message: message,
            previewPaths: paths,
            canMutate: !engine.isRunning,
            onReply: { quoting = $0; inputFocused = true },
            onSelect: { selecting = SelectTextItem(message: $0) },
            onReact: { emoji in
                store.toggleReaction(sessionId: sessionId,
                                     messageId: message.id,
                                     emoji: emoji)
            },
            onSpeak: { speaker.toggle($0) },
            onDelete: { deleteCandidate = $0 })
            .id(message.id)
    }

    /// Sandbox images to preview per message: tool-result image
    /// attachments plus image paths mentioned in tool/assistant
    /// text (covers build-24 sessions). Deduped conversation-wide
    /// so a screenshot shows once, where it was produced.
    private var previewPathsByMessage: [String: [String]] {
        var seen = Set<String>()
        var out: [String: [String]] = [:]
        for message in messages where message.role != "user" {
            var paths = message.attachments
                .filter { $0.kind == "image" }
                .map { $0.guestPath }
            paths += AgentTools.existingImagePaths(in: message.text)
            let fresh = paths.filter { seen.insert($0).inserted }
            if !fresh.isEmpty { out[message.id] = fresh }
        }
        return out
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
            if let quoting {
                quoteBar(quoting)
            }
            if !pending.isEmpty || processing {
                chipsRow
            }
            HStack(alignment: .bottom, spacing: 10) {
                attachMenu
                inputField
                sendOrStopButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var inputField: some View {
        TextField("发消息给 NexusAI…", text: $input, axis: .vertical)
            .lineLimit(1...5)
            .focused($inputFocused)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 20,
                                        style: .continuous))
    }

    @ViewBuilder
    private var sendOrStopButton: some View {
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
                    .foregroundColor(sendButtonColor)
            }
            .disabled(!canSend)
            .accessibilityLabel("发送")
        }
    }

    private var sendButtonColor: Color {
        canSend ? .accentColor : Color(.tertiaryLabel)
    }

    private func quoteBar(_ quoted: ChatMessage) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.accentColor)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(quoteTitle(for: quoted))
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.accentColor)
                Text(quoted.text.isEmpty ? "（附件）" : quoted.text)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button {
                quoting = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("取消引用")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func quoteTitle(for quoted: ChatMessage) -> String {
        switch quoted.role {
        case "user": return "回复自己"
        case "tool": return "回复工具输出"
        default: return "回复NexusAI"
        }
    }

    private var canSend: Bool {
        !processing
            && (!input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !pending.isEmpty)
    }

    /// Plain button, deliberately NOT a SwiftUI Menu: presenting a
    /// picker/browser from a Menu action interrupts the menu's
    /// dismissal and leaves the + icon hidden (build 24 bug). The
    /// panel below is drawn in-view, so the + never leaves layout.
    private var attachMenu: some View {
        Button {
            inputFocused = false
            showAttachPanel.toggle()
        } label: {
            Image(systemName: showAttachPanel
                  ? "xmark.circle.fill" : "plus.circle.fill")
                .font(.system(size: 30))
                .foregroundColor(.secondary)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加附件")
    }

    private enum AttachAction {
        case file, photos, camera, terminal, browser
    }

    private var attachPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            attachRow("文件", "doc", .blue) { performAttach(.file) }
            attachRow("照片 / 视频", "photo.on.rectangle", .green) {
                performAttach(.photos)
            }
            attachRow("相机", "camera", .gray) { performAttach(.camera) }
            Divider().padding(.leading, 52)
            attachRow("终端", "terminal", .black) {
                performAttach(.terminal)
            }
            attachRow("打开浏览器", "safari", .cyan) {
                performAttach(.browser)
            }
        }
        .frame(width: 232)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
    }

    private func attachRow(_ title: String, _ icon: String,
                           _ color: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 30, height: 30)
                    .background(color)
                    .clipShape(RoundedRectangle(cornerRadius: 8,
                                                style: .continuous))
                Text(title)
                    .font(.body)
                    .foregroundColor(.primary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Close the panel first, then act on the next runloop turn so
    /// no presentation ever races a dismissal.
    private func performAttach(_ action: AttachAction) {
        showAttachPanel = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            switch action {
            case .file:
                showFileImporter = true
            case .photos:
                showPhotosPicker = true
            case .camera:
                if CameraPicker.isAvailable {
                    showCamera = true
                } else {
                    alertMessage = "此设备没有可用相机。"
                }
            case .terminal:
                path.append(.terminal)
            case .browser:
                if !ISHBrowserManager.shared.present() {
                    alertMessage = "内置浏览器暂时打不开，请稍后再试。"
                }
            }
        }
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
        let quote = quoting
        input = ""
        pending = []
        quoting = nil
        inputFocused = false
        let userText = text.isEmpty ? "请查看我发的附件。" : text
        Task {
            await engine.run(sessionId: sessionId,
                             userText: userText,
                             attachments: attachments,
                             images: images,
                             quoteText: quote?.text,
                             quoteRole: quote?.role)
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
    var previewPaths: [String] = []
    /// Reaction/delete write the store directly; while a turn runs
    /// the engine persists from its own session copy and would
    /// clobber them, so those two hide until the turn ends.
    var canMutate: Bool = true
    var onReply: (ChatMessage) -> Void = { _ in }
    var onSelect: (ChatMessage) -> Void = { _ in }
    var onReact: (String) -> Void = { _ in }
    var onSpeak: (String) -> Void = { _ in }
    var onDelete: (ChatMessage) -> Void = { _ in }

    static let reactionEmojis = ["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥"]

    /// Text the menu acts on (copy/share/select/speak).
    private var plainText: String {
        if !message.text.isEmpty { return message.text }
        return message.attachments.map { $0.name }.joined(separator: "\n")
    }

    var body: some View {
        switch message.role {
        case "user":
            userBubble
        case "tool":
            toolBody
        case "system-note":
            systemNoteBody
        default: // assistant
            assistantBody
        }
    }

    private var toolBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            ToolResultPill(name: message.toolName ?? "工具",
                           text: message.text)
            SandboxImagePreviews(paths: previewPaths)
        }
        .padding(.bottom, reactionPadding)
        .overlay(alignment: .bottomLeading) { reactionBadge }
        .contextMenu { menuItems(full: false) } preview: { menuPreview }
    }

    private var systemNoteBody: some View {
        Text(message.text)
            .font(.caption)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
            .contextMenu { menuItems(full: false) } preview: { menuPreview }
    }

    private var reactionPadding: CGFloat {
        message.reaction == nil ? 0 : 12
    }

    @ViewBuilder
    private var reactionBadge: some View {
        if let reaction = message.reaction {
            Text(reaction)
                .font(.footnote)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(Capsule())
                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                .offset(y: 8)
        }
    }

    private var menuPreview: some View {
        Text(plainText.isEmpty ? "（无文本）" : String(plainText.prefix(300)))
            .font(.body)
            .padding(14)
            .frame(width: 280, alignment: .leading)
    }

    /// Long-press menu, Muse-style: reaction strip on top, then
    /// reply / copy / select / share / speak / delete.
    @ViewBuilder
    private func menuItems(full: Bool) -> some View {
        if canMutate {
            reactionStrip
        }
        if full {
            replyButton
        }
        if !plainText.isEmpty {
            textActionButtons
        }
        if full, !plainText.isEmpty {
            speakButton
        }
        if canMutate {
            deleteButton
        }
    }

    private var reactionStrip: some View {
        ControlGroup {
            ForEach(Self.reactionEmojis, id: \.self) { emoji in
                Button(emoji) { onReact(emoji) }
            }
        }
    }

    private var replyButton: some View {
        Button {
            onReply(message)
        } label: {
            Label("回复", systemImage: "arrowshape.turn.up.left")
        }
    }

    @ViewBuilder
    private var textActionButtons: some View {
        Button {
            UIPasteboard.general.string = plainText
        } label: {
            Label("复制", systemImage: "doc.on.doc")
        }
        Button {
            onSelect(message)
        } label: {
            Label("选取", systemImage: "text.cursor")
        }
        ShareLink(item: plainText) {
            Label("分享", systemImage: "square.and.arrow.up")
        }
    }

    private var speakButton: some View {
        Button {
            onSpeak(plainText)
        } label: {
            Label("朗读", systemImage: "speaker.wave.2")
        }
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            onDelete(message)
        } label: {
            Label("删除这条", systemImage: "trash")
        }
    }

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    AttachmentChips(refs: message.attachments)
                }
                if !message.text.isEmpty || message.quoteText != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        if let quote = message.quoteText, !quote.isEmpty {
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.white.opacity(0.7))
                                    .frame(width: 3)
                                Text(quote)
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.85))
                                    .lineLimit(3)
                            }
                            .padding(7)
                            .background(Color.white.opacity(0.18))
                            .clipShape(RoundedRectangle(
                                cornerRadius: 10, style: .continuous))
                        }
                        if !message.text.isEmpty {
                            Text(message.text)
                                .foregroundColor(.white)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 18,
                                                style: .continuous))
                }
            }
            .padding(.bottom, reactionPadding)
            .overlay(alignment: .bottomLeading) { reactionBadge }
        }
        .contextMenu { menuItems(full: true) } preview: { menuPreview }
    }

    private var assistantBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(message.toolCalls) { call in
                ToolCallPill(call: call)
            }
            if !message.text.isEmpty {
                MarkdownText(text: message.text)
            }
            SandboxImagePreviews(paths: previewPaths)
            if !message.attachments.isEmpty {
                AttachmentChips(refs: message.attachments)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, reactionPadding)
        .overlay(alignment: .bottomLeading) { reactionBadge }
        .contextMenu { menuItems(full: true) } preview: { menuPreview }
    }
}

/// Identifiable wrapper for the select-text sheet.
struct SelectTextItem: Identifiable {
    let message: ChatMessage
    var id: String { message.id }
}

/// Read-only selectable text: long-press to pick a passage, or
/// copy the whole message from the toolbar.
private struct SelectTextView: View {
    let message: ChatMessage
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(message.text.isEmpty ? "（无文本）" : message.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .navigationTitle("选取文本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(copied ? "已复制" : "复制全文") {
                        UIPasteboard.general.string = message.text
                        copied = true
                    }
                    .disabled(message.text.isEmpty)
                }
            }
        }
    }
}

/// Per-message TTS for the long-press 朗读 action. Same audio
/// session setup as apple-speak (.playback ignores silent switch);
/// tapping 朗读 on the message already speaking stops it.
final class MessageSpeaker: ObservableObject {
    private let synthesizer = AVSpeechSynthesizer()
    private var speakingText: String? = nil

    func toggle(_ raw: String) {
        let text = Self.plainForSpeech(raw)
        guard !text.isEmpty else { return }
        if synthesizer.isSpeaking, speakingText == text {
            synthesizer.stopSpeaking(at: .immediate)
            speakingText = nil
            return
        }
        synthesizer.stopSpeaking(at: .immediate)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio,
                                 options: [.duckOthers])
        try? session.setActive(true, options: [])
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        speakingText = text
        synthesizer.speak(utterance)
    }

    private static func plainForSpeech(_ raw: String) -> String {
        var text = raw
        for mark in ["**", "__", "`", "#", ">"] {
            text = text.replacingOccurrences(of: mark, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private var displayTitle: String {
        if call.title.isEmpty || call.title == call.name {
            return AgentTools.defaultTitle(for: call.name)
        }
        return call.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            pillHeader
            if expanded {
                pillDetail
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16,
                                    style: .continuous))
    }

    private var pillHeader: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                expanded.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                statusIcon
                Text(displayTitle)
                    .font(.footnote)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if let ms = call.durationMs, call.status != "running" {
                    Text(durationText(ms))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Image(systemName: expanded
                      ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var pillDetail: some View {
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
                    Text(AgentTools.defaultTitle(for: name))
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
    @State private var viewerPath: String? = nil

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
                .contentShape(Rectangle())
                .onTapGesture {
                    if ref.kind == "image" { viewerPath = ref.guestPath }
                }
            }
        }
        .fullScreenCover(item: viewerBinding) { item in
            SandboxImageViewer(guestPath: item.path)
        }
    }

    private var viewerBinding: Binding<ImagePreviewItem?> {
        Binding(get: { viewerPath.map { ImagePreviewItem(path: $0) } },
                set: { viewerPath = $0?.path })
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

// MARK: - Sandbox image previews (build 25)

struct ImagePreviewItem: Identifiable {
    let path: String
    var id: String { path }
}

/// Inline previews for sandbox images (browser screenshots, generated
/// pictures). Tap opens the fullscreen viewer.
private struct SandboxImagePreviews: View {
    let paths: [String]
    @State private var viewerPath: String? = nil

    var body: some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(paths, id: \.self) { path in
                    SandboxImageThumbnail(guestPath: path)
                        .onTapGesture { viewerPath = path }
                }
            }
            .fullScreenCover(item: viewerBinding) { item in
                SandboxImageViewer(guestPath: item.path)
            }
        }
    }

    private var viewerBinding: Binding<ImagePreviewItem?> {
        Binding(get: { viewerPath.map { ImagePreviewItem(path: $0) } },
                set: { viewerPath = $0?.path })
    }
}

private struct SandboxImageThumbnail: View {
    let guestPath: String
    @State private var image: UIImage? = nil
    @State private var missing = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 280, maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 14,
                                                style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(6)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                            .padding(8)
                    }
            } else if missing {
                Label("图片文件已不在沙盒：\((guestPath as NSString).lastPathComponent)",
                      systemImage: "photo.badge.exclamationmark")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .frame(width: 200, height: 140)
                    .overlay { ProgressView() }
            }
        }
        .task(id: guestPath) {
            guard let host = ISHOffload.hostPath(forGuestPath: guestPath),
                  FileManager.default.fileExists(atPath: host) else {
                missing = true
                return
            }
            image = Self.thumbnail(atPath: host, maxPixel: 840)
            if image == nil { missing = true }
        }
    }

    /// ImageIO thumbnail: decodes a bounded copy, never the full
    /// bitmap, so a tall screenshot cannot spike memory in the list.
    private static func thumbnail(atPath path: String,
                                  maxPixel: Int) -> UIImage? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        else { return UIImage(contentsOfFile: path) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else {
            return UIImage(contentsOfFile: path)
        }
        return UIImage(cgImage: cg)
    }
}

/// Fullscreen image viewer: pinch/drag/double-tap zoom, share,
/// save to photo library.
private struct SandboxImageViewer: View {
    let guestPath: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage? = nil
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var saveNote: String? = nil

    private var hostURL: URL? {
        ISHOffload.hostPath(forGuestPath: guestPath)
            .map { URL(fileURLWithPath: $0) }
    }

    var body: some View {
        NavigationStack {
            viewerContent
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { viewerToolbar }
                .toolbarBackground(.visible, for: .navigationBar)
        }
        .task(id: guestPath) {
            if let hostURL {
                image = UIImage(contentsOfFile: hostURL.path)
            }
        }
    }

    private var viewerContent: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                zoomableImage(image)
            } else {
                missingImageView
            }
            if let saveNote {
                saveNoteView(saveNote)
            }
        }
    }

    private func zoomableImage(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .scaleEffect(scale)
            .offset(offset)
            .gesture(magnification)
            .simultaneousGesture(drag)
            .onTapGesture(count: 2) { toggleZoom() }
    }

    private var missingImageView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("图片文件已不在沙盒里")
                .foregroundColor(.secondary)
            Text(guestPath)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }

    private func saveNoteView(_ note: String) -> some View {
        VStack {
            Spacer()
            Text(note)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.65))
                .clipShape(Capsule())
                .padding(.bottom, 28)
        }
    }

    @ToolbarContentBuilder
    private var viewerToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button("完成") { dismiss() }
        }
        ToolbarItem(placement: .principal) {
            Text((guestPath as NSString).lastPathComponent)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            viewerActions
        }
    }

    private var viewerActions: some View {
        HStack(spacing: 18) {
            if let hostURL {
                ShareLink(item: hostURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("分享图片")
            }
            Button {
                saveToLibrary()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .disabled(image == nil)
            .accessibilityLabel("存到相册")
        }
    }

    private var magnification: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(6, max(1, lastScale * value))
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1 { resetTransform() }
            }
    }

    private var drag: some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1 else { return }
                offset = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height)
            }
            .onEnded { _ in lastOffset = offset }
    }

    private func toggleZoom() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if scale > 1 {
                resetTransform()
            } else {
                scale = 2.5
                lastScale = 2.5
            }
        }
    }

    private func resetTransform() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
    }

    private func saveToLibrary() {
        guard let hostURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    saveNote = "没有相册权限，可用分享保存"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest
                    .creationRequestForAssetFromImage(atFileURL: hostURL)
            } completionHandler: { success, _ in
                DispatchQueue.main.async {
                    saveNote = success ? "已存到相册" : "保存失败，可用分享保存"
                }
            }
        }
    }
}
