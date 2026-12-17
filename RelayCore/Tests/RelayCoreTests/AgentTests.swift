import XCTest
@testable import RelayCore

// MARK: Fakes

final class ScriptedModel: ModelClient {
    var modelName = "fake"
    var responses: [ModelResponse]
    private(set) var calls: [[ChatMessage]] = []
    init(_ responses: [ModelResponse]) { self.responses = responses }
    func complete(messages: [ChatMessage], tools: [[String: Any]]) async throws -> ModelResponse {
        calls.append(messages)
        guard !responses.isEmpty else { throw ModelError.badResponse("script ran out") }
        return responses.removeFirst()
    }
}

final class FakeSender: MessageSender {
    struct Failure: LocalizedError { var errorDescription: String? { "Shortcut was cancelled" } }
    var fail = false
    private(set) var sent: [OutboxItem] = []
    func send(_ item: OutboxItem) async throws -> String? {
        if fail { throw Failure() }
        sent.append(item)
        return "guid-\(sent.count)"
    }
}

func sendCall(_ conv: String, _ text: String, id: String = "c1") -> ToolCall {
    let args = try! JSONSerialization.data(withJSONObject: ["conversation_id": conv, "text": text])
    return ToolCall(id: id, name: RelayTools.sendMessage, arguments: String(decoding: args, as: UTF8.self))
}

/// A small store: mom, Sam Lee, John, a work group, a family group.
func makeStore() throws -> MessageStore {
    let store = try MessageStore.inMemory()
    var t: TimeInterval = 1_000_000
    func m(_ chat: String, _ name: String, group: Bool = false, people: [Participant] = [], fromMe: Bool,
           _ text: String, sender: String? = nil) -> IncomingMessage {
        t += 60
        return IncomingMessage(guid: "g\(Int(t))", conversationID: chat, conversationName: name, isGroup: group,
                               participants: people, senderName: fromMe ? nil : (sender ?? name),
                               senderHandle: nil, isFromMe: fromMe, text: text, date: Date(timeIntervalSince1970: t))
    }
    try store.importMessages([
        m("mom", "Mom", fromMe: false, "are you coming for dinner sunday?"),
        m("mom", "Mom", fromMe: true, "yea ill be there"),
        m("sam", "Sam Lee", people: [Participant(name: "Sam Lee", handle: "+15550000001")], fromMe: false, "you free tonight?"),
        m("sam", "Sam Lee", fromMe: true, "yea after 7"),
        m("john", "John Park", fromMe: false, "did u see the game"),
        m("john", "John Park", fromMe: true, "lol yea"),
        m("work", "Work crew", group: true, people: [Participant(name: "Priya", handle: nil), Participant(name: "Dan", handle: nil)],
          fromMe: false, "standup at 10 tmrw", sender: "Priya"),
        m("fam", "Family", group: true, people: [Participant(name: "Mom", handle: nil), Participant(name: "Lily", handle: nil)],
          fromMe: false, "pics from the trip", sender: "Lily"),
    ], source: "test")
    return store
}

// MARK: Resolver

final class ResolverTests: XCTestCase {
    func resolver(_ store: MessageStore) throws -> Resolver {
        Resolver(conversations: try store.conversations(), aliases: try store.aliases())
    }

    func testMom() throws {
        let r = try resolver(makeStore()).resolve("tell mom I'm late")
        XCTAssertTrue(r.confident)
        XCTAssertEqual(r.top?.conversation.id, "mom")
    }

    func testNicknameWithNothingSaved() throws {
        let r = try resolver(makeStore()).resolve("tell johnny i'm free saturday")
        XCTAssertTrue(r.confident)
        XCTAssertEqual(r.top?.conversation.id, "john")
        XCTAssertTrue(Resolver.sameName("mike", "michael"))
        XCTAssertFalse(Resolver.sameName("will", "william"), "an ordinary word isn't a nickname")
    }

    func testAChatNamedInTheMessageIsNotTheRecipient() throws {
        // "work" names the work group, but the text is for Tia, who has no chat here.
        let r = try resolver(makeStore()).resolve("tell tia the work thing is done")
        XCTAssertFalse(r.confident)
        // The named one wins over a chat the message mentions.
        let john = try resolver(makeStore()).resolve("tell john the work crew is coming")
        XCTAssertEqual(john.top?.conversation.id, "john")
        XCTAssertTrue(john.confident)
        XCTAssertTrue(try resolver(makeStore()).resolve("tell the work crew i'm on it").confident)
        XCTAssertTrue(try resolver(makeStore()).resolve("text my mother happy birthday").confident)
    }

