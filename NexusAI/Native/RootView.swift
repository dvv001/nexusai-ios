// RootView.swift — NexusAI native (build 24, module C)
// App root: owns the AgentEngine, hosts the NavigationStack, applies the
// appearance setting. Coordinator wires ContentView -> RootView.
// Visual language (build 21): grouped cards on systemGroupedBackground,
// colored circle icons, centered titles. No deep-teal square-round motif.

import SwiftUI

/// Navigation routes for the single stack.
enum NXRoute: Hashable {
    case chat(String)   // session id (may not exist yet for a new chat)
    case settings
    case terminal
    case sandbox        // 沙盒空间 file browser
}

struct RootView: View {
    @ObservedObject private var store = AppStore.shared
    // Deliberately NOT @ObservedObject on the engine: body never
    // reads it, and observing would re-render the whole
    // NavigationStack on every streaming publish (~12/s).
    // Drain code reads AgentEngine.shared directly.
    @State private var path: [NXRoute] = []
    @State private var didAppearOnce = false
    /// External prompts waiting for the engine (build 26 fix 12).
    /// AgentEngine.run silently returns while busy, so prompts are
    /// queued here and drained one at a time; a batch arriving
    /// while a turn runs is never dropped.
    @State private var promptQueue: [String] = []
    @State private var drainingPrompts = false
    /// External-confirmation requests waiting to be shown (fix 32):
    /// a second request no longer overwrites the alert on screen.
    /// Verified round 2: ISHInbox queues its pending actions FIFO,
    /// presents only the head, and confirmPendingExternal pops the
    /// head then re-presents the next — this queue only absorbs
    /// the alert-dismissal transition between the two.
    @State private var confirmQueue: [(title: String, body: String)] = []
    @State private var currentConfirm: (title: String, body: String)? = nil

    var body: some View {
        NavigationStack(path: $path) {
            HomeView(path: $path)
                .navigationDestination(for: NXRoute.self) { route in
                    switch route {
                    case .chat(let id):
                        ChatView(sessionId: id, path: $path)
                    case .settings:
                        SettingsView()
                    case .terminal:
                        TerminalView()
                    case .sandbox:
                        SandboxView()
                    }
                }
        }
        .environmentObject(AgentEngine.shared)
        .preferredColorScheme(colorScheme)
        .onAppear {
            // External prompts (share/scheduler/intents) run natively.
            ISHInbox.shared.onNativePrompt = { text in
                // Hop through a @MainActor Task instead of touching
                // @State directly inside the @MainActor closure
                // assigned here (capture/isolation compile risk).
                Task { @MainActor in
                    promptQueue.append(text)
                    drainPromptQueue()
                }
            }
            ISHInbox.shared.flush()
            // Cold launch via nexusai:// URL: the confirmation
            // notification can fire before onReceive subscribes,
            // and ISHInbox never re-posts its queue head — the
            // request would sit unanswered forever. Recover the
            // pending head once, on first appear only (a later
            // re-appear must not duplicate a live alert).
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

    // MARK: - External prompt queue (fix 12)

    /// Drain queued prompts serially. Navigation APPENDS the new
    /// chat instead of replacing `path`, so an in-progress draft /
    /// modal in the current chat stays alive underneath and the
    /// user can navigate back to it untouched.
    private func drainPromptQueue() {
        guard !drainingPrompts else { return }
        drainingPrompts = true
        Task { @MainActor in
            while !promptQueue.isEmpty {
                // Wait out any running turn instead of letting
                // run() drop the prompt on its busy guard.
                while AgentEngine.shared.isRunning {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                let text = promptQueue.removeFirst()
                let flatTitle = text
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                let session = ChatSession(
                    id: UUID().uuidString,
                    title: String(flatTitle.prefix(24)),
                    createdAt: ChatSession.nowMs(),
                    updatedAt: ChatSession.nowMs(),
                    messages: [])
                AppStore.shared.upsertSession(session)
                let route = NXRoute.chat(session.id)
                if path.last != route {
                    path.append(route)
                }
                // run() returns false when its busy guard rejects
                // the prompt (race with a manual send between the
                // poll above and here). Trust the return value,
                // not "session still empty": an accepted turn
                // whose session the user deleted mid-run also
                // looks empty, and must NOT be requeued/resurrected.
                let accepted = await AgentEngine.shared.run(
                    sessionId: session.id, userText: text,
                    attachments: [], images: [])
                if !accepted {
                    promptQueue.insert(text, at: 0)
                    AppStore.shared.deleteSession(id: session.id)
                    path.removeAll { $0 == route }
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
            }
            drainingPrompts = false
        }
    }

    // MARK: - External confirmation queue (fix 32)

    private var confirmBinding: Binding<Bool> {
        Binding(get: { currentConfirm != nil },
                set: { presented in
                    // Button actions clear currentConfirm first, so
                    // a dismissal arriving while it is still set
                    // means the alert went away unanswered: count
                    // it as cancel, or ISHInbox's head stays stuck.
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
        // Let the alert finish dismissing before presenting the
        // next queued request, or SwiftUI drops the second alert.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            presentNextConfirm()
        }
    }

    private var colorScheme: ColorScheme? {
        switch store.appearance {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}

// MARK: - Shared visual helpers (build 21 style)

/// Colored rounded-square/circle icon used in grouped setting rows.
struct NXRowIcon: View {
    let systemName: String
    let color: Color
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 30, height: 30)
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// "1.2k" / "345" token formatting.
func nxTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
    return "\(n)"
}

/// Human byte size, e.g. "3.2 MB".
func nxBytes(_ n: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
}

/// Models store epoch **milliseconds** (ChatSession.nowMs); tolerate
/// seconds too so legacy/imported rows still group correctly.
func nxDate(epoch: Double) -> Date {
    Date(timeIntervalSince1970: epoch > 100_000_000_000 ? epoch / 1000 : epoch)
}

/// Relative time for session rows: "14:32" / "昨天" / "周一" / "12月3日".
func nxRelativeTime(_ epoch: Double) -> String {
    let date = nxDate(epoch: epoch)
    let cal = Calendar.current
    let fmt = DateFormatter()
    if cal.isDateInToday(date) {
        fmt.dateFormat = "HH:mm"
    } else if cal.isDateInYesterday(date) {
        return "昨天"
    } else if let week = cal.dateInterval(of: .weekOfYear, for: Date()),
              week.contains(date) {
        fmt.dateFormat = "EEEE"
        fmt.locale = Locale(identifier: "zh_CN")
    } else {
        fmt.dateFormat = "M月d日"
    }
    return fmt.string(from: date)
}
