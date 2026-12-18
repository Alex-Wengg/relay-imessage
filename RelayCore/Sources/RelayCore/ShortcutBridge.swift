import Foundation

/// What the Relay Messages Shortcut asks the app, as plain text it can read with
/// "Get Dictionary from Input". Kept here, not in the app, so it's tested.
public enum ShortcutBridge {
    public static let none = "none"
    /// The Relay Messages Shortcut this app expects. The Shortcut sends its own version
    /// with every sync, so an old copy left in Shortcuts is caught instead of failing.
    public static let shortcutVersion = 13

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

    /// Who a handed-over send goes to, alone. Send Message takes its recipients from here,
    /// not from the handoff, so Shortcuts' send prompt shows the address and the text,
    /// not Relay's id and JSON.
    public static func messageRecipients(requestID: String, store: MessageStore) throws -> [String] {
        guard let item = try store.outboxItem(id: requestID), item.status == .sending || item.status == .pending else {
            throw SendError(message: "that text isn't waiting to be sent any more")
        }
        if let to = item.recipients, !to.isEmpty { return to }
        guard let conv = try store.conversation(id: item.conversationID) else {
            throw SendError(message: "that chat isn't in Relay any more")
        }
        var seen = Set<String>()
        return conv.participants.compactMap(\.handle).filter { seen.insert($0).inserted }
    }

    // MARK: Sync windows

    /// A date range for Find Messages. The first one reads a slice: the newest messages
    /// (how many and how far back, the user picks), from which the `chats` most recent chats are kept,
    /// `perChat` each. Shortcuts can only read by date, not by chat: Find Messages has no
    /// chat filter, and Find Conversation's last-active dates proved stale on iOS 27.3.
    /// Later ones read only what's new since the newest stored message. The Shortcut looks
    /// up members (Contacts) for at most `chats` chats a run.
    public struct Window: Codable, Equatable {
        public var kind: String
        public var start: Date
        public var end: Date
        public var limit: Int
        public var perChat: Int?
        public var chats: Int?
        /// When Relay handed the window out. A new-texts window reads up to then.
        public var madeAt: Date?
        /// Another run's window was still open: two runs at once share one saved window, so
        /// neither can tell which read it's holding.
        public var overlapped: Bool?
        /// A recheck reads further back than what's new: texts before this are only compared
        /// with what Relay has, never added.
        public var newFrom: Date?
    }

    /// Setup reads the newest this many messages, going back at most `firstDays` (the
    /// user picks both in step 2), and keeps this many per chat: Ben's "10 messages per
    /// channel". Importing through Shortcuts is slow and heats the phone, so it's one read.
    public static let firstLimit = 300
    public static let firstLimitRange = 50...1000
    public static let firstDayChoices = [7, 30, 90, 365]
    static let firstLimitKey = "sync.firstLimit", firstDaysKey = "sync.firstDays"
    public static func firstLimit(store: MessageStore) -> Int {
        ((try? store.state(firstLimitKey)) ?? nil).flatMap(Int.init) ?? firstLimit
    }
    public static func setFirstLimit(_ n: Int, store: MessageStore) throws {
        try store.setState(firstLimitKey, String(min(max(n, firstLimitRange.lowerBound), firstLimitRange.upperBound)))
    }
    public static func firstDays(store: MessageStore) -> Int {
        ((try? store.state(firstDaysKey)) ?? nil).flatMap(Int.init) ?? Int(firstSyncDays)
    }
    public static func setFirstDays(_ d: Int, store: MessageStore) throws {
        try store.setState(firstDaysKey, String(max(1, d)))
    }
    public static let firstPerChat = 10
    public static let firstSyncDays: Double = 30
    /// The chats setup keeps, at most. It also keeps the Shortcut's Contacts lookups small;
    /// Shortcuts refuses to hand an app hundreds of contacts.
    public static let firstChats = 40
    /// Chats whose members a later sync looks up, at most.
    public static let newChats = 30
    /// Later syncs read everything new, up to this many at once.
    public static let newLimit = 300
    /// Re-read a few minutes before the newest stored message: messages with equal or
    /// slightly late timestamps aren't missed, and the repeats are dropped as duplicates.
    static let overlap: TimeInterval = 5 * 60
    /// Each sync of new texts also reads the last half hour again, so a text unsent (iMessage
    /// allows 2 minutes) or edited (15 minutes) after Relay stored it is caught.
    static let recheck: TimeInterval = 30 * 60
    /// Opening Relay rechecks further back, for a text deleted or edited a while ago: the
    /// newest this many texts in the import range. Background syncs stay quick.
    public static let deepLimit = 150
    /// While Relay is on screen, a sync rechecks that far at most this often.
    static let deepEvery: TimeInterval = 60
    static let openedKey = "app.openedAt", deepKey = "sync.deepAt"

    /// Relay came on screen (not back from its own send): the next sync rechecks further back.
    public static func noteOpened(store: MessageStore, now: Date = Date()) throws {
        try store.setState(openedKey, iso(now))
    }

    // MARK: How far back