    func testRequestsThatPointAtTheTextYouJustSaw() {
        for yes in ["reply to that for me", "respond to this guy", "let them know I'll be 5 min late", "tell her yes",
                    "reply to the last text", "reply", "what did she say?"] {
            XCTAssertTrue(Resolver.pointsAtLatest(yes), yes)
        }
        for no in ["tell johnny that i'm free", "reply to sam", "ask the work chat if standup moved", "what did mom say",
                   "text my mom that i'm late"] {
            XCTAssertFalse(Resolver.pointsAtLatest(no), no)
        }
    }

    func testFirstName() throws {
        let r = try resolver(makeStore()).resolve("reply to sam")
        XCTAssertTrue(r.confident)
        XCTAssertEqual(r.top?.conversation.id, "sam")
    }

    func testPossessiveAndAccents() throws {
        let r = try resolver(makeStore()).resolve("answer Sám's question")
        XCTAssertEqual(r.top?.conversation.id, "sam")
    }

    func testWorkGroupChat() throws {
        let r = try resolver(makeStore()).resolve("send to my work group chat that I'm out today")
        XCTAssertTrue(r.confident)
        XCTAssertEqual(r.top?.conversation.id, "work")
    }

    func testTypo() throws {
        let r = try resolver(makeStore()).resolve("text jhon about dinner")
        XCTAssertTrue(r.confident)
        XCTAssertEqual(r.top?.conversation.id, "john")
    }

    func testAlias() throws {
        let store = try makeStore()
        try store.setAlias("the boys", conversationID: "work")
        let r = try resolver(store).resolve("tell the boys im running late")
        XCTAssertEqual(r.top?.conversation.id, "work")
        XCTAssertTrue(r.confident)
    }

    func testTwoSamsIsAmbiguous() throws {
        let store = try makeStore()
        try store.importMessages([IncomingMessage(guid: "x1", conversationID: "sam2", conversationName: "Sam Ortiz",
                                                  senderName: "Sam Ortiz", isFromMe: false, text: "yo",
                                                  date: Date(timeIntervalSince1970: 2_000_000))], source: "test")
        let r = try resolver(store).resolve("reply to sam")
        XCTAssertFalse(r.confident)
        XCTAssertEqual(Set(r.candidates.prefix(2).map(\.conversation.id)), ["sam", "sam2"])
        // The full name settles it.
        XCTAssertEqual(try resolver(store).resolve("reply to sam ortiz").top?.conversation.id, "sam2")
        XCTAssertTrue(try resolver(store).resolve("reply to sam ortiz").confident)
    }

    func testNoMatch() throws {
        let r = try resolver(makeStore()).resolve("tell everyone at the gym")
        XCTAssertFalse(r.confident)
    }

    func testOSADistance() {
        XCTAssertEqual(Resolver.osaDistance("jhon", "john"), 1)
        XCTAssertEqual(Resolver.osaDistance("sam", "sam"), 0)
        XCTAssertEqual(Resolver.osaDistance("priya", "pria"), 1)
    }
}

// MARK: Style

final class TextHabitsTests: XCTestCase {
    func testFeatures() {
        let p = TextHabits(["yea im down", "lol ok", "u coming?", "yea", "omw rn", "haha yea for sure",
                            "nah not tonight", "yea 😂", "k see u there", "sounds good"])
        XCTAssertEqual(p.sampleCount, 10)
        XCTAssertEqual(p.lowercaseStartShare, 1.0)
        XCTAssertEqual(p.noEndPunctuationShare, 0.9, accuracy: 0.001)
        XCTAssertEqual(p.variants["yeah"], "yea")
        XCTAssertEqual(p.variants["you"], "u")
        XCTAssertEqual(p.variants["right now"], "rn")
        XCTAssertEqual(p.variants["on my way"], "omw")
        XCTAssertEqual(p.emojiShare, 0.1, accuracy: 0.001)
        XCTAssertEqual(p.topEmojis, ["😂"])
        XCTAssertEqual(p.laughs["lol"], 1)
        XCTAssertEqual(p.laughs["haha"], 1)
        XCTAssertEqual(p.medianWords, 2)
    }

