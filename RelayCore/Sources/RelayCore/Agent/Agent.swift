import Foundation

public struct AgentConfig: Sendable {
    /// Send without asking when the text is this many words or fewer and the
    /// conversation was resolved confidently. Longer texts come back as drafts.
    public var autoSendMaxWords = 12
    public var maxModelCalls = 4
    public var historyCount = 15
    public var exampleCount = 6
    public init(autoSendMaxWords: Int = 12, maxModelCalls: Int = 4, historyCount: Int = 15, exampleCount: Int = 6) {
        self.autoSendMaxWords = autoSendMaxWords
        self.maxModelCalls = maxModelCalls
        self.historyCount = historyCount
        self.exampleCount = exampleCount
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
    /// Casual or professional, for the chat the text is for.
    public var register: Register?
    public var messageGUID: String?
    public var trace: [ToolTraceEntry] = []
    public var timings = AgentTimings()
    public var usage = TokenUsage()
    public var modelCalls = 0
    /// Whether the conversation was resolved on the device with confidence.
    public var resolvedConfidently = false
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
    Each request is a short one-off command, like "tell mom I'm running late", "reply to Sam" or "ask the \
    work chat if standup moved", or a question, like "what did mom say?".

    Rules:
    - Write the message in the user's own voice to this person or group. Match the style notes and the \
    example texts exactly: casing, punctuation, spelling variants, emoji habits and length.
    - Copy the user's habits (casing, punctuation, shorthand) but never their typos: spell every word \
    correctly. Use only words and phrases the user's own texts show; add no stock phrases of your own.
    - The request is dictated speech, transcribed: its casing, punctuation and wording are not how \
    the user texts. Take only its meaning; take the style from the notes and examples for this chat. \
    Users write differently to different people (e.g. capitalized full sentences to a recruiter, \
    lowercase to friends), so this chat's own texts outrank everything else.
    - Never mention being an AI or an assistant, and never refer to "the user".
    - Don't invent facts, times, places or promises beyond the request and the chat. If they ask for \
    something only the user has (a link, a file, a number), never make one up: say it's coming.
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
    Relay sends one text per request: in a casual chat, write it like one of those short bursts.
    """

    public func run(request: String) async -> AgentResult {
        let start = Date()
        var result = AgentResult(outcome: .failed, text: "")

        // 1. Resolve the conversation on the device.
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
        // goes to the one they text most, as a draft: a wrong pick costs a tap, not a send.
        var picked: String?
        var guessed = false
        let same = resolver.samePerson(resolution, request: request)
        if !same.isEmpty {
            let replying = Resolver.isReply(request) || Resolver.isQuestion(request)
            let pick = replying ? newestToUser(same) : textedMost(same)
            let who = Resolver.recipientWord(Resolver.tokens(request)) ?? ""
            picked = "\(same.count) chats are with someone called \"\(who)\": this is the one "
                + (replying ? "who texted the user last." : "the user texts most.")
            guessed = !replying
            resolution = Resolver.Resolution(candidates: [Resolver.Candidate(conversation: pick, score: Resolver.confidentScore,
                                                                             reasons: [replying ? "texted you last" : "you text most"])],
                                             confident: true)
        }
        result.timings.resolveMs = Date().timeIntervalSince(start) * 1000
        result.resolvedConfidently = resolution.confident && !guessed
        let resolved = resolution.confident ? resolution.top?.conversation : nil
        result.conversation = resolved
        let question = Resolver.isQuestion(request)

        // 2. One fresh prompt with everything the model needs.
        let topRegister = resolved.map { Register.of($0, store: store) }
        // The voice guide for this chat's register goes in the system prompt.
        let guide = topRegister.flatMap { Register.guide($0, store: store) }
        let system = Self.systemPrompt + (topRegister.map { Register.voiceSection($0, guide: guide) } ?? "")
        var messages: [ChatMessage] = [.system(system),
                                       .user(prompt(request: request, resolution: resolution, question: question, register: topRegister, latest: latest, picked: picked))]

        // 3. At most a few model calls; usually one.
        for _ in 0..<config.maxModelCalls {
            let response: ModelResponse
            do {
                response = try await model.complete(messages: messages, tools: RelayTools.schemas)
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
                if call.name == RelayTools.sendMessage, question {
                    // A question never sends a text: the model gets one more try to answer it.
                    result.trace.append(ToolTraceEntry(name: call.name, status: "held: question"))
                    messages.append(.tool(id: call.id, content: ToolExecutor.encode([
                        "error": "nothing was sent: the request is a question about the chats, not a request to text anyone",
                        "hint": "answer the question to the user in one or two short sentences, as plain text"])))
                } else if call.name == RelayTools.sendMessage {
                    if let done = await handleSend(call, request: request, resolved: guessed ? nil : resolved, result: &result, messages: &messages) {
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
    private func handleSend(_ call: ToolCall, request: String, resolved: Conversation?, result: inout AgentResult,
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
            let words = text.split(whereSeparator: \.isWhitespace).count
            // A professional chat always gets a draft: a slip there costs more than a tap.
            let register = Register.of(target, store: store)
            let autoSend = resolved?.id == target.id && words <= config.autoSendMaxWords && register == .casual
            if !autoSend {
                var r = result
                r.register = register
                r.trace.append(ToolTraceEntry(name: RelayTools.sendMessage, status: register == .professional ? "draft: professional" : "draft"))
                r.outcome = .draft
                r.conversation = target
                r.message = text
                r.draft = Draft(conversationID: target.id, conversationName: target.name, text: text)
                r.text = "Draft for \(target.name): \(text)"
                return r
            }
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
            if result.conversation == nil, let id = outcome.conversationID {
                result.conversation = try? store.conversation(id: id)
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

    func prompt(request: String, resolution: Resolver.Resolution, question: Bool = false, register known: Register? = nil,
                latest: Bool = false, picked: String? = nil) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM d, h:mm a"
        var out = "Request: \"\(request)\"\nNow: \(f.string(from: now()))\n\n"
        let global = (try? store.myMessages(limit: 200)) ?? []

        if resolution.confident, let top = resolution.top?.conversation {
            let history = (try? store.messages(conversationID: top.id, limit: config.historyCount)) ?? []
            let chatForStyle = (try? store.messages(conversationID: top.id, limit: 200)) ?? history
            let register = known ?? Register.of(top, store: store)
            let mineHere = chatForStyle.filter { $0.isFromMe && !$0.text.isEmpty }.count
            // Little history here: the voice comes from the chat the user picked for this
            // register (a friend's chat, a recruiter's), not from all their texts.
            var voice = global
            if mineHere < 3, let ref = Register.reference(register, store: store), ref.id != top.id {
                let refMine = ((try? store.messages(conversationID: ref.id, limit: 200)) ?? []).filter(\.isFromMe)
                if !refMine.isEmpty { voice = refMine }
            }
            let style = StyleProfile.build(chat: chatForStyle, global: voice)
            out += "Conversation (matched on this phone): id \"\(top.id)\"; \(describe(top))\n"
            if latest {
                out += "The request names no one, so this is the chat with the newest text to the user, the one they just saw: \"that\", \"them\", \"this guy\" and the like mean this chat.\n"
            }
            if let picked { out += picked + "\n" }
            out += "Recent messages, oldest first:\n"
            out += history.isEmpty ? "(none stored)\n" : history.map(line).joined(separator: "\n") + "\n"
            out += "\nHow the user texts in this chat:\n\(style.render())\n"
            // Texts already in the history above aren't repeated.
            let shown = Set(history.filter(\.isFromMe).map(\.text))
            let examples = style.examples(config.exampleCount).filter { !shown.contains($0) }
            if !examples.isEmpty {
                out += "More of the user's texts, for their voice:\n" + examples.map { "- \($0)" }.joined(separator: "\n") + "\n"
            }
            if register == .casual, !question {
                out += "\nThis is a casual chat.\n"
            }
            if register == .professional, !question {
                out += "\nThis is a professional contact: keep the text polished: full sentences, correct capitalization and punctuation, no slang\(mineHere >= 3 ? "" : ", no emoji"). Follow the user's own texts in this chat for everything else.\n"
            }
            out += question
                ? "\nThe request is a question about this chat: answer it in one or two short sentences, as plain text. Don't send anything."
                : "\nCall send_message with conversation_id \"\(top.id)\" and the exact text to send."
        } else {
            let style = StyleProfile.build(chat: [], global: global)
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
            out += "\nHow the user texts in general:\n\(style.render())\n"
            let examples = style.examples(config.exampleCount)
            if !examples.isEmpty {
                out += "The user's recent texts, for their voice:\n" + examples.map { "- \($0)" }.joined(separator: "\n") + "\n"
            }
        }
        return out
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

    private func line(_ m: Message) -> String {
        "[\(RelativeTime.describe(m.date, now: now()))] \(m.senderLabel): \(m.text)"
    }
}
