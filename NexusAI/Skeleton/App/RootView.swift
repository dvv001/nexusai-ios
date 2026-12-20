import SwiftUI

/// v2 RootView (NavigationStack + settings sheet) with
/// wiring: the external request flow — NativeInbox prompts
/// (share/scheduler/App Intents) open a chat and run, external
/// confirmations alert before executing (answered by id, so a
/// stale alert cannot approve the next request).
struct RootView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var systemScheme
    @State private var confirmQueue:
        [(id: String, title: String, body: String)] = []
    @State private var currentConfirm:
        (id: String, title: String, body: String)?
    @State private var didAppearOnce = false

    var body: some View {
        @Bindable var store = store
        NavigationStack(path: $store.navigationPath) {
            HomeView()
                .navigationDestination(for: UUID.self) { sessionID in
                    ChatView(sessionID: sessionID)
                }
        }
        // Sheets/covers are separate presentation contexts and do
        // not inherit the root preferredColorScheme, so each one
        // re-applies the appearance (build 36: settings stayed
        // dark when light/system was chosen).
        .sheet(isPresented: $store.isShowingSettings) {
            NavigationStack {
                SettingsView()
            }
            .preferredColorScheme(store.appearance.colorScheme ?? systemScheme)
        }
        .onAppear {
            NativeInbox.shared.onNativePrompt = { text in
                Task { @MainActor in
                    store.handleExternalPrompt(text)
                }
            }
            NativeInbox.shared.flush()
            if !didAppearOnce {
                didAppearOnce = true
                let title = NativeInbox.shared.pendingExternalTitle
                if !title.isEmpty, currentConfirm == nil,
                   confirmQueue.isEmpty {
                    confirmQueue.append((
                        id: NativeInbox.shared.pendingExternalID,
                        title: title,
                        body: NativeInbox.shared.pendingExternalBody))
                    presentNextConfirm()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("NativeInboxConfirmExternal"))) { note in
            confirmQueue.append((
                id: note.userInfo?["id"] as? String ?? "",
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
        NativeInbox.shared.confirmPendingExternal(
            approved, id: currentConfirm?.id)
        currentConfirm = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            presentNextConfirm()
        }
    }
}
