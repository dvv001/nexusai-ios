import SwiftUI
import UIKit
import UserNotifications

/// App delegate (Batch D system integration). Exists for the two hooks
/// SwiftUI alone cannot provide:
/// - BGTaskScheduler handlers must be registered before
///   application(_:didFinishLaunchingWithOptions:) returns.
/// - Notification presentation while foreground (scheduled-task results).
final class NexusAppDelegate: NSObject, UIApplicationDelegate,
                              UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        ISHScheduler.registerBackgroundTasks()
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    /// Scheduled-task / shell-result notifications should show even when
    /// the app is in the foreground (the user asked for the result).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    /// Tapping a scheduled-task notification just foregrounds the app;
    /// the scenePhase hook then flushes the inbox queue.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

@main
struct NexusAIApp: App {
    @UIApplicationDelegateAdaptor(NexusAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    // Full skeleton swap: skeleton @Observable AppStore over the
    // real sandbox bridge (no MockSandboxBridge anywhere).
    @State private var store = AppStore(bridge: RealSandboxBridge())

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environmentObject(AgentEngine.shared)
                .preferredColorScheme(store.appearance.colorScheme)
                .task {
                    await store.bootstrap()
                }
                // nexusai:// URL scheme (Batch D): prompt / shell / share
                // deep links land in ISHInbox; see ISHInbox.handle(url:).
                .onOpenURL { url in
                    store.handleIncomingURL(url)
                }
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            // Foreground: start scheduler (catch-up missed runs, arm
            // timer), consume any share-extension payloads, flush
            // queued prompts into the web core.
            ISHScheduler.shared.start()
            ISHInbox.shared.consumeSharePayloads()
            ISHInbox.shared.flush()
        }
    }
}

