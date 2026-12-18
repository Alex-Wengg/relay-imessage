import Foundation

public struct AgentConfig: Sendable {
    /// Who works out which chat a request means, when the user didn't pick one. The default
    /// is `candidates`: compared on the mock chats (relay-lab --identify-eval), it was as
    /// right as `matcher` at the same speed, and the only one to place "the boys" in one call.
    public enum Identify: String, Sendable, CaseIterable {
        /// The phone's matcher decides when it's confident; the model searches otherwise.
        case matcher
        /// The model decides every time, from the matcher's top 3 with why each matched (and
        /// the group chats, when nothing matches clearly).
        case candidates
        /// The model searches from scratch with its tools.
        case search
    }
    public var maxModelCalls = 4
    public var historyCount = 15
    public var identify = Identify.candidates
    public init(maxModelCalls: Int = 4, historyCount: Int = 15, identify: Identify = .candidates) {
        self.maxModelCalls = maxModelCalls
        self.historyCount = historyCount
        self.identify = identify
    }
}

/// A message the agent wrote but didn't send, waiting for the user's OK.
public struct Draft: Equatable, Sendable {
    public var conversationID: String
    public var conversationName: String
    public var text: String
    public init(conversationID: String, conversationName: String, text: String) {
        self.conversationID = conversationID
        self.conversationName = conversationName
        self.text = text
    }
}

public struct ToolTraceEntry: Equatable, Sendable {
    public var name: String
    public var status: String
}

public struct AgentTimings: Equatable, Sendable {
    public var resolveMs = 0.0
    public var modelMs: [Double] = []
    public var sendMs: Double?
    public var totalMs = 0.0
}

/// Reply: answers a text that came in. Start: a new text with nothing to answer.
/// Question: asks about a chat and sends nothing.
public enum RequestKind: String, Sendable { case reply, start, question }

public struct AgentResult: Sendable {
    public enum Outcome: String, Sendable {
        /// The message was sent.
        case sent
        /// A message was written and is waiting for approval.
        case draft
        /// The model answered in text, e.g. a clarifying question.
        case reply
        case failed
    }

    public var outcome: Outcome
    /// What the UI shows.
    public var text: String
    /// The message text that was sent or drafted.
    public var message: String?
    public var draft: Draft?
    public var conversation: Conversation?
    public var messageGUID: String?
    public var trace: [ToolTraceEntry] = []
    public var timings = AgentTimings()
    public var usage = TokenUsage()
    public var modelCalls = 0
    /// Whether the conversation was resolved on the device with confidence.
    public var resolvedConfidently = false
    /// How Relay read the request.
    public var kind = RequestKind.start
    public var error: String?
}

/// The harness. One request in, a fresh context every time: resolve the conversation on
/// the device, give the model that chat's recent messages and the user's style, and let
/// it call `send_message`. The usual case is one model call and one send.
public final class Agent {
    public let store: MessageStore
    public let model: ModelClient
    public let tools: ToolExecutor
    public var config: AgentConfig
    public var now: () -> Date

    public init(store: MessageStore, model: ModelClient, sender: MessageSender,
                config: AgentConfig = AgentConfig(), now: @escaping () -> Date = Date.init) {
        self.store = store
        self.model = model
        self.config = config
        self.now = now
        self.tools = ToolExecutor(store: store, sender: sender, now: now)
    }

