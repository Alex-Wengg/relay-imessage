import XCTest
@testable import RelayCore

final class RegisterTests: XCTestCase {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Fixtures/mock_payloads.json").standardized

    func msg(_ chat: String, _ text: String, mine: Bool, _ t: Double) -> Message {
        Message(guid: "\(chat)-\(t)", conversationID: chat, senderName: mine ? nil : "them", senderHandle: nil,
                isFromMe: mine, text: text, date: Date(timeIntervalSince1970: t), source: "test")
    }

    func testScores() {
        for t in ["Hi Dana, thanks for setting it up. Tuesday or Wednesday afternoon works for me.",
                  "Sounds good, thank you.", "Could you send over the contract when you get a chance?"] {
            XCTAssertGreaterThanOrEqual(Register.score(t), 2, t)
        }
        for t in ["yea prob at mikes", "pull up lol", "12 pls im not waking up early 😂", "sooo good!!"] {
            XCTAssertLessThanOrEqual(Register.score(t), -2, t)
        }
    }

    func testMisspellingsPointToCasualButApostrophesDont() {
        XCTAssertEqual(Register.score("Hi Dana, Thursday works.", hasTypo: true), Register.score("Hi Dana, Thursday works.") - 1)
        XCTAssertEqual(Register.score("Dont worry about it."), Register.score("Don't worry about it."),
                       "missing apostrophes are common in professional texts too")
        // Three polite texts: professional. The same texts with typos left in: casual.
        let clean = ["Hi Dana, Thursday works.", "Hi Dana, thanks again.", "Hi Dana, see you then."]
        let typod = ["Hi Dana, Thrusday works.", "Hi Dana, thnaks again.", "Hi Dana, see you tehn."]
        XCTAssertEqual(Register.detect(clean.enumerated().map { msg("d", $1, mine: true, Double($0)) }), .professional)
        let bad = Set(typod)
        XCTAssertEqual(Register.detect(typod.enumerated().map { msg("d", $1, mine: true, Double($0)) }, typos: bad.contains), .casual)
        XCTAssertTrue(Register.card(typod, typos: bad.contains).contains("typos left in"))
        XCTAssertFalse(Register.card(clean, typos: bad.contains).contains("typos left in"))
        XCTAssertTrue(Agent.systemPrompt.contains("but never their typos"))
    }

    func testWhatTheDictionaryFlagsThatCountsAsATypo() {
        XCTAssertTrue(Register.countsAsTypo("teh", guesses: ["the", "ten"], startsSentence: false))
        XCTAssertTrue(Register.countsAsTypo("Teh", guesses: ["The"], startsSentence: true), "a sentence's first word")
        XCTAssertFalse(Register.countsAsTypo("dont", guesses: ["don't", "done"], startsSentence: false), "only the apostrophe is missing")
        XCTAssertFalse(Register.countsAsTypo("im", guesses: ["I'm"], startsSentence: false))
        XCTAssertFalse(Register.countsAsTypo("Okafor", guesses: [], startsSentence: false), "a name")
        XCTAssertFalse(Register.countsAsTypo("tmrw", guesses: ["tomorrow"], startsSentence: false), "shorthand counts on its own")
        XCTAssertFalse(Register.countsAsTypo("sooo", guesses: ["soon"], startsSentence: false), "stretched words count on their own")
        XCTAssertFalse(Register.countsAsTypo("hahaha", guesses: [], startsSentence: false))
        XCTAssertFalse(Register.countsAsTypo("café", guesses: [], startsSentence: false), "not English")
        XCTAssertFalse(Register.countsAsTypo("4pm", guesses: [], startsSentence: false))
    }

