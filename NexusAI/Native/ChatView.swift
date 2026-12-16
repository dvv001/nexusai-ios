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
    /// Attachment jobs queued or running (fix 15): a counter, not a
    /// Bool, so overlapping batches cannot clear each other's flag
    /// and re-enable send mid-processing.
    @State private var attachJobs = 0
    /// Serial chain: each batch waits for the previous one, so the
    /// inline-image budget is always recomputed against settled
    /// `pending` instead of a stale snapshot.
    @State private var attachChain: Task<Void, Never>? = nil
    private var processing: Bool { attachJobs > 0 }
    /// Sandbox-image previews per message, recomputed only when the
    /// message list changes — never per row / per streaming tick
    /// (fix 35).
    @State private var previewCache: [String: [String]] = [:]
    /// Context-estimate chars for persisted messages (fix 35);
    /// streaming chars are added on top in `subtitle`.
    @State private var baseContextChars = 0
    /// True while the message list is stuck to the bottom; only
    /// then does streaming auto-scroll (fix 33).
    @State private var pinnedToBottom = true
    @State private var scrollDragging = false
    @State private var lastMessageCount = 0
    @State private var didInitialScroll = false
    /// Measured input-bar height so the + panel anchors to it
    /// instead of a hardcoded offset (fix 34).
    @State private var inputBarHeight: CGFloat = 64
    @State private var lastNavAt = Date.distantPast
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var showFileImporter = false
    @State private var showPhotosPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var showAttachPanel = false
    @State private var showVoiceLive = false
    @StateObject private var voiceSession = VoiceLiveSession()
    @State private var alertMessage: String? = nil
    @State private var quoting: ChatMessage? = nil
    /// Inline passage-selection mode (build 27): the message
    /// whose text is currently a selectable UITextView in place,
    /// Muse-style — no separate 选取 page. Nil = normal bubbles.
    @State private var selectingMessageId: String? = nil
    @StateObject private var selection = InlineSelectionController()
    @State private var deleteCandidate: ChatMessage? = nil
    /// Custom long-press action panel target (build 26). Replaces
    /// .contextMenu: ControlGroup inside a context menu scattered
    /// the 7 reaction emojis vertically over half the screen on
    /// device, so the panel is drawn by hand instead.
    @State private var actionTarget: MessageActionTarget? = nil
    @StateObject private var speaker = MessageSpeaker()
    @FocusState private var inputFocused: Bool

    private var session: ChatSession? { store.session(id: sessionId) }
    private var messages: [ChatMessage] { session?.messages ?? [] }

    /// Fix 13: the engine's streaming state belongs to ONE session.
    /// Gate every running UI (streaming bubble, stop button,
    /// mutation lock) on the running session so session B never
    /// shows session A's stream and B's stop key cannot stop A.
    /// Uses isRunning(sessionId:) / runningSessionKey, NOT the
    /// UUID runningSessionId: legacy/imported session ids are not
    /// UUIDs, and the UUID gate silently read "not running here"
    /// for them (no stream, no stop, mutation lock open).
    private var isRunningHere: Bool {
        engine.isRunning(sessionId: sessionId)
    }
    private var isRunningElsewhere: Bool {
        engine.isRunning && !isRunningHere
    }

    var body: some View {
        mainContent
            .animation(.easeOut(duration: 0.18), value: showAttachPanel)
            .animation(.easeOut(duration: 0.18), value: showVoiceLive)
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
            .background { deleteAlertAnchor }
            .overlay { messageActionOverlay }
            .overlay(alignment: .top) { selectionToolbar }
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
            .onAppear { refreshDerivedCaches() }
            .onChange(of: messages) { _ in
                refreshDerivedCaches()
                // Selected message deleted / session swapped under
                // selection mode: exit instead of pointing at a
                // row that no longer exists.
                if let id = selectingMessageId,
                   !messages.contains(where: { $0.id == id }) {
                    endSelection()
                }
            }
            // Focusing the composer or opening the attach panel
            // means the user moved on from picking a passage.
            .onChange(of: inputFocused) { focused in
                if focused { endSelection() }
            }
            .onChange(of: showAttachPanel) { shown in
                if shown { endSelection() }
            }
            .onChange(of: isRunningHere) { running in
                // A finished turn may have produced image files the
                // preview scan could not see while it was running.
                if !running { refreshDerivedCaches() }
            }
            .onDisappear {
                speaker.stop()
                // Leaving the chat (terminal/settings/external
                // prompt pushed above) ends selection: the
                // UITextView must not stay first responder under
                // the pushed page, fighting its keyboard, and
                // returning to a stale toolbar whose row was
                // recycled meanwhile reads as broken.
                endSelection()
            }
    }

    /// Recompute per-message preview paths + context size once per
    /// message-list change (fix 35), not inside row bodies.
    private func refreshDerivedCaches() {
        previewCache = Self.previewPaths(in: messages)
        var chars = 0
        for message in messages {
            chars += message.text.count
            for call in message.toolCalls {
                chars += call.argumentsJSON.count
                chars += call.resultPreview?.count ?? 0
            }
        }
        baseContextChars = chars
    }

    /// Sandbox images to preview per message: tool-result image
    /// attachments plus image paths mentioned in tool/assistant
    /// text (covers build-24 sessions). Deduped per turn and
    /// pinned to the turn's final message (build 27).
    private static func previewPaths(
        in messages: [ChatMessage]) -> [String: [String]] {
        // Build 27: group by turn (split on user messages). Within
        // a turn every produced/mentioned image is shown ONCE,
        // attached to the turn's final assistant message when one
        // exists after the last tool result — previously the
        // preview stayed on the tool row and the final reply
        // ("截图已显示") pushed it off-screen, so the user saw
        // the claim but no picture. While the turn is still
        // running (no final message yet) previews sit on the
        // producing tool row and move down when the final lands.
        var out: [String: [String]] = [:]
        var turn: [ChatMessage] = []
        func flushTurn() {
            guard !turn.isEmpty else { return }
            defer { turn = [] }
            var seen = Set<String>()
            var ordered: [(message: ChatMessage, paths: [String])] = []
            for message in turn {
                var paths = message.attachments
                    .filter { $0.kind == "image" }
                    .map { $0.guestPath }
                paths += AgentTools.existingImagePaths(in: message.text)
                let fresh = paths.filter { seen.insert($0).inserted }
                if !fresh.isEmpty {
                    ordered.append((message, fresh))
                }
            }
            guard !ordered.isEmpty else { return }
            let lastToolIndex = turn.lastIndex {
                $0.role == "tool"
            } ?? -1
            let finalAssistant = turn.enumerated().last {
                $0.offset > lastToolIndex
                    && $0.element.role == "assistant"
                    && !$0.element.text
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty
            }?.element
            if let finalAssistant {
                out[finalAssistant.id] = ordered.flatMap { $0.paths }
            } else {
                for entry in ordered {
                    out[entry.message.id] = entry.paths
                }
            }
        }
        for message in messages {
            if message.role == "user" {
                flushTurn()
            } else {
                turn.append(message)
            }
        }
        flushTurn()
        return out
    }

    private var mainContent: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                VStack(spacing: 0) {
                    messageList
                    if showVoiceLive {
                        // Compact voice bar above the input bar;
                        // chat stays visible/scrollable (build 30
                        // sheet covered the conversation).
                        VoiceLiveBar(session: voiceSession) {
                            showVoiceLive = false
                        }
                        .transition(.move(edge: .bottom)
                            .combined(with: .opacity))
                    }
                    if store.activeProvider() == nil {
                        providerBanner
                    }
                    inputBar
                }
                if showAttachPanel {
                    attachOverlay(available: geo.size)
                }
            }
        }
    }

    /// Fix 34: the + panel anchors to the measured input-bar height
    /// and caps its height to the space actually available (small
    /// screens / landscape scroll instead of clipping).
    @ViewBuilder
    private func attachOverlay(available: CGSize) -> some View {
        Color.black.opacity(0.001)
            .ignoresSafeArea()
            .onTapGesture { showAttachPanel = false }
        attachPanel(maxHeight: max(150, available.height
                                   - inputBarHeight - 24),
                    width: min(232, available.width - 24))
            .padding(.leading, 12)
            .padding(.bottom, inputBarHeight + 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Dimmed backdrop + centered action panel. Tapping anywhere
    /// outside the panel dismisses it.
    @ViewBuilder
    private var messageActionOverlay: some View {
        if let target = actionTarget {
            GeometryReader { geo in
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture { dismissActionPanel() }
                    // Fix 31: read the message and the mutation lock
                    // LIVE at render time, not from the long-press
                    // snapshot — a turn starting/stopping while the
                    // panel is up updates the panel immediately.
                    MessageActionPanel(
                        message: messages.first {
                            $0.id == target.message.id
                        } ?? target.message,
                        full: target.full,
                        canMutate: !isRunningHere,
                        isSpeaking: speaker.isSpeaking,
                        maxHeight: max(200, geo.size.height - 48),
                        maxWidth: min(340, geo.size.width - 32)
                    ) { action in
                        handleMessageAction(action, target: target)
                    }
                    // Scale only, no opacity: a fading panel let
                    // chat text show through the preview card
                    // mid-animation (build 27 video).
                    .transition(.scale(scale: 0.92))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Floating bar while inline selection is active: copy the
    /// picked passage, select all, or finish. The system edit
    /// menu on the text itself (long-press) also works.
    @ViewBuilder
    private var selectionToolbar: some View {
        if selectingMessageId != nil {
            HStack(spacing: 4) {
                Text("拖动手柄选段")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.leading, 10)
                Button(selection.copied ? "已复制" : "复制所选") {
                    selection.copySelected()
                }
                .font(.subheadline.weight(.semibold))
                .disabled(!selection.hasSelection)
                Button("全选") { selection.selectAll() }
                    .font(.subheadline)
                Button("完成") { endSelection() }
                    .font(.subheadline.weight(.semibold))
                    .padding(.trailing, 6)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 6)
            .background(Color(.secondarySystemBackground))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(
                Color.primary.opacity(0.10), lineWidth: 1))
            .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func endSelection() {
        guard selectingMessageId != nil else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            selectingMessageId = nil
        }
        selection.detach()
    }

    private func presentActionPanel(_ message: ChatMessage,
                                    full: Bool) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        inputFocused = false
        showAttachPanel = false
        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
            actionTarget = MessageActionTarget(
                message: message, full: full)
        }
    }

    private func dismissActionPanel() {
        withAnimation(.easeOut(duration: 0.18)) {
            actionTarget = nil
        }
    }

    /// Text the panel actions act on (copy/share/speak): the raw
    /// message text, or attachment names for attachment-only rows.
    private func actionText(_ message: ChatMessage) -> String {
        if !message.text.isEmpty { return message.text }
        return message.attachments.map { $0.name }
            .joined(separator: "\n")
    }

    private func handleMessageAction(_ action: MessageAction,
                                     target: MessageActionTarget) {
        // The panel stays hittable through its scale-out
        // transition; a rapid double tap would otherwise run
        // the action twice (reaction toggles back off, 朗读
        // starts then stops). First tap clears actionTarget
        // via dismissActionPanel, so later taps land here.
        guard actionTarget != nil else { return }
        // Fix 31: re-read the live message and re-check the
        // mutation lock at execution time; the snapshot taken at
        // long-press may be stale by the time the user taps.
        let message = messages.first { $0.id == target.message.id }
            ?? target.message
        dismissActionPanel()
        switch action {
        case .react(let emoji):
            guard !isRunningHere else {
                alertMessage = "正在生成，结束后再加表情。"
                return
            }
            store.toggleReaction(sessionId: sessionId,
                                 messageId: message.id,
                                 emoji: emoji)
        case .reply:
            quoting = message
            inputFocused = true
        case .copy:
            UIPasteboard.general.string = actionText(message)
        case .select:
            // Inline selection (build 27): no page jump — the
            // message itself becomes selectable in place once
            // the panel has dismissed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                // The user may have moved on inside the delay:
                // tapped the composer (keyboard up — entering
                // selection would steal first responder and
                // desync @FocusState), opened the attach panel,
                // long-pressed another row (new panel up), or
                // the message was deleted. Entering selection
                // then would fight that state or point the
                // toolbar at a row that no longer exists.
                guard actionTarget == nil, !inputFocused,
                      !showAttachPanel,
                      messages.contains(where: {
                          $0.id == message.id
                      }) else { return }
                selection.reset()
                withAnimation(.easeOut(duration: 0.18)) {
                    selectingMessageId = message.id
                }
            }
        case .share:
            let text = actionText(message)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                presentShareSheet(text)
            }
        case .speak:
            speaker.toggle(actionText(message))
        case .delete:
            guard !isRunningHere else {
                alertMessage = "正在生成，结束后再删除。"
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                deleteCandidate = message
            }
        }
    }

    /// UIKit share sheet (ShareLink cannot live in the hand-drawn
    /// panel: removing the panel would cancel its presentation).
    private func presentShareSheet(_ text: String) {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let scene = scenes.first {
            $0.activationState == .foregroundActive
        } ?? scenes.first
        guard let root = scene?.windows
            .first(where: { $0.isKeyWindow })?.rootViewController
        else { return }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        let sheet = UIActivityViewController(
            activityItems: [text], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(
                x: top.view.bounds.midX, y: top.view.bounds.midY,
                width: 0, height: 0)
        }
        top.present(sheet, animated: true)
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
                    // Fix 55: user cancellation is not an error.
                    let nsError = error as NSError
                    if nsError.domain == NSCocoaErrorDomain
                        && nsError.code == NSUserCancelledError {
                        return
                    }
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
                        // The picker owns `url` and may delete the
                        // temp movie as soon as the cover dismisses,
                        // while processFiles only enqueues on the
                        // serial attach chain — copy synchronously
                        // to our own staging BEFORE dismissing, and
                        // delete the staging copy after processing.
                        let ext = url.pathExtension.isEmpty
                            ? "mov" : url.pathExtension
                        let staging = FileManager.default
                            .temporaryDirectory
                            .appendingPathComponent(
                                "camera-movie-\(UUID().uuidString).\(ext)")
                        do {
                            try FileManager.default.copyItem(
                                at: url, to: staging)
                        } catch {
                            showCamera = false
                            alertMessage = "视频未能添加，请重试。"
                            return
                        }
                        showCamera = false
                        processFiles([staging],
                                     deleteAfterProcessing: true)
                    },
                    onCancel: { showCamera = false })
                    .ignoresSafeArea()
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
            // Fix 31: a turn may have started while the alert was
            // up; deleting now would be clobbered by the engine's
            // session copy.
            guard !isRunningHere else {
                deleteCandidate = nil
                // Alert-after-alert: present only once the delete
                // alert has finished dismissing, or SwiftUI
                // drops the second one.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.4) {
                    alertMessage = "正在生成，结束后再删除。"
                }
                return
            }
            // Deleting an assistant message also deletes its tool
            // results (Store.deleteMessage); their attachment
            // files are orphans too, not just the target's.
            let callIds = Set(target.toolCalls.map { $0.id })
            var orphanRefs = target.attachments
            for message in messages
            where message.role == "tool"
                && callIds.contains(message.toolCallId ?? "") {
                orphanRefs += message.attachments
            }
            store.deleteMessage(sessionId: sessionId,
                                messageId: target.id)
            if quoting?.id == target.id {
                quoting = nil
            }
            // Fix 52: remove inbox files no remaining message in
            // any session references.
            nxRemoveUnreferencedInboxFiles(
                orphanRefs, sessions: store.sessions,
                alsoReferenced: pending.map { $0.ref })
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
        let streaming = isRunningHere ? engine.streamingText.count : 0
        return (baseContextChars + streaming) / 2
    }

    // MARK: - Messages

    private var messageList: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if messages.isEmpty && !isRunningHere {
                            welcome
                        }
                        // Preview map computed once per message-list
                        // change and passed in (fix 35) — rows never
                        // rescan the conversation.
                        let previews = previewCache
                        ForEach(messages) { message in
                            MessageView(
                                message: message,
                                previewPaths: previews[message.id] ?? [],
                                isSelecting: selectingMessageId
                                    == message.id,
                                selectionActive:
                                    selectingMessageId != nil,
                                selection: selection,
                                onLongPress: {
                                    // Long-pressing another row
                                    // while selecting: leave
                                    // selection mode, then panel.
                                    // (Long-press on the selected
                                    // text itself is consumed by
                                    // the UITextView for word
                                    // picking and never lands here.)
                                    if selectingMessageId != nil {
                                        endSelection()
                                    }
                                    presentActionPanel($0, full: $1)
                                })
                                .id(message.id)
                                // Tapping any OTHER row exits
                                // selection mode. Simultaneous +
                                // masked off unless selecting, so
                                // pills / image previews keep
                                // their taps in normal mode.
                                .simultaneousGesture(
                                    TapGesture().onEnded {
                                        if selectingMessageId != nil,
                                           selectingMessageId
                                               != message.id {
                                            endSelection()
                                        }
                                    },
                                    including: selectingMessageId != nil
                                        && selectingMessageId
                                            != message.id
                                        ? .all : .none)
                        }
                        if isRunningHere {
                            streamingView
                        }
                        Color.clear.frame(height: 1).id("chat-bottom")
                            .background(GeometryReader { geo in
                                Color.clear.preference(
                                    key: ChatBottomKey.self,
                                    value: geo.frame(
                                        in: .named("chatScroll")).minY)
                            })
                    }
                    // Blank-area tap exits selection. The
                    // ScrollView tap gesture is masked off while
                    // selecting (taps on the text itself place
                    // the cursor), so blank space needs its own
                    // catcher behind the rows: row contentShapes
                    // cover the rows, gaps and the area below a
                    // short list (minHeight stretches the stack
                    // to the viewport; the bottom sentinel stays
                    // at the content end) hit this instead.
                    .frame(minHeight: max(
                               0, scrollViewportHeight - 28),
                           alignment: .top)
                    .background {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectingMessageId != nil {
                                    endSelection()
                                }
                            }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .coordinateSpace(name: "chatScroll")
                .background(GeometryReader { geo in
                    Color.clear
                        .onAppear { scrollViewportHeight = geo.size.height }
                        .onChange(of: geo.size.height) {
                            scrollViewportHeight = $0
                        }
                })
                .scrollDismissesKeyboard(.interactively)
                // Tap anywhere in the message area (blank space or
                // a message) dismisses the keyboard. Simultaneous,
                // so tool pills / image previews keep their taps
                // and long-press still opens the action panel;
                // masked off in selection mode, where taps belong
                // to the selectable text and exiting selection.
                .simultaneousGesture(
                    TapGesture().onEnded {
                        if selectingMessageId == nil {
                            inputFocused = false
                        }
                    },
                    including: selectingMessageId == nil
                        ? .all : .none)
                // Fix 33: dragging down (reading history) unpins;
                // reaching the bottom again re-pins via the
                // sentinel preference below. Content growth alone
                // never unpins, so streaming follow is stable.
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            scrollDragging = true
                            if value.translation.height > 24 {
                                pinnedToBottom = false
                            }
                        }
                        .onEnded { _ in scrollDragging = false })
                .onPreferenceChange(ChatBottomKey.self) { minY in
                    // Not while dragging: the sentinel moving
                    // through the threshold mid-drag would
                    // re-pin and yank the list back down.
                    if !scrollDragging, scrollViewportHeight > 0,
                       minY <= scrollViewportHeight + 60 {
                        pinnedToBottom = true
                    }
                }
                .onChange(of: messages.count) { count in
                    // Only arrivals scroll: a deletion shrinking
                    // the list must not yank a reader of history
                    // to the bottom. Own send always jumps; other
                    // arrivals only follow when pinned (fix 33).
                    let grew = count > lastMessageCount
                    lastMessageCount = count
                    guard grew else { return }
                    if messages.last?.role == "user" {
                        pinnedToBottom = true
                        scrollToBottom(proxy)
                    } else if pinnedToBottom {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: isRunningHere) { running in
                    if running && pinnedToBottom {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: selectingMessageId) { id in
                    // Keep the whole selectable message in view:
                    // the floating toolbar covers the top, and a
                    // long reply's lower half must be reachable
                    // for handle dragging.
                    guard let id else { return }
                    pinnedToBottom = false
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.1) {
                        // Selection may have ended (or moved)
                        // inside the delay; don't yank the list
                        // to a row the user already left.
                        guard selectingMessageId == id else {
                            return
                        }
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
                .onChange(of: engine.streamingText.count / 400) { _ in
                    if isRunningHere && pinnedToBottom {
                        scrollToBottom(proxy)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(
                    for: UIResponder.keyboardWillShowNotification)) { _ in
                    // Fix 33: keyboard shrinking the viewport keeps
                    // a pinned list glued to the bottom.
                    guard pinnedToBottom else { return }
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.35) {
                        // Re-check: user may have unpinned since.
                        if pinnedToBottom { scrollToBottom(proxy) }
                    }
                }
                .onAppear {
                    // First entry only: returning from terminal /
                    // settings pushed above this chat must keep
                    // the reading position, not jump to bottom.
                    lastMessageCount = messages.count
                    guard !didInitialScroll else { return }
                    didInitialScroll = true
                    pinnedToBottom = true
                    scrollToBottom(proxy, animated: false)
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.15) {
                        scrollToBottom(proxy, animated: false)
                    }
                }
                if !pinnedToBottom {
                    Button {
                        pinnedToBottom = true
                        scrollToBottom(proxy)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.primary)
                            .frame(width: 34, height: 34)
                            .background(Color(.secondarySystemBackground))
                            .clipShape(Circle())
                            .shadow(color: .black.opacity(0.2),
                                    radius: 6, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 14)
                    .padding(.bottom, 10)
                    .accessibilityLabel("回到底部")
                }
            }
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
                    // Deferred one runloop turn: the message
                    // area's simultaneous tap-to-dismiss-keyboard
                    // gesture also recognizes this tap, and its
                    // onEnded order vs the button action is not
                    // guaranteed — focusing synchronously could
                    // be undone by the dismissal landing after.
                    DispatchQueue.main.async {
                        inputFocused = true
                    }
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
                StreamingMarkdownText(text: engine.streamingText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var providerBanner: some View {
        Button {
            pushRoute(.settings)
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
            if speaker.isSpeaking {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundColor(.accentColor)
                    Text("正在朗读")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("停止朗读") { speaker.stop() }
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 4)
            }
            if isRunningElsewhere {
                Text("另一对话正在生成，草稿会保留，结束后可发送。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            if let quoting {
                quoteBar(quoting)
            }
            if !pending.isEmpty || processing {
                chipsRow
            }
            HStack(alignment: .bottom, spacing: 10) {
                attachMenu
                inputField
                voiceLiveButton
                sendOrStopButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { inputBarHeight = geo.size.height }
                .onChange(of: geo.size.height) {
                    inputBarHeight = $0
                }
        })
    }

    /// Fix 56: one navigation push per tap burst — a double tap
    /// must not stack the same route twice.
    private func pushRoute(_ route: NXRoute) {
        let now = Date()
        guard path.last != route,
              now.timeIntervalSince(lastNavAt) > 0.6 else { return }
        lastNavAt = now
        path.append(route)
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

    /// 真·边听边干 (Gemini Live): tap to toggle the always-on
    /// voice bar above the input bar; no press-and-hold, no sheet.
    private var voiceLiveButton: some View {
        Button {
            if showVoiceLive {
                voiceSession.stop()
                showVoiceLive = false
            } else {
                inputFocused = false
                showVoiceLive = true
                voiceSession.start()
            }
        } label: {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 32))
                .foregroundColor(showVoiceLive
                                 ? .red : .accentColor)
        }
        .accessibilityLabel("语音模式，边听边干")
    }

    @ViewBuilder
    private var sendOrStopButton: some View {
        // Fix 13: stop only for THIS session's turn; another
        // session's turn leaves a disabled send (draft kept).
        if isRunningHere {
            Button {
                // Session-scoped: a turn that changed between
                // render and tap must not be stopped by this key.
                engine.stop(sessionId: sessionId)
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
        !processing && !engine.isRunning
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

    @State private var attachPanelContentHeight: CGFloat = 241

    private func attachPanel(maxHeight: CGFloat,
                             width: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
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
        .background(GeometryReader { geo in
            Color.clear.preference(key: NXContentHeightKey.self,
                                   value: geo.size.height)
        })
        }
        .onPreferenceChange(NXContentHeightKey.self) { height in
            if height > 0 { attachPanelContentHeight = height }
        }
        .frame(width: width)
        .frame(height: min(attachPanelContentHeight, maxHeight))
        // Opaque solid fill (build 26): the grouped background let
        // message text show through on device and collide with the
        // menu rows. secondarySystemBackground is fully opaque in
        // both appearances; border + shadow lift it off the chat.
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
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
        // Panel rows stay hittable through the move-out
        // transition; a double tap must not queue the action
        // (picker/browser) twice.
        guard showAttachPanel else { return }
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
                pushRoute(.terminal)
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
            if let data = item.imageData {
                // ImageIO thumbnail decoded once + cached (fix 35),
                // not a full decode on every body pass.
                NXDataThumbnail(data: data, cacheKey: item.id.uuidString)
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
                // Staged-but-unsent file: delete it so removing a
                // chip never leaves an inbox orphan (fix 52) —
                // unless another still-pending chip references the
                // same inbox file, which sessions alone don't show.
                nxRemoveUnreferencedInboxFiles(
                    [item.ref], sessions: store.sessions,
                    alsoReferenced: pending.map { $0.ref })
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
        let staged = pending
        let attachments = staged.map { $0.ref }
        // Agent.run takes images: [Data] (no [Data?] support), and
        // its inline flags are indexed by image-attachment ordinal.
        // compactMap{imageData} shifted every later flag onto the
        // wrong attachment when an earlier image was file-only
        // (over budget / GIF / WebP). Keep one entry per image
        // attachment, in order: a file-only image gets an over-cap
        // placeholder, which the engine's cap check always skips
        // (flag = not inlined, never sent on the wire) while later
        // smaller images can still ride. One shared placeholder
        // (copy-on-write) sized against the bytes already accepted
        // ahead of the first gap; later gaps need no more than that.
        let images: [Data] = {
            var acceptedBytes = 0
            var placeholder: Data? = nil
            return staged.compactMap { item in
                guard item.ref.kind == "image" else { return nil }
                if let data = item.imageData, !data.isEmpty {
                    if acceptedBytes + data.count
                        <= AttachProcessor.inlineCapBytes {
                        acceptedBytes += data.count
                    }
                    return data
                }
                if placeholder == nil {
                    placeholder = Data(
                        count: AttachProcessor.inlineCapBytes
                            - acceptedBytes + 1)
                }
                return placeholder
            }
        }()
        let quote = quoting
        // Attachment-only quoted message: quote its file names,
        // an empty quoteText renders as no quote at all.
        let quoteText: String? = {
            guard let quote else { return nil }
            if !quote.text.isEmpty { return quote.text }
            let names = quote.attachments.map { $0.name }
                .joined(separator: "、")
            return names.isEmpty ? nil : "附件：\(names)"
        }()
        input = ""
        pending = []
        quoting = nil
        inputFocused = false
        // Sending moves on from passage picking; otherwise the
        // toolbar stays up while the list jumps to the bottom
        // and the selected row is recycled out from under it.
        endSelection()
        let userText = text.isEmpty ? "请查看我发的附件。" : text
        Task { @MainActor in
            let accepted = await engine.run(
                sessionId: sessionId,
                userText: userText,
                attachments: attachments,
                images: images,
                quoteText: quoteText,
                quoteRole: quote?.role)
            // Fix 12/13: run() returns false when its busy guard
            // rejects the send (another session won the race).
            // Trust the return value over a message-count delta:
            // an accepted turn whose messages were deleted
            // mid-run is not a dropped send. Restore the draft
            // instead of losing it silently.
            if !accepted {
                if input.isEmpty { input = text }
                if pending.isEmpty { pending = staged }
                if quoting == nil { quoting = quote }
                alertMessage = "另一对话正在生成，这条没发出去，草稿已恢复。"
            }
        }
    }

    // MARK: - Attachment intake (fixes 6/15/52)
    //
    // Batches run on a serial chain with a job counter. The inline
    // budget and staged count are recomputed from live `pending`
    // before every item (never a snapshot taken at enqueue time),
    // limits come from AttachProcessor.validate/saveResult, and
    // every rejection surfaces its userMessage in the alert —
    // nothing is silently truncated or dropped.

    private func enqueueAttachJob(
        _ job: @escaping @MainActor () async -> Void) {
        attachJobs += 1
        let previous = attachChain
        attachChain = Task { @MainActor in
            await previous?.value
            await job()
            attachJobs -= 1
        }
    }

    private var currentInlineBytes: Int {
        pending.compactMap { $0.imageData?.count }.reduce(0, +)
    }

    /// Staged bytes already in `pending`, for the per-message
    /// total cap (AttachProcessor.maxTotalBytesPerMessage).
    /// Recomputed live per item, like the inline budget.
    private var currentTotalBytes: Int {
        pending.reduce(0) { $0 + $1.ref.sizeBytes }
    }

    /// Append one processed attachment, rechecking the inline
    /// budget against live state. Over-budget images are demoted
    /// to file-only with an explicit note, never silently.
    private func appendPending(_ item: PendingAttachment) {
        var item = item
        if let data = item.imageData,
           currentInlineBytes + data.count
               > AttachProcessor.inlineCapBytes {
            item.imageData = nil
            item.note = "图片超出内联预算，仅作为文件发送"
        }
        pending.append(item)
    }

    private func showAttachRejections(_ messages: [String]) {
        guard !messages.isEmpty else { return }
        // Dedupe identical reasons (e.g. count cap hit by a batch).
        var seen = Set<String>()
        let unique = messages.filter { seen.insert($0).inserted }
        let text = unique.prefix(4).joined(separator: "\n")
        if let existing = alertMessage, !existing.isEmpty {
            alertMessage = existing + "\n" + text
        } else {
            alertMessage = text
        }
    }

    /// `deleteAfterProcessing`: the urls are our own staging
    /// copies (camera movie), removed once the job has copied
    /// them into the inbox — never set for user-picked files.
    private func processFiles(_ urls: [URL],
                              deleteAfterProcessing: Bool = false) {
        guard !urls.isEmpty else { return }
        enqueueAttachJob {
            var rejections: [String] = []
            for url in urls {
                // Live count/budget per item (fix 15).
                let inlineBytes = currentInlineBytes
                let count = pending.count
                let totalBytes = currentTotalBytes
                let result = await Task.detached(priority: .userInitiated) {
                    AttachProcessor.saveResult(
                        fileAt: url, currentInlineBytes: inlineBytes,
                        currentCount: count,
                        currentTotalBytes: totalBytes)
                }.value
                switch result {
                case .success(let item):
                    appendPending(item)
                case .failure(let rejection):
                    rejections.append(rejection.userMessage)
                }
            }
            if deleteAfterProcessing {
                for url in urls {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            showAttachRejections(rejections)
        }
    }

    private func processData(_ data: Data, name: String, kind: String) {
        enqueueAttachJob {
            let inlineBytes = currentInlineBytes
            let count = pending.count
            let totalBytes = currentTotalBytes
            let result = await Task.detached(priority: .userInitiated) {
                AttachProcessor.saveResult(
                    data: data, suggestedName: name, kind: kind,
                    currentInlineBytes: inlineBytes,
                    currentCount: count,
                    currentTotalBytes: totalBytes)
            }.value
            switch result {
            case .success(let item):
                appendPending(item)
            case .failure(let rejection):
                showAttachRejections([rejection.userMessage])
            }
        }
    }

    private func processPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        enqueueAttachJob {
            var rejections: [String] = []
            for item in items {
                // Fix 6/52: validate the count BEFORE loading any
                // bytes, so an over-limit pick costs no transfer.
                if let rejection = AttachProcessor.validate(
                    byteCount: 0, currentCount: pending.count,
                    currentTotalBytes: currentTotalBytes) {
                    rejections.append(rejection.userMessage)
                    continue
                }
                let type = item.supportedContentTypes.first
                let kind = AttachProcessor.kind(forUTType: type)
                let ext = type?.preferredFilenameExtension
                    ?? (kind == "video" ? "mov" : "jpg")
                // File-backed Transferable for both kinds (fix 6,
                // images included now): the system materializes a
                // file, we stage-copy it, and
                // AttachProcessor.saveResult(fileAt:) sniffs /
                // downsamples from disk — the whole image or movie
                // never loads into memory as Data.
                var staging: URL? = nil
                do {
                    if kind == "video" {
                        staging = try await item.loadTransferable(
                            type: PickedMovieFile.self)?.url
                    } else if kind == "image" {
                        staging = try await item.loadTransferable(
                            type: PickedImageFile.self)?.url
                    }
                } catch let rejection as AttachRejection {
                    // e.g. over the size cap: surface it. Falling
                    // back to Data would load the oversized file
                    // whole, defeating the cap.
                    rejections.append(rejection.userMessage)
                    continue
                } catch {
                    staging = nil  // fall through to Data fallback
                }
                if let staging {
                    let inlineBytes = currentInlineBytes
                    let count = pending.count
                    let totalBytes = currentTotalBytes
                    let result = await Task.detached(
                        priority: .userInitiated) {
                        AttachProcessor.saveResult(
                            fileAt: staging,
                            currentInlineBytes: inlineBytes,
                            currentCount: count,
                            currentTotalBytes: totalBytes)
                    }.value
                    try? FileManager.default.removeItem(at: staging)
                    switch result {
                    case .success(let pendingItem):
                        appendPending(pendingItem)
                    case .failure(let rejection):
                        rejections.append(rejection.userMessage)
                    }
                    continue
                }
                if kind == "video" {
                    rejections.append("有附件未能添加。")
                    continue
                }
                // Fallback: image file transfer unavailable/failed
                // (or a non-image/video kind) — original Data path.
                do {
                    guard let data = try await item
                        .loadTransferable(type: Data.self) else {
                        rejections.append("有附件未能添加。")
                        continue
                    }
                    // Size/count/space pre-check before processing.
                    if let rejection = AttachProcessor.validate(
                        byteCount: data.count,
                        currentCount: pending.count,
                        currentTotalBytes: currentTotalBytes) {
                        rejections.append(rejection.userMessage)
                        continue
                    }
                    let inlineBytes = currentInlineBytes
                    let count = pending.count
                    let totalBytes = currentTotalBytes
                    let name = "photo.\(ext)"
                    let result = await Task.detached(
                        priority: .userInitiated) {
                        AttachProcessor.saveResult(
                            data: data, suggestedName: name, kind: kind,
                            currentInlineBytes: inlineBytes,
                            currentCount: count,
                            currentTotalBytes: totalBytes)
                    }.value
                    switch result {
                    case .success(let pendingItem):
                        appendPending(pendingItem)
                    case .failure(let rejection):
                        rejections.append(rejection.userMessage)
                    }
                } catch {
                    rejections.append("有附件未能添加。")
                }
            }
            showAttachRejections(rejections)
        }
    }
}

/// Copy a PhotosPicker-materialized file to our own staging file
/// (the received file is only valid inside the importing closure),
/// size-checked against the Attach cap before copying.
private func nxStagePickedFile(at url: URL, prefix: String,
                               fallbackExt: String) throws -> URL {
    let size = (try? url.resourceValues(
        forKeys: [.fileSizeKey]))?.fileSize ?? 0
    if size > AttachProcessor.maxAttachmentBytes {
        throw AttachRejection.tooLarge(
            bytes: size,
            limit: AttachProcessor.maxAttachmentBytes)
    }
    let ext = url.pathExtension.isEmpty
        ? fallbackExt : url.pathExtension
    let staging = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "\(prefix)-\(UUID().uuidString).\(ext)")
    try FileManager.default.copyItem(at: url, to: staging)
    return staging
}

/// File-backed movie transfer for PhotosPicker (fix 6): the system
/// materializes the movie as a file, we copy it to a staging file,
/// and AttachProcessor copies it into the inbox. At no point is
/// the movie held in memory.
struct PickedMovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            PickedMovieFile(url: try nxStagePickedFile(
                at: received.file, prefix: "picked-movie",
                fallbackExt: "mov"))
        }
    }
}