    public static let systemPrompt = """
    You send iMessages for the user, writing as the user, and answer their questions about their chats. \
    Each request is one short spoken command or question.

    Rules:
    - Write the message in the user's own voice to this person or group. Match their own texts in this \
    chat exactly: casing, punctuation, spelling variants, emoji habits and length.
    - Copy the user's habits (casing, punctuation, shorthand) but never their typos: spell every word \
    correctly. Use only words and phrases the user's own texts show; add no stock phrases of your own.
    - The request is dictated speech, transcribed: its casing, punctuation and wording are not how \
    the user texts. Take only its meaning; take the style from the user's texts in this chat. \
    Users write differently to different people, so this chat's own texts outrank everything else.
    - Never mention being an AI or an assistant, and never refer to "the user".
    - In the request, "I", "me" and "my" are the user, who is sending this text. When the request passes \
    something on ("tell her I said…", "let him know I…"), the user is saying it: write it as their own \
    words to this person, never as a report about the user, the recipient or anyone else: "tell her I said \
    congrats" sends "congrats!", not "she said congrats".
    - Don't invent facts, times, places or promises beyond the request and the chat.
    - For a group chat, write to the group.
    - Send one message.
    - "Reply to X" with no content means: answer their latest message the way the user would.
    - When the conversation is clear, call send_message right away with the final text. No preamble.
    - If you can't tell who it's for, or what to say, ask the user one short question as plain text \
    instead of calling a tool.
    - A question about a chat (what someone said, whether they replied, when something is) is answered \
    to the user in one or two short plain sentences, never sent to anyone. Use read_conversation if the \
    messages shown aren't enough.

    \(Register.definitions)
    Decide from the chat which kind it is (who they are to the user, how the two of them write there) and \
    write in that voice only: no words, spellings or shorthand from the other voice. If the user hasn't texted \
    in the chat yet and the other person's texts don't make it clearly casual, use the professional voice. Relay \
    sends one text per request.
    """

    /// Which chat a request is for, found on the device with no model call.
    struct Routing {
        var resolution: Resolver.Resolution
        var latest = false
        var picked: String?
        var guessed = false
    }

    func route(_ request: String) -> Routing {
        let conversations = (try? store.conversations(limit: 1000)) ?? []
        let aliases = (try? store.aliases()) ?? [:]
        let resolver = Resolver(conversations: conversations, aliases: aliases)
        var resolution = resolver.resolve(request)
        // "Reply to that", "let them know…": no name, so the text that came in last, the
        // notification the user just saw. It's sent like any text to a named chat.
        var latest = false
        if !resolution.confident, Resolver.pointsAtLatest(request),
           let newest = (try? store.latestIncoming(limit: 1))?.first,
           let conv = try? store.conversation(id: newest.conversationID) {
            resolution = Resolver.Resolution(candidates: [Resolver.Candidate(conversation: conv, score: Resolver.confidentScore,
                                                                             reasons: ["newest text to you"])], confident: true)
            latest = true
        }
        // Two people with one name ("reply to sam"): pick, don't ask. A reply or a question
        // goes to the one who texted last, the notification the user just saw. A new text
        // goes to the one they text most.
        var picked: String?
        var guessed = false
        let same = resolver.samePerson(resolution, request: request)
        if !same.isEmpty {
            let replying = Resolver.kind(request) != .start
            let pick = replying ? newestToUser(same) : textedMost(same)
            let who = Resolver.recipientWord(Resolver.tokens(request)) ?? ""
            picked = "\(same.count) chats are with someone called \"\(who)\": this is the one "
                + (replying ? "who texted the user last." : "the user texts most.")
            guessed = !replying
            resolution = Resolver.Resolution(candidates: [Resolver.Candidate(conversation: pick, score: Resolver.confidentScore,
                                                                             reasons: [replying ? "texted you last" : "you text most"])],
                                             confident: true)
        }
        return Routing(resolution: resolution, latest: latest, picked: picked, guessed: guessed)
    }

