import Foundation

/// The on-device message database. Everything persistent about messages lives here,
/// in one SQLite file inside the app's sandbox; nothing is sent to a backend.
public final class MessageStore: @unchecked Sendable {
    private let db: Database
    private let queue = DispatchQueue(label: "relay.store")
    public let path: String

    /// A message the agent sent, not yet seen in a sync, is matched to the synced copy
    /// when the text is equal and the times are this close.
    static let reconcileWindow: TimeInterval = 10 * 60

    public init(path: String) throws {
        self.path = path
        db = try Database(path: path)
        try migrate()
    }

    public static func inMemory() throws -> MessageStore { try MessageStore(path: ":memory:") }

    private func migrate() throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS conversations(
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL DEFAULT '',
          is_group INTEGER NOT NULL DEFAULT 0,
          participants TEXT NOT NULL DEFAULT '[]',
          last_message_at REAL,
          updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS messages(
          guid TEXT PRIMARY KEY,
          conversation_id TEXT NOT NULL REFERENCES conversations(id),
          sender_name TEXT,
          sender_handle TEXT,
          is_from_me INTEGER NOT NULL,
          text TEXT NOT NULL,
          sent_at REAL NOT NULL,
          service TEXT,
          source TEXT NOT NULL,
          inserted_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS messages_by_conversation ON messages(conversation_id, sent_at);
        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(text, guid UNINDEXED, conversation_id UNINDEXED);
        CREATE TABLE IF NOT EXISTS outbox(
          id TEXT PRIMARY KEY,
          conversation_id TEXT NOT NULL,
          text TEXT NOT NULL,
          status TEXT NOT NULL,
          created_at REAL NOT NULL,
          sent_at REAL,
          message_guid TEXT,
          error TEXT,
          recipients TEXT
        );
        CREATE TABLE IF NOT EXISTS aliases(
          alias TEXT PRIMARY KEY,
          conversation_id TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS state(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS sync_log(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          at REAL NOT NULL,
          source TEXT NOT NULL,
          received INTEGER NOT NULL,
          inserted INTEGER NOT NULL,
          duplicates INTEGER NOT NULL,
          rejected INTEGER NOT NULL,
          note TEXT
        );
        CREATE TABLE IF NOT EXISTS request_log(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          at REAL NOT NULL,
          outcome TEXT NOT NULL,
          total_ms REAL NOT NULL,
          model_ms REAL NOT NULL,
          model_calls INTEGER NOT NULL,
          send_ms REAL
        );
        """)
        // Databases made before a column existed get it added.
        let outboxColumns = try db.query("PRAGMA table_info(outbox)").compactMap { $0["name"]?.string }
        if !outboxColumns.contains("recipients") { try db.execute("ALTER TABLE outbox ADD COLUMN recipients TEXT") }
        let syncColumns = try db.query("PRAGMA table_info(sync_log)").compactMap { $0["name"]?.string }
        if !syncColumns.contains("kind") { try db.execute("ALTER TABLE sync_log ADD COLUMN kind TEXT") }
        if !syncColumns.contains("read_seconds") { try db.execute("ALTER TABLE sync_log ADD COLUMN read_seconds REAL") }
    }

    // MARK: Import

    /// Adds messages from the Shortcut. Safe to call with the same messages twice: the
    /// Messages GUID is the primary key, so a repeat is counted as a duplicate.
    @discardableResult
    /// `removeMissingIn`: a stretch of time this batch read completely (ShortcutBridge.removalRange).
    /// A stored text in it that didn't come back was unsent or deleted in Messages, and goes.
    /// `checkOnlyBefore`: older texts were read to check stored ones; they're never added.
    /// `kind` and `readSeconds`: which sync window this was and how long the Shortcut took
    /// from asking for it to handing the texts over, for Diagnostics.
    public func importMessages(_ incoming: [IncomingMessage], rejected: Int = 0, source: String,
                               removeMissingIn: ClosedRange<Date>? = nil, checkOnlyBefore: Date? = nil,
                               kind: String? = nil, readSeconds: Double? = nil) throws -> ImportResult {
        try queue.sync {
            var result = ImportResult()
            result.received = incoming.count + rejected
            result.rejected = rejected
            let now = Date().timeIntervalSince1970
            var touched = Set<String>()
            /// Chats that lost or changed a text: their last-message time is worked out again.
            var changed = Set<String>()
            /// Every text this batch read, by chat, side and moment, edited or not.
            var present = Set<String>()
            // Stored texts this read brings back as they are: never taken for an older reading
            // of another text in it (two texts can share a moment: a photo and its caption).
            let reread = Set(incoming.map(\.guid))
            try db.transaction {
                for var m in incoming.sorted(by: { $0.date < $1.date }) {
                    if let same = try sameChat(as: m) { m.conversationID = same }
                    present.insert(Self.moment(m.conversationID, m.isFromMe, m.date.timeIntervalSince1970))
                    let checkOnly = checkOnlyBefore.map { m.date < $0 } ?? false
                    if !checkOnly {
                        try upsertConversation(m, now: now)
                        touched.insert(m.conversationID)
                    }
                    if try db.query("SELECT 1 FROM messages WHERE guid = ?", [.text(m.guid)]).isEmpty == false {
                        result.duplicates += 1
                        continue
                    }
                    // The same words from the same side at (nearly) the same time are the same
                    // text, read under another chat name, or a sent text whose time moved once
                    // Apple's server had it. It takes this reading's ID and time.
                    if let old = try sameText(as: m, notIn: reread) {
                        try retag(old, as: m)
                        result.duplicates += 1
                        continue
                    }
                    // A stored text read again at its moment with other words was edited; with
                    // none, unsent.
                    if let old = try storedAtSameMoment(as: m, notIn: reread) {
                        if m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            try deleteMessage(guid: old)
                            result.removed += 1
                        } else {
                            try retag(old, as: m)
                            result.edited += 1
                        }
                        changed.insert(m.conversationID)
                        continue
                    }
                    if checkOnly { continue }
                    // Nothing to read (a photo, a sticker, an unsent text): nothing to keep.
                    if m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    if m.isFromMe, try reconcileSent(m) {
                        result.reconciled += 1
                        continue
                    }
                    try insert(m, source: source, now: now)
                    result.inserted += 1
                    if !m.isFromMe, m.date.timeIntervalSince1970 > now - ImportResult.justInWindow {
                        let name = (try conversationName(m.conversationID)) ?? m.senderName ?? m.senderHandle ?? "someone"
                        result.justIn.removeAll { $0 == name }
                        result.justIn.append(name)
                    }
                }
                if let range = removeMissingIn {
                    for row in try db.query("""
                        SELECT guid, conversation_id, is_from_me, sent_at FROM messages
                        WHERE sent_at BETWEEN ? AND ? AND guid NOT LIKE 'local:%' AND conversation_id NOT LIKE ?
                        """, [.double(range.lowerBound.timeIntervalSince1970), .double(range.upperBound.timeIntervalSince1970),
                              .text(SampleChats.prefix + "%")]) {
                        guard let guid = row["guid"]?.string, let conv = row["conversation_id"]?.string,
                              !present.contains(Self.moment(conv, row["is_from_me"]?.int == 1, row["sent_at"]?.double ?? 0)) else { continue }
                        try deleteMessage(guid: guid)
                        result.removed += 1
                        changed.insert(conv)
                    }
                }
                for id in changed {
                    try db.run("UPDATE conversations SET last_message_at = (SELECT MAX(sent_at) FROM messages WHERE conversation_id = ?) WHERE id = ?",
                               [.text(id), .text(id)])
                }
                let note = result.edited + result.removed > 0 ? "edited \(result.edited), removed \(result.removed)" : nil
                try db.run("""
                    INSERT INTO sync_log(at, source, received, inserted, duplicates, rejected, note, kind, read_seconds)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.double(now), .text(source), .int(Int64(result.received)), .int(Int64(result.inserted)),
                          .int(Int64(result.duplicates)), .int(Int64(result.rejected)), note.dbValue, kind.dbValue,
                          readSeconds.map { .double($0) } ?? .null])
            }
            result.conversations = touched.count
            return result
        }
    }

    /// A one-on-one chat already stored under another name. Saving or renaming a contact
    /// changes the chat's display name, which is all iOS 27.3 gives the Shortcut to tell chats
    /// apart; the same person's number or email says it's the same chat.
    private func sameChat(as m: IncomingMessage) throws -> String? {
        guard m.isGroup != true, !m.conversationID.hasPrefix(SampleChats.prefix),
              try db.query("SELECT 1 FROM conversations WHERE id = ?", [.text(m.conversationID)]).isEmpty else { return nil }
        func keys(_ people: [Participant]) -> Set<String> { people.reduce(into: []) { $0.formUnion(Self.handleKeys($1)) } }
        var people = m.participants + [Participant(name: m.conversationName, handle: nil)]
        if !m.isFromMe { people.append(Participant(name: m.senderName, handle: m.senderHandle)) }
        let theirs = keys(people)
        guard !theirs.isEmpty else { return nil }
        for row in try db.query("SELECT id, name, participants FROM conversations WHERE is_group = 0 ORDER BY last_message_at DESC") {
            guard let id = row["id"]?.string, !id.hasPrefix(SampleChats.prefix) else { continue }
            let members = decodeParticipants(row["participants"]?.string)
            guard members.count <= 1 else { continue }
            if !keys(members + [Participant(name: row["name"]?.string, handle: nil)]).isDisjoint(with: theirs) { return id }
        }
        return nil
    }

    private func conversationName(_ id: String) throws -> String? {
        try db.query("SELECT name FROM conversations WHERE id = ?", [.text(id)]).first?["name"]?.string?.nonEmpty
    }

    private func upsertConversation(_ m: IncomingMessage, now: Double) throws {
        let existing = try db.query("SELECT name, participants, is_group FROM conversations WHERE id = ?", [.text(m.conversationID)]).first
        var participants = decodeParticipants(existing?["participants"]?.string)
        // A full member list (from the Shortcut) replaces what was known; otherwise the
        // senders seen so far are the members.
        if !m.participants.isEmpty { participants = m.participants }
        if !m.isFromMe, m.senderName != nil || m.senderHandle != nil {
            let sender = Participant(name: m.senderName, handle: m.senderHandle)
            if !participants.contains(where: { samePerson($0, sender) }) { participants.append(sender) }
        }
        let name = m.conversationName ?? existing?["name"]?.string?.nonEmpty
            ?? participants.map(\.label).joined(separator: ", ")
        let isGroup = m.isGroup ?? ((existing?["is_group"]?.int ?? 0) == 1 || participants.count > 1)
        try db.run("""
            INSERT INTO conversations(id, name, is_group, participants, last_message_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              name = excluded.name,
              is_group = excluded.is_group,
              participants = excluded.participants,
              last_message_at = MAX(COALESCE(conversations.last_message_at, 0), excluded.last_message_at),
              updated_at = excluded.updated_at
            """, [.text(m.conversationID), .text(name), .int(isGroup ? 1 : 0), .text(encodeParticipants(participants)),
                  .double(m.date.timeIntervalSince1970), .double(now)])
    }

    private func samePerson(_ a: Participant, _ b: Participant) -> Bool {
        if let h = a.handle, h == b.handle { return true }
        if let n = a.name, n == b.name { return true }
        return !Self.handleKeys(a).isDisjoint(with: Self.handleKeys(b))
    }

    /// The ways a person can be written down: their handle, or a name that is itself a
    /// number or email (someone not in Contacts shows up as "+1 (416) 555-0142"), with
    /// numbers compared by their last 10 digits.
    static func handleKeys(_ p: Participant) -> Set<String> {
        Set([p.handle, p.name].compactMap { $0.flatMap(handleKey) })
    }

    public static func handleKey(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.contains("@"), !t.contains(" ") { return t.lowercased() }
        let digits = t.filter(\.isNumber)
        guard digits.count >= 5, t.allSatisfy({ $0.isNumber || " +-().".contains($0) }) else { return nil }
        return String(digits.suffix(10))
    }

    private func insert(_ m: IncomingMessage, source: String, now: Double) throws {
        try db.run("""
            INSERT INTO messages(guid, conversation_id, sender_name, sender_handle, is_from_me, text, sent_at, service, source, inserted_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(m.guid), .text(m.conversationID), m.senderName.dbValue, m.senderHandle.dbValue,
                  .int(m.isFromMe ? 1 : 0), .text(m.text), .double(m.date.timeIntervalSince1970),
                  m.service.dbValue, .text(source), .double(now)])
        try db.run("INSERT INTO messages_fts(text, guid, conversation_id) VALUES (?, ?, ?)",
                   [.text(m.text), .text(m.guid), .text(m.conversationID)])
    }

    /// A text by chat, side and moment (to the millisecond): what stays the same when it's edited.
    static func moment(_ conversationID: String, _ fromMe: Bool, _ sentAt: Double) -> String {
        "\(conversationID)\u{1F}\(fromMe ? 1 : 0)\u{1F}\(Int64((sentAt * 1000).rounded()))"
    }

    /// How far a sent text's time moves once Apple's server has it (50 ms on an iPhone 17
    /// Pro Max): read before and after, it's the same text.
    static let sentTimeDrift: TimeInterval = 2

    /// A stored text with `m`'s words, side and (nearly) time, not read again as it is.
    /// Relay's own unsynced copies are left to reconcileSent.
    private func sameText(as m: IncomingMessage, notIn reread: Set<String>) throws -> String? {
        try db.query("""
            SELECT guid FROM messages
            WHERE conversation_id = ? AND is_from_me = ? AND text = ? AND ABS(sent_at - ?) < ? AND guid NOT LIKE 'local:%'
            ORDER BY ABS(sent_at - ?)
            """, [.text(m.conversationID), .int(m.isFromMe ? 1 : 0), .text(m.text), .double(m.date.timeIntervalSince1970),
                  .double(m.isFromMe ? Self.sentTimeDrift : 0.001), .double(m.date.timeIntervalSince1970)])
            .compactMap { $0["guid"]?.string }.first { !reread.contains($0) }
    }

    /// A stored text from the same side and sender at the same moment with other words, not
    /// read again as it is: the one `m` is an edit of.
    private func storedAtSameMoment(as m: IncomingMessage, notIn reread: Set<String>) throws -> String? {
        try db.query("""
            SELECT guid FROM messages
            WHERE conversation_id = ? AND is_from_me = ? AND ABS(sent_at - ?) < 0.001 AND text != ?
              AND COALESCE(sender_name, '') = ? AND guid NOT LIKE 'local:%'
            """, [.text(m.conversationID), .int(m.isFromMe ? 1 : 0), .double(m.date.timeIntervalSince1970), .text(m.text),
                  .text(m.isFromMe ? "" : (m.senderName ?? ""))])
            .compactMap { $0["guid"]?.string }.first { !reread.contains($0) }
    }

    /// A stored text takes a newer reading's ID, time and words.
    private func retag(_ old: String, as m: IncomingMessage) throws {
        try db.run("UPDATE messages SET guid = ?, sent_at = ?, text = ? WHERE guid = ?",
                   [.text(m.guid), .double(m.date.timeIntervalSince1970), .text(m.text), .text(old)])
        try db.run("UPDATE messages_fts SET guid = ?, text = ? WHERE guid = ?", [.text(m.guid), .text(m.text), .text(old)])
        try db.run("UPDATE outbox SET message_guid = ? WHERE message_guid = ?", [.text(m.guid), .text(old)])
    }

    private func deleteMessage(guid: String) throws {
        try db.run("DELETE FROM messages WHERE guid = ?", [.text(guid)])
        try db.run("DELETE FROM messages_fts WHERE guid = ?", [.text(guid)])
    }

    /// If the agent already recorded this outgoing message under a provisional ID, swap
    /// in the real GUID instead of storing it twice.
    private func reconcileSent(_ m: IncomingMessage) throws -> Bool {
        let rows = try db.query("""
            SELECT guid FROM messages
            WHERE conversation_id = ? AND is_from_me = 1 AND guid LIKE 'local:%' AND text = ?
              AND ABS(sent_at - ?) < ?
            ORDER BY ABS(sent_at - ?) LIMIT 1
            """, [.text(m.conversationID), .text(m.text), .double(m.date.timeIntervalSince1970),
                  .double(Self.reconcileWindow), .double(m.date.timeIntervalSince1970)])
        guard let provisional = rows.first?["guid"]?.string else { return false }
        try db.run("UPDATE messages SET guid = ?, sent_at = ? WHERE guid = ?",
                   [.text(m.guid), .double(m.date.timeIntervalSince1970), .text(provisional)])
        try db.run("UPDATE messages_fts SET guid = ? WHERE guid = ?", [.text(m.guid), .text(provisional)])
        try db.run("UPDATE outbox SET message_guid = ? WHERE message_guid = ?", [.text(m.guid), .text(provisional)])
        return true
    }

    // MARK: Reads

    public func conversations(limit: Int = 200) throws -> [Conversation] {
        try queue.sync {
            try db.query("""
                SELECT c.*, (SELECT COUNT(*) FROM messages m WHERE m.conversation_id = c.id) AS n,
                       (SELECT text FROM messages m WHERE m.conversation_id = c.id ORDER BY sent_at DESC LIMIT 1) AS preview,
                       (SELECT is_from_me FROM messages m WHERE m.conversation_id = c.id ORDER BY sent_at DESC LIMIT 1) AS preview_mine,
                       (SELECT COALESCE(NULLIF(sender_name, ''), sender_handle) FROM messages m WHERE m.conversation_id = c.id ORDER BY sent_at DESC LIMIT 1) AS preview_sender
                FROM conversations c ORDER BY COALESCE(last_message_at, 0) DESC LIMIT ?
                """, [.int(Int64(limit))]).map(conversation(from:))
        }
    }

    public func conversation(id: String) throws -> Conversation? {
        try queue.sync {
            try db.query("""
                SELECT c.*, (SELECT COUNT(*) FROM messages m WHERE m.conversation_id = c.id) AS n,
                       (SELECT text FROM messages m WHERE m.conversation_id = c.id ORDER BY sent_at DESC LIMIT 1) AS preview,
                       (SELECT is_from_me FROM messages m WHERE m.conversation_id = c.id ORDER BY sent_at DESC LIMIT 1) AS preview_mine,
                       (SELECT COALESCE(NULLIF(sender_name, ''), sender_handle) FROM messages m WHERE m.conversation_id = c.id ORDER BY sent_at DESC LIMIT 1) AS preview_sender
                FROM conversations c WHERE id = ?
                """, [.text(id)]).first.map(conversation(from:))
        }
    }

    /// The latest `limit` messages, oldest first.
    public func messages(conversationID: String, limit: Int = 20, before: Date? = nil) throws -> [Message] {
        try queue.sync {
            let rows = try db.query("""
                SELECT * FROM messages WHERE conversation_id = ? AND sent_at < ?
                ORDER BY sent_at DESC LIMIT ?
                """, [.text(conversationID), .double((before ?? .distantFuture).timeIntervalSince1970), .int(Int64(limit))])
            return rows.map(message(from:)).reversed()
        }
    }

    /// The newest text from someone else in each chat, newest first: the chat "reply to
    /// that" means.
    public func latestIncoming(limit: Int = 1) throws -> [(conversationID: String, at: Date)] {
        try queue.sync {
            try db.query("""
                SELECT conversation_id, MAX(sent_at) AS t FROM messages WHERE is_from_me = 0
                GROUP BY conversation_id ORDER BY t DESC LIMIT ?
                """, [.int(Int64(limit))]).compactMap { row in
                guard let id = row["conversation_id"]?.string, let t = row["t"]?.double else { return nil }
                return (id, Date(timeIntervalSince1970: t))
            }
        }
    }

    public func myMessages(limit: Int = 200) throws -> [Message] {
        try queue.sync {
            try db.query("SELECT * FROM messages WHERE is_from_me = 1 ORDER BY sent_at DESC LIMIT ?",
                         [.int(Int64(limit))]).map(message(from:))
        }
    }

    /// Full-text search over message text. Each word also finds its other forms: "plumber"
    /// finds "Plumbing", "taco" finds "tacos", "502" finds "502s". Chats come back with the
    /// most of the query's words first; `snippet` is the text that matched best.
    public func searchText(_ query: String, limit: Int = 10) throws
        -> [(conversationID: String, hits: Int, words: Int, snippet: String)] {
        let stems = Self.searchStems(query)
        guard !stems.isEmpty else { return [] }
        let match = stems.map { $0.count >= 3 ? "\"\($0)\"*" : "\"\($0)\"" }.joined(separator: " OR ")
        let rows: [(id: String, text: String)] = try queue.sync {
            try db.query("""
                SELECT conversation_id, text FROM messages_fts WHERE messages_fts MATCH ?
                ORDER BY bm25(messages_fts) LIMIT 500
                """, [.text(match)]).compactMap { row in
                guard let id = row["conversation_id"]?.string else { return nil }
                return (id, row["text"]?.string ?? "")
            }
        }
        var order: [String] = []
        var found: [String: (hits: Int, words: Set<String>, snippet: String)] = [:]
        for (id, text) in rows {
            let tokens = Self.words(text)
            let hit = Set(stems.filter { s in tokens.contains { $0 == s || (s.count >= 3 && $0.hasPrefix(s)) } })
            if found[id] == nil { order.append(id); found[id] = (0, [], text) }
            found[id]!.hits += 1
            found[id]!.words.formUnion(hit)
        }
        return order.enumerated()
            .sorted { a, b in
                let x = found[a.element]!, y = found[b.element]!
                return (x.words.count, x.hits, -a.offset) > (y.words.count, y.hits, -b.offset)
            }
            .prefix(limit)
            .map { ($0.element, found[$0.element]!.hits, found[$0.element]!.words.count, found[$0.element]!.snippet) }
    }

    /// Lowercased words without accents, as the search index stores them.
    static func words(_ text: String) -> [String] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// The query's words that say something, each cut to a stem that its other forms start
    /// with: "plumber" and "plumbing" both start with "plumb". A stem keeps 4 letters or more.
    static func searchStems(_ query: String) -> [String] {
        var seen = Set<String>()
        return words(query).filter { $0.count > 1 && !searchStopWords.contains($0) }.map { w in
            for suffix in ["ings", "ing", "ers", "er", "ed", "es", "s"] where w.hasSuffix(suffix) && w.count - suffix.count >= 4 {
                return String(w.dropLast(suffix.count))
            }
            return w
        }.filter { seen.insert($0).inserted }
    }

    static let searchStopWords: Set<String> = [
        "the", "an", "and", "or", "to", "of", "in", "on", "at", "for", "with", "from", "my", "me", "im", "is", "it",
        "that", "this", "who", "whoever", "guy", "person", "someone", "about", "you", "your", "ur",
    ]

    public func stats() throws -> (conversations: Int, messages: Int, mine: Int) {
        try queue.sync {
            let c = try db.query("SELECT COUNT(*) AS n FROM conversations").first?["n"]?.int ?? 0
            let m = try db.query("SELECT COUNT(*) AS n FROM messages").first?["n"]?.int ?? 0
            let mine = try db.query("SELECT COUNT(*) AS n FROM messages WHERE is_from_me = 1").first?["n"]?.int ?? 0
            return (c, m, mine)
        }
    }

    /// The newest message time seen from a sync: the Shortcut asks for messages after it.
    public func syncCursor() throws -> Date? {
        try queue.sync {
            try db.query("SELECT MAX(sent_at) AS t FROM messages WHERE guid NOT LIKE 'local:%' AND guid NOT LIKE 'sample:%'").first?["t"]?.double
                .map { Date(timeIntervalSince1970: $0) }
        }
    }

    public struct SyncLogEntry: Identifiable, Hashable, Sendable {
        public var id: Int
        public var at: Date
        public var source: String
        public var received: Int
        public var inserted: Int
        public var duplicates: Int
        public var rejected: Int
        /// "edited N, removed N" when a sync changed or took out stored texts.
        public var note: String?
        /// The sync window ("first", "new", "older") and how long the Shortcut took to read it.
        public var kind: String?
        public var readSeconds: Double?
    }

    public func syncLog(limit: Int = 20) throws -> [SyncLogEntry] {
        try queue.sync {
            try db.query("SELECT * FROM sync_log ORDER BY id DESC LIMIT ?", [.int(Int64(limit))]).map {
                SyncLogEntry(id: $0["id"]?.int ?? 0, at: Date(timeIntervalSince1970: $0["at"]?.double ?? 0),
                             source: $0["source"]?.string ?? "", received: $0["received"]?.int ?? 0,
                             inserted: $0["inserted"]?.int ?? 0, duplicates: $0["duplicates"]?.int ?? 0,
                             rejected: $0["rejected"]?.int ?? 0, note: $0["note"]?.string,
                             kind: $0["kind"]?.string, readSeconds: $0["read_seconds"]?.double)
            }
        }
    }

    // MARK: Request timings

    /// How long one request took, and where the time went. Timings and the outcome only:
    /// no request, chat or message text.
    public struct RequestLogEntry: Identifiable, Hashable, Sendable {
        public var id: Int
        public var at: Date
        /// sent, draft, reply (the assistant asked or answered) or failed.
        public var outcome: String
        /// From the request to the text sent (or the answer shown).
        public var totalMs: Double
        public var modelMs: Double
        public var modelCalls: Int
        /// Handing the text to the shortcut until it was sent, when one was sent.
        public var sendMs: Double?
    }

    static let requestLogKeep = 200

    public func logRequest(outcome: String, totalMs: Double, modelMs: [Double], sendMs: Double?, at: Date = Date()) throws {
        try queue.sync {
            _ = try db.run("""
                INSERT INTO request_log(at, outcome, total_ms, model_ms, model_calls, send_ms) VALUES (?, ?, ?, ?, ?, ?)
                """, [.double(at.timeIntervalSince1970), .text(outcome), .double(totalMs), .double(modelMs.reduce(0, +)),
                      .int(Int64(modelMs.count)), sendMs.map { Database.Value.double($0) } ?? .null])
            _ = try db.run("DELETE FROM request_log WHERE id <= (SELECT MAX(id) FROM request_log) - ?",
                           [.int(Int64(Self.requestLogKeep))])
        }
    }

    public func requestLog(limit: Int = 50) throws -> [RequestLogEntry] {
        try queue.sync {
            try db.query("SELECT * FROM request_log ORDER BY id DESC LIMIT ?", [.int(Int64(limit))]).map {
                RequestLogEntry(id: $0["id"]?.int ?? 0, at: Date(timeIntervalSince1970: $0["at"]?.double ?? 0),
                                outcome: $0["outcome"]?.string ?? "", totalMs: $0["total_ms"]?.double ?? 0,
                                modelMs: $0["model_ms"]?.double ?? 0, modelCalls: $0["model_calls"]?.int ?? 0,
                                sendMs: $0["send_ms"]?.double)
            }
        }
    }

    // MARK: Reset

    /// Everything Relay keeps on this iPhone, gone, as after a fresh install: for setting
    /// up again.
    public func resetAll() throws {
        try queue.sync {
            try db.execute("""
                DELETE FROM messages; DELETE FROM messages_fts; DELETE FROM conversations; DELETE FROM outbox;
                DELETE FROM aliases; DELETE FROM state; DELETE FROM sync_log; DELETE FROM request_log;
                """)
        }
    }

    // MARK: Outbox

    /// Records a message the agent is about to send, and shows it in the conversation at
    /// once under a provisional ID, so a read right after a send includes it.
    public func enqueue(conversationID: String, text: String, now: Date = Date(), recipients: [String]? = nil) throws -> OutboxItem {
        try queue.sync {
            let id = UUID().uuidString
            let to: Database.Value = recipients.map { .text(String(decoding: (try? JSONEncoder().encode($0)) ?? Data(), as: UTF8.self)) } ?? .null
            try db.transaction {
                try db.run("INSERT INTO outbox(id, conversation_id, text, status, created_at, recipients) VALUES (?, ?, ?, 'pending', ?, ?)",
                           [.text(id), .text(conversationID), .text(text), .double(now.timeIntervalSince1970), to])
            }
            return OutboxItem(id: id, conversationID: conversationID, text: text, status: .pending,
                              createdAt: now, sentAt: nil, messageGUID: nil, error: nil, recipients: recipients)
        }
    }

    public func markSent(outboxID: String, messageGUID: String?, at date: Date = Date()) throws {
        try queue.sync {
            try db.transaction {
                guard let row = try db.query("SELECT * FROM outbox WHERE id = ?", [.text(outboxID)]).first,
                      let conv = row["conversation_id"]?.string, let text = row["text"]?.string else {
                    throw Database.DBError(message: "no outbox item \(outboxID)")
                }
                if row["status"]?.string == OutboxStatus.sent.rawValue { return }
                // The sync can bring the text in before the Shortcut confirms it (two runs at
                // once): then the synced copy is this text, and nothing more is stored.
                let synced = messageGUID?.nonEmpty == nil ? try db.query("""
                    SELECT guid FROM messages
                    WHERE conversation_id = ? AND is_from_me = 1 AND guid NOT LIKE 'local:%' AND text = ?
                      AND ABS(sent_at - ?) < ?
                      AND guid NOT IN (SELECT message_guid FROM outbox WHERE message_guid IS NOT NULL)
                    ORDER BY ABS(sent_at - ?) LIMIT 1
                    """, [.text(conv), .text(text), .double(date.timeIntervalSince1970), .double(Self.reconcileWindow),
                          .double(date.timeIntervalSince1970)]).first?["guid"]?.string : nil
                let guid = messageGUID?.nonEmpty ?? synced ?? "local:\(outboxID)"
                try db.run("UPDATE outbox SET status = 'sent', sent_at = ?, message_guid = ?, error = NULL WHERE id = ?",
                           [.double(date.timeIntervalSince1970), .text(guid), .text(outboxID)])
                // A text to exact numbers belongs to no synced chat; the sync brings it in.
                let toNumbers = row["recipients"]?.string != nil
                if !toNumbers, try db.query("SELECT 1 FROM messages WHERE guid = ?", [.text(guid)]).isEmpty {
                    let m = IncomingMessage(guid: guid, conversationID: conv, isFromMe: true, text: text, date: date)
                    try insert(m, source: "agent", now: Date().timeIntervalSince1970)
                    try db.run("UPDATE conversations SET last_message_at = MAX(COALESCE(last_message_at, 0), ?) WHERE id = ?",
                               [.double(date.timeIntervalSince1970), .text(conv)])
                }
            }
        }
    }

    /// Takes back a text recorded as sent, for the lab's Undo: its outbox row, its message
    /// and search entry. The chat's last-message time falls back to what's left.
    public func removeSent(outboxID: String) throws {
        try queue.sync {
            try db.transaction {
                guard let row = try db.query("SELECT conversation_id, message_guid FROM outbox WHERE id = ?", [.text(outboxID)]).first,
                      let conv = row["conversation_id"]?.string else { return }
                if let guid = row["message_guid"]?.string {
                    try db.run("DELETE FROM messages_fts WHERE guid = ?", [.text(guid)])
                    try db.run("DELETE FROM messages WHERE guid = ?", [.text(guid)])
                }
                try db.run("DELETE FROM outbox WHERE id = ?", [.text(outboxID)])
                try db.run("UPDATE conversations SET last_message_at = (SELECT MAX(sent_at) FROM messages WHERE conversation_id = ?) WHERE id = ?",
                           [.text(conv), .text(conv)])
            }
        }
    }

    /// Hands the oldest waiting text to the Shortcut and marks it as taken, so a second run
    /// can't send it twice. Texts older than `maxAge` are never sent late: they're failed.
    public func claimNextPending(now: Date = Date(), maxAge: TimeInterval = 120) throws -> OutboxItem? {
        try queue.sync {
            try db.transaction {
                try db.run("UPDATE outbox SET status = 'failed', error = 'not sent in time' WHERE status = 'pending' AND created_at < ?",
                           [.double(now.timeIntervalSince1970 - maxAge)])
                guard let row = try db.query("SELECT * FROM outbox WHERE status = 'pending' ORDER BY created_at LIMIT 1").first,
                      let id = row["id"]?.string else { return nil }
                try db.run("UPDATE outbox SET status = 'sending' WHERE id = ?", [.text(id)])
                var item = outboxItem(from: row)
                item.status = .sending
                return item
            }
        }
    }

    public func outboxItem(id: String) throws -> OutboxItem? {
        try queue.sync {
            try db.query("SELECT * FROM outbox WHERE id = ?", [.text(id)]).first.map(outboxItem(from:))
        }
    }

    /// Drops a conversation's texts still waiting to go, e.g. an earlier setup test.
    public func cancelPending(conversationID: String, reason: String) throws {
        try queue.sync {
            _ = try db.run("UPDATE outbox SET status = 'failed', error = ? WHERE conversation_id = ? AND status = 'pending'",
                           [.text(reason), .text(conversationID)])
        }
    }

    /// The newest sent text in a conversation, if any.
    public func lastSent(conversationID: String) throws -> OutboxItem? {
        try queue.sync {
            try db.query("SELECT * FROM outbox WHERE conversation_id = ? AND status = 'sent' ORDER BY created_at DESC LIMIT 1",
                         [.text(conversationID)]).first.map(outboxItem(from:))
        }
    }

    public func markFailed(outboxID: String, error: String) throws {
        try queue.sync {
            _ = try db.run("UPDATE outbox SET status = 'failed', error = ? WHERE id = ? AND status != 'sent'",
                           [.text(error), .text(outboxID)])
        }
    }

    public func outbox(limit: Int = 50) throws -> [OutboxItem] {
        try queue.sync {
            try db.query("SELECT * FROM outbox ORDER BY created_at DESC LIMIT ?", [.int(Int64(limit))]).map(outboxItem(from:))
        }
    }

    private func outboxItem(from row: [String: Database.Value]) -> OutboxItem {
        OutboxItem(id: row["id"]?.string ?? "", conversationID: row["conversation_id"]?.string ?? "",
                   text: row["text"]?.string ?? "",
                   status: OutboxStatus(rawValue: row["status"]?.string ?? "") ?? .pending,
                   createdAt: Date(timeIntervalSince1970: row["created_at"]?.double ?? 0),
                   sentAt: row["sent_at"]?.double.map { Date(timeIntervalSince1970: $0) },
                   messageGUID: row["message_guid"]?.string, error: row["error"]?.string,
                   recipients: row["recipients"]?.string.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) })
    }

    // MARK: Aliases and state

    public func setAlias(_ alias: String, conversationID: String) throws {
        try queue.sync {
            _ = try db.run("INSERT INTO aliases(alias, conversation_id) VALUES (?, ?) ON CONFLICT(alias) DO UPDATE SET conversation_id = excluded.conversation_id",
                           [.text(alias.lowercased()), .text(conversationID)])
        }
    }

    public func removeAlias(_ alias: String) throws {
        try queue.sync { _ = try db.run("DELETE FROM aliases WHERE alias = ?", [.text(alias.lowercased())]) }
    }

    public func aliases() throws -> [String: String] {
        try queue.sync {
            var out: [String: String] = [:]
            for row in try db.query("SELECT alias, conversation_id FROM aliases") {
                if let a = row["alias"]?.string, let c = row["conversation_id"]?.string { out[a] = c }
            }
            return out
        }
    }

    public func setState(_ key: String, _ value: String?) throws {
        try queue.sync {
            if let value {
                _ = try db.run("INSERT INTO state(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                               [.text(key), .text(value)])
            } else {
                _ = try db.run("DELETE FROM state WHERE key = ?", [.text(key)])
            }
        }
    }

    public func state(_ key: String) throws -> String? {
        try queue.sync { try db.query("SELECT value FROM state WHERE key = ?", [.text(key)]).first?["value"]?.string }
    }

    /// Deletes the conversations whose ID starts with `prefix`, with their messages,
    /// search entries, aliases and outbox rows.
    public func removeConversations(prefix: String) throws {
        try queue.sync {
            try db.transaction {
                let like = Database.Value.text(prefix + "%")
                try db.run("DELETE FROM messages_fts WHERE conversation_id LIKE ?", [like])
                try db.run("DELETE FROM messages WHERE conversation_id LIKE ?", [like])
                try db.run("DELETE FROM outbox WHERE conversation_id LIKE ?", [like])
                try db.run("DELETE FROM aliases WHERE conversation_id LIKE ?", [like])
                try db.run("DELETE FROM conversations WHERE id LIKE ?", [like])
            }
        }
    }

    /// Deletes every message, conversation and outbox row (Settings > Erase).
    public func eraseAll() throws {
        try queue.sync {
            try db.transaction {
                for t in ["messages", "messages_fts", "outbox", "aliases", "conversations", "sync_log", "state"] {
                    try db.run("DELETE FROM \(t)")
                }
            }
        }
    }

    // MARK: Row mapping

    private func conversation(from row: [String: Database.Value]) -> Conversation {
        Conversation(id: row["id"]?.string ?? "", name: row["name"]?.string ?? "",
                     isGroup: (row["is_group"]?.int ?? 0) == 1,
                     participants: decodeParticipants(row["participants"]?.string),
                     lastMessageAt: row["last_message_at"]?.double.map { Date(timeIntervalSince1970: $0) },
                     lastMessagePreview: row["preview"]?.string, messageCount: row["n"]?.int ?? 0,
                     lastFromMe: (row["preview_mine"]?.int ?? 0) == 1, lastSender: row["preview_sender"]?.string)
    }

    private func message(from row: [String: Database.Value]) -> Message {
        Message(guid: row["guid"]?.string ?? "", conversationID: row["conversation_id"]?.string ?? "",
                senderName: row["sender_name"]?.string, senderHandle: row["sender_handle"]?.string,
                isFromMe: (row["is_from_me"]?.int ?? 0) == 1, text: row["text"]?.string ?? "",
                date: Date(timeIntervalSince1970: row["sent_at"]?.double ?? 0), source: row["source"]?.string ?? "")
    }

    private func decodeParticipants(_ s: String?) -> [Participant] {
        guard let data = s?.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([Participant].self, from: data)) ?? []
    }

    private func encodeParticipants(_ p: [Participant]) -> String {
        (try? String(data: JSONEncoder().encode(p), encoding: .utf8)) ?? "[]"
    }
}
