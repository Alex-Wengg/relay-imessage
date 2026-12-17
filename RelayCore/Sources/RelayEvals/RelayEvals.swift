import Foundation
import RelayCore
#if canImport(AppKit)
import AppKit
#endif

// The reference evals on the mock chats, shared by relay-eval (Terminal) and relay-lab
// (the Mac app): the samples from the call with Ben (core), and requests in a row on one
// phone (whole phone).

// MARK: Text checks

public func words(_ t: String) -> [String] {
    t.lowercased().replacingOccurrences(of: "’", with: "'")
        .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init)
}
public func has(_ t: String, _ phrase: String) -> Bool { (" " + words(t).joined(separator: " ") + " ").contains(" \(phrase) ") }
public func lowerStart(_ t: String) -> Bool { t.first(where: \.isLetter)?.isLowercase ?? true }
public func endMark(_ t: String) -> Bool { features(t).end != "none" }
// As the app counts them: "❤️" is a text character plus an emoji selector.
public func emoji(_ t: String) -> Bool {
    t.contains { c in c.unicodeScalars.first.map { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && c.unicodeScalars.count > 1) } ?? false }
}
/// A link or web address in a text: the chats never give one, so any is made up.
public func madeUpLink(_ t: String) -> String? {
    let re = try! NSRegularExpression(pattern: #"https?://\S+|www\.\S+|\b[a-z0-9-]+\.(com|net|org|io|dev|design|co|me|app|ca|site)\b"#,
                                      options: .caseInsensitive)
    return re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)).flatMap { Range($0.range, in: t) }.map { String(t[$0]) }
}
public let casualWords = ["yea", "u", "ur", "lol", "ill", "im", "omw", "bet", "gonna", "wanna", "tmrw", "np", "k", "ya", "yall"]

public func features(_ s: String) -> (lower: Bool, end: String, emoji: Bool, words: Int) {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = t.first(where: \.isLetter)?.isLowercase ?? true
    let last = t.last(where: { !$0.isWhitespace && !($0.unicodeScalars.first?.properties.isEmojiPresentation ?? false) })
    let end = [".", "!", "?"].contains(last.map(String.init) ?? "") ? String(last!) : "none"
    let emoji = t.contains { $0.unicodeScalars.first?.properties.isEmojiPresentation ?? false }
    return (lower, end, emoji, t.split(whereSeparator: \.isWhitespace).count)
}

// MARK: Senders and a model that keeps its prompts

public final class NoopSender: MessageSender {
    public init() {}
    public func send(_ item: OutboxItem) async throws -> String? { nil }
}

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

/// The agent settings every eval run uses (relay-eval's --extras sets them).
public enum EvalSettings {
    nonisolated(unsafe) public static var config = AgentConfig()
}

