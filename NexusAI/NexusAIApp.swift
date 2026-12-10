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

    var body: some Scene {
        WindowGroup {
            ContentView()
                // nexusai:// URL scheme (Batch D): prompt / shell / share
                // deep links land in ISHInbox; see ISHInbox.handle(url:).
                .onOpenURL { url in
                    _ = ISHInbox.shared.handle(url: url)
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

struct ContentView: View {
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var reloadToken = 0

    var body: some View {
        ZStack {
            Color(red: 0.949, green: 0.949, blue: 0.969)
                .ignoresSafeArea()

            WebView(isLoading: $isLoading, loadError: $loadError, reloadToken: reloadToken)
                .ignoresSafeArea()

            if isLoading {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Color(red: 0.0, green: 0.443, blue: 0.890))
                    .scaleEffect(1.5)
            }

            if let message = loadError {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 40))
                        .foregroundColor(.orange)
                    Text("载入失败")
                        .font(.headline)
                        .foregroundColor(Color(red: 0.114, green: 0.114, blue: 0.122))
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("重新载入") {
                        loadError = nil
                        reloadToken += 1
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .preferredColorScheme(.light)
    }
}
