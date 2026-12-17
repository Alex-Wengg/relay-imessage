import Foundation

/// What the Relay Messages Shortcut asks the app, as plain text it can read with
/// "Get Dictionary from Input". Kept here, not in the app, so it's tested.
public enum ShortcutBridge {
    public static let none = "none"
    /// The Relay Messages Shortcut this app expects. The Shortcut sends its own version
    /// with every sync, so an old copy left in Shortcuts is caught instead of failing.
    public static let shortcutVersion = 7

    public struct OutdatedShortcut: Error, CustomStringConvertible {
        public let found: Int
        public var description: String {
            "Your Relay Messages shortcut is out of date. In Shortcuts, delete every Relay Messages shortcut, then add it again from Relay."
        }
    }

    /// Throws if the Shortcut that's running isn't the one this app ships.
    public static func checkVersion(_ sent: String?) throws {
        let found = Int(sent?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
        if found < shortcutVersion { throw OutdatedShortcut(found: found) }
    }

    // MARK: Copies of the shortcut

    static let copiesKey = "bridge.shortcutCopies"

    /// What the shortcut found when it counted its copies: "ok", "many" (more than one
    /// Relay Messages, numbered or not) or "renamed" (none named exactly Relay Messages).
    /// It counts on its own and reports only that word, so no shortcut names reach
    /// Relay and Shortcuts doesn't ask to share them. Nil (an older shortcut) keeps the last report.
    public static func recordCopies(_ verdict: String?, store: MessageStore) throws {
        guard let verdict = verdict?.trimmingCharacters(in: .whitespacesAndNewlines), !verdict.isEmpty else { return }
        try store.setState(copiesKey, verdict)
    }

    /// What's wrong with the user's copies of the shortcut, if anything: more than one
    /// (each runs its own automations), or one Relay can't open because it's numbered.
    public static func copiesProblem(store: MessageStore) -> String? {
        switch (try? store.state(copiesKey)) ?? nil {
        case "many"?:
            return "You have more than one Relay Messages shortcut. Each one runs on its own: in Shortcuts, delete all but one."
        case "renamed"?:
            return "No shortcut is named exactly “Relay Messages” (yours may be “Relay Messages 1”). In Shortcuts, rename it to exactly that so Relay can open it."
        default:
            return nil
        }
    }

    /// The text of a handed-over send, alone: Shortcuts shows it in its one-time
    /// permission prompt, so it shouldn't carry the id and numbers around it.
    public static func messageText(requestID: String, store: MessageStore) throws -> String {
        guard let item = try store.outboxItem(id: requestID), item.status == .sending || item.status == .pending else {
            throw SendError(message: "that text isn't waiting to be sent any more")
        }
        return item.text
    }

    // MARK: Sync windows

    /// A date range for Find Messages. The first one reads a small slice: the newest
    /// messages, from which only the `chats` most recent chats are kept, `perChat` each.
    /// Later ones read only what's new since the newest stored message. The Shortcut looks
    /// up members (Contacts) for at most `chats` chats a run.
    public struct Window: Codable, Equatable {
        public var kind: String
        public var start: Date
        public var end: Date
        public var limit: Int
        public var perChat: Int?
        public var chats: Int?
    }

    /// Setup reads this many of the newest messages and keeps this many per chat: Ben's
    /// "10 messages per channel". Importing through Shortcuts is slow and heats the phone.
    public static let firstLimit = 150
    public static let firstPerChat = 10
    public static let firstSyncDays: Double = 30
    /// Most people text a few people: setup keeps the most recent chats only. Others
    /// join when a new message arrives in them. It also keeps the Shortcut's Contacts
    /// lookups small; Shortcuts refuses to hand an app hundreds of contacts.
    public static let firstChats = 15
    /// Chats whose members a later sync looks up, at most.
    public static let newChats = 30
    /// Later syncs read everything new, up to this many at once.
    public static let newLimit = 300
    /// Re-read a few minutes before the newest stored message: messages with equal or
    /// slightly late timestamps aren't missed, and the repeats are dropped as duplicates.
    static let overlap: TimeInterval = 5 * 60

    public static func nextWindow(store: MessageStore, now: Date = Date()) throws -> Window {
        let window: Window
        if let cursor = try store.syncCursor() {
            window = Window(kind: "new", start: cursor.addingTimeInterval(-overlap), end: now.addingTimeInterval(3600),
                            limit: newLimit, perChat: nil, chats: newChats)
        } else {
            window = Window(kind: "first", start: now.addingTimeInterval(-firstSyncDays * 86_400), end: now.addingTimeInterval(3600),
                            limit: firstLimit, perChat: firstPerChat, chats: firstChats)
        }
        try save(window, "sync.window", store)
        return window
    }

    /// The window as the Shortcut reads it.
    public static func json(_ w: Window) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return encode(["kind": w.kind, "start": iso.string(from: w.start), "end": iso.string(from: w.end), "limit": String(w.limit),
                       "chats": String(w.chats ?? newChats)])
    }