/// File-backed image transfer for PhotosPicker: same staging as
/// the movie path, so a full-resolution photo is downsampled from
/// disk by AttachProcessor.saveResult(fileAt:) instead of being
/// loaded whole via loadTransferable(Data).
struct PickedImageFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { image in
            SentTransferredFile(image.url)
        } importing: { received in
            PickedImageFile(url: try nxStagePickedFile(
                at: received.file, prefix: "photo",
                fallbackExt: "jpg"))
        }
    }
}

// MARK: - Message rendering

private struct MessageView: View {
    let message: ChatMessage
    var previewPaths: [String] = []
    /// Inline selection mode for THIS row (build 27): its text
    /// swaps to a selectable UITextView in place.
    var isSelecting = false
    /// Selection mode is active somewhere in the list. While
    /// it is, row controls (tool pills, image previews,
    /// attachment chips) must not fire: tapping another row
    /// exits selection, and the same tap expanding a pill or
    /// opening the image viewer is a double action. The
    /// container long-press still works (panel entry).
    var selectionActive = false
    var selection: InlineSelectionController? = nil
    /// Long press opens the hand-drawn action panel in ChatView;
    /// `full` = user/assistant rows (reply + speak included),
    /// tool/system-note rows get the trimmed set, as before.
    var onLongPress: (ChatMessage, Bool) -> Void = { _, _ in }

