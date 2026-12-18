import Foundation
import RelayCore
import Security
import UIKit
import UserNotifications

/// Sends through the Relay Messages Shortcut. With Relay in the background (the glasses
/// case), a local notification fires the Shortcut's "notification from Relay" automation,
/// which takes the text from Relay, sends it with Messages and confirms, without leaving
/// anything on screen. The notification says only that a text is being sent, never what.
/// iOS doesn't run that automation while Relay is on screen, so then Relay runs the
/// shortcut directly: Shortcuts opens for a moment and comes back. That run only sends;
/// coming back to Relay runs the "opened" automation, which syncs in the background.
final class NotificationSender: MessageSender {
    static func notificationID(_ outboxID: String) -> String { "send-\(outboxID)" }

    /// When Relay last went to Shortcuts to send. Coming back from that isn't the user
    /// opening Relay, so it doesn't start a deeper recheck.
    @MainActor static var hopAt: Date?
    @MainActor static func backFromSend() -> Bool {
        defer { hopAt = nil }
        return hopAt.map { Date().timeIntervalSince($0) < 120 } ?? false
    }

    func send(_ item: OutboxItem) async throws -> String? {
        let onScreen = await MainActor.run { UIApplication.shared.applicationState == .active }
        if onScreen {
            try? ShortcutBridge.expectDirectSend(id: item.id, store: AppStore.shared)
            var c = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
            c.queryItems = [URLQueryItem(name: "name", value: AppModel.shortcutName),
                            URLQueryItem(name: "x-success", value: "relay://ran"),
                            URLQueryItem(name: "x-error", value: "relay://ran-failed?id=\(item.id)")]
            if let url = c.url { await MainActor.run { Self.hopAt = Date(); UIApplication.shared.open(url) } }
            relayLog.notice("send: Relay on screen, running the shortcut directly: \(item.id, privacy: .public)")
            do {
                let guid = try await ShortcutBridge.waitForSend(store: AppStore.shared, id: item.id, timeout: 30)
                relayLog.notice("send done: \(item.id, privacy: .public)")
                return guid
            } catch {
                relayLog.error("send failed: \(item.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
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
/// delivered doesn't fire the Shortcut's automation. Only the ready click has a sound.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

/// The click after a new text: Messages has already notified (on the glasses), and this
/// says Relay has the text too, so "reply to that" will find it. One notification at a
/// time: each new one replaces the last. Its automation run finds nothing new, so it
/// doesn't click again.
enum ReadySignal {
    static let id = "relay-ready"

    /// `chats` newest last, as the sync reports them.
    static func post(_ chats: [String]) async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        let names = Array(chats.reversed())
        let content = UNMutableNotificationContent()
        content.title = "Relay"
        content.body = "Ready to reply to " + (names.count <= 2
            ? names.joined(separator: " and ")
            : names.prefix(2).joined(separator: ", ") + " and \(names.count - 2) more")
        content.sound = UNNotificationSound(named: UNNotificationSoundName("click.caf"))
        content.threadIdentifier = id
        try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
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
