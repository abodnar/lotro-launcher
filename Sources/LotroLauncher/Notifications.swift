import AppKit
import UserNotifications

/// Touched only once someone asks to be told something, because macOS allows it only inside a real app.
final class Notifications: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let live = Notifications()

    /// macOS asks the person the first time, and repeats their answer after that.
    func allow() async -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func post(_ title: String, _ detail: String) async -> Bool {
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.sound) = (title, detail, .default)
        return (try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: title, content: content, trigger: nil))) != nil
    }

    /// Without this, nothing shows while the launcher is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in showMainWindow() }
        completionHandler()
    }
}