    /// `chat`, when given, is the chat the request is for (one the user has open), and
    /// no chat is looked up from the words.
    public func run(request: String, to chat: Conversation? = nil) async -> AgentResult {
        let start = Date()
        var result = AgentResult(outcome: .failed, text: "")

        // 1. Resolve the conversation on the device.
        let identify = chat == nil ? config.identify : .matcher
        let routing = chat.map { c in
            Routing(resolution: Resolver.Resolution(candidates: [Resolver.Candidate(conversation: c, score: Resolver.confidentScore,
                                                                                    reasons: ["the chat the user has open"])],
                                                    confident: true))
        } ?? (identify == .search ? Routing(resolution: Resolver.Resolution(candidates: [], confident: false)) : route(request))
        let resolution = routing.resolution, latest = routing.latest, picked = routing.picked, guessed = routing.guessed
        result.timings.resolveMs = Date().timeIntervalSince(start) * 1000
        let kind = Resolver.kind(request)
        result.kind = kind
        if identify == .matcher {
            result.resolvedConfidently = resolution.confident && !guessed
            result.conversation = resolution.confident ? resolution.top?.conversation : nil
        }

        // 2. One fresh prompt with everything the model needs: the chat's own texts carry the voice.
        let userPrompt: String
        switch identify {
        case .matcher: userPrompt = prompt(request: request, resolution: resolution, kind: kind, latest: latest, picked: picked)
        case .candidates: userPrompt = candidatesPrompt(request: request, routing: routing, kind: kind)
        case .search: userPrompt = searchPrompt(request: request, kind: kind)
        }
        var messages: [ChatMessage] = [.system(Self.systemPrompt), .user(userPrompt)]

        // 3. At most a few model calls; usually one. The last one can only send or ask: no more
        // searching or reading, so a request it can't place ends in a question, not an error.
        for call in 0..<config.maxModelCalls {
            let last = call > 0 && call == config.maxModelCalls - 1
            if last { messages.append(.user(Self.lastStep)) }
            let response: ModelResponse
            do {
                response = try await model.complete(messages: messages, tools: last ? RelayTools.sendOnly : RelayTools.schemas)
            } catch {
                result.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                result.text = "Couldn't reach the model: \(result.error!)"
                return finish(result, start)
            }
            result.modelCalls += 1
            result.timings.modelMs.append(response.latencyMs)
            result.usage = result.usage + response.usage

            guard !response.toolCalls.isEmpty else {
                result.outcome = .reply
                result.text = response.text ?? "I'm not sure what to send. Who is it for?"
                return finish(result, start)
            }
            messages.append(.assistant(response.text, toolCalls: response.toolCalls))
            for call in response.toolCalls {
                if call.name == RelayTools.sendMessage, kind == .question {
                    // A question never sends a text: the model gets one more try to answer it.
                    result.trace.append(ToolTraceEntry(name: call.name, status: "held: question"))
                    messages.append(.tool(id: call.id, content: ToolExecutor.encode([
                        "error": "nothing was sent: the request is a question about the chats, not a request to text anyone",
                        "hint": "answer the question to the user in one or two short sentences, as plain text"])))
                } else if call.name == RelayTools.sendMessage {
                    if let done = await handleSend(call, request: request, result: &result, messages: &messages) {
                        return finish(done, start)
                    }
                } else {
                    let outcome = await tools.execute(name: call.name, arguments: call.arguments)
                    result.trace.append(ToolTraceEntry(name: call.name, status: outcome.status))
                    messages.append(.tool(id: call.id, content: outcome.json))
                }
            }
        }
        result.error = "no message after \(config.maxModelCalls) model calls"
        result.text = "I couldn't finish that. Try naming the person or group."
        return finish(result, start)
    }

    /// Sends a draft the user approved.
    public func approve(_ draft: Draft) async -> AgentResult {
        let start = Date()
        var result = AgentResult(outcome: .failed, text: "")
        result.conversation = try? store.conversation(id: draft.conversationID)
        let sendStart = Date()
        let outcome = await tools.sendMessage(conversationID: draft.conversationID, text: draft.text)
        result.timings.sendMs = Date().timeIntervalSince(sendStart) * 1000
        result.trace.append(ToolTraceEntry(name: RelayTools.sendMessage, status: outcome.status))
        apply(outcome, name: draft.conversationName, to: &result)
        return finish(result, start)
    }

