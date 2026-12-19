import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// v2 ChatView (LazyVStack + safeAreaInset composer) with
/// wiring: Gemini Live compact voice bar above the composer
/// (never full-screen), real attachments (PhotosPicker /
/// fileImporter / camera via AttachmentPipeline), in-place
/// selection, floating shell terminal, provider switcher.
struct ChatView: View {
    @Environment(AppStore.self) private var store
    let sessionID: UUID

    @State private var draft = ""
    @FocusState private var composerFocused: Bool
    @State private var pending: [PendingAttachment] = []
    @State private var attachError: String?
    @State private var showPhotosPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showCamera = false
    @StateObject private var voiceSession = VoiceLiveSession()
    @State private var voiceOn = false
    @StateObject private var selection = InlineSelectionController()
    @State private var selectingMessageId: UUID?

    private var session: ChatSession? {
        store.session(for: sessionID)
    }

    private var isRunningHere: Bool {
        store.isRunning(sessionID: sessionID)
    }

    /// Tool-result messages render inside their assistant pill;
    /// only tool messages carrying image previews show standalone.
    private var displayMessages: [ChatMessage] {
        (session?.messages ?? []).filter {
            $0.role != .tool || !$0.attachments.isEmpty
        }
    }

    /// New-chat empty state (build 36): sparkle icon over a
    /// plain command cheat-sheet, no title text. Every apple-*
    /// row is a registered offload command (ISHKernelBridge).
    private var emptyStateCommands: some View {
        let rows: [(String, String)] = [
            ("apple-weather", "当前位置天气"),
            ("apple-location", "我在哪里"),
            ("apple-calendar", "日历"),
            ("apple-reminders", "提醒事项"),
            ("apple-contacts", "通讯录"),
            ("apple-speak 你好", "朗读"),
            ("apple-clipboard", "剪贴板"),
            ("uname -a", "系统信息"),
            ("ls / pwd / cd", "文件目录"),
            ("python3 / node", "跑脚本"),
            ("apk add 包名", "装软件"),
            ("curl 网址", "抓网页"),
            ("git clone", "拉代码"),
        ]
        return VStack(spacing: 18) {
            Image(systemName: "sparkle")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(rows, id: \.0) { row in
                    HStack(spacing: 8) {
                        Text(row.0)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Color.secondary.opacity(0.15),
                                in: RoundedRectangle(cornerRadius: 6))
                        Text(row.1)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text("输入 /shell 空格加命令直接跑，如 /shell uname -a")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !displayMessages.isEmpty {
                        ForEach(displayMessages) { message in
                            MessageBubbleView(
                                message: message,
                                selectionActive: selectingMessageId == message.id,
                                selectionController: selection
                            ) {
                                if selectingMessageId == message.id {
                                    exitSelection()
                                } else {
                                    selectingMessageId = message.id
                                }
                            }
                            .id(message.id)
                        }
                    } else {
                        emptyStateCommands
                            .padding(.top, 32)
                    }

                    if let cmd = store.floatingShellCommand,
                       let started = store.floatingShellStartedAt {
                        FloatingTerminalView(
                            command: cmd,
                            output: store.floatingShellOutput,
                            startedAt: started,
                            finishedAt: store.floatingShellFinishedAt
                        ) {
                            store.floatingShellCommand = nil
                            store.floatingShellOutput = ""
                            store.floatingShellStartedAt = nil
                            store.floatingShellFinishedAt = nil
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    if voiceOn {
                        VoiceLiveBar(session: voiceSession) {
                            voiceOn = false
                        }
                    }
                    if selectingMessageId != nil {
                        selectionBar
                    }
                    composerBar
                }
            }
            .onChange(of: session?.messages.last?.content) { _, _ in
                if let lastID = session?.messages.last?.id {
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: session?.messages.count) { _, _ in
                if let lastID = session?.messages.last?.id {
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
        }
        .navigationTitle(session?.title ?? "新对话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(store.providers) { preset in
                        Button {
                            store.activeProviderID = preset.id
                            store.saveAsync()
                        } label: {
                            HStack {
                                Text(preset.name)
                                if preset.id == store.activeProviderID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label(store.activeProvider.model, systemImage: "cpu")
                        .font(.caption)
                }
            }
        }
        .photosPicker(isPresented: $showPhotosPicker,
                      selection: $photoItems,
                      maxSelectionCount: AttachmentIntakeLimits.maxAttachmentsPerMessage,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            processPhotos(items)
            photoItems = []
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                processFiles(urls)
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { data in
                showCamera = false
                processData(data, name: "camera.jpg", kind: "image")
            } onMovie: { url in
                showCamera = false
                processFiles([url])
            } onCancel: {
                showCamera = false
            }
            .ignoresSafeArea()
        }
        .alert("附件未添加", isPresented: attachErrorBinding) {
            Button("好", role: .cancel) { attachError = nil }
        } message: {
            Text(attachError ?? "")
        }
        .onAppear { configureVoice() }
        .onDisappear {
            if voiceOn {
                voiceSession.stop()
                voiceOn = false
            }
            exitSelection()
        }
    }

    private var attachErrorBinding: Binding<Bool> {
        Binding(get: { attachError != nil },
                set: { if !$0 { attachError = nil } })
    }

    private var selectionBar: some View {
        HStack(spacing: 16) {
            Button(selection.copied ? "已复制" : "复制选中") {
                selection.copySelected()
            }
            .disabled(!selection.hasSelection)
            Button("全选") { selection.selectAll() }
            Spacer()
            Button("完成") { exitSelection() }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func exitSelection() {
        selectingMessageId = nil
        selection.detach()
        selection.reset()
    }

    private var composerBar: some View {
        VStack(spacing: 6) {
            HStack {
                Text("上下文窗口 \(store.activeProvider.contextWindowTokens / 1000)k · \(store.activeProvider.name)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if store.activeProvider.apiProtocol != .localNexFunc,
                   KeychainStore.loadAPIKey(for: store.activeProvider.id).isEmpty {
                    Text("未填 API Key")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 4)

            if !pending.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pending) { item in
                            HStack(spacing: 6) {
                                Image(systemName: item.record.kind == "image"
                                      ? "photo" : item.record.kind == "video"
                                      ? "film" : "doc")
                                Text(item.record.filename)
                                    .font(.caption)
                                    .lineLimit(1)
                                Button {
                                    pending.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(.secondarySystemFill),
                                        in: Capsule())
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button("相册照片/视频", systemImage: "photo.on.rectangle") {
                        showPhotosPicker = true
                    }
                    Button("文件", systemImage: "folder") {
                        showFileImporter = true
                    }
                    if CameraPicker.isAvailable {
                        Button("拍照/录像", systemImage: "camera") {
                            showCamera = true
                        }
                    }
                    Divider()
                    Button("打开浏览器（登录用）", systemImage: "safari") {
                        Task { try? await store.bridge.showBrowser() }
                    }
                    Button("快捷命令：/shell uname -a") {
                        draft = "/shell uname -a"
                    }
                    Button("打开全屏终端") {
                        store.isShowingTerminal = true
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("附件与更多操作")

                TextField("输入消息或 /shell 命令…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($composerFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(.thinMaterial,
                                in: RoundedRectangle(cornerRadius: 20,
                                                     style: .continuous))

                Button {
                    if voiceOn {
                        voiceSession.stop()
                        voiceOn = false
                    } else {
                        configureVoice()
                        voiceOn = true
                        voiceSession.start()
                    }
                } label: {
                    Image(systemName: voiceOn
                          ? "waveform.circle.fill" : "waveform.circle")
                        .font(.system(size: 28))
                        .foregroundStyle(voiceOn ? Color.accentColor : .secondary)
                }
                .accessibilityLabel(voiceOn ? "结束语音" : "语音边听边干")

                Button {
                    if isRunningHere {
                        store.stopStreaming(in: sessionID)
                    } else {
                        let textToSend = draft
                        let attachments = pending
                        draft = ""
                        pending = []
                        exitSelection()
                        store.sendMessage(in: sessionID, text: textToSend,
                                          attachments: attachments)
                    }
                } label: {
                    Image(systemName: isRunningHere ? "stop.fill" : "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(sendButtonColor, in: Circle())
                }
                .disabled(!isRunningHere
                          && draft.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty
                          && pending.isEmpty)
                .accessibilityLabel(isRunningHere ? "停止" : "发送")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(.bar)
    }

    private var sendButtonColor: Color {
        if isRunningHere { return .red }
        let empty = draft.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty && pending.isEmpty
        return empty ? Color(.systemGray3) : .accentColor
    }

    // MARK: - Attachment intake (AttachmentPipeline, serial)

    private var stagedInlineBytes: Int {
        pending.compactMap { $0.imageData?.count }.reduce(0, +)
    }

    private var stagedTotalBytes: Int {
        pending.map { $0.record.sizeBytes }.reduce(0, +)
    }

    private func appendResult(
        _ result: Result<PendingAttachment, AttachmentIntakeError>) {
        switch result {
        case .success(let item):
            pending.append(item)
            if let note = item.note { attachError = note }
        case .failure(let rejection):
            attachError = rejection.userMessage
        }
    }

    private func processPhotos(_ items: [PhotosPickerItem]) {
        Task {
            for item in items {
                let inline = stagedInlineBytes
                let count = pending.count
                let total = stagedTotalBytes
                if let movie = try? await item.loadTransferable(
                    type: PickedMovieFile.self) {
                    let result = await store.stageAttachment(
                        fileAt: movie.url, currentInlineBytes: inline,
                        currentCount: count, currentTotalBytes: total)
                    appendResult(result)
                } else if let image = try? await item.loadTransferable(
                    type: PickedImageFile.self) {
                    let result = await store.stageAttachment(
                        fileAt: image.url, currentInlineBytes: inline,
                        currentCount: count, currentTotalBytes: total)
                    appendResult(result)
                } else {
                    attachError = "照片读取失败，未添加。"
                }
            }
        }
    }

    private func processFiles(_ urls: [URL]) {
        Task {
            for url in urls {
                let inline = stagedInlineBytes
                let count = pending.count
                let total = stagedTotalBytes
                let result = await store.stageAttachment(
                    fileAt: url, currentInlineBytes: inline,
                    currentCount: count, currentTotalBytes: total)
                appendResult(result)
            }
        }
    }

    private func processData(_ data: Data, name: String, kind: String) {
        let inline = stagedInlineBytes
        let count = pending.count
        let total = stagedTotalBytes
        Task {
            let result = await store.stageAttachment(
                data: data, name: name, kind: kind,
                currentInlineBytes: inline, currentCount: count,
                currentTotalBytes: total)
            appendResult(result)
        }
    }
}


extension ChatView {
    /// Inject v2 state into the retained Gemini Live session:
    /// Gemini provider key, tool declarations, tool execution.
    func configureVoice() {
        let store = self.store
        voiceSession.geminiKeyProvider = {
            let ordered = store.providers.sorted {
                $0.id == store.activeProviderID
                    && $1.id != store.activeProviderID
            }
            for provider in ordered {
                let hay = (provider.baseURL + " " + provider.model
                           + " " + provider.name).lowercased()
                guard hay.contains("gemini")
                        || hay.contains("generativelanguage")
                else { continue }
                let key = KeychainStore.loadAPIKey(for: provider.id)
                if !key.isEmpty { return key }
            }
            return nil
        }
        voiceSession.toolDeclarationsProvider = {
            ToolEngine.registry
                .filter { $0.name != "ask_user" }
                .map { tool in
                    ["name": tool.name,
                     "description": tool.description,
                     "parameters": VoiceLiveSession.geminiSchema(
                         tool.parametersSchema)]
                }
        }
        let sessionID = self.sessionID
        voiceSession.executeTool = { name, argumentsJSON in
            let outcome = await ToolEngine.shared.executeRealTool(
                name: name, argumentsJSON: argumentsJSON)
            if !outcome.imagePaths.isEmpty {
                store.appendToolImages(
                    sessionID: sessionID,
                    imagePaths: outcome.imagePaths)
            }
            return (text: outcome.text, isError: outcome.isError)
        }
        voiceSession.onVoiceTurn = { userText, modelText in
            store.appendVoiceTurn(sessionID: sessionID,
                                  userText: userText,
                                  modelText: modelText)
        }
    }
}