    func testTyposInAChatMakeShortRepliesGoRightAway() async throws {
        let store = try makeStore()
        try store.importMessages(["Hi Dana, Thrusday works.", "Hi Dana, thnaks again.", "Hi Dana, see you tehn."].enumerated().map {
            IncomingMessage(guid: "t\($0)", conversationID: "dana", conversationName: "Dana Whitfield", isFromMe: true,
                            text: $1, date: Date(timeIntervalSince1970: 2_000_000 + Double($0)))
        }, source: "test")
        let clean = Agent(store: store, model: ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("dana", "Sent it.")])]), sender: FakeSender())
        let r1 = await clean.run(request: "tell dana i sent it")
        XCTAssertEqual(r1.outcome, .draft, "no dictionary: the texts read polite")

        let sender = FakeSender()
        let typoAware = Agent(store: store, model: ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("dana", "Sent it.")])]), sender: sender)
        typoAware.typoCheck = { texts in Set(texts.filter { $0.contains("Thrusday") || $0.contains("thnaks") || $0.contains("tehn") }) }
        let r2 = await typoAware.run(request: "tell dana i sent it")
        XCTAssertEqual(r2.outcome, .sent, "typos left in: a casual chat")
        XCTAssertEqual(sender.sent.count, 1)
    }

    func testTheAIWritesAVoiceGuideFromThePickedChat() async throws {
        let model = ScriptedModel([ModelResponse(text: "Here's the guide:\n- lowercase, no end punctuation\n• says \"ppl\" and \"lmao\"\n", toolCalls: [])])
        let guide = try await Register.writeGuide(register: .casual, examples: ["ppl r wild lmao", "omw"], model: model)
        XCTAssertEqual(guide, "- lowercase, no end punctuation\n- says \"ppl\" and \"lmao\"", "only the guide's lines are kept")
        let sent = model.calls[0]
        XCTAssertTrue(sent[0].content!.contains("Describe habits, not content"))
        XCTAssertTrue(sent[1].content!.contains("- ppl r wild lmao"))
        XCTAssertTrue(sent[1].content!.contains("a friend"))
    }

    func testAGuideCountsOnlyForTheChatItWasWrittenFrom() throws {
        let store = try makeStore()
        try Register.setReferences(casual: "sam", professional: nil, store: store)
        try Register.setGuide("- lowercase", for: .casual, from: "sam", store: store)
        XCTAssertEqual(Register.guide(.casual, store: store), "- lowercase")
        XCTAssertNil(Register.guide(.professional, store: store))
        try Register.setReferences(casual: "john", professional: nil, store: store)
        XCTAssertNil(Register.guide(.casual, store: store), "written for Sam's chat, not John's")
        XCTAssertEqual(Register.guide(.casual, from: "sam", store: store), "- lowercase", "kept in case Sam is picked again")
    }

    func testTheGuideGoesInTheSystemPromptForChatsInItsRegister() async throws {
        let store = try makeStore()
        try Register.setReferences(casual: "sam", professional: nil, store: store)
        try Register.setGuide("- writes 'ppl' and 'lmao'", for: .casual, from: "sam", store: store)
        try Register.setLabel(.professional, for: "john", store: store)

        let toMom = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("mom", "omw")])])
        _ = await Agent(store: store, model: toMom, sender: FakeSender()).run(request: "tell mom im on my way")
        let system = toMom.calls[0][0]
        XCTAssertEqual(system.role, .system)
        XCTAssertTrue(system.content!.hasPrefix(Agent.systemPrompt), "the fixed part first")
        XCTAssertTrue(system.content!.contains("The user's casual voice"))
        XCTAssertTrue(system.content!.contains("- writes 'ppl' and 'lmao'"), "Mom's chat is casual: it gets the casual guide")
        XCTAssertFalse(toMom.calls[0][1].content!.contains("ppl"), "the guide isn't repeated in the user message")

        let toJohn = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("john", "On my way.")])])
        _ = await Agent(store: store, model: toJohn, sender: FakeSender()).run(request: "tell john im on my way")
        XCTAssertEqual(toJohn.calls[0][0].content, Agent.systemPrompt, "a professional chat, and no professional guide yet")
    }

    func testDetect() {
        let formal = ["Hi Dana, thanks for setting it up.", "Sounds good, thank you.", "Thursday at 11 works for me. Thanks for letting me know."]
        XCTAssertEqual(Register.detect(formal.enumerated().map { msg("d", $1, mine: true, Double($0)) }), .professional)
        let casual = ["yea prob at mikes", "pull up lol", "refs were cooked"]
        XCTAssertEqual(Register.detect(casual.enumerated().map { msg("j", $1, mine: true, Double($0)) }), .casual)
        // Little of the user's own: how the other side writes is the hint, with a higher bar.
        XCTAssertEqual(Register.detect([msg("r", "Hi Alex, could you send over your availability for a call next week?", mine: false, 1)]), .professional)
        XCTAssertEqual(Register.detect([msg("g", "Did you get the birthday card I mailed?", mine: false, 1)]), .casual)
        XCTAssertEqual(Register.detect(formal.prefix(2).enumerated().map { msg("d", $1, mine: true, Double($0)) }), .professional, "two of the user's texts are enough")
        XCTAssertEqual(Register.detect([msg("me", "note to self buy milk", mine: true, 1)]), .casual, "only the user's one text")
        XCTAssertNil(Register.detect([]))
    }

    func testRegisterOfAChat() throws {
        let store = try MessageStore.inMemory()
        try store.importMessages([
            IncomingMessage(guid: "1", conversationID: "gp", conversationName: "Grandpa Joe", senderName: "Grandpa Joe",
                            isFromMe: false, text: "Hello Alex, could you please call me when you have a moment? Thank you.", date: Date()),
            IncomingMessage(guid: "2", conversationID: "rec", conversationName: "Ms. Patel", senderName: "Ms. Patel",
                            isFromMe: false, text: "Hello Alex, could you please send me your resume when you have a moment? Thank you.", date: Date()),
            IncomingMessage(guid: "3", conversationID: "new", conversationName: "Someone New", isFromMe: true, text: "", date: Date()),
        ], source: "test")
        let gp = try XCTUnwrap(store.conversation(id: "gp")), rec = try XCTUnwrap(store.conversation(id: "rec"))
        XCTAssertEqual(Register.of(gp, store: store), .casual, "family words win over how they write")
        XCTAssertEqual(Register.of(rec, store: store), .professional)
        XCTAssertEqual(Register.of(try XCTUnwrap(store.conversation(id: "new")), store: store), .professional, "nothing to go on")
        try Register.setLabel(.casual, for: "rec", store: store)
        XCTAssertEqual(Register.of(rec, store: store), .casual, "the user's label wins")
        try Register.setLabel(nil, for: "rec", store: store)
        XCTAssertEqual(Register.of(rec, store: store), .professional)
    }

    func testGuessAndCards() throws {
        let store = try MessageStore.inMemory()
        try SampleChats.install(json: Data(contentsOf: fixture), store: store, mine: "+16475550123")
        let (casual, professional) = Register.guess(store: store)
        XCTAssertEqual(professional?.name, "Dana Whitfield")
        let casualChat = try XCTUnwrap(casual)
        XCTAssertEqual(Register.of(casualChat, store: store), .casual)

        let dana = Register.card(try store.messages(conversationID: XCTUnwrap(professional).id, limit: 50).filter(\.isFromMe).map(\.text))
        XCTAssertTrue(dana.contains("Capitalized") && dana.contains("says thanks") && dana.contains("no emoji"), "\(dana)")
        let jordan = try XCTUnwrap(store.conversations().first { $0.name == "Jordan Reyes" })
        let jordanCard = Register.card(try store.messages(conversationID: jordan.id, limit: 50).filter(\.isFromMe).map(\.text))
        XCTAssertTrue(jordanCard.contains("lowercase") && jordanCard.contains("“yea”"), "\(jordanCard)")

        try Register.setReferences(casual: casualChat.id, professional: professional?.id, store: store)
        XCTAssertEqual(Register.reference(.professional, store: store)?.name, "Dana Whitfield")
        XCTAssertEqual(Register.label(casualChat.id, store: store), .casual)
        // Changing a pick un-labels the old one.
        try Register.setReferences(casual: casualChat.id, professional: nil, store: store)
        XCTAssertNil(Register.label(try XCTUnwrap(professional).id, store: store))
        XCTAssertNil(Register.reference(.professional, store: store))
    }

    func testProfessionalChatGetsAPolishedDraftNotASend() async throws {
        let store = try makeStore()
        try store.importMessages(["Hi Dana, thanks for setting it up. Tuesday works for me.", "Sounds good, thank you.",
                                  "Thursday at 11 works for me. Thanks for letting me know."].enumerated().map {
            IncomingMessage(guid: "d\($0)", conversationID: "dana", conversationName: "Dana Whitfield", isFromMe: true,
                            text: $1, date: Date(timeIntervalSince1970: 2_000_000 + Double($0)))
        }, source: "test")
        let sender = FakeSender()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("dana", "Sent it, thanks.")])])
        let r = await Agent(store: store, model: model, sender: sender).run(request: "tell dana i sent it")
        XCTAssertEqual(r.outcome, .draft, "short and sure of the chat, but professional")
        XCTAssertEqual(r.register, .professional)
        XCTAssertTrue(sender.sent.isEmpty)
        XCTAssertTrue((model.calls[0][1].content ?? "").contains("professional contact"))
    }

    func testQuietChatBorrowsThePickedVoice() async throws {
        let store = try makeStore()
        try store.importMessages([
            IncomingMessage(guid: "d1", conversationID: "dana", conversationName: "Dana Whitfield", isFromMe: true,
                            text: "Hi Dana, thanks for setting it up. Tuesday works for me.", date: Date(timeIntervalSince1970: 2_000_000)),
            IncomingMessage(guid: "p1", conversationID: "patel", conversationName: "Ms. Patel", senderName: "Ms. Patel", isFromMe: false,
                            text: "Hello Alex, could you please send me your resume when you have a moment? Thank you.",
                            date: Date(timeIntervalSince1970: 2_000_100)),
        ], source: "test")
        try Register.setReferences(casual: "sam", professional: "dana", store: store)
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("patel", "Hi Ms. Patel, sending it now. Thank you.")])])
        let r = await Agent(store: store, model: model, sender: FakeSender()).run(request: "tell ms patel i'm sending my resume now")
        XCTAssertEqual(r.outcome, .draft)
        let prompt = model.calls[0][1].content ?? ""
        XCTAssertTrue(prompt.contains("Hi Dana, thanks for setting it up"), "the professional voice's texts are the examples:\n\(prompt)")
        XCTAssertFalse(prompt.contains("yea after 7"), "not the casual texts")
    }
}
