import Foundation
import RelayCore

// The mock chats for relay-lab: a phone's chats set up as after setup, a stand-in for the
// Relay Messages Shortcut, and a model client that keeps the prompts it was sent.

// MARK: Senders and a model that keeps its prompts

/// Plays the Relay Messages Shortcut's send: takes what Relay hands over (Get Relay Text
/// to Send), "sends" it, and confirms (Confirm Relay Text Sent), noting who it went to.
public final class MockShortcut: MessageSender {
    struct Failed: LocalizedError { var errorDescription: String? }
    let store: MessageStore
    public private(set) var sent: [(chat: String, text: String, to: [String], at: Date)] = []
    public init(store: MessageStore) { self.store = store }

    public func send(_ item: OutboxItem) async throws -> String? {
        let json = try ShortcutBridge.nextSend(store: store)
        guard json != ShortcutBridge.none,
              let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let id = obj["id"] as? String else {
            throw Failed(errorDescription: try store.outboxItem(id: item.id)?.error ?? "nothing was handed over")
        }
        let chat = try store.conversation(id: item.conversationID)?.name ?? item.conversationID
        sent.append((chat, obj["text"] as? String ?? "", obj["to"] as? [String] ?? [], Date()))
        try store.markSent(outboxID: id, messageGUID: nil)
        return nil
    }
}

/// Passes calls through and keeps what each one was sent, so the prompt can be shown.
public final class PromptRecorder: ModelClient {
    let inner: ModelClient
    public private(set) var calls: [[ChatMessage]] = []
    public var modelName: String { inner.modelName }
    public init(_ inner: ModelClient) { self.inner = inner }
    public func complete(messages: [ChatMessage], tools: [[String: Any]]) async throws -> ModelResponse {
        calls.append(messages)
        return try await inner.complete(messages: messages, tools: tools)
    }
    public func clear() { calls = [] }
}

// MARK: The mock chats

public enum MockChats {
    /// The lab's "Important" order.
    public static let important = [
        "Mom", "Dana Whitfield", "Jordan Reyes", "Jonathan Smith", "Tia Brooks", "Sam Lee", "Sam Ortiz",
        "Work crew", "Grandpa Joe", "+1 (416) 555-0142", "Morgan Ellis", "Rachel Torres", "Daniel Price", "+1 (905) 555-0163", "Dan Kim", "José 🌮", "the meme team 💀",
    ]

    /// For the lab's list, for you to read: which mock chats are formal. Every other chat is
    /// casual. Relay never sees these.
    public static let formal: Set<String> = ["Dana Whitfield", "+1 (416) 555-0142", "Morgan Ellis", "Rachel Torres", "Daniel Price", "+1 (905) 555-0163"]

    /// The number every mock member's texts go to, as on a phone: every member is you.
    public static let owner = "+16475550123"
    public static let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized.path

    /// The mock chats in a fresh store, as a phone would have them after setup.
    @MainActor
    public static func setUp() throws -> MessageStore {
        let store = try MessageStore.inMemory()
        try SampleChats.install(json: Data(contentsOf: URL(fileURLWithPath: path)), store: store, mine: owner)
        return store
    }
}
