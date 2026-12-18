import Foundation

/// Sends one message through iMessage. The app implements it with the Relay Send
/// Shortcut. Returns the Messages GUID of the sent message when the Shortcut reports one.
public protocol MessageSender {
    func send(_ item: OutboxItem) async throws -> String?
}

/// The three tools the model can call.
public enum RelayTools {
    public static let searchConversations = "search_conversations"
    public static let readConversation = "read_conversation"
    public static let sendMessage = "send_message"

    /// Only send_message: for the last call, which can send or ask but not look further.
    public static var sendOnly: [[String: Any]] {
        schemas.filter { (($0["function"] as? [String: Any])?["name"] as? String) == sendMessage }
    }

    public static var schemas: [[String: Any]] {
        [
            function(searchConversations,
                     "Find iMessage conversations by a person's name, nickname, relationship (\"mom\"), group name, or words in the messages. Returns conversation IDs.",
                     ["query": ["type": "string", "description": "Name, nickname, group name or words to look for."]],
                     required: ["query"]),
            function(readConversation,
                     "Read the latest messages of one conversation, oldest first. Messages from the user are labelled \"Me\".",
                     ["conversation_id": ["type": "string", "description": "An ID from search_conversations or the prompt."],
                      "limit": ["type": "integer", "description": "How many recent messages, 1 to 50. Default 20."]],
                     required: ["conversation_id"]),
            function(sendMessage,
                     "Send one iMessage to a conversation, as the user. The text is sent exactly as given.",
                     ["conversation_id": ["type": "string", "description": "The conversation to send to."],
                      "text": ["type": "string", "description": "The exact message text, in the user's own style."]],
                     required: ["conversation_id", "text"]),
        ]
    }

    static func function(_ name: String, _ description: String, _ properties: [String: Any], required: [String]) -> [String: Any] {
        ["type": "function",
         "function": ["name": name, "description": description,
                      "parameters": ["type": "object", "properties": properties, "required": required]]]
    }
}

/// What a tool call produced: the JSON string returned to the model, plus fields the
/// agent and UI use. `status` is "ok", "sent" or "error".
public struct ToolOutcome: Sendable {
    public var name: String
    public var status: String
    public var json: String
    public var conversationID: String?
    public var sentText: String?
    public var messageGUID: String?
    /// False when retrying can't help (the send itself failed); the agent stops there.
    public var recoverable = true
    public var isError: Bool { status == "error" }
}

public final class ToolExecutor {
    public let store: MessageStore
    public let sender: MessageSender
    public var now: () -> Date

    public init(store: MessageStore, sender: MessageSender, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.sender = sender
        self.now = now
    }

