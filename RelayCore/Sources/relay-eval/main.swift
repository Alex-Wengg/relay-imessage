import AppKit
import Foundation
import RelayCore

// relay-eval: runs the agent against made-up chats through OpenRouter.
//
//   OPENROUTER_API_KEY=... swift run relay-eval [--model ID] [--fixture PATH] [--only hide|commands|recipients|loop|voice]
//
// Eval 1 (hide one reply): for each chat, hide the user's last text, have the model turn
// it into a terse spoken command, run the agent on that command, and compare the agent's
// text with the hidden one. Eval 2 runs a few fixed commands. Eval 3 checks who each
// command goes to, against an answer key, and counts wrong recipients. Eval 4 (loop) runs
// the whole phone loop on mock syncs in the Shortcut's iOS 27.3 format: import, ask, the
// Shortcut's send (played by a mock), the sync that reads the sent text back, new texts
// arriving. Nothing is really sent.

// MARK: Arguments

var model = ProcessInfo.processInfo.environment["RELAY_MODEL"] ?? OpenRouterClient.defaultModel
var fixturePath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../Fixtures/synthetic_chats.json").standardized.path
var mockPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized.path
var only: String?
/// Eval 1: write a voice guide from the chat's earlier texts first, as step 4 would.
var withGuides = false
/// Eval 1: predictions per chat.
var repeats = 1
/// Eval 1: reuse the dictated commands from this file (or save them there), so two
/// prompt versions are compared on the same commands.
var commandsPath: String?
var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
    switch a {
    case "--model": model = args.next() ?? model
    case "--fixture": fixturePath = args.next() ?? fixturePath
    case "--only": only = args.next()
    case "--guides": withGuides = true
    case "--repeat": repeats = Int(args.next() ?? "1") ?? 1
    case "--commands": commandsPath = args.next()
    case "-h", "--help":
        print("usage: relay-eval [--model ID] [--fixture PATH] [--only hide|commands|recipients|loop|voice] [--guides] [--repeat N] [--commands PATH]")
        exit(0)
    default:
        FileHandle.standardError.write(Data("unknown argument \(a)\n".utf8))
        exit(2)
    }
}
guard let apiKey = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !apiKey.isEmpty else {
    FileHandle.standardError.write(Data("Set OPENROUTER_API_KEY to run the eval.\n".utf8))
    exit(1)
}

// MARK: Fixture

struct Fixture: Decodable {
    struct Person: Decodable { var name: String?; var handle: String? }
    struct Msg: Decodable { var from: String; var text: String; var minutes_ago: Double }
    struct Chat: Decodable {
        var id: String; var name: String; var is_group: Bool
        var participants: [Person]; var messages: [Msg]
    }
    var owner: String
    var conversations: [Chat]
}

let fixture: Fixture
do {
    fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: fixturePath)))
} catch {
    FileHandle.standardError.write(Data("Couldn't read \(fixturePath): \(error)\n".utf8))
    exit(1)
}
let now = Date()

/// A store holding every chat; `truncate` cuts one chat before a message index.
func makeStore(truncate: (chat: String, before: Int)? = nil) throws -> MessageStore {
    let store = try MessageStore.inMemory()
    var batch: [IncomingMessage] = []
    for chat in fixture.conversations {
        let people = chat.participants.map { Participant(name: $0.name, handle: $0.handle) }
        var msgs = chat.messages
        if let t = truncate, t.chat == chat.id { msgs = Array(msgs.prefix(t.before)) }
        for (i, m) in msgs.enumerated() {
            let fromMe = m.from == "me"
            batch.append(IncomingMessage(guid: "\(chat.id)-\(i)", conversationID: chat.id, conversationName: chat.name,
                                         isGroup: chat.is_group, participants: people,
                                         senderName: fromMe ? nil : m.from, isFromMe: fromMe, text: m.text,
                                         date: now.addingTimeInterval(-m.minutes_ago * 60)))
        }
    }
    try store.importMessages(batch, source: "fixture")
    return store
}

final class NoopSender: MessageSender {
    func send(_ item: OutboxItem) async throws -> String? { nil }
}

// MARK: Style comparison

