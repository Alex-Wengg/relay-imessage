import Foundation

/// Made-up chats for trying Relay on the phone without texting anyone: the mock syncs
/// in Fixtures/mock_payloads.json, run through the same parsing and import as a real
/// sync, with every number replaced by one of the user's own. Their IDs start with
/// "sample:", so they never move the sync cursor and come out cleanly.
public enum SampleChats {
    public static let prefix = "sample:"

    /// Adds the sample chats. Emails go to `second` when given (another address of
    /// yours), everything else to `mine`. Returns how many chats were added.
    @discardableResult
    public static func install(json: Data, store: MessageStore, mine: String, second: String? = nil, now: Date = Date()) throws -> Int {
        let file = try MockPayloads.load(json)
        let text = MockPayloads.render(file.firstImport, now: now, mapHandle: map(mine: mine, second: second))
        let msgs = parse(text, file: file, mine: mine)
        try store.importMessages(msgs, source: "sample")
        return Set(msgs.map(\.conversationID)).count
    }

    /// New texts in the sample chats, as the next sync would bring them: Mom texts
    /// twice and someone new (Priya) texts for the first time.
    @discardableResult
    public static func simulateNewTexts(json: Data, store: MessageStore, mine: String, second: String? = nil, now: Date = Date()) throws -> ImportResult {
        let file = try MockPayloads.load(json)
        guard let batch = file.laterSyncs.first else { return ImportResult() }
        // Only what's new in that sync; the messages it reads again are already here.
        let fresh = batch.messages.filter { (($0["minutes_ago"] as? NSNumber)?.doubleValue ?? 0) < batch.atMinutes }
        let text = MockPayloads.render(fresh, now: now, mapHandle: map(mine: mine, second: second))
        return try store.importMessages(parse(text, file: file, mine: mine), source: "sample")
    }

    public static func remove(store: MessageStore) throws {
        try store.removeConversations(prefix: prefix)
    }

    static func map(mine: String, second: String?) -> (String) -> String {
        let second = second?.trimmingCharacters(in: .whitespaces).nonEmpty
        return { $0.contains("@") ? (second ?? mine) : mine }
    }

    static func parse(_ text: String, file: MockPayloads.File, mine: String) -> [IncomingMessage] {
        // Every member now has your number, and the parser rightly merges people who share
        // one: put each group's made-up members back, so it stays a group.
        var groups: [String: [String]] = [:]
        for m in file.firstImport + file.laterSyncs.flatMap(\.messages) {
            if let people = m["members"] as? [[String: String]], people.count > 1, let chat = m["chatName"] as? String {
                groups[chat] = people.compactMap { $0["name"] }
            }
        }
        return ImportPayload.parse([text], ownerNames: [file.ownerName]).messages.map { m in
            var m = m
            if let names = groups[m.conversationName ?? ""], !m.participants.isEmpty {
                m.participants = names.map { Participant(name: $0, handle: mine) }
                m.isGroup = true
            }
            m.guid = prefix + m.guid
            m.conversationID = prefix + m.conversationID
            return m
        }
    }
}