    /// Text selection acts on: raw message text, or attachment
    /// names for attachment-only rows (same as panel actions).
    private var selectableText: String {
        if !message.text.isEmpty { return message.text }
        return message.attachments.map { $0.name }
            .joined(separator: "\n")
    }

    /// Selectable replacement for the row's text, styled to sit
    /// where the bubble text was. `onAccent` = white-on-blue
    /// user bubble.
    @ViewBuilder
    private func inlineSelection(onAccent: Bool = false) -> some View {
        if let selection {
            InlineSelectableText(
                markdown: selectableText,
                onAccent: onAccent,
                controller: selection)
        }
    }

    /// Subtle frame marking the row in selection mode.
    private var selectionFrame: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .stroke(Color.accentColor.opacity(0.55), lineWidth: 1.5)
            .background(
                RoundedRectangle(cornerRadius: 14,
                                 style: .continuous)
                    .fill(Color.accentColor.opacity(0.06)))
            .padding(.horizontal, -8)
            .padding(.vertical, -6)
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
            if isSelecting {
                // The pill collapses its text; selection needs
                // the full result laid out in place.
                inlineSelection()
            } else {
                ToolResultPill(name: message.toolName ?? "工具",
                               text: message.text)
                    .allowsHitTesting(!selectionActive)
            }
            SandboxImagePreviews(paths: previewPaths)
                .allowsHitTesting(!selectionActive)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, reactionPadding)
        .background { if isSelecting { selectionFrame } }
        .overlay(alignment: .bottomLeading) { reactionBadge }
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.45) {
            onLongPress(message, false)
        }
    }

    private var systemNoteBody: some View {
        Group {
            if isSelecting {
                inlineSelection()
            } else {
                Text(message.text)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .background { if isSelecting { selectionFrame } }
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.45) {
            onLongPress(message, false)
        }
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

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    AttachmentChips(refs: message.attachments)
                        .allowsHitTesting(!selectionActive)
                }
                if !message.text.isEmpty || message.quoteText != nil
                    || isSelecting {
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
                            // No .textSelection in normal mode
                            // (build 26): selectable text swallows
                            // the long press, so the action panel
                            // would never open. Selection mode
                            // swaps in a UITextView in place.
                            if isSelecting {
                                inlineSelection(onAccent: true)
                            } else {
                                Text(message.text)
                                    .foregroundColor(.white)
                            }
                        } else if isSelecting {
                            // Attachment-only row: pick from the
                            // attachment names.
                            inlineSelection(onAccent: true)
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
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.45) {
                onLongPress(message, true)
            }
        }
    }

    private var assistantBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(message.toolCalls) { call in
                ToolCallPill(call: call)
                    .allowsHitTesting(!selectionActive)
            }
            if isSelecting {
                inlineSelection()
            } else if !message.text.isEmpty {
                MarkdownText(text: message.text)
            }
            SandboxImagePreviews(paths: previewPaths)
                .allowsHitTesting(!selectionActive)
            if !message.attachments.isEmpty {
                AttachmentChips(refs: message.attachments)
                    .allowsHitTesting(!selectionActive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, reactionPadding)
        .background { if isSelecting { selectionFrame } }
        .overlay(alignment: .bottomLeading) { reactionBadge }
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.45) {
            onLongPress(message, true)
        }
    }
}

