import UIKit
import UserNotifications

enum RemoteFileAlerts {
    static let category = "porthole.file-offer"
    static let accept = "porthole.accept-files"
    static let addressChanged = Notification.Name("porthole.pushAddressChanged")
    static let opened = Notification.Name("porthole.remoteFileAlertOpened")
    static var address: String?
    private static var requested = false
    private static var pendingPC: String?

    static func configure() {
        let action = UNNotificationAction(identifier: accept, title: "Accept", options: .foreground)
        let offer = UNNotificationCategory(identifier: category, actions: [action], intentIdentifiers: [])
        UNUserNotificationCenter.current().setNotificationCategories([offer])
    }

    @MainActor
    static func requestAddress() {
        guard !requested else { return }
        requested = true
        UIApplication.shared.registerForRemoteNotifications()
    }

    static func registered(_ bytes: Data) {
        address = bytes.map { String(format: "%02x", $0) }.joined()
        NotificationCenter.default.post(name: addressChanged, object: nil)
    }

    static func failed() { requested = false }

    static func didOpen(_ fingerprint: String) {
        pendingPC = fingerprint
        NotificationCenter.default.post(name: opened, object: nil)
    }

    static func takeOpenedPC() -> String? {
        defer { pendingPC = nil }
        return pendingPC
    }
}

final class RemoteFileAlertRegistration: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        RemoteFileAlerts.registered(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        RemoteFileAlerts.failed()
        DiagnosticLog.note("file notification: this install could not register with APNs")
    }
}
