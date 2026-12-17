import AppKit
import Foundation
import RelayCore
import RelayEvals

/// One request typed in the lab, and what Relay did with it.
struct Try: Identifiable {
    /// Reply to a text: someone texted first and the request answers them. Start a text: one with
    /// nothing to answer, like "tell mom I'm running late".
    enum Kind: String, CaseIterable { case reply = "Reply to a text", start = "Start a text" }

    let id = UUID()
    var kind: Kind
    /// For a reply, the text that arrived first: "Jordan Reyes: you up?".
    var arrived: String?
    var request: String
    var result: AgentResult
    var prompt: String
    var draftOpen: Bool
    /// The outbox rows of what this try sent, so Undo can take them back.
    var sentIDs: [String] = []
    var undone = false
}

/// The lab's state: one set of mock chats to type requests at, and the last eval run.
@MainActor
final class Lab: ObservableObject {
    enum Tab: String, CaseIterable { case tryIt = "Try", evals = "Evals" }
    enum Sort: String, CaseIterable { case newest = "Newest", important = "Important" }

    @Published var chats: [Conversation] = []
    @Published var sort = Sort.newest
    @Published var selected: String?
    @Published var messages: [Message] = []
    @Published var picks = ""
    @Published var busy: String?
    /// Which kind of request the Try pane takes.
    @Published var mode = Try.Kind.reply
    /// The "Start a text" request.
    @Published var request = ""
    /// The reply section: who texts, what they say, and the request that answers it.
    @Published var arriveFrom: String?
    @Published var arriveText = ""
    @Published var replyRequest = Lab.replyDefault
    static let replyDefault = "reply to that"
    /// The text that arrived last, shown on the replies after it.
    private var lastArrived: String?
    @Published var tries: [Try] = []
    @Published var tab = Tab.tryIt
    @Published var evalTitle = ""
    @Published var evalSummary = ""
    @Published var evalResults: [EvalResult] = []
    @Published var error: String?

    let modelName = ProcessInfo.processInfo.environment["RELAY_MODEL"] ?? OpenRouterClient.defaultModel
    private var client: ModelClient?
    private var recorder: PromptRecorder?
    private var store: MessageStore?
    private var shortcut: MockShortcut?