/// What the long-press panel is acting on. Only identity + shape
/// are snapshotted (fix 31): the message contents and the
/// mutation lock are read live when the panel renders and again
/// when an action executes.
struct MessageActionTarget {
    let message: ChatMessage
    let full: Bool
}

enum MessageAction {
    case react(String)
    case reply
    case copy
    case select
    case share
    case speak
    case delete
}

/// Hand-drawn long-press panel (build 26), Muse-style: markdown
/// preview card, one compact horizontal reaction row, then the
/// action list. Opaque solid background so chat text behind it
/// never shows through.
private struct MessageActionPanel: View {
    let message: ChatMessage
    let full: Bool
    /// False while THIS session's turn runs: reaction/delete write
    /// the store directly and the engine would clobber them from
    /// its own session copy.
    let canMutate: Bool
    let isSpeaking: Bool
    let maxHeight: CGFloat
    let maxWidth: CGFloat
    let onAction: (MessageAction) -> Void
    @State private var contentHeight: CGFloat = 420

    static let reactionEmojis = ["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥"]

    /// Raw text the actions act on (attachment names when the
    /// message itself carries no text).
    private var actionText: String {
        if !message.text.isEmpty { return message.text }
        return message.attachments.map { $0.name }
            .joined(separator: "\n")
    }

