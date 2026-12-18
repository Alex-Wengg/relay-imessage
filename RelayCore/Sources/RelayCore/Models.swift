import Foundation

public struct Participant: Codable, Hashable, Sendable {
    public var name: String?
    public var handle: String?
    public init(name: String?, handle: String?) {
        self.name = name
        self.handle = handle
    }
    public var label: String { name?.nonEmpty ?? handle ?? "Unknown" }
}

public struct Conversation: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var isGroup: Bool
    public var participants: [Participant]
    public var lastMessageAt: Date?
    public var lastMessagePreview: String?
    public var messageCount: Int
    /// Who wrote the newest text: you, or the sender's name (their number if unnamed).
    public var lastFromMe = false
    public var lastSender: String?
}

extension Conversation {
    /// The newest text with who wrote it, as Messages lists show it: "You: …" or "Sam: …".
    public var lastMessageLine: String? {
        guard let text = lastMessagePreview else { return nil }
        let who = lastFromMe ? "You" : (lastSender?.nonEmpty ?? (name.isEmpty ? nil : name))
        return who.map { "\($0): \(text)" } ?? text
    }

    /// A chat nobody answers, kept out of Reactive: a short-code sender (a bank, a login
    /// service), or a sender not in Contacts whose newest text is a verification code.
    public var isNoReply: Bool {
        guard !isGroup else { return false }
        let handles = [name] + participants.compactMap(\.handle)
        if handles.contains(where: Self.isShortCode) { return true }
        let unnamed = participants.allSatisfy { ($0.name?.nonEmpty).map { MessageStore.handleKey($0) != nil } ?? true }
            && MessageStore.handleKey(name) != nil
        return unnamed && !lastFromMe && (lastMessagePreview.map(Self.looksLikeCode) ?? false)
    }

    /// 3 to 6 digits, as texts from services come: "72975", "+1 22395".
    static func isShortCode(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.allSatisfy({ $0.isNumber || " +-()".contains($0) }) else { return false }
        let digits = t.filter(\.isNumber)
        return (3...6).contains(digits.count)
    }

    /// "Your code is 482913", "G-482913 is your Google verification code".
    static func looksLikeCode(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.range(of: #"\b(code|verification|verify|otp|passcode|one-time|2fa|pin)\b"#, options: .regularExpression) != nil
            && t.range(of: #"\b\d{4,8}\b"#, options: .regularExpression) != nil
    }
}

extension Conversation {
    /// Your chat with yourself: not a sample, not a group, and everyone in it (or, with no
    /// members, its name) is your own number or email. Sample texts go to your number, so
    /// they land there too, once as sent and once as received.
    public func isOwnChat(ownerHandle: String) -> Bool {
        guard !id.hasPrefix(SampleChats.prefix), !isGroup, let me = MessageStore.handleKey(ownerHandle) else { return false }
        let keys = participants.flatMap { [$0.handle, $0.name].compactMap { $0.flatMap(MessageStore.handleKey) } }
        return keys.isEmpty ? MessageStore.handleKey(name) == me : keys.allSatisfy { $0 == me }
    }
}

public struct Message: Identifiable, Hashable, Sendable {
    public var id: String { guid }
    public var guid: String
    public var conversationID: String
    public var senderName: String?
    public var senderHandle: String?
    public var isFromMe: Bool
    public var text: String
    public var date: Date
    public var source: String

    public var senderLabel: String { isFromMe ? "Me" : (senderName?.nonEmpty ?? senderHandle ?? "Them") }
}

/// One message as it arrives from the Shortcut, before it is stored.
extension IncomingMessage {
    /// A one-time code from a service: in a chat of one with a short code or a number not in
    /// Contacts, reading like a code. Relay never stores these: they expire in minutes,
    /// there's nothing to answer, and they shouldn't reach search or the model. A code a
    /// contact texts you ("door code is 4821") is a real text. Who sent it isn't checked:
    /// Shortcuts gives no sender for a number not in Contacts, so it reads as yours.
    public var isVerificationCode: Bool {
        guard isGroup != true, participants.count <= 1 else { return false }
        let chat = conversationName ?? senderName ?? ""
        let unnamed = MessageStore.handleKey(chat) != nil || Conversation.isShortCode(chat)
        return unnamed && Conversation.looksLikeCode(text)
    }
}

public struct IncomingMessage: Equatable, Sendable {
    public var guid: String
    public var conversationID: String
    public var conversationName: String?
    public var isGroup: Bool?
    public var participants: [Participant]
    public var senderName: String?
    public var senderHandle: String?
    public var isFromMe: Bool
    public var text: String
    public var date: Date
    public var service: String?

    public init(guid: String, conversationID: String, conversationName: String? = nil, isGroup: Bool? = nil,
                participants: [Participant] = [], senderName: String? = nil, senderHandle: String? = nil,
                isFromMe: Bool, text: String, date: Date, service: String? = nil) {
        self.guid = guid
        self.conversationID = conversationID
        self.conversationName = conversationName
        self.isGroup = isGroup
        self.participants = participants
        self.senderName = senderName
        self.senderHandle = senderHandle
        self.isFromMe = isFromMe
        self.text = text
        self.date = date
        self.service = service
    }
}

public struct ImportResult: Equatable, Sendable, CustomStringConvertible {
    public var received = 0
    public var inserted = 0
    public var duplicates = 0
    public var reconciled = 0
    public var rejected = 0
    /// Stored texts read again with other words (edited in Messages).
    public var edited = 0
    /// Stored texts gone from Messages (unsent or deleted), taken out.
    public var removed = 0
    public var conversations = 0
    /// Chats with a new text from someone else that was sent in the last few minutes: what
    /// the user just got a notification for. The app plays its "ready" click for these.
    public var justIn: [String] = []
    /// How old a text can be and still count as just in.
    public static let justInWindow: TimeInterval = 600
    public init() {}
    public var description: String {
        "received \(received), new \(inserted), duplicates \(duplicates), matched to sent \(reconciled), unreadable \(rejected), edited \(edited), removed \(removed)"
    }
}

/// pending: waiting for the Shortcut; sending: the Shortcut took it; sent / failed: done.
public enum OutboxStatus: String, Sendable { case pending, sending, sent, failed }

public struct OutboxItem: Identifiable, Hashable, Sendable {
    public var id: String
    public var conversationID: String
    public var text: String
    public var status: OutboxStatus
    public var createdAt: Date
    public var sentAt: Date?
    public var messageGUID: String?
    public var error: String?
    /// Set for a text to exact numbers outside any synced chat: setup's test text to yourself.
    public var recipients: [String]? = nil
}

extension String {
    public var nonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