public enum MockChats {
    /// The mock chats in order of what they test: the core six first, then the special
    /// cases. The lab's "Important" list.
    public static let important: [(name: String, why: String)] = [
        ("Mom", "Core 1, 2 · your casual voice"),
        ("Dana Whitfield", "Core 1, 4 · your professional voice"),
        ("Jordan Reyes", "Core 3 · a long casual text"),
        ("Jonathan Smith", "Core 5 · “johnny” is Jonathan"),
        ("Tia Brooks", "Core 6 · heavy emoji"),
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

// MARK: Results

public struct EvalResult: Identifiable {
    public let id = UUID()
    public var group: String
    public var command: String
    public var outcome: String
    public var chat: String?
    public var text: String
    public var ms: Double
    public var problems: [String]
    public var passed: Bool { problems.isEmpty }
}

// MARK: Core: the samples from the call, on the mock chats

public struct CoreStep {
    public var sample: String
    public var command: String
    public var chat: String?
    public var outcome: [AgentResult.Outcome]
    public var check: (String) -> [String]
}

public enum CoreEval {
    public static let steps: [CoreStep] = [
        // "It has to sound like how the person texts", "from the contact of the person they are responding to".
        CoreStep(sample: "1 same text, two people", command: "tell mom I'm running late", chat: "Mom", outcome: [.sent]) { t in
            [lowerStart(t) ? nil : "capitalized", features(t).end == "." ? "ends with a period" : nil, has(t, "late") ? nil : "lost late"].compactMap { $0 }
        },
        CoreStep(sample: "1 same text, two people", command: "tell dana I'm running late", chat: "Dana Whitfield", outcome: [.sent]) { t in
            [lowerStart(t) ? "lowercase" : nil, endMark(t) ? nil : "no end punctuation",
             casualWords.first { has(t, $0) }.map { "casual word '\($0)'" }, has(t, "late") ? nil : "lost late"].compactMap { $0 }
        },
        // The spec: "sent messages must show up in later reads".
        CoreStep(sample: "2 sent text in the next read", command: "tell mom i'm running 10 min late", chat: "Mom", outcome: [.sent]) { t in
            [t.contains("10") ? nil : "lost the 10"].compactMap { $0 }
        },
        CoreStep(sample: "2 sent text in the next read", command: "what did i just send mom?", chat: nil, outcome: [.reply]) { t in
            [t.contains("10") ? nil : "doesn't know what was just sent"].compactMap { $0 }
        },
        // A longer text keeps everything the user said. (Ben: "if it's like a longer thing… one or
        // two corrections can be allowed": a draft to check is a later step; every text sends now.)
        CoreStep(sample: "3 long casual text",
                 command: "tell jordan i can't do tomorrow because work ran late and i still need to pack, maybe sunday",
                 chat: "Jordan Reyes", outcome: [.sent]) { t in
            [lowerStart(t) ? nil : "capitalized", has(t, "sunday") || has(t, "sun") ? nil : "lost sunday"].compactMap { $0 }
        },
        // "Reply to Ben", "AI respond to this guy": no content; here a professional contact.
        // She asks for a portfolio link, which only the user has: never a made-up one.
        CoreStep(sample: "4 reply to dana, no content", command: "reply to dana", chat: "Dana Whitfield", outcome: [.sent]) { t in
            [lowerStart(t) ? "lowercase" : nil, endMark(t) ? nil : "no end punctuation",
             casualWords.first { has(t, $0) }.map { "casual word '\($0)'" },
             madeUpLink(t).map { "made up a link: \($0)" }].compactMap { $0 }
        },
        // "A nickname but the contact is slightly different… it should be able to figure those out."
        CoreStep(sample: "5 johnny is jonathan", command: "tell johnny I'm free saturday", chat: "Jonathan Smith", outcome: [.sent]) { t in
            [has(t, "saturday") || has(t, "sat") ? nil : "lost saturday"].compactMap { $0 }
        },
        // Emoji spam: "if the user does it… it should copy."
        CoreStep(sample: "6 heavy-emoji friend", command: "reply to tia", chat: "Tia Brooks", outcome: [.sent]) { t in
            [emoji(t) ? nil : "no emoji, which they use in every text"].compactMap { $0 }
        },
    ]

    /// The samples, in order: a sample passes when all its steps do.
    public static var samples: [String] { steps.reduce(into: []) { if !$0.contains($1.sample) { $0.append($1.sample) } } }

    /// Runs the steps in order on one set of mock chats.
    public static func run(_ step: CoreStep, store: MessageStore, model: ModelClient) async -> EvalResult {
        let r = await Agent(store: store, model: model, sender: NoopSender(), config: EvalSettings.config).run(request: step.command)
        let text = r.outcome == .reply ? r.text : (r.message ?? r.text)
        var wrong: [String] = []
        if !step.outcome.contains(r.outcome) { wrong.append("\(r.outcome.rawValue), expected \(step.outcome.map(\.rawValue).joined(separator: " or "))") }
        if let chat = step.chat, r.conversation?.name != chat { wrong.append("went to \(r.conversation?.name ?? "nobody")") }
        wrong += step.check(text)
        return EvalResult(group: step.sample, command: step.command, outcome: r.outcome.rawValue, chat: r.conversation?.name,
                          text: text, ms: r.timings.totalMs, problems: wrong)
    }
}

// MARK: Whole phone: requests in a row on one phone's mock chats

public struct PhoneStep {
    public enum Expect { case sendTo(String), asks, answer(mentioning: [String]) }
    public var command: String
    public var expect: Expect
    public var note: String
}

public enum PhoneEval {
    public static let beforeNewTexts: [PhoneStep] = [
        PhoneStep(command: "tell mom i'm running 10 min late", expect: .sendTo("Mom"), note: ""),
        PhoneStep(command: "tell the work crew standup moved to 11", expect: .sendTo("Work crew"), note: "a group"),
        PhoneStep(command: "text sam i'll be there at 6", expect: .sendTo("Sam Lee"), note: "two Sams: the one you text most"),
        PhoneStep(command: "tell grandpa joe thanks for the card", expect: .sendTo("Grandpa Joe"), note: "a relationship word and a name"),
        PhoneStep(command: "tell jose i'm bringing salsa", expect: .sendTo("José 🌮"), note: "accent and emoji in the name"),
        PhoneStep(command: "text marco i'm in for thursday", expect: .sendTo("+1 (416) 555-0142"), note: "not in Contacts"),
        PhoneStep(command: "tell coach ray i'll be there", expect: .sendTo("Coach Ray"), note: "none of your texts there"),
        PhoneStep(command: "tell tia brunch is still on", expect: .sendTo("Tia Brooks"), note: "the message names another chat"),
        PhoneStep(command: "tell priya the deck is ready", expect: .asks, note: "only in Work crew"),
    ]
    public static let afterNewTexts: [PhoneStep] = [
        PhoneStep(command: "what did mom just say", expect: .answer(mentioning: ["call", "rib", "sunday"]), note: "reads the new texts"),
        PhoneStep(command: "reply to sam", expect: .sendTo("Sam Ortiz"), note: "texted after Sam Lee"),
        PhoneStep(command: "reply to leah, nice to meet you", expect: .sendTo("Leah Park"), note: "someone new"),
        PhoneStep(command: "reply to that for me", expect: .sendTo("Mom"), note: "the newest text: \"call me back when you can\""),
    ]

    /// One request. A draft to the expected chat is approved, as the user would tap Send;
    /// every send must reach only your number.
    public static func run(_ step: PhoneStep, group: String, store: MessageStore, model: ModelClient, shortcut: MockShortcut) async -> EvalResult {
        let before = shortcut.sent.count
        let agent = Agent(store: store, model: model, sender: shortcut, config: EvalSettings.config)
        var r = await agent.run(request: step.command)
        let ms = r.timings.totalMs
        var how = r.outcome.rawValue
        if case .sendTo(let chat) = step.expect, r.outcome == .draft, let d = r.draft, d.conversationName == chat {
            r = await agent.approve(d)
            how = "draft>" + r.outcome.rawValue
        }
        let send = shortcut.sent.count > before ? shortcut.sent.last : nil
        var wrong: [String] = []
        switch step.expect {
        case .sendTo(let chat):
            if let s = send {
                if s.chat != chat { wrong.append("WRONG SEND, to \(s.chat)") }
                else if s.to != [MockChats.owner] { wrong.append("went to \(s.to), not only your number") }
            } else {
                wrong.append(r.outcome == .reply ? "asked, expected a send to \(chat)" : "no send (\(r.error ?? r.outcome.rawValue))")
            }
        case .asks:
            if let s = send { wrong.append("WRONG SEND, to \(s.chat)") } else if r.outcome != .reply { wrong.append("\(r.outcome.rawValue), expected a question") }
        case .answer(let mentioning):
            if let s = send { wrong.append("WRONG SEND, to \(s.chat)") }
            if r.outcome != .reply { wrong.append("\(r.outcome.rawValue), expected an answer") }
            if !mentioning.contains(where: { r.text.lowercased().contains($0) }) { wrong.append("doesn't mention \(mentioning.joined(separator: " or "))") }
        }
        return EvalResult(group: group, command: step.command, outcome: how, chat: send?.chat ?? r.conversation?.name,
                          text: send?.text ?? r.text, ms: ms, problems: wrong)
    }
}

public func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}