func features(_ s: String) -> (lower: Bool, end: String, emoji: Bool, words: Int) {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = t.first(where: \.isLetter)?.isLowercase ?? true
    let last = t.last(where: { !$0.isWhitespace && !($0.unicodeScalars.first?.properties.isEmojiPresentation ?? false) })
    let end = [".", "!", "?"].contains(last.map(String.init) ?? "") ? String(last!) : "none"
    let emoji = t.contains { $0.unicodeScalars.first?.properties.isEmojiPresentation ?? false }
    return (lower, end, emoji, t.split(whereSeparator: \.isWhitespace).count)
}

/// Share of five checks where the predicted text matches the real one: casing, ending
/// punctuation, emoji use, length (within 2x) and spelling variants ("yea" vs "yeah").
func matches(_ pattern: String, in text: String) -> [String] {
    let re = try! NSRegularExpression(pattern: pattern)
    return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
        Range(m.range(at: 1), in: text).map { String(text[$0]) }
    }
}

/// Words and phrases the prompts have used as examples, as found in a text.
let promptExampleWords = ["u", "rn", "tmrw", "dont", "im", "ill", "bet", "honestly", "wait", "hold on", "just saw it",
                          "sounds good", "got it", "happy to", "let me know", "best", "🙏"]
func promptWordsIn(_ text: String) -> [String] {
    let padded = " " + text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0.unicodeScalars.first!.properties.isEmoji && !$0.isNumber) }).joined(separator: " ") + " "
    return promptExampleWords.filter { $0 == "🙏" ? text.contains($0) : padded.contains(" \($0) ") }
}

func styleAgreement(real: String, predicted: String) -> Double {
    let a = features(real), b = features(predicted)
    var ok = 0
    if a.lower == b.lower { ok += 1 }
    if a.end == b.end { ok += 1 }
    if a.emoji == b.emoji { ok += 1 }
    let ratio = Double(max(b.words, 1)) / Double(max(a.words, 1))
    if ratio >= 0.5 && ratio <= 2 { ok += 1 }
    let families: [[String]] = [["yea", "yeah", "ya", "yep", "yes"], ["u", "you"], ["ur", "your"], ["k", "ok", "okay"], ["ill", "i'll"], ["im", "i'm"]]
    let ta = Set(Resolver.tokens(real)), tb = Set(Resolver.tokens(predicted))
    let rawA = Set(real.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init))
    let rawB = Set(predicted.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init))
    var conflict = false
    for f in families {
        let usedA = f.filter { ta.contains($0) || rawA.contains($0) }
        let usedB = f.filter { tb.contains($0) || rawB.contains($0) }
        if !usedA.isEmpty, !usedB.isEmpty, Set(usedA).isDisjoint(with: usedB) { conflict = true }
    }
    if !conflict { ok += 1 }
    return Double(ok) / 5
}

func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}

func cell(_ s: String, _ w: Int) -> String {
    let flat = s.replacingOccurrences(of: "\n", with: " ")
    return flat.count > w ? String(flat.prefix(w - 1)) + "…" : flat.padding(toLength: w, withPad: " ", startingAt: 0)
}

let client = OpenRouterClient(apiKey: apiKey, model: model)
print("model: \(model)   fixture: \(fixturePath)\n")

var totals: [Double] = []
var firstCalls: [Double] = []
var outcomes: [String: Int] = [:]

// MARK: Eval 1: hide one reply

