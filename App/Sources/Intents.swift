import AppIntents
import Foundation
import RelayCore
import UserNotifications

/// The actions the Relay Messages Shortcut calls. They take and return plain text,
/// because a third-party action can't take the Messages app's own message type.

struct ImportMessagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Messages to Relay"
    static let description = IntentDescription("Stores messages in Relay's database on this iPhone. Messages already stored are skipped.")
    static let openAppWhenRun = false

    @Parameter(title: "Messages", description: "One dictionary per message: text, date, from, chatId, chatName, members.")
    var messages: [String]?

    @Parameter(title: "Source", default: "shortcut")
    var source: String

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$messages) to Relay") { \.$source }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let store = AppStore.shared
        let items = messages ?? []
        var owner = (try? store.state("owner.names"))?.split(separator: "\n").map(String.init) ?? []
        if let handle = try? store.state("owner.handle") { owner.append(handle) }
        let parsed = ImportPayload.parse(items, ownerNames: Set(owner))
        // A few raw items stay on the device so Setup can show what the Shortcut sent.
        try? store.setState("debug.lastPayload", items.prefix(3).joined(separator: "\n\n"))
        try? store.setState("debug.lastRejected", parsed.rejected.prefix(3).joined(separator: "\n\n"))
        let result = try store.importMessages(parsed.messages, rejected: parsed.rejected.count, source: source)
        try ShortcutBridge.recordImport(store: store, received: items.count, oldest: parsed.messages.map(\.date).min())
        try? store.setState("setup.lastImportAt", ISO8601DateFormatter().string(from: Date()))
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        return .result(value: result.description)
    }
}

struct GetSyncWindowIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Relay Sync Window"
    static let description = IntentDescription("The dates Find Messages should read next: the last 30 days the first time, then only what's new.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try? AppStore.shared.setState("bridge.lastRunAt", ISO8601DateFormatter().string(from: Date()))
        let window = try ShortcutBridge.nextWindow(store: AppStore.shared)
        return .result(value: ShortcutBridge.json(window))
    }
}

struct GetPendingTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Relay Text to Send"
    static let description = IntentDescription("A text you asked Relay to send, with the numbers to send it to, or \"none\".")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        // Every run of the Shortcut starts here, so this is how Setup knows it ran.
        try? AppStore.shared.setState("bridge.lastRunAt", ISO8601DateFormatter().string(from: Date()))
        let next = try ShortcutBridge.nextSend(store: AppStore.shared)
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        return .result(value: next)
    }
}

struct ConfirmSentIntent: AppIntent {
    static let title: LocalizedStringResource = "Confirm Relay Text Sent"
    static let description = IntentDescription("Tells Relay a text was sent, so the next read of that chat includes it.")
    static let openAppWhenRun = false

    @Parameter(title: "Request ID")
    var requestID: String

    @Parameter(title: "Message ID")
    var messageID: String?

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try AppStore.shared.markSent(outboxID: requestID, messageGUID: messageID)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [NotificationSender.notificationID(requestID)])
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        return .result(value: "ok")
    }
}