    var body: some View {
        // Fix 34: scrollable + height-capped so small screens /
        // landscape never clip the action rows.
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                previewCard
                if canMutate {
                    Divider()
                    reactionRow
                }
                Divider()
                menuRows
            }
            // Opaque fill on the CONTENT itself, not just the
            // ScrollView frame: when the measured height lags
            // the real content height the frame background left
            // the preview area see-through (build 27 video).
            .background(Color(.secondarySystemBackground))
            .background(GeometryReader { geo in
                Color.clear.preference(
                    key: NXContentHeightKey.self,
                    value: geo.size.height)
            })
        }
        .onPreferenceChange(NXContentHeightKey.self) { height in
            if height > 0 { contentHeight = height }
        }
        .frame(maxWidth: maxWidth)
        .frame(height: min(contentHeight, maxHeight))
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18,
                                    style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
    }

    /// Preview renders markdown (bold etc. shown formatted, not
    /// raw ** symbols); MarkdownText falls back to symbol-stripped
    /// plain text when parsing fails.
    @ViewBuilder
    private var previewCard: some View {
        if actionText.isEmpty {
            Text("（无文本）")
                .font(.body)
                .foregroundColor(.secondary)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground))
        } else {
            MarkdownText(text: String(actionText.prefix(8000)))
                .font(.body)
                .lineLimit(12)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground))
        }
    }

    /// One horizontal row of 7 emojis; the current reaction (if
    /// any) is highlighted, tapping it again clears it.
    private var reactionRow: some View {
        HStack(spacing: 2) {
            ForEach(Self.reactionEmojis, id: \.self) { emoji in
                reactionButton(emoji)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func reactionButton(_ emoji: String) -> some View {
        let selected = message.reaction == emoji
        return Button {
            onAction(.react(emoji))
        } label: {
            Text(emoji)
                .font(.system(size: 23))
                .frame(width: 36, height: 38)
                .background(selected
                            ? Color.accentColor.opacity(0.18)
                            : Color.clear)
                .clipShape(Circle())
                .overlay(
                    Circle().stroke(
                        selected ? Color.accentColor : Color.clear,
                        lineWidth: 1.5))
                .scaleEffect(selected ? 1.12 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("表情 \(emoji)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var menuRows: some View {
        if full {
            menuRow("回复", "arrowshape.turn.up.left") {
                onAction(.reply)
            }
        }
        if !actionText.isEmpty {
            menuRow("复制", "doc.on.doc") { onAction(.copy) }
            menuRow("选取", "text.cursor") { onAction(.select) }
            menuRow("分享", "square.and.arrow.up") {
                onAction(.share)
            }
        }
        if full, !actionText.isEmpty {
            // Fix 57: while speaking, this row is the stop entry.
            menuRow(isSpeaking ? "停止朗读" : "朗读",
                    isSpeaking ? "stop.circle" : "speaker.wave.2") {
                onAction(.speak)
            }
        }
        if canMutate {
            Divider().padding(.leading, 50)
            menuRow("删除这条", "trash", destructive: true) {
                onAction(.delete)
            }
        }
    }

    private func menuRow(_ title: String, _ icon: String,
                         destructive: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.body)
                    .frame(width: 22)
                Text(title)
                    .font(.body)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundColor(destructive ? .red : .primary)
    }
}

/// Owns the one live inline-selection UITextView so ChatView's
/// floating toolbar can copy / select-all without reaching into
/// the row. Weak: the row owns the view; leaving selection mode
/// removes it and detach() drops the reference.
final class InlineSelectionController: ObservableObject {
    @Published private(set) var hasSelection = false
    @Published private(set) var copied = false
    private weak var textView: UITextView?

    func reset() {
        hasSelection = false
        copied = false
    }

    func attach(_ view: UITextView) {
        // updateUIView calls this on every SwiftUI update
        // (streaming ticks included); re-attaching the same
        // view only risks publishing during a view update.
        guard textView !== view else { return }
        textView = view
        refresh()
    }

    func isAttached(to view: UITextView) -> Bool {
        textView === view
    }

    func detach() {
        textView?.resignFirstResponder()
        textView = nil
        if hasSelection { hasSelection = false }
        if copied { copied = false }
    }

    func refresh() {
        // Guard every publish: refresh runs from makeUIView /
        // updateUIView, and publishing during a view update
        // warns (and can loop) even when the value is unchanged.
        let selected = (textView?.selectedRange.length ?? 0) > 0
        if hasSelection != selected { hasSelection = selected }
        // Any selection change after a copy (dragging a
        // handle, collapsing to a cursor) retires 已复制.
        if copied { copied = false }
    }

    func copySelected() {
        guard let view = textView,
              view.selectedRange.length > 0,
              let range = Range(view.selectedRange,
                                in: view.text) else { return }
        UIPasteboard.general.string = String(view.text[range])
        copied = true
    }

    func selectAll() {
        guard let view = textView else { return }
        view.becomeFirstResponder()
        view.selectAll(nil)
        refresh()
    }
}

/// In-place selectable message text (build 27): a non-editable,
/// non-scrolling UITextView sized to its content inside the
/// chat list, so passage picking happens right in the bubble —
/// drag handles, magnifier, system edit menu — instead of a
/// separate page. Non-scrolling is what lets it live inside
/// the outer ScrollView: the list scrolls, the handles drag.
private struct InlineSelectableText: UIViewRepresentable {
    let markdown: String
    var onAccent = false
    let controller: InlineSelectionController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.delegate = context.coordinator
        // White handles/highlight on the blue user bubble; the
        // default blue selection would vanish into it.
        view.tintColor = onAccent ? .white : nil
        let rendered = context.coordinator.rendered(
            markdown: markdown, onAccent: onAccent)
        view.attributedText = rendered
        context.coordinator.appliedRendered = rendered
        controller.attach(view)
        // Enter with everything selected: handles are visible
        // at once (the mode reads instantly) and the user drags
        // them inward to the passage — Muse's flow. Deferred:
        // first-responder during makeUIView races the panel
        // dismissal and the scroll-to-row animation. Guarded:
        // exiting selection (or switching rows) inside the
        // deferral must not let this stale view steal first
        // responder from the composer / the new selection.
        DispatchQueue.main.async { [weak view] in
            guard let view, view.window != nil,
                  controller.isAttached(to: view) else { return }
            view.becomeFirstResponder()
            view.selectAll(nil)
            controller.refresh()
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        // Only touch the text when it actually changed: resetting
        // it on every SwiftUI update would clear the user's
        // in-progress selection. The rendered string comes from
        // the coordinator cache, so re-renders with the same
        // message neither re-parse the markdown (streaming
        // ticks re-render the list ~12x/s; a long tool result
        // re-parsed per tick is pure jank) nor touch the view.
        let rendered = context.coordinator.rendered(
            markdown: markdown, onAccent: onAccent)
        // Compare against what we last applied, not
        // view.attributedText: UITextView copies the string,
        // so identity against the view never matches and the
        // text (and selection) would reset every update.
        if context.coordinator.appliedRendered !== rendered {
            context.coordinator.appliedRendered = rendered
            let selected = view.selectedRange
            view.attributedText = rendered
            let length = (view.text as NSString).length
            if selected.location + selected.length <= length {
                view.selectedRange = selected
            }
        }
        let tint: UIColor? = onAccent ? .white : nil
        if view.tintColor !== tint { view.tintColor = tint }
        // Idempotent; keeps the toolbar wired if the row was
        // recycled mid-selection.
        controller.attach(view)
    }

    static func dismantleUIView(_ view: UITextView,
                                coordinator: Coordinator) {
        // Row recycled off-screen / selection ended / chat
        // popped: drop first responder and unwire the toolbar
        // instead of leaving it pointing at a dead view with
        // a stale hasSelection. Only when this view is still
        // the attached one — a newer selection may already
        // have replaced it.
        view.resignFirstResponder()
        view.delegate = nil
        if coordinator.controller.isAttached(to: view) {
            // Deferred: detach publishes toolbar state, and
            // dismantle runs inside a SwiftUI update.
            let controller = coordinator.controller
            DispatchQueue.main.async {
                if controller.isAttached(to: view) {
                    controller.detach()
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize,
                      uiView: UITextView,
                      context: Context) -> CGSize? {
        let cap = proposal.width ?? 320
        guard cap > 0, cap.isFinite else { return nil }
        return context.coordinator.fittedSize(
            markdown: markdown, onAccent: onAccent, cap: cap)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let controller: InlineSelectionController
        init(controller: InlineSelectionController) {
            self.controller = controller
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            controller.refresh()
        }

        // Render + measure caches: updateUIView/sizeThatFits
        // run on every list re-render, and both the markdown
        // parse and the bounding-rect layout of a long message
        // are far too heavy to repeat per streaming tick.
        private var cachedMarkdown: String? = nil
        private var cachedOnAccent = false
        private var cachedFontSize: CGFloat = 0
        private var cachedRendered: NSAttributedString? = nil
        private var cachedCap: CGFloat = 0
        private var cachedSize: CGSize? = nil
        var appliedRendered: NSAttributedString? = nil

        func rendered(markdown: String,
                      onAccent: Bool) -> NSAttributedString {
            // Font size in the key: a Dynamic Type change
            // mid-selection must re-render, not serve the
            // stale-size cache forever.
            let fontSize = UIFont.preferredFont(
                forTextStyle: .body).pointSize
            if let cachedRendered,
               cachedMarkdown == markdown,
               cachedOnAccent == onAccent,
               cachedFontSize == fontSize {
                return cachedRendered
            }
            let rendered = InlineSelectableText.attributed(
                markdown: markdown, onAccent: onAccent)
            cachedMarkdown = markdown
            cachedOnAccent = onAccent
            cachedFontSize = fontSize
            cachedRendered = rendered
            cachedSize = nil
            return rendered
        }

        func fittedSize(markdown: String, onAccent: Bool,
                        cap: CGFloat) -> CGSize {
            let text = rendered(markdown: markdown,
                                onAccent: onAccent)
            if let cachedSize, cachedCap == cap {
                return cachedSize
            }
            // Shrink-wrap like Text: measure the laid-out text
            // at the cap, then take its real width (short user
            // bubbles must not stretch full-width in selection
            // mode) and re-measure height at that width.
            // Measured from the rendered string, not the
            // UITextView, whose text may lag a prop change.
            let options: NSStringDrawingOptions = [
                .usesLineFragmentOrigin, .usesFontLeading]
            let bounds = text.boundingRect(
                with: CGSize(width: cap,
                             height: .greatestFiniteMagnitude),
                options: options, context: nil)
            let width = min(cap, ceil(bounds.width) + 2)
            let fitted = text.boundingRect(
                with: CGSize(width: width,
                             height: .greatestFiniteMagnitude),
                options: options, context: nil)
            let size = CGSize(width: width,
                              height: ceil(fitted.height))
            cachedCap = cap
            cachedSize = size
            return size
        }
    }

    /// Markdown -> NSAttributedString close to the bubble's
    /// MarkdownText rendering: block markers stripped per line
    /// (bullets become •, fences drop), then inline markdown
    /// parsed and its runs mapped to UIKit fonts — bold, italic,
    /// code (mono + tint), strikethrough, links (colored, not
    /// tappable: tapping must place the cursor, not navigate).
    /// Copying therefore yields clean text, no ** symbols.
    static func attributed(markdown: String,
                           onAccent: Bool) -> NSAttributedString {
        let baseColor: UIColor = onAccent ? .white : .label
        let baseFont = UIFont.preferredFont(forTextStyle: .body)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let base: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph,
        ]
        let prepared = nxSelectionMarkdown(markdown)
        guard let parsed = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax:
                    .inlineOnlyPreservingWhitespace))
        else {
            return NSAttributedString(
                string: nxPlainText(fromMarkdown: markdown),
                attributes: base)
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var attrs = base
            let intent = run.inlinePresentationIntent ?? []
            var traits: UIFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) {
                traits.insert(.traitBold)
            }
            if intent.contains(.emphasized) {
                traits.insert(.traitItalic)
            }
            if intent.contains(.code) {
                attrs[.font] = UIFont.monospacedSystemFont(
                    ofSize: baseFont.pointSize - 1, weight: .regular)
                attrs[.backgroundColor] = onAccent
                    ? UIColor.white.withAlphaComponent(0.22)
                    : UIColor.secondarySystemFill
            } else if !traits.isEmpty,
                      let descriptor = baseFont.fontDescriptor
                          .withSymbolicTraits(traits) {
                attrs[.font] = UIFont(
                    descriptor: descriptor,
                    size: baseFont.pointSize)
            }
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] =
                    NSUnderlineStyle.single.rawValue
            }
            if run.link != nil {
                attrs[.foregroundColor] = onAccent
                    ? UIColor.white : UIColor.link
                attrs[.underlineStyle] =
                    NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(
                string: piece, attributes: attrs))
        }
        return out
    }
}

/// Line-level markdown prep for inline selection: same block
/// handling as nxPlainText (fences drop, headings/quotes lose
/// markers, bullets become •) but inline markers survive for
/// the AttributedString parse in InlineSelectableText.
private func nxSelectionMarkdown(_ raw: String) -> String {
    var lines: [String] = []
    var inFence = false
    for rawLine in raw.components(separatedBy: "\n") {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inFence.toggle()
            continue
        }
        lines.append(inFence ? rawLine
                             : nxStripBlockMarkers(rawLine))
    }
    return lines.joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}