    func testFormalStyle() {
        let p = TextHabits(["Hi Dana, thanks for the update.", "Sounds good. I'll send it Monday.", "Yes, that works for me.",
                            "Thank you!", "Could we move it to 3pm?"])
        XCTAssertEqual(p.lowercaseStartShare, 0)
        XCTAssertGreaterThanOrEqual(p.endPeriodShare, 0.4)
    }
}

// MARK: Tools

final class ToolExecutorTests: XCTestCase {
    func testUnknownConversation() async throws {
        let tools = ToolExecutor(store: try makeStore(), sender: FakeSender())
        let out = await tools.execute(name: RelayTools.readConversation, arguments: #"{"conversation_id":"nope"}"#)
        XCTAssertTrue(out.isError)
        XCTAssertTrue(out.json.contains("unknown conversation_id"))
        XCTAssertTrue(out.json.contains("search_conversations"))
        let send = await tools.execute(name: RelayTools.sendMessage, arguments: #"{"conversation_id":"nope","text":"hi"}"#)
        XCTAssertTrue(send.isError)
        XCTAssertTrue(send.recoverable)
    }

    func testEmptyText() async throws {
        let sender = FakeSender()
        let tools = ToolExecutor(store: try makeStore(), sender: sender)
        let out = await tools.execute(name: RelayTools.sendMessage, arguments: #"{"conversation_id":"sam","text":"   "}"#)
        XCTAssertTrue(out.isError)
        XCTAssertTrue(out.json.contains("text is empty"))
        XCTAssertTrue(sender.sent.isEmpty)
    }

    func testSenderFailureIsReportedAndRecorded() async throws {
        let store = try makeStore()
        let sender = FakeSender()
        sender.fail = true
        let tools = ToolExecutor(store: store, sender: sender)
        let out = await tools.sendMessage(conversationID: "sam", text: "yea omw")
        XCTAssertTrue(out.isError)
        XCTAssertFalse(out.recoverable)
        XCTAssertTrue(out.json.contains("send failed: Shortcut was cancelled"), out.json)
        XCTAssertEqual(try store.outbox().first?.status, .failed)
        XCTAssertFalse(try store.messages(conversationID: "sam").contains { $0.text == "yea omw" })
    }

    func testSentMessageAppearsInNextRead() async throws {
        let store = try makeStore()
        let tools = ToolExecutor(store: store, sender: FakeSender())
        let sent = await tools.sendMessage(conversationID: "sam", text: "yea omw")
        XCTAssertEqual(sent.status, "sent")
        XCTAssertTrue(sent.json.contains(#""status":"sent""#))
        let read = tools.readConversation(id: "sam", limit: 5)
        XCTAssertTrue(read.json.contains("yea omw"), read.json)
        XCTAssertEqual(try store.messages(conversationID: "sam").last?.guid, "guid-1")
    }

    func testSearchFindsByNameAndWords() throws {
        let tools = ToolExecutor(store: try makeStore(), sender: FakeSender())
        XCTAssertTrue(tools.searchConversations(query: "mom").json.contains(#""conversation_id":"mom""#))
        let byWords = tools.searchConversations(query: "standup")
        XCTAssertTrue(byWords.json.contains(#""conversation_id":"work""#), byWords.json)
        XCTAssertTrue(tools.searchConversations(query: "zzzz").json.contains("hint"))
    }

    func testSchemasHaveThreeTools() {
        let names = RelayTools.schemas.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        XCTAssertEqual(names, ["search_conversations", "read_conversation", "send_message"])
    }
}

// MARK: Agent

final class AgentTests: XCTestCase {
    func testConfidentShortReplyAutoSendsWithOneModelCall() async throws {
        let store = try makeStore()
        let sender = FakeSender()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("mom", "running 10 min late")], latencyMs: 400)])
        let agent = Agent(store: store, model: model, sender: sender)
        let result = await agent.run(request: "tell mom I'm running 10 minutes late")
        XCTAssertEqual(result.outcome, .sent)
        XCTAssertEqual(result.modelCalls, 1)
        XCTAssertEqual(model.calls.count, 1)
        XCTAssertEqual(sender.sent.map(\.text), ["running 10 min late"])
        XCTAssertEqual(result.conversation?.id, "mom")
        XCTAssertEqual(result.trace, [ToolTraceEntry(name: "send_message", status: "sent")])
        XCTAssertEqual(result.timings.modelMs, [400])
        // The first prompt already carried the chat.
        let prompt = model.calls[0][1].content ?? ""
        XCTAssertTrue(prompt.contains("are you coming for dinner sunday?"), prompt)
        XCTAssertTrue(prompt.contains(#"conversation_id "mom""#), prompt)
    }

    func testEachRequestIsReadAsAReplyANewTextOrAQuestion() {
        let cases: [(String, RequestKind)] = [
            ("reply to that", .reply), ("respond to sam", .reply), ("reply to mom say ill be there", .reply),
            ("let them know im 5 min late", .reply), ("tell him yes", .reply), ("answer jordan", .reply),
            ("tell mom I'm running late", .start), ("text jordan yea see u at 11", .start),
            ("send this to my work group chat", .start), ("ask the work chat if standup moved", .start),
            ("let alex know I'm a few minutes late", .start),
            ("what did mom say", .question), ("did sam reply", .question),
        ]
        for (request, kind) in cases { XCTAssertEqual(Resolver.kind(request), kind, request) }
    }

    func testAReplyNamesTheTextItAnswers() async throws {
        let store = try storeWithNewTextFromJohn()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("john", "yea omw")])])
        let result = await Agent(store: store, model: model, sender: FakeSender()).run(request: "reply to john")
        XCTAssertEqual(result.kind, .reply)
        let prompt = model.calls[0][1].content!
        XCTAssertTrue(prompt.contains("This is a reply to their newest text: [") && prompt.contains("John Park: you coming?"), prompt)
    }

    func testReplyToThatTwiceAsksTheSecondTime() async throws {
        let store = try storeWithNewTextFromJohn()
        let sender = FakeSender()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("john", "yea omw")])])
        let first = await Agent(store: store, model: model, sender: sender).run(request: "reply to that")
        XCTAssertEqual(first.outcome, .sent)
        let second = await Agent(store: store, model: model, sender: sender).run(request: "reply to that")
        XCTAssertEqual(second.outcome, .reply)
        XCTAssertEqual(second.text, "Nothing new from John Park since your “yea omw”. What should I say?")
        XCTAssertEqual(model.calls.count, 1, "no model call the second time")
        XCTAssertEqual(sender.sent.map(\.text), ["yea omw"], "sent once")
    }

    func testAReplyThatSaysWhatToWriteStillSends() async throws {
        let store = try makeStore() // the user's "yea after 7" is the newest in Sam's chat
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("sam", "see u at 8")])])
        let result = await Agent(store: store, model: model, sender: FakeSender()).run(request: "reply to sam say see you at 8")
        XCTAssertEqual(result.outcome, .sent)
    }

    func testWhetherAReplySaysWhatToWrite() throws {
        let store = try makeStore()
        let resolver = Resolver(conversations: try store.conversations(limit: 100), aliases: [:])
        let sam = try XCTUnwrap(store.conversation(id: "sam")), work = try XCTUnwrap(store.conversation(id: "work"))
        for r in ["reply to sam", "respond to this guy", "reply to that for me", "AI respond to him", "reply back to sam lee"] {
            XCTAssertFalse(resolver.hasContent(r, for: sam), r)
        }
        XCTAssertFalse(resolver.hasContent("reply to the work crew", for: work))
        for r in ["reply to sam say see you at 8", "reply to sam ok", "tell him yes"] {
            XCTAssertTrue(resolver.hasContent(r, for: sam), r)
        }
    }

    func testANewTextSaysSo() async throws {
        let store = try makeStore()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("mom", "running late")])])
        let result = await Agent(store: store, model: model, sender: FakeSender()).run(request: "tell mom I'm running late")
        XCTAssertEqual(result.kind, .start)
        let prompt = model.calls[0][1].content!
        XCTAssertTrue(prompt.contains("This is a new text the user is starting, not a reply"), prompt)
        XCTAssertFalse(prompt.contains("This is a reply"), prompt)
    }

    /// The store's texts, then John texting at 1_000_900.
    func storeWithNewTextFromJohn() throws -> MessageStore {
        let store = try makeStore()
        try store.importMessages([IncomingMessage(guid: "new", conversationID: "john", conversationName: "John Park", senderName: "John Park",
                                                  isFromMe: false, text: "you coming?", date: Date(timeIntervalSince1970: 1_000_900))],
                                 source: "test")
        return store
    }

    /// Sam Lee (one of your texts) and Sam Ortiz, who texted last.
    func storeWithTwoSams() throws -> MessageStore {
        let store = try makeStore()
        try store.importMessages([IncomingMessage(guid: "x1", conversationID: "sam2", conversationName: "Sam Ortiz",
                                                  senderName: "Sam Ortiz", isFromMe: false, text: "u coming?",
                                                  date: Date(timeIntervalSince1970: 1_000_900))], source: "test")
        return store
    }

    func testReplyToSamGoesToTheSamWhoTextedLast() async throws {
        let sender = FakeSender()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("sam2", "yea omw")])])
        let agent = Agent(store: try storeWithTwoSams(), model: model, sender: sender, now: { Date(timeIntervalSince1970: 1_000_960) })
        let result = await agent.run(request: "reply to sam")
        XCTAssertEqual(result.outcome, .sent, result.text)
        XCTAssertEqual(sender.sent.map(\.conversationID), ["sam2"])
        XCTAssertTrue(model.calls[0][1].content?.contains("who texted the user last") == true)
    }

    func testANewTextToSamGoesToTheSamYouTextMost() async throws {
        let sender = FakeSender()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("sam", "ill be there at 6")])])
        let agent = Agent(store: try storeWithTwoSams(), model: model, sender: sender, now: { Date(timeIntervalSince1970: 1_000_960) })
        let result = await agent.run(request: "text sam i'll be there at 6")
        XCTAssertEqual(result.outcome, .sent, result.text)
        XCTAssertEqual(sender.sent.map(\.conversationID), ["sam"], "Sam Lee: one of your texts, Sam Ortiz none")
        XCTAssertFalse(result.resolvedConfidently, "a guess")
    }

    func testTwoPeopleOnlyWhenTheNameFitsBoth() throws {
        let store = try storeWithTwoSams()
        let resolver = Resolver(conversations: try store.conversations(), aliases: [:])
        XCTAssertEqual(Set(resolver.samePerson(resolver.resolve("reply to sam"), request: "reply to sam").map(\.id)), ["sam", "sam2"])
        XCTAssertTrue(resolver.samePerson(resolver.resolve("reply to sam lee"), request: "reply to sam lee").isEmpty, "confident")
        XCTAssertTrue(resolver.samePerson(resolver.resolve("tell tia the work thing is done"),
                                          request: "tell tia the work thing is done").isEmpty, "no chat fits tia")
    }

    func testReplyToThatGoesToTheTextThatJustCameIn() async throws {
        let store = try storeWithNewTextFromJohn()
        let sender = FakeSender()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("john", "yea omw")])])
        let agent = Agent(store: store, model: model, sender: sender, now: { Date(timeIntervalSince1970: 1_000_960) })
        let result = await agent.run(request: "reply to that for me")
        XCTAssertEqual(result.outcome, .sent, result.text)
        XCTAssertEqual(result.conversation?.id, "john")
        XCTAssertEqual(sender.sent.map(\.text), ["yea omw"])
        XCTAssertTrue(model.calls[0][1].content?.contains("newest text to the user") == true)
    }

    func testReplyToThatIsTheNewestTextEvenWithAnotherJustBefore() async throws {
        // Work crew, then Family a minute later: you saw Family's.
        let sender = FakeSender()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("fam", "love these")])])
        let agent = Agent(store: try makeStore(), model: model, sender: sender, now: { Date(timeIntervalSince1970: 1_000_500) })
        let result = await agent.run(request: "respond to this guy")
        XCTAssertEqual(result.outcome, .sent, result.text)
        XCTAssertEqual(sender.sent.map(\.conversationID), ["fam"])
    }

    func testALongTextSendsAndShowsUpInLaterReads() async throws {
        let store = try makeStore()
        let sender = FakeSender()
        let long = "hey so i was thinking we could maybe push dinner to next sunday since work is crazy this week"
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("mom", long)])])
        let agent = Agent(store: store, model: model, sender: sender)
        let result = await agent.run(request: "tell mom we should move dinner to next week")
        XCTAssertEqual(result.outcome, .sent, "drafts to check are a later step")
        XCTAssertEqual(sender.sent.map(\.text), [long])
        XCTAssertEqual(try store.messages(conversationID: "mom").last?.text, long)
    }

    func testAGuessedSamCanReadThenSends() async throws {
        let store = try makeStore()
        try store.importMessages([IncomingMessage(guid: "x1", conversationID: "sam2", conversationName: "Sam Ortiz",
                                                  senderName: "Sam Ortiz", isFromMe: false, text: "yo",
                                                  date: Date(timeIntervalSince1970: 2_000_000))], source: "test")
        let sender = FakeSender()
        let read = ToolCall(id: "r1", name: RelayTools.readConversation, arguments: #"{"conversation_id":"sam"}"#)
        let model = ScriptedModel([
            ModelResponse(text: nil, toolCalls: [read]),
            ModelResponse(text: nil, toolCalls: [sendCall("sam", "yea", id: "s1")]),
        ])
        let agent = Agent(store: store, model: model, sender: sender)
        let result = await agent.run(request: "text sam yea")
        XCTAssertFalse(result.resolvedConfidently)
        XCTAssertEqual(result.modelCalls, 2)
        XCTAssertEqual(result.outcome, .sent)
        XCTAssertEqual(sender.sent.map(\.conversationID), ["sam"])
        XCTAssertEqual(result.trace.map(\.name), ["read_conversation", "send_message"])
        // The tool result went back to the model in the second call.
        XCTAssertEqual(model.calls[1].last?.role, .tool)
    }

    func testQuestionsAreToldApartFromCommands() {
        for q in ["what did mom just say", "did sam reply?", "hey whats the plan for sunday", "When is brunch",
                  "can you summarize the work chat", "mom coming sunday?", "has dana written back"] {
            XCTAssertTrue(Resolver.isQuestion(q), q)
        }
        for c in ["tell mom i'm running late", "can you ask sam what time", "reply to sam", "let dana know i'm in",
                  "text the work crew standup moved", "please tell jordan i'm outside", "ask the group who's driving?"] {
            XCTAssertFalse(Resolver.isQuestion(c), c)
        }
    }

    func testAQuestionNeverSendsAText() async throws {
        let store = try makeStore()
        let sender = FakeSender()
        // The model wrongly tries to "send" its answer to Mom, then answers when told not to.
        let model = ScriptedModel([
            ModelResponse(text: nil, toolCalls: [sendCall("mom", "she asked if youre coming sunday")]),
            ModelResponse(text: "She asked if you're coming for dinner Sunday."),
        ])
        let result = await Agent(store: store, model: model, sender: sender).run(request: "what did mom say")
        XCTAssertEqual(result.outcome, .reply)
        XCTAssertEqual(result.text, "She asked if you're coming for dinner Sunday.")
        XCTAssertTrue(sender.sent.isEmpty)
        XCTAssertEqual(result.trace, [ToolTraceEntry(name: "send_message", status: "held: question")])
        XCTAssertTrue((model.calls[0][1].content ?? "").contains("question about this chat"))
        XCTAssertEqual(try store.outbox().count, 0, "nothing queued")
    }

    func testClarifyingQuestionIsAReply() async throws {
        let model = ScriptedModel([ModelResponse(text: "Which Sam, Lee or Ortiz?")])
        let agent = Agent(store: try makeStore(), model: model, sender: FakeSender())
        let result = await agent.run(request: "reply to him")
        XCTAssertEqual(result.outcome, .reply)
        XCTAssertEqual(result.text, "Which Sam, Lee or Ortiz?")
    }

    func testUnknownIDGoesBackToModel() async throws {
        let sender = FakeSender()
        let model = ScriptedModel([
            ModelResponse(text: nil, toolCalls: [sendCall("bogus", "hi")]),
            ModelResponse(text: nil, toolCalls: [sendCall("mom", "hi", id: "c2")]),
        ])
        let agent = Agent(store: try makeStore(), model: model, sender: sender)
        let result = await agent.run(request: "tell mom hi")
        XCTAssertEqual(result.outcome, .sent)
        XCTAssertEqual(result.modelCalls, 2)
        XCTAssertTrue(model.calls[1].last?.content?.contains("unknown conversation_id") ?? false)
    }

    func testSendFailureStops() async throws {
        let sender = FakeSender()
        sender.fail = true
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("mom", "omw")])])
        let agent = Agent(store: try makeStore(), model: model, sender: sender)
        let result = await agent.run(request: "tell mom omw")
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertEqual(result.modelCalls, 1)
        XCTAssertTrue(result.text.contains("Shortcut was cancelled"), result.text)
    }

    func testModelErrorIsReported() async throws {
        let agent = Agent(store: try makeStore(), model: ScriptedModel([]), sender: FakeSender())
        let result = await agent.run(request: "tell mom hi")
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertNotNil(result.error)
    }
}