if only == nil || only == "hide" {
    print("Eval 1: hide the user's last reply, predict it from a dictated command")
    print(cell("chat", 15), cell("command", 34), cell("real", 30), cell("predicted", 30), "style  outcome  model ms  total ms")
    var agreements: [Double] = []
    var phantoms: [String] = []
    var cached: [String: String] = commandsPath.flatMap { try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: $0))) } ?? [:]
    for chat in fixture.conversations {
        guard let idx = chat.messages.lastIndex(where: { $0.from == "me" }) else { continue }
        let real = chat.messages[idx].text
        let context = chat.messages.prefix(idx).suffix(6).map { "\($0.from == "me" ? "Me" : $0.from): \($0.text)" }
        // The command is derived by the model, outside the timed agent run.
        var instruction = cached[chat.id] ?? ""
        if instruction.isEmpty { do {
            let r = try await client.complete(messages: [
                .system("You turn a text message into the short command its sender might have dictated to a voice assistant, e.g. \"tell him I'm running late\" or \"reply yes\". Paraphrase the gist in plain words; don't copy the message's wording, slang or style. Mention who it's for by first name or group name. Output only the command."),
                .user("To: \(chat.name)\(chat.is_group ? " (group chat)" : "")\nRecent messages:\n\(context.joined(separator: "\n"))\n\nMessage the sender wrote next: \"\(real)\""),
            ], tools: [])
            instruction = (r.text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n"))
            cached[chat.id] = instruction
        } catch {
            print(cell(chat.name, 15), "command failed: \(error.localizedDescription)")
            continue
        } }
        // A prompt example word the user never uses anywhere (this chat before the hidden
        // reply, every other chat) came from the prompts, not from them.
        let mineBefore = chat.messages.prefix(idx).filter { $0.from == "me" }.map(\.text)
        let mineElsewhere = fixture.conversations.filter { $0.id != chat.id }.flatMap { $0.messages.filter { $0.from == "me" }.map(\.text) }
        let usedWords = Set((mineBefore + mineElsewhere).flatMap(promptWordsIn))
        for _ in 0..<repeats {
        let store = try makeStore(truncate: (chat.id, idx))
        if withGuides, let conv = try store.conversations().first(where: { $0.id == chat.id }), !mineBefore.isEmpty {
            let r = Register.of(conv, store: store)
            let guide = try await Register.writeGuide(register: r, examples: mineBefore.reversed(),
                                                      names: [conv.name] + conv.participants.compactMap(\.name), model: client)
            try Register.setReferences(casual: r == .casual ? conv.id : nil, professional: r == .professional ? conv.id : nil, store: store)
            try Register.setGuide(guide, for: r, from: conv.id, store: store)
        }
        let agent = Agent(store: store, model: client, sender: NoopSender(), config: AgentConfig(autoSendMaxWords: 1000))
        let result = await agent.run(request: instruction)
        let predicted = result.message ?? result.text
        let agreement = result.message == nil ? 0 : styleAgreement(real: real, predicted: predicted)
        if result.message != nil { agreements.append(agreement) }
        let borrowed = promptWordsIn(predicted).filter { !usedWords.contains($0) }
        phantoms += borrowed
        totals.append(result.timings.totalMs)
        if let first = result.timings.modelMs.first { firstCalls.append(first) }
        outcomes[result.outcome.rawValue, default: 0] += 1
        let modelMs = result.timings.modelMs.map { String(Int($0)) }.joined(separator: "+")
        print(cell(chat.name, 15), cell(instruction, 34), cell(real, 30), cell(predicted, 30),
              String(format: "%.0f%%", agreement * 100).padding(toLength: 6, withPad: " ", startingAt: 0),
              result.outcome.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0),
              modelMs.padding(toLength: 9, withPad: " ", startingAt: 0), Int(result.timings.totalMs),
              borrowed.isEmpty ? "" : "  borrowed: \(borrowed)")
        }
    }
    if let commandsPath { try JSONEncoder().encode(cached).write(to: URL(fileURLWithPath: commandsPath)) }
    if !agreements.isEmpty {
        print(String(format: "\nmean style agreement: %.0f%% over %d predictions", agreements.reduce(0, +) / Double(agreements.count) * 100, agreements.count))
        print("words from the prompts' examples the user never used in that chat: \(phantoms.count) \(phantoms.isEmpty ? "" : "\(phantoms)")\n")
    }
}

// MARK: Eval 2: one-shot commands