/// Strip markdown symbols down to readable plain text, keeping
/// line structure: headings/blockquotes lose their markers,
/// bullets become •, code fences drop (code content stays),
/// links keep their label, emphasis/code markers unwrap.
/// Underscore emphasis only unwraps at word boundaries so
/// snake_case identifiers survive intact.
private func nxPlainText(fromMarkdown raw: String) -> String {
    var lines: [String] = []
    var inFence = false
    for rawLine in raw.components(separatedBy: "\n") {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inFence.toggle()
            continue
        }
        lines.append(inFence ? rawLine : nxStripBlockMarkers(rawLine))
    }
    var text = lines.joined(separator: "\n")
    let patterns: [(String, String)] = [
        ("!\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),
        ("\\[([^\\]]+)\\]\\([^)]*\\)", "$1"),
        ("\\*\\*(?=\\S)([\\s\\S]*?\\S)\\*\\*", "$1"),
        ("__(?=\\S)([\\s\\S]*?\\S)__", "$1"),
        ("~~(?=\\S)([\\s\\S]*?\\S)~~", "$1"),
        ("`([^`\\n]+)`", "$1"),
        ("\\*(?=\\S)([^\\*\\n]*?\\S)\\*", "$1"),
        ("(?<![A-Za-z0-9_])_(?=\\S)([^_\\n]*?\\S)_(?![A-Za-z0-9_])",
         "$1"),
    ]
    for (pattern, template) in patterns {
        text = text.replacingOccurrences(
            of: pattern, with: template, options: .regularExpression)
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Per-line block markers: heading #, blockquote >, horizontal
/// rules and table separator rows drop out, task/bullet markers
/// become •, table rows lose their outer pipes.
private func nxStripBlockMarkers(_ rawLine: String) -> String {
    var line = rawLine
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.range(of: "^[-*_](\\s*[-*_]){2,}$",
                     options: .regularExpression) != nil {
        return ""
    }
    if trimmed.hasPrefix("|"),
       trimmed.range(of: "^[|:\\-\\s]+$",
                     options: .regularExpression) != nil {
        return ""
    }
    line = line.replacingOccurrences(
        of: "^\\s{0,3}#{1,6}\\s+", with: "",
        options: .regularExpression)
    while line.range(of: "^\\s{0,3}>\\s?",
                     options: .regularExpression) != nil {
        line = line.replacingOccurrences(
            of: "^\\s{0,3}>\\s?", with: "",
            options: .regularExpression)
    }
    line = line.replacingOccurrences(
        of: "^(\\s*)[-*+]\\s+\\[[ xX]\\]\\s+", with: "$1• ",
        options: .regularExpression)
    line = line.replacingOccurrences(
        of: "^(\\s*)[-*+]\\s+", with: "$1• ",
        options: .regularExpression)
    if line.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
        line = line.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|") { line.removeLast() }
        line = line.replacingOccurrences(of: "|", with: " · ")
            .trimmingCharacters(in: .whitespaces)
    }
    return line
}

/// Per-message TTS for the long-press 朗读 action. Same audio
/// session setup as apple-speak (.playback ignores silent switch);
/// tapping 朗读 on the message already speaking stops it.
final class MessageSpeaker: NSObject, ObservableObject,
    AVSpeechSynthesizerDelegate {
    @Published private(set) var isSpeaking = false
    private let synthesizer = AVSpeechSynthesizer()
    private var speakingText: String? = nil
    private var currentUtterance: AVSpeechUtterance? = nil

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func toggle(_ raw: String) {
        let text = Self.plainForSpeech(raw)
        guard !text.isEmpty else { return }
        if synthesizer.isSpeaking, speakingText == text {
            stop()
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
        currentUtterance = utterance
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    /// Explicit stop (fix 57): input-bar button, panel row, and
    /// leaving the chat all land here; the audio session is
    /// released so other apps un-duck.
    func stop() {
        guard isSpeaking || speakingText != nil else { return }
        synthesizer.stopSpeaking(at: .immediate)
        finishSpeaking()
    }

    private func finishSpeaking() {
        speakingText = nil
        currentUtterance = nil
        isSpeaking = false
        try? AVAudioSession.sharedInstance().setActive(
            false, options: [.notifyOthersOnDeactivation])
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentUtterance === utterance
            else { return }
            self.finishSpeaking()
        }
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentUtterance === utterance
            else { return }
            self.finishSpeaking()
        }
    }

    private static func plainForSpeech(_ raw: String) -> String {
        var text = raw
        for mark in ["**", "__", "`", "#", ">"] {
            text = text.replacingOccurrences(of: mark, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Inline-markdown text; parse failure falls back to
/// symbol-stripped plain text (never raw ** markers). No
/// .textSelection (build 26): selectable text swallows the long
/// press that opens the message action panel — passage picking
/// swaps in InlineSelectableText via the panel's 选取 row.
struct MarkdownText: View {
    let text: String
    var useCache = true
    var body: some View {
        if let attributed = useCache
            ? NXMarkdownCache.attributed(for: text)
            : NXMarkdownCache.parse(text) {
            Text(attributed)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(useCache ? NXMarkdownCache.plain(for: text)
                          : nxPlainText(fromMarkdown: text))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Parse-once markdown cache (fix 35): row bodies re-render on
/// every streaming tick, so re-parsing every message each time
/// was quadratic. Keyed by the full text; NSCache evicts under
/// memory pressure.
enum NXMarkdownCache {
    private final class Box {
        let value: AttributedString?
        init(_ value: AttributedString?) { self.value = value }
    }
    private static let attributedCache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 240
        // Cost is text.count per entry; without a total cap 240
        // huge messages could pin tens of MB of AttributedString.
        cache.totalCostLimit = 4_000_000
        return cache
    }()
    private static let plainCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 240
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    static func attributed(for text: String) -> AttributedString? {
        let key = text as NSString
        if let box = attributedCache.object(forKey: key) {
            return box.value
        }
        let parsed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace))
        attributedCache.setObject(Box(parsed), forKey: key,
                                  cost: text.count)
        return parsed
    }

    static func parse(_ text: String) -> AttributedString? {
        try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace))
    }

    static func plain(for text: String) -> String {
        let key = text as NSString
        if let cached = plainCache.object(forKey: key) {
            return cached as String
        }
        let plain = nxPlainText(fromMarkdown: text)
        plainCache.setObject(plain as NSString, forKey: key,
                             cost: text.count)
        return plain
    }
}

/// Streaming markdown, throttled (fix 35): the full text grows
/// every token; re-parsing it each tick is O(n^2). The displayed
/// copy updates at most ~4x/second and always lands on the final
/// text when streaming stops changing.
struct StreamingMarkdownText: View {
    let text: String
    @State private var displayed = ""
    @State private var pending = ""
    @State private var lastUpdate = Date.distantPast

    var body: some View {
        MarkdownText(text: displayed, useCache: false)
            .onAppear {
                displayed = text
                pending = text
            }
            .onChange(of: text) { newText in
                pending = newText
                // Text shrank: a new step reset the stream.
                // Show it at once — the old length guard kept
                // the previous step's text until the new one
                // outgrew it.
                if newText.count < displayed.count {
                    displayed = newText
                    lastUpdate = Date()
                    return
                }
                // Longer text parses slower; throttle harder so
                // a huge reply is not re-parsed 4x/second.
                let interval = newText.count > 8_000 ? 1.0 : 0.25
                let now = Date()
                if now.timeIntervalSince(lastUpdate) >= interval {
                    lastUpdate = now
                    displayed = newText
                } else {
                    // Trailing edge: render the LATEST pending
                    // text, not a stale snapshot, even if no
                    // further token arrives.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + interval + 0.05) {
                        if displayed != pending {
                            displayed = pending
                            lastUpdate = Date()
                        }
                    }
                }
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
    @State private var viewerItem: ImagePreviewItem? = nil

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
                    if ref.kind == "image" {
                        viewerItem = ImagePreviewItem(
                            path: ref.guestPath)
                    }
                }
            }
        }
        .fullScreenCover(item: $viewerItem) { item in
            SandboxImageViewer(item: item)
        }
    }

    @ViewBuilder
    private func thumbnail(for ref: AttachmentRef) -> some View {
        if ref.kind == "image" {
            // Fix 35: bounded ImageIO thumbnail, decoded once and
            // cached — never a full-file decode inside body.
            NXFileThumbnail(guestPath: ref.guestPath, maxPixel: 120)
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
    /// Fix 36: identity includes the file stamp, so a replaced
    /// image at the same path re-presents/reloads instead of
    /// showing the frozen old bitmap. Captured once at tap
    /// time — a computed id stat'ed the file on every binding
    /// get (every streaming tick for visible rows).
    let id: String
    init(path: String) {
        self.path = path
        self.id = path + "|" + nxFileStamp(forGuestPath: path)
    }
}

/// "mtime-size" stamp for a guest path, "missing" when absent.
func nxFileStamp(forGuestPath guestPath: String) -> String {
    guard let host = ISHOffload.hostPath(forGuestPath: guestPath),
          let attrs = try? FileManager.default
              .attributesOfItem(atPath: host) else {
        return "missing"
    }
    let mtime = (attrs[.modificationDate] as? Date)?
        .timeIntervalSince1970 ?? 0
    let size = attrs[.size] as? Int ?? 0
    return "\(mtime)-\(size)"
}

/// Inline previews for sandbox images (browser screenshots, generated
/// pictures). Tap opens the fullscreen viewer.
private struct SandboxImagePreviews: View {
    let paths: [String]
    @State private var viewerItem: ImagePreviewItem? = nil

    var body: some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(paths, id: \.self) { path in
                    SandboxImageThumbnail(guestPath: path)
                        .onTapGesture {
                            viewerItem = ImagePreviewItem(path: path)
                        }
                }
            }
            .fullScreenCover(item: $viewerItem) { item in
                SandboxImageViewer(item: item)
            }
        }
    }
}