// MARK: OpenRouter wire format

final class ResolverRegressionTests: XCTestCase {
    func conv(_ id: String, _ name: String, group: Bool = false, members: [String] = []) -> Conversation {
        Conversation(id: id, name: name, isGroup: group,
                     participants: (members.isEmpty ? [name] : members).map { Participant(name: $0, handle: nil) },
                     lastMessageAt: nil, lastMessagePreview: nil, messageCount: 1)
    }

    func testOrdinaryWordIsNotATypoOfAGroupName() {
        let r = Resolver(conversations: [conv("d", "Dana Whitfield"), conv("w", "Work crew", group: true, members: ["Priya Shah", "Dan Kim"])])
        let res = r.resolve("let dana know thursday at 11 still works")
        XCTAssertEqual(res.top?.conversation.id, "d")
        XCTAssertTrue(res.confident)
    }

    func testMemberOnlyInAGroupIsFlagged() {
        let work = conv("w", "Work crew", group: true, members: ["Priya Shah", "Dan Kim"])
        XCTAssertEqual(Resolver.membersNamedWithoutGroup("let dan know i pushed the fix", in: work), ["Dan Kim"])
        XCTAssertEqual(Resolver.membersNamedWithoutGroup("tell the work crew dan pushed the fix", in: work), [])
        XCTAssertEqual(Resolver.membersNamedWithoutGroup("tell the group dan pushed it", in: work), [])
        XCTAssertEqual(Resolver.membersNamedWithoutGroup("let dan know", in: conv("d", "Dan Kim")), [])
    }
}