    init() {
        let env = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]
        let file = try? String(contentsOfFile: NSHomeDirectory() + "/.config/relay-openrouter-key", encoding: .utf8)
        if let key = (env ?? file)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            client = OpenRouterClient(apiKey: key, model: modelName)
            recorder = PromptRecorder(client!)
        } else {
            error = "No OpenRouter key: set OPENROUTER_API_KEY or put it in ~/.config/relay-openrouter-key."
        }
    }

    // MARK: Chats

    /// Fresh mock chats, set up as a phone after setup: voice picks, a guide for each.
    func reset() async {
        guard let client else { return }
        busy = "Setting up the mock chats and writing their voice guides…"
        defer { busy = nil }
        do {
            let (store, picks) = try await MockChats.setUp(model: client)
            self.store = store
            shortcut = MockShortcut(store: store)
            self.picks = "Voices: casual \(picks.casual?.name ?? "none") · professional \(picks.professional?.name ?? "none")"
            tries = []
            lastArrived = nil
            reload()
            select(chats.first?.id)
        } catch {
            self.error = "Couldn't set up the mock chats: \(error.localizedDescription)"
        }
    }

    func newTextsArrive() {
        guard let store else { return }
        do { try MockChats.newTextsArrive(store: store) } catch { self.error = error.localizedDescription }
        reload()
    }

    /// The chats in the list's order: newest text first, or the curated order (any chat
    /// not in it, like a new contact, goes after, newest first).
    var listed: [Conversation] {
        guard sort == .important else { return chats }
        let rank = Dictionary(MockChats.important.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        return chats.enumerated().sorted { a, b in
            (rank[a.element.name] ?? Int.max, a.offset) < (rank[b.element.name] ?? Int.max, b.offset)
        }.map(\.element)
    }

    /// A text from the chat picked in the reply section arrives now, as the Shortcut would
    /// store it after the notification. In a group it's from whoever texted there last.
    func textArrives() {
        let text = arriveText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let store, let id = arriveFrom ?? selected, let c = chats.first(where: { $0.id == id }) else { return }
        let last = ((try? store.messages(conversationID: c.id, limit: 50)) ?? []).last { !$0.isFromMe }
        let sender = c.isGroup ? (last?.senderName ?? c.participants.first?.name ?? c.name) : c.name
        let handle = c.isGroup ? last?.senderHandle : c.participants.first?.handle
        do {
            try store.importMessages([IncomingMessage(
                guid: "lab-\(UUID().uuidString)", conversationID: c.id, conversationName: c.name, isGroup: c.isGroup,
                participants: c.participants, senderName: sender, senderHandle: handle, isFromMe: false,
                text: text, date: Date())], source: "lab")
        } catch { self.error = error.localizedDescription; return }
        lastArrived = c.isGroup ? "\(sender) in \(c.name): \(text)" : "\(c.name): \(text)"
        arriveText = ""
        reload()
        select(c.id)
    }

    func why(_ c: Conversation) -> String? {
        sort == .important ? MockChats.important.first { $0.name == c.name }?.why : nil
    }

    func select(_ id: String?) {
        selected = id
        arriveFrom = id
        loadMessages()
    }

    private func reload() {
        chats = (try? store?.conversations()) ?? []
        loadMessages()
    }

    private func loadMessages() {
        guard let store, let selected else { messages = []; return }
        messages = (try? store.messages(conversationID: selected, limit: 200)) ?? []
    }

    // MARK: Trying a request

    func runReply() async {
        await run(replyRequest, kind: .reply, arrived: lastArrived)
        replyRequest = Self.replyDefault
    }

    func runStart() async {
        await run(request, kind: .start, arrived: nil)
        request = ""
    }

    private func run(_ request: String, kind: Try.Kind, arrived: String?) async {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let store, let recorder, let shortcut, busy == nil else { return }
        busy = "Running \"\(text)\"…"
        defer { busy = nil }
        recorder.clear()
        let before = outboxIDs()
        let result = await Agent(store: store, model: recorder, sender: shortcut).run(request: text)
        tries.insert(Try(kind: kind, arrived: arrived, request: text, result: result, prompt: Self.render(recorder.calls),
                         draftOpen: result.draft != nil && result.outcome == .draft, sentIDs: sentSince(before)), at: 0)
        reload()
        if let id = result.conversation?.id ?? result.draft?.conversationID { select(id) }
    }

    func send(_ t: Try) async {
        guard let store, let shortcut, let draft = t.result.draft, let i = tries.firstIndex(where: { $0.id == t.id }) else { return }
        tries[i].draftOpen = false
        let before = outboxIDs()
        let r = await Agent(store: store, model: recorder ?? client!, sender: shortcut).approve(draft)
        if r.outcome != .sent { error = r.text }
        if let i = tries.firstIndex(where: { $0.id == t.id }) { tries[i].sentIDs += sentSince(before) }
        reload()
        select(draft.conversationID)
    }

    func discard(_ t: Try) {
        if let i = tries.firstIndex(where: { $0.id == t.id }) { tries[i].draftOpen = false }
    }

    /// Takes back what a try sent: the chat is as it was before it, ready for another try.
    func undo(_ t: Try) {
        guard let store, let i = tries.firstIndex(where: { $0.id == t.id }), !tries[i].undone else { return }
        do {
            for id in tries[i].sentIDs { try store.removeSent(outboxID: id) }
            tries[i].undone = true
            tries[i].draftOpen = false
        } catch { self.error = error.localizedDescription }
        reload()
    }

    /// Undo, then the same request again: another sample of what the model writes.
    func again(_ t: Try) async {
        undo(t)
        await run(t.request, kind: t.kind, arrived: t.arrived)
    }

    /// Undo every try, newest first.
    func undoAll() {
        for t in tries where !t.undone && !t.sentIDs.isEmpty { undo(t) }
    }

    private func outboxIDs() -> Set<String> { Set(((try? store?.outbox(limit: 1000)) ?? []).map(\.id)) }

    private func sentSince(_ before: Set<String>) -> [String] {
        ((try? store?.outbox(limit: 1000)) ?? []).filter { !before.contains($0.id) && $0.status == .sent }.map(\.id)
    }

    /// Each model call's messages, as the model got them, under headings that say what each
    /// part is. The model gets the same text without the headings.
    static func render(_ calls: [[ChatMessage]]) -> String {
        calls.enumerated().map { n, messages in
            let head = calls.count > 1 ? "════ MODEL CALL \(n + 1) of \(calls.count) ════\n\n" : ""
            return head + messages.flatMap { m -> [String] in
                var body = m.content ?? ""
                if !m.toolCalls.isEmpty { body += (body.isEmpty ? "" : "\n") + m.toolCalls.map { "→ \($0.name) \($0.arguments)" }.joined(separator: "\n") }
                switch m.role {
                case .system: return systemParts(body)
                case .user: return [heading("THIS REQUEST", "built on the phone for this request: what you said, the chat, its last messages") + body]
                case .assistant: return [heading("MODEL", "what it did in the call before") + body]
                case .tool: return [heading("TOOL RESULT", "what the phone sent back") + body]
                }
            }.joined(separator: "\n\n")
        }.joined(separator: "\n\n")
    }

    private static func heading(_ title: String, _ note: String) -> String { "── \(title) · \(note) ──\n" }

    /// The rules, then each voice guide under its own heading.
    private static func systemParts(_ body: String) -> [String] {
        let marks = [("\n\nThe user's casual voice", "CASUAL VOICE GUIDE", "written once in setup from your casual pick"),
                     ("\n\nThe user's professional voice", "PROFESSIONAL VOICE GUIDE", "written once in setup from your professional pick")]
        var rest = body
        var guides: [String] = []
        for (mark, title, note) in marks.reversed() {
            if let r = rest.range(of: mark) {
                guides.insert(heading(title, note) + rest[r.lowerBound...].trimmingCharacters(in: .newlines), at: 0)
                rest = String(rest[..<r.lowerBound])
            }
        }
        return [heading("RULES", "the same on every request") + rest] + guides
    }

    // MARK: The reference evals

    func runCore() async {
        guard let client, busy == nil else { return }
        tab = .evals
        evalTitle = "Core: the samples from the call"
        evalResults = []
        evalSummary = ""
        busy = "Core: setting up fresh mock chats…"
        defer { busy = nil }
        do {
            let (store, _) = try await MockChats.setUp(model: client)
            for (n, step) in CoreEval.steps.enumerated() {
                busy = "Core: \(n + 1) of \(CoreEval.steps.count)…"
                evalResults.append(await CoreEval.run(step, store: store, model: client))
            }
            let failed = Set(evalResults.filter { !$0.passed }.map(\.group))
            let samples = CoreEval.samples
            evalSummary = "\(samples.count - samples.filter(failed.contains).count) of \(samples.count) samples pass · " + times()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func runPhone() async {
        guard let client, busy == nil else { return }
        tab = .evals
        evalTitle = "Whole phone: requests in a row"
        evalResults = []
        evalSummary = ""
        busy = "Whole phone: setting up fresh mock chats…"
        defer { busy = nil }
        do {
            let (store, _) = try await MockChats.setUp(model: client)
            let shortcut = MockShortcut(store: store)
            let all = PhoneEval.beforeNewTexts.map { ("1. the mock chats", $0) } + PhoneEval.afterNewTexts.map { ("2. after 10 people text you", $0) }
            for (n, (group, step)) in all.enumerated() {
                if n == PhoneEval.beforeNewTexts.count { try MockChats.newTextsArrive(store: store) }
                busy = "Whole phone: \(n + 1) of \(all.count)…"
                evalResults.append(await PhoneEval.run(step, group: group, store: store, model: client, shortcut: shortcut))
            }
            evalSummary = "\(evalResults.filter(\.passed).count) of \(evalResults.count) steps pass · " + times()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func times() -> String {
        let ms = evalResults.map(\.ms)
        return String(format: "p50 %.2f s, p90 %.2f s", percentile(ms, 0.5) / 1000, percentile(ms, 0.9) / 1000)
    }
}