    /// The messages to store from what the Shortcut read: on the first sync, the newest
    /// `perChat` of each of the `chats` most recent chats; after that, all of them.
    /// The Shortcut looks up members for the chats it counts as the most recent, and a
    /// chat Relay rejects (no name) still uses up one of those, so the chats that came
    /// with members are the ones kept: every kept chat then has numbers to send to.
    public static func messagesToKeep(_ messages: [IncomingMessage], store: MessageStore) throws -> [IncomingMessage] {
        guard let w = try load(Window.self, "sync.window", store), let perChat = w.perChat else { return messages }
        let byChat = Dictionary(grouping: messages, by: \.conversationID).values
            .map { $0.sorted { $0.date > $1.date } }
            .sorted { $0[0].date > $1[0].date }
        let withMembers = byChat.filter { $0.contains { !$0.participants.isEmpty } }
        let pool = withMembers.isEmpty ? byChat : withMembers
        return pool.prefix(w.chats ?? pool.count)
            .flatMap { $0.prefix(perChat) }
            .sorted { $0.date < $1.date }
    }

    /// The window has been used.
    public static func finishImport(store: MessageStore) throws {
        try store.setState("sync.window", nil)
    }

    // MARK: Sending

    /// The next text to send, with the numbers to send it to, or `none`. A text whose
    /// chat has a member Relay has no number for is failed here instead of being sent to
    /// a partial list, which would start a new group.
    public static func nextSend(store: MessageStore, now: Date = Date()) throws -> String {
        while let item = try store.claimNextPending(now: now) {
            if let to = item.recipients, !to.isEmpty {
                return encode(["id": item.id, "text": item.text, "to": to])
            }
            guard let conv = try store.conversation(id: item.conversationID) else {
                try store.markFailed(outboxID: item.id, error: "that chat isn't in Relay any more")
                continue
            }
            let missing = conv.participants.filter { $0.handle == nil }
            if conv.participants.isEmpty || !missing.isEmpty {
                let who = missing.compactMap(\.name).joined(separator: ", ")
                try store.markFailed(outboxID: item.id, error: "Relay doesn't have a number for \(who.isEmpty ? conv.name : who) yet. Open that chat in Messages, then try again.")
                continue
            }
            var seen = Set<String>()
            let to = conv.participants.compactMap(\.handle).filter { seen.insert($0).inserted }
            return encode(["id": item.id, "text": item.text, "to": to])
        }
        return none
    }

    /// Setup's test text to yourself. Sending it during the first run makes Shortcuts ask
    /// for every permission then, so none pops up later when Relay sends for real.
    @discardableResult
    /// Once one test text has gone to this number, retries don't send another, and
    /// tapping Start again replaces a test still waiting instead of adding a second.
    public static func queueSetupTest(store: MessageStore, to handle: String, now: Date = Date()) throws -> OutboxItem {
        if let sent = try store.lastSent(conversationID: "setup-test"), sent.recipients == [handle] { return sent }
        try store.cancelPending(conversationID: "setup-test", reason: "replaced by a newer test")
        return try store.enqueue(conversationID: "setup-test", text: "Relay is set up ✓ This text checks that Relay can send for you.",
                          now: now, recipients: [handle])
    }

    /// Waits for the Shortcut to report a text sent or failed.
    public static func waitForSend(store: MessageStore, id: String, timeout: TimeInterval = 20) async throws -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = try store.outboxItem(id: id) {
                switch item.status {
                case .sent: return item.messageGUID
                case .failed: throw SendError(message: item.error ?? "the Shortcut couldn't send it")
                case .pending, .sending: break
                }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        try store.markFailed(outboxID: id, error: "the Relay Messages Shortcut didn't run")
        throw SendError(message: "the Relay Messages Shortcut didn't run. Check that its automations are on in Shortcuts → Automation.")
    }

    public struct SendError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    // MARK: Helpers

    static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func load<T: Decodable>(_ type: T.Type, _ key: String, _ store: MessageStore) throws -> T? {
        guard let s = try store.state(key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: Data(s.utf8))
    }

    static func save<T: Encodable>(_ value: T?, _ key: String, _ store: MessageStore) throws {
        try store.setState(key, value.flatMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) })
    }
}