final class OpenRouterClientTests: XCTestCase {
    func testBodyAsksForZeroDataRetention() {
        let client = OpenRouterClient(apiKey: "k")
        let body = client.body(messages: [.user("hi")], tools: RelayTools.schemas)
        let provider = body["provider"] as? [String: Any]
        XCTAssertEqual(provider?["zdr"] as? Bool, true)
        XCTAssertEqual(provider?["data_collection"] as? String, "deny")
        XCTAssertEqual(body["model"] as? String, OpenRouterClient.defaultModel)
        XCTAssertEqual(body["tool_choice"] as? String, "auto")
        XCTAssertNil(client.body(messages: [.user("hi")], tools: [])["tools"])
    }

    func testParsesToolCalls() throws {
        let json: [String: Any] = [
            "choices": [["message": ["content": NSNull(), "tool_calls": [
                ["id": "call_1", "type": "function", "function": ["name": "send_message", "arguments": #"{"conversation_id":"mom","text":"hi"}"#]],
            ]]]],
            "usage": ["prompt_tokens": 900, "completion_tokens": 20],
        ]
        let r = try OpenRouterClient.parse(json, latencyMs: 512)
        XCTAssertNil(r.text)
        XCTAssertEqual(r.toolCalls.first?.name, "send_message")
        XCTAssertEqual(r.usage, TokenUsage(prompt: 900, completion: 20))
        XCTAssertEqual(r.latencyMs, 512)
    }

    func testParsesErrorBody() {
        XCTAssertThrowsError(try OpenRouterClient.parse(["error": ["code": 402, "message": "Insufficient credits"]], latencyMs: 0)) {
            XCTAssertEqual($0 as? ModelError, .http(status: 402, message: "Insufficient credits"))
        }
    }

    func testMissingKey() async {
        do {
            _ = try await OpenRouterClient(apiKey: " ").complete(messages: [.user("x")], tools: [])
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? ModelError, .missingKey)
        }
    }
}
