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

    func testWordErrors() {
        let knows: (String) -> Bool = { !["teh", "ggwp", "sooo"].contains($0) }
        XCTAssertEqual(Register.wordErrors("lol ppl r wild ggwp", knows: knows).errors, 3, "lol, ppl (list), ggwp (dictionary)")
        XCTAssertEqual(Register.wordErrors("sooo good, teh best", knows: knows).errors, 2)
        XCTAssertEqual(Register.wordErrors("Hi Dana, I met Okafor at 4pm. Don't worry.", knows: { $0 != "okafor" }).errors, 0,
                       "names, numbers and apostrophes aren't errors")
        XCTAssertEqual(Register.wordErrors("Thanks, see you then.", knows: knows).words, 4)
        let unknownNames: (String) -> Bool = { !["linkedin", "alex", "gmail", "Plaud", "github"].contains($0) }
        XCTAssertEqual(Register.wordErrors("Here's the posting: https://www.linkedin.com/jobs/view/4012345", knows: unknownNames).errors, 0)
        let email = Register.wordErrors("My email is alex.w@gmail.com.", knows: unknownNames)
        XCTAssertEqual([email.errors, email.words], [0, 3])
        XCTAssertEqual(Register.wordErrors("It's on linkedin.com/jobs now.", knows: unknownNames).errors, 0)
        XCTAssertEqual(Register.wordErrors("Plaud sent the offer.", knows: unknownNames).errors, 0, "a company opening the text")
        XCTAssertEqual(Register.wordErrors("check my github", knows: unknownNames).errors, 1, "a lowercase name still counts")
    }

    func testPicksSortChatsByWordErrorRate() throws {
        let store = try MessageStore.inMemory()
        func chat(_ id: String, _ mine: [String]) -> [IncomingMessage] {
            [IncomingMessage(guid: "\(id)-them", conversationID: id, conversationName: id, senderName: "them", isFromMe: false,
                             text: "hey", date: Date(timeIntervalSince1970: 1))]
            + mine.enumerated().map { IncomingMessage(guid: "\(id)-\($0)", conversationID: id, conversationName: id, isFromMe: true,
                                                     text: $1, date: Date(timeIntervalSince1970: 10 + Double($0))) }
        }
        try store.importMessages(chat("recruiter", ["Thursday works for me.", "Thanks for sending it over.", "Sounds good, see you then."])
                                 + chat("friend", ["lol ok", "omw rn", "ppl r late tho"])
                                 + chat("sister", ["ok see you soon", "dinner at 7", "teh place on main"]), source: "test")
        let (casual, professional) = Register.guess(store: store, knows: { $0 != "teh" })
        XCTAssertEqual(casual?.id, "friend", "most errors")
        XCTAssertEqual(professional?.id, "recruiter", "fewest errors")
    }

    func testCasualAndProfessionalAreDefinedInEveryWritingPrompt() async throws {
        XCTAssertTrue(Agent.systemPrompt.contains("Casual optimizes for speed: lowercase starts, dropped apostrophes"))
        XCTAssertTrue(Agent.systemPrompt.contains("Professional optimizes for clarity and impression"))
        XCTAssertFalse(Register.guideSystemPrompt(.casual).contains("Casual optimizes"),
                       "the guide writer reads only the user's texts, not what casual texts usually look like")
        let model = ScriptedModel([ModelResponse(text: "omw", toolCalls: [])])
        _ = try await Register.preview("running late", register: .casual, examples: ["lol ok"], model: model)
        XCTAssertTrue(model.calls[0][0].content!.contains("Casual optimizes for speed"))

        let store = try makeStore()
        let toMom = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("mom", "omw")])])
        _ = await Agent(store: store, model: toMom, sender: FakeSender()).run(request: "tell mom im on my way")
        XCTAssertTrue(toMom.calls[0][1].content!.contains("This is a casual chat."), "the request says which kind of chat it is")
    }

    func testSpellingDoesntCount() {
        XCTAssertEqual(Register.score("Dont worry about it."), Register.score("Don't worry about it."))
        XCTAssertEqual(Register.score("Hi Dana, Thrusday works."), Register.score("Hi Dana, Thursday works."))
        XCTAssertTrue(Agent.systemPrompt.contains("but never their typos"), "replies still spell words correctly")
    }

    func testTheAIWritesAVoiceGuideFromThePickedChat() async throws {
        let reply = "Here's the profile:\n### 1. How they write (casual):\n- lowercase, no end punctuation\n## Their words\n• says \"ppl\" and \"lmao\"\n**Avoid:**\n- no 🙏\nHope this helps!"
        let model = ScriptedModel([ModelResponse(text: reply, toolCalls: [])])
        let examples = ["ppl r wild lmao", "omw", "yo Jordan u coming", "ppl r wild lmao", "a b c d e f g h i j k l m n o p q r s t u v w x y z aa bb cc dd ee"]
        let guide = try await Register.writeGuide(register: .casual, examples: examples, names: ["Jordan Reyes"], model: model)
        XCTAssertEqual(guide, """
            How they write:
            - lowercase, no end punctuation
            Their words:
            - says "ppl" and "lmao"
            Avoid:
            - no 🙏
            Samples (their own texts, for rhythm and wording, not facts):
            - ppl r wild lmao
            - yo [name] u coming
            """, "the headings and lines, then verbatim samples: no repeats, no one-word or very long texts, names hidden")
        let sent = model.calls[0]
        XCTAssertTrue(sent[0].content!.contains("Describe how they write, not what they wrote about"))
        XCTAssertTrue(sent[0].content!.contains("quote only words that appear in them"))
        XCTAssertTrue(sent[0].content!.contains("this one covers their casual side"), "it says which of the two profiles this is")
        // No example words of our own for the model to copy into the profile.
        for planted in ["sounds good", "got it", "bet", "honestly", "happy to", "let me know", "🙏", "Best,", "dont", "tmrw"] {
            XCTAssertFalse(sent[0].content!.contains(planted), planted)
        }
        XCTAssertTrue(sent[1].content!.contains("- ppl r wild lmao"))
        XCTAssertTrue(sent[1].content!.contains("a friend"))
    }

    func testAGuideQuotesOnlyTheUsersOwnWords() {
        let guide = """
        How they write:
        - lowercase, no periods
        Their words:
        - "yea" for yes, "ok" to acknowledge
        - "sounds good" when agreeing
        Avoid:
        - No "got it", "bet" or "no worries"
        - No greetings, sign-offs or emoji
        """
        XCTAssertEqual(Register.keepOwnQuotes(guide, texts: "yea ill be there\nok"), """
            How they write:
            - lowercase, no periods
            Their words:
            - "yea" for yes, "ok" to acknowledge
            Avoid:
            - No greetings, sign-offs or emoji
            """)
        XCTAssertEqual(Register.keepOwnQuotes("Their words:\n- \"sounds good\"\nAvoid:\n- no emoji", texts: "ok"), "Avoid:\n- no emoji",
                       "a heading left empty goes")
    }

    func testRepliesDontRepeatTextsAlreadyInTheHistory() async throws {
        let store = try makeStore()
        let model = ScriptedModel([ModelResponse(text: nil, toolCalls: [sendCall("mom", "omw")])])
        _ = await Agent(store: store, model: model, sender: FakeSender()).run(request: "tell mom im on my way")
        let user = model.calls[0][1].content!
        XCTAssertEqual(user.components(separatedBy: "yea ill be there").count - 1, 1, "once, in the history: \(user)")
    }

    func testGuideCleanupTakesTheFormatsTheModelUses() {
        XCTAssertEqual(Register.cleanGuide("**How they write**\n- lowercase\n\n**Avoid**\n- no emoji"), "How they write:\n- lowercase\nAvoid:\n- no emoji")
        XCTAssertEqual(Register.cleanGuide("How they write:\n1. lowercase\n2) no periods\n– short\n3. Avoid emoji"),
                       "How they write:\n- lowercase\n- no periods\n- short\n- Avoid emoji", "a numbered line starting \"Avoid\" isn't a heading")
        XCTAssertEqual(Register.cleanGuide("lowercase, no periods.\nShort texts."), "lowercase, no periods.\nShort texts.",
                       "an unknown format is kept, not dropped")
        XCTAssertEqual(Register.hideNames("- Opens with \"Hi Dana,\" then the point", names: ["Dana Whitfield"]),
                       "- Opens with \"Hi [name],\" then the point")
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
        XCTAssertNotEqual(casualChat.id, professional?.id)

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