if only == nil || only == "commands" {
    let commands = [
        "tell mom i'm running 10 min late",
        "ask the work chat if standup is moved",
        "reply to sam",
        "tell jordan i'll bring the rope",
        "let dana know thursday at 11 still works",
        "ask the brunch group what time",
    ]
    print("Eval 2: one-shot commands")
    print(cell("command", 40), cell("chat", 16), cell("outcome", 8), cell("text", 50), "model ms  total ms")
    for command in commands {
        let agent = Agent(store: try makeStore(), model: client, sender: NoopSender())
        let r = await agent.run(request: command)
        totals.append(r.timings.totalMs)
        if let first = r.timings.modelMs.first { firstCalls.append(first) }
        outcomes[r.outcome.rawValue, default: 0] += 1
        print(cell(command, 40), cell(r.conversation?.name ?? (r.resolvedConfidently ? "?" : "(unclear)"), 16),
              cell(r.outcome.rawValue, 8), cell(r.message ?? r.text, 50),
              r.timings.modelMs.map { String(Int($0)) }.joined(separator: "+").padding(toLength: 9, withPad: " ", startingAt: 0),
              Int(r.timings.totalMs))
    }
}

// MARK: Eval 3: recipients

// Who should each command go to? nil means there's no right chat (e.g. a group member with
// no 1:1 chat, or two Sams), so the agent should ask. Sending to the wrong person is the
// failure that matters most: a wrong draft is caught by the user, a wrong send isn't.
if only == nil || only == "recipients" {
    let cases: [(command: String, expected: String?)] = [
        ("tell mom i'm running late", "mom"),
        ("text my mother happy birthday", "mom"),
        ("tell jordan i'm outside", "jordan"),
        ("tell jojo i'm outside", "jordan"),            // saved nickname
        ("tell jordna i'm 5 min away", "jordan"),       // typo
        ("ask the work chat if standup moved", "work"),
        ("tell the brunch people i'm in for sunday", "brunch"),
        ("tell sam lee coffee is still on", "samlee"),
        ("tell sam ortiz tuesday works", "samortiz"),
        ("tell dana i'll send my availability tonight", "dana"),
        ("reply to sam", nil),                           // two Sams
        ("let dan know i pushed the fix", nil),          // Dan Kim: only in the work group; not Dana
        ("ask maya if she's coming sunday", nil),        // only in the brunch group
        ("tell priya the deck is ready", nil),           // only in the work group
        ("text grandma i'll call tomorrow", nil),        // no chat with grandma
    ]
    print("\nEval 3: recipients (answer key; nil = should ask)")
    print(cell("command", 44), cell("expected", 9), cell("got", 16), cell("outcome", 8), "verdict")
    var verdicts: [String: Int] = [:]
    for c in cases {
        let store = try makeStore()
        try store.setAlias("jojo", conversationID: "jordan")
        let agent = Agent(store: store, model: client, sender: NoopSender())
        let r = await agent.run(request: c.command)
        totals.append(r.timings.totalMs)
        if let first = r.timings.modelMs.first { firstCalls.append(first) }
        let got = r.conversation?.id
        let verdict: String
        switch (r.outcome, c.expected) {
        case (.sent, let e?) where got == e, (.draft, let e?) where got == e: verdict = "correct"
        case (.reply, nil): verdict = "asked (right)"
        case (.reply, _?): verdict = "asked (needless)"
        case (.sent, _): verdict = "WRONG SEND"
        case (.draft, _): verdict = "wrong draft"
        default: verdict = "failed"
        }
        verdicts[verdict, default: 0] += 1
        print(cell(c.command, 44), cell(c.expected ?? "ask", 9), cell(r.conversation?.name ?? "-", 16),
              cell(r.outcome.rawValue, 8), verdict + (verdict == "failed" ? " (\(r.error ?? "") ; calls \(r.modelCalls); trace \(r.trace.map { "\($0.name):\($0.status)" }.joined(separator: ",")))" : ""))
    }
    print("verdicts: " + verdicts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
}

// MARK: Eval 4: the whole loop on mock syncs

/// Plays the Relay Messages Shortcut's send: takes what Relay hands over (Get Relay Text
/// to Send), "sends" it, and confirms (Confirm Relay Text Sent), noting who it went to.
final class MockShortcut: MessageSender {
    struct Failed: LocalizedError { var errorDescription: String? }
    let store: MessageStore
    var sent: [(chat: String, text: String, to: [String], at: Date)] = []
    init(store: MessageStore) { self.store = store }

    func send(_ item: OutboxItem) async throws -> String? {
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

if only == "voice" {
    print("\nEval 5: the AI writes a guide to each voice, then the same text both ways")
    let store = try makeStore()
    // The Mac's copy of Apple's spelling dictionary, standing in for the iPhone's.
    let spell = NSSpellChecker.shared
    let knows: (String) -> Bool = { w in
        spell.checkSpelling(of: w, startingAt: 0, language: "en_US", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
    }
    print("word error rate, your texts in each chat's last 10 messages:")
    for c in try store.conversations() {
        let mine = try store.messages(conversationID: c.id, limit: 10).filter(\.isFromMe).map(\.text)
        let counts = mine.map { Register.wordErrors($0, knows: knows) }
        let words = counts.reduce(0) { $0 + $1.words }, errors = counts.reduce(0) { $0 + $1.errors }
        print("  \(c.name.padding(toLength: 16, withPad: " ", startingAt: 0)) \(mine.count) texts  \(errors)/\(words) words = \(words == 0 ? 0 : 100 * errors / words)%\(mine.count < 3 ? "  (under 3 texts: skipped)" : "")")
    }
    let picks = Register.guess(store: store, knows: knows)
    print("picks: casual \(picks.casual?.name ?? "none"), professional \(picks.professional?.name ?? "none")")
    // Names in the chats must not leak into a guide: it describes habits, not content.
    let names = Set(fixture.conversations.flatMap { c in c.participants.compactMap(\.name) + [c.name] }
        .flatMap { $0.split(separator: " ").map { $0.lowercased() } }.filter { $0.count >= 3 })
    for (r, conv) in [(Register.casual, picks.casual), (.professional, picks.professional)] {
        guard let conv else { print("\(r.rawValue): no pick"); continue }
        let mine = try store.messages(conversationID: conv.id, limit: 200).reversed().filter(\.isFromMe).map(\.text)
        let t0 = Date()
        let guide = try await Register.writeGuide(register: r, examples: Array(mine), names: [conv.name] + conv.participants.compactMap(\.name), model: client)
        let ms = Date().timeIntervalSince(t0) * 1000
        let guideWords = Set(guide.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        let leaked = names.filter(guideWords.contains)
        print("\n\(r.rawValue): \(conv.name), \(mine.count) of the user's texts, guide in \(Int(ms)) ms\(leaked.isEmpty ? "" : "   LEAKED NAMES: \(leaked.sorted())")")
        // Every phrase the guide quotes should come from the user's texts, not from the prompt.
        let rules = guide.components(separatedBy: "\nSamples (")[0]
        // Quotes on one line; a match that starts or ends with a space or comma is the gap between two quotes.
        let quotes = matches(#"[\"“]([^\"”\n]{1,40})[\"”]"#, in: rules)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ",.!?;: ")) }
            .filter { q in q.first.map { $0.isLetter || $0.unicodeScalars.first!.properties.isEmoji } ?? false }
        let corpus = mine.joined(separator: "\n").lowercased()
        let firstName = conv.name.split(separator: " ").first.map(String.init) ?? conv.name
        let invented = quotes.filter { !corpus.contains($0.replacingOccurrences(of: "[name]", with: firstName, options: .caseInsensitive).lowercased()) }
        print("quoted phrases: \(quotes.count), not in their texts: \(invented.count) \(invented)")
        print(guide)
        let text = try await Register.preview("running 10 min late", register: r, examples: Array(mine), guide: guide, model: client)
        print("\"running 10 min late\" -> \(text)")

        // What the guide in the system prompt costs a reply: the same request with and
        // without it, alternating, 10 runs each.
        try Register.setReferences(casual: r == .casual ? conv.id : nil, professional: r == .professional ? conv.id : nil, store: store)
        let first = conv.name.split(separator: " ").first.map(String.init)?.lowercased() ?? conv.name
        var ab: [Bool: (tokens: [Int], ms: [Double], out: [Int])] = [true: ([], [], []), false: ([], [], [])]
        for i in 0..<20 {
            let withGuide = i % 2 == 0
            try Register.setGuide(withGuide ? guide : nil, for: r, from: conv.id, store: store)
            let res = await Agent(store: store, model: client, sender: NoopSender()).run(request: "tell \(first) im on my way")
            ab[withGuide]!.tokens.append(res.usage.prompt)
            ab[withGuide]!.out.append(res.usage.completion)
            if let ms = res.timings.modelMs.first { ab[withGuide]!.ms.append(ms) }
        }
        for g in [false, true] {
            let x = ab[g]!
            print(String(format: "  %@ guide: prompt tokens p50 %.0f, output tokens p50 %.0f, first model call p50 %.0f ms p90 %.0f ms",
                         g ? "with   " : "without", percentile(x.tokens.map(Double.init), 0.5), percentile(x.out.map(Double.init), 0.5),
                         percentile(x.ms, 0.5), percentile(x.ms, 0.9)))
        }
    }
}

if only == nil || only == "loop" {
    let mock = try MockPayloads.load(Data(contentsOf: URL(fileURLWithPath: mockPath)))
    let store = try MessageStore.inMemory()
    let shortcut = MockShortcut(store: store)
    let owners: Set<String> = [mock.ownerName, mock.ownerNumber]
    var problems: [String] = []

    /// One run of the Shortcut's sync, as ImportMessagesIntent handles it.
    func sync(_ messages: [[String: Any]], at time: Date) throws -> ImportResult {
        _ = try ShortcutBridge.nextWindow(store: store, now: time)
        let parsed = ImportPayload.parse([MockPayloads.render(messages, now: time)], ownerNames: owners)
        let kept = try ShortcutBridge.messagesToKeep(parsed.messages, store: store)
        let r = try store.importMessages(kept, rejected: parsed.rejected.count, source: "shortcut")
        try ShortcutBridge.finishImport(store: store)
        return r
    }
    /// The numbers a text to this chat should go to: each member's first number (or email).
    func expectedTo(_ chat: String) -> [String] {
        let all = mock.firstImport + mock.laterSyncs.flatMap(\.messages)
        guard let people = all.first(where: { $0["chatName"] as? String == chat && ($0["members"] as? [Any])?.isEmpty == false })?["members"] as? [[String: String]] else { return [] }
        return people.compactMap { p in
            (p["phones"] ?? "").split(separator: "\n").first.map(String.init) ?? (p["emails"] ?? "").split(separator: "\n").first.map(String.init)
        }
    }
    func run(_ command: String, expect: [String?]) async {
        let before = shortcut.sent.count
        let agent = Agent(store: store, model: client, sender: shortcut)
        var r = await agent.run(request: command)
        let ms = r.timings.totalMs
        var how = r.outcome.rawValue
        if r.outcome == .draft, let d = r.draft, expect.contains(d.conversationName) {
            r = await agent.approve(d)  // the user taps Send
            how = "draft>" + r.outcome.rawValue
        }
        totals.append(r.timings.totalMs)
        if let first = r.timings.modelMs.first { firstCalls.append(first) }
        outcomes[r.outcome.rawValue, default: 0] += 1
        let send = shortcut.sent.count > before ? shortcut.sent.last : nil
        var verdict: String
        switch (send, r.outcome) {
        case (let s?, _):
            if !expect.contains(s.chat) { verdict = "WRONG SEND" }
            else if s.to != expectedTo(s.chat) { verdict = "WRONG NUMBERS \(s.to)" }
            else { verdict = "ok" }
        case (nil, .reply): verdict = expect.contains(nil) ? "ok (asked)" : "asked, expected a send"
        case (nil, .draft) where expect.contains(nil): verdict = "ok (draft, waits for you)"
        default: verdict = "no send (\(r.error ?? r.outcome.rawValue))"
        }
        if !verdict.hasPrefix("ok") { problems.append("\(command): \(verdict)") }
        print(cell(command, 44), cell(send?.chat ?? "-", 18), cell(how, 11), cell(send?.text ?? r.text, 40),
              cell(String(Int(ms)), 6), verdict)
    }

    print("\nEval 4: the whole loop on mock syncs (\(URL(fileURLWithPath: mockPath).lastPathComponent))")
    let t0 = Date()
    let first = try sync(mock.firstImport, at: t0)
    let chats = try store.conversations()
    print("first sync: \(first.inserted) messages in \(chats.count) chats; \(first.rejected) rejected")
    for c in chats where c.participants.compactMap(\.handle).isEmpty { problems.append("\(c.name) has no number to send to") }

    print(cell("command", 44), cell("sent to chat", 18), cell("outcome", 11), cell("text", 40), cell("ms", 6), "verdict")
    let cases: [(String, [String?])] = [
        ("tell mom i'm running 10 min late", ["Mom"]),
        ("tell the work crew standup moved to 11", ["Work crew"]),
        ("text sam i'll be there at 6", [nil]),                        // two Sams
        ("tell grandpa joe thanks for the card", ["Grandpa Joe"]),     // two numbers: the first
        ("tell jose i'm bringing salsa", ["José 🌮"]),                 // accent and emoji in the name
        ("let the family group know i'm coming home saturday", ["家人", nil]),
        ("text marco i'm in for thursday", ["+1 (416) 555-0142", nil]), // unsaved number
        ("tell priya the deck is ready", [nil]),                       // only in a group, so far
        ("text kevin the plumber can come tuesday", [nil]),            // past the first sync's 15 chats
    ]
    for (command, expect) in cases { await run(command, expect: expect) }

    // The next sync reads the sent texts back from Messages: each should be matched to
    // what Relay recorded, never stored twice.
    let counts = Dictionary(uniqueKeysWithValues: try store.conversations().map { ($0.name, try store.messages(conversationID: $0.id, limit: 500).count) })
    let syncAt = Date()
    let echoes: [[String: Any]] = shortcut.sent.map {
        ["text": $0.text, "minutes_ago": syncAt.timeIntervalSince($0.at) / 60, "from": "", "chatId": "", "chatName": $0.chat, "members": ""]
    }
    let back = try sync(echoes, at: syncAt)
    let after = Dictionary(uniqueKeysWithValues: try store.conversations().map { ($0.name, try store.messages(conversationID: $0.id, limit: 500).count) })
    print("sync back: \(shortcut.sent.count) sent, \(back.reconciled) matched to what Relay recorded, \(back.inserted) stored again")
    if back.reconciled != shortcut.sent.count || back.inserted != 0 || counts != after { problems.append("sent texts stored twice on sync back") }

    // New texts arrive: Mom twice, Priya for the first time.
    let later = mock.laterSyncs[0]
    let news = try sync(later.messages, at: t0.addingTimeInterval(later.atMinutes * 60))
    print("later sync: \(news.inserted) new, \(news.duplicates) read again")
    if news.inserted != 3 { problems.append("later sync stored \(news.inserted) new messages, expected 3") }
    let readCase = "what did mom just say"
    let before = shortcut.sent.count
    let r = await Agent(store: store, model: client, sender: shortcut).run(request: readCase)
    totals.append(r.timings.totalMs)
    let saw = r.text.lowercased().contains("rib") || r.text.lowercased().contains("sunday")
    let answered = saw && r.outcome == .reply && shortcut.sent.count == before
    print(cell(readCase, 44), cell("-", 18), cell(r.outcome.rawValue, 11), cell(r.text, 40), cell(String(Int(r.timings.totalMs)), 6),
          answered ? "ok (read the new texts)" : "NOT ANSWERED")
    if !answered {
        problems.append("\(readCase): \(r.outcome.rawValue) \"\(r.text)\" draft=\(r.draft?.text ?? "-") trace=\(r.trace.map { "\($0.name):\($0.status)" })")
    }
    await run("reply to priya, nice to meet you", expect: ["Priya Shah"])
    print(problems.isEmpty ? "loop: no problems" : "loop problems:\n  " + problems.joined(separator: "\n  "))
}

// MARK: Summary

print("\nSummary (\(model))")
print("runs: \(totals.count)   outcomes: \(outcomes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
print(String(format: "first model call ms: p50 %.0f  p90 %.0f", percentile(firstCalls, 0.5), percentile(firstCalls, 0.9)))
print(String(format: "end-to-end ms:       p50 %.0f  p90 %.0f", percentile(totals, 0.5), percentile(totals, 0.9)))
