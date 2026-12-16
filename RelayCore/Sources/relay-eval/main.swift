import Foundation
import RelayCore

// relay-eval: runs the agent against made-up chats through OpenRouter.
//
//   OPENROUTER_API_KEY=... swift run relay-eval [--model ID] [--fixture PATH] [--only hide|commands|recipients]
//
// Eval 1 (hide one reply): for each chat, hide the user's last text, have the model turn
// it into a terse spoken command, run the agent on that command, and compare the agent's
// text with the hidden one. Eval 2 runs a few fixed commands. Eval 3 checks who each
// command goes to, against an answer key, and counts wrong recipients. Nothing is really sent.

// MARK: Arguments

var model = ProcessInfo.processInfo.environment["RELAY_MODEL"] ?? OpenRouterClient.defaultModel
var fixturePath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../Fixtures/synthetic_chats.json").standardized.path
var only: String?
var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
    switch a {
    case "--model": model = args.next() ?? model
    case "--fixture": fixturePath = args.next() ?? fixturePath
    case "--only": only = args.next()
    case "-h", "--help":
        print("usage: relay-eval [--model ID] [--fixture PATH] [--only hide|commands|recipients]")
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
    for chat in fixture.conversations {
        guard let idx = chat.messages.lastIndex(where: { $0.from == "me" }) else { continue }
        let real = chat.messages[idx].text
        let context = chat.messages.prefix(idx).suffix(6).map { "\($0.from == "me" ? "Me" : $0.from): \($0.text)" }
        // The command is derived by the model, outside the timed agent run.
        let instruction: String
        do {
            let r = try await client.complete(messages: [
                .system("You turn a text message into the short command its sender might have dictated to a voice assistant, e.g. \"tell him I'm running late\" or \"reply yes\". Paraphrase the gist in plain words; don't copy the message's wording, slang or style. Mention who it's for by first name or group name. Output only the command."),
                .user("To: \(chat.name)\(chat.is_group ? " (group chat)" : "")\nRecent messages:\n\(context.joined(separator: "\n"))\n\nMessage the sender wrote next: \"\(real)\""),
            ], tools: [])
            instruction = (r.text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n"))
        } catch {
            print(cell(chat.name, 15), "command failed: \(error.localizedDescription)")
            continue
        }
        let store = try makeStore(truncate: (chat.id, idx))
        let agent = Agent(store: store, model: client, sender: NoopSender(), config: AgentConfig(autoSendMaxWords: 1000))
        let result = await agent.run(request: instruction)
        let predicted = result.message ?? result.text
        let agreement = result.message == nil ? 0 : styleAgreement(real: real, predicted: predicted)
        if result.message != nil { agreements.append(agreement) }
        totals.append(result.timings.totalMs)
        if let first = result.timings.modelMs.first { firstCalls.append(first) }
        outcomes[result.outcome.rawValue, default: 0] += 1
        let modelMs = result.timings.modelMs.map { String(Int($0)) }.joined(separator: "+")
        print(cell(chat.name, 15), cell(instruction, 34), cell(real, 30), cell(predicted, 30),
              String(format: "%.0f%%", agreement * 100).padding(toLength: 6, withPad: " ", startingAt: 0),
              result.outcome.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0),
              modelMs.padding(toLength: 9, withPad: " ", startingAt: 0), Int(result.timings.totalMs))
    }
    if !agreements.isEmpty {
        print(String(format: "\nmean style agreement: %.0f%% over %d predictions\n", agreements.reduce(0, +) / Double(agreements.count) * 100, agreements.count))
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

// MARK: Summary

print("\nSummary (\(model))")
print("runs: \(totals.count)   outcomes: \(outcomes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
print(String(format: "first model call ms: p50 %.0f  p90 %.0f", percentile(firstCalls, 0.5), percentile(firstCalls, 0.9)))
print(String(format: "end-to-end ms:       p50 %.0f  p90 %.0f", percentile(totals, 0.5), percentile(totals, 0.9)))
