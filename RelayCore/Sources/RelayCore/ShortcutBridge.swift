import Foundation

/// What the Relay Messages Shortcut asks the app, as plain text it can read with
/// "Get Dictionary from Input". Kept here, not in the app, so it's tested.
public enum ShortcutBridge {
    public static let none = "none"

    // MARK: Sync windows

    /// A date range for Find Messages. "new" reads from just before the newest stored
    /// message; "gap" goes back for messages a full window had to leave out.
    public struct Window: Codable, Equatable {
        public var kind: String
        public var start: Date
        public var end: Date
        public var limit: Int
    }

    public static let firstSyncDays: Double = 30
    public static let defaultLimit = 300
    /// Re-read a few minutes before the newest stored message: messages with equal or
    /// slightly late timestamps aren't missed, and the repeats are dropped as duplicates.
    static let overlap: TimeInterval = 5 * 60

    public static func nextWindow(store: MessageStore, now: Date = Date()) throws -> Window {
        let limit = (try store.state("sync.limit")).flatMap(Int.init) ?? defaultLimit
        let window: Window
        if let gap = try load(Window.self, "sync.gap", store), try store.state("sync.lastKind") != "gap" {
            window = Window(kind: "gap", start: gap.start, end: gap.end, limit: limit)
        } else if let cursor = try store.syncCursor() {
            window = Window(kind: "new", start: cursor.addingTimeInterval(-overlap), end: now.addingTimeInterval(3600), limit: limit)
        } else {
            window = Window(kind: "new", start: now.addingTimeInterval(-firstSyncDays * 86_400), end: now.addingTimeInterval(3600), limit: limit)
        }
        try save(window, "sync.window", store)
        return window
    }

    /// The window as the Shortcut reads it.
    public static func json(_ w: Window) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return encode(["kind": w.kind, "start": iso.string(from: w.start), "end": iso.string(from: w.end), "limit": String(w.limit)])
    }

    /// After an import: if the window came back full, the older part of it wasn't read,
    /// so it's remembered as a gap for a later run. A gap that came back short is closed.
    public static func recordImport(store: MessageStore, received: Int, oldest: Date?) throws {
        guard let window = try load(Window.self, "sync.window", store) else { return }
        var gap = try load(Window.self, "sync.gap", store)
        if received >= window.limit, let oldest, oldest > window.start {
            let missed = Window(kind: "gap", start: window.start, end: oldest.addingTimeInterval(1), limit: window.limit)
            gap = gap.map { Window(kind: "gap", start: min($0.start, missed.start), end: max($0.end, missed.end), limit: window.limit) } ?? missed
            if window.kind == "gap" { gap = missed }
        } else if window.kind == "gap" {
            gap = nil
        }
        try save(gap, "sync.gap", store)
        try store.setState("sync.lastKind", window.kind)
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
            return encode(["id": item.id, "text": item.text, "to": conv.participants.compactMap(\.handle)])
        }
        return none
    }

    /// Setup's test text to yourself. Sending it during the first run makes Shortcuts ask
    /// for every permission then, so none pops up later when Relay sends for real.
    @discardableResult
    public static func queueSetupTest(store: MessageStore, to handle: String, now: Date = Date()) throws -> OutboxItem {
        try store.enqueue(conversationID: "setup-test", text: "Relay is set up ✓ This text checks that Relay can send for you.",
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
