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
    @ObservedObject private var engine = AgentEngine.shared
    @State private var path: [NXRoute] = []
    @State private var confirmTitle: String = ""
    @State private var confirmBody: String = ""
    @State private var showConfirm: Bool = false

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
        .environmentObject(engine)
        .preferredColorScheme(colorScheme)
        .onAppear {
            // External prompts (share/scheduler/intents) run natively.
            ISHInbox.shared.onNativePrompt = { text in
                let session = ChatSession(
                    id: UUID().uuidString,
                    title: String(text.prefix(24)),
                    createdAt: ChatSession.nowMs(),
                    updatedAt: ChatSession.nowMs(),
                    messages: [])
                AppStore.shared.upsertSession(session)
                path = [.chat(session.id)]
                Task {
                    await AgentEngine.shared.run(
                        sessionId: session.id, userText: text,
                        attachments: [], images: [])
                }
            }
            ISHInbox.shared.flush()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("ISHInboxConfirmExternal"))) { note in
            confirmTitle = note.userInfo?["title"] as? String ?? "外部请求"
            confirmBody = note.userInfo?["body"] as? String ?? ""
            showConfirm = true
        }
        .alert(confirmTitle, isPresented: $showConfirm) {
            Button("取消", role: .cancel) {
                ISHInbox.shared.confirmPendingExternal(false)
            }
            Button("执行") {
                ISHInbox.shared.confirmPendingExternal(true)
            }
        } message: {
            Text(confirmBody)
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
