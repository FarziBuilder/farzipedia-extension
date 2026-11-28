import SwiftUI
import UserNotifications

@main
struct FarziPediaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = CodexStore.shared

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(store)
                .tint(Theme.vermillion)
        }
    }
}

enum Route: Hashable {
    case render(String)
    case codex(String)
}

/// Background-session relaunches and notification taps.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        BackgroundWriter.shared.reconnect()
        return true
    }

    /// iOS relaunches the app when a background writing or publishing task finishes.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundWriter.sessionID else { return completionHandler() }
        BackgroundWriter.shared.backgroundCompletion = completionHandler
        BackgroundWriter.shared.reconnect()
    }

    /// Tapping "Thy codex is ready" opens that codex.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let id = response.notification.request.content.userInfo["codex"] as? String {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .fpOpenCodex, object: id) }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