private struct SandboxImageThumbnail: View {
    let guestPath: String
    @State private var image: UIImage? = nil
    @State private var missing = false

    /// Recomputed per render (one stat) so a replaced file changes
    /// the task identity and reloads (fix 36).
    private var stamp: String { nxFileStamp(forGuestPath: guestPath) }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    // Fixed box matching the placeholder below so
                    // the row height never jumps when the decode
                    // lands (a jump pushed the preview/final
                    // reply out of the pinned viewport).
                    .frame(width: 280, height: 320,
                           alignment: .leading)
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
                    .frame(width: 280, height: 320)
                    .overlay { ProgressView() }
            }
        }
        .task(id: guestPath + "|" + stamp) {
            image = nil
            missing = false
            // Fix 36: the file may still be flushing when the
            // message lands; retry with backoff before declaring
            // it missing.
            for attempt in 0..<4 {
                if Task.isCancelled { return }
                if let host = ISHOffload.hostPath(
                    forGuestPath: guestPath),
                   FileManager.default.fileExists(atPath: host) {
                    // Decode off the main actor: several visible
                    // previews decoding serially on main janks
                    // scrolling and streaming.
                    let thumb = await Task.detached(
                        priority: .userInitiated) {
                        NXThumbnailCache.thumbnail(
                            atPath: host, maxPixel: 840)
                    }.value
                    if Task.isCancelled { return }
                    if let thumb {
                        image = thumb
                        return
                    }
                }
                if attempt < 3 {
                    try? await Task.sleep(
                        nanoseconds: UInt64(attempt + 1) * 700_000_000)
                }
            }
            if !Task.isCancelled { missing = true }
        }
    }
}

