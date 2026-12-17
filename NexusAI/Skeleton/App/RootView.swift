import SwiftUI

/// Skeleton RootView (NavigationStack + settings sheet + terminal
/// cover), full-swap edition: sandbox-files sheet added, and the
/// build-31 external-request flow retained — ISHInbox prompts
/// (share/scheduler/App Intents) open a chat and run, external
/// shell confirmations alert before executing.
struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var confirmQueue: [(title: String, body: String)] = []
    @State private var currentConfirm: (title: String, body: String)?
    @State private var didAppearOnce = false

    var body: some View {
        @Bindable var store = store
        NavigationStack(path: $store.navigationPath) {
            HomeView()
                .navigationDestination(for: UUID.self) { sessionID in
                    ChatView(sessionID: sessionID)
                }
        }
        .sheet(isPresented: $store.isShowingSettings) {
            NavigationStack {
                SettingsView()
            }
        }
        .sheet(isPresented: $store.isShowingSandboxFiles) {
            NavigationStack {
                SandboxView()
            }
        }
        .fullScreenCover(isPresented: $store.isShowingTerminal) {
            TerminalView()
        }
        .onAppear {
            ISHInbox.shared.onNativePrompt = { text in
                Task { @MainActor in
                    store.handleExternalPrompt(text)
                }
            }
            ISHInbox.shared.flush()
            if !didAppearOnce {
                didAppearOnce = true
                let title = ISHInbox.shared.pendingExternalTitle
                if !title.isEmpty, currentConfirm == nil,
                   confirmQueue.isEmpty {
                    confirmQueue.append((
                        title: title,
                        body: ISHInbox.shared.pendingExternalBody))
                    presentNextConfirm()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("ISHInboxConfirmExternal"))) { note in
            confirmQueue.append((
                title: note.userInfo?["title"] as? String ?? "外部请求",
                body: note.userInfo?["body"] as? String ?? ""))
            presentNextConfirm()
        }
        .alert(currentConfirm?.title ?? "外部请求",
               isPresented: confirmBinding) {
            Button("取消", role: .cancel) { answerConfirm(false) }
            Button("执行") { answerConfirm(true) }
        } message: {
            Text(currentConfirm?.body ?? "")
        }
    }

    private var confirmBinding: Binding<Bool> {
        Binding(get: { currentConfirm != nil },
                set: { presented in
                    if !presented, currentConfirm != nil {
                        answerConfirm(false)
                    }
                })
    }

    private func presentNextConfirm() {
        guard currentConfirm == nil, !confirmQueue.isEmpty else { return }
        currentConfirm = confirmQueue.removeFirst()
    }

    private func answerConfirm(_ approved: Bool) {
        ISHInbox.shared.confirmPendingExternal(approved)
        currentConfirm = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            presentNextConfirm()
        }
    }
}
