import Foundation
import RelayCore
import Security
import UserNotifications

/// Sends through the Relay Messages Shortcut without leaving the app: a local
/// notification fires the Shortcut's "notification from Relay" automation, which takes the
/// text from Relay, sends it with Messages and confirms. The notification says only that
/// a text is being sent, never what it says.
final class NotificationSender: MessageSender {
    static func notificationID(_ outboxID: String) -> String { "send-\(outboxID)" }

    func send(_ item: OutboxItem) async throws -> String? {
        let content = UNMutableNotificationContent()
        content.title = "Relay"
        content.body = "Sending your text…"
        let center = UNUserNotificationCenter.current()
        try await center.add(UNNotificationRequest(identifier: Self.notificationID(item.id), content: content, trigger: nil))
        relayLog.notice("send notification posted: \(item.id, privacy: .public)")
        defer { center.removeDeliveredNotifications(withIdentifiers: [Self.notificationID(item.id)]) }
        do {
            let guid = try await ShortcutBridge.waitForSend(store: AppStore.shared, id: item.id)
            relayLog.notice("send done: \(item.id, privacy: .public)")
            return guid
        } catch {
            relayLog.error("send failed: \(item.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }
}

/// Shows Relay's own notifications while Relay is open: a notification that isn't
/// delivered doesn't fire the Shortcut's automation.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}

/// The OpenRouter key, in the Keychain, readable only on this device after first unlock.
enum Keychain {
    static let service = "dev.alexwengg.relay.openrouter"

    static func read() -> String? {
        var out: CFTypeRef?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)?.nonEmpty
    }

    static func write(_ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(q as CFDictionary)
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
