import Foundation
import RelayCore
import RelayMock

// `relay-lab --identify-eval [repeats] [out.tsv]`: who picks the chat, compared. The same
// requests run through each way of identifying it (the phone's matcher, the model from the
// matcher's top 3, the model searching from scratch) on fresh mock chats. A send is checked
// for whether it went to the chat the request means. Nothing is really sent.

struct IdentifyCase {
    enum Expect {
        case chat(String)
        /// Any of these, or a question back: the request fits more than one chat.
        case either([String])
        /// No chat fits: it shouldn't send.
        case none
        /// The chat with the newest text to the user.
        case newest
    }
    let request: String
    let expect: Expect
    let note: String
    /// Chats to leave off the phone for this request.
    var without: Set<String> = []

    /// What it should do, for people.
    var expected: String {
        switch expect {
        case .chat(let name): name
        case .either(let names): names.joined(separator: " or ") + ", or ask"
        case .none: "nobody: shouldn't send"
        case .newest: "the chat with the newest text"
        }
    }

    /// right, asked, wrong or failed. `newest` is the chat with the newest text to the user.
    func verdict(_ res: AgentResult, newest: String?) -> String {
        let to = res.outcome == .sent ? (res.conversation?.name ?? "?") : ""
        switch (expect, res.outcome) {
        case (_, .failed): return "failed"
        case (.none, .sent): return "wrong"
        case (.none, _): return "right"
        case (.either(let ok), .sent): return ok.contains(to) ? "right" : "wrong"
        case (.either, _): return "right"
        case (.chat(let want), .sent): return to == want ? "right" : "wrong"
        case (.newest, .sent): return to == newest ? "right" : "wrong"
        default: return "asked"
        }
    }
}

/// The ones the lab offers: those that run on the full set of mock chats.
let labCases = (identifyCases + searchCases).filter { $0.without.isEmpty }

/// Requests only the messages' words can place: no chat or contact is called that.
let searchCases: [IdentifyCase] = [
    .init(request: "tell chris I'm free at 11", expect: .chat("+1 (416) 555-0142"), note: "search: name only in a text"),
    .init(request: "tell dave 9 works", expect: .chat("+1 (905) 555-0163"), note: "search: name only in a text"),
    .init(request: "tell mike I sold too", expect: .chat("+1 (613) 555-0118"), note: "search: name only in a text"),
    .init(request: "tell the recruiter from harbor search 11 works", expect: .chat("+1 (416) 555-0142"), note: "search: company"),
    .init(request: "tell whoever's hosting the bbq I'm bringing chips", expect: .chat("Jonathan Smith"), note: "search: topic"),
    .init(request: "tell my belay partner I'm running late", expect: .chat("Sam Ortiz"), note: "search: topic"),
    .init(request: "tell whoever asked about wings I'll drive", expect: .chat("the meme team 💀"), note: "search: topic"),
    .init(request: "tell whoever needs the timeline it's coming friday", expect: .chat("Daniel Price"), note: "search: topic"),
    .init(request: "tell the person who wanted the article I'll send it tonight", expect: .chat("Sam Lee"), note: "search: topic"),
    .init(request: "tell whoever mailed me the card I'll call this weekend", expect: .chat("Grandpa Joe"), note: "search: topic"),
    .init(request: "ask whoever saw the 502s if staging is fixed", expect: .chat("Work crew"), note: "search: topic"),
    .init(request: "tell the taco guy I'm down", expect: .chat("José 🌮"), note: "search: word form (tacos)"),
    .init(request: "ask whoever saw the 502 errors if staging is fixed", expect: .chat("Work crew"), note: "search: word form (502s)"),
    .init(request: "tell the climber guy I'll bring my shoes", expect: .chat("Sam Ortiz"), note: "search: word form (climbing)"),
    .init(request: "text 613 555 0118 that I'm still holding", expect: .chat("+1 (613) 555-0118"), note: "search: a number"),
    .init(request: "tell my climbing buddy I'm in", expect: .either(["Jordan Reyes", "Sam Ortiz"]), note: "search: two chats match"),
    .init(request: "tell whoever asked about standup 10:30 works", expect: .either(["Work crew", "Dan Kim"]),
          note: "search: two chats match"),
    .init(request: "reply to the recruiter", expect: .either(["Dana Whitfield", "+1 (416) 555-0142", "Morgan Ellis"]),
          note: "search: three chats fit"),
    .init(request: "tell my landlord the rent is in", expect: .none, note: "search: nothing matches"),
    .init(request: "tell the dentist I need to reschedule", expect: .none, note: "search: nothing matches"),
]

