import AppKit
import Foundation
import RelayCore
import RelayMock

/// One request typed in the lab, and what Relay did with it.
struct Try: Identifiable {
    /// Reply to a text: someone texted first and the request answers them. Start a text: one with
    /// nothing to answer, like "tell mom I'm running late".
    enum Kind: String, CaseIterable { case reply = "Reply to a text", start = "Start a text" }

    let id = UUID()
    var kind: Kind
    /// The chat it was for: the one selected in the list.
    var to: String?
    var request: String
    var result: AgentResult
    var prompt: String
    var draftOpen: Bool
    /// The outbox rows of what this try sent, so Undo can take them back.
    var sentIDs: [String] = []
    var undone = false
}

/// The lab's state: one set of mock chats to type requests at.
@MainActor
final class Lab: ObservableObject {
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
    /// The "Reply to a text" request.
    @Published var replyRequest = Lab.replyDefault
    static let replyDefault = "reply"
    @Published var tries: [Try] = []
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
            let (store, picks) = try await MockChats.setUp(model: client, guides: ProcessInfo.processInfo.environment["RELAY_GUIDES"] != "off")
            self.store = store
            shortcut = MockShortcut(store: store)
            self.picks = "Voices: casual \(picks.casual?.name ?? "none") · professional \(picks.professional?.name ?? "none")"
            tries = []
            reload()
            select(chats.first?.id)
        } catch {
            self.error = "Couldn't set up the mock chats: \(error.localizedDescription)"
        }
    }

    /// The chats in the list's order: newest text first, or the curated order (any chat
    /// not in it, like a new contact, goes after, newest first).
    var listed: [Conversation] {
        guard sort == .important else { return chats }
        let rank = Dictionary(MockChats.important.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return chats.enumerated().sorted { a, b in
            (rank[a.element.name] ?? Int.max, a.offset) < (rank[b.element.name] ?? Int.max, b.offset)
        }.map(\.element)
    }


    func select(_ id: String?) {
        selected = id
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

    /// The chat selected in the list: every request goes to it.
    var selectedChat: Conversation? { chats.first { $0.id == selected } }

    /// The selected chat, when it already has a reply: the user's text is its newest. One
    /// reply per text; Undo, or a new text from them, opens it again.
    var alreadyReplied: Conversation? {
        guard let store, let c = selectedChat,
              (try? store.messages(conversationID: c.id, limit: 1))?.last?.isFromMe == true else { return nil }
        return c
    }

    func runReply() async {
        guard alreadyReplied == nil else { return }
        await run(replyRequest, kind: .reply, to: selected)
    }

    func runStart() async {
        await run(request, kind: .start, to: selected)
        request = ""
    }

    private func run(_ request: String, kind: Try.Kind, to: String?) async {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, busy == nil else { return }
        busy = "Running \"\(text)\"…"
        defer { busy = nil }
        await attempt(text, kind: kind, to: to)
    }

    /// The list for the mode: unread chats (their text is the newest) to reply to, or every
    /// chat to start a text in.
    var shown: [Conversation] { mode == .reply ? waiting : listed }

    /// After a mode switch, a selection the new list doesn't show moves to its first chat.
    func keepSelectionShown() {
        if !shown.contains(where: { $0.id == selected }) { select(shown.first?.id) }
    }

    /// The chats whose newest text is from them: unread, and what "Reply to all" answers.
    var waiting: [Conversation] {
        listed.filter { (try? store?.messages(conversationID: $0.id, limit: 1))??.last?.isFromMe == false }
    }

    /// "reply" in every chat waiting on you, one after another, top of the list first.
    func replyAll() async {
        guard busy == nil else { return }
        let chats = waiting
        defer { busy = nil }
        for (i, c) in chats.enumerated() {
            busy = "Replying \(i + 1) of \(chats.count): \(c.name)…"
            await attempt(Self.replyDefault, kind: .reply, to: c.id)
        }
    }

    private func attempt(_ text: String, kind: Try.Kind, to: String?) async {
        guard let store, let recorder, let shortcut else { return }
        recorder.clear()
        let before = outboxIDs()
        let result = await Agent(store: store, model: recorder, sender: shortcut).run(request: text, to: chats.first { $0.id == to })
        tries.insert(Try(kind: kind, to: to, request: text, result: result, prompt: Self.render(recorder.calls),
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
        await run(t.request, kind: t.kind, to: t.to)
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
}
