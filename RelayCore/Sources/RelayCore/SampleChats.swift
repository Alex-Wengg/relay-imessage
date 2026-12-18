import Foundation

/// The made-up chats the lab runs on: the mock syncs in Fixtures/mock_payloads.json, run
/// through the same parsing and import as a real sync, with every number replaced by one
/// of the user's own. Their IDs start with "sample:", so they never move the sync cursor
/// and come out cleanly (`remove`, which the app runs on a phone an older build left
/// them on).
public enum SampleChats {
    public static let prefix = "sample:"

    /// Adds the sample chats. Emails go to `second` when given (another address of
    /// yours), everything else to `mine`. Returns how many chats were added.
    @discardableResult
    public static func install(json: Data, store: MessageStore, mine: String, second: String? = nil, now: Date = Date()) throws -> Int {
        let file = try MockPayloads.load(json)
        // The Shortcut looks up members for the newest chats only; here every chat gets
        // one (its own name, your number), so all of them can be texted.
        var messages = file.firstImport
        let withMembers = Set(messages.filter { ($0["members"] as? [Any])?.isEmpty == false }.compactMap { $0["chatName"] as? String })
        var added = Set<String>()
        for i in messages.indices {
            guard let chat = messages[i]["chatName"] as? String, !chat.isEmpty, !withMembers.contains(chat),
                  added.insert(chat).inserted else { continue }
            messages[i]["members"] = [["name": chat, "phones": mine, "emails": ""]]
        }
        let text = MockPayloads.render(messages, now: now, mapHandle: map(mine: mine, second: second))
        let msgs = parse(text, file: file, mine: mine)
        try store.importMessages(msgs, source: "sample")
        return Set(msgs.map(\.conversationID)).count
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
            // A sender shown as a number (someone not in Contacts, a short code) has had
            // that number swapped for yours too: say so, so it isn't taken for a second person.
            if let s = m.senderName, MessageStore.handleKey(s) != nil { m.senderHandle = mine }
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