    /// How far back to fill in older chats, if the user asks for it in Setup: setup imports
    /// only the newest texts, and later runs fill in older ones, a batch every other sync,
    /// until the range is covered. Off unless chosen, since a new text can wait a sync then.
    public enum ImportRange: String, CaseIterable, Sendable {
        case week, month, year, all
        public var label: String {
            switch self { case .week: "Last week"; case .month: "Last 30 days"; case .year: "Last year"; case .all: "Everything" }
        }
        public var shortLabel: String {
            switch self { case .week: "Week"; case .month: "30 days"; case .year: "Year"; case .all: "All" }
        }
        public func start(now: Date) -> Date {
            switch self {
            case .week: now.addingTimeInterval(-7 * 86_400)
            case .month: now.addingTimeInterval(-30 * 86_400)
            case .year: now.addingTimeInterval(-365 * 86_400)
            case .all: Date(timeIntervalSince1970: 978_307_200)  // 2001, before iMessage
            }
        }
    }

    /// `coveredKey`: the import is complete back to this date (everything newer has been read).
    static let rangeKey = "sync.range", coveredKey = "sync.coveredBackTo", lastKindKey = "sync.lastKind"
    /// A batch of older messages: read this many a run, look up members for this many chats.
    public static let olderLimit = 300
    public static let olderChats = 40

    /// The range older chats are filled in to, or nil: only what setup read.
    public static func fillRange(store: MessageStore) -> ImportRange? {
        ((try? store.state(rangeKey)) ?? nil).flatMap(ImportRange.init(rawValue:))
    }

    /// How far a recheck may look: the fill range, else 30 days.
    static func range(store: MessageStore) -> ImportRange { fillRange(store: store) ?? .month }

    /// Changing the range needs nothing else: a longer one reads on from where the import
    /// is complete, a shorter one is already covered, nil stops filling in.
    public static func setRange(_ r: ImportRange?, store: MessageStore) throws {
        try store.setState(rangeKey, r?.rawValue)
    }

    /// Where the import is complete back to: everything newer has been read.
    public static func importedBackTo(store: MessageStore) -> Date? {
        ((try? store.state(coveredKey)) ?? nil).flatMap(parseISO)
    }

    /// Where the older batches have reached, or nil when there are none to run: filling in
    /// is off, the range is covered, or nothing is imported yet. A second of slack: stored
    /// dates lose a little precision.
    public static func olderBefore(store: MessageStore, now: Date = Date()) -> Date? {
        guard let r = fillRange(store: store), let d = importedBackTo(store: store) else { return nil }
        return d > r.start(now: now).addingTimeInterval(1) ? d : nil
    }

