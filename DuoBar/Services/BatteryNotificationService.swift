import Combine
import Foundation
import UserNotifications

@MainActor
final class BatteryNotificationService: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = BatteryNotificationService()
    @Published private(set) var permissionMessage: String?

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func requestPermission() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            permissionMessage = granted ? nil : localized("Allow DuoBar notifications in System Settings.")
            return granted
        } catch {
            permissionMessage = localized("Unable to enable notifications")
            return false
        }
    }

    func notifyVPNDisconnected(_ profile: VPNConnection) {
        let content = UNMutableNotificationContent()
        content.title = localized("VPN disconnected alert")
        content.body = localized("VPN profile %@ disconnected.", profile.displayName)
        deliver(content, identifier: "duobar.vpn-disconnected", errorMessage: "Unable to deliver VPN notification")
    }

    private func deliver(_ content: UNNotificationContent, identifier: String, errorMessage: String) {
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            guard error != nil else { return }
            Task { @MainActor in self.permissionMessage = localized(errorMessage) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void) {
        let isUpdate = response.notification.request.content.categoryIdentifier == HomebrewUpdateService.notificationCategory
        let install = response.actionIdentifier == HomebrewUpdateService.installAction
        if isUpdate && response.actionIdentifier != UNNotificationDismissActionIdentifier {
            Task { @MainActor in
                if install { HomebrewUpdateService.shared.installUpdate() }
                else { HomebrewUpdateService.shared.offerInstallation() }
            }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
