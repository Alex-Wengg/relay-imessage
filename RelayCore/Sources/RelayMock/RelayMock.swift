import Foundation
import RelayCore
#if canImport(AppKit)
import AppKit
#endif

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
    /// The mock chats in order of what's special about them: the two voices first. The
    /// lab's "Important" list.
    public static let important: [(name: String, why: String)] = [
        ("Mom", "your casual voice"),
        ("Dana Whitfield", "your professional voice"),
        ("Jordan Reyes", "a casual friend"),
        ("Jonathan Smith", "“johnny” is Jonathan"),
        ("Tia Brooks", "heavy emoji"),
        ("Sam Lee", "Two Sams · the one you text most"),
        ("Sam Ortiz", "Two Sams · texts you after new texts"),
        ("Work crew", "Group · Priya is only here"),
        ("Brunch club", "Group · “tell tia brunch…” isn't for it"),
        ("Grandpa Joe", "A relationship word and a name"),
        ("+1 (416) 555-0142", "Not in Contacts · “marco”"),
        ("Coach Ray", "None of your texts"),
        ("José 🌮", "Emoji in the name · “jose”"),
    ]

    /// The number every mock member's texts go to, as on a phone: every member is you.
    public static let owner = "+16475550123"
    public static let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized.path

    /// The mock chats, set up as a phone would be after setup: the chats, two of them picked
    /// for step 4's voices (as the app would pick), and a guide written for each.
    @MainActor
    public static func setUp(model: ModelClient) async throws -> (store: MessageStore, picks: (casual: Conversation?, professional: Conversation?)) {
        let store = try MessageStore.inMemory()
        try SampleChats.install(json: Data(contentsOf: URL(fileURLWithPath: path)), store: store, mine: owner)
        let picks = try SampleChats.useVoices(store: store, knows: knows)
        try await withThrowingTaskGroup(of: (Register, String, String).self) { group in
            for (r, conv) in [(Register.casual, picks.casual), (.professional, picks.professional)] {
                guard let conv else { continue }
                let mine = try store.messages(conversationID: conv.id, limit: 200).reversed().filter(\.isFromMe).map(\.text)
                let names = [conv.name] + conv.participants.compactMap(\.name)
                group.addTask { (r, conv.id, try await Register.writeGuide(register: r, examples: mine, names: names, model: model)) }
            }
            for try await (r, id, guide) in group { try Register.setGuide(guide, for: r, from: id, store: store) }
        }
        return (store, picks)
    }

    /// The scenario's new texts, all at once: ten people text you.
    public static func newTextsArrive(store: MessageStore) throws {
        let json = try Data(contentsOf: URL(fileURLWithPath: path))
        try SampleChats.deliver(SampleChats.scenario(json: json).map(\.message), json: json, store: store, mine: owner)
    }

    /// Words the Mac's copy of Apple's spelling dictionary knows, standing in for the iPhone's.
    public static func knows(_ w: String) -> Bool {
        #if canImport(AppKit)
        NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: "en_US", wrap: false,
                                            inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        #else
        true
        #endif
    }
}
