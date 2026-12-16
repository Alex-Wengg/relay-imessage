import AppIntents
import Foundation
import RelayCore

/// Called by the Relay Shortcuts. Each takes plain values (text, dates), because a
/// third-party action can't take the Messages app's own message type as a parameter.

struct ImportMessagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Messages to Relay"
    static let description = IntentDescription("Stores messages on this iPhone, in Relay's database. Messages already stored are skipped.")
    static let openAppWhenRun = false

    @Parameter(title: "Messages", description: "One dictionary per message: id, text, date, from, chatId, chatName.")
    var messages: [String]

    @Parameter(title: "Source", default: "sync")
    var source: String

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$messages) to Relay") { \.$source }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let store = AppStore.shared
        let owner = (try? store.state("owner.names"))?.split(separator: "\n").map(String.init) ?? []
        let parsed = ImportPayload.parse(messages, ownerNames: Set(owner))
        // Keep a few raw items, on the device only, so Setup can show what the Shortcut sent.
        try? store.setState("debug.lastPayload", messages.prefix(3).joined(separator: "\n\n"))
        try? store.setState("debug.lastRejected", parsed.rejected.prefix(3).joined(separator: "\n\n"))
        let result = try store.importMessages(parsed.messages, rejected: parsed.rejected.count, source: source)
        try? store.setState("setup.lastImportAt", ISO8601DateFormatter().string(from: Date()))
        try? store.setState("setup.lastImportSource", source)
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        return .result(value: result.description)
    }
}

struct SyncStartIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Relay Sync Start"
    static let description = IntentDescription("The date to sync from: a few minutes before the newest message Relay has, or 30 days ago on first sync.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<Date> {
        let cursor = try AppStore.shared.syncCursor()
        // Overlap by five minutes: messages with equal or late timestamps aren't missed,
        // and the repeats are dropped as duplicates.
        let start = cursor.map { $0.addingTimeInterval(-5 * 60) } ?? Date().addingTimeInterval(-30 * 86_400)
        return .result(value: start)
    }
}

struct ConfirmSentIntent: AppIntent {
    static let title: LocalizedStringResource = "Confirm Relay Message Sent"
    static let description = IntentDescription("Tells Relay a message it asked for was sent, so the next read includes it.")
    static let openAppWhenRun = false

    @Parameter(title: "Request ID")
    var requestID: String

    @Parameter(title: "Message ID")
    var messageID: String?

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try AppStore.shared.markSent(outboxID: requestID, messageGUID: messageID)
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        return .result(value: "ok")
    }
}
