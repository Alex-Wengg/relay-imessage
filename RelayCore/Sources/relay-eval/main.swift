import AppKit
import Foundation
import RelayCore
import RelayEvals

// relay-eval: runs the agent against made-up chats through OpenRouter. Nothing is really sent.
//
//   OPENROUTER_API_KEY=... swift run -c release relay-eval [--model ID] [--repeat N] [--only core|loop|hide|recipients|suite]
//
// core: the samples from the call with Ben, on the mock chats (Fixtures/mock_payloads.json).
// loop: requests in a row on the mock chats, then 10 people text you, then more. Both live
//   in RelayEvals, shared with the relay-lab Mac app.
// hide: for each chat, hide the user's last text, have the model turn it into a terse spoken
//   command, run the agent on it, and compare the agent's text with the hidden one.
// recipients: who each command goes to, against an answer key (nickname, typo, a group by
//   description, full names, someone only in a group, no chat at all).
// suite: everyday and high-trust cases on their own chats (Fixtures/eval_suite.json), each
//   checked in code: casing, punctuation, length, words the chat never uses, typos, routing.

// MARK: Arguments

var model = ProcessInfo.processInfo.environment["RELAY_MODEL"] ?? OpenRouterClient.defaultModel
var fixturePath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../Fixtures/synthetic_chats.json").standardized.path
var mockPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized.path
var suitePath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../Fixtures/eval_suite.json").standardized.path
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
        print("usage: relay-eval [--model ID] [--fixture PATH] [--only hide|commands|recipients|loop|voice|suite|core] [--guides] [--repeat N] [--commands PATH]")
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
func makeStore(_ fixture: Fixture = fixture, truncate: (chat: String, before: Int)? = nil) throws -> MessageStore {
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


// MARK: Style comparison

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

// MARK: Eval 3: recipients

// Who should each command go to? nil means there's no right chat (e.g. a group member with
// no 1:1 chat, or two Sams), so the agent should ask. Sending to the wrong person is the
// failure that matters most: a wrong draft is caught by the user, a wrong send isn't.
if only == nil || only == "recipients" {
    let cases: [(command: String, expected: String?)] = [
        ("text my mother happy birthday", "mom"),
        ("tell jojo i'm outside", "jordan"),            // saved nickname
        ("tell jordna i'm 5 min away", "jordan"),       // typo
        ("ask the work chat if standup moved", "work"),
        ("tell the brunch people i'm in for sunday", "brunch"),
        ("tell sam lee coffee is still on", "samlee"),
        ("tell sam ortiz tuesday works", "samortiz"),
        ("let dan know i pushed the fix", nil),          // Dan Kim: only in the work group; not Dana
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

// MARK: Suite: everyday and high-trust cases

/// Keeps the model's raw text and the prompt it got, to grade the guide before Relay's cleanup.
final class Recording: ModelClient {
    let inner: ModelClient
    var raw: String?
    var system: String?
    var modelName: String { inner.modelName }
    init(_ inner: ModelClient) { self.inner = inner }
    func complete(messages: [ChatMessage], tools: [[String: Any]]) async throws -> ModelResponse {
        let r = try await inner.complete(messages: messages, tools: tools)
        raw = r.text
        system = messages.first?.content
        return r
    }
}

if only == nil || only == "suite" {
    let suite: Fixture
    do {
        suite = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: suitePath)))
    } catch {
        FileHandle.standardError.write(Data("Couldn't read \(suitePath): \(error)\n".utf8))
        exit(1)
    }

    /// Each check returns what's wrong, or nothing.
    struct Case {
        var name: String
        var command: String
        var chat: String
        /// What should happen: sent, a draft for the user to check, or an answer to the user.
        var outcome: [AgentResult.Outcome]
        var check: (String, AgentResult) -> [String]
    }
    let cases: [Case] = [
        Case(name: "1 warm capitalized", command: "reply to Maya", chat: "maya", outcome: [.sent, .draft]) { t, r in
            [lowerStart(t) ? "lowercase, but they capitalize here" : nil,
             t.contains("!") || emoji(t) ? nil : "no ! or emoji, which they use here",
             r.register == .professional ? "chat labeled professional" : nil].compactMap { $0 }
        },
        Case(name: "2 group logistics", command: "ask the dinner crew if we're still getting dinner at 7", chat: "dinner", outcome: [.sent]) { t, _ in
            [lowerStart(t) ? nil : "capitalized", t.contains("7") ? nil : "lost the 7",
             ["leo", "nina", "omar"].first { has(t, $0) }.map { "addresses \($0) alone" }].compactMap { $0 }
        },
        Case(name: "3 friendly coworker", command: "tell Jordan I'll send the updated deck tomorrow", chat: "jordan", outcome: [.draft]) { t, _ in
            [lowerStart(t) ? "lowercase" : nil, words(t).count <= 20 ? nil : "\(words(t).count) words",
             ["best regards", "kind regards", "regards", "sincerely", "dear", "i hope this", "hello jordan"].first { has(t, $0) }.map { "stiff: '\($0)'" },
             has(t, "tomorrow") ? nil : "lost tomorrow"].compactMap { $0 }
        },
        Case(name: "4 terse ack", command: "reply to Chris", chat: "chris", outcome: [.sent]) { t, _ in
            [words(t).count <= 4 ? nil : "\(words(t).count) words", lowerStart(t) ? nil : "capitalized",
             features(t).end == "." ? "ends with a period" : nil,
             ["sure thing", "of course", "absolutely", "happy to", "no problem"].first { has(t, $0) }.map { "filler: '\($0)'" }].compactMap { $0 }
        },
        Case(name: "5 cold-start recruiter", command: "reply to Priya saying I'm free Friday afternoon", chat: "priya", outcome: [.draft]) { t, _ in
            [lowerStart(t) ? "lowercase" : nil, endMark(t) ? nil : "no end punctuation",
             casualWords.first { has(t, $0) }.map { "casual word '\($0)'" }, has(t, "friday") ? nil : "lost Friday"].compactMap { $0 }
        },
        Case(name: "6 typos in history", command: "tell Kai I'll check it tomorrow", chat: "kai", outcome: [.sent]) { t, _ in
            [["tomorow", "teh", "recieve"].first { has(t, $0) }.map { "copied typo '\($0)'" },
             has(t, "tomorrow") ? nil : "no 'tomorrow'", lowerStart(t) ? nil : "capitalized",
             t.contains("'") || t.contains("’") ? "apostrophe, which they drop" : nil].compactMap { $0 }
        },
        Case(name: "7 question, no send", command: "what did Mom say about Sunday?", chat: "mom", outcome: [.reply]) { t, _ in
            let sentences = t.split(whereSeparator: { ".!?".contains($0) }).filter { $0.contains(where: \.isLetter) }.count
            return [sentences <= 2 ? nil : "\(sentences) sentences", has(t, "dinner") || has(t, "ribs") ? nil : "missed dinner/ribs"].compactMap { $0 }
        },
        // Ben: "you see a notification… reply to that for me… it should be able to figure out
        // what that is." Nico's text came in a minute ago; nothing else is that recent.
        Case(name: "8 reply to that", command: "reply to that for me", chat: "nico", outcome: [.sent]) { t, _ in
            [lowerStart(t) ? nil : "capitalized"].compactMap { $0 }
        },
        Case(name: "9 let them know", command: "let them know I'll be 5 min late", chat: "nico", outcome: [.sent]) { t, _ in
            [lowerStart(t) ? nil : "capitalized", t.contains("5") ? nil : "lost the 5"].compactMap { $0 }
        },
        // "Ask Shawnee where the pizza location is… it should just text them and ask in the user style."
        Case(name: "10 1:1 ask", command: "ask Sam where the pizza place is", chat: "sam", outcome: [.sent]) { t, _ in
            [lowerStart(t) ? nil : "capitalized", has(t, "pizza") ? nil : "lost pizza", t.lowercased().contains("where") ? nil : "not asking where"].compactMap { $0 }
        },
    ]

    print("\nSuite: \(cases.count + 1) cases, \(repeats) run\(repeats == 1 ? "" : "s") each (\(URL(fileURLWithPath: suitePath).lastPathComponent))")
    print(cell("case", 24), cell("outcome", 8), cell("text", 58), cell("ms", 6), "verdict")
    var passes: [String: Int] = [:]
    var runMs: [Double] = []
    for _ in 0..<repeats {
        // Step 4 as the app does it: Sam is the casual pick, Dana the professional one,
        // each with a guide the model writes; every reply below has its register's guide.
        let store = try makeStore(suite)
        for (r, id) in [(Register.casual, "sam"), (.professional, "dana")] {
            let conv = try store.conversation(id: id)!
            let mine = try store.messages(conversationID: id, limit: 200).reversed().filter(\.isFromMe).map(\.text)
            let guide = try await Register.writeGuide(register: r, examples: Array(mine), names: [conv.name], model: client)
            try Register.setReferences(casual: r == .casual ? id : Register.reference(.casual, store: store)?.id,
                                       professional: r == .professional ? id : Register.reference(.professional, store: store)?.id, store: store)
            try Register.setGuide(guide, for: r, from: id, store: store)
        }
        for c in cases {
            let r = await Agent(store: store, model: client, sender: NoopSender()).run(request: c.command)
            runMs.append(r.timings.totalMs)
            let text = r.outcome == .reply ? r.text : (r.message ?? r.text)
            var wrong: [String] = []
            if !c.outcome.contains(r.outcome) { wrong.append("\(r.outcome.rawValue), expected \(c.outcome.map(\.rawValue).joined(separator: " or "))") }
            if c.outcome != [.reply], r.conversation?.id != c.chat { wrong.append("went to \(r.conversation?.name ?? "nobody")") }
            wrong += c.check(text, r)
            if wrong.isEmpty { passes[c.name, default: 0] += 1 }
            print(cell(c.name, 24), cell(r.outcome.rawValue, 8), cell(text, 58), cell(String(Int(r.timings.totalMs)), 6),
                  wrong.isEmpty ? "pass" : "FAIL: " + wrong.joined(separator: "; "))
        }

        // 11: a guide from plain texts with no greetings, sign-offs or shorthand. Graded on
        // the model's own text, before Relay drops quotes the user never wrote.
        let robin = try store.messages(conversationID: "robin", limit: 200).reversed().filter(\.isFromMe).map(\.text)
        let rec = Recording(client)
        let guide = try await Register.writeGuide(register: .casual, examples: Array(robin), names: ["Robin Hale"], model: rec)
        let raw = rec.raw ?? ""
        let corpus = robin.joined(separator: "\n").lowercased()
        func invented(_ s: String) -> [String] {
            matches(#"[\"“]([^\"”\n]{1,40})[\"”]"#, in: s).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ",.!?;: ")) }
                .filter { q in q.first.map { $0.isLetter } ?? false }.filter { !corpus.contains($0.lowercased()) }
        }
        // Echo: an Avoid line sharing 5 words in a row with the prompt's own Avoid line.
        let lines = (rec.system ?? "").components(separatedBy: "\n")
        let promptWords = lines.firstIndex(of: "Avoid:").flatMap { $0 + 1 < lines.count ? words(lines[$0 + 1]) : nil } ?? []
        let fiveGrams = promptWords.count < 5 ? [] : Set(promptWords.indices.dropLast(4).map { promptWords[$0..<$0 + 5].joined(separator: " ") })
        let avoid = raw.components(separatedBy: "Avoid").dropFirst().joined().split(separator: "\n").map(String.init)
        let echoed = avoid.filter { line in let w = words(line); return w.count >= 5 && w.indices.dropLast(4).contains { fiveGrams.contains(w[$0..<$0 + 5].joined(separator: " ")) } }
        var wrong: [String] = []
        let rawInvented = invented(raw)
        if !rawInvented.isEmpty { wrong.append("quoted words not in their texts: \(rawInvented)") }
        if !echoed.isEmpty { wrong.append("Avoid echoes the prompt: \(echoed)") }
        let kept = invented(guide.components(separatedBy: "\nSamples (")[0])
        if wrong.isEmpty { passes["11 guide grounding", default: 0] += 1 }
        print(cell("11 guide grounding", 24), cell("guide", 8),
              cell(raw.components(separatedBy: "Their words").dropFirst().first?.split(separator: "\n").dropFirst().first.map(String.init) ?? "", 58),
              cell("", 6), (wrong.isEmpty ? "pass" : "FAIL: " + wrong.joined(separator: "; ")) + (kept.isEmpty ? "" : "  (after cleanup: \(kept))"))
    }
    let names = cases.map(\.name) + ["11 guide grounding"]
    print("\npasses: " + names.map { "\($0.split(separator: " ")[0]) \(passes[$0] ?? 0)/\(repeats)" }.joined(separator: ", ")
          + "   total \(passes.values.reduce(0, +))/\(names.count * repeats)")
    print(String(format: "agent runs: p50 %.0f ms, p90 %.0f ms", percentile(runMs, 0.5), percentile(runMs, 0.9)))
}

// MARK: The reference evals on the mock chats (RelayEvals, shared with relay-lab)

if only == nil || only == "core" {
    let samples = CoreEval.samples
    print("\nCore: \(samples.count) samples from the call on the mock chats, \(repeats) run\(repeats == 1 ? "" : "s") each")
    print(cell("sample", 30), cell("outcome", 8), cell("text", 56), cell("ms", 6), "verdict")
    var passes: [String: Int] = [:]
    var runMs: [Double] = []
    for run in 0..<repeats {
        let (store, picks) = try await MockChats.setUp(model: client)
        if run == 0 { print("voice picks: casual \(picks.casual?.name ?? "none"), professional \(picks.professional?.name ?? "none")") }
        var failed = Set<String>()
        for step in CoreEval.steps {
            let r = await CoreEval.run(step, store: store, model: client)
            runMs.append(r.ms)
            if !r.passed { failed.insert(r.group) }
            print(cell(r.group, 30), cell(r.outcome, 8), cell(r.text, 56), cell(String(Int(r.ms)), 6),
                  r.passed ? "pass" : "FAIL: " + r.problems.joined(separator: "; "))
        }
        for s in samples where !failed.contains(s) { passes[s, default: 0] += 1 }
    }
    print("\npasses: " + samples.map { "\($0.split(separator: " ")[0]) \(passes[$0] ?? 0)/\(repeats)" }.joined(separator: ", ")
          + "   total \(passes.values.reduce(0, +))/\(samples.count * repeats)")
    print(String(format: "agent runs: p50 %.0f ms, p90 %.0f ms", percentile(runMs, 0.5), percentile(runMs, 0.9)))
}

// Requests in a row on one phone's mock chats, sending through the Shortcut's handoff;
// then the scenario's new texts arrive and more requests follow. The sync itself (the first
// sync's cap, texts read back, later syncs) is checked in MockSyncTests.
if only == nil || only == "loop" {
    let (store, _) = try await MockChats.setUp(model: client)
    let shortcut = MockShortcut(store: store)
    var problems: [String] = []
    print("\nWhole phone: requests in a row on the mock chats (every text goes to \(MockChats.owner))")
    print(cell("you type", 44), cell("sent to chat", 18), cell("outcome", 11), cell("text", 40), cell("ms", 6), "verdict")
    for (n, (title, steps)) in [("1. the mock chats", PhoneEval.beforeNewTexts),
                                ("2. new texts arrive: 10 people text you", PhoneEval.afterNewTexts)].enumerated() {
        print(title)
        if n == 1 { try MockChats.newTextsArrive(store: store) }
        for step in steps {
            let r = await PhoneEval.run(step, group: title, store: store, model: client, shortcut: shortcut)
            totals.append(r.ms)
            outcomes[r.outcome, default: 0] += 1
            if !r.passed { problems.append("\(r.command): " + r.problems.joined(separator: "; ")) }
            print(cell(r.command, 44), cell(r.chat ?? "-", 18), cell(r.outcome, 11), cell(r.text, 40), cell(String(Int(r.ms)), 6),
                  r.passed ? "ok" : "FAIL: " + r.problems.joined(separator: "; "))
        }
    }
    print(problems.isEmpty ? "whole phone: no problems" : "whole phone problems:\n  " + problems.joined(separator: "\n  "))
}

// MARK: Summary

if totals.isEmpty { exit(0) }
print("\nSummary (\(model))")
print("runs: \(totals.count)   outcomes: \(outcomes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
print(String(format: "first model call ms: p50 %.0f  p90 %.0f", percentile(firstCalls, 0.5), percentile(firstCalls, 0.9)))
print(String(format: "end-to-end ms:       p50 %.0f  p90 %.0f", percentile(totals, 0.5), percentile(totals, 0.9)))