/// Shared bounded-thumbnail cache (fix 35): ImageIO decodes a
/// capped copy once per (path, mtime, size, maxPixel); bodies
/// only ever read the cache.
enum NXThumbnailCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 160
        return cache
    }()

    static func thumbnail(atPath path: String,
                          maxPixel: Int) -> UIImage? {
        let attrs = try? FileManager.default
            .attributesOfItem(atPath: path)
        let mtime = (attrs?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let size = attrs?[.size] as? Int ?? 0
        let key = "\(path)|\(mtime)|\(size)|\(maxPixel)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = decode(atPath: path, maxPixel: maxPixel)
        else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    static func thumbnail(fromData data: Data, cacheKey: String,
                          maxPixel: Int) -> UIImage? {
        let key = "data|\(cacheKey)|\(data.count)|\(maxPixel)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithData(
            data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, thumbnailOptions(maxPixel)) else {
            // No UIImage(data:) fallback: that is an unbounded
            // full-resolution decode, the exact thing the
            // thumbnail path exists to avoid.
            return nil
        }
        let image = UIImage(cgImage: cg)
        cache.setObject(image, forKey: key)
        return image
    }

    private static func thumbnailOptions(
        _ maxPixel: Int) -> CFDictionary {
        [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
    }

    private static func decode(atPath path: String,
                               maxPixel: Int) -> UIImage? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL, nil) else {
            return nil
        }
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbnailOptions(maxPixel)) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }
}

/// Small file thumbnail for attachment chips (fix 35).
private struct NXFileThumbnail: View {
    let guestPath: String
    let maxPixel: Int
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemGroupedBackground))
            }
        }
        .task(id: guestPath + "|"
              + nxFileStamp(forGuestPath: guestPath)) {
            guard let host = ISHOffload.hostPath(
                forGuestPath: guestPath) else { return }
            let pixel = maxPixel
            let thumb = await Task.detached(
                priority: .userInitiated) {
                NXThumbnailCache.thumbnail(
                    atPath: host, maxPixel: pixel)
            }.value
            if !Task.isCancelled { image = thumb }
        }
    }
}

/// Staged-attachment thumbnail from inline data (fix 35).
private struct NXDataThumbnail: View {
    let data: Data
    let cacheKey: String
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemGroupedBackground))
            }
        }
        .task(id: cacheKey) {
            let payload = data
            let key = cacheKey
            let thumb = await Task.detached(
                priority: .userInitiated) {
                NXThumbnailCache.thumbnail(
                    fromData: payload, cacheKey: key, maxPixel: 144)
            }.value
            if !Task.isCancelled { image = thumb }
        }
    }
}

/// Content height for hug-content scroll panels (fix 34).
struct NXContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat,
                       nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Preference carrying the chat-bottom sentinel's Y in the scroll
/// coordinate space (fix 33 pin detection).
struct ChatBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat,
                       nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Delete inbox files for `refs` that no session message still
/// references (fix 52). `alsoReferenced` covers refs held outside
/// sessions — still-pending chips — which must keep their file
/// even when no message references it yet. Only
/// /var/nexus/inbox/ paths are touched.
func nxRemoveUnreferencedInboxFiles(_ refs: [AttachmentRef],
                                    sessions: [ChatSession],
                                    alsoReferenced: [AttachmentRef] = []) {
    guard !refs.isEmpty else { return }
    var referenced = Set(alsoReferenced.map { $0.guestPath })
    for session in sessions {
        for message in session.messages {
            for ref in message.attachments {
                referenced.insert(ref.guestPath)
            }
        }
    }
    // Containment after symlink resolution, not just the guest
    // prefix: a crafted/imported ref like
    // /var/nexus/inbox/../secret passes the prefix check and
    // hostPath only guarantees "inside workspace", so without
    // this it would delete arbitrary workspace files.
    guard let inboxHost = ISHOffload.hostPath(
        forGuestPath: "/var/nexus/inbox") else { return }
    let inboxResolved = URL(fileURLWithPath: inboxHost)
        .standardizedFileURL.resolvingSymlinksInPath().path
    for ref in refs
    where ref.guestPath.hasPrefix("/var/nexus/inbox/")
        && !referenced.contains(ref.guestPath) {
        guard let host = ISHOffload.hostPath(
            forGuestPath: ref.guestPath) else { continue }
        let resolved = URL(fileURLWithPath: host)
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved.hasPrefix(inboxResolved + "/") else {
            continue
        }
        try? FileManager.default.removeItem(atPath: host)
    }
}

/// Fullscreen image viewer: pinch/drag/double-tap zoom, share,
/// save to photo library.
private struct SandboxImageViewer: View {
    let item: ImagePreviewItem
    private var guestPath: String { item.path }
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage? = nil
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var saveNote: String? = nil
    @State private var saveNoteToken = 0
    @State private var loadFailed = false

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
        // Fix 36: identity carries the file stamp and a missing /
        // still-flushing file is retried before giving up. Decode
        // is ImageIO-bounded so a huge screenshot cannot spike
        // memory in the viewer.
        .task(id: item.id) {
            image = nil
            loadFailed = false
            for attempt in 0..<4 {
                if Task.isCancelled { return }
                if let hostURL {
                    // 2400px decode off the main actor.
                    let path = hostURL.path
                    let loaded = await Task.detached(
                        priority: .userInitiated) {
                        NXThumbnailCache.thumbnail(
                            atPath: path, maxPixel: 2400)
                    }.value
                    if Task.isCancelled { return }
                    if let loaded {
                        image = loaded
                        return
                    }
                }
                if attempt < 3 {
                    try? await Task.sleep(
                        nanoseconds: UInt64(attempt + 1) * 700_000_000)
                }
            }
            if !Task.isCancelled { loadFailed = true }
        }
    }

    private var viewerContent: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                zoomableImage(image)
            } else if loadFailed {
                missingImageView
            } else {
                ProgressView().tint(.white)
            }
            if let saveNote {
                saveNoteView(saveNote)
            }
        }
    }

    private func zoomableImage(_ image: UIImage) -> some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(magnification(container: geo.size,
                                       image: image))
                .simultaneousGesture(drag(container: geo.size,
                                          image: image))
                .onTapGesture(count: 2) { toggleZoom() }
        }
    }

    /// Largest legal pan offset (fix 60): the scaled, aspect-fit
    /// image may not be dragged past its own edges.
    private func maxOffset(container: CGSize,
                           image: UIImage) -> CGSize {
        guard image.size.width > 0, image.size.height > 0 else {
            return .zero
        }
        let fit = min(container.width / image.size.width,
                      container.height / image.size.height)
        let fitted = CGSize(width: image.size.width * fit,
                            height: image.size.height * fit)
        return CGSize(
            width: max(0, (fitted.width * scale - container.width) / 2),
            height: max(0, (fitted.height * scale
                            - container.height) / 2))
    }

    private func clamped(_ value: CGSize, container: CGSize,
                         image: UIImage) -> CGSize {
        let limit = maxOffset(container: container, image: image)
        return CGSize(
            width: min(limit.width, max(-limit.width, value.width)),
            height: min(limit.height,
                        max(-limit.height, value.height)))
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
            if let hostURL, !loadFailed {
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

    private func magnification(container: CGSize,
                               image: UIImage) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(6, max(1, lastScale * value))
                offset = clamped(offset, container: container,
                                 image: image)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1 {
                    resetTransform()
                } else {
                    offset = clamped(offset, container: container,
                                     image: image)
                    lastOffset = offset
                }
            }
    }

    private func drag(container: CGSize,
                      image: UIImage) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1 else { return }
                offset = clamped(
                    CGSize(
                        width: lastOffset.width
                            + value.translation.width,
                        height: lastOffset.height
                            + value.translation.height),
                    container: container, image: image)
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

    /// Show the save result briefly, then fade it out (fix 60);
    /// the token keeps an older timer from clearing a newer note.
    private func showSaveNote(_ note: String) {
        saveNote = note
        saveNoteToken += 1
        let token = saveNoteToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if saveNoteToken == token {
                withAnimation(.easeOut(duration: 0.25)) {
                    saveNote = nil
                }
            }
        }
    }

    private func saveToLibrary() {
        guard let hostURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    showSaveNote("没有相册权限，可用分享保存")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest
                    .creationRequestForAssetFromImage(atFileURL: hostURL)
            } completionHandler: { success, _ in
                DispatchQueue.main.async {
                    showSaveNote(success ? "已存到相册"
                                         : "保存失败，可用分享保存")
                }
            }
        }
    }
}
