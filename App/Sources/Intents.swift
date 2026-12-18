import AppIntents
import Foundation
import OSLog
import RelayCore
import UIKit
import UserNotifications

/// Relay's log lines: counts, keys and statuses only. Never message text or names.
let relayLog = Logger(subsystem: "dev.alexwengg.relay", category: "shortcut")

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
        let keep = try ShortcutBridge.messagesToKeep(parsed.messages, store: store)
        let complete = try ShortcutBridge.removalRange(store: store, read: parsed.messages.count + parsed.rejected.count,
                                                       rejected: parsed.rejected.count, dates: parsed.messages.map(\.date))
        let window = ShortcutBridge.openWindow(store: store)
        let result = try store.importMessages(keep, rejected: parsed.rejected.count, source: source, removeMissingIn: complete,
                                              checkOnlyBefore: try ShortcutBridge.checkOnlyBefore(store: store),
                                              kind: window?.kind, readSeconds: window?.seconds)
        let keys = items.first.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .map { $0.keys.sorted().joined(separator: ",") } ?? "(not JSON)"
        let mine = keep.filter(\.isFromMe).count
        let groups = parsed.messages.filter { $0.isGroup == true }.count
        let withMembers = parsed.messages.filter { !$0.participants.isEmpty }.count
        relayLog.notice("import: \(items.count, privacy: .public) items, \(keep.count, privacy: .public) kept, \(result.inserted, privacy: .public) new, \(result.duplicates, privacy: .public) duplicates, \(parsed.rejected.count, privacy: .public) unreadable, \(result.edited, privacy: .public) edited, \(result.removed, privacy: .public) removed; first item keys [\(keys, privacy: .public)]; from me \(mine, privacy: .public), in groups \(groups, privacy: .public), with members \(withMembers, privacy: .public)")
        try ShortcutBridge.finishImport(store: store, read: parsed.messages.count + parsed.rejected.count, oldest: parsed.messages.map(\.date).min())
        try? store.setState("setup.lastImportAt", ISO8601DateFormatter().string(from: Date()))
        await AutomationTest.noteRun(store: store)
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        // Your own chat isn't one to reply to: setup's test text lands there.
        let ownerHandle = ((try? store.state("owner.handle")) ?? nil) ?? ""
        let own = Set(((try? store.conversations()) ?? []).filter { $0.isOwnChat(ownerHandle: ownerHandle) }.map(\.name))
        let justIn = result.justIn.filter { !own.contains($0) }
        if !justIn.isEmpty {
            let newest = parsed.messages.filter { !$0.isFromMe }.map(\.date).max() ?? Date()
            relayLog.notice("ready: \(justIn.count, privacy: .public) chats, \(Int(Date().timeIntervalSince(newest)), privacy: .public) s after the newest text")
            await ReadySignal.post(justIn)
        }
        return .result(value: result.description)
    }
}

struct GetSyncWindowIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Relay Sync Window"
    static let description = IntentDescription("The dates Find Messages should read next: the last 30 days the first time, then only what's new.")
    static let openAppWhenRun = false

    @Parameter(title: "Shortcut Version")
    var version: String?

    @Parameter(title: "Copies", description: "ok, many or renamed: what the shortcut found when it counted its copies.")
    var copies: String?

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try? AppStore.shared.setState("bridge.lastRunAt", ISO8601DateFormatter().string(from: Date()))
        try? ShortcutBridge.recordCopies(copies, store: AppStore.shared)
        try? AppStore.shared.setState("bridge.shortcutVersion", version ?? "none")
        do { try ShortcutBridge.checkVersion(version) } catch let e as ShortcutBridge.OutdatedShortcut {
            relayLog.notice("sync window refused: shortcut version \(e.found, privacy: .public)")
            throw RelayIntentError(e.description)
        }
        let window = try ShortcutBridge.nextWindow(store: AppStore.shared, onScreen: await Self.relayOnScreen())
        try? AppStore.shared.setState("bridge.lastWindowAt", ISO8601DateFormatter().string(from: Date()))
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        relayLog.notice("sync window: \(window.kind, privacy: .public)\(window.newFrom == nil ? "" : " recheck", privacy: .public) \(window.start, privacy: .public) to \(window.end, privacy: .public), limit \(window.limit, privacy: .public)")
        return .result(value: ShortcutBridge.json(window))
    }

    /// Relay is open, and not just back from its own send. The "opened Relay" automation can
    /// ask before Relay has come up, so a background answer is checked again a moment later.
    static func relayOnScreen() async -> Bool {
        for attempt in 0..<2 {
            let (state, hop) = await MainActor.run { (UIApplication.shared.applicationState, NotificationSender.backFromSend()) }
            if hop { return false }
            if state != .background { return true }
            if attempt == 0 { try? await Task.sleep(for: .milliseconds(300)) }
        }
        return false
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
        relayLog.notice("text to send: \(next == ShortcutBridge.none ? "none" : "one handed over", privacy: .public)")
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        return .result(value: next)
    }
}

struct GetMessageTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Relay Message Text"
    static let description = IntentDescription("Just the text of a handed-over message, for Send Message.")
    static let openAppWhenRun = false

    @Parameter(title: "Request ID")
    var requestID: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        do { return .result(value: try ShortcutBridge.messageText(requestID: requestID, store: AppStore.shared)) } catch let e as ShortcutBridge.SendError {
            throw RelayIntentError(e.message)
        }
    }
}

struct GetMessageRecipientsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Relay Message Recipients"
    static let description = IntentDescription("Just who a handed-over message goes to, for Send Message.")
    static let openAppWhenRun = false

    @Parameter(title: "Request ID")
    var requestID: String

    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        do { return .result(value: try ShortcutBridge.messageRecipients(requestID: requestID, store: AppStore.shared)) } catch let e as ShortcutBridge.SendError {
            throw RelayIntentError(e.message)
        }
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
        relayLog.notice("text confirmed sent: \(requestID, privacy: .public)")
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [NotificationSender.notificationID(requestID)])
        await MainActor.run { NotificationCenter.default.post(name: .relayStoreChanged, object: nil) }
        return .result(value: (try? ShortcutBridge.afterSend(requestID: requestID, store: AppStore.shared)) ?? "sync")
    }
}

/// An error Shortcuts shows as is, and hands back to Relay as x-error's errorMessage.
struct RelayIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }
}
