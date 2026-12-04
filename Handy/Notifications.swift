import SwiftUI
import UserNotifications

/// Notifications from agentd when a session finishes or needs you. They carry the machine's
/// URL and the session id; "Reply" answers from the notification itself, and the content
/// extension (HandyNotification) shows the chat when you long-press one.
enum Notifications {
    static let category = "SESSION"
    static let reply = "reply"

    static func setUp() {
        let reply = UNTextInputNotificationAction(identifier: reply, title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Reply to Claude")
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: category, actions: [reply], intentIdentifiers: [], options: []),
        ])
        Task {
            if (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) == true {
                await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor var store: Store?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Hand agentd the Live Activity tokens from launch, not from a screen: when agentd
        // starts the activity, iOS wakes the app in the background just to deliver its update
        // token, and no screen loads then. Without that token the activity can't be updated
        // or ended, and goes stale or disappears.
        let saved = UserDefaults.standard.data(forKey: "machines").flatMap { try? JSONDecoder().decode([Host].self, from: $0) } ?? []
        if Demo.screen == nil && !saved.isEmpty {
            Task { await LiveActivity.register(saved) }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in store?.deviceToken = hex }
    }

    /// In the app: banner, unless that chat is already on screen.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        let session = n.request.content.userInfo["session"] as? String
        let visible = await MainActor.run { store?.visible }
        return session != nil && session == visible ? [] : [.banner, .list, .sound]
    }

    /// A reply typed into the notification goes straight to the session; a tap opens its chat.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        let info = r.notification.request.content.userInfo
        guard let url = info["url"] as? String, let session = info["session"] as? String else { return }
        if let reply = r as? UNTextInputNotificationResponse {
            _ = try? await API(url: url).send(session, reply.userText)
            return
        }
        let hostName = info["host"] as? String ?? ""
        let title = r.notification.request.content.title
        await MainActor.run {
            let host = store?.host(named: hostName) ?? Host(name: hostName, url: url, online: true)
            store?.opening = Route(host: host, id: session, title: title)
        }
    }
}
