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

    func testShorthandAndMissingApostrophesAreCasualButTyposAreNot() {
        XCTAssertLessThan(Register.score("Dont worry about it."), Register.score("Don't worry about it."),
                          "the same text, minus the apostrophe, reads more casual")
        XCTAssertLessThanOrEqual(Register.score("im down"), -3)
        XCTAssertLessThan(Register.score("See you tmrw."), Register.score("See you tomorrow."))
        // A fat-finger typo in a polite text changes nothing.
        XCTAssertEqual(Register.score("Hi Dana, sorry for teh delay. Thursday works for me."),
                       Register.score("Hi Dana, sorry for the delay. Thursday works for me."))
        XCTAssertGreaterThanOrEqual(Register.score("Hi Dana, sorry for teh delay. Thursday works for me."), 2)
        // Real words that look like bare contractions don't count.
        XCTAssertFalse(Register.hasBareContraction("Well, we were ill. Its fine, lets go."))
        XCTAssertTrue(Register.hasBareContraction("ok im here"))
        XCTAssertFalse(Register.hasBareContraction("ok I’m here"), "curly apostrophe")
        XCTAssertTrue(Register.hasApostropheContraction("ok I’m here"))
    }

    func testTheApostropheHabitIsMeasuredAndNeverTheTypos() {
        var bare = StyleProfile(scope: "")
        bare.measure(["im down", "dont worry", "cant make it tonight", "yea"])
        XCTAssertEqual(bare.bareContractionShare, 1)
        XCTAssertTrue(bare.render().contains("drops the apostrophe"), bare.render())
        XCTAssertTrue(Register.card(["im down", "dont worry", "cant make it tonight"]).contains("no apostrophes (im, dont)"))

        var marked = StyleProfile(scope: "")
        marked.measure(["I'm here.", "I don't know yet.", "Sounds good."])
        XCTAssertEqual(marked.bareContractionShare, 0)
        XCTAssertTrue(marked.render().contains("keeps apostrophes"), marked.render())

        var few = StyleProfile(scope: "")
        few.measure(["im down", "sounds good"])
        XCTAssertNil(few.bareContractionShare, "one text isn't a habit")

        XCTAssertTrue(Agent.systemPrompt.contains("never accidental typos"))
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
