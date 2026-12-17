import Foundation

/// Made-up chats for trying Relay without texting anyone: the eval's conversations
/// (Mom, a work group, two different Sams…), with every member's number replaced by
/// one of the user's own, so a send reaches only the user's phone.
public enum SampleChats {
    public static let prefix = "sample:"

    struct File: Decodable {
        let conversations: [Conversation]
        struct Conversation: Decodable {
            let id: String
            let name: String
            let is_group: Bool
            let participants: [Person]
            let messages: [Message]
        }
        struct Person: Decodable { let name: String?; let handle: String? }
        struct Message: Decodable { let from: String; let text: String; let minutes_ago: Double }
    }

    /// Adds the sample chats. Members whose made-up handle is an email get `second`
    /// when given (another address of yours, e.g. your iMessage email), everyone else
    /// gets `mine`. Returns how many chats were added.
    @discardableResult
    public static func install(json: Data, store: MessageStore, mine: String, second: String? = nil, now: Date = Date()) throws -> Int {
        let file = try JSONDecoder().decode(File.self, from: json)
        func handle(_ original: String?) -> String {
            if let second = second?.trimmingCharacters(in: .whitespaces), !second.isEmpty, original?.contains("@") == true { return second }
            return mine
        }
        var incoming: [IncomingMessage] = []
        for c in file.conversations {
            let people = c.participants.map { Participant(name: $0.name, handle: handle($0.handle)) }
            for (i, m) in c.messages.enumerated() {
                let me = m.from == "me"
                let sender = people.first { $0.name == m.from }
                incoming.append(IncomingMessage(
                    guid: "\(prefix)\(c.id):\(i)", conversationID: prefix + c.id, conversationName: c.name,
                    isGroup: c.is_group, participants: people,
                    senderName: me ? nil : m.from, senderHandle: me ? nil : sender?.handle,
                    isFromMe: me, text: m.text, date: now.addingTimeInterval(-m.minutes_ago * 60), service: "sample"))
            }
        }
        try store.importMessages(incoming, source: "sample")
        return file.conversations.count
    }

    public static func remove(store: MessageStore) throws {
        try store.removeConversations(prefix: prefix)
    }
}