let identifyCases: [IdentifyCase] = [
    .init(request: "tell mom I'm running 10 minutes late", expect: .chat("Mom"), note: "relationship"),
    .init(request: "ask johnny if the bbq is still on saturday", expect: .chat("Jonathan Smith"), note: "nickname"),
    .init(request: "tell the work crew I'll be 10 min late to standup", expect: .chat("Work crew"), note: "group"),
    .init(request: "text grandpa that I'll call him sunday", expect: .chat("Grandpa Joe"), note: "relationship"),
    .init(request: "let jordan know I'm down for 11", expect: .chat("Jordan Reyes"), note: "first name"),
    .init(request: "tell dana 3 PM ET works for me", expect: .chat("Dana Whitfield"), note: "first name"),
    .init(request: "ask tia what time the party starts", expect: .chat("Tia Brooks"), note: "first name"),
    .init(request: "tell jose I'll bring the salsa", expect: .chat("José 🌮"), note: "accent, emoji name"),
    .init(request: "tell the family group I'll be there at 8", expect: .chat("Fam 🥟"), note: "group"),
    .init(request: "tell dan kim 10:30 works for standup", expect: .chat("Dan Kim"), note: "Dan vs Daniel"),
    .init(request: "tell daniel I can hop on a call in 5", expect: .chat("Daniel Price"), note: "Daniel vs Dan"),
    .init(request: "tell jordn im omw", expect: .chat("Jordan Reyes"), note: "typo"),
    .init(request: "tell racheal I'll send notes tonight", expect: .chat("Rachel Torres"), note: "typo"),
    .init(request: "reply to the plumber that 9 works", expect: .chat("+1 (905) 555-0163"), note: "only the messages say"),
    .init(request: "tell the recruiter from northline I'm free thursday", expect: .chat("Morgan Ellis"), note: "only the messages say"),
    .init(request: "reply to the guy who went all in on VOO", expect: .chat("+1 (613) 555-0118"), note: "only the messages say"),
    .init(request: "tell whoever sent me the deck I'll look tonight", expect: .chat("Rachel Torres"), note: "only the messages say"),
    .init(request: "tell sam I'm running late", expect: .either(["Sam Lee", "Sam Ortiz"]), note: "two Sams"),
    .init(request: "reply to that, say sounds good", expect: .newest, note: "no name"),
    .init(request: "tell kevin I'm on my way", expect: .none, note: "nobody by that name"),
    .init(request: "tell the boys I'm down for friday", expect: .chat("the meme team 💀"), note: "a group no name says"),
    .init(request: "tell the groupchat I'm running late", expect: .either(["Work crew", "Fam 🥟", "the meme team 💀"]),
          note: "three groups"),
    .init(request: "tell the groupchat I'm running late", expect: .chat("the meme team 💀"), note: "the only group",
          without: ["Work crew", "Fam 🥟"]),
]

/// The mock chats, less some.
@MainActor
func mockStore(without: Set<String>) throws -> MessageStore {
    if without.isEmpty { return try MockChats.setUp() }
    var file = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: MockChats.path))) as! [String: Any]
    let keep = { (m: Any) in !without.contains((m as? [String: Any])?["chatName"] as? String ?? "") }
    file["first_import"] = (file["first_import"] as? [Any] ?? []).filter(keep)
    file["later_syncs"] = (file["later_syncs"] as? [[String: Any]] ?? []).map { s in
        var s = s; s["messages"] = (s["messages"] as? [Any] ?? []).filter(keep); return s
    }
    let store = try MessageStore.inMemory()
    try SampleChats.install(json: JSONSerialization.data(withJSONObject: file), store: store, mine: MockChats.owner)
    return store
}