    /// Returns a finished result when the run should stop here, or nil to give the
    /// model the tool result and continue.
    private func handleSend(_ call: ToolCall, request: String, result: inout AgentResult,
                            messages: inout [ChatMessage]) async -> AgentResult? {
        let args = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
        let convID = (args["conversation_id"] as? String) ?? ""
        let text = ((args["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let target = convID.nonEmpty.flatMap { try? store.conversation(id: $0) }

        if let target, !text.isEmpty {
            // Checked in code, not left to the model: a person who is only in a group chat.
            let members = Resolver.membersNamedWithoutGroup(request, in: target, aliases: (try? store.aliases()) ?? [:])
            if !members.isEmpty {
                var r = result
                r.trace.append(ToolTraceEntry(name: RelayTools.sendMessage, status: "held: group"))
                r.outcome = .reply
                r.conversation = target
                r.draft = Draft(conversationID: target.id, conversationName: target.name, text: text)
                r.text = "\(members.joined(separator: " and ")) is only in your \(target.name) group here, not a 1:1 chat. Send it to \(target.name)?"
                return r
            }
            // Every text sends; drafts for the user to check are a later step.
        }
        let sendStart = Date()
        let outcome = await tools.execute(name: call.name, arguments: call.arguments)
        result.timings.sendMs = Date().timeIntervalSince(sendStart) * 1000
        result.trace.append(ToolTraceEntry(name: call.name, status: outcome.status))
        if outcome.isError && outcome.recoverable {
            messages.append(.tool(id: call.id, content: outcome.json))
            return nil
        }
        var r = result
        apply(outcome, name: target?.name ?? "", to: &r)
        return r
    }

    private func apply(_ outcome: ToolOutcome, name: String, to result: inout AgentResult) {
        if outcome.status == "sent" {
            result.outcome = .sent
            result.message = outcome.sentText
            result.messageGUID = outcome.messageGUID
            // The chat the text went to, which isn't always the one open: "tell chris…" with
            // Jordan's chat open goes to Chris.
            if let id = outcome.conversationID, let sentTo = try? store.conversation(id: id) {
                result.conversation = sentTo
            }
            result.text = "Sent to \(result.conversation?.name ?? name): \(outcome.sentText ?? "")"
        } else {
            result.outcome = .failed
            let json = (try? JSONSerialization.jsonObject(with: Data(outcome.json.utf8))) as? [String: Any]
            result.error = (json?["error"] as? String) ?? "send failed"
            result.text = "Not sent: \(result.error!)"
        }
    }

    private func finish(_ result: AgentResult, _ start: Date) -> AgentResult {
        var r = result
        r.timings.totalMs = Date().timeIntervalSince(start) * 1000
        return r
    }

    // MARK: Prompt

    func prompt(request: String, resolution: Resolver.Resolution, kind: RequestKind = .start,
                latest: Bool = false, picked: String? = nil) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM d, h:mm a"
        var out = "Request: \"\(request)\"\nNow: \(f.string(from: now()))\n\n"

        if resolution.confident, let top = resolution.top?.conversation {
            let history = (try? store.messages(conversationID: top.id, limit: config.historyCount)) ?? []
            out += "Conversation (matched on this phone): id \"\(top.id)\"; \(describe(top))\n"
            if latest {
                out += "The request names no one, so this is the chat with the newest text to the user, the one they just saw: \"that\", \"them\", \"this guy\" and the like mean this chat.\n"
            }
            if let picked { out += picked + "\n" }
            out += "Recent messages, oldest first:\n"
            out += history.isEmpty ? "(none stored)\n" : history.map(line).joined(separator: "\n") + "\n"
            out += "\n" + mode(kind, history: history)
            out += kind == .question
                ? "\nThe request is a question about this chat: answer it in one or two short sentences, as plain text. Don't send anything."
                : "\nCall send_message with conversation_id \"\(top.id)\" and the exact text to send."
        } else {
            if resolution.candidates.isEmpty {
                out += "No conversation matched on this phone. Use search_conversations, or ask who it's for.\n"
            } else {
                out += "Possible conversations (matched on this phone, no single clear match):\n"
                for (i, c) in resolution.candidates.prefix(3).enumerated() {
                    out += "\(i + 1). id \"\(c.conversation.id)\"; \(describe(c.conversation)); matched: \(c.reason)\n"
                    let recent = (try? store.messages(conversationID: c.conversation.id, limit: 3)) ?? []
                    out += recent.map { "   " + line($0) }.joined(separator: "\n") + (recent.isEmpty ? "" : "\n")
                }
                out += "If one clearly fits the request, use it (read_conversation first if you need more context). Otherwise ask the user one short question.\n"
            }
        }
        return out
    }

    /// For `.candidates`: the matcher's best 3, each with why it matched, the first with its
    /// recent messages. The model decides which one the request means, or searches.
    func candidatesPrompt(request: String, routing: Routing, kind: RequestKind) -> String {
        var out = header(request)
        var list: [Resolver.Candidate] = []
        if routing.resolution.confident, let top = routing.resolution.top { list.append(top) }
        let resolver = Resolver(conversations: (try? store.conversations(limit: 1000)) ?? [], aliases: (try? store.aliases()) ?? [:])
        for c in resolver.resolve(request, limit: 5).candidates where !list.contains(where: { $0.conversation.id == c.conversation.id }) {
            list.append(c)
        }
        list = Array(list.prefix(3))
        // No clear match: the request may describe a group the way friends do ("the boys"),
        // which no name says. People have few groups: show them all, for the model to judge.
        let groups = routing.resolution.confident ? [] : ((try? store.conversations(limit: 1000)) ?? [])
            .filter { g in g.isGroup && !list.contains { $0.conversation.id == g.id } }.prefix(8)
        if !groups.isEmpty {
            out += "The user's group chats:\n"
            for g in groups {
                out += "- id \"\(g.id)\"; \(describe(g))\n"
                let recent = (try? store.messages(conversationID: g.id, limit: 3)) ?? []
                out += recent.map { "   " + line($0) }.joined(separator: "\n") + (recent.isEmpty ? "" : "\n")
            }
            out += "\n"
        }
        if list.isEmpty {
            out += groups.isEmpty
                ? "No conversation matched on this phone by name. Use search_conversations (it also searches the messages' words), or ask who it's for.\n"
                : "No conversation matched on this phone by name. If the request means one of the group chats above, use it. Otherwise use search_conversations (it also searches the messages' words), or ask who it's for.\n"
        } else {
            out += "Conversations that may be the one, matched on this phone by name, nickname, relationship, group or typo, best first:\n"
            for (i, c) in list.enumerated() {
                out += "\(i + 1). id \"\(c.conversation.id)\"; \(describe(c.conversation)); matched: \(c.reason)\n"
                let n = i == 0 ? config.historyCount : 3
                let recent = (try? store.messages(conversationID: c.conversation.id, limit: n)) ?? []
                out += i == 0 ? "   Recent messages, oldest first:\n" : "   Latest messages:\n"
                out += recent.isEmpty ? "   (none stored)\n" : recent.map { "   " + line($0) }.joined(separator: "\n") + "\n"
            }
            if routing.latest {
                out += "The request names no one, so 1 is the chat with the newest text to the user, the one they just saw.\n"
            }
            if let picked = routing.picked { out += "About 1: " + picked + "\n" }
            out += "\nDecide which conversation the request means: the order above is the phone's guess, not a decision. "
                + "If one fits, use it (read_conversation first if you need more of its messages). If none fits, call "
                + "search_conversations. If you can't tell which one the user means, ask one short question.\n"
            if kind == .reply, let top = list.first,
               let theirs = ((try? store.messages(conversationID: top.conversation.id, limit: config.historyCount)) ?? []).last(where: { !$0.isFromMe }) {
                out += "If it's 1, the text to answer is their newest there: \(line(theirs))\n"
            }
        }
        out += "\n" + generic(kind)
        return out
    }

    /// For `.search`: only the request; the model finds the chat with its tools.
    static let lastStep = """
    Last step: no more searching or reading. If you know which chat the user means, send the text now with \
    send_message. Otherwise ask the user one short question, naming the chats it could be.
    """

    func searchPrompt(request: String, kind: RequestKind) -> String {
        var out = header(request)
        if let newest = (try? store.latestIncoming(limit: 1))?.first, let c = try? store.conversation(id: newest.conversationID) {
            out += "The newest text to the user came in: id \"\(c.id)\" (\(c.name)).\n"
        }
        out += "Find the conversation the request means with search_conversations (names, nicknames, relationships, "
            + "groups, words in the messages). Read it with read_conversation before writing, so the text fits how the "
            + "user writes there. If you can't tell which one the user means, ask one short question.\n\n"
        out += generic(kind)
        return out
    }

    private func header(_ request: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM d, h:mm a"
        return "Request: \"\(request)\"\nNow: \(f.string(from: now()))\n\n"
    }

    /// What to do once the chat is known, for prompts where the model picks it.
    private func generic(_ kind: RequestKind) -> String {
        switch kind {
        case .question:
            return "The request is a question about a chat: answer it in one or two short sentences, as plain text. Don't send anything."
        case .start:
            return "This is a new text the user is starting, not a reply: send what the request says. Don't answer older texts in the chat unless the request asks to. Call send_message with the chat's id and the exact text."
        case .reply:
            return "This is a reply: answer their newest text in that chat. Call send_message with the chat's id and the exact text."
        }
    }

    /// The chat with the newest text to the user.
    private func newestToUser(_ chats: [Conversation]) -> Conversation {
        let ids = ((try? store.latestIncoming(limit: 1000)) ?? []).map(\.conversationID)
        return ids.lazy.compactMap { id in chats.first { $0.id == id } }.first ?? chats[0]
    }

    /// The chat with the most of the user's texts; on a tie, the one active last.
    private func textedMost(_ chats: [Conversation]) -> Conversation {
        let ranked = chats.map { c -> (Conversation, Int, Date) in
            let ms = (try? store.messages(conversationID: c.id, limit: 200)) ?? []
            return (c, ms.filter(\.isFromMe).count, ms.map(\.date).max() ?? .distantPast)
        }
        return ranked.max { ($0.1, $0.2) < ($1.1, $1.2) }!.0
    }

    private func describe(_ c: Conversation) -> String {
        let people = c.participants.map(\.label).joined(separator: ", ")
        if c.isGroup { return "group chat \"\(c.name)\" with \(people.isEmpty ? "several people" : people)" }
        return "1:1 with \(c.name)" + (people.isEmpty || people == c.name ? "" : " (\(people))")
    }

    /// What kind of request this is, said plainly. A reply names the text it answers:
    /// their newest. (A line asking first when the user had texted since was tried: the
    /// model asked or re-answered at random either way, so it's left out.)
    private func mode(_ kind: RequestKind, history: [Message]) -> String {
        switch kind {
        case .question:
            return ""
        case .start:
            return "This is a new text the user is starting, not a reply: send what the request says. Don't answer older texts in the chat unless the request asks to.\n"
        case .reply:
            guard let theirs = history.last(where: { !$0.isFromMe }) else {
                return "This is a reply, but there's no text from them here to answer: if the request gives no content, ask the user what to say.\n"
            }
            return "This is a reply to their newest text: \(line(theirs))\n"
        }
    }

    private func line(_ m: Message) -> String {
        "[\(RelativeTime.describe(m.date, now: now()))] \(m.senderLabel): \(m.text)"
    }
}