    /// For Setup: how far the import has got.
    public static func importStatus(store: MessageStore, now: Date = Date()) -> String {
        guard (try? store.syncCursor()) ?? nil != nil else { return "Not imported yet." }
        if let before = olderBefore(store: store, now: now) {
            return "Importing older chats in the background, a batch every other sync: back to \(before.formatted(date: .abbreviated, time: .omitted)) so far. Until it's done, a new text can wait one sync."
        }
        if let r = fillRange(store: store) { return "\(r.label): all in, 10 messages per chat." }
        let back = importedBackTo(store: store).map { " back to \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
        return "Your newest texts\(back), 10 per chat. Other chats come in when someone texts."
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.string(from: d)
    }
    static func parseISO(_ s: String) -> Date? {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.date(from: s)
    }

    /// The next window: the first import; then new texts, alternating with a batch of
    /// older ones while the chosen range isn't covered yet.
    /// `onScreen`: Relay is open (the user may be looking for a change they made in Messages).
    public static func nextWindow(store: MessageStore, now: Date = Date(), onScreen: Bool = false) throws -> Window {
        let window: Window
        let lastKind = (try? store.state(lastKindKey)) ?? nil
        let open = try load(Window.self, "sync.window", store) != nil
        if let cursor = try store.syncCursor() {
            if lastKind != "older", let before = olderBefore(store: store, now: now) {
                // The newest messages older than where the last batch stopped. A second of
                // overlap so messages sharing that timestamp aren't missed; repeats are dropped.
                window = Window(kind: "older", start: range(store: store).start(now: now), end: before.addingTimeInterval(1),
                                limit: olderLimit, perChat: firstPerChat, chats: olderChats, madeAt: now)
            } else {
                let recent = min(cursor.addingTimeInterval(-overlap), now.addingTimeInterval(-recheck))
                let opened = ((try? store.state(openedKey)) ?? nil).flatMap(parseISO)
                let deepAt = ((try? store.state(deepKey)) ?? nil).flatMap(parseISO)
                let opening = opened.map { $0 > deepAt ?? .distantPast } ?? false
                let due = deepAt.map { now.timeIntervalSince($0) >= deepEvery } ?? true
                if opening || (onScreen && due) {
                    try store.setState(deepKey, iso(now))
                    window = Window(kind: "new", start: min(recent, range(store: store).start(now: now)), end: now.addingTimeInterval(3600),
                                    limit: deepLimit, perChat: nil, chats: newChats, madeAt: now, overlapped: open, newFrom: recent)
                } else {
                    window = Window(kind: "new", start: recent, end: now.addingTimeInterval(3600), limit: newLimit, perChat: nil,
                                    chats: newChats, madeAt: now, overlapped: open)
                }
            }
        } else {
            window = Window(kind: "first", start: now.addingTimeInterval(-Double(firstDays(store: store)) * 86_400), end: now.addingTimeInterval(3600),
                            limit: firstLimit(store: store), perChat: firstPerChat, chats: firstChats, madeAt: now)
        }
        try save(window, "sync.window", store)
        return window
    }

    /// The open window's kind and how long ago Relay handed it out: the Shortcut's read time.
    public static func openWindow(store: MessageStore, now: Date = Date()) -> (kind: String, seconds: Double?)? {
        guard let w = try? load(Window.self, "sync.window", store) else { return nil }
        return (w.kind, w.madeAt.map { now.timeIntervalSince($0) })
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
        // A text read twice in one run (two reads overlapping) is kept once.
        var seen = Set<String>()
        let messages = messages.filter { seen.insert($0.guid).inserted }
        guard let w = try load(Window.self, "sync.window", store), let perChat = w.perChat else { return messages }
        if w.kind == "older" {
            // Older batches fill each chat up to `perChat`: a chat that already has its ten
            // newest gets nothing older; a chat seen for the first time gets its newest ten
            // from this batch, with or without members (it gets numbers once it's active).
            return try Dictionary(grouping: messages, by: \.conversationID).flatMap { id, msgs -> [IncomingMessage] in
                let have = try store.conversation(id: id)?.messageCount ?? 0
                return Array(msgs.sorted { $0.date > $1.date }.prefix(max(0, perChat - have)))
            }.sorted { $0.date < $1.date }
        }
        let byChat = Dictionary(grouping: messages, by: \.conversationID).values
            .map { $0.sorted { $0.date > $1.date } }
            .sorted { $0[0].date > $1[0].date }
        let withMembers = byChat.filter { $0.contains { !$0.participants.isEmpty } }
        let pool = withMembers.isEmpty ? byChat : withMembers
        return pool.prefix(w.chats ?? pool.count)
            .flatMap { $0.prefix(perChat) }
            .sorted { $0.date < $1.date }
    }

    /// The stretch of time a sync read completely, where a stored text that didn't come back
    /// was unsent or deleted in Messages. Only a sync of new texts qualifies, run on its own,
    /// with nothing unreadable and only dates inside its window. Find Messages reads newest
    /// first, so a read that hit its limit is whole back to its oldest text; a shorter one,
    /// to the window's start, less a minute for its edge. Anything after the window was
    /// handed out is left alone. A wrong removal mends itself at the next sync that reads
    /// that time again. Nil means remove nothing.
    public static func removalRange(store: MessageStore, read: Int, rejected: Int, dates: [Date]) throws -> ClosedRange<Date>? {
        guard let w = try load(Window.self, "sync.window", store), w.kind == "new", let madeAt = w.madeAt,
              w.overlapped != true, rejected == 0,
              dates.allSatisfy({ $0 >= w.start.addingTimeInterval(-2) && $0 <= w.end }) else { return nil }
        let from: Date
        if read >= w.limit {
            guard let oldest = dates.min() else { return nil }
            from = oldest.addingTimeInterval(0.001)
        } else {
            from = w.start.addingTimeInterval(60)
        }
        return from < madeAt ? from...madeAt : nil
    }

    /// Texts older than this were read only to check what Relay has (see Window.newFrom).
    public static func checkOnlyBefore(store: MessageStore) throws -> Date? {
        try load(Window.self, "sync.window", store)?.newFrom
    }

    /// The window has been used. `read` is how many messages the Shortcut read and
    /// `oldest` the oldest of them: a full first or older batch means there may be more
    /// before it, so the next older batch starts there; a short one means the range is covered.
    public static func finishImport(store: MessageStore, read: Int = 0, oldest: Date? = nil) throws {
        if let w = try load(Window.self, "sync.window", store) {
            switch w.kind {
            case "first", "older":
                if read >= w.limit, let oldest {
                    // Always move back at least a second, so a batch can't repeat forever.
                    try store.setState(coveredKey, iso(min(oldest, w.end.addingTimeInterval(-2))))
                } else {
                    try store.setState(coveredKey, iso(w.start))
                }
            default: break
            }
            try store.setState(lastKindKey, w.kind)
        }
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
    static let directSendKey = "bridge.directSend"

    /// Relay is about to run the shortcut itself to send `id` (Relay is on screen). That
    /// run should send and come straight back: the sync after it would keep Shortcuts on
    /// screen for seconds, and coming back to Relay runs the "opened" automation, which syncs.
    public static func expectDirectSend(id: String, store: MessageStore) throws {
        try store.setState(directSendKey, id)
    }

    /// What the shortcut does after confirming a send: "done" for the run Relay started to
    /// send `requestID` (skip the sync), "sync" for any other run.
    public static func afterSend(requestID: String, store: MessageStore) throws -> String {
        guard (try store.state(directSendKey)) == requestID else { return "sync" }
        try store.setState(directSendKey, nil)
        return "done"
    }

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