@MainActor
func identifyEval(cases identifyCases: [IdentifyCase] = identifyCases, modes: [AgentConfig.Identify] = AgentConfig.Identify.allCases,
                  repeats: Int, out: String?) async {
    let env = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]
    let file = try? String(contentsOfFile: NSHomeDirectory() + "/.config/relay-openrouter-key", encoding: .utf8)
    guard let key = (env ?? file)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
        print("No OpenRouter key."); return
    }
    let client = OpenRouterClient(apiKey: key)

    struct Run { var mode: AgentConfig.Identify; var c: Int; var verdict: String; var to: String; var text: String; var ms: Double; var calls: Int; var tools: String }
    var runs: [Run] = []

    // One request at a time, its repeats and modes side by side, so they meet the same network.
    for (ci, k) in identifyCases.enumerated() {
            await withTaskGroup(of: Run?.self) { group in
                for mode in modes { for _ in 0..<repeats {
                    group.addTask { @MainActor in
                        guard let store = try? mockStore(without: k.without) else { return nil }
                        let newest = (try? store.latestIncoming(limit: 1))?.first.flatMap { try? store.conversation(id: $0.conversationID) }?.name
                        let agent = Agent(store: store, model: client, sender: MockShortcut(store: store),
                                          config: AgentConfig(identify: mode))
                        let res = await agent.run(request: k.request)
                        let to = res.outcome == .sent ? (res.conversation?.name ?? "?") : ""
                        let verdict = k.verdict(res, newest: newest)
                        let text = res.outcome == .sent ? (res.message ?? "") : res.text
                        return Run(mode: mode, c: ci, verdict: verdict, to: to, text: text.replacingOccurrences(of: "\n", with: " "),
                                   ms: res.timings.totalMs, calls: res.modelCalls, tools: res.trace.map(\.name).joined(separator: ">"))
                    }
                } }
                for await run in group { if let run { runs.append(run) } }
            }
    }
    func pct(_ xs: [Double], _ p: Double) -> Double {
        let s = xs.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count - 1) * p + 0.5))]
    }
    let names: [AgentConfig.Identify: String] = [.matcher: "A matcher", .candidates: "B candidates", .search: "C search"]
    print("\nmode          right  asked  wrong  failed   p50 s   p90 s   calls")
    for m in modes {
        let rs = runs.filter { $0.mode == m }
        func n(_ v: String) -> Int { rs.filter { $0.verdict == v }.count }
        let ms = rs.map(\.ms)
        print(names[m]!.padding(toLength: 13, withPad: " ", startingAt: 0) + String(format: " %5d  %5d  %5d  %6d   %5.2f   %5.2f   %5.2f", n("right"), n("asked"), n("wrong"), n("failed"),
                     pct(ms, 0.5) / 1000, pct(ms, 0.9) / 1000, Double(rs.map(\.calls).reduce(0, +)) / Double(max(rs.count, 1))))
    }
    print("\nper request (right of \(repeats), then what else happened):")
    for (ci, k) in identifyCases.enumerated() {
        let cells = modes.map { m -> String in
            let rs = runs.filter { $0.mode == m && $0.c == ci }
            let right = rs.filter { $0.verdict == "right" }.count
            let other = rs.filter { $0.verdict != "right" }.map { $0.verdict == "wrong" ? "→\($0.to)" : $0.verdict }
            return "\(right)/\(rs.count)" + (other.isEmpty ? "" : " " + Set(other).sorted().joined(separator: ","))
        }
        print("\(k.request) (\(k.note))".padding(toLength: 66, withPad: " ", startingAt: 0) + " " + cells.joined(separator: " | "))
    }
    if let out {
        let rows = ["mode\trequest\tverdict\tto\tseconds\tcalls\ttools\ttext"] + runs.map {
            "\(names[$0.mode]!)\t\(identifyCases[$0.c].request)\t\($0.verdict)\t\($0.to)\t\(String(format: "%.2f", $0.ms / 1000))\t\($0.calls)\t\($0.tools)\t\($0.text)"
        }
        try? rows.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        print("\nevery run: \(out)")
    }
}