    public func execute(name: String, arguments: String) async -> ToolOutcome {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any]
        guard let args else {
            return error(name, "arguments are not a JSON object", hint: "send valid JSON arguments")
        }
        switch name {
        case RelayTools.searchConversations:
            return searchConversations(query: (args["query"] as? String) ?? "")
        case RelayTools.readConversation:
            let limit = (args["limit"] as? Int) ?? (args["limit"] as? String).flatMap { Int($0) }
            return readConversation(id: (args["conversation_id"] as? String) ?? "", limit: limit)
        case RelayTools.sendMessage:
            return await sendMessage(conversationID: (args["conversation_id"] as? String) ?? "",
                                     text: (args["text"] as? String) ?? "")
        default:
            return error(name, "unknown tool \(name)", hint: "use search_conversations, read_conversation or send_message")
        }
    }

    public func searchConversations(query: String) -> ToolOutcome {
        let name = RelayTools.searchConversations
        guard let query = query.nonEmpty else { return error(name, "query is empty", hint: "pass a name or words") }
        let conversations = (try? store.conversations(limit: 1000)) ?? []
        let aliases = (try? store.aliases()) ?? [:]
        var scores: [String: Double] = [:]
        var reasons: [String: String] = [:]
        for c in Resolver(conversations: conversations, aliases: aliases).resolve(query, limit: 10).candidates {
            scores[c.conversation.id] = c.score
            reasons[c.conversation.id] = c.reason
        }
        for hit in (try? store.searchText(query, limit: 10)) ?? [] {
            // More of the query's words in a chat beats the same word many times.
            scores[hit.conversationID, default: 0] += min(Double(hit.words), 3) + min(Double(hit.hits), 3) / 10
            let said = hit.snippet.count > 90 ? hit.snippet.prefix(90) + "…" : Substring(hit.snippet)
            reasons[hit.conversationID] = [reasons[hit.conversationID], "\(hit.hits) message(s) mention it, e.g. \"\(said)\""]
                .compactMap { $0 }.joined(separator: ", ")
        }
        let byID = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
        let ranked = scores.sorted { $0.value > $1.value }.prefix(5).compactMap { byID[$0.key] }
        let results: [[String: Any]] = ranked.map { c in
            var r: [String: Any] = ["conversation_id": c.id, "name": c.name, "is_group": c.isGroup,
                                    "participants": c.participants.map(\.label), "matched": reasons[c.id] ?? ""]
            if let last = c.lastMessagePreview { r["last_message"] = String(last.prefix(80)) }
            if let at = c.lastMessageAt { r["last_active"] = RelativeTime.describe(at, now: now()) }
            return r
        }
        var payload: [String: Any] = ["results": results]
        if results.isEmpty { payload["hint"] = "no conversation matched; try another name, or ask the user who they mean" }
        return ToolOutcome(name: name, status: "ok", json: Self.encode(payload))
    }

    public func readConversation(id: String, limit: Int?) -> ToolOutcome {
        let name = RelayTools.readConversation
        guard let conv = id.nonEmpty.flatMap({ try? store.conversation(id: $0) }) else {
            return error(name, "unknown conversation_id '\(id)'", hint: "call search_conversations to get an ID")
        }
        let n = min(max(limit ?? 20, 1), 50)
        let messages = (try? store.messages(conversationID: conv.id, limit: n)) ?? []
        let payload: [String: Any] = [
            "conversation_id": conv.id, "name": conv.name, "is_group": conv.isGroup,
            "participants": conv.participants.map(\.label),
            "messages": messages.map { ["from": $0.senderLabel, "text": $0.text, "when": RelativeTime.describe($0.date, now: now())] },
        ]
        return ToolOutcome(name: name, status: "ok", json: Self.encode(payload), conversationID: conv.id)
    }

    public func sendMessage(conversationID: String, text: String) async -> ToolOutcome {
        let name = RelayTools.sendMessage
        guard let text = text.nonEmpty else {
            return error(name, "text is empty", hint: "pass the exact message to send")
        }
        guard let conv = conversationID.nonEmpty.flatMap({ try? store.conversation(id: $0) }) else {
            return error(name, "unknown conversation_id '\(conversationID)'", hint: "call search_conversations to get an ID")
        }
        let item: OutboxItem
        do {
            item = try store.enqueue(conversationID: conv.id, text: text, now: now())
        } catch {
            var out = self.error(name, "couldn't record the message: \(error.localizedDescription)", hint: nil)
            out.recoverable = false
            return out
        }
        do {
            let guid = try await sender.send(item)
            try store.markSent(outboxID: item.id, messageGUID: guid, at: now())
            let payload: [String: Any] = ["status": "sent", "conversation_id": conv.id, "conversation": conv.name, "text": text]
            return ToolOutcome(name: name, status: "sent", json: Self.encode(payload), conversationID: conv.id,
                               sentText: text, messageGUID: guid ?? "local:\(item.id)")
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            try? store.markFailed(outboxID: item.id, error: reason)
            var out = self.error(name, "send failed: \(reason)", hint: "the message was not sent; tell the user")
            out.conversationID = conv.id
            out.recoverable = false
            return out
        }
    }

    func error(_ name: String, _ message: String, hint: String?) -> ToolOutcome {
        var payload: [String: Any] = ["status": "error", "error": message]
        if let hint { payload["hint"] = hint }
        return ToolOutcome(name: name, status: "error", json: Self.encode(payload))
    }

    static func encode(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return "{\"status\":\"error\",\"error\":\"could not encode result\"}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

public enum RelativeTime {
    public static func describe(_ date: Date, now: Date) -> String {
        let s = now.timeIntervalSince(date)
        if s < 60 { return "just now" }
        if s < 3_600 { return "\(Int(s / 60))m ago" }
        if s < 86_400 { return "\(Int(s / 3_600))h ago" }
        if s < 2 * 86_400 { return "yesterday" }
        if s < 7 * 86_400 { return "\(Int(s / 86_400))d ago" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return f.string(from: date)
    }
}
